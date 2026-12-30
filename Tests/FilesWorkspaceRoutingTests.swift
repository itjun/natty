import AppKit
import Combine
import Foundation
import ObjectiveC
import SwiftUI
@testable import Natty

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

/// SwiftUI's unclipped AppKit backgrounds can report visibility outside their own bounds.
private final class UnclippedFileAnchor: NSView {
    override var isFlipped: Bool { true }
    override var visibleRect: NSRect { bounds.insetBy(dx: -2000, dy: -2000) }
}

private struct FolderLoadFixture: FileSystem {
    let folder: String
    var listDelay: Duration = .zero
    var host: String? { nil }
    func home() async throws -> String { folder }
    func list(_ directory: String) async throws -> [FileEntry] {
        if listDelay > .zero { try await Task.sleep(for: listDelay) }
        return try await LocalFileSystem().list(directory)
    }
    func existingNames(in directory: String, among names: [String]) async throws -> Set<String> { try await LocalFileSystem().existingNames(in: directory, among: names) }
    func makeDirectory(_ path: String) async throws { try await LocalFileSystem().makeDirectory(path) }
    func createFile(_ path: String) async throws { try await LocalFileSystem().createFile(path) }
    func delete(_ paths: [String]) async throws { try await LocalFileSystem().delete(paths) }
    func read(_ path: String, limit: Int) async throws -> Data { try await LocalFileSystem().read(path, limit: limit) }
    func write(_ data: Data, to path: String) async throws { try await LocalFileSystem().write(data, to: path) }
    func copy(_ path: String, to target: String) async throws { try await LocalFileSystem().copy(path, to: target) }
    func resolveFolders(_ paths: [String]) async -> [String] { await LocalFileSystem().resolveFolders(paths) }
}

@main
private struct FilesWorkspaceRoutingTests {
    @MainActor
    static func main() {
        setbuf(stdout, nil)
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
            fputs("FilesWorkspaceRoutingTests timed out\n", stderr); exit(1)
        }
        _ = NSApplication.shared
        Task { @MainActor in
            do {
                try await run()
                print("FilesWorkspaceRoutingTests passed")
                exit(0)
            } catch {
                fputs("FilesWorkspaceRoutingTests failed: \(error)\n", stderr)
                exit(1)
            }
        }
        // 原生拖动会进入嵌套 AppKit 循环，需要真实的外层应用循环，不能靠 async main 排空队列。
        NSApp.run()
    }

    @MainActor
    private static func run() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let home = environment["NATTY_TEST_HOME"],
              home.hasPrefix("/private/tmp/natty-files-routing."),
              URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
                == URL(fileURLWithPath: home).resolvingSymlinksInPath(),
              FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
                == URL(fileURLWithPath: home).resolvingSymlinksInPath() else {
            throw TestFailure(description: "A temporary isolated home is required")
        }
        let suiteName = "natty.files-routing.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName),
              let getter = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) else {
            throw TestFailure(description: "Could not install isolated defaults")
        }
        let getterBlock: @convention(block) (AnyObject) -> UserDefaults = { _ in defaults }
        method_setImplementation(getter, imp_implementationWithBlock(getterBlock))
        try require(UserDefaults.standard === defaults, "UserDefaults.standard must use the isolated suite")
        try require(defaults.data(forKey: "session.openTabs") == nil, "The test must not read a real saved session")
        try require(defaults.data(forKey: FileBrowserStore.tabsKey) == nil, "The file store must start isolated")

        // 创建可能发起远程请求的模型之前，先确认 SSH 已被夹具拦截。
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        probe.arguments = ["--", "fixture-a", "pwd"]
        let probeOutput = Pipe()
        probe.standardOutput = probeOutput
        try probe.run()
        probe.waitUntilExit()
        try require(probe.terminationStatus == 0, "Remote fixture probe must succeed")
        let probeText = String(decoding: probeOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        try require(probeText == "/fixture-startup-directory\n", "SSH must be intercepted before launch")

        NSApp.setActivationPolicy(.regular)
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let model = AppModel()
        // 隔离环境拒绝启动 shell，会话会自动关闭；新会话一出现就挂上无进程的终端视图。
        let terminalFixtures = model.$tabs.sink { tabs in
            for tab in tabs where tab.hasTerminal {
                _ = SSHTerminalRegistry.view(for: tab.sessionID) { SSHTerminalNSView(frame: .zero) }
            }
        }
        defer { terminalFixtures.cancel() }
        let state = model.mainWindow
        state.presentation.sidebarCollapsed = false
        try require(MainWindowManager.shared.window(for: state) == nil, "The test must not mount the production window")

        let chromeWindow = NSWindow(contentViewController: NSHostingController(rootView: RootView(model: model, window: state)))
        chromeWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        chromeWindow.titlebarAppearsTransparent = true
        chromeWindow.titleVisibility = .hidden
        chromeWindow.setContentSize(NSSize(width: 1440, height: 900))
        chromeWindow.orderFront(nil)
        try await settle()
        chromeWindow.contentView?.layoutSubtreeIfNeeded()
        let labels = accessibilityLabels(chromeWindow.contentView!)
        try require(labels.contains(String(localized: "Terminal")) && labels.contains(String(localized: "Files")),
                    "The real SwiftUI toolbar must be reachable through the fixture's accessibility tree")

        if environment["NATTY_TEST_DEFAULT_SELECTION"] == "1" {
            return try await verifyDefaultSelection(model: model, state: state, window: chromeWindow, home: home)
        }
        if environment["NATTY_TEST_LOCAL_LOADING"] == "1" {
            return try await verifyLocalLoadingIndicator(model: model, state: state, window: chromeWindow, home: home)
        }
        if environment["NATTY_TEST_LOCAL_FOLDER_ROUTING"] == "1" {
            return try await verifyLocalFolderRouting(model: model, state: state, home: home)
        }
        if environment["NATTY_TEST_FILE_FILTER_HEADER"] == "1" {
            return try await verifyFileHeaderFilterFocus(model: model, state: state, window: chromeWindow, home: home)
        }
        if environment["NATTY_TEST_COMPACT_HEADER"] == "1" {
            try await verifyCompactHeaderGeometry(model: model, state: state, window: chromeWindow)
            return try await verifyStableWindowButtons(model: model, state: state, window: chromeWindow)
        }
        if environment["NATTY_TEST_HOST_PICKER"] == "1" {
            return try await verifyHostPickerAccessibility(model: model, state: state, window: chromeWindow, home: home)
        }
        if environment["NATTY_TEST_PINNED_DRAG"] == "1" {
            model.openFilesPage(in: state)
            try await settle()
            return try await verifyPinnedFolderDrag(window: chromeWindow, workspace: model.fileWorkspace(for: state))
        }
        if environment["NATTY_TEST_COMMAND_FOLDER_PICKER"] == "1" {
            return try await verifyCommandFolderPickers(window: chromeWindow, home: home)
        }
        try await verifyStableWindowButtons(model: model, state: state, window: chromeWindow)
        try verifySingleFilesEntry(chromeWindow, visible: false)
        try await verifyNativeFolderPicker(window: chromeWindow, home: home)
        if environment["NATTY_TEST_NATIVE_FOLDER"] == "1" { return }
        model.openFilesPage(in: state)
        try await settle()
        chromeWindow.contentView?.layoutSubtreeIfNeeded()
        try verifySingleFilesEntry(chromeWindow, visible: true)
        let initialFiles = model.fileWorkspace(for: state)
        let initialLocal = initialFiles.localColumn
        for number in 0..<60 {
            try Data().write(to: URL(fileURLWithPath: home + String(format: "/scroll-fixture-%02d.txt", number)))
        }
        initialLocal.refresh()
        try await eventually("list isolated scroll fixtures") { initialLocal.entries.filter { $0.name.hasPrefix("scroll-fixture-") }.count == 60 }
        initialLocal.filter = "scroll-fixture-"
        initialLocal.sortKey = .name
        initialLocal.ascending = true
        initialLocal.showHidden = true
        initialLocal.scrollAnchor = home + "/scroll-fixture-30.txt"
        try await settle()
        let savedScrollAnchor = initialLocal.scrollAnchor
        try require(savedScrollAnchor != nil, "The real ScrollView must retain a visible-row anchor")
        model.hideFiles(in: state)
        try await settle()
        try verifySingleFilesEntry(chromeWindow, visible: false)
        model.openFilesPage(in: state)
        try await settle()
        try require(initialFiles.localColumn === initialLocal && initialLocal.filter == "scroll-fixture-"
                    && initialLocal.showHidden && initialLocal.sortKey == .name && initialLocal.ascending,
                    "Ordinary page switches must retain filter, sort and visibility")
        try require(initialLocal.scrollAnchor == savedScrollAnchor, "Remounting the file page must retain its scroll anchor")
        try await verifySidePreviews(model: model, state: state, window: chromeWindow, home: home)
        if environment["NATTY_TEST_FILE_PREVIEWS"] == "1" { return }
        try await verifyPinnedFolderDrag(window: chromeWindow, workspace: initialFiles)
        model.hideFiles(in: state)
        try await settle()
        try await verifyFolderLoadStates(window: chromeWindow, workspace: initialFiles, folder: home + "/retry-empty-folder")
        chromeWindow.orderOut(nil)
        chromeWindow.contentView = nil

        model.openRemoteTerminal("fixture-a", at: "/remote/a-terminal", placement: .newTab, beside: UUID(), in: state)
        try await eventually("create host A") { model.tabs.count == 1 }
        let hostA = model.tabs[0]
        model.noteWorkingDirectory("/remote/a-terminal", forSession: hostA.sessionID)
        model.openRemoteTerminal("fixture-b", at: "/remote/b-terminal", placement: .newTab, beside: hostA.id, in: state)
        try await eventually("create host B") { model.tabs.count == 2 }
        let hostB = model.tabs.first { $0.alias == "fixture-b" }!
        model.noteWorkingDirectory("/remote/b-terminal", forSession: hostB.sessionID)
        let localA = home + "/local-a"
        let localB = home + "/local-b"
        model.openLocalTerminal(at: localA, placement: .newTab, beside: hostB.id, in: state)
        try await eventually("create local A") { model.tabs.count == 3 }
        let local = model.tabs.first { $0.isLocal }!

        model.selectOnly(hostA.id, in: state)
        model.openFilesPage(in: state)
        let workspace = model.fileWorkspace(for: state)
        try require(WorkspaceBoard.leafIDs(workspace.visibleLayout) == [workspace.localGroupID, workspace.remoteGroupID],
                    "Opening Files from SSH must show this Mac on the left and that server on the right")
        try await eventually("explicitly reveal host A cwd") {
            workspace.remoteColumn?.fileSystem.host == "fixture-a" && workspace.remoteColumn?.directory == "/remote/a-terminal"
        }
        let remoteA = workspace.remoteColumn!
        remoteA.open("/remote/a-browsed")
        try await eventually("browse host A") { remoteA.directory == "/remote/a-browsed" }

        model.hideFiles(in: state)
        model.selectOnly(hostB.id, in: state)
        model.openFilesPage(in: state)
        try require(workspace.remoteColumn?.fileSystem.host == "fixture-b" && remoteA.directory == "/remote/a-browsed",
                    "Switching terminals must open the selected host and keep the other host's browsing state")
        try await eventually("explicitly reveal host B cwd") {
            workspace.remoteColumn?.fileSystem.host == "fixture-b" && workspace.remoteColumn?.directory == "/remote/b-terminal"
        }
        let remoteB = workspace.remoteColumn!
        try require(workspace.remoteTabs.contains { $0 === remoteA }, "Explicit navigation must retain other server locations")
        try await verifyFilePanePointerFocus(model: model, state: state, workspace: workspace, window: chromeWindow)

        model.hideFiles(in: state)
        model.selectOnly(local.id, in: state)
        model.noteWorkingDirectory(localB, forSession: local.sessionID)
        model.openFilesPage(in: state)
        try require(workspace.visibleLayout == .leaf(workspace.localGroupID),
                    "Opening a local terminal folder must use the standalone local browser even with a saved server")
        try await eventually("explicitly reveal local terminal cwd") {
            workspace.focusedColumn === workspace.localColumn && workspace.localColumn.directory == localB
        }
        try require(workspace.remoteColumn === remoteB, "Local reveal must preserve the right server")

        let localColumn = workspace.localColumn
        localColumn.open(localA)
        try await eventually("browse local independently of terminal cwd") { localColumn.directory == localA }
        let sessionIDs = model.tabs.map(\.sessionID)
        let fileIDs = workspace.allTabs.map(\.id)
        model.hideFiles(in: state)
        try require(!state.presentation.filesVisible && state.section == .terminals,
                    "Terminal navigation must release the Files page")
        model.selectOnly(hostB.id, in: state)
        model.toggleSection(in: state)
        try require(workspace.remoteColumn === remoteB && workspace.localColumn === localColumn && localColumn.directory == localA,
                    "Ordinary shortcut navigation must preserve both browsing endpoints")
        try require(workspace.allTabs.map(\.id) == fileIDs && model.tabs.map(\.sessionID) == sessionIDs,
                    "Navigation must preserve file identities and running terminal sessions")

        model.openHostPicker(in: state, purpose: .files)
        model.openFilesTabs(hosts: ["fixture-a"], in: state)
        try await settle()
        try require(!state.hostPickerPresented && workspace.remoteColumn === remoteA && remoteA.directory == "/remote/a-browsed"
                    && model.tabs.map(\.sessionID) == sessionIDs,
                    "Host picker must reuse that server's last browsed location without creating a terminal")
        model.hideFiles(in: state)
        model.notePaneFocused(hostB.id, in: state)
        model.openFilesPage(in: state)
        try require(workspace.focusedColumn === remoteB && workspace.visibleLayout == workspace.layout
                    && remoteA.directory == "/remote/a-browsed",
                    "Opening Files uses the focused terminal pane and preserves inactive browsing locations")

        // 挂上无进程的终端视图，让意外的异步聚焦可以被观察到。
        let native = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let container = NSView(frame: native.contentLayoutRect)
        native.contentView = container
        let fileInput = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        container.addSubview(fileInput)
        var terminalFocuses = 0
        for tab in model.tabs {
            let view = SSHTerminalRegistry.view(for: tab.sessionID) { SSHTerminalNSView(frame: .zero) }!
            view.onFocus = {
                terminalFocuses += 1
                model.notePaneFocused(tab.id, in: state)
            }
            container.addSubview(view)
        }
        model.selectOnly(hostA.id, in: state)
        try await settle()
        try require(terminalFocuses > 0 && native.firstResponder is SSHTerminalNSView,
                    "The focus probe must detect normal terminal activation")
        model.openFilesPage(in: state)
        try require(native.makeFirstResponder(fileInput), "The file input must accept keyboard focus")
        model.focusFiles(in: state)
        terminalFocuses = 0
        let selections: [(String, () -> Void)] = [
            ("selectOnly", { model.selectOnly(hostA.id, in: state, focusTerminal: false) }),
            ("selectTab", { model.selectTab(hostB.id, in: state, focusTerminal: false) }),
            ("plain sidebar", { model.clickSidebar(hostA.id, command: false, shift: false, in: state, focusTerminal: false) }),
            ("command sidebar", { model.clickSidebar(hostB.id, command: true, shift: false, in: state, focusTerminal: false) }),
            ("shift sidebar", { model.clickSidebar(hostA.id, command: false, shift: true, in: state, focusTerminal: false) })
        ]
        for (name, selection) in selections {
            selection()
            try await settle()
            try require(state.section == .files && state.presentation.filesVisible, "\(name) must keep file mode")
            try require(native.firstResponder === fileInput && terminalFocuses == 0, "\(name) must not focus a hidden terminal")
        }

        remoteA.open("/remote/a-browsed")
        try await eventually("browse away from terminal cwd before preserving directory") {
            remoteA.directory == "/remote/a-browsed"
        }
        model.selectOnly(hostA.id, in: state, focusTerminal: false)
        model.showFiles(for: hostA.id, in: state, preserveRemoteDirectory: true)
        try await settle()
        try require(workspace.focusedColumn === remoteA && remoteA.directory == "/remote/a-browsed",
                    "Explicit preserve-directory routing must retain that server's browsed directory")
        model.hideFiles(in: state)
        // 先排空终端模式的显式聚焦，再测下一次进入文件页。
        try await settle()
        model.toggleSection(in: state)
        try await eventually("shortcut opens the selected terminal directory") {
            state.presentation.filesVisible && remoteA.directory == "/remote/a-terminal"
                && workspace.visibleLayout == workspace.layout
        }

        native.orderOut(nil)
        try await verifyLocalFolderRouting(model: model, state: state, home: home)
        try await verifyLocalLoadingIndicator(model: model, state: state, window: chromeWindow, home: home)
        try await verifyFileTabLayout(model: model, state: state)
        try await verifyTerminalAccessibility(model: model, state: state, window: chromeWindow)
        try await verifyHostPickerAccessibility(model: model, state: state, window: chromeWindow, home: home)
    }

    @MainActor
    private static func verifyLocalLoadingIndicator(model: AppModel, state: WindowState, window: NSWindow, home: String) async throws {
        let workspace = model.fileWorkspace(for: state)
        for delay in [Duration.milliseconds(220), .seconds(1)] {
            let column = FileColumn(fileSystem: FolderLoadFixture(folder: home, listDelay: delay))
            let view = NSHostingView(rootView: FileColumnView(workspace: workspace, column: column))
            window.contentView = view
            window.orderFront(nil)
            try await settle()
            func hasProgressBar() -> Bool {
                view.layoutSubtreeIfNeeded()
                return element("files.directoryLoading", in: view) != nil
            }
            column.start(at: home)
            try await eventually("local listing is ready for navigation") { !column.directory.isEmpty && !column.loading }
            guard let folder = column.shown.first(where: { $0.isDirectory }) else { throw TestFailure(description: "Missing local folder") }
            workspace.open(folder, in: column, window: window)
            try await Task.sleep(for: .milliseconds(65))
            try require(column.loading, "The fixture must still be loading during the early visual check")
            try require(!hasProgressBar(), "Quick local navigation must not flash a progress bar")
            if delay == .seconds(1) {
                try await Task.sleep(for: .milliseconds(500))
                try require(hasProgressBar(), "A sustained local directory read must still show progress")
            }
            try await eventually("finish loading the child directory") { !column.loading && column.directory == folder.path }
            try await settle()
            try require(!hasProgressBar(), "The local progress bar must disappear when the directory is ready")
        }
        window.contentView = nil
        print("ok: local loading indicator")
    }

    @MainActor
    private static func verifyLocalFolderRouting(model: AppModel, state: WindowState, home: String) async throws {
        let workspace = FileWorkspace(saved: nil, model: model, window: state)
        let local = workspace.localColumn
        workspace.loadIfNeeded(local)
        try await eventually("first local location is the user home") { local.directory == NSHomeDirectory() }
        let root = home + "/local-folder-routing"
        try FileManager.default.createDirectory(atPath: root + "/A", withIntermediateDirectories: true)
        workspace.browseLocal(at: root)
        try await eventually("local browser root") { local.directory == root }
        let folder = local.shown.first { $0.name == "A" }!
        local.click(folder, modifiers: [])
        try require(local.directory == root && local.selection == [folder.path], "A folder can be selected before opening it")
        workspace.open(folder, in: local, window: nil)
        try await eventually("open the selected local folder") { local.directory == folder.path }
        workspace.openRemote(host: "fixture-a", at: "/fixture")
        try require(workspace.visibleLayout == workspace.layout && local.directory == root + "/A",
                    "Opening a host must keep the previously browsed local folder on the left")
        var saved: FileWorkspaceSnapshot?
        workspace.onChange = { saved = $0 }
        workspace.browseLocal(at: local.directory)
        let restored = FileWorkspace(saved: saved, model: model, window: state, loadImmediately: false)
        try require(restored.visibleLayout == .leaf(restored.localGroupID) && restored.localColumn.savedPath == local.directory,
                    "An independent local folder and its path must survive restart with a remote tab available")
        restored.openBrowserTab(restored.remoteColumn!)
        try require(restored.visibleLayout == restored.layout && restored.localColumn.savedPath == local.directory,
                    "Selecting an existing remote sidebar tab must open its saved local peer")
        print("ok: local folder routing")
    }

    @MainActor
    private static func verifyFileTabLayout(model: AppModel, state: WindowState) async throws {
        let localID = UUID(), remoteID = UUID()
        var saved = FileWorkspaceSnapshot()
        saved.layout = .split(SplitNode(id: UUID(), axis: .vertical, ratio: 0.5,
                                       leading: .leaf(localID), trailing: .leaf(remoteID)))
        saved.groups = [
            .init(id: localID, tabs: [.init(host: nil, path: NSHomeDirectory())], active: 0),
            .init(id: remoteID, tabs: [
                .init(host: "fixture-a", path: "/remote/a-browsed", selection: ["/remote/a-browsed/file.txt"], filter: "file"),
                .init(host: "fixture-b", path: "/remote/b-browsed"),
                .init(host: "fixture-c", path: "/remote/c-browsed")
            ], active: 0)
        ]
        let files = FileWorkspace(saved: saved, model: model, window: state, loadImmediately: false)
        try verifyFileTabHitTesting(FileWorkspace(saved: saved, model: model, window: state, loadImmediately: false))
        try await verifyFileTabMenu(FileWorkspace(saved: saved, model: model, window: state, loadImmediately: false))
        let local = files.localColumn, a = files.remoteTabs[0], b = files.remoteTabs[1], c = files.remoteTabs[2]
        let originalIDs = Set(files.allTabs.map(\.id))
        var snapshot: FileWorkspaceSnapshot?
        files.onChange = { snapshot = $0 }
        files.reorder(c, toward: a)
        try require(files.remoteTabs.map(\.id) == [c.id, a.id, b.id], "Dragging reorders the existing file tabs")
        let firstGroup = files.remoteGroupID
        files.drop(a, on: firstGroup, edge: .bottom)
        let lowerGroup = files.groupID(of: a)!
        try require(files.groupIDs.count == 3 && lowerGroup != firstGroup, "An edge drop splits a remote tab into its own pane")
        files.drop(b, on: lowerGroup, edge: .right)
        try require(files.groupIDs.count == 4 && Set(files.allTabs.map(\.id)) == originalIDs,
                    "Nested horizontal and vertical splits retain every column identity")
        try require(files.localColumn === local && files.localColumn.savedPath == NSHomeDirectory()
                    && a.savedPath == "/remote/a-browsed" && a.filter == "file" && a.selection == ["/remote/a-browsed/file.txt"],
                    "Dragging must preserve browsing paths, selection, filter and the local pane")
        files.activate(a)
        files.activate(local)
        guard let snapshot else { throw TestFailure(description: "Layout changes must be saved") }
        let roundtrip = try JSONDecoder().decode(FileWorkspaceSnapshot.self, from: JSONEncoder().encode(snapshot))
        let restored = FileWorkspace(saved: roundtrip, model: model, window: state, loadImmediately: false)
        try require(roundtrip.hasRestorableLayout && restored.visibleLayout == files.layout && restored.groupIDs == files.groupIDs,
                    "Restart must show the entire saved split tree, preserving pane identity and tab order")
        try require(restored.remoteColumn?.fileSystem.host == "fixture-a" && restored.focusedColumn === restored.localColumn,
                    "Local focus must preserve the last remote destination across restart")
        files.drop(a, on: firstGroup, edge: .center, before: c)
        try require(files.groups[lowerGroup] == nil && files.groups[firstGroup]?.tabs.map(\.id) == [a.id, c.id],
                    "Joining a tab strip inserts at the requested position and removes the emptied pane")
        files.close(b)
        try require(files.groupIDs.count == 2 && files.remoteColumn === a, "Closing a split's last tab collapses only that split")
        files.close(c)
        files.close(a)
        try require(files.remoteTabs.isEmpty && files.remoteColumn == nil && files.groupIDs.count == 2
                    && files.localColumn === local, "Closing the last remote tab keeps a usable local/remote page")
        try require(!files.canDrop(local, on: files.remoteGroupID, edge: .center), "Local navigation remains in its dedicated pane")
        print("ok: file tab reorder, splits, merge, close and restore")
    }

    @MainActor
    private static func verifyFileTabHitTesting(_ files: FileWorkspace) throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let root = UnclippedFileAnchor(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        window.contentView = root
        defer { window.contentView = nil }
        let tracker = FileTabDragTracker()
        let remoteID = files.remoteGroupID
        for (index, id) in files.groupIDs.enumerated() {
            let pane = UnclippedFileAnchor(frame: NSRect(x: index * 500, y: 0, width: 500, height: 600))
            let strip = UnclippedFileAnchor(frame: NSRect(x: 0, y: 0, width: 500, height: 40))
            root.addSubview(pane)
            pane.addSubview(strip)
            tracker.panes[id] = AnchorBox(pane)
            tracker.strips[id] = AnchorBox(strip)
            for (tabIndex, column) in (files.groups[id]?.tabs ?? []).enumerated() {
                let handle = UnclippedFileAnchor(frame: NSRect(x: tabIndex * 120, y: 0, width: 100, height: 40))
                strip.addSubview(handle)
                tracker.tabs[column.id] = FileTabDragTracker.Entry(view: handle, column: column)
            }
        }
        let a = files.remoteTabs[0], b = files.remoteTabs[1], c = files.remoteTabs[2]
        let last = tracker.tabs[c.id]!.view!
        let tabPoint = last.convert(NSPoint(x: 50, y: 20), to: nil)
        tracker.dragMoved(a, to: tabPoint, in: files)
        tracker.dragMoved(a, to: tabPoint, in: files)
        try require(files.remoteTabs.map(\.id) == [a.id, b.id, c.id] && tracker.zone?.reordering == true,
                    "Repeated pointer updates must show an insertion marker without changing the target geometry")
        tracker.dragEnded(a, at: tabPoint, in: files)
        try require(files.remoteTabs.map(\.id) == [b.id, c.id, a.id],
                    "Unclipped neighboring tabs must not steal the pointer from the hovered tab")
        let pane = tracker.panes[remoteID]!.view!
        let bottomPoint = pane.convert(NSPoint(x: 250, y: 550), to: nil)
        tracker.dragMoved(a, to: bottomPoint, in: files)
        try require(tracker.zone?.group == remoteID && tracker.zone?.edge == .bottom,
                    "The header's oversized visibleRect must not swallow a drop near the pane bottom")
        tracker.dragEnded(a, at: bottomPoint, in: files)
        try require(files.groupIDs.count == 3 && files.groupID(of: a) != remoteID,
                    "A native pane target must produce a real split on release")
        print("ok: file tab hit testing")
    }

    @MainActor
    private static func verifyFileTabMenu(_ files: FileWorkspace) async throws {
        let column = files.remoteTabs[0]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: FileTabButton(workspace: files, column: column,
                                                        groupID: files.remoteGroupID, tabDrag: FileTabDragTracker()))
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await settle()
        host.layoutSubtreeIfNeeded()
        guard let native = descendants(host).lazy.compactMap({ $0 as? FileTabHandleView }).first else {
            throw TestFailure(description: "The real file tab must expose its native handle")
        }
        let menuProbe = NativeMenuProbe()
        defer { menuProbe.stop() }
        let event = NSEvent.mouseEvent(with: .rightMouseDown,
            location: native.convert(NSPoint(x: native.bounds.midX, y: native.bounds.midY), to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        _ = native.menu(for: event)
        guard let menu = menuProbe.menu,
              let closeIndex = menu.items.firstIndex(where: { $0.title == String(localized: "Close Connection") }) else {
            throw TestFailure(description: "The file tab context menu must offer Close Connection")
        }
        try require(closeIndex == menu.items.count - 1 && menu.items[closeIndex - 1].isSeparatorItem,
                    "Close Connection must be separated at the bottom of the menu")
        try require(menu.items[closeIndex].attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed,
                    "Close Connection must use a red native menu title")
        guard let open = native.menuItems.first(where: { $0.title == String(localized: "Open in Terminal") }),
              let model = files.model, let state = files.windowState else {
            throw TestFailure(description: "File tabs must expose their own directory action")
        }
        try require(open.enabled && column.directory.isEmpty && column.savedPath == "/remote/a-browsed",
                    "An inactive restored tab exposes its saved directory before loading the remote listing")
        column.start(at: "/remote/menu-target")
        try await eventually("load menu target") { column.directory == "/remote/menu-target" }
        files.activate(files.remoteTabs[1])
        try await settle()
        let oldSessions = Set(model.tabs.map(\.id))
        guard let loadedOpen = native.menuItems.first(where: { $0.title == String(localized: "Open in Terminal") }) else {
            throw TestFailure(description: "Loaded tab lost its menu")
        }
        try require(loadedOpen.enabled, "A loaded directory enables its terminal action")
        loadedOpen.action()
        try await eventually("open terminal from inactive file tab") { model.tabs.contains { !oldSessions.contains($0.id) } }
        let created = model.tabs.first { !oldSessions.contains($0.id) }!
        try require(created.alias == column.fileSystem.host && created.remoteDirectory == column.directory,
                    "Right-clicking an inactive file tab must open that host and folder")
        model.closeTab(created.id)
        model.openFilesPage(in: state)
        menu.performActionForItem(at: closeIndex)
        try await eventually("file tab close confirmation") { window.attachedSheet != nil }
        try require(files.allTabs.contains(where: { $0 === column }), "Requesting close must leave the tab open")
        window.attachedSheet!.cancelOperation(nil)
        try await eventually("dismiss cancelled close") { window.attachedSheet == nil }
        try require(files.allTabs.contains(where: { $0 === column }), "Cancel must retain the tab and its directory")
        native.requestClose()
        try await eventually("confirm file tab close again") { window.attachedSheet != nil }
        let dialog = window.attachedSheet!
        func closeButton() -> NSButton? {
            descendants(dialog.contentView!).compactMap { $0 as? NSButton }.first { $0.title == String(localized: "Close") }
        }
        try await eventually("native close confirmation button") { closeButton() != nil }
        closeButton()!.performClick(nil)
        try await eventually("close confirmed file tab") { !files.allTabs.contains(where: { $0 === column }) }
        try require(files.remoteTabs.count == 2, "Confirming close must close only the requested file tab")
        try require(Set(model.tabs.map(\.id)) == oldSessions, "Closing a file connection must preserve terminal sessions")
        print("ok: file tab menu and close confirmation")
    }

    @MainActor
    private static func verifyTerminalAccessibility(model: AppModel, state: WindowState, window: NSWindow) async throws {
        var terminals: [UUID: SSHTerminalNSView] = [:]
        for tab in model.tabs {
            let terminal = SSHTerminalRegistry.view(for: tab.sessionID) { SSHTerminalNSView(frame: .zero) }!
            try require(terminal.processHost == nil, "Accessibility fixture must not start a terminal process")
            terminals[tab.id] = terminal
        }
        model.hideFiles(in: state)
        let first = model.tabs[0], second = model.tabs[1]
        model.selectOnly(first.id, in: state)
        window.contentView = NSHostingView(rootView: RootView(model: model, window: state))
        window.orderFront(nil)
        try await settle()
        model.selectOnly(second.id, in: state)
        try await settle()
        let filesMenu = terminals[first.id]!.selectionContextMenu()
        guard let reveal = filesMenu.items.first(where: { $0.title == String(localized: "Open Files") }) else {
            throw TestFailure(description: "Terminal context menu must contain file reveal")
        }
        try require(NSApp.sendAction(reveal.action!, to: reveal.target, from: reveal), "Native reveal selector must dispatch")
        try await eventually("context menu file reveal") {
            state.presentation.filesVisible && model.fileWorkspace(for: state).remoteColumn?.fileSystem.host == first.alias
        }
        try require(state.filesSourceTabID == first.id, "File reveal uses the clicked terminal, not the selected one")
        model.hideFiles(in: state)
        model.selectOnly(first.id, in: state)
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        let firstSize = terminals[first.id]!.bounds.size
        try require(firstSize.width > 0 && firstSize.height > 0, "The selected native terminal must have a real layout size")
        model.selectOnly(second.id, in: state)
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        try require(terminals[first.id]!.bounds.size == firstSize, "A parked terminal must retain its prior dimensions")
        model.openFilesPage(in: state)
        try await settle()
        model.hideFiles(in: state)
        try await settle()
        for tab in model.tabs {
            let current = SSHTerminalRegistry.view(for: tab.sessionID) { preconditionFailure("A terminal was recreated") }
            try require(current === terminals[tab.id], "Page and panel switches must preserve every native terminal")
        }
        window.orderOut(nil)
        window.contentView = nil
        print("ok: terminal reveal, size and identity")
    }

    @MainActor
    private static func verifyCommandFolderPickers(window: NSWindow, home: String) async throws {
        let store = QuickCommandStore.shared
        let canonicalHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        try require(store.url.resolvingSymlinksInPath().path.hasPrefix(canonicalHome + "/"), "Use an isolated command library")
        var saved: QuickCommand?
        func mount(_ command: QuickCommand) async throws {
            try store.save(command)
            saved = nil
            window.contentView = NSHostingView(rootView: QuickCommandEditor(item: command, isWorkspaceCard: true,
                onSaved: { saved = $0 }, onClose: {}))
            try await settle()
        }
        func find(_ id: String, in window: NSWindow) -> NSObject? { element(id, in: window.contentView!) }
        func value(_ id: String, in window: NSWindow) -> String? {
            find(id, in: window).flatMap { accessibilityValue($0, "accessibilityValue") as? String }
        }
        func selection(in window: NSWindow) -> String? { value("quickCommand.folderSelection", in: window) }
        func press(_ id: String, in window: NSWindow) throws {
            guard let button = find(id, in: window), accessibilityBool(button, "accessibilityPerformPress") else {
                throw TestFailure(description: "Could not press \(id)")
            }
        }
        func key(_ code: UInt16, _ characters: String, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) {
            NSApp.sendEvent(keyEvent(code, characters, in: window, modifiers: modifiers))
        }

        let localFolder = home + "/local-a"
        try await mount(QuickCommand(alias: "本机", command: "printf test", scope: .directory, directory: localFolder))
        try press("quickCommand.directory", in: window)
        try await eventually("open native command folder picker") { window.attachedSheet is NSOpenPanel }
        let panel = window.attachedSheet as! NSOpenPanel
        try require(panel.canChooseDirectories && !panel.canChooseFiles && !panel.allowsMultipleSelection,
                    "Command picker accepts one local folder")
        window.endSheet(panel, returnCode: .cancel)
        panel.orderOut(nil)
        try await eventually("cancelling local picker keeps the path") {
            window.attachedSheet == nil && value("quickCommand.directory", in: window) == localFolder
        }

        let remote = QuickCommand(alias: "远程", command: "printf test", group: "legacy", scope: .directory,
                                  host: "fixture-a", directory: "/fixture-command-picker/旧目录", includesSubdirectories: true)
        try await mount(remote)
        try press("quickCommand.directory", in: window)
        try await eventually("load SSH command folders") {
            window.attachedSheet.map { find("quickCommand.folderEntry.旧目录", in: $0) != nil } ?? false
        }
        let sheet = window.attachedSheet!
        let newPath = "/fixture-command-picker/build outputs"
        let child = newPath + "/子目录 1"
        try await eventually("restore the saved remote chain") {
            selection(in: sheet) == remote.directory && find("quickCommand.folderEntry.fixture-command-picker", in: sheet) != nil
        }
        try require(find("quickCommand.folderEntry.fixture.txt", in: sheet) == nil
                    && find("quickCommand.folderEntry..hidden-folder", in: sheet) == nil, "Only visible folders are listed")
        key(47, ".", in: sheet, modifiers: [.command, .shift])
        try await eventually("toggle hidden folders on") { find("quickCommand.folderEntry..hidden-folder", in: sheet) != nil }
        key(47, ".", in: sheet, modifiers: [.command, .shift])
        try await eventually("hide hidden folders") { find("quickCommand.folderEntry..hidden-folder", in: sheet) == nil }

        try press("quickCommand.folderEntry.build outputs", in: sheet)
        key(124, "\u{f703}", in: sheet)
        try press("quickCommand.folderEntry.旧目录", in: sheet)
        try await Task.sleep(for: .milliseconds(350))
        try require(selection(in: sheet) == remote.directory && find("quickCommand.folderEntry.子目录 1", in: sheet) == nil,
                    "An obsolete response or queued right arrow cannot switch branches")

        try press("quickCommand.folderEntry.build outputs", in: sheet)
        try await eventually("single click opens the next column") {
            selection(in: sheet) == newPath && find("quickCommand.folderEntry.子目录 1", in: sheet) != nil
                && find("quickCommand.folderEntry.旧目录", in: sheet) != nil
        }
        key(124, "\u{f703}", in: sheet)
        try await eventually("right selects the first child") { selection(in: sheet) == child }
        key(125, "\u{f701}", in: sheet)
        try await eventually("down selects the next sibling") { selection(in: sheet) == newPath + "/子目录 2" }
        key(126, "\u{f700}", in: sheet)
        try await eventually("up selects the previous sibling") { selection(in: sheet) == child }
        try await eventually("expand a fifth column") { find("quickCommand.folderEntry.deep", in: sheet) != nil }
        key(124, "\u{f703}", in: sheet)
        try await eventually("keyboard can continue past four columns") { selection(in: sheet) == child + "/deep" }
        try await eventually("latest column scrolls into the visible sheet") {
            guard let leaf = find("quickCommand.folderEntry.leaf", in: sheet) else { return false }
            let rect = frame(leaf)
            return rect.width > 0 && rect.minX >= sheet.frame.minX && rect.maxX <= sheet.frame.maxX
        }
        key(123, "\u{f702}", in: sheet)
        try await eventually("left selects parent") { selection(in: sheet) == child }
        key(123, "\u{f702}", in: sheet)
        try await eventually("left continues through parents") { selection(in: sheet) == newPath }
        key(53, "\u{1b}", in: sheet)
        try await eventually("dismiss remote folder picker") { window.attachedSheet == nil }
        try require(value("quickCommand.directory", in: window) == remote.directory, "Cancel keeps the original path")

        try press("quickCommand.directory", in: window)
        try await eventually("reopen picker without navigating") {
            window.attachedSheet.map { find("quickCommand.folderCancel", in: $0) != nil } ?? false
        }
        let fresh = window.attachedSheet!
        try require(fresh.performKeyEquivalent(with: keyEvent(53, "\u{1b}", in: fresh)),
                    "Escape resolves directly to the directory picker's Cancel action")
        try await eventually("Escape removes the sheet without leaving a residual window") {
            window.attachedSheet == nil && !fresh.isVisible
        }

        try press("quickCommand.directory", in: window)
        try await eventually("reopen remote picker") {
            window.attachedSheet.map { find("quickCommand.folderEntry.build outputs", in: $0) != nil } ?? false
        }
        let reopened = window.attachedSheet!
        try press("quickCommand.folderEntry.build outputs", in: reopened)
        try await eventually("select without entering the selected folder") { selection(in: reopened) == newPath }
        key(36, "\r", in: reopened)
        try await eventually("Return fills the command editor") {
            window.attachedSheet == nil && value("quickCommand.directory", in: window) == newPath
        }
        try press("quickCommand.save", in: window)
        try await eventually("save SSH folder") { saved?.id == remote.id }
        try require(saved?.host == remote.host && saved?.directory == newPath && saved?.group == remote.group
                    && saved?.includesSubdirectories == false,
                    "Changing directory retains ownership and existing group and uses exact directory matching")
        print("PASS local folder panel and SSH auto-expansion, keyboard navigation, stale response, cancel and save")
    }

    @MainActor
    private static func verifyNativeFolderPicker(window: NSWindow, home: String) async throws {
        window.orderFront(nil)
        let originalPins = PinnedLocations.shared.items
        var chosen: [URL]?
        let picker = NativeFolderPicker()
        picker.owner = window
        let directory = home + "/local-a"
        picker.present(directory: directory) { chosen = $0 }
        guard let panel = picker.panel else { throw TestFailure(description: "Native directory panel did not open") }
        picker.present(directory: home) { _ in fatalError("Duplicate panel callback") }
        try require(picker.panel === panel, "Repeated requests share one panel")
        try require(panel.canChooseDirectories && !panel.canChooseFiles && panel.allowsMultipleSelection,
                    "Native panel supports multiple directories only")
        try await eventually("native directory selection") { panel.url?.path == directory }
        // 远程进程里的 NSOpenPanel 不支持直接调用 ok:。
        window.endSheet(panel, returnCode: .OK)
        panel.orderOut(nil)
        try await eventually("confirm native directory") { chosen != nil }
        try require(chosen?.map(\.path) == [directory], "Native panel returns the chosen directory")
        picker.present(directory: home) { _ in chosen = [] }
        try await eventually("reopen native directory panel") { picker.panel != nil }
        picker.cancel()
        try await eventually("native cancellation removes sheet") { window.attachedSheet == nil }
        try require(picker.panel == nil && PinnedLocations.shared.items == originalPins,
                    "Cancel leaves saved pinned locations unchanged")
        let closingOwner = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 500, height: 350), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        closingOwner.isReleasedWhenClosed = false
        closingOwner.orderFront(nil)
        picker.owner = closingOwner
        picker.present(directory: directory) { _ in fatalError("Closing the owner cannot confirm a selection") }
        closingOwner.close()
        try await eventually("closing owner cancels native panel") { picker.panel == nil }
        print("ok: native folder picker")
    }

    private static func verifySearchResults() throws {
        let host = SSHHost(alias: "dev-debian", hostName: "192.0.2.18", user: "deploy", port: "2222", source: "build")
        let connection = SearchEntry(id: .host(host.alias), title: host.alias, subtitle: host.subtitle, host: host)
        let api = SearchEntry(id: .terminal(UUID()), title: "API", subtitle: "~/projects/api", detail: "Codex", keywords: host.alias)
        let logs = SearchEntry(id: .terminal(UUID()), title: host.alias, subtitle: "/var/log/nginx", detail: "tail")
        let folder = SearchEntry(id: .folder(host: host.alias, path: "/var/log/nginx"), title: "nginx", subtitle: "/var/log/nginx")
        let command = SearchEntry(id: .command(UUID()), title: "查看日志", subtitle: "tail -n 20 access.log")
        let area = SearchEntry(id: .workspace(UUID()), title: "开发", subtitle: "API")
        let catalog = SearchCatalog(entries: [connection, api, logs, folder, command, area], recent: [logs, command])
        func matches(_ text: String) -> [SearchTarget] {
            catalog.results(for: SearchQuery(text, scope: .all)).map(\.id)
        }
        try require(matches("") == [logs.id, command.id, connection.id, folder.id, area.id, api.id], "全部应保留最近项，补齐各类型，再列出其余结果且不重复")
        let terminals = (0..<6).map { SearchEntry(id: .terminal(UUID()), title: "shell \($0)", subtitle: "~") }
        let mixed = SearchCatalog(entries: terminals + [connection, command, folder, area], recent: terminals)
        let all = mixed.results(for: SearchQuery("", scope: .all)).map(\.id)
        try require(Array(all.prefix(4)) == terminals.prefix(4).map(\.id) && Set(all.prefix(8).map(\.scope)).count == 5,
                    "最近只用过终端时，首屏也应能看到其他类型")
        try require(all.count == mixed.entries.count && Set(all) == Set(mixed.entries.map(\.id)), "全部应能浏览所有结果且不重复")
        try require(matches("debian") == [logs.id, api.id, connection.id], "同名主机的所有终端都应排在新连接前")
        try require(matches(":debian CODEX") == [api.id], "可组合主机和程序定位分屏")
        try require(matches("@dbn build 2222") == [connection.id], "主机保留别名模糊匹配和分组、端口搜索")
        try require(matches("/var/log") == [folder.id], "绝对路径只匹配目录，不切到同路径的终端")
        try require(matches(">access.log") == [command.id], "命令前缀能查原文")
        try require(matches("#开发") == [area.id], "工作区前缀只返回工作区")
    }

    @MainActor
    private static func verifyHostPickerAccessibility(model: AppModel, state: WindowState, window: NSWindow, home: String) async throws {
        try verifySearchResults()
        let config = URL(fileURLWithPath: home).appendingPathComponent(".ssh/config")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "Host github.com\n  HostName ssh.github.com\n  User git\nHost fixture-a\n  HostName fixture-a.example.invalid\nHost fixture-b\n  HostName fixture-b.example.invalid\n"
            .write(to: config, atomically: true, encoding: .utf8)
        model.reloadHosts()
        try require(model.hosts.map(\.alias) == ["github.com", "fixture-a", "fixture-b"], "Picker fixture must use only isolated SSH config")
        let sessions = model.tabs.map(\.sessionID)
        func pressHost(_ alias: String) throws {
            guard let content = window.attachedSheet?.contentView,
                  let row = element("hosts.row." + alias, in: content) else {
                throw TestFailure(description: "Host picker must use the shared family modal listing \(alias)")
            }
            try require(element("hosts.row.github.com", in: content) == nil, "Non-interactive Git hosts must be hidden from the host picker")
            try require(accessibilityBool(row, "accessibilityPerformPress"), "Pressing a host row must open the selected host")
        }
        model.openFilesPage(in: state)
        window.contentView = NSHostingView(rootView: RootView(model: model, window: state))
        window.orderFront(nil)
        try await settle()
        model.openHostPicker(in: state, purpose: .files)
        try await settle()
        try pressHost("fixture-b")
        try await eventually("Modal file connection") {
            model.fileWorkspace(for: state).remoteColumn?.fileSystem.host == "fixture-b"
        }
        try require(model.tabs.map(\.sessionID) == sessions, "Files host selection must not create a terminal")
        model.hideFiles(in: state)
        model.openHostPicker(in: state, purpose: .terminal)
        try await settle()
        try pressHost("fixture-b")
        try await eventually("Modal terminal connection") { model.tabs.count == sessions.count + 1 }
        try require(model.tabs.last?.alias == "fixture-b", "Picker must connect the chosen host")
        try require(!state.hostPickerPresented, "Connecting closes the host picker")

        window.setContentSize(NSSize(width: 880, height: 620))
        for files in [false, true] {
            if files { model.openFilesPage(in: state) } else { model.hideFiles(in: state) }
            try await settle()
            window.contentView?.layoutSubtreeIfNeeded()
            let sidebarVisible = !model.sidebarIsCollapsed(in: state, totalWidth: window.contentView!.bounds.width)
            for id in ["workspace.terminal", "workspace.files"] {
                try require(elements(id, in: window.contentView!).count == (sidebarVisible ? 1 : 0),
                            "Page navigation must follow sidebar visibility without duplicate entries: \(id)")
            }
        }
        window.setContentSize(NSSize(width: 1440, height: 900))
        try await verifyCompactHeaderGeometry(model: model, state: state, window: window)

        model.hideFiles(in: state)
        guard let source = model.selectedTab(in: state) else {
            throw TestFailure(description: "New terminal shortcut requires a selected fixture session")
        }
        let countBeforeNewTab = model.tabs.count
        model.newTab(in: state)
        try await eventually("new terminal in current context") { model.tabs.count == countBeforeNewTab + 1 }
        let newTab = model.selectedTab(in: state)
        try require(newTab?.id != source.id && newTab?.alias == source.alias &&
                    newTab?.directory == source.directory && newTab?.remoteDirectory == source.remoteDirectory,
                    "New terminal shortcut must preserve the source host and directory")
        try require(!state.hostPickerPresented, "New terminal shortcut must not open the host picker")
        window.orderOut(nil)
        window.contentView = nil
        print("ok: host picker, narrow page navigation and new terminal shortcut")
    }

    @MainActor
    private static func verifyDefaultSelection(model: AppModel, state: WindowState, window: NSWindow, home: String) async throws {
        let folder = home + "/theme-selection"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt", "c.txt", "d.txt"] {
            try Data(name.utf8).write(to: URL(fileURLWithPath: folder + "/" + name))
        }
        let workspace = model.fileWorkspace(for: state)
        let column = workspace.localColumn
        column.open(folder)
        column.start(at: folder)
        try await eventually("selection fixture loaded") { column.directory == folder && !column.loading }
        let rows = column.shown
        func arrow(_ down: Bool, shift: Bool = false) async throws {
            NSApp.sendEvent(keyEvent(down ? 125 : 126, down ? "\u{f701}" : "\u{f700}", in: window, modifiers: shift ? .shift : []))
            try await settle()
        }
        window.contentView = NSHostingView(rootView: FileColumnView(workspace: workspace, column: column))
        workspace.focus(column)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await eventually("selection window activated") { NSApp.isActive && window.isKeyWindow }
        try await settle()
        column.preview = nil
        column.click(rows[1], modifiers: [])
        try await arrow(true, shift: true)
        try require(column.selection == Set([rows[1].path, rows[2].path]), "Shift+Down extends the selection instead of replacing it")
        try require(column.preview == nil, "Extending the selection must not open a preview")
        try require(column.focusedSelectionPath == rows[2].path, "Multi-selection retains exactly one keyboard cursor")
        try await arrow(true, shift: true)
        try require(column.selection == Set(rows[1...3].map(\.path)), "Repeated Shift+Down keeps the initial anchor")
        try await arrow(false, shift: true)
        try require(column.selection == Set(rows[1...2].map(\.path)), "Shift+Up shrinks toward the anchor")
        try await arrow(false)
        try require(column.selection == [rows[1].path], "Plain arrow collapses the range at the keyboard cursor")
        try await eventually("arrow selection previews the current file") { column.preview?.decoded?.text == rows[1].name }
        column.click(rows[3], modifiers: .command)
        try require(column.selection == Set([rows[1].path, rows[3].path]), "Command-click toggles independently")
        column.prepareContextMenu(for: rows[1])
        try require(column.selection.count == 2, "Context menu retains a selected range")
        column.clearSelection()
        try await arrow(true)
        try require(column.selection == [rows[0].path], "Arrow from an empty selection starts at first row")
        try await eventually("keyboard navigation updates the preview") { column.preview?.decoded?.text == rows[0].name }
        column.selectAll()
        try require(column.focusedSelectionPath == rows[0].path, "Select All must preserve the keyboard position instead of jumping to the last row")
        print("ok: one keyboard cursor, Shift ranges and single-selection previews")
    }

    @MainActor
    private static func verifyFileHeaderFilterFocus(model: AppModel, state: WindowState, window: NSWindow, home: String) async throws {
        // 完整 RootView 的原生分栏宿主会扩大 visibleRect，单独挂载文件面板无法复现焦点被抢走。
        window.contentView = nil
        model.openLocalTerminal(at: home, placement: .newTab, beside: UUID(), in: state)
        try await eventually("create filter header terminal fixture") { model.tabs.count == 1 }
        window.contentView = NSHostingView(rootView: RootView(model: model, window: state))
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        model.openFilesPage(in: state)
        try await settle()
        for isCollapsed in [false, true] {
            state.presentation.sidebarCollapsed = isCollapsed
            model.showSection(.commands, in: state)
            try await settle()
            model.openFilesPage(in: state)
            try await settle()
            let filters = elements("files.filter", in: window.contentView!)
            try require(filters.count == 1, "The full file page must expose the local filter")
            let rect = frame(filters[0])
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            let location = window.convertPoint(fromScreen: NSPoint(x: rect.midX, y: rect.midY))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!, atStart: false)
            }
            try await settle()
            guard let editor = window.firstResponder as? NSTextView else {
                throw TestFailure(description: "Clicking the full file page filter must focus its text editor; got \(String(describing: window.firstResponder))")
            }
            editor.insertText("local-a", replacementRange: editor.selectedRange())
            try await settle()
            let column = model.fileWorkspace(for: state).localColumn
            try require(column.filter == "local-a" && column.shown.map(\.name) == ["local-a"],
                        "Typing in the full file page filter must update the visible files (collapsed: \(isCollapsed)); got \(column.filter) → \(column.shown.map(\.name))")
            column.filter = ""
            try await settle()
        }
        print("ok: full RootView file filter keeps input focus with expanded and collapsed sidebar")
    }

    @MainActor
    private static func verifyFilePanePointerFocus(model: AppModel, state: WindowState, workspace: FileWorkspace, window: NSWindow) async throws {
        let local = workspace.localColumn
        guard let remote = workspace.remoteColumn, let localEntry = local.shown.first(where: { !$0.isDirectory }), let remoteEntry = remote.shown.first else {
            throw TestFailure(description: "Pointer focus requires populated local and remote endpoints")
        }
        let localSelection = local.selection
        let remoteSelection = remote.selection
        // 只挂文件页，不留第二个 RootView：后面切回终端模式时它会创建终端视图。
        window.toolbar = nil
        window.contentView = NSHostingView(rootView:
            FilesWorkspaceView(model: model, window: state, relay: CanvasDropRelay()))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        local.selection = [localEntry.path]
        try await settle()
        local.selection = []
        remote.selection = []
        workspace.focus(local)
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()

        func find(_ id: String) -> NSObject? { element(id, in: window) }
        func frames(_ id: String) -> [NSRect] { elements(id, in: window).map(frame).sorted { $0.minX < $1.minX } }
        func center(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }
        func activate() async throws {
            try await eventually("activate file workspace test window") {
                if NSApp.isHidden { NSApp.unhide(nil) }
                if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
                if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
                return NSApp.isActive && window.isKeyWindow
            }
        }
        func click(_ point: NSPoint, simulateFocusLoss: Bool = false) async throws {
            try await activate()
            if simulateFocusLoss {
                // 失焦与恢复要在按下之前完成；mouseDown/mouseUp 之间隐藏应用会取消这次点击。
                let other = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 200, height: 100),
                                     styleMask: [.titled], backing: .buffered, defer: false)
                other.makeKeyAndOrderFront(nil)
                try await eventually("file window loses key focus") { other.isKeyWindow && !window.isKeyWindow }
                other.orderOut(nil)
                try await activate()
            }
            try await sendClick(point, in: window)
        }
        try await eventually("visible local row for pointer probe") { find("files.row.\(localEntry.path)") != nil }
        let rowFrame = frame(find("files.row.\(localEntry.path)")!)
        for key in ["name", "modified", "size", "kind"] {
            try require(elements("files.sort." + key, in: window).count == 2, "Both wide browsers show the sortable \(key) column")
        }
        try await click(center(rowFrame), simulateFocusLoss: true)
        try require(local.selection == [localEntry.path], "The first click after refocusing must select the local row; got \(local.selection)")
        if FilePreviewPolicy.kind(for: localEntry) != nil {
            try require(local.preview?.entry == localEntry, "A single click previews the local file")
        }
        guard let remoteRow = find("files.row." + remoteEntry.path) else {
            throw TestFailure(description: "The remote file row must be visible")
        }
        try await click(center(frame(remoteRow)))
        try require(remote.selection == [remoteEntry.path] && remote.preview?.entry == remoteEntry,
                    "A single click selects and previews the remote file")
        local.preview = nil
        remote.preview = nil
        remote.clearSelection()
        local.selection = []
        try await settle()
        let previewText = "preview-focus-marker"
        local.preview = FileColumn.Preview(
            entry: localEntry,
            decoded: TextFile.Decoded(text: previewText, encoding: .utf8, lineEnding: .lf),
            truncated: false,
            error: nil)
        workspace.focus(remote)
        try await eventually("unfocused preview text is mounted") {
            descendants(window.contentView!).contains { ($0 as? PreviewTextView)?.string == previewText }
        }
        guard let previewTextView = descendants(window.contentView!).compactMap({ $0 as? PreviewTextView })
            .first(where: { $0.string == previewText }) else {
            throw TestFailure(description: "The unfocused pane must show its native preview text")
        }
        let previewPoint = window.convertPoint(toScreen: previewTextView.convert(
            NSPoint(x: previewTextView.bounds.midX, y: min(24, previewTextView.bounds.midY)), to: nil))
        try await click(previewPoint)
        try require(workspace.focusedColumn === local && workspace.focusedGroupID == workspace.groupID(of: local),
                    "Clicking the native preview of the unfocused file pane must move focus and the highlight")
        local.preview = nil
        try await settle()
        print("ok: unfocused preview click focuses that file pane")
        let rowMenuProbe = NativeMenuProbe()
        defer { rowMenuProbe.stop() }
        try await sendClick(center(rowFrame), in: window, right: true)
        try require(local.selection == [localEntry.path], "Right-click must select the pointed row; got \(local.selection)")
        guard let rowMenu = rowMenuProbe.menu else { throw TestFailure(description: "Right-click must open the native menu") }
        let rowMenuLabels = rowMenu.items.map(\.title)
        try require(rowMenuLabels.contains(String(localized: "Rename")) && !rowMenuLabels.contains(String(localized: "New Folder")),
                    "File context menu owns entry actions and excludes directory actions")
        FamilyMenuPresenter.shared.dismiss()
        let toolbar = frames("files.actions")
        try require(toolbar.count == 2, "Both file panes expose directory actions")
        let directoryMenuProbe = NativeMenuProbe()
        defer { directoryMenuProbe.stop() }
        try await click(center(toolbar[0]))
        guard let directoryMenu = directoryMenuProbe.menu else { throw TestFailure(description: "The directory actions menu must open") }
        let directoryLabels = directoryMenu.items.map(\.title)
        try require(directoryLabels.contains(String(localized: "New Folder")) && !directoryLabels.contains(String(localized: "Rename")),
                    "Toolbar menu owns directory actions without duplicating file actions")
        guard let selectAll = directoryMenu.items.firstIndex(where: { $0.title == String(localized: "Select All") }) else {
            throw TestFailure(description: "Directory menu must offer Select All")
        }
        directoryMenu.performActionForItem(at: selectAll)
        try await settle()
        try require(local.selection == Set(local.shown.map(\.path)) && FamilyMenuPresenter.shared.activeMenu == nil,
                    "Native directory menu action selects all files and tracking ends")
        let selectedTerminal = state.selectedTabID
        for (index, column) in [local, remote].enumerated() {
            workspace.focus(column === local ? remote : local)
            let returnMenuProbe = NativeMenuProbe()
            defer { returnMenuProbe.stop() }
            try await click(center(toolbar[index]))
            guard let menu = returnMenuProbe.menu,
                  let action = menu.items.firstIndex(where: { $0.title == String(localized: "Back to Terminals") }) else {
                throw TestFailure(description: "Each file pane must offer Back to Terminals")
            }
            let oldSessions = Set(model.tabs.map(\.id))
            menu.performActionForItem(at: action)
            try await eventually("return from files into the clicked pane's directory") {
                model.tabs.contains { !oldSessions.contains($0.id) }
            }
            let created = model.tabs.first { !oldSessions.contains($0.id) }!
            try require(state.section == .terminals && !state.presentation.filesVisible && state.selectedTabID == created.id,
                        "Returning from files must select the terminal opened in the current directory")
            try require(created.alias == column.fileSystem.host &&
                        (created.isLocal ? created.directory : created.remoteDirectory) == column.directory,
                        "Back to Terminals must use the clicked pane's host and directory, regardless of file selection or focus")
            model.closeTab(created.id)
            try require(Set(model.tabs.map(\.id)) == oldSessions, "Opening the directory must preserve existing sessions")
            if let selectedTerminal { model.selectOnly(selectedTerminal, in: state) }
            model.showSection(.files, in: state)
            try await settle()
        }
        local.selection = Set(local.shown.filter { !$0.isDirectory }.prefix(2).map(\.path))
        let multiple = local.selection
        try await settle()
        let multiMenuProbe = NativeMenuProbe()
        defer { multiMenuProbe.stop() }
        try await sendClick(center(rowFrame), in: window, right: true)
        try require(local.selection == multiple, "Right-clicking a selected file must preserve the multi-selection; got \(local.selection)")
        FamilyMenuPresenter.shared.dismiss()
        local.selection = [localEntry.path]
        try await settle()
        print("ok: pointer selection, context menus and Back to Terminals")

        // 筛到只剩一行，让空白处点击落在最后一行下方。
        let originalFilter = local.filter
        local.filter = localEntry.name
        try await settle()
        let paths = frames("files.path")
        try require(paths.count == 2, "Both file panes must expose a path control")
        let blankY = window.frame.minY + 150
        try await click(NSPoint(x: paths[1].midX, y: blankY))
        try require(workspace.focusedColumn === remote,
                    "Clicking the right file pane's blank area must move operation focus from the left pane")
        let down = keyEvent(125, "\u{f701}", in: window)
        NSApp.sendEvent(down)
        try await settle()
        try require(remote.selection == [remoteEntry.path] && local.selection == [localEntry.path],
                    "After clicking the right blank area, arrow keys must select files on the right and preserve the left selection (responder=\(String(describing: window.firstResponder)))")
        try await click(NSPoint(x: paths[0].midX, y: blankY))
        try require(workspace.focusedColumn === local, "Clicking the left blank area must restore left operation focus")
        let leftBeforeHeader = local.selection
        guard let remoteTitle = find("files.remoteLocation") else { throw TestFailure(description: "Remote header is missing") }
        try await click(center(frame(remoteTitle)))
        NSApp.sendEvent(down)
        try await settle()
        try require(workspace.focusedColumn === remote && local.selection == leftBeforeHeader,
                    "Clicking the right pane header must also move keyboard navigation to the right list")
        try await click(NSPoint(x: paths[0].midX, y: blankY))
        local.filter = originalFilter
        try await settle()
        remote.preview = nil
        try await settle()

        let localDirectory = local.directory, remoteDirectory = remote.directory
        if local.directory == local.home {
            local.open(local.home + "/local-a")
            try await eventually("browse before local home") { local.directory != local.home && !local.loading }
        }
        let beforeLocalHome = local.directory
        let homes = frames("files.home")
        try require(homes.count == 2, "Both local and remote panes expose a Home button")
        try await click(center(homes[0]))
        try await eventually("local Home button") { local.directory == local.home && !local.loading }
        try require(remote.directory == remoteDirectory, "Local Home must not navigate the remote pane")
        local.back()
        try await eventually("back after local Home") { local.directory == beforeLocalHome && !local.loading }
        local.open(localDirectory)
        try await eventually("restore local home probe") { local.directory == localDirectory && !local.loading }
        try require(remote.home == "/fixture-remote-home", "Remote Home resolves the user home instead of the shell startup directory")
        try await click(center(homes[1]))
        try await eventually("remote Home button") { remote.directory == remote.home && !remote.loading }
        try require(local.directory == localDirectory && workspace.focusedColumn === remote,
                    "Remote Home targets and focuses only its own file pane")
        remote.back()
        try await eventually("back after remote Home") { remote.directory == remoteDirectory && !remote.loading }

        let escape = keyEvent(53, "\u{1b}", in: window)
        // 模拟其他应用先接管焦点，再点击面包屑。
        NSApp.hide(nil)
        try await eventually("deactivate file workspace test window") { NSApp.isHidden && !window.isKeyWindow }
        for column in [local, remote] {
            let directory = column.directory
            let back = column.backStack, forward = column.forwardStack, selection = column.selection
            // 箭头和两侧空白共用一个编辑点击区。
            for position in [CGFloat(0), 0.5, 1] {
                guard let separator = find("files.path.separator." + directory) else {
                    throw TestFailure(description: "Both file panes must expose the current path's separator")
                }
                let rect = frame(separator)
                try await click(NSPoint(x: rect.minX + 1 + position * (rect.width - 2), y: rect.midY))
                guard let editor = window.firstResponder as? NSTextView else {
                    throw TestFailure(description: "Clicking the separator region must enter path editing: \(column.title), position=\(position)")
                }
                try require(editor.string == directory && workspace.focusedColumn === column,
                            "Separator editing targets its own pane and shows the complete path")
                try require(column.directory == directory && column.backStack == back && column.forwardStack == forward
                            && column.selection == selection,
                            "Separators and gaps must not navigate, change history or change file selection")
                NSApp.sendEvent(escape)
                try await settle()
                try require(find("files.path.editor") == nil, "Escape exits separator editing")
            }
        }

        for (index, column) in [local, remote].enumerated() {
            let other = column === local ? remote : local
            workspace.focus(other)
            try await settle()
            let filters = frames("files.filter")
            try require(filters.count == 2, "Wide panes expose an inline filter in each host header")
            let directory = column.directory, selection = column.selection
            try await click(center(filters[index]))
            guard let editor = window.firstResponder as? NSTextView else {
                throw TestFailure(description: "The first click on the other pane's filter must retain text focus")
            }
            editor.insertText("__filter_probe__", replacementRange: editor.selectedRange())
            try await settle()
            try require(column.filter == "__filter_probe__" && column.shown.isEmpty && other.filter.isEmpty
                        && workspace.focusedColumn === column,
                        "Typing in the header filters only its own pane on the first click")
            NSApp.sendEvent(escape)
            try await settle()
            try require(column.filter.isEmpty && column.directory == directory && column.selection == selection,
                        "Clearing the filter preserves the folder and file selection")
        }

        guard let ancestor = find("files.path.component./remote") else {
            throw TestFailure(description: "The remote path must expose clickable ancestors")
        }
        try await click(center(frame(ancestor)))
        try await eventually("click breadcrumb ancestor") { remote.directory == "/remote" && !remote.loading }
        try require(local.directory == localDirectory && !(window.firstResponder is NSTextView),
                    "Clicking an ancestor navigates only its pane without starting path editing")
        remote.back()
        try await eventually("back after breadcrumb") { remote.directory == remoteDirectory && !remote.loading }
        guard let current = find("files.path.component." + remoteDirectory) else {
            throw TestFailure(description: "The current directory must expose its own breadcrumb")
        }
        try await click(center(frame(current)))
        guard let editor = window.firstResponder as? NSTextView else {
            throw TestFailure(description: "Clicking the current directory must edit the full path")
        }
        try require(editor.string == remoteDirectory, "Path editing starts with the complete absolute directory")
        let typedPath = "/remote/目录 with spaces"
        editor.selectAll(nil)
        editor.insertText(typedPath, replacementRange: editor.selectedRange())
        NSApp.sendEvent(keyEvent(36, "\r", in: window))
        try await eventually("commit edited remote path") { remote.directory == typedPath && !remote.loading }
        try require(find("files.path.editor") == nil, "Submitting the path returns to breadcrumbs")
        let editTargets = frames("files.path.edit")
        try require(editTargets.count == 2, "Each breadcrumb bar must retain a blank editing target")
        workspace.focus(local)
        try await click(center(editTargets[1]))
        // 面包屑先换成 TextField，下一轮主队列才请求焦点。
        try await eventually("blank path space opens the right pane's path editor") {
            workspace.focusedColumn === remote && window.firstResponder is NSTextView
        }
        let cancelledEditor = window.firstResponder as! NSTextView
        cancelledEditor.selectAll(nil)
        cancelledEditor.insertText("/remote/do-not-navigate", replacementRange: cancelledEditor.selectedRange())
        NSApp.sendEvent(escape)
        try await settle()
        try require(remote.directory == typedPath && find("files.path.editor") == nil,
                    "Escape discards the edited path without navigating")
        remote.back()
        try await eventually("restore breadcrumb probe") { remote.directory == remoteDirectory && !remote.loading }
        local.selection = localSelection
        remote.selection = remoteSelection
        window.makeFirstResponder(nil)
        window.orderOut(nil)
        window.contentView = nil
        print("ok: pane focus, Home, breadcrumbs, path editing and header filters")
    }

    @MainActor
    private static func verifyFolderLoadStates(window: NSWindow, workspace: FileWorkspace, folder: String) async throws {
        let column = FileColumn(fileSystem: FolderLoadFixture(folder: folder))
        let emptyLabel = String(localized: "This folder is empty")
        window.contentView = NSHostingView(rootView: GeometryReader { geometry in
            VStack(spacing: 0) {
                FileColumnHeader(workspace: workspace, column: column, width: geometry.size.width) { Text("Fixture") }
                FileColumnView(workspace: workspace, column: column)
            }
        })
        try await settle()
        try require(!accessibilityLabels(window.contentView!).contains(emptyLabel), "An unrequested folder must not be reported as empty")
        column.start(at: nil)
        try require(column.loading, "Initial home lookup must immediately enter the loading state")
        try await eventually("first folder load failure") { !column.loading && column.error != nil }
        try await settle()
        try require(column.directory.isEmpty && !accessibilityLabels(window.contentView!).contains(emptyLabel),
                    "A failed first load must show its error without claiming the folder is empty")

        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        column.refresh()
        try require(column.loading && column.error == nil, "Refresh must retry a failed first load and clear its stale error")
        try await eventually("empty folder retry success") { !column.loading && column.directory == folder && column.error == nil }
        try await eventually("loaded empty folder accessibility text") { accessibilityLabels(window.contentView!).contains(emptyLabel) }

        let longFolder = folder + "/" + String(repeating: "long-project-directory-", count: 6)
        try FileManager.default.createDirectory(atPath: longFolder, withIntermediateDirectories: false)
        let file = longFolder + "/" + String(repeating: "large-artifact-", count: 8) + ".txt"
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: file))
        column.open(longFolder)
        try await eventually("load long path") { column.directory == longFolder && !column.loading }
        let protectedIDs: Set<String> = ["files.filter", "files.path", "files.home", "files.row.\(file)", "files.actions"]
        for width in [CGFloat(185), 310, 620] {
            window.setContentSize(NSSize(width: width, height: 500))
            try await settle()
            window.contentView?.layoutSubtreeIfNeeded()
            let content = window.contentView!
            try require(accessibilityLabels(content).contains(String(localized: "Modified")) == (width == 620),
                        "Optional metadata must follow the assigned pane width, not a long path's intrinsic width")
            let protected = accessibilityElements(content).filter { element in
                protectedIDs.contains(accessibilityValue(element, "accessibilityIdentifier") as? String ?? "")
                    || ["accessibilityLabel", "accessibilityTitle"].contains { name in
                        let value = accessibilityValue(element, name)
                        return ((value as? String) ?? (value as? NSAttributedString)?.string) == String(localized: "Filter")
                    }
            }
            try require(protected.count >= 5, "Home, path, file row, actions and filter must remain accessible at \(width)-point width")
            let bounds = window.convertToScreen(NSRect(origin: .zero, size: content.bounds.size))
            for element in protected {
                let rect = frame(element)
                try require(rect.width > 0 && rect.minX >= bounds.minX - 1 && rect.maxX <= bounds.maxX + 1,
                            "Long paths and rows must fit inside the assigned \(width)-point file pane: \(rect), container \(bounds)")
            }
        }
        window.setContentSize(NSSize(width: 1440, height: 900))
        print("ok: folder load states and long paths in narrow panes")
    }

    @MainActor
    private static func verifyCompactHeaderGeometry(model: AppModel, state: WindowState, window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKey()
        try await eventually("activate compact header fixture") { window.isKeyWindow && NSApp.isActive }
        func find(_ id: String) -> NSObject? { element(id, in: window) }
        func split(_ view: NSView) -> NSSplitView? { descendants(view).lazy.compactMap { $0 as? NSSplitView }.first }
        let savedWidth = UserDefaults.standard.double(forKey: SidebarLayout.widthKey)
        defer { UserDefaults.standard.set(savedWidth, forKey: SidebarLayout.widthKey) }
        UserDefaults.standard.set(420.0, forKey: SidebarLayout.widthKey)
        model.openFilesPage(in: state)
        let files = model.fileWorkspace(for: state)
        if let remote = files.remoteColumn { files.openBrowserTab(remote) }
        else { files.showLocal(nil) }
        window.setContentSize(NSSize(width: 880, height: 620))
        state.presentation.sidebarCollapsed = true
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        let rootTop = window.convertToScreen(window.contentView!.convert(window.contentView!.bounds, to: nil)).maxY
        guard window.toolbar == nil, let local = find("files.localLocation") else {
            throw TestFailure(description: "The local file island must own its header without a native toolbar")
        }
        try require(abs(rootTop - frame(local).midY - FileBrowserLayout.tabStripHeight / 2) < 2,
                    "The file title stays centered in its island header below the outer gap")
        if let zoom = window.standardWindowButton(.zoomButton) {
            let zoomFrame = window.convertToScreen(zoom.convert(zoom.bounds, to: nil))
            try require(frame(local).minX > zoomFrame.maxX,
                        "Collapsed navigation must reserve space for the native window buttons")
        }
        let collapsedFileY = frame(local).midY
        model.toggleSidebar(in: state)
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        try require(!state.presentation.sidebarCollapsed, "The sidebar action restores the sidebar in a narrow window")
        try await eventually("restored file island headers are visible") {
            find("files.localLocation") != nil && (files.remoteColumn == nil || find("files.remoteLocation") != nil)
        }
        guard let native = split(window.contentView!), let title = find("files.localLocation") else {
            throw TestFailure(description: "Restored native sidebar and file header are required")
        }
        try require(native.arrangedSubviews[0].frame.width >= SidebarLayout.minWidth && native.arrangedSubviews[0].frame.width <= 276,
                    "Restored sidebar temporarily fits beside two file panes")
        try require(UserDefaults.standard.double(forKey: SidebarLayout.widthKey) == 420,
                    "Narrow recovery must preserve the saved sidebar width")
        try require(abs(frame(title).midY - collapsedFileY) < 1,
                    "Expanding the sidebar must not shift file headers vertically")
        window.setContentSize(NSSize(width: 1440, height: 900))
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        try require(abs(native.arrangedSubviews[0].frame.width - 420) < 2,
                    "A wider window restores the preferred sidebar width")
        let detailFrame = native.arrangedSubviews[1].frame
        for _ in 0..<2 {
            model.toggleSidebar(in: state)
            try await settle()
            try require(state.presentation.sidebarCollapsed, "The sidebar action must collapse the sidebar")
            try require(abs(native.arrangedSubviews[1].frame.height - detailFrame.height) < 1 &&
                        abs(native.arrangedSubviews[1].frame.minY - detailFrame.minY) < 1,
                        "Collapsing changes width only, never the content height or vertical origin")
            model.toggleSection(in: state)
            try await settle()
            try require(!state.presentation.filesVisible, "Shortcut actions must switch to Terminal")
            model.toggleSection(in: state)
            try await settle()
            try require(state.presentation.filesVisible, "Shortcut actions must switch back to Files")
            model.toggleSidebar(in: state)
            try require(!state.presentation.sidebarCollapsed, "Shortcut actions must restore the sidebar repeatedly")
        }
        for section: AppSection in [.terminals, .commands, .files] {
            model.showSection(section, in: state)
            try await settle()
            window.contentView?.layoutSubtreeIfNeeded()
            try require(window.toolbar == nil && window.titlebarSeparatorStyle == .none,
                        "All pages own their island headers without a global toolbar or separator")
            try require(split(window.contentView!) === native && native.window === window,
                        "Page changes must not detach or replace the navigation split")
            let bounds = native.convert(native.bounds, to: nil)
            try require(abs(bounds.maxY - window.contentView!.bounds.height) < 2,
                        "The navigation split extends through the titlebar while preserving the outer gap")
        }
        print("ok: island headers and full-height navigation across collapse, restore and page switches")
    }

    @MainActor
    private static func verifyStableWindowButtons(model: AppModel, state: WindowState, window: NSWindow) async throws {
        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let buttons = kinds.compactMap { window.standardWindowButton($0) }
        try require(buttons.count == kinds.count, "The workspace must expose all three native window buttons")
        func frame(_ button: NSButton) -> NSRect { button.convert(button.bounds, to: nil) }

        let wasCollapsed = state.presentation.sidebarCollapsed
        for collapsed in [false, true] {
            state.presentation.sidebarCollapsed = collapsed
            for source: AppSection in [.files, .commands] {
                model.showSection(source, in: state)
                try await settle()
                let frames = buttons.map(frame)
                let headerCenterY = window.frame.height - ShellLayout.compactHeaderHeight / 2
                try require(frames.allSatisfy { abs($0.midY - headerCenterY) < 1 },
                            "Window buttons in \(source) (collapsed: \(collapsed)) must align at y=\(headerCenterY): \(frames)")
                var movements: [String] = []
                let observers = zip(buttons, frames).map { button, original in
                    button.postsFrameChangedNotifications = true
                    return NotificationCenter.default.addObserver(
                        forName: NSView.frameDidChangeNotification, object: button, queue: nil
                    ) { _ in
                        // 等 AppKit 回到主队列再采样，只看最终位置会漏掉延迟复位前的跳动。
                        DispatchQueue.main.async {
                            let current = frame(button)
                            if current != original { movements.append("\(original) → \(current)") }
                        }
                    }
                }
                defer { observers.forEach(NotificationCenter.default.removeObserver) }
                model.showSection(.terminals, in: state)
                try await settle()
                try require(buttons.map(frame) == frames && movements.isEmpty,
                            "Window buttons moved during \(source) → Terminals (collapsed: \(collapsed)): \(movements)")
            }
        }
        state.presentation.sidebarCollapsed = wasCollapsed
        try await settle()
        print("ok: native window buttons stay put throughout Files/Commands → Terminal")
    }

    @MainActor
    private static func verifySidePreviews(model: AppModel, state: WindowState, window: NSWindow, home: String) async throws {
        let workspace = model.fileWorkspace(for: state)
        let local = workspace.localColumn
        let localPath = home + "/drawer-fixture.py"
        let localSource = "import os\n# local-drawer-marker 中文😀\nvalue = (42)\nprint(value)\n# " + String(repeating: "long-line ", count: 200)
        try Data(localSource.utf8).write(to: URL(fileURLWithPath: localPath))
        // 上一步留下了滚动位置；筛选后要点的预览样本始终在可见区。
        local.filter = "drawer-fixture.py"
        defer { local.filter = "" }
        local.refresh()
        try await eventually("local drawer fixture") { local.entries.contains { $0.path == localPath } }
        let entry = local.entries.first { $0.path == localPath }!
        local.selection = [localPath]

        func find(_ id: String) -> NSObject? { element(id, in: window) }
        func settleDrawer() async throws {
            try await Task.sleep(nanoseconds: 300_000_000)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        try await settleDrawer()
        guard let filePage = find("workspace.files.content") else {
            throw TestFailure(description: "File page must be accessible")
        }
        let pageFrame = frame(filePage)
        func closeSinglePreview() async throws {
            guard let close = find("files.preview.close") else { throw TestFailure(description: "Missing preview close button") }
            try require(accessibilityBool(close, "accessibilityPerformPress"), "The preview close button must work")
            try await settleDrawer()
            try require(find("files.preview.close") == nil, "The preview must stay closed")
        }
        func requireEqualLocalPreview() throws {
            guard let row = find("files.row." + localPath), let preview = find("files.preview.\(local.id)") else {
                throw TestFailure(description: "Missing local browser row or preview")
            }
            let previewFrame = frame(preview)
            try require(abs(frame(row).width - previewFrame.width) < 8 && abs(previewFrame.maxX - pageFrame.maxX) < 8,
                        "Without remote tabs, the local browser and preview split the full file page evenly")
        }
        workspace.open(entry, in: local, window: window)
        try await eventually("local-only preview opens") { local.preview?.decoded?.text == localSource }
        try await settleDrawer()
        try requireEqualLocalPreview()
        guard let content = window.contentView, let parent = content.superview,
              let previewEdge = find("files.preview.\(local.id)").map(frame) else {
            throw TestFailure(description: "Missing mounted file page")
        }
        for distance in [-3, 3] {
            let point = CGPoint(x: previewEdge.minX + CGFloat(distance), y: previewEdge.midY)
            let hit = content.hitTest(parent.convert(window.convertPoint(fromScreen: point), from: nil))
            try require(hit is PaneDividerView, "文件列表与预览交界的左右两侧均可拖动")
        }
        try await closeSinglePreview()
        guard let closedRow = find("files.row." + localPath) else { throw TestFailure(description: "Missing file row \(localPath)") }
        try require(abs(frame(closedRow).minX - pageFrame.minX) < 2 && abs(frame(closedRow).maxX - pageFrame.maxX) < 2,
                    "The closed preview must return both edges of the listing to the page: \(frame(closedRow)), page \(pageFrame)")
        workspace.open(entry, in: local, window: window)
        try await settleDrawer()

        guard let addHost = find("files.openedTabs.add") else { throw TestFailure(description: "Missing sidebar host picker") }
        try require(accessibilityBool(addHost, "accessibilityPerformPress"), "The sidebar plus opens the host picker")
        try require(state.hostPickerPresented && state.hostPickerPurpose == .files && find("files.remoteLocation") == nil,
                    "Choosing a host starts from the local browser")
        state.hostPickerPresented = false
        try await settleDrawer()
        workspace.openRemote(host: "fixture-a", at: "/fixture")
        let remote = workspace.remoteColumn!
        try await settleDrawer()
        guard let opened = find("files.openedTabs"),
              let openRemote = find("files.openedTabs.add"),
              let localTab = find("files.tab." + local.id.uuidString),
              let remoteTab = find("files.tab." + remote.id.uuidString) else {
            throw TestFailure(description: "Missing opened file groups, actions or tabs")
        }
        let labels = accessibilityLabels(opened)
        try require(labels.contains(String(localized: "Local Folders")) && labels.contains(String(localized: "Remote Hosts")),
                    "The file sidebar must name both local and remote groups")
        try require(find("files.openLocalFolder") != nil, "The local group header offers a folder picker")
        try require(find("locations.edit") == nil && find("files.toggleTransfer") == nil,
                    "Pinned locations have no edit mode and neither file header has a transfer toggle")
        try require(frame(localTab).midY > frame(openRemote).midY && frame(openRemote).midY > frame(remoteTab).midY,
                    "The host picker belongs to the remote group, below the local tabs")
        try require(find("files.remoteLocation") != nil && find("files.localLocation") != nil &&
                    find("files.preview.\(local.id)") != nil, "Opening the first host must also show the local browser and its preview")
        try await closeSinglePreview()
        let remoteEntry = FileEntry(name: "remote.txt", path: "/fixture/remote.txt", isDirectory: false, size: 20, mode: "-rw-r--r--", modified: nil)
        let remotePreview = FileColumn.Preview(entry: remoteEntry, decoded: .init(text: "remote-drawer-marker\n", encoding: .utf8, lineEnding: .lf), truncated: false, error: nil)
        remote.preview = remotePreview
        try await settleDrawer()
        guard let listing = find("files.remoteLocation"), let preview = find("files.preview.\(remote.id)") else {
            throw TestFailure(description: "Missing remote folder or preview")
        }
        try require(frame(listing).midX > pageFrame.midX && frame(listing).maxX <= frame(preview).minX &&
                    abs(frame(preview).maxX - pageFrame.maxX) < 8,
                    "A remote preview opens beside its browser and keeps the local pane visible")
        let secondRemote = workspace.addRemoteTab(host: "fixture-b", at: "/fixture-other")
        try await settleDrawer()
        guard let remoteRow = find("files.row./fixture-other/fixture.txt") else { throw TestFailure(description: "Missing second host's file row") }
        try require(find("files.preview.close") == nil && abs(frame(remoteRow).minX - pageFrame.midX) < 8 &&
                    abs(frame(remoteRow).maxX - pageFrame.maxX) < 8, "Without a preview the list fills the remote pane")
        workspace.openBrowserTab(remote)
        try await settleDrawer()
        try await closeSinglePreview()
        workspace.close(secondRemote)
        workspace.open(entry, in: local, window: window)
        try await settleDrawer()
        try require(find("files.remoteLocation") != nil && local.selection == [localPath],
                    "Working in the local pane keeps both browsers visible")
        func selectSidebarTab(_ column: FileColumn) async throws {
            guard let tab = find("files.tab." + column.id.uuidString), accessibilityBool(tab, "accessibilityPerformPress") else {
                throw TestFailure(description: "Missing opened file tab")
            }
            try await settleDrawer()
        }
        try await selectSidebarTab(local)
        try require(find("files.remoteLocation") == nil, "The local sidebar tab opens its standalone browser")
        try requireEqualLocalPreview()
        try await selectSidebarTab(remote)
        guard let previewBesideRemote = find("files.preview.\(local.id)") else {
            throw TestFailure(description: "Opening a remote tab must retain the local preview")
        }
        try require(find("files.remoteLocation") != nil && abs(frame(previewBesideRemote).maxX - pageFrame.midX) < 1,
                    "Selecting the host places it to the right of the local browser and preview")
        local.preview = nil
        try await settleDrawer()

        let remoteItem = FileTransfer.Item(path: "/fixture/remote.txt", isDirectory: false)
        for (item, source, target, destination, title, sourceText, targetText) in [
            (FileTransfer.Item(path: localPath, isDirectory: false), LocalFileSystem() as any FileSystem,
             remote, "/fixture", String(format: String(localized: "Upload %d items?"), 1), localPath, "fixture-a:/fixture"),
            (remoteItem, remote.fileSystem, local, home + "/local-a",
             String(format: String(localized: "Download %d items?"), 1), "fixture-a:/fixture/remote.txt", home + "/local-a")
        ] {
            workspace.receive([item], from: source, on: target, into: destination, window: window)
            try await eventually("upload or download confirmation") { window.attachedSheet != nil }
            let dialog = window.attachedSheet!
            let text = descendants(dialog.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
            try require(text.contains(title) && text.contains(sourceText) && text.contains(targetText),
                        "Confirmation identifies the direction, source and destination")
            try require(FileTransferQueue.shared.jobs.isEmpty, "Transfer must not start while confirmation is open")
            dialog.cancelOperation(nil)
            try await eventually("cancel upload or download") { window.attachedSheet == nil }
            try await settleDrawer()
            try require(FileTransferQueue.shared.jobs.isEmpty && !FileManager.default.fileExists(atPath: home + "/local-a/remote.txt"),
                        "Cancelling an upload or download must not enqueue or write a file")
        }
        var sawQueuedTransfer = false
        let observation = FileTransferQueue.shared.$jobs.sink { jobs in
            if !jobs.isEmpty { sawQueuedTransfer = true }
        }
        workspace.receive([FileTransfer.Item(path: localPath, isDirectory: false)], from: LocalFileSystem(),
                          on: local, into: home + "/local-a", window: window)
        try await eventually("drop confirmation") { window.attachedSheet != nil }
        let dialog = window.attachedSheet!
        try require(!sawQueuedTransfer, "A drop does not start before confirmation")
        // macOS 27 起 sheet 化的 NSAlert 不再在默认按钮上暴露 "\r"；改用窗口默认按钮 cell 识别确认按钮。
        guard let confirm = descendants(dialog.contentView!).compactMap({ $0 as? NSButton })
            .first(where: { $0.keyEquivalent == "\r" || ($0.cell != nil && $0.cell === dialog.defaultButtonCell) }) else {
            throw TestFailure(description: "Drop confirmation must have an action button")
        }
        confirm.performClick(nil)
        try await eventually("confirmed transfer starts") { sawQueuedTransfer }
        try await eventually("fixture transfer ends") { !FileTransferQueue.shared.hasActiveTransfers }
        observation.cancel()
        try await eventually("transfer dialog closed and file lists ready") {
            window.attachedSheet == nil && !local.loading && !remote.loading
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await settleDrawer()
        local.clearSelection()
        let directory = local.directory
        let layout = workspace.layout

        guard let row = find("files.row." + localPath) else { throw TestFailure(description: "Missing preview fixture row") }
        try await sendClick(NSPoint(x: frame(row).midX, y: frame(row).midY), in: window)
        try await eventually("single click loads the selected file preview") {
            local.selection == [localPath] && local.preview?.decoded?.text == localSource
        }
        try await settleDrawer()
        guard let localCodeView = descendants(window.contentView!).compactMap({ $0 as? PreviewTextView })
            .first(where: { $0.string == localSource }) else {
            throw TestFailure(description: "File drawer must mount the native code surface")
        }
        try require(!localCodeView.drawsBackground && localCodeView.enclosingScrollView?.drawsBackground == false,
                    "预览正文和滚动留白应透出工作区背景")
        let chrome = WindowChrome.workspace(isDark: AppearanceDriver.shared.isDark)
        let foreground = localCodeView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        try require(foreground == NSColor(chrome.text) && localCodeView.style.gutter == NSColor(chrome.secondary),
                    "预览正文和行号应使用当前主题配色")
        guard let left = find("files.preview.\(local.id)") else { throw TestFailure(description: "Local file opens its own preview card") }
        // macOS 27 起系统给预览卡片额外约 8pt 垂直内边距，只约束量级。
        try require(abs(frame(left).height - (pageFrame.height - ShellLayout.paneVerticalInset * 2)) < 16,
                    "Local preview fills the browser height")
        try require(local.directory == directory && local.selection == [localPath] && workspace.layout == layout,
                    "Opening preview keeps the clicked row selected and preserves the directory and pane layout")
        try await closeSinglePreview()
        try require(find("files.preview.\(local.id)") == nil && local.preview == nil, "Closing leaves no stale card")

        workspace.focus(remote)
        remote.preview = remotePreview
        try await settleDrawer()
        workspace.open(entry, in: local, window: window)
        try await eventually("open local preview beside remote preview") { local.preview?.decoded?.text == localSource }
        try await settleDrawer()
        guard remote.preview != nil, let localCard = find("files.preview.\(local.id)").map(frame),
              let remoteCard = find("files.preview.\(remote.id)").map(frame),
              let remoteFolder = find("files.remoteLocation").map(frame) else {
            throw TestFailure(description: "Local and remote previews stay open together")
        }
        try require(localCard.maxX <= remoteFolder.minX && remoteFolder.maxX <= remoteCard.minX
                    && abs(localCard.midY - remoteCard.midY) < 2,
                    "Each preview follows its own folder when both are open for transfer")
        guard let text = descendants(window.contentView!).first(where: { ($0 as? NSTextView)?.string.contains("remote-drawer-marker") == true }) as? NSTextView else {
            throw TestFailure(description: "Drawer must render a native text view")
        }
        text.cancelOperation(nil)
        try await settleDrawer()
        try require(remote.preview == nil && find("files.preview.\(remote.id)") == nil && local.preview != nil,
                    "Escape closes only the remote preview, preserving the local preview")
        try await closeSinglePreview()
        try require(local.preview == nil && local.directory == directory && local.selection == [localPath] && workspace.layout == layout,
                    "Closing both previews preserves directories, selection and split layout")
        try require(abs(frame(find("workspace.files.content")!).height - pageFrame.height) < 2,
                    "Closing preview restores the exact full-height file page")
        for width in [CGFloat(300), 620, 1200] {
            let previewWidth = WorkspacePreviewLayout.visibleWidth(available: width, isOpen: true, preferred: WorkspacePreviewLayout.defaultWidth)
            try require(previewWidth > 0 && previewWidth < width, "Inline preview leaves the file browsers visible at \(width) points")
        }
        workspace.open(entry, in: local, window: window)
        try await eventually("reopen preview before closing the remote tab") { local.preview?.decoded?.text == localSource }
        workspace.close(remote)
        try await settleDrawer()
        try require(find("files.remoteLocation") == nil && workspace.layout == layout,
                    "Closing the last server hides its pane and preserves the saved split")
        try requireEqualLocalPreview()
        local.preview = nil
        try await settleDrawer()
        print("ok: local and SSH previews, transfers and code preview")
    }

    @MainActor
    private static func verifyPinnedFolderDrag(window: NSWindow, workspace: FileWorkspace) async throws {
        let pins = PinnedLocations.shared
        let original = pins.items
        let directory = workspace.localColumn.directory
        let folders = ["drag-pin-a", "drag-pin-b"].map { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent($0) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: folder.appendingPathComponent("keep.txt"))
        }
        pins.add(folders)
        defer {
            for pin in pins.items where !original.contains(where: { $0.id == pin.id }) { pins.remove(pin.id) }
            workspace.localColumn.open(directory)
        }
        window.makeKeyAndOrderFront(nil)
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        func handle(_ path: String) throws -> PinnedLocationDragHandleView {
            guard let pin = pins.items.first(where: { $0.path == path }),
                  let view = descendants(window.contentView!).lazy.compactMap({ $0 as? PinnedLocationDragHandleView })
                    .first(where: { $0.itemID == pin.id }) else {
                throw TestFailure(description: "The real sidebar must mount a native handle for \(path)")
            }
            return view
        }
        func center(_ view: NSView) -> NSPoint {
            window.convertPoint(toScreen: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil))
        }
        func gesture(_ view: PinnedLocationDragHandleView, through points: [NSPoint], escape: Bool = false) throws {
            func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
                guard let event = NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    throw TestFailure(description: "Could not create pinned-folder pointer input")
                }
                return event
            }
            let start = center(view)
            for point in points { NSApp.postEvent(try event(.leftMouseDragged, point), atStart: false) }
            if escape {
                NSApp.postEvent(keyEvent(53, "\u{1b}", in: window), atStart: false)
            } else {
                NSApp.postEvent(try event(.leftMouseUp, points.last ?? start), atStart: false)
            }
            view.mouseDown(with: try event(.leftMouseDown, start))
        }
        let a = try handle(folders[0].path), b = try handle(folders[1].path)
        guard let area = a.area, let sidebar = area.sidebar else {
            throw TestFailure(description: "The real sidebar must register its complete drag boundary")
        }
        let bounds = window.convertToScreen(sidebar.convert(sidebar.bounds, to: nil))
        let outside = NSPoint(x: bounds.maxX + 80, y: bounds.midY)
        let before = pins.items
        try gesture(a, through: [])
        try await eventually("click pinned folder") { workspace.localColumn.directory == folders[0].path }
        try require(pins.items == before, "Ordinary clicks must open without changing pinned folders")
        try gesture(a, through: [outside], escape: true)
        try require(pins.items == before, "Escape outside the sidebar must cancel without unpinning")
        try gesture(a, through: [outside, center(a)])
        try require(pins.items == before, "Returning to the original row must preserve pins and order")
        for y in [bounds.minY + 10, bounds.maxY - 10] {
            try gesture(a, through: [NSPoint(x: bounds.midX, y: y)])
            try require(pins.items == before, "Sidebar header and footer drops must neither unpin nor reorder")
        }
        try gesture(b, through: [NSPoint(x: center(a).x, y: center(a).y + 4)])
        try require(pins.items.firstIndex(where: { $0.id == b.itemID })! < pins.items.firstIndex(where: { $0.id == a.itemID })!,
                    "Native dragging within the list must retain reorder support")
        try await settle()
        try require(!area.targeted && area.insertionBefore == nil, "Drag completion must clear insertion feedback")

        // 另一个窗口共用同一份常用目录，拖到那里不算拖出。
        let other = NSWindow(contentRect: NSRect(x: bounds.maxX + 100, y: bounds.minY, width: 200, height: 300),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let otherArea = PinnedLocationDragArea(locations: pins)
        otherArea.sidebar = other.contentView
        otherArea.list = other.contentView
        other.orderFront(nil)
        try gesture(b, through: [other.convertPoint(toScreen: NSPoint(x: 100, y: 150))])
        try require(pins.items.contains(where: { $0.id == b.itemID }), "Dropping in another sidebar must retain the pin")
        other.orderOut(nil)
        other.contentView = nil
        sidebar.isHidden = true
        area.finish(b.itemID!, at: outside)
        sidebar.isHidden = false
        try require(pins.items.contains(where: { $0.id == b.itemID }), "A missing source boundary must never unpin")

        try gesture(a, through: [outside])
        try require(!pins.items.contains(where: { $0.id == a.itemID }), "Mouse-up outside the sidebar must unpin")
        try require(PinnedLocations().items == pins.items, "Drag removal must persist")
        let contents = try String(contentsOf: folders[0].appendingPathComponent("keep.txt"), encoding: .utf8)
        try require(contents == "keep", "Drag removal must leave the actual directory and its files untouched")
        print("ok: pinned folder native drag")
    }

    @MainActor
    private static func verifySingleFilesEntry(_ window: NSWindow, visible: Bool) throws {
        let identifiers = accessibilityElements(window.contentView!).compactMap { accessibilityValue($0, "accessibilityIdentifier") as? String }
        try require(identifiers.filter { $0 == "workspace.files" }.count == 1,
                    "Files must have exactly one presentation entry")
        try require(identifiers.filter { $0 == "workspace.files.content" }.count == (visible ? 1 : 0),
                    "Only one file workspace can be visible, and Terminal mode must remove it")
    }

    private static func settle() async throws {
        try await Task.sleep(nanoseconds: 80_000_000)
    }

    @MainActor
    private static func eventually(_ name: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw TestFailure(description: "Timed out: \(name)")
    }

    private static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw TestFailure(description: message) }
    }

    @MainActor
    private static func sendClick(_ screenPoint: NSPoint, in window: NSWindow, right: Bool = false) async throws {
        let point = window.convertPoint(fromScreen: screenPoint)
        let types: [NSEvent.EventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for type in types {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == types[0] ? 1 : 0) else {
                throw TestFailure(description: "Could not create a native click")
            }
            NSApp.sendEvent(event)
            try await settle()
        }
    }

    @MainActor
    private static func keyEvent(_ code: UInt16, _ characters: String, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    @MainActor
    private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    @MainActor
    private static func accessibilityBool(_ element: NSObject, _ name: String) -> Bool {
        let selector = NSSelectorFromString(name)
        guard element.responds(to: selector) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(element.method(for: selector), to: Getter.self)(element, selector)
    }

    @MainActor
    private static func frame(_ element: NSObject) -> NSRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard element.responds(to: selector) else { return .zero }
        typealias Getter = @convention(c) (AnyObject, Selector) -> NSRect
        return unsafeBitCast(element.method(for: selector), to: Getter.self)(element, selector)
    }

    @MainActor
    private static func accessibilityValue(_ element: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }

    @MainActor
    private static func accessibilityElements(_ object: Any) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        func walk(_ object: Any) -> [NSObject] {
            guard let element = object as? NSObject, visited.insert(ObjectIdentifier(element)).inserted else { return [] }
            let children = accessibilityValue(element, "accessibilityChildren") as? [Any] ?? []
            return [element] + children.flatMap(walk)
        }
        return walk(object)
    }

    @MainActor
    private static func elements(_ id: String, in root: Any) -> [NSObject] {
        accessibilityElements(root).filter { accessibilityValue($0, "accessibilityIdentifier") as? String == id }
    }

    @MainActor
    private static func element(_ id: String, in root: Any) -> NSObject? { elements(id, in: root).first }

    @MainActor
    private static func accessibilityLabels(_ object: Any) -> [String] {
        // SwiftUI 节点可能返回富文本标签，却不声明协议遵循。
        accessibilityElements(object).flatMap { element in
            ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { selector -> String? in
                let value = accessibilityValue(element, selector)
                return (value as? String) ?? (value as? NSAttributedString)?.string
            }
        }
    }
}

/// NSMenu 同步跟踪鼠标，只能在它的跟踪 run loop 里观察并关闭。
@MainActor
private final class NativeMenuProbe {
    var menu: NSMenu?
    private var timer: Timer?
    init() {
        timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, let menu = FamilyMenuPresenter.shared.activeMenu else { return }
                self.menu = menu
                menu.cancelTracking()
                timer.invalidate()
            }
        }
        RunLoop.main.add(timer!, forMode: .common)
        RunLoop.main.add(timer!, forMode: .eventTracking)
    }
    func stop() { timer?.invalidate() }
}
