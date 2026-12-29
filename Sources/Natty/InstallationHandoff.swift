import AppKit

protocol CommandLineTicket: Codable {
    var pid: Int32 { get }
}

extension HandOffTicket: CommandLineTicket {}

/// 安装器调用目标包自己的可执行文件。通知只负责唤醒，处理请求前仍要核对私有票据和发送进程。
enum InstallationHandoff {
    static let notification = Notification.Name("com.itjun.natty.installationHandoff")
    enum Action: String, Codable { case prepare, verify }

    struct Request: CommandLineTicket {
        let pid: Int32
        let target: Int32
        let action: Action
    }

    struct Session: Codable {
        let helper: Int32
        let shell: Int32
    }

    struct Receipt: Codable {
        let pid: Int32
        let action: Action
        let sessions: [String: Session]
    }

    /// 在初始化 AppModel 前运行，避免命令进程读写会话或弹出第二个窗口。
    static func runClientIfRequested() {
        let arguments = CommandLine.arguments
        guard arguments.dropFirst().first == "--installation-handoff" else { return }
        guard arguments.count == 4, let action = Action(rawValue: arguments[2]),
              let target = Int32(arguments[3]), CommandLineLaunch.runsThisExecutable(pid: target) else { exit(64) }
        let request = Request(pid: getpid(), target: target, action: action)
        guard let file = CommandLineLaunch.writeTicket(request) else { exit(73) }
        let response = file.appendingPathExtension("reply")
        let deadline = ProcessInfo.processInfo.systemUptime + 9
        var result: Data?
        while ProcessInfo.processInfo.systemUptime < deadline && CommandLineLaunch.runsThisExecutable(pid: target) {
            if FileManager.default.fileExists(atPath: file.path) {
                DistributedNotificationCenter.default().postNotificationName(
                    InstallationHandoff.notification, object: String(target),
                    userInfo: [CommandLineLaunch.ticketKey: file.lastPathComponent], deliverImmediately: true
                )
            }
            if let data = try? Data(contentsOf: response) {
                result = data
                break
            }
            usleep(50_000)
        }
        // 旧进程可能在两次轮询之间已经完成退出。只有明确的回执才算成功。
        if result == nil { result = try? Data(contentsOf: response) }
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: response)
        guard let result, let receipt = try? JSONDecoder().decode(Receipt.self, from: result),
              receipt.pid == target, receipt.action == action else { exit(75) }
        FileHandle.standardOutput.write(result)
        exit(0)
    }

    @MainActor
    static func snapshot(tabs: [TerminalTab]) async -> [String: Session]? {
        var result: [String: Session] = [:]
        for tab in tabs {
            let id = tab.sessionID
            let process = SSHTerminalRegistry.automationView(id)?.processHost?.process
            guard TerminalSessionConnection.hasSession(id) else {
                // 已结束的 SSH 标签可以保留在侧栏。尚在启动或无法托管的进程不能直接退出。
                if let process, process.shellPid > 0 || (process.isHosted && !tab.exited) { return nil }
                continue
            }
            let status: TerminalSessionConnection.Inspection? = await withCheckedContinuation { continuation in
                TerminalSessionConnection().inspect(sessionID: id) { continuation.resume(returning: $0) }
            }
            guard let status, status.helperPID > 1 else { return nil }
            if let pid = process?.shellPid, pid > 0, pid != status.shellPID { return nil }
            if status.shellPID > 1 {
                result[id] = Session(helper: status.helperPID, shell: status.shellPID)
            }
        }
        return result
    }

    static func reply(to id: String, request: Request, receipt: [String: Session]) -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        let url = CommandLineLaunch.handOffDirectory.appendingPathComponent(uuid.uuidString).appendingPathExtension("reply")
        do {
            let value = Receipt(pid: getpid(), action: request.action, sessions: receipt)
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
            return true
        } catch { return false }
    }
}
