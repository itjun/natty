import AppKit
import CoreText
import GhosttyTerminal
import Quartz
import SwiftUI

enum TerminalDefaults {
    static let defaultFontSize = TerminalSettings.defaults.fontSize
    static let defaultFontFamily = TerminalSettings.defaults.fontFamily
    static let defaultFontWeight: Double = 0
    static let defaultLineSpacing: Double = 1
    static let minFontSize = TerminalSettings.minFontSize
    static let maxFontSize = TerminalSettings.maxFontSize
    static let symbolFallbackFamily = TerminalSettings.symbolFallbackFamily

    static func registerBundledFonts() {
        guard let url = Bundle.main.url(forResource: "SymbolsNerdFontMono-Regular", withExtension: "ttf") else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }
}

/// Persisted terminal typeface / size. Ghostty reads these on every surface refresh.
enum TerminalFontSettings {
    static let familyKey = TerminalSettings.fontFamilyKey
    static let sizeKey = TerminalSettings.fontSizeKey

    /// 已安装的常用字体优先展示。
    private static let preferredFamilies = [
        "SF Mono",
        "Menlo",
        "Monaco",
        "Maple Mono NF CN",
        "JetBrains Mono",
        "Fira Code",
        "Hack",
        "Source Code Pro",
        "IBM Plex Mono",
        "Cascadia Code",
        "Cascadia Mono",
        "PT Mono",
        "Andale Mono",
        "Courier New",
    ]

    static var family: String {
        TerminalSettings.load().fontFamily
    }

    static func previewFont(family: String, size: CGFloat) -> NSFont? {
        NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
    }

    /// Monospace-ish families for the settings picker, preferred names first.
    static func availableFamilies() -> [String] {
        let installed = Set(NSFontManager.shared.availableFontFamilies)
        var result: [String] = []
        var seen = Set<String>()

        func append(_ name: String) {
            guard !seen.contains(name) else { return }
            guard installed.contains(name), previewFont(family: name, size: 14) != nil else { return }
            if name == TerminalDefaults.symbolFallbackFamily { return }
            seen.insert(name)
            result.append(name)
        }

        for name in preferredFamilies {
            append(name)
        }

        for name in installed.sorted() where isLikelyMonospace(name) {
            append(name)
        }

        append(family)
        return result
    }

    private static func isLikelyMonospace(_ family: String) -> Bool {
        if family == TerminalDefaults.symbolFallbackFamily { return false }
        let lower = family.lowercased()
        if lower.contains("mono") || lower.contains("code") || lower.contains("consolas") {
            return true
        }
        if family == "Menlo" || family == "Monaco" || family == "Courier" || family == "Courier New" {
            return true
        }
        if let font = NSFontManager.shared.font(
            withFamily: family,
            traits: .fixedPitchFontMask,
            weight: 5,
            size: 12
        ), font.isFixedPitch {
            return true
        }
        return false
    }
}

@MainActor
enum GhosttyRuntime {
    /// Built with theme, appearance and terminal settings, so the launch-time apply calls change nothing.
    static let controller = LaunchSignpost.signposter.withIntervalSignpost("Ghostty Config") {
        let isDark = TerminalAppearance.stored().resolvesDark()
        let theme = TerminalThemePreferences.selected(isDark: isDark)
        let controller = TerminalController(
            configSource: GhosttyRuntime.appearanceConfigSource,
            theme: theme.configuration,
            terminalConfiguration: GhosttyRuntime.terminalConfiguration(settings: TerminalSettings.load())
        )
        controller.setColorScheme(theme.isDark ? .dark : .light)
        return controller
    }

    /// The two marker files make Ghostty treat light and dark as distinct themes, so the
    /// appearance switch reloads colors. The colors themselves come from `TerminalTheme`.
    static var appearanceConfigSource: TerminalController.ConfigSource {
        guard let light = Bundle.main.url(forResource: "TerminalLight", withExtension: "ghostty"),
              let dark = Bundle.main.url(forResource: "TerminalDark", withExtension: "ghostty") else {
            preconditionFailure("Missing bundled terminal appearance markers")
        }
        return .generated(TerminalConfiguration.default.rendered
            + "\ntheme = light:\(light.path),dark:\(dark.path)\n")
    }

    /// Called once at launch and again after any `TerminalSettings` value changes. Not per view update.
    /// Ghostty only re-renders when the generated configuration actually differs.
    static func applyTerminalSettings() {
        controller.setTerminalConfiguration(terminalConfiguration(settings: TerminalSettings.load()))
    }

    /// The engine package writes `ghostty-config-<UUID>.conf` for every applied configuration and removes
    /// the previous one itself, but the file in use when the app quits stays behind. Files older than
    /// this process are those leftovers; nothing else in the folder is touched.
    static func removeLeftoverConfigFiles() {
        let directory = TerminalController.managedConfigDirectory
        guard let started = GhosttyRuntime.processStartDate(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix("ghostty-config-") && name.hasSuffix(".conf") {
            let url = directory.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate else { continue }
            if modified < started {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func processStartDate() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        if sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) != 0 {
            return nil
        }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    static func applySelectedThemes() {
        applyColorSchemes(isDark: TerminalAppearance.stored().resolvesDark())
    }

    static func applyColorSchemes(isDark: Bool) {
        let theme = TerminalThemePreferences.selected(isDark: isDark)
        let issue = GhosttyRuntime.applyTheme(theme, interfaceIsDark: isDark)
        TerminalThemePreferences.shared.report(issue)
    }

    /// Validation precedes preference/UI changes; no surface or process is recreated.
    static func applyTheme(_ theme: TerminalThemeDescriptor, interfaceIsDark: Bool) -> String? {
        let dark = theme.isDark
        guard controller.applyTheme(theme.configuration, colorScheme: dark ? .dark : .light) else {
            return String(localized: "Could not apply theme. Your previous theme is still in use.")
        }
        SSHTerminalRegistry.applyAppearances(isDark: dark)
        return nil
    }

    /// 外壳统一管理背景透明度，文字和光标保持不透明。
    private static func terminalConfiguration(settings: TerminalSettings) -> TerminalConfiguration {
        let entries = settings.configEntries().filter { !TerminalSettings.presetColorKeys.contains($0.key) }
        return TerminalConfiguration { builder in
            // 整窗共用底板，Metal 负责文字与显式 ANSI 色块。
            builder.withBackgroundOpacity(0)
            for entry in entries {
                builder.withCustom(entry.key, entry.value)
            }
        }
    }

}

/// `ssh` copies `TERM` from its own environment onto the remote pty.
/// Keep that value at `xterm-256color` even if a caller passed something else.
private func sshChildEnvironment(_ commandEnvironment: [String]) -> [String] {
    var environment = commandEnvironment.filter {
        let key = $0.prefix(while: { $0 != "=" })
        return key != "TERM" && key != "COLORTERM" && key != "COLORFGBG"
            && !key.hasPrefix("TERM_PROGRAM") && key != "GHOSTTY_RESOURCES_DIR"
    }
    environment.append("TERM=xterm-256color")
    return environment
}

/// The command a terminal runs, kept so the same session can start it again after a disconnect.
struct TerminalLaunch: Equatable {
    var executable: String
    var args: [String]
    var environment: [String]
    var directory: String?
    /// Local shells only: `ShellIntegrationEnvironment` variables, applied after `sshChildEnvironment`.
    var shellIntegrationEnvironment: [String] = []
    var integratesRemoteShell = false
    var remoteDirectory: String? = nil
}

/// Owns one Ghostty session and the child process behind it. The process can be replaced
/// (reconnect) while the session, and with it the scrollback on screen, stays the same.
@MainActor
final class TerminalProcessHost {
    /// Holds the current process so the session's `@Sendable` closures can follow a replacement.
    private final class ProcessBox: @unchecked Sendable {
        var process = TerminalProcess()
        private let lock = NSLock()
        private var viewport: InMemoryTerminalViewport?
        func record(_ value: InMemoryTerminalViewport) {
            lock.lock(); viewport = value; lock.unlock()
        }
        func size() -> (columns: UInt16, rows: UInt16) {
            lock.lock(); defer { lock.unlock() }
            return (viewport?.columns ?? 80, viewport?.rows ?? 24)
        }
        /// Nil until the pane has reported a real grid.
        func reportedViewport() -> InMemoryTerminalViewport? {
            lock.lock(); defer { lock.unlock() }
            return viewport
        }
    }

    let session: InMemoryTerminalSession
    private let persistentSessionID: String?
    private let box = ProcessBox()
    private var launch: TerminalLaunch?
    private var initialLaunch: TerminalLaunch?
    private var startedAt: TimeInterval = 0
    private var hasStarted = false
    private var pendingInitialInput: Data?
    private var pendingRestoration: TerminalRestoration?
    /// The previous session's output is not on screen yet; its archive must not be overwritten.
    private(set) var isAwaitingHistoryReplay = false
    private var terminated = false
    private(set) var commandBridge: (any TerminalCommandBridge)?
    private(set) var remoteWorkingDirectory: String?
    private(set) var isRemote = false
    var onRemoteDirectory: ((String) -> Void)?
    /// Command start, name and finish from the remote shell integration.
    var onRemoteCommand: ((RemoteShellEvent) -> Void)?
    private var remotePreparation: Task<Void, Never>?
    private var cancelForwarding: (() -> Void)?
    private var isConnectionAttemptCancelled = false
    var holdsRestoredSSH = false
    var launchIntent: TerminalLaunchIntent = .new
    var onHostUnavailable: () -> Void = {}
    var permitsLaunch: @MainActor () async -> Bool = { true }
    var onSSHEvent: ((SSHSessionEvent) -> Void)?
    private var launchRevision = UUID()
    private var attachmentFailures = 0
    private var attachedAt: TimeInterval?
    private var attachmentRetry: Task<Void, Never>?
    private var isAttaching = false

    var process: TerminalProcess { box.process }

    /// Exit code and how long the process lived, in seconds.
    var onExit: ((Int32?, TimeInterval) -> Void)?

    init(sessionID: String? = nil) {
        persistentSessionID = sessionID
        let box = self.box
        session = InMemoryTerminalSession(
            write: { data in box.process.write(data) },
            resize: { viewport in
                // Ignore park/collapse sizes so a hidden tab never reflows the PTY to 1×1.
                guard viewport.columns >= 2, viewport.rows >= 2 else { return }
                box.record(viewport)
                box.process.resize(
                    columns: viewport.columns,
                    rows: viewport.rows,
                    widthPixels: viewport.widthPixels,
                    heightPixels: viewport.heightPixels
                )
            },
            suppressesPixelOnlyResizes: true
        )
    }

    func start(_ launch: TerminalLaunch, initialLaunch: TerminalLaunch? = nil, restoration: TerminalRestoration? = nil) {
        self.launch = launch
        self.initialLaunch = initialLaunch
        isRemote = launch.integratesRemoteShell
        pendingRestoration = restoration
        startWhenReady()
    }

    func startWhenReady() {
        guard !terminated, !isConnectionAttemptCancelled, session.hasAttachedSurface, !hasStarted, let launch else { return }
        hasStarted = true
        let revision = launchRevision
        if !holdsRestoredSSH, let persistentSessionID, TerminalSessionConnection.hasSession(persistentSessionID) {
            pendingRestoration = nil
            // 后台快照也必须等窗口布局完成，避免把原历史按临时窄网格导出。
            // 升级前已运行的 helper 同样走这里，不需要重启它持有的 shell/SSH。
            isAwaitingHistoryReplay = true
            Task { @MainActor [weak self] in
                await self?.waitForSettledViewport()
                guard let self else { return }
                self.isAwaitingHistoryReplay = false
                guard self.launchRevision == revision, !self.terminated, !self.isConnectionAttemptCancelled, self.process.shellPid == 0 else { return }
                self.startProcess(launch, attachOnly: true)
                self.initialLaunch = nil
            }
            return
        }
        guard let restoration = pendingRestoration else {
            startProcess(initialLaunch ?? launch)
            initialLaunch = nil
            return
        }
        pendingRestoration = nil
        guard let output = restoration.previousOutput else {
            session.receive(restoration.notice())
            startProcess(initialLaunch ?? launch)
            initialLaunch = nil
            return
        }
        // Replaying before the pane has its laid-out width soft-wraps long colored lines;
        // the later reflow keeps those background-filled wrap cells as stray bars.
        isAwaitingHistoryReplay = true
        Task { @MainActor [weak self] in
            await self?.waitForSettledViewport()
            guard let self else { return }
            self.isAwaitingHistoryReplay = false
            guard self.launchRevision == revision, !self.terminated, !self.isConnectionAttemptCancelled, self.process.shellPid == 0 else { return }
            self.session.receive(output)
            self.session.receive(restoration.notice())
            self.startProcess(self.initialLaunch ?? launch)
            self.initialLaunch = nil
        }
    }

    /// Returns once the reported grid has held for 200 ms, or after 1.5 s.
    /// Cancellation ends the wait early so the caller can still replay and start.
    private func waitForSettledViewport() async {
        var lastViewport: InMemoryTerminalViewport?
        var stablePolls = 0
        for _ in 0..<30 {
            let viewport = box.reportedViewport()
            if let viewport, viewport.columns == lastViewport?.columns, viewport.rows == lastViewport?.rows {
                stablePolls += 1
                if stablePolls >= 4 { return }
            } else {
                stablePolls = 0
            }
            lastViewport = viewport
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
        }
    }

    func sendInitialInput(_ text: String) {
        let data = Data(text.utf8)
        if process.shellPid > 0 { process.write(data) } else { pendingInitialInput = data }
    }

    /// Reconnects without repeating one-time input or startup commands.
    /// Nothing on screen is lost; the new connection continues below the old output.
    func restart(notice: String, intent: TerminalLaunchIntent = .manualReconnect) {
        guard let launch, !terminated else { return }
        launchRevision = UUID()
        let revision = launchRevision
        pendingInitialInput = nil
        initialLaunch = nil
        holdsRestoredSSH = false
        attachmentRetry?.cancel()
        attachmentRetry = nil
        attachmentFailures = 0
        attachedAt = nil
        launchIntent = intent
        isConnectionAttemptCancelled = false
        hasStarted = true
        if intent == .attachOnly || (launch.integratesRemoteShell && persistentSessionID.map(TerminalSessionConnection.hasSession) == true) {
            // 客户端断开时保留后台 SSH 和转发，不向仍在运行的 helper 发送终止帧。
            process.detach()
            commandBridge?.isPreserved = true
            cancelForwarding = nil
            startProcess(launch, attachOnly: true)
            return
        }
        guard process.isHosted else {
            process.terminate()
            session.receive("\r\n\u{1b}[2m— \(notice) —\u{1b}[0m\r\n")
            startProcess(launch)
            return
        }
        process.terminate { [weak self] in
            Task { @MainActor in
                guard let self, self.launchRevision == revision, !self.terminated, !self.isConnectionAttemptCancelled else { return }
                self.session.receive("\r\n\u{1b}[2m— \(notice) —\u{1b}[0m\r\n")
                self.startProcess(launch)
            }
        }
    }

    func cancelConnectionAttempt() {
        attachmentRetry?.cancel()
        isConnectionAttemptCancelled = true
        launchRevision = UUID()
        pendingInitialInput = nil
        initialLaunch = nil
        remotePreparation?.cancel()
        remotePreparation = nil
        if isAttaching || process.reattached {
            commandBridge?.isPreserved = true
            process.detach()
        } else {
            // 握手中的连接可能接回了原进程，不能提前清理它的转发或命令通道。
            if process.isHosted && attachedAt == nil {
                commandBridge?.isPreserved = true
            } else {
                cancelForwarding?()
            }
            process.terminate(preservingAttached: true)
        }
        cancelForwarding = nil
        commandBridge = nil
    }

    var lastLaunch: TerminalLaunch? { launch }

    /// The shell reports its current remote directory through the model. Remember the
    /// next authenticated SSH launch without sending anything to the current process.
    func updateLaunch(_ next: TerminalLaunch) { launch = next }

    func terminate(completion: @escaping () -> Void = {}) {
        terminated = true
        attachmentRetry?.cancel()
        remotePreparation?.cancel()
        remotePreparation = nil
        cancelForwarding?(); cancelForwarding = nil
        commandBridge = nil
        let persistentSessionID = persistentSessionID
        process.terminate {
            // A terminal may still be awaiting reattachment or have lost its client connection.
            if let persistentSessionID {
                TerminalSessionConnection.terminateDetached(persistentSessionID, completion: completion)
            } else {
                completion()
            }
        }
    }

    func updateHostedColors() {
        let interfaceIsDark = TerminalAppearance.stored().resolvesDark()
        let theme = TerminalThemePreferences.selected(isDark: interfaceIsDark)
        let colors = theme.palette
        var data = Data([theme.isDark ? 1 : 0])
        for hex in [colors.foreground, colors.background, colors.cursor] + colors.ansi {
            guard let color = RGBColor(ghosttyHex: hex) else { return }
            data.append(contentsOf: [color.red, color.green, color.blue].map { UInt8(clamping: Int(($0 * 255).rounded())) })
        }
        process.setHostedColors(data)
    }

    func detachForApplicationExit() {
        let isExistingSession = persistentSessionID.map { TerminalSessionConnection.hasSession($0) } ?? false
        guard process.isHosted || isExistingSession else { terminate(); return }
        terminated = true
        attachmentRetry?.cancel()
        remotePreparation?.cancel()
        commandBridge?.isPreserved = true
        cancelForwarding = nil
        process.detach()
    }

    // 本机通信失败不能证明子进程已退出。只接回相同 ID，不经过网络重连队列。
    private func retryAttachment() {
        guard !terminated, !isConnectionAttemptCancelled, let launch, attachmentRetry == nil else { return }
        initialLaunch = nil
        pendingInitialInput = nil
        isAttaching = true
        process.detach()
        commandBridge?.isPreserved = true
        cancelForwarding = nil
        if isRemote && attachmentFailures == 0 { onSSHEvent?(.starting(reattaching: true)) }
        if let attachedAt, ProcessInfo.processInfo.systemUptime - attachedAt >= SSHReconnectPolicy.stable {
            attachmentFailures = 0
        }
        attachedAt = nil
        let delays = [200, 750, 2000]
        guard persistentSessionID != nil, attachmentFailures < delays.count else {
            session.receive("\r\n" + String(localized: "Could not connect to the background terminal session.") + "\r\n")
            onHostUnavailable()
            return
        }
        let delay = delays[attachmentFailures]
        attachmentFailures += 1
        let revision = launchRevision
        attachmentRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, let self, self.launchRevision == revision else { return }
            self.attachmentRetry = nil
            self.startProcess(launch, attachOnly: true)
        }
    }

    private func startProcess(_ launch: TerminalLaunch, attachOnly: Bool = false) {
        guard !holdsRestoredSSH, !isConnectionAttemptCancelled, !terminated else { return }
        remotePreparation?.cancel()
        cancelForwarding?(); cancelForwarding = nil
        commandBridge = nil
        remoteWorkingDirectory = nil
        isRemote = launch.integratesRemoteShell
        let process = TerminalProcess()
        var tracker = RemoteDirectoryTracker()
        var classifier = SSHFailureClassifier()
        let remote = launch.integratesRemoteShell
        let attaching = attachOnly || launchIntent == .attachOnly || persistentSessionID.map(TerminalSessionConnection.hasSession) == true
        isAttaching = attaching
        attachedAt = nil
        if attaching && persistentSessionID == nil {
            retryAttachment()
            return
        }
        process.onHostUnavailable = { [weak self, weak process] in
            guard let self, let process, process === self.process else { return }
            self.retryAttachment()
        }
        if remote {
            Task { @MainActor [weak self, weak process] in
                guard let self, let process, process === self.process, !self.terminated, !self.isConnectionAttemptCancelled else { return }
                self.onSSHEvent?(.starting(reattaching: attaching))
            }
            // 握手附带的登录片段仅供错误分类，不能当作新输出、命令或目录通知。
            process.onLoginTail = { [weak self, weak process] data in
                classifier.receive(data, shell: false)
                if classifier.isPrompt {
                    Task { @MainActor in
                        guard let self, let process, self.process === process, !self.isConnectionAttemptCancelled else { return }
                        self.onSSHEvent?(.authentication)
                    }
                }
            }
            process.onRemotePTY = { [weak self, weak process] in
                classifier.receive(Data(), shell: true)
                Task { @MainActor in
                    guard let self, let process, self.process === process, !self.isConnectionAttemptCancelled else { return }
                    self.onSSHEvent?(.shell)
                }
            }
            process.onPasswordPrompt = { [weak self, weak process] entering in
                Task { @MainActor in
                    guard let self, let process, process === self.process else { return }
                    self.onSSHEvent?(entering ? .authentication : .authenticationEnded)
                }
            }
        }
        if let persistentSessionID { TerminalProgramStatus.shared.setWorking(false, sessionID: persistentSessionID) }
        process.onOutput = { [weak self, weak process, session] data in
            let events = tracker.receive(data)
            if remote {
                let wasPrompt = classifier.isPrompt
                let hadShell = classifier.hasShell
                classifier.receive(data, shell: tracker.hasPrompt || events.contains { if case .directory = $0 { return true }; return false })
                if (!hadShell && classifier.hasShell) || (!wasPrompt && classifier.isPrompt) {
                    let event: SSHSessionEvent = classifier.hasShell ? .shell : .authentication
                    Task { @MainActor in
                        guard let self, let process, process === self.process else { return }
                        self.onSSHEvent?(event)
                    }
                }
            }
            // 要赶在终端引擎回 DA 之前；Pi 收到 DA 就不再等这个回复。
            if events.contains(.programStatusQuery) { process?.write(Data("\u{1b}]7501;?\u{1b}\\".utf8)) }
            session.receive(data)
            for event in events where event != .programStatusQuery {
                Task { @MainActor [weak self, weak process] in
                    guard let self, let process, self.process === process else { return }
                    if case .directory(let path) = event {
                        self.remoteWorkingDirectory = path
                        self.onRemoteDirectory?(path)
                    } else {
                        self.onRemoteCommand?(event)
                    }
                }
            }
        }
        process.onSnapshot = { [weak self, weak process, session] data in
            session.receive(data)
            var snapshotTracker = RemoteDirectoryTracker()
            for case .directory(let path) in snapshotTracker.receive(data) {
                Task { @MainActor in
                    guard let self, let process, self.process === process else { return }
                    self.remoteWorkingDirectory = path
                    // 历史目录只供恢复路径使用，不能证明新 SSH 已完成认证。
                    if let id = self.persistentSessionID {
                        TerminalActivity.shared.model?.noteWorkingDirectory(path, forSession: id, live: false)
                    }
                }
            }
        }
        if let persistentSessionID {
            process.onCommandState = { [weak self, weak process] isRunning, command in
                Task { @MainActor in
                    guard let self, let process, self.process === process else { return }
                    RemoteShellStatus.shared.synchronize(isRunning: isRunning, command: command, sessionID: persistentSessionID)
                    if self.isRemote { TerminalProgramStatus.shared.update(nil, sessionID: persistentSessionID) }
                }
            }
        }
        process.onExit = { [weak self, weak process] code in
            guard let self, let process, process === self.box.process, !self.terminated, !self.isConnectionAttemptCancelled else { return }
            let lived = ProcessInfo.processInfo.systemUptime - self.startedAt
            if remote && (code == nil || code == 255) {
                let cause = classifier.interruption(code: code, elapsed: lived)
                self.onSSHEvent?(process.sshInterruption ?? .failure(cause, signal: nil))
            }
            self.onExit?(code, lived)
        }
        box.process = process
        startedAt = ProcessInfo.processInfo.systemUptime
        var environment = sshChildEnvironment(launch.environment)
        if !launch.shellIntegrationEnvironment.isEmpty {
            environment = ShellIntegrationEnvironment.merged(environment, overrides: launch.shellIntegrationEnvironment)
            if let bridge = LocalCommandBridge(sessionID: persistentSessionID) {
                commandBridge = bridge
                environment = environment.filter { !$0.hasPrefix("NATTY_QC_") } + bridge.environment
            }
        }
        if attaching, let persistentSessionID {
            pendingInitialInput = nil
            if launch.integratesRemoteShell, let bridge = RemoteCommandBridge(sessionID: persistentSessionID) {
                commandBridge = bridge
                if let arguments = RemoteShellIntegration.cancellationArguments(arguments: launch.args, socket: bridge.socketPath, token: bridge.token) {
                    restoreForwardingCancellation(arguments)
                }
            }
            spawn(process, launch: launch, arguments: launch.args, environment: environment, attachOnly: true)
            return
        }
        guard remote, let separator = launch.args.firstIndex(of: "--"), launch.args.indices.contains(separator + 1) else {
            spawn(process, launch: launch, arguments: launch.args, environment: environment)
            return
        }
        let alias = launch.args[separator + 1]
        let childEnvironment = environment
        remotePreparation = Task { [weak self, weak process] in
            let config = try? await SSHConfigurationResolver.shared.resolve(alias: alias, environment: childEnvironment)
            guard !Task.isCancelled, let self, let process, self.process === process,
                  !self.terminated, !self.isConnectionAttemptCancelled else { return }
            var arguments = launch.args
            if let config {
                self.onSSHEvent?(.configured(config))
                let explicit = TerminalActivity.shared.model?.host(alias)?.hasExplicitKeepalive ?? true
                arguments.insert(contentsOf: SSHConnectionSettings.options(config, automatic: self.launchIntent == .automaticRetry,
                                                                            hasExplicitKeepalive: explicit), at: 0)
            }
            // 只有主动新建的终端可以执行登录附带命令。手动重连也只打开普通 shell。
            switch self.launchIntent.loginOptions(for: config) {
            case .failure(let failure):
                self.onSSHEvent?(.failure(failure, signal: nil))
                self.onExit?(255, 0)
                return
            case .success(let options):
                arguments.insert(contentsOf: options, at: 0)
            }
            if let config, let resources = Bundle.main.resourcePath,
               let bridge = RemoteCommandBridge(sessionID: self.persistentSessionID) {
                let base = arguments
                let prepared = await Task.detached {
                    RemoteShellIntegration.prepare(arguments: base, environment: childEnvironment,
                                                   resources: resources, socket: bridge.socketPath, token: bridge.token,
                                                   ordinaryShell: !config.hasRemoteCommand)
                }.value
                guard !Task.isCancelled, self.process === process, !self.terminated, !self.isConnectionAttemptCancelled else { return }
                if let prepared {
                    self.commandBridge = bridge
                    self.restoreForwardingCancellation(prepared.cancelArguments)
                    arguments = prepared.arguments
                }
            }
            let isAllowed = await self.permitsLaunch()
            guard !Task.isCancelled, self.process === process, !self.terminated, !self.isConnectionAttemptCancelled else { return }
            guard isAllowed else {
                self.cancelForwarding = nil
                self.commandBridge = nil
                return
            }
            self.spawn(process, launch: launch, arguments: arguments, environment: childEnvironment)
        }
    }

    private func restoreForwardingCancellation(_ arguments: [String]) {
        cancelForwarding = {
            DispatchQueue.global().async {
                let cancel = Process()
                cancel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                cancel.arguments = arguments
                cancel.standardInput = FileHandle.nullDevice
                cancel.standardOutput = FileHandle.nullDevice; cancel.standardError = FileHandle.nullDevice
                try? cancel.run()
            }
        }
    }

    private func spawn(_ process: TerminalProcess, launch: TerminalLaunch, arguments: [String], environment: [String], attachOnly: Bool = false) {
        let size = box.size()
        if let persistentSessionID {
            // 新 PTY 的历史只进入终端解析器，不进入 shell 输入；接回已有会话时忽略它。
            session.waitForPendingOutput()
            let history = TerminalOutputStore.displayText(session.readScreenStyledText() ?? "")
                .replacingOccurrences(of: "\n", with: "\r\n")
            process.startHosted(sessionID: persistentSessionID, executable: launch.executable, args: arguments,
                environment: environment, directory: launch.directory, columns: size.columns, rows: size.rows,
                initialOutput: Data(history.utf8), scrollbackBytes: TerminalSettings.load().scrollbackLimitMB * 1_000_000,
                attachOnly: attachOnly) { [weak self, weak process] isReady in
                Task { @MainActor in
                    guard let self, let process, self.process === process, !self.terminated, !self.isConnectionAttemptCancelled else { return }
                    if isReady {
                        self.attachedAt = ProcessInfo.processInfo.systemUptime
                        if process.reattached { self.pendingInitialInput = nil }
                        if self.isRemote { self.onSSHEvent?(.ready(reattached: process.reattached)) }
                        self.updateHostedColors()
                        if let pending = self.pendingInitialInput { process.write(pending); self.pendingInitialInput = nil }
                    } else {
                        self.retryAttachment()
                    }
                }
            }
            return
        }
        process.start(executable: launch.executable, args: arguments, environment: environment, directory: launch.directory,
                      columns: size.columns, rows: size.rows)
        if isRemote { onSSHEvent?(.ready(reattached: false)) }
        if let pendingInitialInput {
            process.write(pendingInitialInput)
            self.pendingInitialInput = nil
        }
    }
}

/// Owns every live terminal view. A view is created the first time a window shows its session and
/// stays alive until the tab closes, so it can move between panes and windows without the ssh
/// process dying with a SwiftUI teardown.
@MainActor
enum SSHTerminalRegistry {
    private static var views: [String: SSHTerminalNSView] = [:]

    static func applyAppearances(isDark: Bool) {
        for view in views.values {
            view.applyTerminalAppearance(dark: isDark)
            view.processHost?.updateHostedColors()
        }
    }
    private static var directoryTimer: Timer?
    /// Session IDs are never reused, so a closed one must never get a terminal again.
    private static var closedIDs: Set<String> = []
    private static var cancelledConnectionIDs: Set<String> = []
    private static var isStoppingProcesses = false
    private static let pendingProcessStops = DispatchGroup()

    private static var monitorTicks = 0

    static func startMonitoring() {
        if directoryTimer == nil {
            directoryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    // Directories still reach the snapshot when the app resigns active or quits.
                    guard NSApp.isActive, NSApp.windows.contains(where: { $0.occlusionState.contains(.visible) }) else { return }
                    monitorTicks += 1
                    TerminalActivity.shared.model?.refreshLocalWorkingDirectories()
                    SSHTerminalRegistry.refreshPrograms(inspectingDetached: monitorTicks % 4 == 0)
                }
            }
            directoryTimer?.tolerance = 0.2
        }
    }

    /// The terminal for this session, made on first use. Nil once the session was destroyed:
    /// SwiftUI still updates a view that is on its way out, and that must not start a new process.
    static func view(for id: String, make: () -> SSHTerminalNSView) -> SSHTerminalNSView? {
        if let existing = views[id] {
            return existing
        }
        if isStoppingProcesses || closedIDs.contains(id) {
            return nil
        }
        let created = make()
        if cancelledConnectionIDs.remove(id) != nil { created.processHost?.cancelConnectionAttempt() }
        views[id] = created
        startMonitoring()
        return created
    }

    /// The tab closed. Ends the process and drops the view.
    static func destroy(_ id: String) {
        cancelledConnectionIDs.remove(id)
        guard closedIDs.insert(id).inserted else { return }
        TerminalSecureInput.shared.forget(id)
        let stops = pendingProcessStops
        stops.enter()
        let complete = { stops.leave() }
        if let view = views.removeValue(forKey: id) {
            if let host = view.processHost {
                host.terminate(completion: complete)
            } else {
                TerminalSessionConnection.terminateDetached(id, completion: complete)
            }
            TerminalProgramStatus.shared.update(nil, sessionID: id)
            TerminalProgramStatus.shared.setWorking(false, sessionID: id)
            view.removeFromSuperview()
        } else {
            TerminalSessionConnection.terminateDetached(id, completion: complete)
        }
    }

    static func focus(_ id: String) {
        DispatchQueue.main.async {
            guard let view = views[id], let window = view.window else { return }
            if let state = MainWindowManager.shared.state(for: window),
               state.presentation.filesVisible { return }
            if let host = view.superview as? TerminalHostView {
                host.requestFocus()
                return
            }
            window.makeFirstResponder(view)
        }
    }

    static func selectForCommandList(_ id: String) {
        // 命令行已接管键盘；随后分屏刷新选中状态时，终端无需再次请求焦点。
        let host = views[id]?.superview as? TerminalHostView
        host?.setFocusTarget(true, requestKeyboardFocus: false)
    }

    /// The shell's own cwd. Nil until the process is running, or after it exits.
    static func currentWorkingDirectory(for id: String) -> String? {
        views[id]?.processHost?.process.currentWorkingDirectory
    }

    static func processIdentity(for id: String) -> UUID? {
        views[id]?.processHost?.process.identity
    }

    private static var inspectingPrograms: Set<String> = []

    /// Sessions without a view are asked over a socket, so `inspectingDetached` comes less often.
    private static func refreshPrograms(inspectingDetached: Bool) {
        let processes = views.compactMap { id, view -> (String, TerminalProcess)? in
            guard view.processHost?.isRemote == false, let process = view.processHost?.process else { return nil }
            return (id, process)
        }
        let detached = inspectingDetached ? TerminalActivity.shared.model?.tabs ?? [] : []
        for tab in detached where tab.hasTerminal && !tab.exited && views[tab.sessionID] == nil {
            let id = tab.sessionID
            guard !inspectingPrograms.contains(id), TerminalSessionConnection.hasSession(id) else { continue }
            inspectingPrograms.insert(id)
            let inspector = TerminalSessionConnection()
            inspector.inspect(sessionID: id) { inspection in
                let reported = inspection?.command.flatMap { TerminalProgram.identify(command: $0) }
                let local = tab.isLocal ? inspection.flatMap {
                    TerminalProgram.identify(arguments: TerminalProcess.arguments(of: $0.foreground))
                } : nil
                let program = reported?.kind != .command && reported != nil ? reported : (local ?? reported)
                Task { @MainActor in
                    inspectingPrograms.remove(id)
                    guard views[id] == nil, !closedIDs.contains(id), let inspection else { return }
                    RemoteShellStatus.shared.synchronize(isRunning: inspection.isRunning, command: inspection.command, sessionID: id)
                    TerminalProgramStatus.shared.update(program, sessionID: id)
                }
            }
        }
        Task.detached(priority: .utility) {
            let programs = processes.map { ($0.0, $0.1.identity, $0.1.foregroundProgram) }
            await MainActor.run {
                for (id, identity, program) in programs where views[id]?.processHost?.process.identity == identity {
                    TerminalProgramStatus.shared.update(program, sessionID: id)
                }
            }
        }
    }

    static func detachProcessesForApplicationExit() {
        for view in views.values { view.processHost?.detachForApplicationExit() }
    }

    static func terminateProcessesForApplicationExit(sessionIDs: Set<String>) async {
        isStoppingProcesses = true
        directoryTimer?.invalidate()
        directoryTimer = nil
        for id in sessionIDs.union(views.keys) { destroy(id) }
        await withCheckedContinuation { continuation in
            pendingProcessStops.notify(queue: .main) { continuation.resume() }
        }
    }

    static func saveOutputForApplicationExit(tabs: [TerminalTab], store: TerminalOutputStore = .shared) throws {
        let terminals = tabs.filter(\.hasTerminal)
        for tab in terminals {
            guard let host = views[tab.sessionID]?.processHost, host.session.hasAttachedSurface,
                  !host.isAwaitingHistoryReplay else { continue }
            host.session.waitForPendingOutput()
            // Prefer the styled export so prompts and logs keep their colors; plain text is the fallback.
            if let styled = host.session.readScreenStyledText(), !styled.isEmpty {
                try store.save(styled, for: tab.id)
                continue
            }
            guard let output = host.session.readScreenText(maxRows: TerminalOutputStore.lineLimit, maxBytes: TerminalOutputStore.byteLimit) else { continue }
            try store.save(output.text, for: tab.id)
        }
        store.prune(keeping: Set(terminals.map(\.id)))
    }

    static func quickCommandReady(_ id: String) async -> Bool {
        guard let view = views[id], !view.hasMarkedText(), let host = view.processHost,
              !host.process.isPasswordInput, host.process.shellIsForeground, let bridge = host.commandBridge else { return false }
        let process = host.process, revision = host.process.commandInputRevision
        guard await bridge.query() else { return false }
        return views[id] === view && host.process === process && !view.hasMarkedText() && !process.isPasswordInput && host.process.shellIsForeground
            && host.process.commandInputRevision == revision
    }

    static func runQuickCommand(_ request: QuickCommandRunRequest, contextIsCurrent: () -> Bool) async throws {
        guard let id = request.context.sessionID, let view = views[id], !view.hasMarkedText(),
              let host = view.processHost, !host.process.isPasswordInput, host.process.shellIsForeground, let bridge = host.commandBridge,
              let directory = request.context.directory,
              (host.isRemote ? host.remoteWorkingDirectory : host.process.currentWorkingDirectory) == directory else { throw QuickCommandError.unavailable }
        let process = host.process, revision = host.process.commandInputRevision
        guard process.identity == request.context.processID else { throw QuickCommandError.changedTarget }
        guard await bridge.query(), views[id] === view, host.process === process, !view.hasMarkedText(),
              host.process.commandInputRevision == revision, !process.isPasswordInput, host.process.shellIsForeground else { throw QuickCommandError.unavailable }
        guard contextIsCurrent() else { throw QuickCommandError.changedTarget }
        let needsWakeup = try await bridge.run(id: request.id, script: request.currentShellCommand, expectedDirectory: directory)
        if needsWakeup {
            // Wake only the process that acknowledged this request. The socket
            // owns the command; this NUL merely lets ZLE accept it outside its
            // fd callback, so resize cannot redraw a prompt over running output.
            guard host.process === process, !process.isPasswordInput, views[id] === view else { throw QuickCommandError.uncertain }
            process.write(Data([0]))
        }
    }

    /// Text typed at the prompt as a paste. False when the view is gone.
    @discardableResult
    static func paste(_ text: String, into id: String) -> Bool {
        guard let view = views[id] else { return false }
        view.window?.makeFirstResponder(view)
        return view.paste(text: text)
    }

    /// 公共指令只走文本粘贴；换行文本沿用已有的粘贴确认。
    @discardableResult
    static func pasteLibraryText(_ text: String, into id: String) -> Bool {
        guard let view = views[id], let process = view.processHost?.process, !process.isPasswordInput else { return false }
        view.window?.makeFirstResponder(view)
        guard text.contains("\n") || text.contains("\r") else { return view.paste(text: text) }
        view.confirmTextPaste(text) { [weak view] allow in
            guard allow, let view, view.processHost?.process === process, !process.isPasswordInput else { return }
            _ = view.paste(text: text)
        }
        return true
    }

    /// The terminal's window, for sheets and progress shown over it.
    static func window(for id: String) -> NSWindow? {
        views[id]?.window
    }

    static func hasRunningCommand(_ id: String) -> Bool {
        guard let host = views[id]?.processHost else { return false }
        return host.isRemote || !host.process.shellIsForeground
    }

    static func automationView(_ id: String) -> SSHTerminalNSView? { views[id] }

    static func cancelConnectionAttempt(_ id: String) {
        if let host = views[id]?.processHost { host.cancelConnectionAttempt() }
        else if !closedIDs.contains(id) { cancelledConnectionIDs.insert(id) }
    }

    /// 重新连接时只使用原始登录参数，未挂载时由模型安排下次启动。
    @discardableResult
    static func restart(_ id: String, notice: String, intent: TerminalLaunchIntent = .manualReconnect) -> Bool {
        cancelledConnectionIDs.remove(id)
        guard let host = views[id]?.processHost else { return false }
        host.restart(notice: notice, intent: intent)
        return true
    }
}

@MainActor
enum TerminalCloseMenu {
    static func item(action: Selector, target: AnyObject) -> NSMenuItem {
        TerminalCloseMenu.item(
            title: String(localized: "Close Terminal"),
            action: action,
            target: target
        )
    }

    /// Red menu title, same treatment as Close Terminal.
    static func item(title: String, action: Selector, target: AnyObject) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        FamilyMenuPresenter.styleDestructiveTitle(item)
        return item
    }
}

final class SSHTerminalNSView: AppTerminalView {
    var onFocus: (() -> Void)?
    var onClose: (() -> Void)?
    var onRevealFiles: (() -> Void)?
    var paneMenuItems: () -> [FamilyMenuItem] = { [] }
    /// Split Right / Split Down from the context menu: another session like this one beside it.
    var onSplit: ((SplitEdge) -> Void)?
    /// Finder files dropped on a split, New Tab, or transfer circle.
    var onFileDrop: (([URL], DropZone) -> Void)?
    var canDropQuickCommand: (UUID) -> Bool = { _ in false }
    var onQuickCommandDrop: (UUID) -> Bool = { _ in false }
    /// The session runs over ssh: the transfer circle uploads instead of copying.
    var dropIsRemote = false
    var appliedDarkAppearance: Int?
    weak var attachedSurface: TerminalSurface? {
        didSet { if attachedSurface != nil { processHost?.startWhenReady() } }
    }
    /// `TerminalTab.sessionID` this terminal was made for. The find bar is keyed by it.
    var sessionID: String?
    /// Strong: the view is the only owner. The session keeps the process alive on its own, so a weak
    /// reference here drops the host silently and exits, restarts, and cwd lookups stop working.
    var processHost: TerminalProcessHost?
    /// Set as `delegate` once, when the terminal is made. `delegate` is weak, so the view keeps it alive.
    let eventRelay = TerminalEventRelay()
    /// Subview rather than SwiftUI: the metal layer covers any SwiftUI view placed over the terminal.
    private let bellBorder = TerminalOverlayView()
    private let linkBanner = TerminalLinkBanner()
    private let dropHighlight = TerminalOverlayView()
    private let dropOverlay = DropZoneOverlay()
    private var quickLookURLs: [URL] = []
    /// The engine asked for a pointing hand over a link. Other shapes keep the arrow this view always had.
    private var showsLinkCursor = false
    private var gestureIsLocal = false
    /// The right button went down to a program that reads the mouse, so the release goes there too.
    private var rightClickToProgram = false
    private var locallyConsumedKeyCode: UInt16?

    /// Keep the native terminal's explicit appearance in sync without rebuilding its surface.
    /// The surrounding SwiftUI pane continues to inherit the application's appearance.
    func applyTerminalAppearance(dark: Bool) {
        let signature = dark ? 1 : 0
        guard appliedDarkAppearance != signature else { return }
        appliedDarkAppearance = signature
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        controller?.setColorScheme(dark ? .dark : .light)
    }


    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        FocusedTerminal.shared.refreshSoon()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        FocusedTerminal.shared.refreshSoon()
        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        FocusedTerminal.shared.refreshSoon()
    }

    override func keyDown(with event: NSEvent) {
        locallyConsumedKeyCode = nil
        hidePointerWhileTyping(event)
        if hasMarkedText() {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers.contains(.command) || modifiers.contains(.control) { return }
            super.keyDown(with: event)
            return
        }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option, .shift])
        if !modifiers.isEmpty,
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            locallyConsumedKeyCode = event.keyCode
            return
        }
        if let payload = Self.ptyBytes(forMacEditingKey: event) {
            processHost?.session.sendInput(Data(payload.utf8))
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if locallyConsumedKeyCode == event.keyCode {
            locallyConsumedKeyCode = nil
            return
        }
        super.keyUp(with: event)
    }

    func flashBellBorder(color: NSColor) {
        if bellBorder.superview !== self {
            bellBorder.frame = bounds
            bellBorder.autoresizingMask = [.width, .height]
            addSubview(bellBorder)
        }
        guard let layer = bellBorder.layer else { return }
        layer.backgroundColor = color.withAlphaComponent(0.10).cgColor
        layer.opacity = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Theme.PaneStyle.bellFlashDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "bellFlash")
    }

    /// Nil when the pointer left the link.
    func showHoverLink(_ url: String?) {
        guard let url, !url.isEmpty else {
            linkBanner.removeFromSuperview()
            return
        }
        if linkBanner.superview !== self {
            addSubview(linkBanner)
        }
        let chrome = WindowChrome.resolve(isDark: AppearanceDriver.shared.isDark)
        linkBanner.show(
            url,
            background: NSColor(chrome.elevated),
            text: NSColor(chrome.secondary),
            in: bounds
        )
    }

    /// Internal command drags never enter the terminal's text/file paste path.
    func acceptsQuickCommand(_ id: UUID) -> Bool {
        guard let sessionID, TerminalActivity.shared.isOnScreen(sessionID: sessionID) else { return false }
        return canDropQuickCommand(id)
    }

    func highlightQuickCommand(_ id: UUID?) {
        showDropHighlight(id.map { acceptsQuickCommand($0) } ?? false)
    }

    @discardableResult
    func dropQuickCommand(_ id: UUID) -> Bool {
        highlightQuickCommand(nil)
        guard acceptsQuickCommand(id) else { return false }
        return onQuickCommandDrop(id)
    }

    // MARK: Dropping files

    /// Finder files, or plain text. Tab drags between panes track the mouse themselves and put
    /// nothing on a pasteboard, so they never reach these methods.
    static let dropTypes: [NSPasteboard.PasteboardType] = [.fileURL, .string]

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsDrop(sender) else { return [] }
        trackDrop(sender)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsDrop(sender) else { return [] }
        trackDrop(sender)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        endDropFeedback()
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        endDropFeedback()
    }

    /// Finder files go to the circle under the mouse. Plain text, and Insert Path, become escaped
    /// paths typed at the prompt like any text, so the same works in an ssh session. The paste path
    /// skips paste protection, as Ghostty's drop does.
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let zone = dropOverlay.superview === self ? dropOverlay.zone(at: sender.draggingLocation) : nil
        endDropFeedback()
        guard acceptsDrop(sender) else { return false }
        let pasteboard = sender.draggingPasteboard
        if let urls = droppedFiles(pasteboard) {
            return drop(urls, on: zone ?? .insertPath)
        }
        guard let string = pasteboard.string(forType: .string), !string.isEmpty else { return false }
        window?.makeFirstResponder(self)
        return paste(text: string)
    }

    private func droppedFiles(_ pasteboard: NSPasteboard) -> [URL]? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
              !urls.isEmpty else { return nil }
        return urls
    }

    private func drop(_ urls: [URL], on zone: DropZone) -> Bool {
        switch zone {
        case .insertPath:
            window?.makeFirstResponder(self)
            return paste(text: ShellEscape.dropText(paths: urls.map(\.path)))
        case .openInPlace:
            window?.makeFirstResponder(self)
            var isDirectory: ObjCBool = false
            if urls.count == 1, FileManager.default.fileExists(atPath: urls[0].path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                guard let process = processHost?.process else { return false }
                process.write(Data("cd \(ShellEscape.escape(urls[0].path))\r".utf8))
                return true
            }
            showQuickLook(urls)
            return true
        case .splitLeft, .splitRight, .newTab, .transfer:
            guard let onFileDrop else { return false }
            onFileDrop(urls, zone)
            return true
        }
    }

    private func trackDrop(_ sender: any NSDraggingInfo) {
        guard droppedFiles(sender.draggingPasteboard) != nil else {
            showDropHighlight(true)
            return
        }
        if dropOverlay.superview !== self {
            dropOverlay.frame = bounds
            dropOverlay.autoresizingMask = [.width, .height]
            dropOverlay.configure(transfer: onFileDrop != nil, remote: dropIsRemote)
            addSubview(dropOverlay)
        }
        dropOverlay.highlight(dropOverlay.zone(at: sender.draggingLocation))
    }

    private func endDropFeedback() {
        showDropHighlight(false)
        dropOverlay.highlight(nil)
        dropOverlay.removeFromSuperview()
    }

    /// The panel asks the responder chain for its data source; this view is first responder here.
    private func showQuickLook(_ urls: [URL]) {
        quickLookURLs = urls
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, (panel.currentController as AnyObject?) === self {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        !quickLookURLs.isEmpty
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        quickLookURLs = []
    }

    /// A tab that is not shown keeps its view, invisible, under the visible panes.
    private func acceptsDrop(_ sender: any NSDraggingInfo) -> Bool {
        guard let types = sender.draggingPasteboard.types,
              !Set(types).isDisjoint(with: SSHTerminalNSView.dropTypes) else { return false }
        guard let sessionID else { return false }
        return TerminalActivity.shared.isOnScreen(sessionID: sessionID)
    }

    private func showDropHighlight(_ visible: Bool) {
        guard visible else {
            dropHighlight.removeFromSuperview()
            return
        }
        if dropHighlight.superview !== self {
            dropHighlight.frame = bounds
            dropHighlight.autoresizingMask = [.width, .height]
            addSubview(dropHighlight)
        }
        let accent = NSColor(WindowChrome.resolve(isDark: AppearanceDriver.shared.isDark).accent)
        dropHighlight.layer?.backgroundColor = accent.withAlphaComponent(Theme.PaneStyle.dropHighlightFillOpacity).cgColor
    }

    func applyMouseShape(_ shape: TerminalMouseShape) {
        if shape == .pointer {
            NSCursor.pointingHand.set()
            showsLinkCursor = true
        } else if showsLinkCursor {
            NSCursor.arrow.set()
            showsLinkCursor = false
        }
    }

    /// `mouse-hide-while-typing` is not handled by the engine in this host. ⌘ and ⌃ combinations are
    /// shortcuts, not typing, and keep the pointer.
    private func hidePointerWhileTyping(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !modifiers.isDisjoint(with: [.command, .control]) {
            return
        }
        if UserDefaults.standard.bool(forKey: TerminalSettings.mouseHideWhileTypingKey) {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    private static func ptyBytes(forMacEditingKey event: NSEvent) -> String? {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let commandOnly = modifiers.contains(.command)
            && modifiers.isDisjoint(with: [.option, .control])
        let optionOnly = modifiers.contains(.option)
            && modifiers.isDisjoint(with: [.command, .control])
        if commandOnly {
            switch event.keyCode {
            case 51: return "\u{15}"
            case 123: return "\u{01}"
            case 124: return "\u{05}"
            case 117: return "\u{0b}"
            default: break
            }
        }
        if optionOnly {
            switch event.keyCode {
            case 51: return "\u{1b}\u{7f}"
            case 123: return "\u{1b}b"
            case 124: return "\u{1b}f"
            case 117: return "\u{1b}d"
            default: break
            }
        }
        return nil
    }

    private func isSelectionGesture(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.shift)
    }

    private func routedMouseEvent(_ event: NSEvent) -> NSEvent {
        guard isMouseCaptured else { return event }
        return gestureIsLocal ? event.addingShiftModifier() : event.removingShiftModifier()
    }

    override func mouseDown(with event: NSEvent) {
        gestureIsLocal = isSelectionGesture(event) || !isMouseCaptured
        super.mouseDown(with: routedMouseEvent(event))
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: routedMouseEvent(event))
    }

    override func mouseUp(with event: NSEvent) {
        defer { gestureIsLocal = false }
        super.mouseUp(with: routedMouseEvent(event))
    }

    /// A program that reads the mouse (vim, tmux, htop) gets the right button, as in Ghostty.
    override func rightMouseDown(with event: NSEvent) {
        if isMouseCaptured {
            rightClickToProgram = true
            super.rightMouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
    }

    override func rightMouseUp(with event: NSEvent) {
        if rightClickToProgram {
            rightClickToProgram = false
            super.rightMouseUp(with: event)
            return
        }
        FamilyMenuPresenter.shared.show(contextMenu(), with: event, for: self)
    }

    /// ⌃-click asks here before any mouse event; a program that reads the mouse keeps that click.
    override func menu(for event: NSEvent) -> NSMenu? {
        if isMouseCaptured { return nil }
        FamilyMenuPresenter.shared.show(contextMenu(), with: event, for: self)
        return nil
    }

    override func showSelectionContextMenu(with event: NSEvent) {
        FamilyMenuPresenter.shared.show(contextMenu(), with: event, for: self)
    }

    /// The engine shows this for a right-click over a selection while a program reads the mouse.
    override func selectionContextMenu() -> NSMenu {
        contextMenu()
    }

    /// Each item shows its current shortcut from `AppShortcuts`; ⌘C / ⌘V are fixed in this view.
    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.allowsContextMenuPlugIns = false
        menu.delegate = self
        var selection: String?
        if attachedSurface?.hasSelection() == true,
           let text = attachedSurface?.readSelection(),
           !text.isEmpty {
            selection = text
        }
        let copy = makeItem(String(localized: "Copy"), #selector(copySelectionFromMenu(_:)))
        SSHTerminalNSView.showChord(KeyChord(key: "c", modifiers: .command), on: copy)
        copy.isEnabled = selection != nil
        menu.addItem(copy)
        if let selection, let url = Self.firstURL(in: selection) {
            let open = makeItem(String(localized: "Open Link"), #selector(openLinkFromMenu(_:)))
            open.representedObject = url
            menu.addItem(open)
            let copyLink = makeItem(String(localized: "Copy Link Address"), #selector(copyLinkFromMenu(_:)))
            copyLink.representedObject = url
            menu.addItem(copyLink)
        }
        let paste = makeItem(String(localized: "Paste"), #selector(performPaste(_:)))
        SSHTerminalNSView.showChord(KeyChord(key: "v", modifiers: .command), on: paste)
        menu.addItem(paste)
        menu.addItem(makeItem(.selectAll, #selector(selectAllFromMenu(_:))))
        menu.addItem(.separator())
        menu.addItem(makeItem(.find, #selector(findFromMenu(_:))))
        menu.addItem(makeItem(.clearScreen, #selector(clearScreenFromMenu(_:))))
        menu.addItem(.separator())
        let paneItems = paneMenuItems()
        if paneItems.isEmpty {
            let files = makeItem(String(localized: "Open Files"), #selector(revealFilesFromMenu(_:)))
            files.isEnabled = onRevealFiles != nil
            menu.addItem(files)
        } else {
            for command in paneItems { menu.addItem(makePaneItem(command)) }
        }
        return menu
    }

    /// Keep native menu items targeted at this terminal so AppKit's plugin filter
    /// and the selection-context-menu path retain the same command model.
    private func makePaneItem(_ command: FamilyMenuItem) -> NSMenuItem {
        if command.isSeparator { return .separator() }
        let item = command.destructive
            ? TerminalCloseMenu.item(title: command.title, action: #selector(performPaneAction(_:)), target: self)
            : makeItem(command.title, #selector(performPaneAction(_:)))
        item.image = command.image
        if command.image != nil { FamilyMenuPresenter.forceMenuImageVisible(item) }
        item.isEnabled = command.enabled
        item.state = command.checked ? .on : .off
        item.keyEquivalent = command.key
        item.keyEquivalentModifierMask = command.modifiers
        item.representedObject = command
        if !command.children.isEmpty {
            let submenu = NSMenu(title: command.title)
            submenu.autoenablesItems = false
            submenu.allowsContextMenuPlugIns = false
            submenu.delegate = self
            for child in command.children { submenu.addItem(makePaneItem(child)) }
            item.submenu = submenu
        }
        return item
    }

    @objc private func performPaneAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? FamilyMenuItem, command.enabled else { return }
        command.action()
    }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func makeItem(_ shortcut: AppShortcutID, _ action: Selector) -> NSMenuItem {
        let item = makeItem(shortcut.title, action)
        SSHTerminalNSView.showChord(AppShortcuts.chord(for: shortcut), on: item)
        return item
    }

    private static func showChord(_ chord: KeyChord, on item: NSMenuItem) {
        if chord.isUnbound {
            return
        }
        item.keyEquivalent = chord.key
        item.keyEquivalentModifierMask = chord.menuModifierMask
    }

    @objc private func findFromMenu(_: Any?) {
        window?.makeFirstResponder(self)
        TerminalFind.shared.showFindBar()
    }

    @objc private func clearScreenFromMenu(_: Any?) {
        performBindingAction("clear_screen")
    }

    @objc private func revealFilesFromMenu(_: Any?) { onRevealFiles?() }

    @objc private func splitRightFromMenu(_: Any?) {
        onSplit?(.right)
    }

    @objc private func splitDownFromMenu(_: Any?) {
        onSplit?(.bottom)
    }

    @objc private func openLinkFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copyLinkFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    @objc private func copySelectionFromMenu(_: Any?) {
        copyLocalSelection()
    }

    @discardableResult
    private func copyLocalSelection() -> Bool {
        guard let selection = attachedSurface?.readSelection(), !selection.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(selection, forType: .string)
    }

    static func firstURL(in text: String) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        guard let match = detector?.firstMatch(in: text, range: range),
              let url = match.url,
              url.scheme == "http" || url.scheme == "https"
        else { return nil }
        return url
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            if attachedSurface?.hasSelection() == true {
                locallyConsumedKeyCode = event.keyCode
                copyLocalSelection()
            } else {
                keyDown(with: event)
            }
            return true
        }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            pastePlainText()
            return true
        }
        if !modifiers.isDisjoint(with: [.command, .control, .option, .shift]),
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            locallyConsumedKeyCode = event.keyCode
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc private func performPaste(_: Any?) {
        pastePlainText()
    }

    /// The standard `selectAll:` action makes macOS add a system icon to the menu item.
    @objc private func selectAllFromMenu(_ sender: Any?) {
        selectAll(sender)
    }

    @objc private func closeTerminalFromMenu(_: Any?) {
        onClose?()
    }

    /// Goes through Ghostty's paste binding so `clipboard-paste-protection` applies: an unsafe paste
    /// comes back as a confirmation request (`Coordinator.terminalDidRequestClipboardConfirmation`).
    private func pastePlainText() {
        performBindingAction("paste_from_clipboard")
    }

    /// Asks before an unsafe paste. The contents only reach the shell after the user allows it.
    func confirmPaste(_ request: TerminalClipboardConfirmationRequest) {
        confirmTextPaste(request.contents) { request.respond(allow: $0) }
    }

    func confirmTextPaste(_ text: String, completion: @escaping (Bool) -> Void) {
        guard let window else {
            completion(false)
            return
        }
        let alert = FamilyAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Paste text that may run commands?")
        alert.informativeText = String(
            format: String(localized: "The text contains line breaks, so pasting it can run commands right away:\n\n%@"),
            SSHTerminalNSView.pastePreview(text)
        )
        alert.addButton(withTitle: String(localized: "Paste"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { response in
            completion(response == .alertFirstButtonReturn)
        }
    }

    /// The first few lines, each cut short, so a long paste still fits in the alert.
    static func pastePreview(_ text: String) -> String {
        let maxLines = 6
        let maxLineLength = 80
        let lines = text.components(separatedBy: .newlines)
        var preview: [String] = []
        for line in lines.prefix(maxLines) {
            if line.count > maxLineLength {
                preview.append(String(line.prefix(maxLineLength)) + "…")
            } else {
                preview.append(line)
            }
        }
        if lines.count > maxLines {
            preview.append(String(format: String(localized: "…and %lld more lines"), lines.count - maxLines))
        }
        return preview.joined(separator: "\n")
    }
}

extension SSHTerminalNSView: FamilyModalFocusRestoring {
    var canRestoreModalFocus: Bool {
        !isHiddenOrHasHiddenAncestor && (superview as? TerminalHostView)?.canFocus() != false
    }
}

private extension NSEvent {
    func addingShiftModifier() -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: locationInWindow,
            modifierFlags: modifierFlags.union(.shift),
            timestamp: timestamp,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: pressure
        ) ?? self
    }

    func removingShiftModifier() -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: locationInWindow,
            modifierFlags: modifierFlags.subtracting(.shift),
            timestamp: timestamp,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: pressure
        ) ?? self
    }
}

/// Decoration drawn inside a terminal view. Clicks and hovers go through to the terminal.
final class TerminalOverlayView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The URL under the pointer, bottom left of the terminal, cut in the middle when long.
final class TerminalLinkBanner: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Theme.Radius.row
        label.font = .systemFont(ofSize: Theme.PaneStyle.linkBannerFontSize)
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
        autoresizingMask = [.maxXMargin, .maxYMargin]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ url: String, background: NSColor, text: NSColor, in container: NSRect) {
        layer?.backgroundColor = background.cgColor
        label.textColor = text
        label.stringValue = url
        let paddingX = Theme.Space.s
        let paddingY = Theme.Space.xs / 2
        let margin = Theme.Space.xs
        let natural = label.intrinsicContentSize
        let maxWidth = max(container.width * Theme.PaneStyle.linkBannerMaxWidthRatio, paddingX * 2)
        let width = min(natural.width + paddingX * 2, maxWidth)
        let height = natural.height + paddingY * 2
        frame = NSRect(x: margin, y: margin, width: width, height: height)
        label.frame = NSRect(x: paddingX, y: paddingY, width: width - paddingX * 2, height: natural.height)
    }
}

/// Plain container that hosts the registry's terminal view for one session. SwiftUI may create and
/// destroy containers freely; the terminal inside is only detached, never terminated here.
final class TerminalHostView: NSView {
    var sessionID: String?
    /// Read the live selection when the deferred request runs, before SwiftUI has
    /// necessarily updated every other pane's representable.
    var canFocus: () -> Bool = { true }
    private var isFocusTarget = false
    private var focusPending = false
    private var focusScheduled = false
    private var isDividerResizing = false

    /// 拖动分隔区时只缩放已有画面，松手再更新终端网格，避免逐像素等待 Metal 重绘。
    func beginDividerResize() {
        guard !isDividerResizing else { return }
        isDividerResizing = true
    }

    func endDividerResize() {
        guard isDividerResizing else { return }
        isDividerResizing = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for terminal in subviews.compactMap({ $0 as? SSHTerminalNSView }) {
            terminal.layer?.setAffineTransform(.identity)
            if terminal.frame != bounds { terminal.frame = bounds }
        }
        CATransaction.commit()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard isDividerResizing else {
            super.resizeSubviews(withOldSize: oldSize)
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for terminal in subviews.compactMap({ $0 as? SSHTerminalNSView }) {
            let size = terminal.frame.size
            guard size.width > 0, size.height > 0 else { continue }
            // AppKit 的 backing layer 以原点为锚点；额外补偿中心位移会把画面
            // 推离边框，缩小时露出空隙、放大时裁掉内容。
            terminal.layer?.setAffineTransform(CGAffineTransform(
                scaleX: bounds.width / size.width, y: bounds.height / size.height))
        }
        CATransaction.commit()
    }

    func setFocusTarget(_ selected: Bool, requestKeyboardFocus: Bool = true) {
        if !selected || !requestKeyboardFocus { focusPending = false }
        else if !isFocusTarget { focusPending = true }
        isFocusTarget = selected
        scheduleFocus()
    }

    func requestFocus() {
        guard isFocusTarget else { return }
        focusPending = true
        // Registry calls this outside SwiftUI updates. Preserve its queue ordering
        // for commands such as Find that act on the newly focused terminal next.
        fulfillFocus()
        scheduleFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        if let window {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification,
                         FamilyModalPresentation.didCloseNotification] {
                center.addObserver(self, selector: #selector(focusOpportunity), name: name, object: window)
            }
            for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                center.addObserver(self, selector: #selector(windowVisibilityChanged), name: name, object: window)
            }
            if isFocusTarget { focusPending = true }
        }
        syncTerminalSurfaceVisibility()
        scheduleFocus()
    }

    override func layout() {
        super.layout()
        scheduleFocus()
    }

    @objc private func focusOpportunity(_ notification: Notification) { scheduleFocus() }

    @objc private func windowVisibilityChanged(_ notification: Notification) {
        syncTerminalSurfaceVisibility()
    }

    private func syncTerminalSurfaceVisibility() {
        let isVisible = window != nil && !isHiddenOrHasHiddenAncestor && window?.isMiniaturized != true
        for terminal in subviews.compactMap({ $0 as? SSHTerminalNSView }) {
            terminal.setSurfaceVisible(isVisible)
        }
    }

    private func scheduleFocus() {
        guard focusPending, !focusScheduled else { return }
        focusScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focusScheduled = false
            self.fulfillFocus()
        }
    }

    private func fulfillFocus() {
        guard focusPending, isFocusTarget else { return }
        guard canFocus() else { focusPending = false; return }
        guard !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0,
              let window, window.isKeyWindow, window.attachedSheet == nil,
              window.childWindows?.contains(where: { $0 is FamilyModalWindow && $0.isVisible }) != true,
              let terminal = subviews.first(where: { $0 is SSHTerminalNSView }) as? SSHTerminalNSView else { return }
        // Consume before onFocus publishes model changes. Later layout/theme/output
        // updates must leave deliberate focus in Find, Rename, or a file input alone.
        focusPending = false
        if window.firstResponder !== terminal, !window.makeFirstResponder(terminal) {
            focusPending = true
        }
    }

    /// SwiftUI opacity/accessibility modifiers do not consistently hide an embedded
    /// AppKit terminal view. Hide the native subtree without detaching it or
    /// changing its last layout size, so the same terminal and process stay alive.
    func setPresented(_ presented: Bool) {
        if !presented, let window, let responder = window.firstResponder as? NSView,
           responder === self || responder.isDescendant(of: self) {
            // 隐藏前先释放焦点，避免 AppKit 自动选中旧分屏中的下一个终端，
            // 其 onFocus 回调会覆盖侧栏刚选中的目标会话。
            window.makeFirstResponder(nil)
        }
        isHidden = !presented
        syncTerminalSurfaceVisibility()
        setAccessibilityHidden(!presented)
        if !presented { focusPending = false }
        scheduleFocus()
    }

    func attach(_ terminal: SSHTerminalNSView) {
        if terminal.superview === self { return }
        terminal.removeFromSuperview()
        terminal.setSurfaceVisible(window != nil && !isHiddenOrHasHiddenAncestor && window?.isMiniaturized != true)
        terminal.frame = bounds
        terminal.autoresizingMask = [.width, .height]
        addSubview(terminal)
        scheduleFocus()
    }

    func detach(_ terminal: SSHTerminalNSView) {
        if terminal.superview === self {
            terminal.setSurfaceVisible(false)
            terminal.removeFromSuperview()
        }
    }
}

struct SSHTerminalView: NSViewRepresentable {
    var sessionID: String
    var alias: String
    /// Set for a local shell. Empty alias plus this path starts the login shell here.
    var directory: String? = nil
    /// Passed as SSH's authenticated remote command, never as password-prompt stdin.
    var remoteDirectory: String? = nil
    var environment: [String]
    var dark: Bool
    var initialFontSize: Float? = nil
    var restoration: TerminalRestoration? = nil
    var isPresented: Bool = true
    /// Selection is an ongoing focus intent, including views mounted after the open action.
    var isSelected: Bool = true
    var canFocus: () -> Bool = { true }
    /// Asked once when the process first starts. Its text goes to the pty, where it waits
    /// until the shell reads it, as if typed ahead.
    var holdsRestoredSSH = false
    var launchIntent: TerminalLaunchIntent = .new
    var onHostUnavailable: () -> Void = {}
    var permitsLaunch: @MainActor () async -> Bool = { true }
    var onSSHEvent: (SSHSessionEvent) -> Void = { _ in }
    var takeInitialInput: () -> String? = { nil }
    /// Consumed only for a new SSH terminal. Never enters its stdin or its reconnect launch.
    var takeRemoteStartupCommand: () -> String? = { nil }
    var takeLocalStartupCommand: () -> String? = { nil }
    /// Exit code and seconds the process lived. Fires again after every in-place reconnect.
    var onExit: (Int32?, TimeInterval) -> Void
    var onClose: () -> Void = {}
    var onFocus: () -> Void = {}
    var onSplit: (SplitEdge) -> Void = { _ in }
    var onRevealFiles: () -> Void = {}
    var paneMenuItems: () -> [FamilyMenuItem] = { [] }
    var onFileDrop: (([URL], DropZone) -> Void)? = nil
    var canDropQuickCommand: (UUID) -> Bool = { _ in false }
    var onQuickCommandDrop: (UUID) -> Bool = { _ in false }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// The ssh command for a host, or the login shell for a local directory.
    static func launch(alias: String, directory: String?, environment: [String], remoteDirectory: String? = nil) -> TerminalLaunch {
        if alias.isEmpty, let directory, !directory.isEmpty {
            let shell = LocalTerminal.shellExecutable
            let settings = TerminalSettings.load()
            let integration = ShellIntegrationEnvironment.variables(settings: settings, shellPath: shell,
                                                                      resourcesPath: Bundle.main.resourcePath, environment: environment)
            return TerminalLaunch(
                executable: shell,
                args: ShellIntegrationEnvironment.launchArguments(settings: settings, shellPath: shell, variables: integration),
                environment: environment,
                directory: LocalTerminal.launchDirectory(directory),
                shellIntegrationEnvironment: integration
            )
        }
        return TerminalLaunch(
            executable: "/usr/bin/ssh",
            args: SSHCommand.arguments(alias: alias, remoteDirectory: remoteDirectory),
            environment: environment,
            directory: nil,
            integratesRemoteShell: true,
            remoteDirectory: remoteDirectory
        )
    }

    func makeNSView(context: Context) -> TerminalHostView {
        let container = TerminalHostView(frame: .zero)
        container.wantsLayer = true
        container.clipsToBounds = true
        container.sessionID = sessionID
        container.canFocus = canFocus
        container.setPresented(isPresented)
        container.setFocusTarget(isSelected && isPresented)
        guard let terminal = SSHTerminalRegistry.view(for: sessionID, make: { makeTerminal() }) else {
            return container
        }
        context.coordinator.terminal = terminal
        wire(terminal, coordinator: context.coordinator)
        container.attach(terminal)
        applyAppearance(terminal, dark: dark)
        return container
    }

    func updateNSView(_ container: TerminalHostView, context: Context) {
        container.canFocus = canFocus
        // 重新显示前先确认焦点目标，保持原来的输入调度顺序。
        if isPresented && container.isHidden {
            container.setFocusTarget(isSelected)
            container.setPresented(true)
        } else {
            container.setPresented(isPresented)
            container.setFocusTarget(isSelected && isPresented)
        }
        guard let terminal = SSHTerminalRegistry.view(for: sessionID, make: { makeTerminal() }) else {
            return
        }
        context.coordinator.terminal = terminal
        if !alias.isEmpty {
            terminal.processHost?.updateLaunch(Self.launch(
                alias: alias, directory: directory, environment: environment, remoteDirectory: remoteDirectory
            ))
        }
        wire(terminal, coordinator: context.coordinator)
        container.attach(terminal)
        applyAppearance(terminal, dark: dark)
    }

    static func dismantleNSView(_ container: TerminalHostView, coordinator: Coordinator) {
        guard let terminal = coordinator.terminal else { return }
        container.detach(terminal)
    }

    /// A brand-new terminal with its own process. Only called once per session.
    private func makeTerminal() -> SSHTerminalNSView {
        let host = TerminalProcessHost(sessionID: TerminalSessionConnection.isAvailable ? sessionID : nil)
        let view = SSHTerminalNSView(frame: .zero)
        view.sessionID = sessionID
        view.processHost = host
        view.eventRelay.terminal = view
        host.holdsRestoredSSH = holdsRestoredSSH
        host.launchIntent = launchIntent
        host.onHostUnavailable = onHostUnavailable
        host.permitsLaunch = permitsLaunch
        host.onSSHEvent = onSSHEvent
        host.onRemoteDirectory = { [weak view] path in view?.eventRelay.terminalDidChangeWorkingDirectory(path) }
        host.onRemoteCommand = { [weak view] event in view?.eventRelay.terminalDidReportRemoteCommand(event) }
        view.delegate = view.eventRelay
        view.registerForDraggedTypes(SSHTerminalNSView.dropTypes)
        view.controller = GhosttyRuntime.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(host.session), fontSize: initialFontSize)
        let launch = Self.launch(alias: alias, directory: directory, environment: environment, remoteDirectory: remoteDirectory)
        var initialLaunch: TerminalLaunch?
        if launchIntent == .new, !alias.isEmpty, let command = takeRemoteStartupCommand() {
            var first = launch
            first.args = SSHCommand.arguments(alias: alias, remoteDirectory: remoteDirectory, startupCommand: command)
            initialLaunch = first
        }
        if launchIntent == .new, alias.isEmpty, let command = takeLocalStartupCommand() {
            var first = launch
            first.executable = "/bin/sh"
            first.args = ["-c", command]
            initialLaunch = first
        }
        host.start(launch, initialLaunch: initialLaunch, restoration: restoration)
        if launchIntent == .new, let input = takeInitialInput() {
            host.sendInitialInput(input)
        }
        return view
    }

    /// Callbacks point at the coordinator of whichever container currently shows the terminal.
    /// Exit is the exception: it must reach the model even when no window shows the terminal,
    /// or a dropped connection in a hidden tab would never reconnect.
    private func wire(_ terminal: SSHTerminalNSView, coordinator: Coordinator) {
        coordinator.onClose = onClose
        coordinator.onFocus = onFocus
        coordinator.onSplit = onSplit
        coordinator.onRevealFiles = onRevealFiles
        coordinator.paneMenuItems = paneMenuItems
        terminal.onFocus = { [weak coordinator] in coordinator?.onFocus?() }
        terminal.onClose = { [weak coordinator] in coordinator?.onClose?() }
        terminal.onSplit = { [weak coordinator] edge in coordinator?.onSplit?(edge) }
        terminal.onRevealFiles = { [weak coordinator] in coordinator?.onRevealFiles?() }
        terminal.paneMenuItems = { [weak coordinator] in coordinator?.paneMenuItems?() ?? [] }
        coordinator.onFileDrop = onFileDrop
        terminal.onFileDrop = { [weak coordinator] urls, zone in coordinator?.onFileDrop?(urls, zone) }
        coordinator.canDropQuickCommand = canDropQuickCommand
        coordinator.onQuickCommandDrop = onQuickCommandDrop
        terminal.canDropQuickCommand = { [weak coordinator] in coordinator?.canDropQuickCommand?($0) ?? false }
        terminal.onQuickCommandDrop = { [weak coordinator] in coordinator?.onQuickCommandDrop?($0) ?? false }
        terminal.dropIsRemote = !alias.isEmpty
        let onExit = self.onExit
        terminal.processHost?.onExit = { code, lived in
            onExit(code, lived)
        }
    }

    private func applyAppearance(_ view: SSHTerminalNSView, dark: Bool) {
        let resolvedDark = TerminalThemePreferences.selected(isDark: AppearanceDriver.shared.interfaceIsDark).isDark
        view.applyTerminalAppearance(dark: resolvedDark)
    }

    final class Coordinator: NSObject {
        var onClose: (() -> Void)?
        var onFocus: (() -> Void)?
        var onSplit: ((SplitEdge) -> Void)?
        var onRevealFiles: (() -> Void)?
        var paneMenuItems: (() -> [FamilyMenuItem])?
        var onFileDrop: (([URL], DropZone) -> Void)?
        var canDropQuickCommand: ((UUID) -> Bool)?
        var onQuickCommandDrop: ((UUID) -> Bool)?
        weak var terminal: SSHTerminalNSView?
    }
}

extension SSHTerminalNSView: QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        quickLookURLs.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        quickLookURLs[index] as NSURL
    }
}

/// AppKit appends AutoFill to any text-input view's context menu; a terminal has no use for it.
extension SSHTerminalNSView: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        for item in menu.items where !item.isSeparatorItem && item.target !== self && item.identifier != FamilyMenuPresenter.applicationShortcutID {
            menu.removeItem(item)
        }
        while menu.items.last?.isSeparatorItem == true {
            menu.removeItem(at: menu.items.count - 1)
        }
    }
}
