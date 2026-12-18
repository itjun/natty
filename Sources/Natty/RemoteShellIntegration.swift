import Foundation
import Darwin

/// Session-only zsh integration, transported in SSH's authenticated command channel.
/// The shell's rc files remain untouched. Unsupported/custom commands keep their launch behavior.
enum RemoteShellIntegration {
    struct Prepared {
        let arguments: [String]
        let forwarding: String
        let cancelArguments: [String]
    }

    static func prepare(arguments: [String], environment: [String], resources: String,
                        socket: String, token: String, ordinaryShell: Bool? = nil) -> Prepared? {
        guard let separator = arguments.firstIndex(of: "--"), arguments.count > separator + 1 else { return nil }
        let prefix = Array(arguments[..<separator]), alias = arguments[separator + 1]
        let explicit = arguments.count > separator + 2 ? arguments[separator + 2] : nil
        // A custom RemoteCommand (e.g. a tmux attach) must not silently become a login shell.
        if explicit == nil && !(ordinaryShell ?? hasOrdinaryShell(arguments: prefix + ["--", alias], environment: environment)) { return nil }
        guard let command = bootstrap(resources: resources, token: token, startupCommand: explicit) else { return nil }
        guard removeStaleForwardingSocket(socket) else { return nil }
        let forward = socket + ":" + remoteFolder(token: token) + "/s"
        let forwards = ["-L", forward]
        return Prepared(arguments: prefix + ["-o", "RemoteCommand=none"] + forwards + ["--", alias, command],
                        forwarding: forward, cancelArguments: prefix + ["-O", "cancel"] + forwards + ["--", alias])
    }

    /// SSH 退出后可能留下 socket 文件，导致下一次连接只恢复终端、没有命令转发。
    /// 仅清理当前用户持有且确认无人监听的 socket，接回存活会话时保留原通道。
    private static func removeStaleForwardingSocket(_ path: String) -> Bool {
        var original = stat()
        guard lstat(path, &original) == 0 else { return errno == ENOENT }
        guard original.st_mode & S_IFMT == S_IFSOCK, original.st_uid == getuid() else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if result == 0 || errno == EINPROGRESS || errno == EAGAIN { return true }
        guard errno == ECONNREFUSED else { return errno == ENOENT }
        var current = stat()
        guard lstat(path, &current) == 0 else { return errno == ENOENT }
        guard current.st_dev == original.st_dev, current.st_ino == original.st_ino else { return false }
        return unlink(path) == 0 || errno == ENOENT
    }

    /// 接回后台 SSH 后恢复关闭时的清理操作，不重新连接或执行远程启动脚本。
    static func cancellationArguments(arguments: [String], socket: String, token: String) -> [String]? {
        guard let separator = arguments.firstIndex(of: "--"), arguments.count > separator + 1 else { return nil }
        let forward = socket + ":" + remoteFolder(token: token) + "/s"
        return Array(arguments[..<separator]) + ["-O", "cancel", "-L", forward, "--", arguments[separator + 1]]
    }

    static func remoteFolder(token: String) -> String { "/tmp/1a-remote-" + token }

    static func bootstrap(resources: String, token: String, startupCommand: String?) -> String? {
        guard UUID(uuidString: token) != nil else { return nil }
        let files = [".zshenv", "ghostty-integration", "natty-quick-commands"]
        var writes: [String] = []
        for name in files {
            let url = URL(fileURLWithPath: resources).appendingPathComponent("shell-integration/zsh/" + name)
            guard let data = try? Data(contentsOf: url) else { return nil }
            writes.append("printf '%s' " + quote(data.base64EncodedString()) + " | base64 -d > \"$d/shell-integration/zsh/" + name + "\" || exit 1")
        }
        let start = startupCommand.map { "/bin/sh -c " + quote($0) } ?? "\"${SHELL:-/bin/sh}\" -l"
        let script = """
        case "${SHELL##*/}" in zsh) ;; *) exec \(start);; esac
        d=\(quote(remoteFolder(token: token)))
        umask 077
        if ! mkdir "$d"; then exec \(start); fi
        trap 'rm -rf -- "$d"' EXIT
        # SSH 断开时会收到 SIGHUP；部分 /bin/sh 不会为未处理的信号执行 EXIT 陷阱。
        trap 'exit 129' HUP
        trap 'exit 143' TERM
        mkdir -p "$d/shell-integration/zsh" || exit 1
        \(writes.joined(separator: "\n"))
        if [ "${ZDOTDIR+x}" = x ]; then export GHOSTTY_ZSH_ZDOTDIR="$ZDOTDIR"; else unset GHOSTTY_ZSH_ZDOTDIR; fi
        export ZDOTDIR="$d/shell-integration/zsh" GHOSTTY_RESOURCES_DIR="$d" GHOSTTY_SHELL_FEATURES=path,title
        export NATTY_QC_SOCKET="$d/s" NATTY_QC_TOKEN=\(quote(token))
        export NATTY_QC_READ_TIMEOUT=5
        unset NATTY_QC_OWNER
        \(start)
        """
        return "exec /bin/sh -c " + quote(script)
    }

    private static func hasOrdinaryShell(arguments: [String], environment: [String]) -> Bool {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G"] + arguments
        process.environment = Dictionary(environment.compactMap { entry -> (String, String)? in
            guard let i = entry.firstIndex(of: "=") else { return nil }
            return (String(entry[..<i]), String(entry[entry.index(after: i)...]))
        }, uniquingKeysWith: { _, last in last })
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit(); timeout.cancel()
        guard process.terminationStatus == 0 else { return false }
        let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("remotecommand ") }
        return line == nil || line == "remotecommand none"
    }

    private static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// What the remote shell integration reported.
enum RemoteShellEvent: Equatable {
    /// OSC 7.
    case directory(String)
    /// OSC 133;C. The command line when its title already arrived (Bash sends it first).
    case commandStarted(String?)
    /// The command line, when its title came after the start mark (Zsh).
    case commandNamed(String)
    /// OSC 133;D.
    case commandFinished(exitCode: Int?)
    /// OSC 7501 查询。终端回同样内容，Pi、OMP 才会开始报告状态。
    case programStatusQuery
    /// 前台程序开始或停止干活：以 OSC 7501 为准；程序没报告时，看标题里有没有盲文转圈字符。
    case programWorking(Bool)
}

/// The in-memory terminal engine does not emit PWD callbacks for these OSC 7 reports.
/// Parse only bounded OSC frames, across arbitrary PTY chunk boundaries, on the output queue.
/// With the `title` feature the shell sets the title to the command line around 133;C, and to the
/// directory at the prompt; only the first title of a command is its command line.
struct RemoteDirectoryTracker {
    static let maxCommandLength = 200
    private enum State { case text, escape, osc, oscEscape, discard, discardEscape }
    private var state = State.text
    private var buffer = Data()
    /// Title set after input started and before the command did.
    private var pendingTitle: String?
    private var isAtInput = false
    private(set) var hasPrompt = false
    private var isRunning = false
    private var isNamed = false
    private var programState: String?
    private var isTitleSpinning = false
    private var isProgramWorking = false

    mutating func receive(_ data: Data) -> [RemoteShellEvent] {
        var events: [RemoteShellEvent] = []
        for byte in data {
            switch state {
            case .text: if byte == 27 { state = .escape }
            case .escape: state = byte == 93 ? .osc : byte == 27 ? .escape : .text; buffer.removeAll(keepingCapacity: true)
            case .osc:
                if byte == 7 { finish(into: &events) }
                else if byte == 27 { state = .oscEscape }
                else if buffer.count < 16_384 { buffer.append(byte) }
                else { buffer.removeAll(keepingCapacity: true); state = .discard }
            case .oscEscape:
                if byte == 92 { finish(into: &events) }
                else { buffer.removeAll(keepingCapacity: true); state = byte == 93 ? .osc : .text }
            case .discard: if byte == 7 { state = .text } else if byte == 27 { state = .discardEscape }
            case .discardEscape: state = byte == 92 ? .text : .discard
            }
        }
        return events
    }
    private mutating func finish(into events: inout [RemoteShellEvent]) {
        defer { state = .text; buffer.removeAll(keepingCapacity: true) }
        guard let value = String(data: buffer, encoding: .utf8) else { return }
        if value.hasPrefix("0;") || value.hasPrefix("2;") {
            noteTitle(String(value.dropFirst(2)), into: &events)
            return
        }
        if value.hasPrefix("133;") {
            noteMark(value.dropFirst(4).split(separator: ";", omittingEmptySubsequences: false), into: &events)
            return
        }
        if value == "7501;?" {
            events.append(.programStatusQuery)
            return
        }
        if value.hasPrefix("7501;") {
            if let state = value.dropFirst(5).split(separator: ":").first(where: { $0.hasPrefix("state=") })?.dropFirst(6), state != "clear" {
                programState = String(state)
            } else {
                programState = nil
            }
            noteProgramActivity(into: &events)
            return
        }
        guard value.hasPrefix("7;") else { return }
        let report = String(value.dropFirst(2))
        let path: String?
        if report.hasPrefix("kitty-shell-cwd://") {
            let tail = report.dropFirst("kitty-shell-cwd://".count)
            path = tail.firstIndex(of: "/").map { String(tail[$0...]) }
        } else if report.hasPrefix("file://"), let url = URLComponents(string: report), url.query == nil, url.fragment == nil {
            path = url.path
        } else { path = nil }
        guard let path, path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return }
        events.append(.directory(path))
    }

    private mutating func noteTitle(_ raw: String, into events: inout [RemoteShellEvent]) {
        isTitleSpinning = raw.unicodeScalars.contains { (0x2801...0x28FF).contains($0.value) }
        noteProgramActivity(into: &events)
        let visible = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        let title = String(visible.trimmingCharacters(in: .whitespaces).prefix(RemoteDirectoryTracker.maxCommandLength))
        guard !title.isEmpty else { return }
        if isRunning {
            // Later titles come from the program itself, such as vim naming its file.
            if !isNamed {
                isNamed = true
                events.append(.commandNamed(title))
            }
        } else if isAtInput {
            pendingTitle = title
        }
    }

    /// The directory title at a prompt arrives before input starts (133;B), so it never names a command.
    private mutating func noteMark(_ parts: [Substring], into events: inout [RemoteShellEvent]) {
        if parts.first == "A" || parts.first == "C" || parts.first == "D" {
            programState = nil
            isTitleSpinning = false
            noteProgramActivity(into: &events)
        }
        switch parts.first {
        case "A":
            hasPrompt = true
            if isRunning {
                isRunning = false
                events.append(.commandFinished(exitCode: nil))
            }
            isAtInput = false
            pendingTitle = nil
        case "B":
            isAtInput = true
            pendingTitle = nil
        case "C":
            isRunning = true
            isNamed = pendingTitle != nil
            events.append(.commandStarted(pendingTitle))
            isAtInput = false
            pendingTitle = nil
        case "D":
            guard isRunning else { return }
            isRunning = false
            var exitCode: Int?
            if parts.count > 1 {
                exitCode = Int(parts[1])
            }
            events.append(.commandFinished(exitCode: exitCode))
        default:
            return
        }
    }

    private mutating func noteProgramActivity(into events: inout [RemoteShellEvent]) {
        let isWorking: Bool
        if let programState {
            isWorking = programState == "working"
        } else {
            isWorking = isTitleSpinning
        }
        guard isWorking != isProgramWorking else { return }
        isProgramWorking = isWorking
        events.append(.programWorking(isWorking))
    }
}
