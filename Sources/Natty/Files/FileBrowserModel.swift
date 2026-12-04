import AppKit
import Combine
import Foundation

/// One column of a file pane: this Mac or one host. Path, history, selection, sort and filter,
/// like one `SftpPane` in 1Panel.
@MainActor
final class FileColumn: ObservableObject, Identifiable {
    typealias SortKey = FileSortKey

    /// Text, or a Quick Look of a supported image/document, shown in the preview drawer.
    struct Preview: Equatable, Identifiable {
        var id: String { entry.path }
        var entry: FileEntry
        var decoded: TextFile.Decoded?
        /// Only the first `FileBrowserLayout.previewByteLimit` bytes are shown.
        var truncated: Bool
        var error: String?
        /// A local copy for Quick Look. Images, PDFs and the like; text files leave it nil.
        var quickLook: URL? = nil
        var isQuickLook = false
        var revision: FileRevision? = nil
        var isEditableText: Bool { decoded != nil && revision != nil && !isQuickLook }
        var download: PreviewDownload? = nil
    }

    /// Keep the remote copy only while the card is displaying it.
    final class PreviewDownload: Equatable {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ghostty-open-" + UUID().uuidString)
        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        deinit { try? FileManager.default.removeItem(at: directory) }
        static func == (lhs: PreviewDownload, rhs: PreviewDownload) -> Bool { lhs === rhs }
    }

    let fileSystem: any FileSystem
    nonisolated let id = UUID()
    @Published private(set) var directory = ""
    @Published private(set) var home = ""
    @Published private(set) var entries: [FileEntry] = []
    @Published private(set) var loading = false
    @Published var error: String?
    @Published private(set) var backStack: [String] = [] { didSet { onStateChange?() } }
    @Published private(set) var forwardStack: [String] = [] { didSet { onStateChange?() } }
    @Published var selection: Set<String> = [] { didSet { onStateChange?() } }
    @Published var isFilterFocused = false
    @Published var filter = "" { didSet { reconcileScrollAnchor(); onStateChange?() } }
    @Published var showHidden = false { didSet { reconcileScrollAnchor(); onStateChange?() } }
    @Published var sortKey: SortKey = .kind { didSet { onStateChange?() } }
    @Published var ascending = true { didSet { onStateChange?() } }
    /// Only the column's own views read it, so scrolling saves without redrawing the whole page.
    @Published var scrollAnchor: String? { didSet { onScrollAnchorChange?() } }
    /// The preview is not saved; only opening or closing it changes the workspace layout.
    @Published var preview: Preview? { didSet { if (oldValue == nil) != (preview == nil) { onStateChange?() } } }
    @Published private(set) var readingEncoding: TextFile.Encoding?
    private var previewRequest = UUID()
    private var previewTask: Task<Void, Never>?
    /// ↑↓ through a folder reads only the file the selection rests on.
    static let selectionPreviewDelay: Duration = .milliseconds(100)
    private var restoredState: FileWorkspace.Saved.Tab?
    private var anchor: String?
    @Published private(set) var selectionCursor: String?
    private var loadTask: Task<Void, Never>?
    /// The initial list can fail before `directory` has a successfully loaded value.
    private var attemptedPath: String?
    var loadingPath: String? { loading ? attemptedPath ?? savedPath : nil }
    /// False until `start` has its first folder; an `open` before then replaces that folder.
    private var started = false
    private var startOverride: String?
    private var initialPath: String?
    var savedPath: String? { directory.isEmpty ? startOverride ?? initialPath : directory }
    var savedScrollAnchor: String? { restoredState?.scrollAnchor ?? scrollAnchor }
    var onDirectoryChange: ((String) -> Void)?
    var onStateChange: (() -> Void)?
    var onScrollAnchorChange: (() -> Void)?

    func restore(_ state: FileWorkspace.Saved.Tab) {
        restoredState = state
        initialPath = state.path
        filter = state.filter ?? ""
        selection = Set(state.selection ?? [])
        showHidden = state.showHidden ?? false
        sortKey = state.sortKey ?? .kind
        ascending = state.ascending ?? true
        backStack = state.backStack ?? []
        forwardStack = state.forwardStack ?? []
        scrollAnchor = state.scrollAnchor
    }

    private func reconcileScrollAnchor() {
        guard !loading, !directory.isEmpty, let scrollAnchor,
              !shown.contains(where: { $0.path == scrollAnchor }) else { return }
        self.scrollAnchor = nil
    }

    init(fileSystem: any FileSystem) {
        self.fileSystem = fileSystem
    }

    var title: String {
        fileSystem.host ?? String(localized: "This Mac")
    }

    var isRemote: Bool { fileSystem.isRemote }

    /// Folders first, then the chosen column; hidden files and the filter applied.
    var shown: [FileEntry] {
        let keyword = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let visible = entries.filter { entry in
            if !showHidden, entry.isHidden { return false }
            if !keyword.isEmpty, !entry.name.lowercased().contains(keyword) { return false }
            return true
        }
        return visible.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let order: ComparisonResult
            switch sortKey {
            case .name:
                order = a.name.localizedStandardCompare(b.name)
            case .modified:
                order = (a.modified ?? .distantPast).compare(b.modified ?? .distantPast)
            case .size:
                order = a.size == b.size ? .orderedSame : a.size < b.size ? .orderedAscending : .orderedDescending
            case .kind:
                order = Self.kind(of: a).localizedStandardCompare(Self.kind(of: b))
            }
            // Type direction affects groups only; names within a type (including folders)
            // always stay in natural ascending order.
            if sortKey == .kind, order == .orderedSame {
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            let stable = order == .orderedSame ? a.name.localizedStandardCompare(b.name) : order
            return stable == (ascending ? .orderedAscending : .orderedDescending)
        }
    }

    var selectedEntries: [FileEntry] {
        shown.filter { selection.contains($0.path) }
    }

    var hasHiddenEntries: Bool { entries.contains(where: \.isHidden) }

    static func kind(of entry: FileEntry) -> String {
        if entry.isDirectory { return String(localized: "Folder") }
        let ext = (entry.name as NSString).pathExtension
        guard !ext.isEmpty, !entry.name.hasPrefix(".") || entry.name.dropFirst().contains(".") else {
            return String(localized: "File")
        }
        return ext.lowercased()
    }

    // MARK: Navigation

    func start(at path: String?) {
        guard !started, !loading else { return }
        initialPath = path
        loading = true
        Task {
            do {
                home = try await fileSystem.home()
            } catch {
                self.error = error.localizedDescription
            }
            let first = startOverride ?? path.flatMap { $0.isEmpty ? nil : $0 } ?? (home.isEmpty ? "/" : home)
            started = true
            load(first, record: false, fallback: home.isEmpty || first == home ? nil : home)
        }
    }

    func open(_ path: String) {
        let clean = FileRules.normalize(path)
        guard started else {
            startOverride = clean
            return
        }
        guard clean != (loading ? attemptedPath : directory) else { return }
        load(clean, record: true)
    }

    func back() {
        guard let previous = backStack.popLast() else { return }
        if !directory.isEmpty { forwardStack.append(directory) }
        load(previous, record: false)
    }

    func forward() {
        guard let next = forwardStack.popLast() else { return }
        if !directory.isEmpty { backStack.append(directory) }
        load(next, record: false)
    }

    func goHome() {
        guard !home.isEmpty else { return }
        open(home)
    }

    func refresh() {
        guard let path = directory.isEmpty ? attemptedPath : directory else { return }
        load(path, record: false, keepSelection: true)
    }

    /// `fallback` opens instead when `path` fails, e.g. a restored folder that was deleted.
    private func load(_ path: String, record: Bool, keepSelection: Bool = false, fallback: String? = nil) {
        loadTask?.cancel()
        attemptedPath = path
        loading = true
        error = nil
        let previous = directory
        loadTask = Task {
            do {
                let listed = try await fileSystem.list(path)
                guard !Task.isCancelled else { return }
                if record, !previous.isEmpty, previous != path {
                    backStack.append(previous)
                    forwardStack.removeAll()
                }
                let changed = directory != path
                directory = path
                entries = listed
                error = nil
                let restored = restoredState
                restoredState = nil
                if let restored, restored.path == path {
                    selection = Set(restored.selection ?? []).intersection(Set(listed.map(\.path)))
                    filter = restored.filter ?? ""
                    scrollAnchor = restored.scrollAnchor
                } else if changed || !keepSelection {
                    selection = []
                    anchor = nil
                    selectionCursor = nil
                    filter = ""
                    scrollAnchor = nil
                } else {
                    let paths = Set(listed.map(\.path))
                    selection = selection.intersection(paths)
                }
                loading = false
                reconcileScrollAnchor()
                if changed {
                    preview = nil
                    onDirectoryChange?(path)
                }
            } catch {
                guard !Task.isCancelled else { return }
                if let fallback {
                    load(fallback, record: false)
                    return
                }
                self.error = error.localizedDescription
                loading = false
            }
        }
    }

    // MARK: Selection

    /// 光标与多选集合分开保存：多选只有一个键盘位置，排序后按路径重新定位。
    var focusedSelectionPath: String? {
        if let selectionCursor, selection.contains(selectionCursor), shown.contains(where: { $0.path == selectionCursor }) {
            return selectionCursor
        }
        return selectedEntries.first?.path
    }

    /// Click, ⌘-click toggles, ⇧-click selects the range from the last plain click.
    func click(_ entry: FileEntry, modifiers: NSEvent.ModifierFlags) {
        let list = shown
        guard let index = list.firstIndex(of: entry) else { return }
        selectionCursor = entry.path
        if modifiers.contains(.shift), let anchorIndex = list.firstIndex(where: { $0.path == anchor }) {
            selection = Set(list[min(anchorIndex, index)...max(anchorIndex, index)].map(\.path))
            return
        }
        if modifiers.contains(.command) {
            if selection.contains(entry.path) { selection.remove(entry.path) }
            else { selection.insert(entry.path) }
        } else {
            selection = [entry.path]
        }
        anchor = entry.path
    }

    /// Right-click on a row outside the selection selects just that row.
    func prepareContextMenu(for entry: FileEntry) {
        guard !selection.contains(entry.path) else { return }
        selection = [entry.path]
        anchor = entry.path
        selectionCursor = entry.path
    }

    func clearSelection() {
        selection = []
        anchor = nil
        selectionCursor = nil
    }

    func selectAll() {
        let list = shown
        let cursor = focusedSelectionPath ?? list.first?.path
        selection = Set(list.map(\.path))
        anchor = cursor
        selectionCursor = cursor
    }

    /// ↑ / ↓；Shift 保留起点，反向移动可以缩短选区。
    @discardableResult
    func moveSelection(by delta: Int, extending: Bool = false) -> FileEntry? {
        let list = shown
        guard !list.isEmpty else { return nil }
        let cursor = focusedSelectionPath
        let current = list.firstIndex { $0.path == cursor }
        let index = min(list.count - 1, max(0, (current ?? (delta > 0 ? -1 : list.count)) + delta))
        if extending {
            let start = list.firstIndex { $0.path == anchor } ?? current ?? index
            anchor = list[start].path
            selection = Set(list[min(start, index)...max(start, index)].map(\.path))
        } else {
            selection = [list[index].path]
            anchor = list[index].path
        }
        selectionCursor = list[index].path
        return list[index]
    }

    func toggleSort(_ key: SortKey) {
        if sortKey == key {
            ascending.toggle()
        } else {
            sortKey = key
            ascending = true
        }
    }

    // MARK: Preview

    func showPreview(_ entry: FileEntry, using encoding: TextFile.Encoding? = nil, window: NSWindow? = nil,
                     after delay: Duration = .zero) {
        guard let kind = FilePreviewPolicy.kind(for: entry) else { return }
        if kind == .quickLook {
            showQuickLook(entry, window: window)
            return
        }
        readingEncoding = encoding
        let request = UUID()
        previewRequest = request
        preview = Preview(entry: entry, decoded: nil, truncated: false, error: nil)
        let limit = FileBrowserLayout.previewByteLimit
        previewTask?.cancel()
        previewTask = Task {
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                let snapshot = try await fileSystem.readPreview(entry.path, limit: limit + 1)
                guard previewRequest == request, preview?.entry == entry else { return }
                let truncated = snapshot.data.count > limit
                let decoded = await Task.detached(priority: .userInitiated) {
                    TextFile.decodePreview(Data(snapshot.data.prefix(limit)), using: encoding, truncated: truncated)
                }.value
                guard previewRequest == request, preview?.entry == entry else { return }
                preview = Preview(
                    entry: entry, decoded: decoded, truncated: truncated,
                    error: decoded == nil ? String(localized: "Not a text file") : nil,
                    revision: snapshot.revision
                )
            } catch {
                guard previewRequest == request, preview?.entry == entry else { return }
                preview?.error = error.localizedDescription
            }
        }
    }

    func reloadPreview(using encoding: TextFile.Encoding?) {
        guard let current = preview, !current.isQuickLook else { return }
        showPreview(current.entry, using: encoding)
    }

    /// 仅允许支持的图片和文档；在创建临时目录或下载前拒绝其他类型。
    func showQuickLook(_ entry: FileEntry, window: NSWindow?) {
        guard FilePreviewPolicy.kind(for: entry) == .quickLook else { return }
        let request = UUID()
        previewRequest = request
        previewTask?.cancel()
        readingEncoding = nil
        guard isRemote else {
            preview = Preview(
                entry: entry, decoded: nil, truncated: false, error: nil,
                quickLook: URL(fileURLWithPath: entry.path), isQuickLook: true
            )
            return
        }
        preview = Preview(entry: entry, decoded: nil, truncated: false, error: nil, isQuickLook: true)
        Task {
            var toast: Int?
            do {
                let download = try PreviewDownload()
                let paths = try await FileTransfer.run(
                    [FileTransfer.Item(path: entry.path, isDirectory: entry.isDirectory)],
                    from: fileSystem, to: LocalFileSystem(), into: download.directory.path, choice: .rename,
                    window: window, started: { toast = $0 }
                )
                guard previewRequest == request, preview?.entry == entry, let path = paths.first else { return }
                preview?.download = download
                preview?.quickLook = URL(fileURLWithPath: path)
            } catch {
                TransferToast.shared.fail(toast, FileError.notificationMessage(for: error), in: window)
                guard previewRequest == request, preview?.entry == entry else { return }
                preview?.error = error.localizedDescription
            }
        }
    }

    /// A draft always represents one complete revision, even when the preview is a prefix.
    func textForEditing(_ source: Preview) async throws -> TextFile.Decoded {
        guard source.isEditableText, let decoded = source.decoded else {
            throw FileError.message(String(localized: "Not a text file"))
        }
        let encoding = readingEncoding
        if !source.truncated {
            try await fileSystem.requireRegularFile(source.entry.path)
            return decoded
        }
        let snapshot = try await fileSystem.readComplete(source.entry.path, maximumBytes: TextFile.uploadConversionLimit)
        guard snapshot.revision == source.revision else { throw FileSafety.changed() }
        guard let complete = TextFile.decode(snapshot.data, using: encoding) else {
            throw FileError.message(String(localized: "Not a text file"))
        }
        return complete
    }

    func saveEditedText(_ text: String, original: TextFile.Decoded, source: Preview) async throws {
        guard source.isEditableText, let revision = source.revision else { throw FileSafety.changed() }
        let output = try TextFile.encode(text, encoding: original.encoding, lineEnding: original.lineEnding,
                                         includeBOM: original.hasBOM)
        _ = try await fileSystem.replaceFile(output, at: source.entry.path, expected: revision, keepBackup: false)
        if preview?.entry.path == source.entry.path {
            showPreview(source.entry, using: readingEncoding)
        }
        refresh()
    }

    /// Conversion always decodes the full current file, never the preview's truncated sample.
    func savePreviewFormat(encoding: TextFile.Encoding, lineEnding: TextFile.LineEnding?) async throws -> String? {
        guard let current = preview, let expected = current.revision, !current.isQuickLook else {
            throw FileError.message(String(localized: "Refresh the preview before converting"))
        }
        let snapshot = try await fileSystem.readComplete(current.entry.path, maximumBytes: 8 * 1024 * 1024)
        guard snapshot.revision == expected else { throw FileSafety.changed() }
        guard let decoded = TextFile.decode(snapshot.data, using: readingEncoding) else {
            throw FileError.message(String(localized: "Not a text file"))
        }
        let output = try TextFile.encode(decoded.text, encoding: encoding, lineEnding: lineEnding,
                                         includeBOM: encoding == decoded.encoding ? decoded.hasBOM : nil)
        let backup = try await fileSystem.replaceFile(output, at: current.entry.path, expected: expected)
        showPreview(current.entry, using: encoding)
        refresh()
        return backup
    }

    func convertPreviewToUTF8LF() async throws {
        _ = try await savePreviewFormat(encoding: .utf8, lineEnding: .lf)
    }

}

/// One window's independent file page: local browsing on the left, movable remote tabs on the right.
@MainActor
final class FileWorkspace: ObservableObject {
    /// One pane of the grid: its tabs and which one is shown.
    struct Group: Identifiable {
        let id: UUID
        var tabs: [FileColumn] = []
        var activeID: UUID?

        var active: FileColumn? { tabs.first { $0.id == activeID } }
    }

    typealias Saved = FileWorkspaceSnapshot

    let localGroupID: UUID
    private(set) var remoteGroupID: UUID
    @Published private(set) var layout: PaneNode
    @Published private(set) var groups: [UUID: Group] = [:]
    /// 单独打开本机文件夹时只显示本机，打开主机时显示完整分栏。
    @Published private var isLocalBrowser = true
    private let loadsFiles: Bool
    /// The pane last clicked or opened. ⌘W closes its current tab.
    @Published private(set) var focusedGroupID: UUID
    /// Panes in the order they were focused, latest last: "the other pane" for transfers.
    private var focusHistory: [UUID] = []
    /// Where hosts chosen in the host picker open; nil picks a pane as `openRemote` does.
    var pickerGroupID: UUID?
    /// Shared by the sidebar's vertical tab list and the pane grid it drops onto.
    let tabDrag = FileTabDragTracker()
    weak var model: AppModel?
    weak var windowState: WindowState?
    var onChange: ((Saved) -> Void)?
    private var pendingSave: Task<Void, Never>?

    init(saved: Saved?, model: AppModel, window: WindowState, loadImmediately: Bool = true) {
        self.model = model
        loadsFiles = loadImmediately
        windowState = window
        let saved = saved ?? Saved()
        let restored = saved.fixedColumns()
        let keepsLayout = saved.hasRestorableLayout
        let localID = keepsLayout ? saved.localGroupID! : UUID()
        let remoteID = keepsLayout ? saved.remoteGroupID! : UUID()
        localGroupID = localID
        remoteGroupID = remoteID
        func column(_ tab: Saved.Tab) -> FileColumn {
            let result = FileColumn(fileSystem: fileSystem(for: tab.host))
            result.restore(tab)
            return result
        }
        if keepsLayout {
            groups = Dictionary(uniqueKeysWithValues: saved.groups.map { item in
                var group = Group(id: item.id, tabs: item.tabs.map(column))
                group.activeID = group.tabs.isEmpty ? nil : group.tabs[min(max(0, item.active), group.tabs.count - 1)].id
                return (item.id, group)
            })
            layout = saved.layout!
            focusedGroupID = saved.focused.flatMap { id in saved.groups.contains { $0.id == id } ? id : nil } ?? localID
        } else {
            var local = Group(id: localID, tabs: restored.local.map(column))
            var remote = Group(id: remoteID, tabs: restored.remote.map(column))
            if local.tabs.isEmpty { local.tabs = [column(Saved.Tab(host: nil, path: NSHomeDirectory()))] }
            local.activeID = local.tabs[min(restored.activeLocal, local.tabs.count - 1)].id
            remote.activeID = remote.tabs.isEmpty ? nil : remote.tabs[min(restored.activeRemote, remote.tabs.count - 1)].id
            groups = [localID: local, remoteID: remote]
            let restoredRatio: CGFloat
            if case .split(let old)? = saved.layout { restoredRatio = min(0.7, max(0.3, old.ratio)) }
            else { restoredRatio = 0.5 }
            layout = .split(SplitNode(id: UUID(), axis: .vertical, ratio: restoredRatio,
                                     leading: .leaf(localID), trailing: .leaf(remoteID)))
            focusedGroupID = restored.focusRemote && remote.active != nil ? remoteID : localID
        }
        if groups[focusedGroupID]?.active == nil { focusedGroupID = localID }
        isLocalBrowser = remoteColumn == nil || saved.isLocalBrowser == true
        if isLocalBrowser { focusedGroupID = localID }
        focusHistory = groupIDs.filter { $0 != focusedGroupID } + [focusedGroupID]
        for column in allTabs { observe(column) }
    }

    var localColumn: FileColumn { groups[localGroupID]!.active! }
    var remoteColumn: FileColumn? { groups[remoteGroupID]?.active }
    var remoteTabs: [FileColumn] { allTabs.filter(\.isRemote) }
    var localLocations: [FileColumn] { groups[localGroupID]?.tabs ?? [] }
    var activeHost: String? { remoteColumn?.fileSystem.host }
    func browseRemote(host: String, at path: String? = nil) { openRemote(host: host, at: path) }
    func browseLocal(at path: String) { showLocal(path) }

    func openBrowserTab(_ column: FileColumn) {
        isLocalBrowser = !column.isRemote
        activate(column)
    }

    /// Panes in reading order.
    var groupIDs: [UUID] { WorkspaceBoard.leafIDs(layout) }
    /// All browsing locations, including inactive tabs in each pane.
    var allTabs: [FileColumn] { groupIDs.flatMap { groups[$0]?.tabs ?? [] } }
    var visibleLayout: PaneNode {
        isLocalBrowser || remoteColumn == nil ? .leaf(localGroupID) : layout
    }

    var openColumns: [FileColumn] { WorkspaceBoard.leafIDs(visibleLayout).compactMap { groups[$0]?.active } }

    func loadIfNeeded(_ column: FileColumn) {
        if loadsFiles { column.start(at: column.savedPath) }
    }
    var focusedColumn: FileColumn? { groups[focusedGroupID]?.active }

    func groupID(of column: FileColumn) -> UUID? {
        groups.first { $0.value.tabs.contains { $0 === column } }?.key
    }

    /// The fixed opposite endpoint, independent of keyboard focus history.
    func other(than column: FileColumn) -> FileColumn? {
        column.isRemote ? localColumn : remoteColumn
    }

    func focus(_ column: FileColumn) {
        guard let id = groupID(of: column) else { return }
        focusGroup(id)
    }

    func focusGroup(_ id: UUID) {
        guard groups[id] != nil else { return }
        if let window = windowState { model?.focusFiles(in: window) }
        focusedGroupID = id
        if id != localGroupID {
            remoteGroupID = id
            isLocalBrowser = false
        }
        focusHistory.removeAll { $0 == id }
        focusHistory.append(id)
        save()
    }

    func selectGroup(_ id: UUID) {
        focusGroup(id)
        save()
    }

    // MARK: Tabs

    @discardableResult
    func addLocalTab(at path: String?, in groupID: UUID? = nil) -> FileColumn {
        let target = localGroupID
        let current = groups[target]?.active.flatMap { $0.isRemote ? nil : $0.directory }
        let column = makeColumn(host: nil, path: path ?? current ?? NSHomeDirectory())
        insert(column, into: target, at: nil)
        return column
    }

    /// 侧栏「本机目录」加号：已打开的同路径标签复用，否则新建标签。
    func openLocalFolder(at path: String) {
        let key = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if let existing = localLocations.first(where: {
            URL(fileURLWithPath: $0.savedPath ?? $0.directory).resolvingSymlinksInPath().path == key
        }) {
            openBrowserTab(existing)
            return
        }
        addLocalTab(at: path)
    }

    @discardableResult
    func addRemoteTab(host: String, at path: String? = nil, in groupID: UUID? = nil) -> FileColumn {
        let column = makeColumn(host: host, path: path)
        let target = groupID.flatMap { $0 != localGroupID && groups[$0] != nil ? $0 : nil } ?? remoteGroupID
        insert(column, into: target, at: nil)
        return column
    }

    /// The host's tab if one is open (in `groupID` when given), moved to `path` when given;
    /// otherwise a new tab there.
    func openRemote(host: String, at path: String?, in groupID: UUID? = nil) {
        let candidates = ([remoteColumn].compactMap { $0 } + remoteTabs)
        if let existing = candidates.first(where: { $0.fileSystem.host == host }) {
            openBrowserTab(existing)
            if let path, !path.isEmpty {
                existing.open(path)
            }
            return
        }
        addRemoteTab(host: host, at: path, in: groupID)
    }

    /// A tab on this Mac moves to `path`: the focused pane's current tab, else another pane's
    /// current tab, else any; without any, a new tab.
    func showLocal(_ path: String?) {
        isLocalBrowser = true
        let current = ([focusedGroupID] + focusHistory.reversed()).compactMap { groups[$0]?.active }
        guard let column = current.first(where: { !$0.isRemote }) ?? allTabs.first(where: { !$0.isRemote }) else {
            addLocalTab(at: path)
            return
        }
        activate(column)
        if let path, !path.isEmpty {
            column.open(path)
        }
    }

    func activate(_ column: FileColumn) {
        guard let id = groupID(of: column) else { return }
        groups[id]?.activeID = column.id
        loadIfNeeded(column)
        focusGroup(id)
        save()
    }

    func close(_ column: FileColumn) {
        guard let id = groupID(of: column) else { return }
        if id == localGroupID, localLocations.count == 1 { return }
        detach(column, from: id)
        removeIfEmpty(id)
        if remoteColumn == nil { isLocalBrowser = true }
        if focusedGroupID == id, groups[id]?.active == nil { focusGroup(localGroupID) }
        save()
    }

    /// ⌘W in the Files area. False when there is nothing to close there.
    func closeFocusedTab() -> Bool {
        guard let column = focusedColumn else { return false }
        close(column)
        return true
    }

    /// Dragging within a tab strip: `column` takes `target`'s place.
    func reorder(_ column: FileColumn, toward target: FileColumn) {
        guard target !== column, let id = groupID(of: column), var group = groups[id],
              let from = group.tabs.firstIndex(where: { $0 === column }),
              let to = group.tabs.firstIndex(where: { $0 === target }) else { return }
        group.tabs.move(fromOffsets: [from], toOffset: to > from ? to + 1 : to)
        groups[id] = group
        activate(column)
    }

    /// Whether dropping `column` on pane `groupID` toward `edge` changes anything: a tab cannot join
    /// its own pane, and the only tab of a pane cannot split that pane.
    func canDrop(_ column: FileColumn, on target: UUID, edge: SplitEdge) -> Bool {
        guard column.isRemote, target != localGroupID, let source = groupID(of: column),
              let destination = groups[target] else { return false }
        if source == target { return edge != .center && destination.tabs.count > 1 }
        return !destination.tabs.isEmpty || edge == .center
    }

    func drop(_ column: FileColumn, on target: UUID, edge: SplitEdge, before: FileColumn? = nil) {
        guard canDrop(column, on: target, edge: edge), let source = groupID(of: column) else { return }
        detach(column, from: source)
        if edge == .center {
            let index = before.flatMap { before in groups[target]?.tabs.firstIndex { $0 === before } }
            insert(column, into: target, at: index)
        } else {
            let id = UUID()
            groups[id] = Group(id: id)
            layout = PaneLayout.split(layout, target: target, with: id, edge: edge)
            insert(column, into: id, at: nil)
        }
        removeIfEmpty(source)
        save()
    }

    func setSplitRatio(_ id: UUID, to ratio: CGFloat) {
        layout = PaneLayout.setRatio(id, to: ratio, in: layout)
        save()
    }

    func evenOutSplit(_ id: UUID) {
        guard let ratio = PaneLayout.evenRatio(for: id, in: layout) else { return }
        setSplitRatio(id, to: ratio)
    }

    func ratio(of splitID: UUID) -> CGFloat {
        func find(_ node: PaneNode) -> CGFloat? {
            guard case .split(let split) = node else { return nil }
            if split.id == splitID { return split.ratio }
            return find(split.leading) ?? find(split.trailing)
        }
        return find(layout) ?? 0.5
    }

    private func insert(_ column: FileColumn, into id: UUID, at index: Int?) {
        guard var group = groups[id] else { return }
        group.tabs.insert(column, at: min(index ?? group.tabs.count, group.tabs.count))
        groups[id] = group
        activate(column)
    }

    private func detach(_ column: FileColumn, from id: UUID) {
        guard var group = groups[id], let index = group.tabs.firstIndex(where: { $0 === column }) else { return }
        group.tabs.remove(at: index)
        if group.activeID == column.id {
            group.activeID = group.tabs.isEmpty ? nil : group.tabs[min(index, group.tabs.count - 1)].id
        }
        groups[id] = group
    }

    /// Keep one remote destination available; close an emptied split without disturbing the local pane.
    private func removeIfEmpty(_ id: UUID) {
        guard id != localGroupID, groups[id]?.tabs.isEmpty == true, groups.count > 2,
              let remaining = PaneLayout.remove(id, from: layout) else { return }
        groups[id] = nil
        layout = remaining
        focusHistory.removeAll { $0 == id }
        if pickerGroupID == id { pickerGroupID = nil }
        if remoteGroupID == id {
            remoteGroupID = focusHistory.reversed().first { $0 != localGroupID && groups[$0] != nil }
                ?? groupIDs.first { $0 != localGroupID }!
        }
        if focusedGroupID == id { focusGroup(remoteGroupID) }
    }

    private func observe(_ column: FileColumn) {
        column.onDirectoryChange = { [weak self] _ in self?.save() }
        column.onStateChange = { [weak self] in
            self?.objectWillChange.send()
            self?.scheduleSave()
        }
        column.onScrollAnchorChange = { [weak self] in self?.scheduleSave() }
    }

    /// Selection and scrolling change in bursts; one write covers the burst.
    private func scheduleSave() {
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    private func makeColumn(host: String?, path: String?) -> FileColumn {
        let column = Self.makeColumn(host: host, path: path)
        observe(column)
        return column
    }

    private static func makeColumn(host: String?, path: String?) -> FileColumn {
        let fileSystem: any FileSystem = host.map { RemoteFileSystem(alias: $0) } ?? LocalFileSystem()
        let column = FileColumn(fileSystem: fileSystem)
        column.start(at: path)
        return column
    }

    private func save() {
        pendingSave?.cancel()
        pendingSave = nil
        func saved(_ column: FileColumn) -> Saved.Tab {
            Saved.Tab(host: column.fileSystem.host, path: column.savedPath,
                      selection: Array(column.selection), filter: column.filter, showHidden: column.showHidden,
                      sortKey: column.sortKey, ascending: column.ascending,
                      backStack: column.backStack, forwardStack: column.forwardStack,
                      scrollAnchor: column.savedScrollAnchor)
        }
        var state = Saved()
        state.layout = layout
        state.groups = groupIDs.compactMap { id in
            guard let group = groups[id] else { return nil }
            return Saved.SavedGroup(id: id, tabs: group.tabs.map(saved),
                                    active: group.tabs.firstIndex { $0.id == group.activeID } ?? 0)
        }
        state.isLocalBrowser = isLocalBrowser
        state.focused = focusedGroupID
        state.localGroupID = localGroupID
        state.remoteGroupID = remoteGroupID
        onChange?(state)
    }

    // MARK: Actions

    /// "Send to the other side": the selection goes to the other side's current folder.
    func send(_ entries: [FileEntry], from column: FileColumn, into directory: String? = nil, window: NSWindow?) {
        guard let destination = other(than: column) else { return }
        transfer(entries.map { FileTransfer.Item(path: $0.path, isDirectory: $0.isDirectory) },
                 from: column.fileSystem, to: destination, into: directory ?? destination.directory, window: window)
    }

    /// Files from Finder, or from another tab, dropped on `column`.
    func receive(_ items: [FileTransfer.Item], from source: any FileSystem, on column: FileColumn,
                 into directory: String? = nil, window: NSWindow?) {
        let destination = directory ?? column.directory
        let target = column.fileSystem
        Task { @MainActor in
            guard await FileTransfer.confirmDrop(items, from: source, to: target, into: destination, window: window) else { return }
            FileTransferQueue.shared.enqueue(items, from: source, to: target, into: destination, window: window)
        }
    }

    private func transfer(_ items: [FileTransfer.Item], from source: any FileSystem, to column: FileColumn,
                          into directory: String, window: NSWindow?) {
        guard !items.isEmpty, !directory.isEmpty else { return }
        FileTransferQueue.shared.enqueue(items, from: source, to: column.fileSystem,
                                         into: directory, window: window)
    }

    func rename(_ entry: FileEntry, in column: FileColumn, window: NSWindow?) {
        guard let name = FileBrowserDialogs.askRename(entry.name), name != entry.name else { return }
        let target = FileRules.join(FileRules.parent(of: entry.path), name)
        Task {
            do {
                try await column.fileSystem.rename(entry.path, to: target)
                if column.preview?.entry.path == entry.path { column.preview = nil }
                column.selection = [target]
                column.refresh()
            } catch {
                TransferToast.shared.fail(nil, FileError.notificationMessage(for: error), in: window)
            }
        }
    }

    /// Two confirmations, as in 1Panel: deleted files do not go to the Trash.
    func delete(_ entries: [FileEntry], in column: FileColumn, window: NSWindow?) {
        guard !entries.isEmpty else { return }
        for entry in entries {
            let home = column.isRemote ? nil : NSHomeDirectory()
            if let refusal = FileRules.deleteRefusal(entry.path, remote: column.isRemote, home: home) {
                TransferToast.shared.fail(nil, refusal, in: window)
                return
            }
        }
        guard FileBrowserDialogs.confirmDelete(entries, again: false),
              FileBrowserDialogs.confirmDelete(entries, again: true) else { return }
        Task {
            do {
                try await column.fileSystem.delete(entries.map(\.path))
                let toast = TransferToast.shared.begin(String(localized: "Deleting…"), in: window)
                TransferToast.shared.finish(toast, String(localized: "Deleted"))
                column.refresh()
            } catch {
                TransferToast.shared.fail(nil, FileError.notificationMessage(for: error), in: window)
            }
        }
    }

    func create(folder: Bool, in column: FileColumn, window: NSWindow?) {
        guard let name = FileBrowserDialogs.askName(folder: folder) else { return }
        let path = FileRules.join(column.directory, name)
        Task {
            do {
                if folder {
                    try await column.fileSystem.makeDirectory(path)
                } else {
                    try await column.fileSystem.createFile(path)
                }
                let toast = TransferToast.shared.begin(String(localized: "Creating…"), in: window)
                TransferToast.shared.finish(toast, String(localized: "Created"))
                column.refresh()
                column.selection = [path]
            } catch {
                TransferToast.shared.fail(nil, FileError.notificationMessage(for: error), in: window)
            }
        }
    }

    /// 文件夹进入目录；只有文本、图片和文档打开预览。
    func open(_ entry: FileEntry, in column: FileColumn, window: NSWindow?) {
        focus(column)
        if FilePreviewPolicy.kind(for: entry) != nil {
            column.showPreview(entry, window: window)
        } else if entry.isDirectory {
            column.open(entry.path)
        }
    }

    func copyPaths(_ entries: [FileEntry], in column: FileColumn) {
        let paths = entries.isEmpty ? [column.directory] : entries.map(\.path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    /// A new terminal in the selected folder, or in this column's folder, in the Terminals area.
    func openTerminal(_ entries: [FileEntry], in column: FileColumn) {
        guard let model, let windowState else { return }
        let folder = entries.count == 1 && entries[0].isDirectory ? entries[0].path : column.savedPath
        guard let folder, !folder.isEmpty else { return }
        model.openTerminal(at: folder, host: column.fileSystem.host, in: windowState)
    }
}

/// One `FileWorkspace` per window, kept while the app runs. The tabs are also saved for the next launch.
@MainActor
final class FileBrowserStore {
    static let shared = FileBrowserStore()
    static let tabsKey = "files.tabs"
    private var workspaces: [UUID: FileWorkspace] = [:]

    func existingWorkspace(for window: WindowState) -> FileWorkspace? { workspaces[window.id] }

    func workspace(for window: WindowState, model: AppModel) -> FileWorkspace {
        if let existing = workspaces[window.id] {
            return existing
        }
        let defaults = UserDefaults.standard
        if let original = defaults.data(forKey: Self.tabsKey), defaults.data(forKey: Self.tabsKey + ".beforeIndependentPage") == nil {
            defaults.set(original, forKey: Self.tabsKey + ".beforeIndependentPage")
        }
        let saved = defaults.data(forKey: Self.tabsKey)
            .flatMap { try? JSONDecoder().decode(FileWorkspace.Saved.self, from: $0) }
        let created = FileWorkspace(saved: saved, model: model, window: window)
        created.onChange = { saved in
            if let data = try? JSONEncoder().encode(saved) {
                UserDefaults.standard.set(data, forKey: Self.tabsKey)
            }
        }
        workspaces[window.id] = created
        return created
    }

    /// Something outside the Files area changed files on `host` (nil: this Mac).
    func refresh(host: String?) {
        for workspace in workspaces.values {
            for column in workspace.allTabs where column.fileSystem.host == host {
                column.refresh()
            }
        }
    }
}

/// Rows dragged out of a file column. The pasteboard carries their paths as text, which a
/// terminal types at the prompt; a drop on the other column reads the paths from here.
@MainActor
/// SwiftUI reuses the last drag's item provider without calling `onDrag` again, so the payload is
/// never cleared; a drag is ours while the drag pasteboard still holds the text it wrote.
enum FileBrowserDrag {
    struct Payload {
        var column: FileColumn
        var entries: [FileEntry]
        var text: String
    }

    static var current: Payload?

    static var active: Payload? {
        guard let current, NSPasteboard(name: .drag).string(forType: .string) == current.text else { return nil }
        return current
    }
}

/// Modal questions of the file pane, worded as in 1Panel.
@MainActor
enum FileBrowserDialogs {
    static func confirmDelete(_ entries: [FileEntry], again: Bool) -> Bool {
        let alert = FamilyAlert()
        alert.alertStyle = .critical
        let first = entries[0]
        if entries.count > 1 {
            alert.messageText = again
                ? String(format: String(localized: "Confirm again: delete these %d items?"), entries.count)
                : String(format: String(localized: "Delete these %d items?"), entries.count)
        } else if first.isDirectory {
            alert.messageText = again
                ? String(format: String(localized: "Confirm again: delete the folder “%@”?"), first.name)
                : String(format: String(localized: "Delete the folder “%@”?"), first.name)
        } else {
            alert.messageText = again
                ? String(format: String(localized: "Confirm again: delete the file “%@”?"), first.name)
                : String(format: String(localized: "Delete the file “%@”?"), first.name)
        }
        var lines = entries.prefix(6).map(\.name)
        if entries.count > 6 {
            lines.append(String(format: String(localized: "and %d more"), entries.count - 6))
        }
        let note: String
        if again {
            note = String(localized: "Confirm again: deleted items cannot be restored.")
        } else if entries.contains(where: \.isDirectory) {
            note = String(localized: "Everything inside the folders is deleted too and cannot be restored.")
        } else {
            note = String(localized: "Deleted items cannot be restored.")
        }
        alert.informativeText = (entries.count > 1 ? lines.joined(separator: "\n") + "\n\n" : "") + note
        alert.addButton(withTitle: again ? String(localized: "Confirm Delete") : String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func askRename(_ current: String) -> String? {
        let alert = FamilyAlert()
        alert.messageText = String(localized: "Rename")
        let field = FamilyNativeTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return name
    }

    static func askName(folder: Bool) -> String? {
        let alert = FamilyAlert()
        alert.messageText = folder ? String(localized: "New Folder") : String(localized: "New File")
        alert.informativeText = folder
            ? String(localized: "Folder name")
            : String(localized: "File name (created empty)")
        let field = FamilyNativeTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = folder ? String(localized: "New Folder") : String(localized: "New File.txt")
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Create"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return name
    }
}
