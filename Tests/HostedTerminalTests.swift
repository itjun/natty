import AppKit
import GhosttyTerminal
@testable import Natty

@main enum HostedTerminalTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do { try await run(); print("HostedTerminalTests passed: \(CommandLine.arguments[1])"); exit(0) }
            catch { fputs("HostedTerminalTests failed: \(error)\n", stderr); exit(1) }
        }
        NSApp.run()
    }

    @MainActor static func run() async throws {
        let phase = CommandLine.arguments[1], folder = CommandLine.arguments[2]
        if phase == "--layout" {
            for action in [LayoutAction.resize, .close, .exit] {
                try await reattachDuringLayout(folder: folder, python: CommandLine.arguments[5], action: action)
            }
            return
        }
        if phase == "--quit" {
            try await terminateAllSessions(folder: folder)
            return
        }
        let id = CommandLine.arguments[3] + "#3"
        let fixture = CommandLine.arguments[4], python = CommandLine.arguments[5]
        let log = folder + "/launches"
        let host = TerminalProcessHost(sessionID: id)
        let launch = TerminalLaunch(executable: python, args: [fixture, log], environment: ["PATH=/usr/bin:/bin", "TERM=xterm-256color"], directory: folder)
        let view = SSHTerminalNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        view.sessionID = id
        view.processHost = host
        view.eventRelay.terminal = view
        view.delegate = view.eventRelay
        view.controller = GhosttyRuntime.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(host.session))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        if phase == "--save" { host.session.receive("HISTORY_BEFORE_SHELL\r\n") }
        host.start(launch)
        try await wait("TUI ready") { host.session.waitForPendingOutput(); return host.session.readScreenText()?.text.contains("TUI_READY") == true }
        let pid = host.process.shellPid
        precondition(pid > 0)
        if phase == "--save" {
            try String(pid).write(toFile: folder + "/pid", atomically: true, encoding: .utf8)
            host.process.write(Data("d".utf8))
            // 强制结束 UI 进程也必须保留后台会话；故意不调用 detach。
            return
        }
        let savedPID = Int32(try String(contentsOfFile: folder + "/pid"))
        let launchCount = try String(contentsOfFile: log).split(separator: "\n").count
        precondition(pid == savedPID, "PID changed across GUI process relaunch")
        precondition(launchCount == (phase == "--close" ? 2 : 1), "Startup command reran")
        if phase == "--close" {
            host.terminate()
            try await wait("explicit close after graceful relaunch") { !TerminalSessionConnection.hasSession(id) && kill(pid, 0) != 0 }
            window.close()
            try await quickCommandContinuity(folder: folder)
            try await unresponsiveHelperClose(folder: folder)
            return
        }
        try await wait("background output") { host.session.waitForPendingOutput(); return host.session.readScreenText()?.text.contains("DETACHED_OUTPUT") == true }
        // 接回后由真正的 GUI 引擎回答光标查询；验证快照的光标位置。
        host.process.write(Data("q".utf8))
        try await wait("cursor query reply") { host.session.waitForPendingOutput(); return host.session.readScreenText()?.text.contains("QUERY_REPLY:1b5b363b313752") == true }
        host.process.write(Data("HELLO_AFTER_REATTACH".utf8))
        try await wait("input") { host.session.waitForPendingOutput(); return host.session.readScreenText()?.text.contains("INPUT:HELLO_AFTER_REATTACH") == true }
        host.process.write(Data("l".utf8))
        try await wait("large input ready") { host.session.waitForPendingOutput(); return host.session.readScreenText()?.text.contains("LARGE_READY") == true }
        host.process.write(Data(repeating: 122, count: 2 * 1024 * 1024 + 123))
        try await wait("large input preserved") { host.session.waitForPendingOutput(); return host.session.readScreenText()?.text.contains("LARGE_INPUT_COMPLETE") == true }
        host.process.write(Data("p".utf8))
        try await wait("primary screen") { host.session.waitForPendingOutput(); let text = host.session.readScreenText()?.text ?? ""; return text.contains("HISTORY_BEFORE_SHELL") && text.contains("PRIMARY_HISTORY") && text.contains("PRIMARY_RETURN") }
        host.restart(notice: "TEST_RESTART")
        try await wait("new process after explicit restart") { host.process.shellPid > 0 && host.process.shellPid != pid }
        try await wait("second launch") { ((try? String(contentsOfFile: log)) ?? "").split(separator: "\n").count == 2 }
        try await wait("restarted TUI") { host.session.waitForPendingOutput(); return host.session.readScreenText()?.text.contains("TUI_READY") == true }
        try String(host.process.shellPid).write(toFile: folder + "/pid", atomically: true, encoding: .utf8)
        host.detachForApplicationExit()
        window.close()

        // 用户快速关闭刚创建的终端，不能漏出一个后台 shell。
        let fastID = UUID().uuidString + "#0"
        try recordSession(fastID, folder: folder)
        let process = TerminalProcess()
        process.startHosted(sessionID: fastID, executable: "/bin/cat", args: [], environment: ["PATH=/usr/bin:/bin"], directory: folder, columns: 80, rows: 24) { _ in }
        process.terminate()
        try await Task.sleep(for: .milliseconds(500))
        try await wait("close while starting") { !TerminalSessionConnection.hasSession(fastID) }
    }

    enum LayoutAction { case resize, close, exit }

    @MainActor static func terminateAllSessions(folder: String) async throws {
        var sessions: [(id: String, child: pid_t, helper: pid_t)] = []
        var windows: [NSWindow] = []
        defer { for window in windows { window.close() } }
        for index in 0..<3 {
            let id = UUID().uuidString + "#0"
            try recordSession(id, folder: folder)
            let host = TerminalProcessHost(sessionID: id)
            let view = SSHTerminalNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
            view.sessionID = id
            view.processHost = host
            view.controller = GhosttyRuntime.controller
            view.configuration = TerminalSurfaceOptions(backend: .inMemory(host.session))
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFront(nil)
            windows.append(window)
            host.start(TerminalLaunch(executable: "/bin/cat", args: [], environment: [], directory: folder))
            try await wait("quit fixture started") { host.process.shellPid > 0 }
            let child = host.process.shellPid
            var info = proc_bsdinfo()
            precondition(proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) > 0)
            sessions.append((id, child, pid_t(info.pbi_ppid)))
            if index == 1 {
                host.detachForApplicationExit()
            } else {
                precondition(SSHTerminalRegistry.view(for: id, make: { view }) === view)
                if index == 2 { SSHTerminalRegistry.destroy(id) }
            }
        }

        // Quit waits for the mounted session, an unmounted session, and a tab already closing.
        await SSHTerminalRegistry.terminateProcessesForApplicationExit(sessionIDs: Set(sessions.prefix(2).map(\.id)))
        for (index, session) in sessions.enumerated() {
            let helperAlive = kill(session.helper, 0) == 0
            let childAlive = kill(session.child, 0) == 0
            precondition(!helperAlive && !childAlive,
                         "Quit returned before fixture \(index) ended (helper: \(helperAlive), child: \(childAlive))")
            precondition(!TerminalSessionConnection.hasSession(session.id))
        }
        let reopened = SSHTerminalRegistry.view(for: UUID().uuidString + "#0") { SSHTerminalNSView(frame: .zero) }
        precondition(reopened == nil, "Quit allowed a terminal to restart")
    }

    @MainActor static func reattachDuringLayout(folder: String, python: String, action: LayoutAction) async throws {
        let id = UUID().uuidString + "#0"
        try recordSession(id, folder: folder)
        let line = "HISTORY_BEGIN_0123456789_abcdefghijklmnopqrstuvwxyz_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789_HISTORY_END"
        let code = "import time; print('\\033[48;5;4m' + '\(line)' + '\\033[0m\\r\\nLAYOUT_READY', flush=True); time.sleep(60)"
        let seed = TerminalProcess()
        var isReady = false
        var seedOutput = ""
        let capture: (Data) -> Void = { data in Task { @MainActor in seedOutput += String(decoding: data, as: UTF8.self) } }
        seed.onOutput = capture; seed.onSnapshot = capture
        seed.startHosted(sessionID: id, executable: python, args: ["-c", code], environment: ["PATH=/usr/bin:/bin"],
                         directory: folder, columns: 160, rows: 24) { value in Task { @MainActor in isReady = value } }
        defer { seed.terminate(); TerminalSessionConnection.terminateDetached(id) }
        try await wait("seed session") { isReady && seed.shellPid > 0 && seedOutput.contains("LAYOUT_READY") }
        let pid = seed.shellPid
        seed.detach()
        try await Task.sleep(for: .milliseconds(100))

        if action == .resize {
            // 先取消一个尚未完成握手的客户端。下面的正常接回仍要拿到同一个 PID。
            let pending = TerminalSessionConnection()
            pending.start(sessionID: id, executable: "/bin/false", args: [], environment: [],
                          directory: folder, columns: 160, rows: 24, attachOnly: true) { _ in }
            await withCheckedContinuation { continuation in
                pending.terminate(preservingAttached: true) { continuation.resume() }
            }
            precondition(TerminalSessionConnection.hasSession(id) && kill(pid, 0) == 0,
                         "取消接回不能向原后台发送终止请求")
        }

        // 模拟重启：原生视图先以临时窄宽度挂载，随后窗口布局完成。
        let host = TerminalProcessHost(sessionID: id)
        let view = SSHTerminalNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        view.sessionID = id; view.processHost = host
        view.eventRelay.terminal = view; view.delegate = view.eventRelay
        view.controller = GhosttyRuntime.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(host.session))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view; window.orderFront(nil)
        precondition(SSHTerminalRegistry.view(for: id, make: { view }) === view)
        defer { SSHTerminalRegistry.destroy(id); window.close() }
        host.start(TerminalLaunch(executable: "/bin/false", args: [], environment: [], directory: folder))
        if action != .resize {
            precondition(host.isAwaitingHistoryReplay && host.process.shellPid == 0)
            if action == .close {
                SSHTerminalRegistry.destroy(id)
                try await wait("close while waiting for layout") {
                    !TerminalSessionConnection.hasSession(id) && kill(pid, 0) != 0
                }
            } else {
                host.detachForApplicationExit()
                try await Task.sleep(for: .milliseconds(400))
                precondition(TerminalSessionConnection.hasSession(id) && kill(pid, 0) == 0,
                             "App exit during layout must preserve the existing session")
                precondition(host.process.shellPid == 0, "App exit must cancel the pending reattach")
            }
            print("PASS: session lifecycle during layout: \(action)")
            return
        }
        try await Task.sleep(for: .milliseconds(100))
        window.setContentSize(NSSize(width: 1400, height: 400))
        try await wait("restored history") {
            host.session.waitForPendingOutput()
            return host.session.readScreenText()?.text.contains("LAYOUT_READY") == true
        }
        try await Task.sleep(for: .milliseconds(100))
        host.session.waitForPendingOutput()
        let text = host.session.readScreenText()?.text ?? ""
        guard text.contains(line) else {
            throw NSError(domain: "HostedTerminalTests", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "History stayed broken at the temporary launch width: \(text)"])
        }
        precondition(host.process.shellPid == pid, "Layout restoration must retain the original process")
        precondition(host.process.commandInputRevision == 0, "Restoring history must not execute input")
        print("PASS: reattach during layout preserves the full history line and original PID")
    }

    @MainActor static func quickCommandContinuity(folder: String) async throws {
        let id = UUID().uuidString + "#0"
        try recordSession(id, folder: folder)
        let home = folder + "/shell"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        try "PS1='HOSTED_QC> '\n".write(toFile: home + "/.zshrc", atomically: true, encoding: .utf8)
        let environment = ["PATH=/usr/bin:/bin", "HOME=" + home, "ZDOTDIR=" + home, "TERM=xterm-256color"]
        let variables = ShellIntegrationEnvironment.variables(settings: .defaults, shellPath: "/bin/zsh", resourcesPath: Bundle.main.resourcePath, environment: environment)
        var bridge: LocalCommandBridge? = LocalCommandBridge(sessionID: id)!
        let token = bridge!.token
        let process = TerminalProcess()
        var isReady = false
        process.startHosted(sessionID: id, executable: "/bin/zsh", args: ["-d", "-i"],
            environment: ShellIntegrationEnvironment.merged(environment, overrides: variables) + bridge!.environment,
            directory: home, columns: 80, rows: 24) { value in Task { @MainActor in isReady = value } }
        defer { process.terminate(); TerminalSessionConnection.terminateDetached(id) }
        try await wait("shell attach") { isReady }
        var isPrompt = false
        for _ in 0..<20 { if await bridge!.query() { isPrompt = true; break }; try await Task.sleep(for: .milliseconds(50)) }
        precondition(isPrompt, "Initial quick-command probe failed")
        let pid = process.shellPid
        bridge!.isPreserved = true; bridge = nil
        process.detach()
        try await Task.sleep(for: .milliseconds(100))
        bridge = LocalCommandBridge(sessionID: id)!
        precondition(bridge!.token == token, "Bridge token must survive reattach")
        let restored = TerminalProcess()
        defer { restored.terminate() }
        isReady = false
        restored.startHosted(sessionID: id, executable: "/bin/false", args: [], environment: environment, directory: home, columns: 80, rows: 24) { value in Task { @MainActor in isReady = value } }
        try await wait("shell reattach") { isReady }
        precondition(restored.shellPid == pid)
        let isAvailable = await bridge!.query()
        precondition(isAvailable, "Quick-command channel disappeared after detach")
        let wake = try await bridge!.run(id: UUID(), script: "printf ok > hosted-result", expectedDirectory: restored.currentWorkingDirectory!)
        if wake { restored.write(Data([0])) }
        try await wait("quick command result") { (try? String(contentsOfFile: home + "/hosted-result")) == "ok" }
        restored.terminate()
        try await wait("shell cleanup") { !TerminalSessionConnection.hasSession(id) }
    }

    static func recordSession(_ id: String, folder: String) throws {
        let path = folder + "/sessions"
        let previous = (try? String(contentsOfFile: path)) ?? ""
        try (previous + id + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    @MainActor static func unresponsiveHelperClose(folder: String) async throws {
        for isDetached in [false, true] {
            let id = UUID().uuidString + "#0"
            try recordSession(id, folder: folder)
            let process = TerminalProcess()
            var isReady = false
            process.startHosted(sessionID: id, executable: "/bin/cat", args: [],
                environment: ["PATH=/usr/bin:/bin"], directory: folder, columns: 80, rows: 24) { value in
                    Task { @MainActor in isReady = value }
                }
            try await wait("helper ready") { isReady && process.shellPid > 0 }
            let child = process.shellPid
            var info = proc_bsdinfo()
            precondition(proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) > 0)
            let helper = pid_t(info.pbi_ppid)
            precondition(helper > 1)
            if isDetached { process.detach(); try await Task.sleep(for: .milliseconds(100)) }
            // 模拟升级前的后台进程卡住：K 无响应，SIGTERM 也不能及时处理。
            precondition(kill(helper, SIGSTOP) == 0)
            defer {
                kill(helper, SIGCONT)
                process.terminate()
                TerminalSessionConnection.terminateDetached(id)
            }
            if isDetached { TerminalSessionConnection.terminateDetached(id) } else { process.terminate() }
            try await wait("unresponsive helper cleanup, detached=\(isDetached)", attempts: 500) {
                !TerminalSessionConnection.hasSession(id) && kill(child, 0) != 0 && kill(helper, 0) != 0
            }
            precondition(!FileManager.default.fileExists(atPath: TerminalSessionConnection.folder(for: id)!))
        }
    }

    @MainActor static func wait(_ label: String, attempts: Int = 300, until condition: () -> Bool) async throws {
        for _ in 0..<attempts { if condition() { return }; try await Task.sleep(for: .milliseconds(20)) }
        throw NSError(domain: "HostedTerminalTests", code: 1, userInfo: [NSLocalizedDescriptionKey: label])
    }
}
