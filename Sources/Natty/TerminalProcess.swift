import Darwin
import Foundation

/// A local login shell: which program to exec, and which directory it starts in.
enum LocalTerminal {
    static var homeDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    /// The account's login shell. `/bin/zsh` when that path is missing or not executable.
    static var shellExecutable: String {
        let fallback = "/bin/zsh"
        guard let shell = getpwuid(getuid())?.pointee.pw_shell else { return fallback }
        let path = String(cString: shell)
        if path.isEmpty || !FileManager.default.isExecutableFile(atPath: path) {
            return fallback
        }
        return path
    }

    /// Uses `path` when it is an existing directory. Otherwise the user home directory.
    static func launchDirectory(_ path: String) -> String {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
            return path
        }
        return LocalTerminal.homeDirectory
    }

    /// Home is `~`. A path inside home is `~/…`. Anything else stays absolute.
    static func displayPath(_ path: String) -> String {
        let home = LocalTerminal.homeDirectory
        if path == home {
            return "~"
        }
        let prefix = home.hasSuffix("/") ? home : home + "/"
        if path.hasPrefix(prefix) {
            return "~/" + String(path.dropFirst(prefix.count))
        }
        return path
    }
}

/// A local child process attached to a pseudo-terminal — the byte transport
/// for a host-managed Ghostty surface.
///
/// Output chunks arrive on a private serial queue; the exit callback fires
/// exactly once, on the main queue. All entry points are safe to call from
/// any thread.
final class TerminalProcess: @unchecked Sendable {
    /// Changes even when reconnect reuses the same terminal surface/session ID.
    let identity = UUID()
    private(set) var shellPid: pid_t = 0
    private var masterFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    /// Reads, the exit watch, and EOF handling are serialized here.
    private let ioQueue = DispatchQueue(label: "com.itjun.natty.terminal-process.io")
    /// Writes go through a dedicated queue so a blocked child can never stall a
    /// caller (keyboard bytes arrive on Ghostty's IO thread).
    private let writeQueue = DispatchQueue(label: "com.itjun.natty.terminal-process.write")
    private let stateLock = NSLock()
    private var exitReported = false
    private var inputRevision: UInt64 = 0
    private var hosted: TerminalSessionConnection?
    private var hostedForeground: pid_t = 0
    private var hostedPasswordInput = false
    private(set) var sshInterruption: SSHSessionEvent?
    private(set) var reattached = false
    var onPasswordPrompt: ((Bool) -> Void)?
    var onSnapshot: ((Data) -> Void)?
    var onCommandState: ((Bool, String?) -> Void)?
    var isHosted: Bool { stateLock.lock(); defer { stateLock.unlock() }; return hosted != nil }

    var foregroundProgram: TerminalProgram? {
        stateLock.lock()
        let pid = shellPid
        let foreground = hosted != nil ? hostedForeground : (masterFD >= 0 ? tcgetpgrp(masterFD) : 0)
        stateLock.unlock()
        guard pid > 0, foreground > 0 else { return nil }
        return TerminalProgram.identify(arguments: TerminalProcess.arguments(of: foreground))
    }

    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var count = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &count, nil, 0) == 0, count > 4, count <= 1024 * 1024 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        guard sysctl(&mib, UInt32(mib.count), &bytes, &count, nil, 0) == 0 else { return [] }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc < 65536 else { return [] }
        var index = 4
        while index < count && bytes[index] != 0 { index += 1 }
        while index < count && bytes[index] == 0 { index += 1 }
        var result: [String] = []
        // 只读 argv，不读取后面的环境变量；识别最多需要启动器和脚本路径。
        for _ in 0..<min(Int(argc), 24) {
            let start = index
            while index < count && bytes[index] != 0 { index += 1 }
            result.append(String(decoding: bytes[start..<index], as: UTF8.self)); index += 1
            if index >= count { break }
        }
        return result
    }

    var commandInputRevision: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }; return inputRevision
    }
    var shellIsForeground: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if hosted != nil { return shellPid > 0 && hostedForeground == getpgid(shellPid) }
        guard masterFD >= 0, shellPid > 0 else { return false }
        let foreground = tcgetpgrp(masterFD)
        return foreground > 0 && foreground == getpgid(shellPid)
    }

    var isPasswordInput: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if hosted != nil { return hostedPasswordInput }
        guard masterFD >= 0 else { return false }
        var attributes = termios()
        guard tcgetattr(masterFD, &attributes) == 0 else { return false }
        return attributes.c_lflag & tcflag_t(ECHO) == 0 && attributes.c_lflag & tcflag_t(ICANON) != 0
    }

    /// Called on the IO queue with each chunk read from the PTY.
    var onOutput: ((Data) -> Void)?
    /// Called on the IO queue once the PTY reaches EOF, after its last output
    /// chunk. The child exit notification may arrive before or after this.
    var onOutputEnd: (() -> Void)?
    /// Called exactly once, on the main queue, when the child exits. The code is
    /// the real exit status (ssh transport failures exit 255); nil when the
    /// child died to a signal.
    var onExit: ((Int32?) -> Void)?
    var onLoginTail: ((Data) -> Void)?
    var onRemotePTY: (() -> Void)?
    var onHostUnavailable: (() -> Void)?

    func startHosted(sessionID: String, executable: String, args: [String], environment: [String],
                     directory: String?, columns: UInt16, rows: UInt16, initialOutput: Data = Data(),
                     scrollbackBytes: Int = 128_000_000, attachOnly: Bool = false, completion: @escaping (Bool) -> Void) {
        let connection = TerminalSessionConnection()
        stateLock.lock(); hosted = connection; stateLock.unlock()
        connection.onLoginTail = { [weak self] in self?.onLoginTail?($0) }
        connection.onRemotePTY = { [weak self] in self?.onRemotePTY?() }
        connection.onOutput = { [weak self] in self?.onOutput?($0) }
        connection.onSnapshot = { [weak self] in self?.onSnapshot?($0) }
        connection.onCommand = { [weak self] in self?.onCommandState?($0, $1) }
        connection.onStatus = { [weak self, weak connection] pid, foreground, password in
            guard let self, let connection else { return }
            self.stateLock.lock()
            guard self.hosted === connection else { self.stateLock.unlock(); return }
            let passwordChanged = password != self.hostedPasswordInput
            self.shellPid = pid; self.hostedForeground = foreground; self.hostedPasswordInput = password
            self.stateLock.unlock()
            if passwordChanged { self.onPasswordPrompt?(password) }
        }
        connection.onInterruption = { [weak self] signal in
            if let signal {
                self?.sshInterruption = .failure(.signal, signal: signal)
            } else {
                guard let self else { return }
                self.stateLock.lock()
                self.shellPid = 0
                self.stateLock.unlock()
                DispatchQueue.main.async { [weak self] in self?.onHostUnavailable?() }
            }
        }
        connection.onExit = { [weak self, weak connection] code in
            guard let self, let connection else { return }
            self.stateLock.lock()
            guard self.hosted === connection else { self.stateLock.unlock(); return }
            self.shellPid = 0
            let isReported = self.exitReported; self.exitReported = true; self.stateLock.unlock()
            self.onOutputEnd?()
            if !isReported { DispatchQueue.main.async { self.onExit?(code) } }
        }
        connection.start(sessionID: sessionID, executable: executable, args: args, environment: environment,
            directory: directory, columns: columns, rows: rows, initialOutput: initialOutput,
            scrollbackBytes: scrollbackBytes, attachOnly: attachOnly) { [weak self, weak connection] ready in
                self?.reattached = connection?.didAttach ?? false
                completion(ready)
            }
    }

    func setHostedColors(_ colors: Data) {
        stateLock.lock(); let connection = hosted; stateLock.unlock()
        connection?.send("C", payload: colors)
    }

    /// 应用退出只关闭显示连接，PTY、shell 及子进程继续由 helper 持有。
    func detach() {
        stateLock.lock()
        exitReported = true
        let connection = hosted; hosted = nil; shellPid = 0
        stateLock.unlock()
        connection?.disconnect()
    }

    /// Forks a PTY and execs `executable` with the given (complete) environment.
    /// `directory` is `chdir`'d in the child before `execve`. The parent must
    /// pass a path that already exists.
    @discardableResult
    func start(
        executable: String,
        args: [String],
        environment: [String],
        directory: String? = nil,
        columns: UInt16 = 80,
        rows: UInt16 = 24
    ) -> Bool {
        stateLock.lock()
        let alreadyRunning = shellPid > 0
        stateLock.unlock()
        guard !alreadyRunning else { return false }

        // Build the C arrays before forking: the child must reach execve without
        // touching the Swift runtime or the allocator.
        var argv = ([executable] + args).map { strdup($0) } + [nil]
        var envp = environment.map { strdup($0) } + [nil]
        let directoryC: UnsafeMutablePointer<CChar>? = directory.flatMap { path in
            path.isEmpty ? nil : strdup(path)
        }
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1
        let pid = forkpty(&master, nil, nil, &size)

        if pid == 0 {
            // Child. forkpty made the slave the controlling terminal on stdin/
            // stdout/stderr. chdir, then exec. Do not allocate here.
            if let directoryC {
                _ = chdir(directoryC)
            }
            execve(executable, &argv, &envp)
            _exit(127)
        }

        for string in argv { free(string) }
        for string in envp { free(string) }
        if let directoryC { free(directoryC) }

        guard pid > 0, master >= 0 else {
            if master >= 0 { close(master) }
            return false
        }

        stateLock.lock()
        shellPid = pid
        masterFD = master
        stateLock.unlock()

        let read = DispatchSource.makeReadSource(fileDescriptor: master, queue: ioQueue)
        read.setEventHandler { [weak self] in self?.drainOutput() }
        read.setCancelHandler { close(master) }
        readSource = read
        read.activate()

        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        exit.setEventHandler { [weak self] in self?.handleChildExit() }
        exitSource = exit
        exit.activate()
        return true
    }

    /// Read the owned login shell at split time. Never infer a cwd from prompt
    /// text, a foreground subprocess, or a remote attach client's local process.
    var currentWorkingDirectory: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard shellPid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = MemoryLayout<proc_vnodepathinfo>.size
        guard proc_pidinfo(shellPid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(size)) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                let path = String(cString: $0)
                return path.hasPrefix("/") ? path : nil
            }
        }
    }

    /// Queues bytes for the child. Never blocks the caller.
    func write(_ data: Data) {
        stateLock.lock(); inputRevision &+= 1; let connection = hosted; stateLock.unlock()
        if let connection { connection.send("I", payload: data); return }
        writeQueue.async { [weak self] in
            self?.writeSynchronously(data)
        }
    }

    private func writeSynchronously(_ data: Data) {
        stateLock.lock()
        let fd = masterFD
        stateLock.unlock()
        guard fd >= 0, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let result = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if result > 0 {
                    written += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    func resize(columns: UInt16, rows: UInt16, widthPixels: UInt32, heightPixels: UInt32) {
        stateLock.lock()
        let connection = hosted
        let fd = masterFD
        stateLock.unlock()
        if let connection {
            connection.send("W", payload: TerminalSessionConnection.size(columns: columns, rows: rows, width: widthPixels, height: heightPixels))
            return
        }
        guard fd >= 0 else { return }
        var size = winsize(
            ws_row: rows,
            ws_col: columns,
            ws_xpixel: UInt16(min(widthPixels, UInt32(UInt16.max))),
            ws_ypixel: UInt16(min(heightPixels, UInt32(UInt16.max)))
        )
        // TIOCSWINSZ on the master delivers SIGWINCH to the foreground group.
        ioctl(fd, TIOCSWINSZ, &size)
    }

    /// Tears the process down without reporting an exit: a view being destroyed
    /// must not surface its own teardown as a session end. Interactive shells
    /// ignore SIGTERM, so this sends SIGHUP — the "terminal went away" signal
    /// shells exit on — and escalates to SIGKILL when a stuck foreground job
    /// holds the shell up.
    func terminate(preservingAttached: Bool = false, completion: @escaping () -> Void = {}) {
        stateLock.lock()
        exitReported = true
        if let connection = hosted {
            hosted = nil; shellPid = 0; stateLock.unlock()
            connection.terminate(preservingAttached: preservingAttached, completion: completion)
            return
        }
        let pid = shellPid
        shellPid = 0
        masterFD = -1
        stateLock.unlock()

        // Cancelling the read source closes the master fd (its cancel handler),
        // which alone hangs up most children.
        readSource?.cancel()
        readSource = nil
        exitSource?.cancel()
        exitSource = nil

        guard pid > 0 else { completion(); return }
        kill(pid, SIGHUP)
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            defer { completion() }
            for _ in 0..<20 {
                if waitpid(pid, &status, WNOHANG) != 0 { return }
                usleep(100_000)
            }
            kill(pid, SIGKILL)
            waitpid(pid, &status, 0)
        }
    }

    private func drainOutput() {
        stateLock.lock()
        let fd = masterFD
        stateLock.unlock()
        guard fd >= 0, let readSource else { return }

        // One read per event, sized to what the source reports as available.
        // Looping to EOF on a blocking PTY fd would park the IO queue — and
        // with it the cancel handler that terminate() is waiting on.
        var buffer = [UInt8](repeating: 0, count: max(Int(readSource.data), 4096))
        let count = read(fd, &buffer, buffer.count)
        if count > 0 {
            onOutput?(Data(buffer[..<count]))
            return
        }
        if count == 0 || (count < 0 && errno == EIO) {
            // The child closed its side. Output stops here; the exit watch
            // reports the actual termination.
            stateLock.lock()
            masterFD = -1
            stateLock.unlock()
            self.readSource?.cancel()
            self.readSource = nil
            onOutputEnd?()
        }
        // EINTR and transient errors: wait for the next event.
    }

    /// Report the child immediately; trailing PTY output may still be in flight.
    /// The EOF callback runs separately after those last bytes have been read.
    private func handleChildExit() {
        stateLock.lock()
        let pid = shellPid
        shellPid = 0
        stateLock.unlock()
        guard pid > 0 else { return }

        var status: Int32 = 0
        guard waitpid(pid, &status, 0) > 0 else { return }
        // WIFEXITED(status) && WEXITSTATUS(status); Darwin's macros are not
        // visible from Swift.
        let code: Int32? = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : nil

        stateLock.lock()
        let alreadyReported = exitReported
        exitReported = true
        stateLock.unlock()
        exitSource?.cancel()
        exitSource = nil
        guard !alreadyReported, let onExit else { return }
        DispatchQueue.main.async { onExit(code) }
    }

    deinit {
        terminate()
    }
}
