import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum FileBrowserTimestamp {
    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

/// A stable header keeps native tab handles alive when the selected folder changes.
struct FileColumnHeader<Endpoint: View>: View {
    @ObservedObject var workspace: FileWorkspace
    @ObservedObject var column: FileColumn
    var width: CGFloat
    var isWindowToolbar = false
    var onFilterFocusChange: (Bool) -> Void = { _ in }
    @ViewBuilder var endpoint: () -> Endpoint
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.isShellTransparent) private var isShellTransparent
    @Environment(\.workspaceTitlebarLeadingInset) private var titlebarLeadingInset
    @State private var showingFilter = false
    @FocusState private var filterFocused: Bool

    var body: some View {
        let availableTitleWidth = width - titlebarLeadingInset
        VStack(spacing: 0) {
            titleBar(width: availableTitleWidth)
            if !isWindowToolbar && availableTitleWidth < FileBrowserLayout.compactHeaderThreshold && (showingFilter || !column.filter.isEmpty) {
                filterField
                    .padding(.horizontal, Theme.Space.m)
                    .padding(.bottom, Theme.Space.xs)
            }
        }
        .onChange(of: column.id) { _, _ in
            showingFilter = false
            filterFocused = false
        }
        .onChange(of: filterFocused) { _, focused in
            column.isFilterFocused = focused
            onFilterFocusChange(focused)
        }
        .onDisappear { column.isFilterFocused = false }
    }

    private var filterField: some View {
        let fill = chrome.gradientControlFill(for: gradientStyle, isFocused: filterFocused)
            ?? (filterFocused ? chrome.sidebarBackground : chrome.elevated)
        return HStack(spacing: Theme.Space.xs) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(filterFocused ? chrome.accent : chrome.secondary)
                .accessibilityHidden(true)
            TextField(String(localized: "Filter"), text: $column.filter)
                .textFieldStyle(.plain)
                .font(.system(size: Theme.Toolbar.textSize))
                .foregroundStyle(chrome.text)
                .focused($filterFocused)
            if !column.filter.isEmpty {
                Button {
                    column.filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(chrome.secondary)
                }
                .buttonStyle(FamilyPlainButtonStyle())
                .accessibilityLabel(Text("Clear Search"))
            }
        }
        .padding(.horizontal, Theme.Space.s)
        .frame(height: Theme.Control.compactHeight)
        .background(fill, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        .inputFocusRing(filterFocused)
        .background(FilePointerObserver {
            column.isFilterFocused = true
            workspace.focus(column)
            onFilterFocusChange(true)
        })
        .accessibilityLabel(Text("Filter"))
        .accessibilityIdentifier("files.filter")
        .onExitCommand {
            column.filter = ""
            showingFilter = false
            filterFocused = false
        }
    }

    // MARK: Navigation and actions

    private func titleBar(width: CGFloat) -> some View {
        HStack(spacing: Theme.Space.s) {
            endpoint()
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if width >= FileBrowserLayout.compactHeaderThreshold {
                filterField.frame(width: FileBrowserLayout.filterWidth)
            } else {
                toolbarButton("line.3.horizontal.decrease", help: String(localized: "Filter"), enabled: true) {
                    showingFilter.toggle(); filterFocused = showingFilter
                }
                .popover(isPresented: Binding(get: { isWindowToolbar && showingFilter }, set: { showingFilter = $0 })) {
                    filterField.frame(width: 220).padding(Theme.Space.m)
                        .background { if gradientStyle != .solid { WorkspaceBackdrop(chrome: chrome, style: gradientStyle) } }
                }
            }
            FamilyMenu("Actions") {
                FileColumnActions(workspace: workspace, column: column).directoryItems
            }
            .font(Theme.Font.body)
            .tint(chrome.text)
            .foregroundStyle(chrome.text)
            .padding(.horizontal, Theme.Space.s)
            .fixedSize()
            .accessibilityLabel(Text("Actions"))
            .accessibilityIdentifier("files.actions")
        }
        .padding(.horizontal, isWindowToolbar ? Theme.Space.xs : Theme.Space.m)
        .padding(.leading, titlebarLeadingInset)
        .frame(height: isWindowToolbar ? 28 : FileBrowserLayout.tabStripHeight)
        .background(WindowDragArea())
    }

    private func toolbarButton(_ symbol: String, help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Theme.Toolbar.iconFont)
                .frame(width: FileBrowserLayout.toolbarButtonSize, height: FileBrowserLayout.toolbarButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(FlatActionStyle(chrome: chrome))
        .foregroundStyle(chrome.text)
        .opacity(enabled ? 1 : 0.3)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(Text(verbatim: help))
    }

}

/// One tab of the Files area: breadcrumbs and the file table of one folder, on this Mac
/// or on a host. Look and behavior follow 1Panel's SFTP page.
struct FileColumnView: View {
    @ObservedObject var workspace: FileWorkspace
    @ObservedObject var column: FileColumn
    var filterFocused = false
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.controlActiveState) private var controlActiveState
    @FocusState private var focused: Bool
    @State private var editingPath = false
    @State private var pathDraft = ""
    @FocusState private var pathFieldFocused: Bool
    @State private var dropTargeted = false
    @State private var dropFolder: String?
    /// Why the drag over this pane cannot drop here; shown in place of the drop hint.
    @State private var dropRefusal: String?
    @State private var hovered: String?
    @State private var pathHovered = false
    @State private var slowLocalPath: String?

    private var window: NSWindow? { NSApp.keyWindow ?? NSApp.mainWindow }

    var body: some View {
        // Read the assigned pane width, not the content's intrinsic width. Long paths must not
        // make the table believe that optional columns fit inside a narrow endpoint panel.
        GeometryReader { geometry in
            content(width: geometry.size.width)
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private func content(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            navigationBar(width: width)
            Rectangle().fill(chrome.hairline).frame(height: 0.5)
            if let error = column.error {
                Text(verbatim: error)
                    .font(Theme.Font.rowMeta)
                    .foregroundStyle(chrome.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.m)
                    .padding(.top, Theme.Space.xs)
            }
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    header(width: width)
                    rows(width: width)
                }
                .overlay(alignment: .top) {
                    if column.loading && (column.isRemote || (slowLocalPath != nil && slowLocalPath == column.loadingPath)) {
                        Rectangle().fill(chrome.accent).frame(height: 2)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text("Loading…"))
                            .accessibilityIdentifier("files.directoryLoading")
                    }
                }
                .overlay { dropHint }

            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .simultaneousGesture(TapGesture().onEnded { workspace.focus(column) })
        .task(id: column.loadingPath) {
            slowLocalPath = nil
            guard !column.isRemote, let path = column.loadingPath else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            slowLocalPath = path
        }
        .onChange(of: column.preview?.entry.path) { previous, current in
            if current == nil, previous != nil, workspace.focusedColumn === column {
                focused = true
            }
        }
    }

    private func navigationBar(width: CGFloat) -> some View {
        HStack(spacing: width < 250 ? 2 : Theme.Space.xs) {
            toolbarButton("chevron.left", help: String(localized: "Back"), enabled: !column.backStack.isEmpty) { column.back() }
            toolbarButton("chevron.right", help: String(localized: "Forward"), enabled: !column.forwardStack.isEmpty) { column.forward() }
            toolbarButton("house", help: String(localized: "Home Folder"), enabled: !column.home.isEmpty) {
                column.goHome()
            }
            .accessibilityIdentifier("files.home")
            pathField
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("files.path")
                .frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: Theme.Control.height)
                .background {
                    if !editingPath {
                        Color.clear.contentShape(Rectangle()).onTapGesture(perform: startEditing).clickableCursor()
                    }
                }
                .background(RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .fill(editingPath || pathHovered
                          ? (chrome.gradientControlFill(for: gradientStyle, isFocused: pathFieldFocused) ?? chrome.elevated)
                          : Color.clear))
                .familyFocusRing(pathFieldFocused)
                .onHover { pathHovered = $0 }

        }
        .padding(.horizontal, width < 250 ? Theme.Space.xs : Theme.Space.m)
        .frame(height: FileBrowserLayout.navigationHeight)
        .background(Color.clear)
    }

    private func toolbarButton(_ symbol: String, help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Theme.Toolbar.iconFont)
                .frame(width: FileBrowserLayout.toolbarButtonSize, height: FileBrowserLayout.toolbarButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(FlatActionStyle(chrome: chrome))
        .foregroundStyle(chrome.text)
        .opacity(enabled ? 1 : 0.3)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(Text(verbatim: help))
    }

    private var pathField: some View {
        Group {
            if editingPath {
                TextField("", text: $pathDraft)
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .accessibilityLabel(Text("Edit Path"))
                    .accessibilityIdentifier("files.path.editor")
                    .focused($pathFieldFocused)
                    .onSubmit(commitPath)
                    .onExitCommand { editingPath = false }
                    .onChange(of: pathFieldFocused) { _, isFocused in
                        if !isFocused { commitPath() }
                    }
            } else {
                breadcrumbs
                .help(column.directory)
                .familyContextMenu {
                    [FamilyMenuItem(title: String(localized: "Home Folder"), enabled: !column.home.isEmpty, action: { column.goHome() }),
                     FamilyMenuItem(title: String(localized: "Root"), action: { column.open("/") })] +
                    segments.map { segment in FamilyMenuItem(title: segment.name, action: { column.open(segment.path) }) }
                }
            }
        }
        .padding(.horizontal, Theme.Space.xs)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: FileBrowserLayout.toolbarButtonSize, alignment: .leading)
    }

    private var breadcrumbs: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        pathComponent(String(localized: "Root"), path: "/", current: column.directory == "/") {
                            column.open("/")
                        }
                        ForEach(segments, id: \.path) { segment in
                            Button(action: startEditing) {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8, weight: .medium))
                                    .foregroundStyle(chrome.secondary)
                                    .frame(width: FileBrowserLayout.pathSeparatorWidth, height: FileBrowserLayout.toolbarButtonSize)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(FamilyButtonStyle())
                            .help("Edit Path")
                            .accessibilityLabel(Text("Edit Path"))
                            .accessibilityIdentifier("files.path.separator." + segment.path)
                            pathComponent(segment.name, path: segment.path, current: segment.path == column.directory) {
                                if segment.path == column.directory { startEditing() }
                                else { column.open(segment.path) }
                            }
                        }
                        Button(action: startEditing) {
                            Color.clear
                                .frame(minWidth: 24, maxWidth: .infinity)
                                .frame(height: FileBrowserLayout.toolbarButtonSize)
                                .contentShape(Rectangle())
                        }
                        // The empty area belongs to the whole path field; it must not
                        // paint an independent hover block after the last breadcrumb.
                        .buttonStyle(FamilyPlainButtonStyle())
                        .help("Edit Path")
                        .accessibilityLabel(Text("Edit Path"))
                        .accessibilityIdentifier("files.path.edit")
                        .id("path.end")
                    }
                    .frame(minWidth: geometry.size.width, alignment: .leading)
                }
                .onChange(of: column.directory, initial: true) { _, _ in
                    DispatchQueue.main.async { proxy.scrollTo("path.end", anchor: .trailing) }
                }
            }
        }
        .frame(height: FileBrowserLayout.toolbarButtonSize)
    }

    private func pathComponent(_ name: String, path: String, current: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.xs) {
                FileFolderGlyph().fill(FileBrowserLayout.folderColor)
                    .frame(width: 14, height: 14)
                Text(verbatim: name)
                    .font(Theme.Font.body.weight(current ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 160)
            }
            .padding(.horizontal, Theme.Space.xs)
            .frame(height: FileBrowserLayout.toolbarButtonSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyButtonStyle())
        .foregroundStyle(chrome.text)
        .fixedSize(horizontal: true, vertical: false)
        .help(path)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityIdentifier("files.path.component." + path)
    }

    private var segments: [(name: String, path: String)] {
        var path = ""
        return column.directory.split(separator: "/").map { part in
            path += "/" + part
            return (String(part), path)
        }
    }

    private func startEditing() {
        pathDraft = column.directory
        editingPath = true
        DispatchQueue.main.async { pathFieldFocused = true }
    }

    private func commitPath() {
        guard editingPath else { return }
        editingPath = false
        let next = pathDraft.trimmingCharacters(in: .whitespaces)
        if !next.isEmpty { column.open(next) }
    }

    // MARK: Table

    private func header(width: CGFloat) -> some View {
        let columns = FileBrowserLayout.tableColumns(in: width)
        return HStack(spacing: Theme.Space.s) {
            sortButton(String(localized: "Name"), key: .name)
                .frame(width: columns.name, alignment: .leading)
            if let modified = columns.modified {
                sortButton(String(localized: "Modified"), key: .modified)
                    .frame(width: modified, alignment: .leading)
            }
            if columns.size {
                sortButton(String(localized: "File Size"), key: .size)
                    .frame(width: FileBrowserLayout.sizeWidth, alignment: .trailing)
            }
            if columns.kind {
                sortButton(String(localized: "Kind"), key: .kind)
                    .frame(width: FileBrowserLayout.kindWidth, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.m)
        .frame(height: FileBrowserLayout.headerHeight)
        .background(Color.clear)
        .overlay(alignment: .bottom) {
            Rectangle().fill(chrome.hairline).frame(height: 0.5)
        }
    }

    private func sortButton(_ title: String, key: FileColumn.SortKey) -> some View {
        Button {
            column.toggleSort(key)
        } label: {
            let mark = column.sortKey == key ? (column.ascending ? " ↑" : " ↓") : ""
            Text(verbatim: title + mark)
                .font(Theme.Font.rowMeta)
                .foregroundStyle(chrome.secondary)
                .lineLimit(1)
        }
        .buttonStyle(FamilyButtonStyle())
        .accessibilityIdentifier("files.sort.\(key.rawValue)")
    }

    private func rows(width: CGFloat) -> some View {
        let shown = column.shown
        let keyboardPath = workspace.focusedColumn === column ? column.focusedSelectionPath : nil
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    if !column.loading && column.error == nil && !column.directory.isEmpty && shown.isEmpty {
                        Text(verbatim: emptyText)
                            .font(Theme.Font.body)
                            .foregroundStyle(chrome.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Theme.Space.l)
                            .padding(.vertical, Theme.Space.xl)
                    }
                    ForEach(shown) { entry in
                        row(entry, width: width, isKeyboardTarget: keyboardPath == entry.path)
                            .id(entry.path)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.never)
            .scrollContentBackground(.hidden)
            .scrollPosition(id: Binding(
                get: { column.scrollAnchor },
                set: { anchor in
                    // A view being removed temporarily reports nil; the browsing position belongs
                    // to the column, not the lifetime of this ScrollView.
                    if let anchor, anchor != column.scrollAnchor { column.scrollAnchor = anchor }
                }
            ), anchor: .top)
            .onChange(of: column.selectionCursor) { _, path in
                if let path { proxy.scrollTo(path) }
            }
            .onChange(of: column.selection) { _, selection in
                guard selection.count == 1, let path = selection.first else { return }
                proxy.scrollTo(path)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            workspace.focus(column)
            focused = true
            column.clearSelection()
        }
        .focusable(interactions: .edit)
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = workspace.focusedColumn === column }
        .onChange(of: workspace.focusedColumn?.id) { _, id in
            if id != column.id {
                focused = false
            } else if !editingPath && !filterFocused && !column.isFilterFocused {
                focused = true
            }
        }
        .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
        .background(FilePointerObserver {
            if workspace.focusedColumn !== column { workspace.focus(column) }
            focused = true
        })

        .onDrop(of: [.fileURL, .plainText], delegate: FileDropDelegate(
            check: { dropCheck(into: nil) },
            targeted: { dropTargeted = $0 },
            refused: { dropRefusal = $0 },
            released: refusedRelease,
            perform: { receive($0, into: nil) }
        ))
    }

    private func row(_ entry: FileEntry, width: CGFloat, isKeyboardTarget: Bool) -> some View {
        let columns = FileBrowserLayout.tableColumns(in: width)
        let selected = column.selection.contains(entry.path)
        let dropping = dropFolder == entry.path
        let isRowSelected = selected || dropping
        let isActive = controlActiveState != .inactive
        let rowChrome = chrome.auxiliaryRowChrome(isSelected: isRowSelected, isActive: isActive)
        return HStack(spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                FileIcon(name: entry.name, directory: entry.isDirectory)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: entry.name)
                        .font(Theme.Font.body.weight(selected ? .semibold : .regular))
                        .foregroundStyle(entry.isHidden ? rowChrome.secondary : rowChrome.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: entry.mode)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(rowChrome.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: columns.name, alignment: .leading)
            if let modified = columns.modified {
                Text(verbatim: entry.modified.map(FileBrowserTimestamp.formatter.string(from:)) ?? "—")
                    .frame(width: modified, alignment: .leading)
            }
            if columns.size {
                Text(verbatim: entry.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                    .monospacedDigit()
                    .frame(width: FileBrowserLayout.sizeWidth, alignment: .trailing)
            }
            if columns.kind {
                Text(verbatim: FileColumn.kind(of: entry))
                    .frame(width: FileBrowserLayout.kindWidth, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
        .font(Theme.Font.rowMeta)
        .foregroundStyle(rowChrome.secondary)
        .lineLimit(1)
        .padding(.horizontal, Theme.Space.m)
        .frame(height: FileBrowserLayout.rowHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files.row.\(entry.path)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .defaultRowSurface(selected: isRowSelected,
                           legacyFill: isRowSelected ? chrome.auxiliarySelection(isActive: isActive) : (hovered == entry.path ? chrome.hoverFill : .clear),
                           radius: 0, isKeyboardTarget: isKeyboardTarget)
        .overlay(alignment: .bottom) {
            Rectangle().fill(chrome.hairline).frame(height: 0.5)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = entry.path } else if hovered == entry.path { hovered = nil }
        }
        .clickableCursor()
        .onTapGesture(count: 2) {
            if entry.isDirectory {
                workspace.open(entry, in: column, window: window)
            }
        }
        .simultaneousGesture(TapGesture().onEnded {
            focused = true
            let modifiers = NSEvent.modifierFlags
            column.click(entry, modifiers: modifiers)
            if modifiers.intersection([.command, .shift, .control]).isEmpty {
                previewSelection(entry)
            }
        })

        .familyContextMenu {
            workspace.focus(column)
            column.prepareContextMenu(for: entry)
            return FileColumnActions(workspace: workspace, column: column, targets: targets(for: entry)).entryItems
        }
        .onDrag { dragProvider(for: entry) }
        .onDrop(of: [.fileURL, .plainText], delegate: FileDropDelegate(
            check: { dropCheck(into: entry.isDirectory ? entry.path : nil) },
            targeted: { on in
                if on, entry.isDirectory { dropFolder = entry.path } else if dropFolder == entry.path { dropFolder = nil }
            },
            refused: { dropRefusal = $0 },
            released: refusedRelease,
            perform: { receive($0, into: entry.isDirectory ? entry.path : nil) }
        ))
    }

    private var emptyText: String {
        if !column.filter.trimmingCharacters(in: .whitespaces).isEmpty {
            return String(localized: "No matching files")
        }
        if !column.showHidden, column.hasHiddenEntries {
            return String(localized: "Hidden files are collapsed")
        }
        return String(localized: "This folder is empty")
    }

    @ViewBuilder
    private var dropHint: some View {
        if let dropRefusal {
            RoundedRectangle(cornerRadius: Theme.Radius.card)
                .fill(chrome.danger.opacity(0.1))
                .overlay {
                    Label(dropRefusal, systemImage: "nosign")
                        .font(Theme.Font.sectionTitle)
                        .foregroundStyle(chrome.danger)
                        .padding(.horizontal, Theme.Space.l)
                }
                .padding(10)
                .allowsHitTesting(false)
        } else if dropTargeted || dropFolder != nil {
            let text: String = {
                if let dropFolder {
                    return String(format: String(localized: "Drop into “%@”"), (dropFolder as NSString).lastPathComponent)
                }
                return column.isRemote ? String(localized: "Release to upload") : String(localized: "Release to copy here")
            }()
            RoundedRectangle(cornerRadius: Theme.Radius.card)
                .fill(chrome.accentFill.opacity(0.6))
                .overlay {
                    Text(verbatim: text)
                        .font(Theme.Font.sectionTitle)
                        .foregroundStyle(chrome.text)
                }
                .padding(10)
                .allowsHitTesting(false)
        }
    }

    // MARK: Menus

    /// The row's selection when the row is part of it, otherwise just the row.
    private func targets(for entry: FileEntry) -> [FileEntry] {
        column.selection.contains(entry.path) ? column.selectedEntries : [entry]
    }

    private func previewSelection(_ entry: FileEntry, after delay: Duration = .zero) {
        guard column.preview?.entry != entry || column.preview?.error != nil else { return }
        column.showPreview(entry, window: window, after: delay)
    }

    // MARK: Keyboard

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard !editingPath else { return .ignored }
        if press.characters == "\u{7f}" || press.key == .delete || press.key == .deleteForward {
            let selected = column.selectedEntries
            if !selected.isEmpty {
                workspace.delete(selected, in: column, window: window)
            } else if press.key != .deleteForward {
                column.back()
            }
            return .handled
        }
        switch press.key {
        case .upArrow, .downArrow:
            let extending = press.modifiers.contains(.shift)
            if let entry = column.moveSelection(by: press.key == .upArrow ? -1 : 1, extending: extending),
               !extending {
                previewSelection(entry, after: FileColumn.selectionPreviewDelay)
            }
            return .handled
        case .rightArrow:
            guard press.modifiers.intersection([.shift, .control, .command, .option]).isEmpty, column.selection.count == 1,
                  let entry = column.selectedEntries.first, entry.isDirectory else { return .ignored }
            column.open(entry.path)
            return .handled
        case .leftArrow:
            guard press.modifiers.intersection([.shift, .control, .command, .option]).isEmpty, !column.directory.isEmpty else { return .ignored }
            column.open(FileRules.parent(of: column.directory))
            return .handled
        case .return:
            let selected = column.selectedEntries
            guard selected.count == 1 else { return .ignored }
            workspace.open(selected[0], in: column, window: window)
            return .handled
        case .escape:
            if column.preview != nil {
                column.preview = nil
                return .handled
            }
            return .ignored
        default:
            if press.characters == "a", press.modifiers.contains(.command) {
                column.selectAll()
                return .handled
            }
            return .ignored
        }
    }

    // MARK: Drag and drop

    private func dragProvider(for entry: FileEntry) -> NSItemProvider {
        let entries = targets(for: entry)
        let text = ShellEscape.dropText(paths: entries.map(\.path))
        FileBrowserDrag.current = FileBrowserDrag.Payload(column: column, entries: entries, text: text)
        if !column.isRemote, entries.count == 1 {
            let provider = NSItemProvider(contentsOf: URL(fileURLWithPath: entry.path)) ?? NSItemProvider()
            provider.registerObject(text as NSString, visibility: .all)
            return provider
        }
        return NSItemProvider(object: text as NSString)
    }

    /// A drag starts over its own pane, so drops there are refused silently. Over another pane,
    /// rows dropped into the folder they are already in, or a folder into itself, are refused with
    /// a reason.
    private func dropCheck(into folder: String?) -> FileDropCheck {
        guard let payload = FileBrowserDrag.active else { return .allowed }
        if payload.column === column { return .refused(nil) }
        guard payload.column.fileSystem.host == column.fileSystem.host else { return .allowed }
        let sources = payload.entries.map { (path: $0.path, isDirectory: $0.isDirectory) }
        let reason = FileRules.sameSideRefusal(sources: sources, into: folder ?? column.directory)
        return reason.map { .refused($0) } ?? .allowed
    }

    /// Runs during the drag session, when the key window may be the drag image's.
    private func refusedRelease(_ reason: String) {
        TransferToast.shared.fail(nil, reason, in: NSApp.mainWindow ?? NSApp.keyWindow)
    }

    private func receive(_ providers: [NSItemProvider], into folder: String?) -> Bool {
        dropFolder = nil
        if let payload = FileBrowserDrag.active {
            guard payload.column !== column else { return false }
            workspace.receive(
                payload.entries.map { FileTransfer.Item(path: $0.path, isDirectory: $0.isDirectory) },
                from: payload.column.fileSystem, on: column, into: folder, window: window
            )
            return true
        }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                if let url = await Self.fileURL(from: provider) { urls.append(url) }
            }
            let items = urls.map { url -> FileTransfer.Item in
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                return FileTransfer.Item(path: url.path, isDirectory: isDirectory.boolValue)
            }
            workspace.receive(items, from: LocalFileSystem(), on: column, into: folder, window: window)
        }
        return true
    }

    private static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
    }
}

/// Directory actions belong to the toolbar; entry actions belong to the selected rows.
@MainActor
private struct FileColumnActions {
    var workspace: FileWorkspace
    var column: FileColumn
    var targets: [FileEntry]? = nil

    var directoryItems: [FamilyMenuItem] {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        let available = !column.directory.isEmpty && !column.loading
        return [
            FamilyMenuItem(title: String(localized: "Back to Terminals"), enabled: available, action: {
                workspace.openTerminal([], in: column)
            }),
            .separator,
            FamilyMenuItem(title: String(localized: "New Folder"), enabled: available, action: {
                workspace.focus(column)
                workspace.create(folder: true, in: column, window: window)
            }),
            FamilyMenuItem(title: String(localized: "New File"), enabled: available, action: {
                workspace.focus(column)
                workspace.create(folder: false, in: column, window: window)
            }),
            .separator,
            FamilyMenuItem(title: String(localized: "Refresh"), enabled: !column.loading, action: { column.refresh() }),
            FamilyMenuItem(title: column.showHidden ? String(localized: "Hide Hidden Files") : String(localized: "Show Hidden Files"), action: {
                column.showHidden.toggle()
            }),
            FamilyMenuItem(title: String(localized: "Select All"), enabled: !column.shown.isEmpty, action: {
                workspace.focus(column)
                column.selectAll()
            }),
        ]
    }

    var entryItems: [FamilyMenuItem] {
        let entries = targets ?? column.selectedEntries
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        let available = !column.directory.isEmpty && !column.loading
        return [
            FamilyMenuItem(title: String(localized: "Open Item"), enabled: entries.count == 1 && available, action: {
                if let entry = entries.first { workspace.open(entry, in: column, window: window) }
            }),
            FamilyMenuItem(title: String(localized: "Rename"), enabled: entries.count == 1 && available, action: {
                if let entry = entries.first { workspace.rename(entry, in: column, window: window) }
            }),
            FamilyMenuItem(title: String(localized: "Copy Path"), enabled: !entries.isEmpty, action: {
                workspace.copyPaths(entries, in: column)
            }),
            FamilyMenuItem(title: String(localized: "Delete"), enabled: !entries.isEmpty && available, destructive: true, action: {
                workspace.delete(entries, in: column, window: window)
            }),
        ]
    }
}

/// Preserve the shared folder shape while distinguishing common file types in both panes.
private struct FileIcon: View {
    let name: String
    let directory: Bool

    var body: some View {
        if directory {
            FileFolderGlyph().fill(FileBrowserLayout.folderColor)
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
        } else {
            FileTypeIcon(name: name)
        }
    }
}

/// 1Panel's folder outline, rendered as a native vector instead of an OS-dependent symbol.
private struct FileFolderGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 10, y: 4))
        path.addLine(to: CGPoint(x: 4, y: 4))
        path.addQuadCurve(to: CGPoint(x: 2, y: 6), control: CGPoint(x: 2, y: 4))
        path.addLine(to: CGPoint(x: 2, y: 18))
        path.addQuadCurve(to: CGPoint(x: 4, y: 20), control: CGPoint(x: 2, y: 20))
        path.addLine(to: CGPoint(x: 20, y: 20))
        path.addQuadCurve(to: CGPoint(x: 22, y: 18), control: CGPoint(x: 22, y: 20))
        path.addLine(to: CGPoint(x: 22, y: 8))
        path.addQuadCurve(to: CGPoint(x: 20, y: 6), control: CGPoint(x: 22, y: 6))
        path.addLine(to: CGPoint(x: 12, y: 6))
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

private enum FileDropCheck {
    case allowed
    /// Nil reason: refused without telling the user, e.g. a row dropped back into its own pane.
    case refused(String?)
}

/// A refused drop never gets `performDrop`; AppKit sends `dropExited` on release instead, before
/// the button reads as up. A button up within half a second means the user let go over a refused
/// target; dragging on to another pane keeps it down.
private struct FileDropDelegate: DropDelegate {
    var check: () -> FileDropCheck
    var targeted: (Bool) -> Void
    var refused: (String?) -> Void
    var released: (String) -> Void
    var perform: ([NSItemProvider]) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.fileURL, .plainText])
    }

    /// SwiftUI sends one more dropUpdated after performDrop, which would mark the target again.
    @MainActor private static var dropped = false

    func dropEntered(info: DropInfo) {
        Self.dropped = false
        update()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: update() ? .copy : .forbidden)
    }

    func dropExited(info: DropInfo) {
        targeted(false)
        refused(nil)
        if case .refused(let reason?) = check() {
            waitForRelease(reason, tries: 6)
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        Self.dropped = true
        clear()
        switch check() {
        case .allowed:
            return perform(info.itemProviders(for: [.fileURL, .plainText]))
        case .refused(let reason):
            if let reason { released(reason) }
            return false
        }
    }

    private func clear() {
        targeted(false)
        refused(nil)
    }

    private func waitForRelease(_ reason: String, tries: Int) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            if NSEvent.pressedMouseButtons == 0 {
                released(reason)
            } else {
                waitForRelease(reason, tries: tries - 1)
            }
        }
    }

    @discardableResult
    private func update() -> Bool {
        if Self.dropped { return false }
        switch check() {
        case .allowed:
            refused(nil)
            targeted(true)
            return true
        case .refused(let reason):
            targeted(false)
            refused(reason)
            return false
        }
    }
}

/// Observe native mouse-downs without consuming them. Scroll-view blank areas and native
/// controls do not reliably complete an enclosing SwiftUI tap gesture.
struct FilePointerObserver: NSViewRepresentable {
    var contextClicksOnly = false
    var prepare: () -> Void
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {
        view.contextClicksOnly = contextClicksOnly
        view.prepare = prepare
    }
    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: NSView {
        var contextClicksOnly = false
        var prepare: (() -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                // SwiftUI 宿主的 visibleRect 可能超出自身范围，列表不能抢走顶部输入框的焦点。
                guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.intersection(self.visibleRect).contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                if self.contextClicksOnly && event.type != .rightMouseDown && !event.modifierFlags.contains(.control) {
                    return event
                }
                self.prepare?()
                return event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
