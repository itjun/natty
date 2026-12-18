import AppKit
import Foundation

enum TabDropHighlight: Equatable {
    case edge(UUID, SplitEdge)
    case sidebarRow(UUID)
    case sidebar
    /// A whole sidebar block is the landing zone (a block or a multi-drag merging into it).
    case block(SidebarBlock)
}

/// Stored sidebar blocks. Loose panels are normalized by connection type; named
/// workspaces stay intact and appear in the category of all their members.
enum SidebarBlock: Equatable, Hashable, Codable {
    case workspace(UUID)
    case localGroup
    case ungrouped
    case mixedGroup

    var isLoose: Bool {
        switch self {
        case .workspace: return false
        case .localGroup, .ungrouped, .mixedGroup: return true
        }
    }
}

/// One sidebar row is one complete display panel, whether grouped or ungrouped.
struct TerminalPanelRow: Identifiable, Equatable {
    var id: UUID { panelID }
    let panelID: UUID
    let leafIDs: [UUID]
    let focusedTabID: UUID
    let workspaceID: UUID?
    let block: SidebarBlock
    let name: String
    var isSplit: Bool { leafIDs.count > 1 }
}

struct TerminalTab: Identifiable, Equatable {
    let id: UUID
    var alias: String?
    /// Local shell directory. Nil for an SSH host.
    var directory: String? = nil
    var generation: Int
    var exited: Bool
    /// Auto-reconnects already started after the latest disconnect streak.
    var reconnectAttempts: Int = 0
    /// Waiting for or starting an automatic reconnect.
    var reconnecting: Bool = false
    var connectionNotice: TerminalConnectionNotice? = nil
    var content: PaneContent = .terminal
    /// Remote shell directory last reported through OSC 7, retained across launches.
    var remoteDirectory: String? = nil
    /// One-time startup marker for a terminal reopened from the saved app session.
    var restoration: TerminalRestoration? = nil
    /// One-launch automation overrides; commands and environment are never restored from disk.
    var creationEnvironment: [String] = []
    var creationFontSize: Float? = nil

    var sessionID: String { "\(id.uuidString)#\(generation)" }

    /// A local login shell. An SSH alias wins when both are set.
    var isLocal: Bool {
        if let alias, !alias.isEmpty { return false }
        if let directory, !directory.isEmpty { return true }
        return false
    }

    /// SSH host, local shell, or a preview / file pane. Empty placeholder tabs are none of these.
    var isSession: Bool {
        if !content.isTerminal { return true }
        if let alias, !alias.isEmpty { return true }
        return isLocal
    }

    /// A session that runs in a terminal view.
    var hasTerminal: Bool {
        content.isTerminal && isSession
    }

    /// Unexpected disconnect that still needs a clear closed mark.
    var showsDisconnected: Bool {
        exited && !reconnecting
    }
}

/// Shared store. Terminals, workspaces, and hosts are global; each `WindowState` is one view onto them.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var hosts: [SSHHost] = []
    @Published private(set) var configFailed = false
    @Published private(set) var tabs: [TerminalTab] = []
    /// 按终端保存；同一分屏共用一列命令栏，展开和宽度一起改，选中的命令各记各的。
    @Published var commandSidebars: [UUID: TerminalCommandSidebarState] = [:] {
        didSet {
            if commandSidebars != oldValue { persistSession() }
        }
    }
    private var commandExecutions: [UUID: QuickCommandSidebarExecution] = [:]

    func commandExecution(for tabID: UUID) -> QuickCommandSidebarExecution {
        if let execution = commandExecutions[tabID] { return execution }
        let execution = QuickCommandSidebarExecution()
        commandExecutions[tabID] = execution
        return execution
    }
    @Published private(set) var launchEnvironment: [String] = []
    /// Ordered membership and independently selectable display panels, including single-session workspaces.
    @Published private(set) var workspaces: [Workspace] = []
    @Published private(set) var windows: [WindowState]
    /// Decoded once: it names the main window here and brings its terminals back in `restoreLastSession`.
    private var launchSnapshot: SessionSnapshot?
    var mainWindow: WindowState { windows[0] }
    private var lastKeyWindowID: UUID?
    var showingSettings: Bool { SettingsWindowController.shared.window?.isVisible == true }
    /// Set once the app starts quitting. Windows then close without taking their terminals along,
    /// so the snapshot written at exit still lists every session.
    var isQuitting = false
    /// Set by Restart; the relaunch starts only once termination is certain.
    var isRestarting = false
    /// The installer replaces the bundle and opens the new build itself.
    var isQuittingForInstallation = false
    private var lastExternalKey = ""
    private var lastExternalAt = Date.distantPast
    /// Writes wait until the saved session has been read, so an empty launch cannot erase it.
    private var acceptSessionWrites = false
    /// One snapshot write covers a burst of changes; `flushSession` writes at once.
    private var pendingSessionWrite: Task<Void, Never>?
    private static let sessionWriteDelay: UInt64 = 400_000_000
    /// Sidebar rows per window, reused until anything they are derived from changes.
    private var panelRowsCache: [UUID: (inputs: PanelRowsInputs, rows: [TerminalPanelRow], rowIndex: [UUID: Int])] = [:]
    /// Set once the saved terminals are back (or there were none).
    private var sessionRestored = false
    private var isRestoringSession = false
    /// 启动期间可能连续收到激活和重新打开通知，合并为一次空窗口检查。
    private var isReopenPending = false
    /// 打开请求可能正在等待登录环境，此时即使还没插入标签也不能补开默认终端。
    private var pendingTerminalOpens = 0
    private var needsDefaultTerminal: Bool {
        sessionRestored && !isQuitting && tabs.isEmpty && pendingTerminalOpens == 0
    }
    /// Opens from Finder, `open`, other apps, or the command line that arrived before the
    /// saved session was back. A cold launch delivers them before `restoreLastSession` runs.
    private var openRequestsAwaitingRestore: [() -> Void] = []
    /// Text a new local shell types once, keyed by tab. Memory only; never saved with the session.
    private var pendingInitialInput: [UUID: String] = [:]
    /// One-time remote commands for quick-command terminals. Never persisted or repeated.
    private var pendingRemoteStartupCommands: [UUID: String] = [:]
    private var pendingLocalStartupCommands: [UUID: String] = [:]
    /// Delayed auto-reconnect work keyed by tab.
    private var autoReconnectTasks: [UUID: Task<Void, Never>] = [:]
    /// Clears the reconnect counter once a session has stayed up briefly.
    private var stableConnectionTasks: [UUID: Task<Void, Never>] = [:]
    private var networkRecoveryMonitor: NetworkRecoveryMonitor?
    private var connectionsAwaitingNetworkRecovery = Set<UUID>()
    /// Reserve a cwd synchronously while its shell environment is loading.
    private var pendingLocalOpens = Set<String>()

    static let maxAutoReconnectAttempts = 3
    /// Backoff before automatic attempt 1, 2, 3.
    private static let autoReconnectDelays: [TimeInterval] = [1, 3, 8]
    private static let stableConnectionNanoseconds: UInt64 = 5_000_000_000
    private var configWatcher: SSHConfigWatcher?

    init() {
        let snapshot = SessionSnapshot.load()
        launchSnapshot = snapshot
        windows = [WindowState(id: snapshot?.windows?.first?.id ?? UUID())]
    }

    // MARK: - Windows

    var keyWindow: WindowState? {
        if let lastKeyWindowID, let state = window(for: lastKeyWindowID) { return state }
        if let native = NSApp.keyWindow, let state = MainWindowManager.shared.state(for: native) { return state }
        return windows.first
    }

    func windowBecameKey(_ state: WindowState) { lastKeyWindowID = state.id }

    /// Dock icon / `open -b` with no path: bring the one terminal window forward.
    func revealForReopen() {
        guard !isQuitting else { return }
        // 窗口先于终端显示。恢复期间侧栏为空，不能据此判断没有会话。
        if !sessionRestored { isReopenPending = true }
        if needsDefaultTerminal {
            openLocalTerminal(in: mainWindow, isDefault: true)
        } else {
            activate(mainWindow)
        }
        if let native = MainWindowManager.shared.window(for: mainWindow) {
            MainWindowManager.bringToActiveSpace(native)
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }

    func createScriptTerminal(configuration: TerminalCreationConfiguration, in target: WindowState,
                              splitting source: UUID? = nil, edge: SplitEdge = .right) async throws -> UUID {
        while !sessionRestored { try await Task.sleep(nanoseconds: 20_000_000) }
        let original = source.flatMap { id in tabs.first { $0.id == id } }
        let requested = configuration.directory ?? original.flatMap { $0.isLocal ? localFolder(of: $0) : nil } ?? LocalTerminal.homeDirectory
        guard let directory = ExternalOpen.validatedDirectory(requested) else { throw AutomationFailure.invalidDirectory }
        launchEnvironment = await SSHLaunchEnvironment.shared.get()
        guard windows.contains(where: { $0.id == target.id }), source == nil || original != nil else { throw AutomationFailure.missingObject }
        var tab = TerminalTab(id: UUID(), alias: original?.alias, directory: directory, generation: 0, exited: false,
                              remoteDirectory: original?.remoteDirectory)
        tab.creationEnvironment = configuration.environment
        tab.creationFontSize = configuration.fontSize
        if let command = configuration.command {
            let startup = configuration.waitAfterCommand
                ? command + "; exec " + ExternalOpen.shellQuoted(LocalTerminal.shellExecutable) + " -l"
                : command
            if tab.isLocal { pendingLocalStartupCommands[tab.id] = startup }
            else { pendingRemoteStartupCommands[tab.id] = startup }
        }
        if let input = configuration.initialInput { pendingInitialInput[tab.id] = input }
        activate(target)
        showSection(.terminals, in: target)
        add(tab, placement: source == nil ? .newTab : .split(edge), beside: source ?? target.selectedTabID ?? UUID(), in: target)
        return tab.id
    }

    func window(for id: UUID) -> WindowState? {
        windows.first { $0.id == id }
    }

    /// The window whose sidebar lists this terminal.
    func window(containing tab: UUID) -> WindowState? {
        windows.first { panelRow(for: tab, in: $0) != nil }
    }

    func window(showing workspaceID: UUID) -> WindowState? {
        windows.first { $0.blocks.contains(.workspace(workspaceID)) }
            ?? workspaces.first(where: { $0.id == workspaceID })?.members.first.flatMap { window(containing: $0) }
    }

    // MARK: - Complete terminal panels

    /// Everything a window's rows are derived from. Unchanged collections compare by storage identity.
    private struct PanelRowsInputs: Equatable {
        var tabs: [TerminalTab]
        var workspaces: [Workspace]
        var hosts: [SSHHost]
        var windowIDs: [UUID]
        var looseMembers: [[SidebarBlock: [UUID]]]
        var blocks: [SidebarBlock]
        var zoomedPanes: [UUID: UUID]
        var panelLastFocused: [UUID: UUID]
        var panelTitles: [UUID: String]
    }

    func panelRows(in window: WindowState) -> [TerminalPanelRow] {
        cachedPanelRows(in: window).rows
    }

    private func cachedPanelRows(in window: WindowState) -> (rows: [TerminalPanelRow], rowIndex: [UUID: Int]) {
        let inputs = PanelRowsInputs(tabs: tabs, workspaces: workspaces, hosts: hosts, windowIDs: windows.map(\.id),
                                     looseMembers: windows.map(\.looseMembers), blocks: window.blocks,
                                     zoomedPanes: window.zoomedPanes, panelLastFocused: window.panelLastFocused,
                                     panelTitles: window.panelTitles)
        if let cached = panelRowsCache[window.id], cached.inputs == inputs {
            return (cached.rows, cached.rowIndex)
        }
        let rows = buildPanelRows(in: window)
        var rowIndex: [UUID: Int] = [:]
        for (index, row) in rows.enumerated() {
            for leaf in row.leafIDs where rowIndex[leaf] == nil { rowIndex[leaf] = index }
        }
        panelRowsCache[window.id] = (inputs, rows, rowIndex)
        return (rows, rowIndex)
    }

    private func buildPanelRows(in window: WindowState) -> [TerminalPanelRow] {
        var seen = Set<UUID>()
        return sidebarBlocks(in: window).flatMap { block in
            members(of: block, in: window).compactMap { id -> TerminalPanelRow? in
                guard let tab = tabs.first(where: { $0.id == id }) else { return nil }
                let workspace = WorkspaceBoard.index(containing: id, in: workspaces).map { workspaces[$0] }
                let panel = workspace?.panel(containing: id) ?? TerminalPanel(id: id, layout: .leaf(id))
                guard seen.insert(panel.id).inserted else { return nil }
                let leaves = WorkspaceBoard.leafIDs(panel.layout)
                let preferred = window.zoomedPanes[panel.id] ?? window.panelLastFocused[panel.id]
                let focused = preferred.flatMap { leaves.contains($0) ? $0 : nil } ?? leaves.first ?? id
                let focusTab = tabs.first(where: { $0.id == focused }) ?? tab
                return TerminalPanelRow(panelID: panel.id, leafIDs: leaves, focusedTabID: focused,
                                        workspaceID: workspace?.isGrouped == true ? workspace?.id : nil,
                                        block: block, name: window.panelTitles[panel.id] ?? sessionTitle(focusTab))
            }
        }
    }

    func panelRows(in block: SidebarBlock, window: WindowState) -> [TerminalPanelRow] {
        panelRows(in: window).filter { $0.block == block }
    }

    func panelRow(for tabID: UUID, in window: WindowState) -> TerminalPanelRow? {
        let cached = cachedPanelRows(in: window)
        return cached.rowIndex[tabID].map { cached.rows[$0] }
    }

    func paneNumber(for tabID: UUID, in window: WindowState) -> Int? {
        guard let row = panelRow(for: tabID, in: window), row.isSplit,
              let index = row.leafIDs.firstIndex(of: tabID) else { return nil }
        return index + 1
    }

    func panelTitle(_ panelID: UUID, in window: WindowState) -> String {
        panelRows(in: window).first { $0.id == panelID }?.name ?? ""
    }

    func selectPanel(_ panelID: UUID, in window: WindowState) {
        guard let row = panelRows(in: window).first(where: { $0.id == panelID }) else { return }
        window.sidebarSelection = Set(row.leafIDs)
        window.sidebarAnchor = row.focusedTabID
        selectTab(row.focusedTabID, in: window)
    }

    func closePanel(_ panelID: UUID, in window: WindowState) {
        guard let row = panelRows(in: window).first(where: { $0.id == panelID }) else { return }
        closeTabs(row.leafIDs)
    }

    func renamePanel(_ panelID: UUID, to name: String, in window: WindowState) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        window.panelTitles[panelID] = title.isEmpty ? nil : title
        persistSession()
    }

    func movePanel(_ panelID: UUID, to block: SidebarBlock, in window: WindowState,
                   beside targetPanelID: UUID? = nil, after: Bool = true) {
        guard let row = panelRows(in: window).first(where: { $0.id == panelID }), panelID != targetPanelID else { return }
        let target = targetPanelID.flatMap { target in panelRows(in: window).first { $0.id == target }?.leafIDs.first }
        switch block {
        case .workspace(let workspaceID):
            joinWorkspace(row.leafIDs, workspaceID, beside: target, after: after)
        case .localGroup, .ungrouped, .mixedGroup:
            moveToLooseGroup(row.leafIDs, block, in: window, beside: target, after: after)
        }
    }

    private func rememberFocus(_ id: UUID, in window: WindowState) {
        let panelID = WorkspaceBoard.index(containing: id, in: workspaces)
            .flatMap { workspaces[$0].panel(containing: id)?.id } ?? id
        if window.panelLastFocused[panelID] != id { window.panelLastFocused[panelID] = id }
        window.terminalMRU.removeAll { $0 == id }
        window.terminalMRU.insert(id, at: 0)
    }

    private func completePanelMembers(_ ids: [UUID], in window: WindowState) -> [UUID] {
        let wanted = Set(ids)
        return panelRows(in: window).filter { !$0.leafIDs.allSatisfy { !wanted.contains($0) } }.flatMap(\.leafIDs)
    }

    func windowClosed(_ window: WindowState) {
        guard !isQuitting else { return }
        closeTabs(sidebarOrder(in: window))
        windows.removeAll { $0.id == window.id }
        panelRowsCache[window.id] = nil
        if windows.isEmpty { windows = [WindowState()] }
        if lastKeyWindowID == window.id { lastKeyWindowID = windows.first?.id }
        persistSession()
    }

    // MARK: - Reading

    func selectedTab(in window: WindowState) -> TerminalTab? {
        guard let id = window.selectedTabID else { return nil }
        return tabs.first { $0.id == id }
    }

    /// The tab whose current terminal is `sessionID`. Nil once a reconnect replaced that session.
    func tab(forSession sessionID: String) -> TerminalTab? {
        tabs.first { $0.sessionID == sessionID }
    }

    /// Host badge for a remote session, the short directory for a local one.
    func sessionTitle(_ tab: TerminalTab) -> String {
        if let title = tab.contentTitle {
            return title
        }
        if tab.isLocal, let directory = tab.directory {
            return LocalTerminal.displayPath(directory)
        }
        let alias = tab.alias ?? ""
        return host(alias)?.sessionBadge ?? alias
    }

    /// The session's location remains live even when its panel has a custom name.
    func sessionSubtitle(_ tab: TerminalTab) -> String {
        if case .preview(let path) = tab.content {
            return LocalTerminal.displayPath(path)
        }
        if tab.isLocal {
            return LocalTerminal.displayPath(tab.directory ?? "~")
        }
        // The narrow sidebar row fits only the directory; the pane title's menu names the host.
        if let directory = tab.remoteDirectory {
            return directory
        }
        let alias = tab.alias ?? ""
        let endpoint = host(alias)?.subtitle ?? ""
        return endpoint.isEmpty ? alias : endpoint
    }

    /// First line of a remote terminal's title menu. Nil for anything else.
    func remoteHostDescription(_ tab: TerminalTab) -> String? {
        if tab.isLocal || !tab.hasTerminal {
            return nil
        }
        let alias = tab.alias ?? ""
        return host(alias)?.sessionBadge ?? alias
    }

    /// The pane is drawn in the main window right now, and that window is on screen.
    func isPaneOnScreen(_ id: UUID) -> Bool {
        guard let owner = window(containing: id), let nsWindow = MainWindowManager.shared.window(for: owner),
              nsWindow.isVisible, !nsWindow.isMiniaturized else { return false }
        if let zoomed = zoomedPane(in: owner) {
            return zoomed == id
        }
        guard let root = displayRoot(in: owner) else { return false }
        return WorkspaceBoard.leafIDs(root).contains(id)
    }

    // MARK: - Zoom

    func selectedPanel(in window: WindowState) -> TerminalPanel? {
        guard let selected = window.selectedTabID,
              let index = WorkspaceBoard.index(containing: selected, in: workspaces) else { return nil }
        return workspaces[index].panel(containing: selected)
    }

    private func clearPanelZoom(for ids: [UUID]) {
        let wanted = Set(ids)
        let panels = workspaces.flatMap(\.panels).filter { !wanted.isDisjoint(with: WorkspaceBoard.leafIDs($0.layout)) }
        for window in windows {
            for panel in panels { window.zoomedPanes[panel.id] = nil }
        }
    }

    /// Zoom belongs to a display panel, independently of the workspace's other panels.
    func zoomedPane(in window: WindowState) -> UUID? {
        guard let selected = window.selectedTabID, let panel = selectedPanel(in: window),
              window.zoomedPanes[panel.id] == selected,
              WorkspaceBoard.leafIDs(panel.layout).count >= 2 else { return nil }
        return selected
    }

    func toggleSplitZoom(in window: WindowState) {
        guard let selected = window.selectedTabID, let panel = selectedPanel(in: window),
              WorkspaceBoard.leafIDs(panel.layout).count >= 2 else { return }
        window.zoomedPanes[panel.id] = window.zoomedPanes[panel.id] == selected ? nil : selected
        persistSession()
        if let tab = tabs.first(where: { $0.id == selected }), tab.hasTerminal, !tab.exited {
            SSHTerminalRegistry.focus(tab.sessionID)
        }
    }

    private func endZoomIfSwitching(to id: UUID, in window: WindowState) {
        guard let index = WorkspaceBoard.index(containing: id, in: workspaces),
              let panel = workspaces[index].panel(containing: id) else { return }
        if let zoomed = window.zoomedPanes[panel.id], zoomed != id {
            window.zoomedPanes[panel.id] = nil
        }
    }

    func displayRoot(in window: WindowState) -> PaneNode? {
        guard let selected = window.selectedTabID,
              tabs.first(where: { $0.id == selected })?.isSession == true else { return nil }
        return selectedPanel(in: window)?.layout ?? .leaf(selected)
    }

    func tabs(in workspace: Workspace) -> [TerminalTab] {
        var members: [TerminalTab] = []
        for id in workspace.members {
            if let tab = tabs.first(where: { $0.id == id }) {
                members.append(tab)
            }
        }
        return members
    }

    var standaloneTabs: [TerminalTab] {
        tabs.filter { tab in
            WorkspaceBoard.index(containing: tab.id, in: workspaces).map { !workspaces[$0].isGrouped } ?? true
        }
    }

    func connectionGroup(for ids: [UUID]) -> SidebarConnectionGroup {
        let wanted = Set(ids)
        let members = tabs.filter { wanted.contains($0.id) }
        let remote = members.contains { $0.content.isTerminal && !($0.alias ?? "").isEmpty }
        let local = members.contains { !$0.content.isTerminal || ($0.alias ?? "").isEmpty }
        return remote ? (local ? .mixed : .remote) : .local
    }

    func connectionGroup(for block: SidebarBlock) -> SidebarConnectionGroup {
        switch block {
        case .localGroup: .local
        case .ungrouped: .remote
        case .mixedGroup: .mixed
        case .workspace(let id): connectionGroup(for: workspace(for: id)?.members ?? [])
        }
    }

    func looseBlock(for group: SidebarConnectionGroup) -> SidebarBlock {
        switch group {
        case .local: .localGroup
        case .remote: .ungrouped
        case .mixed: .mixedGroup
        }
    }

    private func defaultLooseGroup(for tab: TerminalTab?) -> SidebarBlock {
        looseBlock(for: connectionGroup(for: tab.map { [$0.id] } ?? []))
    }

    /// Fixed category order, preserving user order inside each category.
    func sidebarBlocks(in window: WindowState) -> [SidebarBlock] {
        var blocks = window.blocks
        for block in [SidebarBlock.localGroup, .ungrouped, .mixedGroup] where !blocks.contains(block) {
            blocks.append(block)
        }
        return SidebarConnectionGroup.allCases.flatMap { group in
            blocks.filter { connectionGroup(for: $0) == group }
        }
    }

    /// Read legacy lists without trusting their labels. A complete split always moves as one row.
    func looseTabs(in block: SidebarBlock, window: WindowState) -> [TerminalTab] {
        guard block.isLoose else { return [] }
        let standalone = standaloneTabs
        let byID = Dictionary(uniqueKeysWithValues: standalone.map { ($0.id, $0) })
        let blocks = window.blocks + [SidebarBlock.localGroup, .ungrouped, .mixedGroup].filter { !window.blocks.contains($0) }
        let stored = blocks.filter(\.isLoose).flatMap { window.looseMembers[$0] ?? [] }
        var seen = Set<UUID>()
        let otherOwned = Set(windows.filter { $0.id != window.id }.flatMap { $0.looseMembers.values.flatMap { $0 } })
        let fallback = window.id == mainWindow.id ? standalone.map(\.id).filter { !otherOwned.contains($0) } : []
        return (stored + fallback).compactMap { id in
            guard seen.insert(id).inserted, let tab = byID[id] else { return nil }
            let panel = WorkspaceBoard.index(containing: id, in: workspaces)
                .flatMap { workspaces[$0].panel(containing: id) }
            let ids = panel.map { WorkspaceBoard.leafIDs($0.layout) } ?? [id]
            return looseBlock(for: connectionGroup(for: ids)) == block ? tab : nil
        }
    }

    func visiblePanelRows(in window: WindowState) -> [TerminalPanelRow] {
        panelRows(in: window).filter { row in
            !window.presentation.collapsedConnectionGroups.contains(connectionGroup(for: row.block)) &&
                !(row.workspaceID.map { window.presentation.collapsedWorkspaces.contains($0) } ?? false)
        }
    }

    private func revealSidebarRow(for id: UUID, in window: WindowState) {
        guard let row = panelRow(for: id, in: window) else { return }
        let group = connectionGroup(for: row.block)
        if window.presentation.collapsedConnectionGroups.contains(group) {
            window.presentation.collapsedConnectionGroups.remove(group)
        }
        if let workspaceID = row.workspaceID, window.presentation.collapsedWorkspaces.contains(workspaceID) {
            window.presentation.collapsedWorkspaces.remove(workspaceID)
        }
    }

    /// Sidebar members of any block, in sidebar order.
    func members(of block: SidebarBlock, in window: WindowState) -> [UUID] {
        switch block {
        case .workspace(let id):
            guard let workspace = workspace(for: id) else { return [] }
            return workspace.members
        case .localGroup, .ungrouped, .mixedGroup:
            return looseTabs(in: block, window: window).map(\.id)
        }
    }

    /// Selection, shortcuts and the sidebar share exactly the same panel order.
    func sidebarOrder(in window: WindowState) -> [UUID] {
        panelRows(in: window).flatMap(\.leafIDs)
    }

    var workspacesByNumber: [Workspace] {
        workspaces.filter(\.isGrouped).sorted { $0.number < $1.number }
    }

    func workspace(for id: UUID) -> Workspace? {
        workspaces.first { $0.id == id }
    }

    func workspaceContains(_ tab: UUID, _ workspaceID: UUID) -> Bool {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return false }
        return WorkspaceBoard.index(containing: tab, in: workspaces) == index
    }

    func host(_ alias: String) -> SSHHost? {
        hosts.first { $0.alias == alias }
    }

    /// How many terminals of this alias are open right now.
    func openSessionCount(alias: String) -> Int {
        tabs.filter { $0.alias == alias && $0.hasTerminal && !$0.exited }.count
    }

    func existingTerminal(for alias: String, in window: WindowState) -> TerminalTab? {
        let owned = Set(sidebarOrder(in: window))
        let candidates = tabs.filter { owned.contains($0.id) && $0.alias == alias && $0.hasTerminal && !$0.exited }
        return window.terminalMRU.compactMap { id in candidates.first { $0.id == id } }.first ?? candidates.last
    }

    func returnToExistingTerminal(for alias: String, in window: WindowState) {
        guard let tab = existingTerminal(for: alias, in: window) else { return }
        window.hostPickerPresented = false
        selectOnly(tab.id, in: window)
    }

    func browsedDirectory(for alias: String, in window: WindowState) -> String? {
        fileWorkspace(for: window).allTabs.first { $0.fileSystem.host == alias }?.savedPath
    }

    /// Palette slot when this host alias appears more than once anywhere.
    func duplicateHostMark(for tabID: UUID) -> Int? {
        guard let alias = tabs.first(where: { $0.id == tabID })?.alias, !alias.isEmpty else { return nil }
        var aliases: [String] = []
        for window in windows {
            for id in sidebarOrder(in: window) {
                guard let name = tabs.first(where: { $0.id == id })?.alias, !name.isEmpty else { continue }
                aliases.append(name)
            }
        }
        return DuplicateHostColor.index(for: alias, among: aliases)
    }

    // MARK: - Sync

    /// Every live workspace shows in exactly one window; the three loose connection groups always exist.
    /// Workspaces that no window lists go to the window that holds their first member, else the first window.
    private func syncBlocks() {
        guard !windows.isEmpty else { return }
        let known = Set(workspaces.filter(\.isGrouped).map(\.id))
        var seenWorkspace = Set<UUID>()
        for window in windows {
            var next: [SidebarBlock] = []
            var hasLocal = false
            var hasRemote = false
            var hasMixed = false
            for block in window.blocks {
                switch block {
                case .workspace(let id):
                    guard known.contains(id), seenWorkspace.insert(id).inserted else { continue }
                    next.append(block)
                case .localGroup:
                    guard !hasLocal else { continue }
                    hasLocal = true
                    next.append(block)
                case .mixedGroup:
                    guard !hasMixed else { continue }
                    hasMixed = true
                    next.append(block)
                case .ungrouped:
                    guard !hasRemote else { continue }
                    hasRemote = true
                    next.append(block)
                }
            }
            if !hasLocal {
                next.append(.localGroup)
            }
            if !hasRemote {
                next.append(.ungrouped)
            }
            if !hasMixed { next.append(.mixedGroup) }
            if next != window.blocks {
                window.blocks = next
            }
        }
        for workspace in workspacesByNumber where seenWorkspace.insert(workspace.id).inserted {
            let home = windows[0]
            var blocks = home.blocks
            if let localIndex = blocks.firstIndex(of: .localGroup) {
                blocks.insert(.workspace(workspace.id), at: localIndex)
            } else if let remoteIndex = blocks.firstIndex(of: .ungrouped) {
                blocks.insert(.workspace(workspace.id), at: remoteIndex)
            } else {
                blocks.append(.workspace(workspace.id))
            }
            home.blocks = blocks
        }
    }

    /// Writes the normalized loose lists back so the stored order matches what the sidebar shows.
    private func syncLooseMembers() {
        for window in windows {
            var next: [SidebarBlock: [UUID]] = [:]
            for block in [SidebarBlock.localGroup, .ungrouped, .mixedGroup] {
                next[block] = looseTabs(in: block, window: window).map(\.id)
            }
            let blocks = sidebarBlocks(in: window)
            if blocks != window.blocks { window.blocks = blocks }
            if next != window.looseMembers {
                window.looseMembers = next
            }
        }
    }

    /// A window's selection must point at something it shows.
    private func syncSelection(in window: WindowState) {
        let order = sidebarOrder(in: window)
        if let selected = window.selectedTabID, order.contains(selected) {
            let pruned = window.sidebarSelection.filter { order.contains($0) }
            if pruned != window.sidebarSelection {
                window.sidebarSelection = pruned
            }
            return
        }
        window.selectedTabID = order.first
        window.sidebarSelection = order.first.map { [$0] } ?? []
        window.sidebarAnchor = order.first
    }

    // MARK: - Blocks

    /// Moves a block so that it sits at `index` of the window's order (index counted before removal).
    func reorderSidebarBlock(_ dragged: SidebarBlock, toIndex index: Int, in window: WindowState) {
        guard let from = window.blocks.firstIndex(of: dragged) else {
            endBlockDrag(in: window)
            return
        }
        var blocks = window.blocks
        blocks.remove(at: from)
        var destination = index
        if from < destination {
            destination -= 1
        }
        destination = min(max(destination, 0), blocks.count)
        blocks.insert(dragged, at: destination)
        if blocks != window.blocks {
            window.blocks = blocks
            persistSession()
        }
        endBlockDrag(in: window)
    }

    func beginBlockDrag(_ block: SidebarBlock, in window: WindowState) {
        window.draggingTabID = nil
        window.draggingTabIDs = []
        window.draggingBlock = block
        window.dropHighlight = nil
    }

    func endBlockDrag(in window: WindowState) {
        window.draggingBlock = nil
        window.dropHighlight = nil
        for other in windows where other.dropHighlight != nil {
            other.dropHighlight = nil
        }
    }

    // MARK: - Hosts

    func reloadHosts() {
        let result = SSHConfig.load()
        if result.hosts != hosts {
            hosts = result.hosts
        }
        if result.failed != configFailed {
            configFailed = result.failed
        }
    }

    /// Keeps `hosts` in step with the files on disk. Call once at launch.
    func watchSSHConfig() {
        let watcher = SSHConfigWatcher { [weak self] in
            self?.reloadHosts()
        }
        watcher.start()
        configWatcher = watcher
    }

    /// ⌘T. Another terminal like the selected one, as its own sidebar row.
    /// With nothing selected, start a local shell in the user's home directory.
    func newTab(in window: WindowState? = nil) {
        guard let target = window ?? keyWindow else { return }
        if target.hostPickerPresented { return }
        if let tab = selectedTab(in: target) {
            duplicateAsTab(tab.id, in: target)
        } else {
            openLocalTerminal(in: target)
        }
    }

    /// ⌘O. Reloads the SSH config and shows the host picker. `.files` opens the chosen hosts as
    /// remote tabs in the Files area instead of terminals.
    func openHostPicker(in window: WindowState? = nil, purpose: HostPickerPurpose = .terminal) {
        reloadHosts()
        guard let target = window ?? keyWindow else { return }
        target.hostPickerPurpose = purpose
        target.hostPickerPresented = true
    }

    // MARK: - Selection

    func selectTab(_ id: UUID, in window: WindowState, focusTerminal: Bool = true) {
        endZoomIfSwitching(to: id, in: window)
        if window.selectedTabID != id { window.selectedTabID = id }
        revealSidebarRow(for: id, in: window)
        rememberFocus(id, in: window)
        if focusTerminal {
            if window.presentation.filesVisible { window.presentation.filesVisible = false }
            if window.section != .terminals { window.section = .terminals }
        }
        if window.sidebarAnchor == nil {
            window.sidebarAnchor = id
        }
        persistSession()
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        TerminalActivity.shared.clearBell(sessionID: tab.sessionID)
        guard focusTerminal, tab.hasTerminal, !tab.exited else { return }
        SSHTerminalRegistry.focus(tab.sessionID)
    }

    /// A plain click, including a pane header. The sidebar selection becomes this one host.
    func selectOnly(_ id: UUID, in window: WindowState, focusTerminal: Bool = true) {
        window.sidebarSelection = [id]
        window.sidebarAnchor = id
        selectTab(id, in: window, focusTerminal: focusTerminal)
    }

    func isSidebarSelected(_ id: UUID, in window: WindowState) -> Bool {
        if window.sidebarSelection.isEmpty {
            return window.selectedTabID == id
        }
        return window.sidebarSelection.contains(id)
    }

    /// Command and Shift select whole sidebar rows; a row may contain several terminal panes.
    func clickSidebar(_ id: UUID, command: Bool, shift: Bool, in window: WindowState, focusTerminal: Bool = true) {
        let rows = visiblePanelRows(in: window)
        guard let clicked = rows.first(where: { $0.leafIDs.contains(id) }) else { return }
        if window.sidebarAnchor == nil {
            window.sidebarAnchor = window.selectedTabID
        }
        if shift, let anchor = window.sidebarAnchor,
           let start = rows.firstIndex(where: { $0.leafIDs.contains(anchor) }), let end = rows.firstIndex(where: { $0.id == clicked.id }) {
            let lower = min(start, end)
            let upper = max(start, end)
            window.sidebarSelection = Set(rows[lower...upper].flatMap(\.leafIDs))
            selectTab(clicked.focusedTabID, in: window, focusTerminal: focusTerminal)
            return
        }
        if command {
            var next = Set(completePanelMembers(Array(window.sidebarSelection), in: window))
            if next.isEmpty, let selectedTabID = window.selectedTabID {
                next.formUnion(rows.first(where: { $0.leafIDs.contains(selectedTabID) })?.leafIDs ?? [selectedTabID])
            }
            if !next.isDisjoint(with: clicked.leafIDs) {
                next.subtract(clicked.leafIDs)
                if next.isEmpty {
                    next.formUnion(clicked.leafIDs)
                }
            } else {
                next.formUnion(clicked.leafIDs)
            }
            window.sidebarSelection = next
            window.sidebarAnchor = id
            selectTab(clicked.focusedTabID, in: window, focusTerminal: focusTerminal)
            return
        }
        window.sidebarSelection = Set(clicked.leafIDs)
        window.sidebarAnchor = clicked.focusedTabID
        selectTab(clicked.focusedTabID, in: window, focusTerminal: focusTerminal)
    }

    /// Detach is available only for sessions currently sharing a display panel.
    func sidebarSplits(_ ids: [UUID]) -> Bool {
        ids.contains { id in
            guard let i = WorkspaceBoard.index(containing: id, in: workspaces),
                  let panel = workspaces[i].panel(containing: id) else { return false }
            return WorkspaceBoard.leafIDs(panel.layout).count > 1
        }
    }

    func sidebarCanCreateArea(_ ids: [UUID]) -> Bool {
        !ids.isEmpty && !workspaces.contains { $0.isGrouped && Set($0.members) == Set(ids) }
    }

    /// Right-click on a selected row applies to the whole set. Any other row applies to itself.
    func sidebarTargets(clicking id: UUID, in window: WindowState) -> [UUID] {
        if window.sidebarSelection.contains(id) {
            let chosen = window.sidebarSelection
            return completePanelMembers(Array(chosen), in: window)
        }
        return completePanelMembers([id], in: window)
    }

    /// The terminal became first responder. Do not ask it to focus again.
    /// A multi-select stays put so focusing a pane does not drop the set.
    func notePaneFocused(_ id: UUID, in window: WindowState) {
        endZoomIfSwitching(to: id, in: window)
        if window.selectedTabID != id { window.selectedTabID = id }
        rememberFocus(id, in: window)
        if window.section != .terminals { window.section = .terminals }
        if window.sidebarSelection.count <= 1 {
            if window.sidebarSelection != [id] { window.sidebarSelection = [id] }
            window.sidebarAnchor = id
        }
        if let tab = tabs.first(where: { $0.id == id }) {
            TerminalActivity.shared.clearBell(sessionID: tab.sessionID)
        }
        persistSession()
    }

    // MARK: - Opening

    func openHost(_ alias: String, in window: WindowState? = nil) {
        openHosts([alias], in: window)
    }

    /// `natty://open?…` from 1Panel. The same URL delivered twice in a short window
    /// (AppDelegate and SwiftUI) is ignored. Unknown aliases are reported, not run.
    func openExternalURL(_ url: URL) {
        guard let request = ExternalOpen.request(from: url), !request.isEmpty else { return }
        let key = url.absoluteString
        let now = Date()
        if key == lastExternalKey, now.timeIntervalSince(lastExternalAt) < 0.4 {
            return
        }
        lastExternalKey = key
        lastExternalAt = now
        runAfterRestore { [weak self] in
            self?.openExternalRequest(request)
        }
    }

    private func openExternalRequest(_ request: ExternalOpenRequest) {
        reloadHosts()

        var aliases = request.hosts
        if let group = request.group {
            aliases += hosts.filter { $0.source == group }.map(\.alias)
        }
        var seen = Set<String>()
        aliases = aliases.filter { seen.insert($0).inserted }
        let known = Set(hosts.map(\.alias))
        let unknown = aliases.filter { !known.contains($0) }
        aliases.removeAll { unknown.contains($0) }
        if !unknown.isEmpty {
            reportUnknownHosts(unknown)
        }
        guard !aliases.isEmpty else { return }

        let target = mainWindow
        if request.destination == .files {
            let workspace = fileWorkspace(for: target)
            for alias in aliases { workspace.openRemote(host: alias, at: request.path) }
            activate(target)
            showSection(.files, in: target)
            return
        }
        if request.reuse {
            openReusing(aliases, in: target, layout: request.layout, name: request.name)
        } else {
            openHosts(aliases, in: target, layout: request.layout, name: request.name)
        }
    }

    /// `reuse=1`: aliases that are already open are focused; only the missing ones start.
    /// With several aliases the whole set becomes one workspace, preserving an exact existing group.
    private func openReusing(_ aliases: [String], in target: WindowState, layout: WorkspaceLayout?, name: String?) {
        var existing: [UUID] = []
        var missing: [String] = []
        for alias in aliases {
            if let tab = existingTerminal(for: alias, in: target) {
                existing.append(tab.id)
            } else {
                missing.append(alias)
            }
        }
        if missing.isEmpty, aliases.count == 1, let only = existing.first {
            // Nothing to open: bring the existing terminal forward.
            let home = window(containing: only) ?? target
            activate(home)
            selectOnly(only, in: home)
            return
        }
        pendingTerminalOpens += 1
        target.hostPickerPresented = false
        activate(target)
        showSection(.terminals, in: target)
        Task {
            defer { pendingTerminalOpens -= 1 }
            let environment = await SSHLaunchEnvironment.shared.get()
            guard !Task.isCancelled, windows.contains(where: { $0.id == target.id }) else { return }
            launchEnvironment = environment
            var created: [UUID] = []
            for alias in missing {
                let tab = TerminalTab(id: UUID(), alias: alias, generation: 0, exited: false)
                tabs.append(tab)
                created.append(tab.id)
                place([tab.id], intoLoose: .ungrouped, in: target, beside: nil, after: true)
            }
            let all = aliases.compactMap { alias in existingTerminal(for: alias, in: target)?.id }
            if all.count >= 2 {
                createWorkspace(from: all, atBlockIndex: target.blocks.count, in: target)
                applyRequestedLayout(layout, name: name, to: all)
                select(all, in: target)
            } else if let only = created.first {
                place([only], intoLoose: .ungrouped, in: target, beside: nil, after: true)
                select([only], in: target)
            }
            persistSession()
        }
    }

    private func applyRequestedLayout(_ layout: WorkspaceLayout?, name: String?, to ids: [UUID]) {
        guard let first = ids.first, let index = WorkspaceBoard.index(containing: first, in: workspaces) else { return }
        let workspaceID = workspaces[index].id
        if let layout, ids.count >= 2 {
            applyWorkspaceLayout(workspaceID, layout)
        }
        if let name {
            renameWorkspace(workspaceID, to: name)
        }
    }

    private func reportUnknownHosts(_ aliases: [String]) {
        activate(mainWindow)
        AppNotifications.show(title: String(localized: "Some hosts are not in your SSH config"),
            message: String(format: String(localized: "Not opened: %@. Add them to ~/.ssh/config (or config.d) first."),
                            aliases.joined(separator: ", ")), level: .warning,
            in: MainWindowManager.shared.window(for: mainWindow))
    }

    /// Multiple hosts share workspace membership, with independent panels unless a layout was requested.
    func openHosts(_ aliases: [String], in window: WindowState? = nil, layout: WorkspaceLayout? = nil, name: String? = nil) {
        if isRestoringSession {
            runAfterRestore { [weak self] in self?.openHosts(aliases, in: window, layout: layout, name: name) }
            return
        }
        let aliases = aliases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !aliases.isEmpty else { return }
        let target = window ?? keyWindow ?? mainWindow
        pendingTerminalOpens += 1
        target.hostPickerPresented = false
        activate(target)
        showSection(.terminals, in: target)
        // A host 1Panel wrote a moment ago should show its address, not just the alias.
        reloadHosts()
        Task {
            defer { pendingTerminalOpens -= 1 }
            let environment = await SSHLaunchEnvironment.shared.get()
            guard !Task.isCancelled else { return }
            launchEnvironment = environment
            var created: [UUID] = []
            for alias in aliases {
                let tab = TerminalTab(id: UUID(), alias: alias, generation: 0, exited: false)
                tabs.append(tab)
                created.append(tab.id)
            }
            if created.count >= 2 {
                createWorkspace(from: created, atBlockIndex: target.blocks.count, in: target)
                applyRequestedLayout(layout, name: name, to: created)
                select(created, in: target)
            } else if let only = created.first {
                place([only], intoLoose: .ungrouped, in: target, beside: nil, after: true)
                target.selectedTabID = only
                target.sidebarSelection = [only]
                target.sidebarAnchor = only
                revealSidebarRow(for: only, in: target)
                rememberFocus(only, in: target)
            }
            persistSession()
        }
    }

    /// Opens a local login shell, in the user home directory unless `path` names another folder.
    /// `initialInput` is typed into the new shell once, right after it starts.
    func openLocalTerminal(at path: String? = nil, initialInput: String? = nil, startupCommand: String? = nil, in window: WindowState? = nil,
                           reuseExisting: Bool = false, searchAllWindows: Bool = false, isDefault: Bool = false) {
        if isRestoringSession {
            if isDefault { isReopenPending = true; return }
            runAfterRestore { [weak self] in
                self?.openLocalTerminal(at: path, initialInput: initialInput, startupCommand: startupCommand,
                                        in: window, reuseExisting: reuseExisting)
            }
            return
        }
        let requested = path ?? LocalTerminal.homeDirectory
        guard let directory = ExternalOpen.validatedDirectory(requested) else {
            reportInvalidDirectory(requested)
            return
        }
        guard let target = window ?? keyWindow else { return }
        target.hostPickerPresented = false
        let canReuse = reuseExisting && initialInput == nil && startupCommand == nil
        if canReuse, let match = reusableLocalTerminal(at: directory, in: target, searchAllWindows: searchAllWindows) {
            let owner = self.window(containing: match) ?? target
            showSection(.terminals, in: owner)
            selectOnly(match, in: owner)
            activate(owner)
            return
        }
        let pendingKey = target.id.uuidString + ":" + directory
        if canReuse, !pendingLocalOpens.insert(pendingKey).inserted { return }
        // 激活窗口可能同步触发下一次通知，先登记本次打开请求。
        pendingTerminalOpens += 1
        activate(target)
        showSection(.terminals, in: target)
        Task {
            defer {
                if canReuse { pendingLocalOpens.remove(pendingKey) }
                pendingTerminalOpens -= 1
            }
            let environment = await SSHLaunchEnvironment.shared.get()
            guard !Task.isCancelled, windows.contains(where: { $0.id == target.id }) else { return }
            if isDefault && (isQuitting || !tabs.isEmpty || pendingTerminalOpens > 1) { return }
            launchEnvironment = environment
            if canReuse, let match = reusableLocalTerminal(at: directory, in: target, searchAllWindows: searchAllWindows) {
                let owner = self.window(containing: match) ?? target
                selectOnly(match, in: owner)
                activate(owner)
                return
            }
            let tab = TerminalTab(id: UUID(), alias: nil, directory: directory, generation: 0, exited: false)
            if let initialInput {
                pendingInitialInput[tab.id] = initialInput
            }
            if let startupCommand { pendingLocalStartupCommands[tab.id] = startupCommand }
            tabs.append(tab)
            place([tab.id], intoLoose: .localGroup, in: target, beside: nil, after: true)
            target.selectedTabID = tab.id
            target.sidebarSelection = [tab.id]
            target.sidebarAnchor = tab.id
            revealSidebarRow(for: tab.id, in: target)
            rememberFocus(tab.id, in: target)
            persistSession()
        }
    }

    private func reusableLocalTerminal(at directory: String, in window: WindowState, searchAllWindows: Bool = false) -> UUID? {
        let owned = searchAllWindows
            ? Set(windows.flatMap { sidebarOrder(in: $0) })
            : Set(sidebarOrder(in: window))
        let candidates = tabs.filter { owned.contains($0.id) && $0.isLocal && $0.hasTerminal }.map { tab in
            LocalTerminalCandidate(id: tab.id, directory: localFolder(of: tab) ?? tab.directory ?? "",
                                   isRunning: !tab.exited)
        }
        let recent = searchAllWindows ? windows.flatMap(\.terminalMRU) : window.terminalMRU
        return ExternalOpen.reusableLocalTerminal(at: directory, candidates: candidates, mostRecentFirst: recent)
    }

    private func reportInvalidDirectory(_ path: String) {
        activate(mainWindow)
        AppNotifications.show(title: "", message: String(format: String(localized: "Cannot open directory %@"), path), level: .error,
                              in: MainWindowManager.shared.window(for: mainWindow))
    }

    /// Finder "Open in Natty", `open` of a folder or script, and `-e` from the command line.
    /// Waits for the saved session on a cold launch, then adds and selects in the main window.
    func openLocalTerminals(at directories: [String], initialInput: String? = nil, reuseExisting: Bool = true) {
        guard !directories.isEmpty else { return }
        runAfterRestore { [weak self] in
            guard let self else { return }
            NSApp.activate()
            for directory in directories {
                self.openLocalTerminal(at: directory, initialInput: initialInput, in: self.mainWindow,
                                       reuseExisting: reuseExisting && initialInput == nil,
                                       searchAllWindows: reuseExisting && initialInput == nil)
            }
        }
    }

    /// Folders and files from `open`, Finder, or the Dock. A folder opens a shell there. A file opens
    /// a shell in its folder and types the quoted path plus Return, so a script runs and the shell stays.
    /// Files only run after the user allows them; the prompt waits for the restored session on a cold launch.
    func openFiles(_ urls: [URL]) {
        var items: [(path: String, isDirectory: Bool)] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            items.append((path: path, isDirectory: isDirectory.boolValue))
        }
        let opened = ExternalOpen.splitOpenedPaths(items)
        for directory in opened.directories {
            // Finder / `open -b` / GitHub Desktop pass the folder as a document URL.
            // Always open that folder; do not reuse a shell that may have since left it.
            openLocalTerminals(at: [directory], reuseExisting: false)
        }
        if opened.files.isEmpty {
            return
        }
        runAfterRestore { [weak self] in
            guard let self else { return }
            if !self.confirmExecution(of: opened.files) {
                return
            }
            for path in opened.files {
                let folder = (path as NSString).deletingLastPathComponent
                let input = ExternalOpen.shellQuoted(path) + "\r"
                self.openLocalTerminals(at: [folder], initialInput: input)
            }
        }
    }

    /// Allow is the default button, as in Ghostty.
    private func confirmExecution(of files: [String]) -> Bool {
        let prompt = ExternalOpen.executionPrompt(for: files)
        let alert = FamilyAlert()
        alert.messageText = prompt.title
        if let detail = prompt.detail {
            alert.informativeText = detail
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Allow"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// `--working-directory` / `-e` from the command line, possibly handed over by a second instance.
    func openRunRequest(_ request: ExternalRunRequest) {
        let directory = request.directory ?? LocalTerminal.homeDirectory
        let input = ExternalOpen.initialInput(for: request)
        // A bare folder from GitHub Desktop / `natty` should land in that directory, not focus a
        // shell that started there and later moved. Commands still get their own shell.
        let reuseExisting = false
        openLocalTerminals(at: [directory], initialInput: input, reuseExisting: reuseExisting)
    }

    /// Hands a new local shell its one-time input. Nil for every later call.
    func takeInitialInput(for id: UUID) -> String? {
        pendingInitialInput.removeValue(forKey: id)
    }

    func takeRemoteStartupCommand(for id: UUID) -> String? {
        pendingRemoteStartupCommands.removeValue(forKey: id)
    }

    func takeLocalStartupCommand(for id: UUID) -> String? {
        pendingLocalStartupCommands.removeValue(forKey: id)
    }

    func launchQuickCommand(_ request: QuickCommandRunRequest, in window: WindowState) async throws {
        guard !isRestoringSession, quickCommandContext(in: window) == request.context else { throw QuickCommandError.changedTarget }
        if let host = request.context.host {
            guard QuickCommand.validHost(host) else { throw QuickCommandError.invalidHost }
            let environment = await SSHLaunchEnvironment.shared.get()
            guard quickCommandContext(in: window) == request.context else { throw QuickCommandError.changedTarget }
            launchEnvironment = environment
            let tab = TerminalTab(id: UUID(), alias: host, generation: 0, exited: false, remoteDirectory: request.directory)
            pendingRemoteStartupCommands[tab.id] = request.startupCommand()
            activate(window)
            showSection(.terminals, in: window)
            add(tab, placement: .newTab, beside: window.selectedTabID ?? UUID(), in: window)
        } else {
            guard ExternalOpen.validatedDirectory(request.directory) != nil else { throw QuickCommandError.invalidDirectory }
            openLocalTerminal(at: request.directory, startupCommand: request.startupCommand(shell: LocalTerminal.shellExecutable), in: window)
        }
    }

    /// Reopens the main window and the terminals that were on screen when the app last quit.
    /// The window appears at once; terminals follow as soon as the login environment is known.
    func restoreLastSession() {
        guard !sessionRestored, !isRestoringSession else { return }
        isRestoringSession = true
        if networkRecoveryMonitor == nil {
            let monitor = NetworkRecoveryMonitor { [weak self] in self?.networkDidRecover() }
            networkRecoveryMonitor = monitor
            monitor.start()
        }
        let snapshot = launchSnapshot ?? SessionSnapshot.load()
        launchSnapshot = nil
        if let snapshot { restoreWindowStates(snapshot) }
        guard let snapshot, !snapshot.tabs.isEmpty else {
            showRestoredWindows()
            acceptSessionWrites = true
            finishRestore()
            return
        }
        showRestoredWindows()
        Task {
            let environment = await SSHLaunchEnvironment.shared.get()
            // 启动前已受理的打开请求也要保留，不能让它们覆盖整份存档。
            let earlyTabs = tabs
            if !earlyTabs.isEmpty { restoreWindowStates(snapshot) }
            reloadHosts()
            launchEnvironment = environment
            tabs = snapshot.tabs.compactMap { item in
                if let preview = item.preview {
                    guard FileManager.default.fileExists(atPath: preview) else { return nil }
                    return TerminalTab(id: item.id, alias: nil, generation: 0, exited: false, content: .preview(path: preview))
                }
                if item.files != nil {
                    return nil
                }
                if let alias = item.alias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
                    return TerminalTab(id: item.id, alias: alias, generation: item.generation ?? 0, exited: false,
                                       remoteDirectory: item.remoteDirectory,
                                       restoration: TerminalRestoration(departedAt: snapshot.departedAt, outputID: item.id))
                }
                if let directory = item.directory?.trimmingCharacters(in: .whitespacesAndNewlines), !directory.isEmpty {
                    return TerminalTab(
                        id: item.id,
                        alias: nil,
                        directory: LocalTerminal.launchDirectory(directory),
                        generation: item.generation ?? 0,
                        exited: false,
                        restoration: TerminalRestoration(departedAt: snapshot.departedAt, outputID: item.id)
                    )
                }
                return nil
            }
            let restoredIDs = Set(tabs.map(\.id))
            tabs.append(contentsOf: earlyTabs.filter { !restoredIDs.contains($0.id) })
            let live = Set(tabs.map(\.id))
            let terminals = Set(tabs.filter(\.hasTerminal).map(\.id))
            commandSidebars = Dictionary(uniqueKeysWithValues: snapshot.tabs.compactMap { item in
                guard terminals.contains(item.id), let state = item.commandSidebar else { return nil }
                return (item.id, state)
            })
            workspaces = Self.workspaces(snapshot.workspaces, keeping: live)
            syncBlocks()
            syncLooseMembers()
            for window in windows {
                syncSelection(in: window)
            }
            acceptSessionWrites = true
            persistSession()
            finishRestore()
        }
    }

    /// Natty has exactly one terminal window. Sessions saved from several windows
    /// (including a former quick terminal) are merged into its sidebar.
    private func restoreWindowStates(_ snapshot: SessionSnapshot) {
        snapshot.apply(to: mainWindow, keeping: Set(snapshot.tabs.map(\.id)))
        lastKeyWindowID = mainWindow.id
    }

    private func showRestoredWindows() {
        activate(mainWindow)
    }

    private func finishRestore() {
        LaunchSignpost.signposter.emitEvent("Session Restored")
        SSHTerminalRegistry.startMonitoring()
        isRestoringSession = false
        sessionRestored = true
        let queued = openRequestsAwaitingRestore
        openRequestsAwaitingRestore = []
        let needsDefault = isReopenPending && queued.isEmpty && needsDefaultTerminal
        isReopenPending = false
        // Finder、命令行和外部 URL 的明确打开请求优先。
        if needsDefault { openLocalTerminal(in: mainWindow, isDefault: true) }
        for open in queued {
            open()
        }
    }

    private func runAfterRestore(_ open: @escaping () -> Void) {
        if sessionRestored {
            open()
            return
        }
        openRequestsAwaitingRestore.append(open)
    }

    /// Flush the final output while native surfaces still exist, then commit
    /// the matching session metadata. No disk export runs during normal typing.
    func prepareForApplicationExit(detachProcesses: Bool = true) async throws {
        if acceptSessionWrites || !tabs.isEmpty {
            try SSHTerminalRegistry.saveOutputForApplicationExit(tabs: tabs)
        }
        flushSession()
        if detachProcesses { SSHTerminalRegistry.detachProcessesForApplicationExit() }
    }

    func terminateSessionsForQuit() async {
        var sessionIDs = Set(tabs.filter(\.hasTerminal).map(\.sessionID))
        // The previous sessions may still be awaiting attachment if Quit follows launch immediately.
        if !acceptSessionWrites, let snapshot = SessionSnapshot.load() {
            for tab in snapshot.tabs where tab.preview == nil && tab.files == nil {
                sessionIDs.insert("\(tab.id.uuidString)#\(tab.generation ?? 0)")
            }
        }
        await SSHTerminalRegistry.terminateProcessesForApplicationExit(sessionIDs: sessionIDs)
        await RemoteShell.closeSharedConnections()
    }

    func showSettings() {
        SettingsWindowController.shared.show(model: self)
    }

    func dismissSettings() {
        SettingsWindowController.shared.window?.performClose(nil)
    }

    /// Quits through the normal path (sessions and logs are saved first), then opens the app again.
    func requestRestart() {
        let parent = SettingsWindowController.shared.window.flatMap { $0.isVisible ? $0 : nil }
            ?? MainWindowManager.shared.window(for: mainWindow)
        guard !isQuitting, let window = parent else { return }
        let alert = FamilyAlert()
        alert.messageText = String(localized: "Restart Natty?")
        alert.informativeText = String(localized: "Terminal sessions keep running in the background and reconnect after the restart.")
        alert.addButton(withTitle: String(localized: "Restart"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn, !self.isQuitting else { return }
            self.isRestarting = true
            NSApp.terminate(nil)
        }
    }

    // MARK: - Reconnect

    /// 网络恢复或切换后，给失败的连接一轮新的重试；手动取消与正常连接不受影响。
    func networkDidRecover() {
        guard !isQuitting else { return }
        for index in tabs.indices {
            guard tabs[index].hasTerminal, !tabs[index].isLocal else { continue }
            if !tabs[index].exited {
                // 旧网络上的连接尝试可能尚未超时；不并发启动 SSH，失败后再用新网络重试。
                if case .connecting = tabs[index].connectionNotice {
                    connectionsAwaitingNetworkRecovery.insert(tabs[index].id)
                }
                continue
            }
            switch tabs[index].connectionNotice {
            case .failed, .waiting:
                tabs[index].reconnectAttempts = 0
                scheduleAutoReconnect(tabs[index].id)
            default: break
            }
        }
    }

    /// Reopen an exited local shell in place, preserving the panel and its current directory.
    func reopenLocalTerminal(_ tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }),
              tabs[index].hasTerminal, tabs[index].isLocal, tabs[index].exited else { return }
        if let directory = TerminalPaneActions.workingDirectory(of: tabs[index]) {
            tabs[index].directory = directory
        }
        SSHTerminalRegistry.destroy(tabs[index].sessionID)
        tabs[index].generation += 1
        tabs[index].exited = false
        tabs[index].restoration = nil
        tabs[index].connectionNotice = nil
        persistSession()
        if let window = window(containing: tabID) { selectOnly(tabID, in: window) }
    }

    func reconnect(_ tabID: UUID) {
        guard tabs.contains(where: { $0.id == tabID && $0.exited }) else { return }
        beginReconnect(tabID, automatic: false)
        if let window = window(containing: tabID) {
            window.selectedTabID = tabID
        }
    }

    /// 取消只停止本机正在启动的 SSH，不关闭终端，也不清空历史输出。
    func cancelReconnect(_ tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }),
              case .connecting = tabs[index].connectionNotice else { return }
        cancelAutoReconnect(tabID)
        cancelStableConnection(tabID)
        connectionsAwaitingNetworkRecovery.remove(tabID)
        SSHTerminalRegistry.cancelConnectionAttempt(tabs[index].sessionID)
        tabs[index].exited = true
        tabs[index].reconnecting = false
        tabs[index].connectionNotice = .disconnected
    }

    /// Reconnects every closed terminal in the workspace, in place.
    /// Terminals that are still connected are left alone.
    func reconnectWorkspace(_ workspaceID: UUID) {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return }
        let closed = tabs(in: workspace).filter { $0.isSession && $0.exited }.map(\.id)
        for id in closed {
            beginReconnect(id, automatic: false)
        }
    }

    /// The shell reported its directory. SSH keeps its host title while its subtitle and file
    /// operations follow the remote path.
    func noteWorkingDirectory(_ report: String, forSession sessionID: String) {
        guard let index = tabs.firstIndex(where: { $0.sessionID == sessionID }) else { return }
        var path = report
        if report.hasPrefix("file://"), let url = URL(string: report) {
            path = url.path
        }
        guard path.hasPrefix("/") else { return }
        if !tabs[index].isLocal, !tabs[index].exited,
           case .connecting = tabs[index].connectionNotice {
            tabs[index].connectionNotice = .recovered
            connectionsAwaitingNetworkRecovery.remove(tabs[index].id)
            scheduleStableConnection(tabs[index].id)
        }
        guard tabs[index].isLocal else {
            if tabs[index].remoteDirectory != path {
                tabs[index].remoteDirectory = path
                persistSession()
            }
            return
        }
        // Saving the session reads the kernel's resolved path (/private/tmp for /tmp); keep the same
        // form so the title does not flip between the two.
        var resolved = path
        if let real = realpath(path, nil) {
            resolved = String(cString: real)
            free(real)
        }
        if tabs[index].directory != resolved {
            tabs[index].directory = resolved
            persistSession()
        }
    }

    /// A shell exit closes the same pane as the context menu. SSH transport failures
    /// (255 or a signal) keep their output and reconnect path instead.
    func terminalDidExit(_ tabID: UUID, code: Int32?, lived: TimeInterval) {
        guard !isQuitting, let tab = tabs.first(where: { $0.id == tabID }) else { return }
        if tab.isLocal || (code != nil && code != 255) {
            closeTab(tabID)
        } else {
            markClosed(tabID, lived: lived)
        }
    }

    /// SSH 传输失败最多重试三次。快速断开也可能是网络故障，不能据此提前停止。
    func markClosed(_ tabID: UUID, lived: TimeInterval) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        cancelStableConnection(tabID)
        tabs[index].exited = true
        if connectionsAwaitingNetworkRecovery.remove(tabID) != nil {
            tabs[index].reconnectAttempts = 0
        }
        if tabs[index].isLocal {
            tabs[index].reconnecting = false
            cancelAutoReconnect(tabID)
            tabs[index].connectionNotice = .disconnected
            return
        }
        if tabs[index].reconnectAttempts < Self.maxAutoReconnectAttempts {
            scheduleAutoReconnect(tabID)
        } else {
            tabs[index].reconnecting = false
            cancelAutoReconnect(tabID)
            tabs[index].connectionNotice = .failed(tabs[index].reconnectAttempts)
        }
    }

    /// Runs ssh again inside the same terminal. The old output stays on screen above a divider.
    private func beginReconnect(_ tabID: UUID, automatic: Bool) {
        guard !isQuitting, let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        guard tabs[index].hasTerminal, !tabs[index].isLocal else { return }
        let notice: String
        if automatic {
            guard tabs[index].exited else { return }
            guard tabs[index].reconnectAttempts < Self.maxAutoReconnectAttempts else {
                tabs[index].reconnecting = false
                return
            }
            tabs[index].reconnectAttempts += 1
            notice = String(
                format: String(localized: "Connection lost, reconnecting (%lld/%lld)"),
                tabs[index].reconnectAttempts,
                Self.maxAutoReconnectAttempts
            )
        } else {
            cancelAutoReconnect(tabID)
            connectionsAwaitingNetworkRecovery.remove(tabID)
            tabs[index].reconnectAttempts = 0
            notice = String(localized: "Reconnecting")
        }
        tabs[index].reconnecting = false
        tabs[index].exited = false
        tabs[index].connectionNotice = .connecting(tabs[index].reconnectAttempts)
        RemoteShellStatus.shared.forget(sessionID: tabs[index].sessionID)
        if !SSHTerminalRegistry.restart(tabs[index].sessionID, notice: notice) {
            // No live terminal to reuse (should not happen); fall back to a fresh surface.
            SSHTerminalRegistry.destroy(tabs[index].sessionID)
            tabs[index].generation += 1
        }
    }

    private func scheduleAutoReconnect(_ tabID: UUID) {
        cancelAutoReconnect(tabID)
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        guard tabs[index].exited, !tabs[index].isLocal else { return }
        let attempt = tabs[index].reconnectAttempts
        guard attempt < Self.maxAutoReconnectAttempts else {
            tabs[index].reconnecting = false
            return
        }
        tabs[index].reconnecting = true
        tabs[index].connectionNotice = .waiting(attempt)
        let delay = Self.autoReconnectDelays[min(attempt, Self.autoReconnectDelays.count - 1)]
        autoReconnectTasks[tabID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.autoReconnectTasks[tabID] = nil
                self.beginReconnect(tabID, automatic: true)
            }
        }
    }

    private func cancelAutoReconnect(_ tabID: UUID) {
        autoReconnectTasks[tabID]?.cancel()
        autoReconnectTasks[tabID] = nil
    }

    private func scheduleStableConnection(_ tabID: UUID) {
        cancelStableConnection(tabID)
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let generation = tabs[index].generation
        stableConnectionTasks[tabID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.stableConnectionNanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.stableConnectionTasks[tabID] = nil
                guard let index = self.tabs.firstIndex(where: { $0.id == tabID }) else { return }
                guard self.tabs[index].generation == generation, !self.tabs[index].exited,
                      self.tabs[index].reconnectAttempts != 0 || self.tabs[index].reconnecting else { return }
                self.tabs[index].reconnectAttempts = 0
                self.tabs[index].reconnecting = false
            }
        }
    }

    private func cancelStableConnection(_ tabID: UUID) {
        stableConnectionTasks[tabID]?.cancel()
        stableConnectionTasks[tabID] = nil
    }

    // MARK: - Closing

    func closeTab(_ id: UUID) {
        closeTab(id, focusNext: true)
    }

    func closeTabs(_ ids: [UUID]) {
        let window: WindowState?
        if let id = ids.first {
            window = self.window(containing: id)
        } else {
            window = nil
        }
        for id in ids {
            closeTab(id, focusNext: false)
        }
        guard let window, let selected = window.selectedTabID,
              let tab = tabs.first(where: { $0.id == selected }),
              tab.hasTerminal, !tab.exited else { return }
        SSHTerminalRegistry.focus(tab.sessionID)
    }

    private func closeTab(_ id: UUID, focusNext: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let owner = window(containing: id)
        var nextSelection: UUID?
        if let owner, owner.selectedTabID == id {
            var workspaceMembers: [UUID] = []
            if let workspaceIndex = WorkspaceBoard.index(containing: id, in: workspaces) {
                workspaceMembers = workspaces[workspaceIndex].panel(containing: id).map { WorkspaceBoard.leafIDs($0.layout) } ?? []
            }
            nextSelection = WorkspaceBoard.selectionAfterClosing(
                id,
                workspaceMembers: workspaceMembers,
                sidebarOrder: sidebarOrder(in: owner)
            )
        }
        cancelAutoReconnect(id)
        cancelStableConnection(id)
        connectionsAwaitingNetworkRecovery.remove(id)
        pendingInitialInput[id] = nil
        pendingRemoteStartupCommands[id] = nil
        pendingLocalStartupCommands[id] = nil
        TerminalFind.shared.forget(tabs[index].sessionID)
        TerminalActivity.shared.forget(sessionID: tabs[index].sessionID)
        TerminalProgress.shared.forget(sessionID: tabs[index].sessionID)
        RemoteShellStatus.shared.forget(sessionID: tabs[index].sessionID)
        SSHTerminalRegistry.destroy(tabs[index].sessionID)
        commandSidebars[id] = nil
        commandExecutions[id] = nil
        tabs.remove(at: index)
        workspaces = WorkspaceBoard.extract(id, from: workspaces)
        for window in windows {
            for key in window.looseMembers.keys {
                window.looseMembers[key]?.removeAll { $0 == id }
            }
            window.sidebarSelection.remove(id)
            window.zoomedPanes = window.zoomedPanes.filter { $0.value != id }
            window.panelLastFocused = window.panelLastFocused.filter { $0.value != id }
            window.terminalMRU.removeAll { $0 == id }
            if window.sidebarAnchor == id {
                window.sidebarAnchor = nil
            }
        }
        if let owner {
            let order = sidebarOrder(in: owner)
            if owner.selectedTabID == id {
                if let nextSelection, order.contains(nextSelection) {
                    owner.selectedTabID = nextSelection
                } else {
                    owner.selectedTabID = order.first
                }
            }
            syncSelection(in: owner)
            if focusNext, let next = owner.selectedTabID,
               let tab = tabs.first(where: { $0.id == next }), tab.hasTerminal, !tab.exited {
                SSHTerminalRegistry.focus(tab.sessionID)
            }
        }
        persistSession()
    }

    func closeSelectedTab(in window: WindowState) {
        guard let selected = window.selectedTabID else { return }
        closeTab(selected)
    }

    // MARK: - Duplicate

    /// Alias or launch directory for another session like `source`: the same SSH host, or a local
    /// shell in the directory the source is in right now. Nil when the source cannot be copied.
    private func duplicateTarget(of source: TerminalTab) -> (alias: String?, directory: String?)? {
        if source.isLocal {
            let live = SSHTerminalRegistry.currentWorkingDirectory(for: source.sessionID) ?? source.directory
            guard let live, !live.isEmpty else { return nil }
            return (alias: nil, directory: LocalTerminal.launchDirectory(live))
        }
        guard let alias = source.alias, !alias.isEmpty else { return nil }
        return (alias: alias, directory: nil)
    }

    /// Opens another session of the same host, or another local shell in the same directory, and splits it.
    func duplicate(_ id: UUID, edge: SplitEdge) {
        guard edge != .center else { return }
        guard let source = tabs.first(where: { $0.id == id }) else { return }
        guard let target = duplicateTarget(of: source) else { return }
        duplicateSession(id, alias: target.alias, directory: target.directory, edge: edge)
    }

    /// Opens another session of the same host, or another local shell in the same directory, as a
    /// standalone sidebar row (no split). It goes into the loose group of its kind (Local Group or
    /// Ungrouped): right after the source when the source is in that group, else at the group's end.
    /// The copy becomes the selection.
    func duplicateAsTab(_ id: UUID, in window: WindowState) {
        guard let source = tabs.first(where: { $0.id == id }) else { return }
        guard let target = duplicateTarget(of: source) else { return }
        Task {
            let environment = await SSHLaunchEnvironment.shared.get()
            guard !Task.isCancelled else { return }
            guard tabs.contains(where: { $0.id == id }) else { return }
            launchEnvironment = environment
            // A source that only shows through the unlisted fallback is written down first,
            // so `place` can find it and put the copy right behind it.
            syncLooseMembers()
            let remoteDirectory = tabs.first(where: { $0.id == id })?.remoteDirectory
            let copy = TerminalTab(id: UUID(), alias: target.alias, directory: target.directory, generation: 0, exited: false,
                                   remoteDirectory: remoteDirectory)
            tabs.append(copy)
            let group = defaultLooseGroup(for: copy)
            var neighbor: UUID? = nil
            if looseTabs(in: group, window: window).contains(where: { $0.id == id }) {
                neighbor = id
            }
            place([copy.id], intoLoose: group, in: window, beside: neighbor, after: true)
            window.sidebarSelection = [copy.id]
            window.sidebarAnchor = copy.id
            selectTab(copy.id, in: window)
            persistSession()
        }
    }

    private func duplicateSession(_ id: UUID, alias: String?, directory: String?, edge: SplitEdge) {
        Task {
            let environment = await SSHLaunchEnvironment.shared.get()
            guard !Task.isCancelled else { return }
            guard let sourceIndex = tabs.firstIndex(where: { $0.id == id }) else { return }
            if let alias {
                guard tabs[sourceIndex].alias == alias else { return }
            } else {
                guard tabs[sourceIndex].isLocal else { return }
            }
            launchEnvironment = environment
            guard let window = window(containing: id) else { return }
            let copy = TerminalTab(id: UUID(), alias: alias, directory: directory, generation: 0, exited: false,
                                   remoteDirectory: tabs[sourceIndex].remoteDirectory)
            tabs.insert(copy, at: sourceIndex + 1)
            let block = window.blocks.first { block in
                if case .workspace = block { return false }
                return members(of: block, in: window).contains(id)
            }
            workspaces = WorkspaceBoard.drop(dragged: copy.id, onto: id, edge: edge, in: workspaces)
            adoptNewWorkspaces(in: window, replacing: block, near: id)
            window.sidebarSelection = [copy.id]
            window.sidebarAnchor = copy.id
            selectTab(copy.id, in: window)
        }
    }

    // MARK: - Opening panes beside a terminal

    /// Finder files dropped on a terminal's split, New Tab, or transfer circle. A folder opens a
    /// local shell there; a file opens a preview pane.
    func openDropped(_ urls: [URL], zone: DropZone, on id: UUID, in window: WindowState) {
        let placement: PanePlacement
        switch zone {
        case .splitLeft: placement = .split(.left)
        case .splitRight: placement = .split(.right)
        case .newTab: placement = .newTab
        case .transfer:
            guard let tab = tabs.first(where: { $0.id == id }) else { return }
            DropTransfer.run(urls, for: tab, model: self)
            return
        case .insertPath, .openInPlace:
            return
        }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                openLocalTerminal(at: url.path, placement: placement, beside: id, in: window)
            } else {
                open(.preview(path: url.path), placement: placement, beside: id, in: window)
            }
        }
    }

    /// A preview pane as its own sidebar row, or split beside `id`.
    func open(_ content: PaneContent, placement: PanePlacement, beside id: UUID, in window: WindowState) {
        let tab = TerminalTab(id: UUID(), alias: nil, generation: 0, exited: false, content: content)
        add(tab, placement: placement, beside: id, in: window)
    }

    /// A local shell in `directory`, as its own sidebar row or split beside `id`.
    func openLocalTerminal(at directory: String, placement: PanePlacement, beside id: UUID, in window: WindowState) {
        guard let validated = ExternalOpen.validatedDirectory(directory) else { reportInvalidDirectory(directory); return }
        Task {
            let environment = await SSHLaunchEnvironment.shared.get()
            guard !Task.isCancelled else { return }
            launchEnvironment = environment
            let tab = TerminalTab(
                id: UUID(),
                alias: nil,
                directory: validated,
                generation: 0,
                exited: false
            )
            add(tab, placement: placement, beside: id, in: window)
        }
    }

    /// An SSH session whose authenticated remote launch starts in `directory`.
    func openRemoteTerminal(_ host: String, at directory: String, placement: PanePlacement, beside id: UUID, in window: WindowState) {
        Task {
            let environment = await SSHLaunchEnvironment.shared.get()
            guard !Task.isCancelled else { return }
            launchEnvironment = environment
            let tab = TerminalTab(id: UUID(), alias: host, generation: 0, exited: false, remoteDirectory: directory)
            add(tab, placement: placement, beside: id, in: window)
        }
    }

    // MARK: - Files area

    /// Presentation changes never rebuild terminals or the file workspace.
    func updatePresentation(in window: WindowState, _ update: (inout WorkspacePresentation) -> Void) {
        var next = window.presentation
        update(&next)
        next.filesWidth = WorkspaceChromeLayout.storedFilesWidth(next.filesWidth)
        next.filesHeightRatio = WorkspaceChromeLayout.storedFilesHeightRatio(next.filesHeightRatio)
        guard next != window.presentation else { return }
        window.presentation = next
        persistSession()
    }

    func showSection(_ section: AppSection, in window: WindowState) {
        window.presentation.filesVisible = section == .files
        if section != .terminals {
            // The independent Files page releases input without destroying terminal surfaces.
            MainWindowManager.shared.window(for: window)?.makeFirstResponder(nil)
        }
        window.section = section
        if section == .terminals, let id = window.selectedTabID,
           let tab = tabs.first(where: { $0.id == id }), tab.hasTerminal {
            SSHTerminalRegistry.focus(tab.sessionID)
        }
        persistSession()
    }

    func hideFiles(in window: WindowState) {
        window.presentation.filesVisible = false
        showSection(.terminals, in: window)
    }

    func openFilesPage(in window: WindowState) {
        guard window.section != .files else { return }
        showFiles(for: window.selectedTabID, in: window)
    }

    /// File chrome may not itself accept typing. Release a terminal responder without
    /// disturbing a file filter, path editor or file list that already owns the keyboard.
    func focusFiles(in window: WindowState) {
        guard window.presentation.filesVisible else { return }
        if let native = MainWindowManager.shared.window(for: window),
           native.firstResponder is SSHTerminalNSView {
            native.makeFirstResponder(nil)
        }
        window.section = .files
    }

    func fileWorkspace(for window: WindowState) -> FileWorkspace {
        FileBrowserStore.shared.workspace(for: window, model: self)
    }

    /// The Files area on the host of terminal `id`, in its current folder: that host's tab (a new
    /// one on the right), or a tab on this Mac. Without a terminal it just opens.
    func showFiles(for id: UUID?, in window: WindowState, preserveRemoteDirectory: Bool = false) {
        window.filesSourceTabID = id
        updatePresentation(in: window) { $0.filesVisible = true }
        let workspace = fileWorkspace(for: window)
        if let id, let tab = tabs.first(where: { $0.id == id }) {
            if let alias = tab.alias, !alias.isEmpty {
                let existing = workspace.allTabs.contains { $0.fileSystem.host == alias }
                workspace.openRemote(host: alias, at: preserveRemoteDirectory && existing ? nil : tab.remoteDirectory)
            } else {
                workspace.showLocal(localFolder(of: tab))
            }
        }
        if id == nil { workspace.showLocal(nil) }
        showSection(.files, in: window)
    }

    /// Sidebar rows dropped on a pane of the Files area (`group`) or on the Files button (nil): one
    /// tab per host (an open one is reused), and a new tab for each terminal on this Mac.
    func openFiles(forTabs ids: [UUID], in group: UUID? = nil, window: WindowState) {
        let workspace = fileWorkspace(for: window)
        var seenHosts = Set<String>()
        for id in ids {
            guard let tab = tabs.first(where: { $0.id == id }) else { continue }
            if let alias = tab.alias, !alias.isEmpty {
                guard seenHosts.insert(alias).inserted else { continue }
                workspace.openRemote(host: alias, at: tab.remoteDirectory, in: group)
            } else if let folder = localFolder(of: tab) {
                workspace.addLocalTab(at: folder, in: group)
                if group == nil { workspace.showLocal(nil) }
            }
        }
        showSection(.files, in: window)
    }

    /// Hosts chosen in the picker while it opens file tabs, in the pane whose + opened it.
    func openFilesTabs(hosts aliases: [String], in window: WindowState) {
        window.hostPickerPresented = false
        let workspace = fileWorkspace(for: window)
        for alias in aliases {
            workspace.openRemote(host: alias, at: nil, in: workspace.pickerGroupID)
        }
        showSection(.files, in: window)
    }

    private func localFolder(of tab: TerminalTab) -> String? {
        if tab.hasTerminal {
            return SSHTerminalRegistry.currentWorkingDirectory(for: tab.sessionID) ?? tab.directory
        }
        if case .preview(let path) = tab.content {
            return (path as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// ⌥⌘O: from a terminal to its files, and back.
    func toggleSection(in window: WindowState) {
        if window.presentation.filesVisible {
            hideFiles(in: window)
        } else {
            openFilesPage(in: window)
        }
    }

    /// "Open in Terminal" from the Files area: a new terminal row in `folder`, on `host` or this Mac.
    func openTerminal(at folder: String, host: String?, in window: WindowState) {
        showSection(.terminals, in: window)
        let beside = window.selectedTabID ?? UUID()
        if let host {
            openRemoteTerminal(host, at: folder, placement: .newTab, beside: beside, in: window)
        } else {
            openLocalTerminal(at: folder, placement: .newTab, beside: beside, in: window)
        }
    }

    private func add(_ tab: TerminalTab, placement: PanePlacement, beside id: UUID, in window: WindowState) {
        if isRestoringSession {
            runAfterRestore { [weak self] in self?.add(tab, placement: placement, beside: id, in: window) }
            return
        }
        let sourceIndex = tabs.firstIndex { $0.id == id }
        switch placement {
        case .split(let edge) where sourceIndex != nil:
            tabs.insert(tab, at: sourceIndex! + 1)
            let block = window.blocks.first { block in
                if case .workspace = block { return false }
                return members(of: block, in: window).contains(id)
            }
            workspaces = WorkspaceBoard.drop(dragged: tab.id, onto: id, edge: edge, in: workspaces)
            adoptNewWorkspaces(in: window, replacing: block, near: id)
        default:
            syncLooseMembers()
            tabs.append(tab)
            let group = defaultLooseGroup(for: tab)
            var neighbor: UUID? = nil
            if looseTabs(in: group, window: window).contains(where: { $0.id == id }) {
                neighbor = id
            }
            place([tab.id], intoLoose: group, in: window, beside: neighbor, after: true)
        }
        window.sidebarSelection = [tab.id]
        window.sidebarAnchor = tab.id
        selectTab(tab.id, in: window)
    }

    func duplicateFocused(downward: Bool, in window: WindowState) {
        guard let selected = window.selectedTabID else { return }
        duplicate(selected, edge: downward ? .bottom : .right)
    }

    // MARK: - Pane focus

    /// Next or previous pane of the visible workspace in sidebar order, wrapping at the ends.
    /// Returns false when there is nothing to switch to, so the key can reach the terminal.
    func focusAdjacentPane(forward: Bool, in window: WindowState) -> Bool {
        guard let selected = window.selectedTabID, let root = displayRoot(in: window) else { return false }
        let ids = WorkspaceBoard.leafIDs(root)
        guard ids.count >= 2, let index = ids.firstIndex(of: selected) else { return false }
        var next = index + (forward ? 1 : -1)
        if next < 0 {
            next = ids.count - 1
        } else if next >= ids.count {
            next = 0
        }
        selectTab(ids[next], in: window)
        return true
    }

    /// ⌘1…⌘8 pick a sidebar position and ⌘9 the last terminal (`number` nil). False when there is no such
    /// terminal, so the key can reach the terminal.
    func selectTerminal(number: Int?, in window: WindowState) -> Bool {
        let order = panelRows(in: window).map(\.focusedTabID)
        var target: UUID?
        if let number {
            target = WorkspaceBoard.terminal(number: number, in: order)
        } else {
            target = order.last
        }
        guard let target else { return false }
        selectOnly(target, in: window)
        return true
    }

    /// Previous or next terminal in sidebar order, across workspaces, wrapping at the ends.
    func selectAdjacentTerminal(forward: Bool, in window: WindowState) -> Bool {
        let order = panelRows(in: window).map(\.focusedTabID)
        guard let target = WorkspaceBoard.adjacentTerminal(to: window.selectedTabID, forward: forward, in: order) else {
            return false
        }
        selectOnly(target, in: window)
        return true
    }

    /// The pane on that side of the current one, by on-screen position. At the edge of a split the key is still consumed.
    func focusPane(toward direction: PaneDirection, in window: WindowState) -> Bool {
        guard let selected = window.selectedTabID, let root = displayRoot(in: window) else { return false }
        let frames = PaneLayout.frames(of: root, in: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        guard frames.count >= 2 else { return false }
        guard let target = PaneLayout.neighbor(of: selected, toward: direction, frames: frames) else {
            return true
        }
        selectTab(target, in: window)
        return true
    }

    /// Moves the focused pane one step in `direction`, past its nearest neighbor on that side.
    func movePane(toward direction: PaneDirection, in window: WindowState) -> Bool {
        guard let selected = window.selectedTabID, let root = displayRoot(in: window) else { return false }
        let frames = PaneLayout.frames(of: root, in: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        guard frames.count >= 2 else { return false }
        if let panel = selectedPanel(in: window) {
            window.zoomedPanes[panel.id] = nil
        }
        guard let neighbor = PaneLayout.neighbor(of: selected, toward: direction, frames: frames) else {
            return true
        }
        let edge: SplitEdge
        switch direction {
        case .left: edge = .left
        case .right: edge = .right
        case .up: edge = .top
        case .down: edge = .bottom
        }
        workspaces = WorkspaceBoard.drop(dragged: selected, onto: neighbor, edge: edge, in: workspaces)
        persistSession()
        return true
    }

    // MARK: - Merge / split from the sidebar menu

    func mergeSidebar(_ ids: [UUID], onto target: UUID, as layout: WorkspaceLayout, in window: WindowState) {
        let ordered = sidebarOrder(in: window).filter { ids.contains($0) }
        guard ordered.count >= 2 else { return }
        let targetBlock = window.blocks.first { members(of: $0, in: window).contains(target) }
        clearPanelZoom(for: ordered)
        workspaces = WorkspaceBoard.combine(ordered, onto: target, as: layout, in: workspaces)
        removeFromLooseGroups(ordered)
        adoptNewWorkspaces(in: window, replacing: targetBlock, near: target)
        window.sidebarSelection = Set(ordered)
        window.sidebarAnchor = target
        selectTab(target, in: window)
        persistSession()
    }

    func createAreaFromSidebar(_ ids: [UUID], in window: WindowState) {
        let ordered = sidebarOrder(in: window).filter { ids.contains($0) }
        guard sidebarCanCreateArea(ordered) else { return }
        createWorkspace(from: ordered, atBlockIndex: blockIndex(ofFirst: ordered, in: window), in: window)
    }

    func splitSidebar(_ ids: [UUID], in window: WindowState) {
        clearPanelZoom(for: ids)
        workspaces = WorkspaceBoard.detach(sessionIDs(ids), in: workspaces)
        persistSession()
        if let selected = window.selectedTabID { selectTab(selected, in: window) }
    }

    func removeSidebarFromWorkspace(_ ids: [UUID], in window: WindowState) {
        let ordered = completePanelMembers(ids, in: window)
        let rows = panelRows(in: window).filter { row in ordered.contains(row.focusedTabID) }
        for row in rows {
            let tab = tabs.first { $0.id == row.focusedTabID }
            place(row.leafIDs, intoLoose: defaultLooseGroup(for: tab), in: window, beside: nil, after: true)
        }
        select(ordered, in: window)
        persistSession()
    }

    /// Pane-title menus act on one terminal rather than the complete sidebar row.
    func removePaneFromWorkspace(_ id: UUID, in window: WindowState) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        place([id], intoLoose: defaultLooseGroup(for: tab), in: window, beside: nil, after: true)
        selectOnly(id, in: window)
        persistSession()
    }

    func splitWorkspacePanels(_ workspaceID: UUID) {
        guard let workspace = workspace(for: workspaceID) else { return }
        clearPanelZoom(for: workspace.members)
        workspaces = WorkspaceBoard.detach(workspace.members, in: workspaces)
        persistSession()
    }

    /// Where the block holding the first of `ids` sits, so a new workspace appears near it.
    private func blockIndex(ofFirst ids: [UUID], in window: WindowState) -> Int {
        for (index, block) in window.blocks.enumerated() {
            let members = members(of: block, in: window)
            if ids.contains(where: { members.contains($0) }) {
                return index
            }
        }
        return window.blocks.count
    }

    // MARK: - Drag and drop

    /// Dragging a selected row takes the whole selection along, in sidebar order.
    func beginDrag(_ id: UUID, in window: WindowState) {
        guard tabs.contains(where: { $0.id == id && $0.isSession }) else { return }
        window.draggingBlock = nil
        var ids = completePanelMembers(sidebarTargets(clicking: id, in: window), in: window).filter { candidate in
            tabs.contains { $0.id == candidate && $0.isSession }
        }
        if let index = ids.firstIndex(of: id) {
            ids.remove(at: index)
        }
        ids.insert(id, at: 0)
        window.draggingTabID = id
        window.draggingTabIDs = ids
        window.dropEpoch += 1
    }

    func endDrag(in window: WindowState) {
        window.draggingTabID = nil
        window.draggingTabIDs = []
        window.draggingBlock = nil
        window.dropHighlight = nil
        window.dropEpoch += 1
        for other in windows where other.dropHighlight != nil {
            other.dropHighlight = nil
        }
    }

    /// After a drop the moved terminals are the selection, with the first one focused.
    private func select(_ ids: [UUID], in window: WindowState) {
        guard let first = ids.first else { return }
        window.selectedTabID = first
        revealSidebarRow(for: first, in: window)
        rememberFocus(first, in: window)
        window.sidebarSelection = Set(ids)
        window.sidebarAnchor = first
    }

    /// Live session terminals among `ids`, in the given order, without repeats.
    private func sessionIDs(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { id in
            guard seen.insert(id).inserted else { return false }
            return tabs.contains { $0.id == id && $0.isSession }
        }
    }

    /// Every dragged terminal lands on `target`'s `edge` in `window`. The first splits the target;
    /// the rest line up after it on the same axis, so a group stays together.
    func dropTabs(_ ids: [UUID], onto target: UUID, edge: SplitEdge, in window: WindowState) {
        let dragged = sessionIDs(ids).filter { $0 != target }
        guard let first = dragged.first else { return }
        guard tabs.contains(where: { $0.id == target && $0.isSession }) else { return }
        let sources = Set(dragged.compactMap { self.window(containing: $0)?.id })
        let targetBlock = window.blocks.first { members(of: $0, in: window).contains(target) }
        clearPanelZoom(for: dragged + [target])
        var next = WorkspaceBoard.drop(dragged: first, onto: target, edge: edge, in: workspaces)
        var previous = first
        for id in dragged.dropFirst() {
            next = WorkspaceBoard.drop(dragged: id, onto: previous, edge: WorkspaceBoard.continuation(of: edge), in: next)
            previous = id
        }
        workspaces = next
        removeFromLooseGroups(dragged)
        adoptNewWorkspaces(in: window, replacing: targetBlock, near: target)
        select(dragged, in: window)
        for source in sources.compactMap({ self.window(for: $0) }) where source.id != window.id {
            syncSelection(in: source)
        }
        persistSession()
    }

    /// Dragged terminals join `workspaceID` beside `target`, or at its end when `target` is nil.
    /// Members that are already inside only move; the split shape is kept for them.
    func joinWorkspace(_ ids: [UUID], _ workspaceID: UUID, beside target: UUID?, after: Bool, detach: Bool = false) {
        let dragged = sessionIDs(ids).filter { $0 != target }
        guard !dragged.isEmpty else { return }
        let sources = Set(dragged.compactMap { self.window(containing: $0)?.id })
        if detach { clearPanelZoom(for: dragged) }
        var next = detach ? WorkspaceBoard.detach(dragged, in: workspaces) : workspaces
        var anchor = target
        var anchorAfter = after
        var handled = Set<UUID>()
        for id in dragged {
            if handled.contains(id) { continue }
            if !detach, let source = WorkspaceBoard.index(containing: id, in: next),
               let panel = next[source].panel(containing: id),
               Set(WorkspaceBoard.leafIDs(panel.layout)).isSubset(of: Set(dragged)) {
                let targetPanel = anchor.flatMap { leaf in next.first(where: { $0.id == workspaceID })?.panel(containing: leaf)?.id }
                next = WorkspaceBoard.movePanel(panel.id, to: workspaceID, beside: targetPanel, after: anchorAfter, in: next)
                handled.formUnion(WorkspaceBoard.leafIDs(panel.layout))
                anchor = WorkspaceBoard.leafIDs(panel.layout).last
                anchorAfter = true
                continue
            }
            if let anchor {
                next = WorkspaceBoard.join(id, beside: anchor, after: anchorAfter, to: workspaceID, in: next)
            } else {
                next = WorkspaceBoard.join(id, to: workspaceID, in: next)
            }
            anchor = id
            anchorAfter = true
        }
        guard next != workspaces else { return }
        workspaces = next
        removeFromLooseGroups(dragged)
        if let home = window(showing: workspaceID) {
            select(dragged, in: home)
            for source in sources.compactMap({ self.window(for: $0) }) where source.id != home.id {
                syncSelection(in: source)
            }
        }
        persistSession()
    }

    /// Sidebar member order is also the order of the sessions occupying the split's existing slots.
    func dropTerminals(_ ids: [UUID], beside target: UUID, after: Bool, in window: WindowState) {
        let dragged = sessionIDs(ids).filter { $0 != target }
        guard !dragged.isEmpty, !ids.contains(target),
              let row = panelRow(for: target, in: window), row.isSplit else { return }
        if Set(dragged).isSubset(of: Set(row.leafIDs)) {
            let next = WorkspaceBoard.reorderTerminals(dragged, beside: target, after: after, in: workspaces)
            guard next != workspaces else { return }
            clearPanelZoom(for: row.leafIDs)
            workspaces = next
            select(dragged, in: window)
            persistSession()
        } else {
            dropTabs(dragged, onto: target, edge: after ? .right : .left, in: window)
        }
    }

    func canMoveToLooseGroup(_ ids: [UUID], _ block: SidebarBlock, in window: WindowState) -> Bool {
        guard block.isLoose else { return false }
        let wanted = Set(ids)
        let rows = windows.flatMap { panelRows(in: $0) }.filter { !wanted.isDisjoint(with: $0.leafIDs) }
        return !rows.isEmpty && rows.allSatisfy {
            connectionGroup(for: $0.leafIDs.filter { wanted.contains($0) }) == connectionGroup(for: block)
        }
    }

    /// Dragged terminals leave their workspaces and become standalone rows of `block` in `window`,
    /// beside `target` when it is in that group, otherwise at the end.
    func moveToLooseGroup(_ ids: [UUID], _ block: SidebarBlock, in window: WindowState, beside target: UUID?, after: Bool) {
        let dragged = sessionIDs(ids).filter { $0 != target }
        guard !dragged.isEmpty, canMoveToLooseGroup(dragged, block, in: window) else { return }
        let sources = Set(dragged.compactMap { self.window(containing: $0)?.id })
        place(dragged, intoLoose: block, in: window, beside: target, after: after)
        select(dragged, in: window)
        for source in sources.compactMap({ self.window(for: $0) }) where source.id != window.id {
            syncSelection(in: source)
        }
        persistSession()
    }

    /// Creates a workspace with independent panels at the requested sidebar position.
    func createWorkspace(from ids: [UUID], atBlockIndex blockIndex: Int, in window: WindowState) {
        let dragged = sessionIDs(ids.flatMap { id in
            self.window(containing: id).map { completePanelMembers([id], in: $0) } ?? []
        })
        guard !dragged.isEmpty else { return }
        let sources = Set(dragged.compactMap { self.window(containing: $0)?.id })
        let before = Set(workspaces.filter(\.isGrouped).map(\.id))
        let next = WorkspaceBoard.create(dragged, in: workspaces)
        guard next != workspaces else { return }
        workspaces = next
        removeFromLooseGroups(dragged)
        if let created = workspaces.first(where: { $0.isGrouped && !before.contains($0.id) }) {
            for other in windows {
                other.blocks.removeAll { $0 == .workspace(created.id) }
            }
            var blocks = window.blocks
            blocks.insert(.workspace(created.id), at: min(max(blockIndex, 0), blocks.count))
            window.blocks = blocks
        }
        select(dragged, in: window)
        for source in sources.compactMap({ self.window(for: $0) }) where source.id != window.id {
            syncSelection(in: source)
        }
        persistSession()
    }

    /// A whole block's members merge into another block of `target` window.
    func mergeBlock(_ dragged: SidebarBlock, from source: WindowState, into targetBlock: SidebarBlock, in target: WindowState) {
        guard dragged != targetBlock || source.id != target.id else { return }
        let ids = members(of: dragged, in: source)
        guard !ids.isEmpty else { return }
        switch targetBlock {
        case .workspace(let workspaceID):
            if case .workspace(let sourceID) = dragged {
                workspaces = WorkspaceBoard.joinWorkspace(sourceID, to: workspaceID, in: workspaces)
                select(ids, in: target)
                syncSelection(in: source)
                persistSession()
            } else {
                joinWorkspace(ids, workspaceID, beside: nil, after: true)
            }
        case .localGroup, .ungrouped, .mixedGroup:
            moveToLooseGroup(ids, targetBlock, in: target, beside: nil, after: true)
        }
    }

    /// A whole block lands on a pane edge in a content area.
    func dropBlock(_ dragged: SidebarBlock, from source: WindowState, onto target: UUID, edge: SplitEdge, in window: WindowState) {
        let ids = members(of: dragged, in: source)
        guard !ids.isEmpty, !ids.contains(target) else { return }
        dropTabs(ids, onto: target, edge: edge, in: window)
    }

    /// A block dragged into a sidebar gap moves to that position.
    func dropBlock(_ dragged: SidebarBlock, from source: WindowState, intoGap index: Int, of target: WindowState) {
        guard source.id == target.id else {
            let ids = members(of: dragged, in: source)
            guard !ids.isEmpty else { return }
            if case .workspace = dragged {
                source.blocks.removeAll { $0 == dragged }
                target.blocks.removeAll { $0 == dragged }
                target.blocks.insert(dragged, at: min(max(index, 0), target.blocks.count))
                select(ids, in: target)
                syncSelection(in: source)
                persistSession()
            } else {
                moveToLooseGroup(ids, dragged, in: target, beside: nil, after: true)
            }
            return
        }
        reorderSidebarBlock(dragged, toIndex: index, in: target)
    }

    /// Puts standalone terminals into a loose list, pulling them out of any workspace and every other list first.
    private func place(_ ids: [UUID], intoLoose block: SidebarBlock, in window: WindowState, beside target: UUID?, after: Bool) {
        guard block.isLoose else { return }
        let wanted = Set(ids)
        var handled = Set<UUID>()
        for id in ids {
            if handled.contains(id) { continue }
            if let source = WorkspaceBoard.index(containing: id, in: workspaces),
               let panel = workspaces[source].panel(containing: id),
               Set(WorkspaceBoard.leafIDs(panel.layout)).isSubset(of: wanted) {
                workspaces = WorkspaceBoard.movePanel(panel.id, to: nil, in: workspaces)
                handled.formUnion(WorkspaceBoard.leafIDs(panel.layout))
            } else {
                workspaces = WorkspaceBoard.extract(id, from: workspaces)
            }
        }
        removeFromLooseGroups(ids)
        var list = window.looseMembers[block] ?? []
        var destination = list.count
        if let target, let index = list.firstIndex(of: target) {
            let targetLeaves = panelRow(for: target, in: window)?.leafIDs ?? [target]
            let indices = list.indices.filter { targetLeaves.contains(list[$0]) }
            destination = after ? (indices.max() ?? index) + 1 : (indices.min() ?? index)
        }
        list.insert(contentsOf: ids, at: destination)
        window.looseMembers[block] = list
    }

    private func removeFromLooseGroups(_ ids: [UUID]) {
        let set = Set(ids)
        for window in windows {
            for key in window.looseMembers.keys {
                window.looseMembers[key]?.removeAll { set.contains($0) }
            }
        }
    }

    /// A drop or duplicate may have created a workspace out of a standalone pane. That new block
    /// takes the place the pane had in `window`'s sidebar (`replacing`), or goes right before the loose groups.
    private func adoptNewWorkspaces(in window: WindowState, replacing block: SidebarBlock?, near tab: UUID) {
        var listed = Set<UUID>()
        for other in windows {
            for case .workspace(let id) in other.blocks {
                listed.insert(id)
            }
        }
        for workspace in workspaces where workspace.isGrouped && !listed.contains(workspace.id) {
            var blocks = window.blocks
            var index = blocks.count
            if let block, let found = blocks.firstIndex(of: block) {
                index = found
            } else if let found = blocks.firstIndex(where: { $0.isLoose }) {
                index = found
            }
            blocks.insert(.workspace(workspace.id), at: index)
            window.blocks = blocks
        }
    }

    // MARK: - Workspace menu

    /// Stores a sidebar title. A blank name returns to the generated title.
    func renameWorkspace(_ id: UUID, to name: String) {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored: String? = trimmed.isEmpty ? nil : trimmed
        if workspaces[index].name == stored { return }
        workspaces[index].name = stored
        persistSession()
    }

    /// Drops the workspace. Members stay open in the same window's loose groups.
    func dissolveWorkspace(_ workspaceID: UUID) {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return }
        let home = window(showing: workspaceID) ?? keyWindow
        let members = workspace.members
        workspaces = WorkspaceBoard.dissolve(workspaceID, in: workspaces)
        if let home {
            removeFromLooseGroups(members)
            for panel in workspace.panels {
                let ids = WorkspaceBoard.leafIDs(panel.layout)
                let tab = ids.first.flatMap { id in tabs.first { $0.id == id } }
                home.looseMembers[defaultLooseGroup(for: tab), default: []] += ids
            }
        }
        persistSession()
    }

    func applyWorkspaceLayout(_ workspaceID: UUID, _ layout: WorkspaceLayout) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        clearPanelZoom(for: workspaces[index].members)
        workspaces[index] = WorkspaceBoard.apply(layout, to: workspaces[index])
        persistSession()
    }

    func setSplitRatio(_ id: UUID, to ratio: CGFloat) {
        workspaces = WorkspaceBoard.setRatio(id, to: ratio, in: workspaces)
        persistSession()
    }

    /// Double-click on a divider: size the split so every pane along it gets the same share.
    func evenOutSplit(_ id: UUID) {
        for panel in workspaces.flatMap(\.panels) {
            if let ratio = PaneLayout.evenRatio(for: id, in: panel.layout) {
                setSplitRatio(id, to: ratio)
                return
            }
        }
    }

    /// Start of a drag on one divider segment. Returns the split that segment resizes from now on,
    /// nil when the layout cannot be separated there (the caller then resizes the whole split).
    func detachDividerSegment(_ segment: Int, of splitID: UUID, in rect: CGRect) -> UUID? {
        for index in workspaces.indices {
            for panelIndex in workspaces[index].panels.indices {
                guard let detached = PaneLayout.detachSegment(segment, of: splitID, in: workspaces[index].panels[panelIndex].layout, rect: rect) else { continue }
                workspaces[index].panels[panelIndex].layout = detached.0
                persistSession()
                return detached.1
            }
        }
        return nil
    }

    // MARK: - Helpers

    private func activate(_ window: WindowState) {
        MainWindowManager.shared.show(window, model: self)
    }

    /// Shell integration is optional; the owned local process still exposes its current directory.
    func refreshLocalWorkingDirectories() {
        if syncLocalWorkingDirectories() { persistSession() }
    }

    @discardableResult
    private func syncLocalWorkingDirectories() -> Bool {
        var changed = false
        for index in tabs.indices where tabs[index].isLocal && tabs[index].hasTerminal && !tabs[index].exited {
            guard let live = SSHTerminalRegistry.currentWorkingDirectory(for: tabs[index].sessionID) else { continue }
            if tabs[index].directory != live {
                tabs[index].directory = live
                changed = true
            }
        }
        return changed
    }

    /// Sidebar structure is normalized at once; the snapshot itself is written shortly after.
    func persistSession() {
        guard acceptSessionWrites else { return }
        syncBlocks()
        syncLooseMembers()
        guard pendingSessionWrite == nil else { return }
        pendingSessionWrite = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.sessionWriteDelay)
            guard !Task.isCancelled else { return }
            self?.flushSession()
        }
    }

    /// Quitting and leaving the app cannot wait for the coalesced write.
    func flushSession() {
        pendingSessionWrite?.cancel()
        pendingSessionWrite = nil
        guard acceptSessionWrites else { return }
        syncLocalWorkingDirectories()
        syncBlocks()
        syncLooseMembers()
        let snapshot = SessionSnapshot(
            tabs: tabs.compactMap { tab in
                switch tab.content {
                case .terminal:
                    break
                case .preview(let path):
                    return SessionSnapshot.Tab(id: tab.id, alias: nil, preview: path)
                }
                if let alias = tab.alias, !alias.isEmpty {
                    return SessionSnapshot.Tab(id: tab.id, alias: alias, directory: nil, remoteDirectory: tab.remoteDirectory,
                                               generation: tab.generation, commandSidebar: commandSidebars[tab.id])
                }
                guard let directory = tab.directory, !directory.isEmpty else { return nil }
                return SessionSnapshot.Tab(id: tab.id, alias: nil, directory: directory, generation: tab.generation,
                                           commandSidebar: commandSidebars[tab.id])
            },
            workspaces: workspaces,
            windows: windows.map { window in
                SessionSnapshot.Window(
                    id: window.id,
                    name: nil,
                    frame: window.frame.map { SessionSnapshot.Frame($0) },
                    blocks: window.blocks,
                    localGroup: window.looseMembers[.localGroup] ?? [],
                    ungrouped: window.looseMembers[.ungrouped] ?? [],
                    mixedGroup: window.looseMembers[.mixedGroup] ?? [],
                    selected: window.selectedTabID,
                    section: window.section,
                    presentation: window.presentation,
                    panelLastFocused: window.panelLastFocused,
                    panelTitles: window.panelTitles,
                    terminalMRU: window.terminalMRU,
                    zoomedPanes: window.zoomedPanes,
                    filesSourceTabID: window.filesSourceTabID
                )
            },
            keyWindow: keyWindow?.id,
            departedAt: isQuitting ? Date() : nil
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: SessionSnapshot.storageKey)
    }

    private static func workspaces(_ workspaces: [Workspace], keeping known: Set<UUID>) -> [Workspace] {
        WorkspaceBoard.keeping(known, in: workspaces)
    }

}

/// What is written to UserDefaults. Older snapshots had one implicit window; those fields still decode.
struct SessionSnapshot: Codable {
    struct Tab: Codable {
        var id: UUID
        var alias: String?
        var directory: String? = nil
        var remoteDirectory: String? = nil
        var generation: Int? = nil
        var preview: String? = nil
        /// File panes of an earlier build; such tabs are dropped at launch.
        var files: FileBrowserTarget? = nil
        var commandSidebar: TerminalCommandSidebarState? = nil
    }

    struct Frame: Codable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        init(_ rect: CGRect) {
            x = rect.origin.x
            y = rect.origin.y
            width = rect.width
            height = rect.height
        }

        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    struct Window: Codable {
        var id: UUID
        var name: String?
        var frame: Frame?
        var blocks: [SidebarBlock]
        var localGroup: [UUID]
        var ungrouped: [UUID]
        var mixedGroup: [UUID]? = nil
        var selected: UUID?
        var section: AppSection? = nil
        var presentation: WorkspacePresentation? = nil
        var panelLastFocused: [UUID: UUID]? = nil
        var panelTitles: [UUID: String]? = nil
        var terminalMRU: [UUID]? = nil
        var zoomedPanes: [UUID: UUID]? = nil
        var filesSourceTabID: UUID? = nil
    }

    static let storageKey = "session.openTabs"
    static let currentVersion = 2

    enum CodingKeys: String, CodingKey {
        case tabs
        case workspaces
        case windows
        case keyWindow
        case selected
        case layout
        case sidebarBlocks
        case localGroup
        case ungrouped
        case version
        case departedAt
    }

    var tabs: [Tab]
    var version: Int = currentVersion
    var workspaces: [Workspace]
    var windows: [Window]?
    var keyWindow: UUID?
    /// Only a graceful app exit records a departure; ordinary saves clear the old value.
    var departedAt: Date?
    /// Pre-multi-window fields, read only when `windows` is missing.
    var selected: UUID?
    var layout: PaneNode?
    var sidebarBlocks: [SidebarBlock]?
    var localGroup: [UUID]?
    var ungrouped: [UUID]?

    init(tabs: [Tab], workspaces: [Workspace], windows: [Window], keyWindow: UUID?, departedAt: Date? = nil) {
        self.tabs = tabs
        self.workspaces = workspaces
        self.windows = windows
        self.keyWindow = keyWindow
        self.departedAt = departedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        departedAt = try container.decodeIfPresent(Date.self, forKey: .departedAt)
        tabs = try container.decode([Tab].self, forKey: .tabs)
        selected = try container.decodeIfPresent(UUID.self, forKey: .selected)
        layout = try container.decodeIfPresent(PaneNode.self, forKey: .layout)
        let stored = try container.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? []
        if !stored.isEmpty {
            workspaces = stored
        } else if let layout, case .split = layout {
            workspaces = [Workspace(id: UUID(), number: 1, layout: layout)]
        } else {
            workspaces = []
        }
        sidebarBlocks = try container.decodeIfPresent([SidebarBlock].self, forKey: .sidebarBlocks)
        localGroup = try container.decodeIfPresent([UUID].self, forKey: .localGroup)
        ungrouped = try container.decodeIfPresent([UUID].self, forKey: .ungrouped)
        windows = try container.decodeIfPresent([Window].self, forKey: .windows)
        keyWindow = try container.decodeIfPresent(UUID.self, forKey: .keyWindow)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(tabs, forKey: .tabs)
        try container.encode(workspaces, forKey: .workspaces)
        try container.encodeIfPresent(windows, forKey: .windows)
        try container.encodeIfPresent(keyWindow, forKey: .keyWindow)
        try container.encodeIfPresent(departedAt, forKey: .departedAt)
    }

    /// The window that was key when the snapshot was written, else the first one listed.
    private var keyWindowEntry: Window? {
        guard let windows, !windows.isEmpty else { return nil }
        if let found = windows.first(where: { $0.id == keyWindow }) {
            return found
        }
        return windows[0]
    }

    /// The frame saved with the key window. Launch placement ignores it.
    func restoredFrame() -> CGRect? {
        keyWindowEntry?.frame?.rect
    }

    /// Fills the main window from the snapshot. A pre-multi-window snapshot has one implicit window.
    /// Several windows (an older multi-window session) are merged into one: workspace blocks in
    /// order, connection groups once at the end, loose lists joined.
    @MainActor
    func apply(to window: WindowState, keeping known: Set<UUID>) {
        guard let windows, let key = keyWindowEntry else {
            window.blocks = sidebarBlocks ?? [.localGroup, .ungrouped]
            window.looseMembers = [
                .localGroup: (localGroup ?? []).filter { known.contains($0) },
                .ungrouped: (ungrouped ?? []).filter { known.contains($0) },
            ]
            if let selected, known.contains(selected) {
                window.selectedTabID = selected
            }
            return
        }
        if windows.count == 1 {
            window.blocks = key.blocks
            window.looseMembers = [
                .localGroup: key.localGroup.filter { known.contains($0) },
                .ungrouped: key.ungrouped.filter { known.contains($0) },
                .mixedGroup: (key.mixedGroup ?? []).filter { known.contains($0) },
            ]
        } else {
            var blocks: [SidebarBlock] = []
            var localGroup: [UUID] = []
            var ungrouped: [UUID] = []
            var mixedGroup: [UUID] = []
            for item in windows {
                for block in item.blocks where !block.isLoose && !blocks.contains(block) {
                    blocks.append(block)
                }
                localGroup += item.localGroup.filter { known.contains($0) && !localGroup.contains($0) }
                ungrouped += item.ungrouped.filter { known.contains($0) && !ungrouped.contains($0) }
                mixedGroup += (item.mixedGroup ?? []).filter { known.contains($0) && !mixedGroup.contains($0) }
            }
            blocks.append(.localGroup)
            blocks.append(.ungrouped)
            blocks.append(.mixedGroup)
            window.blocks = blocks
            window.looseMembers = [.localGroup: localGroup, .ungrouped: ungrouped, .mixedGroup: mixedGroup]
        }
        if let selected = key.selected, known.contains(selected) {
            window.selectedTabID = selected
        }
        window.presentation = WorkspacePresentation.restored(key.presentation, legacyFiles: key.section == .files)
        let panels = self.workspaces.flatMap(\.panels)
        let panelIDs = Set(panels.map(\.id)).union(known)
        window.panelLastFocused = (key.panelLastFocused ?? [:]).filter { panelIDs.contains($0.key) && known.contains($0.value) }
        window.panelTitles = (key.panelTitles ?? [:]).filter { panelIDs.contains($0.key) }
        window.terminalMRU = (key.terminalMRU ?? []).filter { known.contains($0) }
        window.zoomedPanes = (key.zoomedPanes ?? [:]).filter { id, leaf in
            panels.contains { $0.id == id && WorkspaceBoard.leafIDs($0.layout).count > 1 && PaneLayout.contains(leaf, in: $0.layout) }
        }
        window.filesSourceTabID = key.filesSourceTabID.flatMap { known.contains($0) ? $0 : nil }
        window.section = key.section ?? (window.presentation.filesVisible ? .files : .terminals)
        window.presentation.filesVisible = window.section == .files
    }

    static func load() -> SessionSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else {
            // Preserve unreadable input before a future save replaces it.
            if UserDefaults.standard.data(forKey: storageKey + ".backup.unreadable") == nil {
                UserDefaults.standard.set(data, forKey: storageKey + ".backup.unreadable")
            }
            return nil
        }
        if snapshot.version < currentVersion {
            let backupKey = storageKey + ".backup.v\(snapshot.version)"
            if UserDefaults.standard.data(forKey: backupKey) == nil { UserDefaults.standard.set(data, forKey: backupKey) }
        }
        return snapshot
    }
}
