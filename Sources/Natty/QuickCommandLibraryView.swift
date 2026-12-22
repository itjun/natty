import AppKit
import SwiftUI

struct QuickCommandLibraryView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @ObservedObject private var store = QuickCommandStore.shared
    @WorkspaceGradientPreference private var gradientStyle
    var isWorkspace = false
    let onClose: () -> Void
    @State private var query = ""
    @FocusState private var isListFocused: Bool
    @State private var splitDragStart: CGFloat?
    @State private var isDividerHovered = false
    @State private var collapsedGroups: Set<String> = []
    @State private var isBatchMode = false
    @State private var batchSelection: Set<UUID> = []
    @State private var selectionAnchorID: UUID?
    @State private var error: String?

    private var collection: QuickCommandCollection {
        get { window.commandLibraryCollection }
        nonmutating set { window.commandLibraryCollection = newValue }
    }
    private var selectedID: UUID? {
        get { window.commandLibrarySelection }
        nonmutating set { window.commandLibrarySelection = newValue }
    }
    private var editing: QuickCommand? {
        get { window.commandLibraryDraft }
        nonmutating set { window.commandLibraryDraft = newValue }
    }
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.workspaceTitlebarLeadingInset) private var titlebarLeadingInset

    private var configuredHostAliases: [String] { model.hosts.map(\.alias) }
    /// 左侧侧栏只展示有命令的主机（空主机不显示）；迁移和复制目标仍列出所有已配置主机。
    private var sidebarCollections: [QuickCommandCollection] {
        QuickCommandCollection.available(in: store.commands)
    }
    private var allTargetCollections: [QuickCommandCollection] {
        QuickCommandCollection.allCollections(in: store.commands, configuredHosts: configuredHostAliases)
    }

    private var sidebarContext: QuickCommandContext? {
        guard collection != .common else { return nil }
        let current = model.currentTerminalContext(in: window)
        if current.sessionID != nil, current.host == collection.host { return current }
        let tabIDs = Set(model.sidebarOrder(in: window))
        guard let tab = model.tabs.first(where: { tabIDs.contains($0.id) && $0.hasTerminal && $0.alias == collection.host }) else { return nil }
        return model.commandContext(in: window, targetTabID: tab.id)
    }

    private var numberedCommands: [(offset: Int, element: QuickCommand)] {
        collection.orderedCommands(in: store.commands, sidebarContext: sidebarContext)
            .enumerated().filter { $0.element.matchesSearch(query) }
    }

    private var commands: [QuickCommand] { numberedCommands.map(\.element) }
    private var selected: QuickCommand? { commands.first { $0.id == selectedID } }
    private var isCreatingNewDraft: Bool {
        guard let editing else { return false }
        return !store.commands.contains { $0.id == editing.id }
    }
    private var allowsReordering: Bool {
        !isBatchMode && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Group {
            if isWorkspace {
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(chrome.text)
                    .environment(\.workspaceGradientStyle, gradientStyle)
            } else {
                CommandDialog(title: "Manage Command Library", close: onClose) {
                    libraryContent
                } actions: { Button("Close", action: onClose).buttonStyle(FamilyButtonStyle(kind: .secondary)) }
            }
        }
        .onAppear {
            if let editing {
                collection = QuickCommandCollection.owner(of: editing)
            } else if !sidebarCollections.contains(collection) {
                collection = .common
            }
            if !commands.contains(where: { $0.id == selectedID }) { selectedID = commands.first?.id }
            consumeWindowMessage()
        }
        .onChange(of: collection) { _, _ in
            isBatchMode = false
            batchSelection.removeAll()
            selectionAnchorID = nil
            if !commands.contains(where: { $0.id == selectedID }) { selectedID = commands.first?.id }
        }
        .onChange(of: commands.map(\.id)) { _, ids in
            batchSelection = batchSelection.intersection(ids)
            if !ids.contains(where: { $0 == selectedID }) { selectedID = ids.first }
        }
        .onChange(of: sidebarCollections) { _, values in
            if editing == nil, !values.contains(collection) { collection = .common }
        }
        .onChange(of: window.commandLibraryMessage) { _, _ in
            consumeWindowMessage()
        }
        .onDisappear {
            window.commandLibrarySaveHandler = nil
        }
    }

    private func consumeWindowMessage() {
        guard let message = window.commandLibraryMessage, !message.isEmpty else { return }
        window.commandLibraryMessage = nil
        notify(message)
    }

    private func notify(_ message: String, level: AppNotificationLevel = .information,
                        actionTitle: String? = nil, expiresAfter: TimeInterval? = nil,
                        onAction: (() -> Void)? = nil) {
        guard let owner = MainWindowManager.shared.window(for: window) ?? NSApp.keyWindow else { return }
        let id = "quick-command-\(UUID().uuidString)"
        let presenter = AppNotifications.presenter(for: owner)
        presenter.store.show(
            AppNotificationItem(
                id: id,
                title: "",
                message: message,
                level: level,
                actionTitle: actionTitle,
                action: onAction.map { perform in
                    {
                        perform()
                        presenter.store.dismiss(id)
                    }
                }
            ),
            expiresAfter: expiresAfter
        )
    }

    private func didSave(_ saved: QuickCommand) {
        window.isCommandLibraryDraftDirty = false
        window.commandLibrarySaveHandler = nil
        query = ""
        collection = QuickCommandCollection.owner(of: saved)
        selectedID = saved.id
        editing = nil
        error = nil
    }

    private func startNewCommand(presetDirectory: String? = nil, forceHostWide: Bool = false) {
        window.confirmDiscardCommandDraftIfNeeded {
            isBatchMode = false
            batchSelection.removeAll()
            error = nil
            if collection == .common {
                editing = QuickCommand(scope: .all)
            } else if forceHostWide {
                editing = QuickCommand(scope: collection == .local ? .local : .host, host: collection.host, directory: nil)
            } else if let presetDirectory {
                editing = QuickCommand(scope: .directory, host: collection.host, directory: presetDirectory)
            } else {
                editing = collection.draft(in: model.currentTerminalContext(in: window))
            }
        }
    }

    private func startEditing(_ item: QuickCommand) {
        window.confirmDiscardCommandDraftIfNeeded {
            isBatchMode = false
            batchSelection.removeAll()
            error = nil
            selectedID = item.id
            editing = item
        }
    }

    private func moveSelection(by delta: Int) {
        guard !commands.isEmpty else { return }
        let current = commands.firstIndex { $0.id == selectedID }
        let next = current.map { min(max($0 + delta, 0), commands.count - 1) }
            ?? (delta > 0 ? 0 : commands.count - 1)
        let targetID = commands[next].id
        guard targetID != selectedID || editing != nil else { return }
        window.confirmDiscardCommandDraftIfNeeded {
            editing = nil
            selectedID = targetID
        }
    }

    private func select(_ item: QuickCommand, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        let isCommandClick = modifiers.contains(.command)
        let isShiftClick = modifiers.contains(.shift)
        if isShiftClick {
            window.confirmDiscardCommandDraftIfNeeded {
                editing = nil
                let anchor = selectionAnchorID ?? selectedID ?? item.id
                let visibleIDs = commands.map(\.id)
                if let start = visibleIDs.firstIndex(of: anchor), let end = visibleIDs.firstIndex(of: item.id) {
                    let range = min(start, end)...max(start, end)
                    if !isCommandClick && !isBatchMode { batchSelection.removeAll() }
                    for id in visibleIDs[range] { batchSelection.insert(id) }
                    isBatchMode = true
                    selectionAnchorID = anchor
                } else {
                    isBatchMode = true
                    batchSelection.insert(item.id)
                    selectionAnchorID = item.id
                }
                isListFocused = true
            }
            return
        }
        if isCommandClick || isBatchMode {
            if !isBatchMode {
                window.confirmDiscardCommandDraftIfNeeded {
                    editing = nil
                    isBatchMode = true
                    batchSelection.removeAll()
                    if let selectedID { batchSelection.insert(selectedID) }
                    batchSelection.insert(item.id)
                    selectionAnchorID = item.id
                    isListFocused = true
                }
            } else {
                if !batchSelection.insert(item.id).inserted { batchSelection.remove(item.id) }
                selectionAnchorID = item.id
                isListFocused = true
            }
            return
        }
        if let currentDraft = editing, currentDraft.id == item.id {
            selectedID = item.id
            selectionAnchorID = item.id
            return
        }
        if selectedID == item.id && editing == nil {
            selectionAnchorID = item.id
            isListFocused = true
            return
        }
        window.confirmDiscardCommandDraftIfNeeded {
            editing = nil
            selectedID = item.id
            selectionAnchorID = item.id
            isListFocused = true
        }
    }

    private func toggleBatchMode() {
        window.confirmDiscardCommandDraftIfNeeded {
            editing = nil
            if isBatchMode {
                isBatchMode = false
                batchSelection.removeAll()
            } else {
                isBatchMode = true
                batchSelection.removeAll()
                if let selectedID, commands.contains(where: { $0.id == selectedID }) {
                    batchSelection.insert(selectedID)
                    selectionAnchorID = selectedID
                }
            }
        }
    }

    private func selectAllVisible() {
        let visibleIDs = commands.map(\.id)
        guard !visibleIDs.isEmpty else { return }
        window.confirmDiscardCommandDraftIfNeeded {
            editing = nil
            isBatchMode = true
            if batchSelection.count == visibleIDs.count {
                batchSelection.removeAll()
            } else {
                batchSelection = Set(visibleIDs)
            }
        }
    }

    private func groupSelectionState(for entries: [QuickCommandNumberedEntry]) -> QuickCommandGroupSelectionState {
        guard isBatchMode else { return .hidden }
        let ids = entries.map(\.id)
        let selectedCount = ids.filter { batchSelection.contains($0) }.count
        if selectedCount == 0 { return .none }
        if selectedCount == ids.count { return .all }
        return .partial
    }

    private func toggleGroupSelection(for entries: [QuickCommandNumberedEntry]) {
        let ids = entries.map(\.id)
        let allSelected = ids.allSatisfy { batchSelection.contains($0) }
        if allSelected {
            for id in ids { batchSelection.remove(id) }
        } else {
            for id in ids { batchSelection.insert(id) }
        }
    }

    private func duplicate(_ item: QuickCommand) {
        window.confirmDiscardCommandDraftIfNeeded {
            do {
                var copy = item
                copy.id = UUID()
                copy.alias = item.alias + String(localized: " (Copy)")
                try store.save(copy)
                editing = nil
                collection = QuickCommandCollection.owner(of: copy)
                selectedID = copy.id
                notify(String(localized: "Duplicated command"), level: .success)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func confirmDelete(_ item: QuickCommand) {
        guard let owner = MainWindowManager.shared.window(for: window) ?? NSApp.keyWindow, owner.isVisible else {
            performDelete(item.id)
            return
        }
        let alert = FamilyAlert()
        alert.alertStyle = .critical
        alert.messageText = String(format: String(localized: "Delete “%@”?"), item.alias)
        if item.isDisabled {
            alert.informativeText = String(localized: "Deleted commands cannot be restored.")
            alert.addButton(withTitle: String(localized: "Delete"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: owner) { response in
                guard response == .alertFirstButtonReturn else { return }
                performDelete(item.id)
            }
        } else {
            alert.informativeText = String(localized: "Deleted commands cannot be restored. To hide it from the terminal without deleting, disable it instead.")
            alert.addButton(withTitle: String(localized: "Delete"))
            alert.addButton(withTitle: String(localized: "Disable Instead"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: owner) { response in
                switch response {
                case .alertFirstButtonReturn:
                    performDelete(item.id)
                case .alertSecondButtonReturn:
                    setDisabled(true, for: Set([item.id]))
                default:
                    break
                }
            }
        }
    }

    private func performDelete(_ id: UUID) {
        do {
            if editing?.id == id {
                window.isCommandLibraryDraftDirty = false
                window.commandLibrarySaveHandler = nil
                editing = nil
            }
            try store.remove(id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func confirmBatchDelete() {
        let count = batchSelection.count
        guard count > 0 else { return }
        let ids = batchSelection
        let selectedItems = commands.filter { ids.contains($0.id) }
        let hasEnabled = selectedItems.contains { !$0.isDisabled }
        let perform = {
            do {
                if let draft = editing, ids.contains(draft.id) {
                    window.isCommandLibraryDraftDirty = false
                    window.commandLibrarySaveHandler = nil
                    editing = nil
                }
                try store.removeMany(ids)
                batchSelection.removeAll()
                isBatchMode = false
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
        guard let owner = MainWindowManager.shared.window(for: window) ?? NSApp.keyWindow, owner.isVisible else {
            perform()
            return
        }
        let alert = FamilyAlert()
        alert.alertStyle = .critical
        alert.messageText = String(format: String(localized: "Delete %lld Selected Commands?"), count)
        if hasEnabled {
            alert.informativeText = String(localized: "Deleted commands cannot be restored. To hide them from the terminal without deleting, disable them instead.")
            alert.addButton(withTitle: String(localized: "Delete"))
            alert.addButton(withTitle: String(localized: "Disable Instead"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: owner) { response in
                switch response {
                case .alertFirstButtonReturn:
                    perform()
                case .alertSecondButtonReturn:
                    setDisabled(true, for: ids, exitBatch: true)
                default:
                    break
                }
            }
        } else {
            alert.informativeText = String(localized: "Deleted commands cannot be restored.")
            alert.addButton(withTitle: String(localized: "Delete"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: owner) { response in
                guard response == .alertFirstButtonReturn else { return }
                perform()
            }
        }
    }

    private func setDisabled(_ isDisabled: Bool, for ids: Set<UUID>, exitBatch: Bool = false) {
        let affected = store.commands.filter { ids.contains($0.id) && $0.isDisabled != isDisabled }
        guard !affected.isEmpty else { return }
        let affectedIDs = Set(affected.map(\.id))
        do {
            try store.setDisabled(isDisabled, for: affectedIDs)
            if exitBatch {
                batchSelection.removeAll()
                isBatchMode = false
            }
            if isDisabled {
                let message = affected.count == 1
                    ? String(format: String(localized: "Disabled “%@”"), affected[0].alias)
                    : String(format: String(localized: "Disabled %lld commands"), affected.count)
                notify(message, level: .information, actionTitle: String(localized: "Undo"), expiresAfter: 5) {
                    do {
                        try store.setDisabled(false, for: affectedIDs)
                        error = nil
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            } else {
                let message = affected.count == 1
                    ? String(format: String(localized: "Enabled “%@”"), affected[0].alias)
                    : String(format: String(localized: "Enabled %lld commands"), affected.count)
                notify(message, level: .success)
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func batchCopy(to destination: QuickCommandCollection,
                           directoryMode: QuickCommandStore.BatchCopyDirectoryMode = .hostWide,
                           switchToDestination: Bool = true) {
        let ids = commands.map(\.id).filter { batchSelection.contains($0) }
        guard !ids.isEmpty else { return }
        do {
            let copied = try store.copyCommands(ids, to: destination, directoryMode: directoryMode)
            batchSelection.removeAll()
            isBatchMode = false
            notify(String(format: String(localized: "Copied %lld commands to %@"), copied.count, destination.title), level: .success)
            if switchToDestination, let first = copied.first {
                query = ""
                collection = QuickCommandCollection.owner(of: first)
                selectedID = first.id
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private var libraryContent: some View {
        VStack(spacing: Theme.Space.m) {
            QuickCommandLibraryHeader(model: model, window: window)
            HStack(alignment: .top, spacing: 20) {
                QuickCommandLibraryNavigation(model: model, window: window).frame(width: SheetLayout.commandLibraryNavigation)
                detailContent
            }
        }
    }

    private var detailContent: some View {
        GeometryReader { geometry in
            let availableWidth = geometry.size.width
            let minimumWidth = min(SheetLayout.commandLibraryPaneMinWidth, availableWidth / 2)
            let listWidth = min(availableWidth - minimumWidth,
                max(minimumWidth, availableWidth * window.commandLibrarySplitRatio))
            HStack(spacing: 0) {
                commandList.frame(width: listWidth)
                rightPane.frame(width: max(0, availableWidth - listWidth))
            }
            .overlay(alignment: .leading) {
                PaneDividerHandle(vertical: true, onHover: { isDividerHovered = $0 }, onDragChanged: { delta in
                    guard availableWidth > 0 else { return }
                    if splitDragStart == nil { splitDragStart = listWidth }
                    let width = min(availableWidth - minimumWidth,
                        max(minimumWidth, (splitDragStart ?? listWidth) + delta))
                    window.commandLibrarySplitRatio = width / availableWidth
                }, onDragEnded: { splitDragStart = nil }, onDoubleClick: {
                    window.commandLibrarySplitRatio = 0.38
                })
                .frame(width: 8)
                .offset(x: listWidth - 4)
                .accessibilityLabel(Text("Resize Command Columns"))
                .help("Drag to resize. Double-click to reset.")
            }
            .frame(height: geometry.size.height)
            .onDisappear {
                splitDragStart = nil
                isDividerHovered = false
            }
        }
    }

    private func groupCollapseKey(_ group: QuickCommandDirectoryGroup) -> String {
        switch group.kind {
        case .common: return collection.id + ":common"
        case .hostWide: return collection.id + ":hostWide"
        case .directory(let path, _): return collection.id + ":dir:" + path
        case .disabled: return collection.id + ":disabled"
        }
    }

    private func targetDirectory(for kind: QuickCommandDirectoryGroupKind) -> String? {
        if case .directory(let path, _) = kind { return path }
        return nil
    }

    private var commandList: some View {
        let entries = numberedCommands
        let groups = QuickCommandDirectoryGroup.group(entries: entries, in: collection)
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            commandListHeader
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        if isCreatingNewDraft {
                            let isActive = controlActiveState != .inactive
                            let rowChrome = chrome.auxiliaryRowChrome(isSelected: true, isActive: isActive)
                            HStack(spacing: 8) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(rowChrome.text)
                                    .accessibilityHidden(true)
                                Text("New Command")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(rowChrome.text)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(chrome.auxiliarySelection(isActive: isActive), in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                        }
                        if entries.isEmpty && !isCreatingNewDraft {
                            let emptyMessage: String = isSearching
                                ? String(localized: "No matching commands")
                                : collection == .common
                                    ? String(localized: "No General Commands Yet")
                                    : String(format: String(localized: "No commands in %@ yet"), collection.title)
                            VStack(alignment: .leading, spacing: 12) {
                                Text(verbatim: emptyMessage)
                                    .foregroundStyle(chrome.secondary)
                                    .font(Theme.Font.body)
                                if !isSearching && store.loadError == nil {
                                    Button {
                                        startNewCommand()
                                    } label: {
                                        Label("New Command", systemImage: "plus")
                                            .font(.system(size: 13, weight: .medium))
                                    }
                                    .buttonStyle(FamilyButtonStyle(kind: .primary))
                                }
                            }
                            .padding(.horizontal, Theme.Space.m)
                            .padding(.vertical, Theme.Space.l)
                        } else {
                            ForEach(groups) { group in
                                let key = groupCollapseKey(group)
                                let isCollapsed = collapsedGroups.contains(key) && !isSearching
                                let isDisabledGroup = group.kind == .disabled
                                let folderPath = targetDirectory(for: group.kind)
                                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                    if group.showsHeader {
                                        QuickCommandDirectorySectionHeader(
                                            kind: group.kind,
                                            isLocalCollection: collection == .local,
                                            count: group.entries.count,
                                            isCollapsed: isCollapsed,
                                            selectionState: groupSelectionState(for: group.entries),
                                            onToggle: {
                                                if !collapsedGroups.insert(key).inserted {
                                                    collapsedGroups.remove(key)
                                                }
                                            },
                                            onToggleSelection: {
                                                toggleGroupSelection(for: group.entries)
                                            },
                                            onAdd: (!isDisabledGroup && store.loadError == nil) ? {
                                                startNewCommand(presetDirectory: folderPath, forceHostWide: folderPath == nil)
                                            } : nil
                                        )
                                        .padding(.top, isDisabledGroup ? 8 : 0)
                                        .background {
                                            if !isDisabledGroup {
                                                QuickCommandFolderDropTarget(
                                                    chrome: chrome,
                                                    collection: collection,
                                                    targetDirectory: folderPath
                                                ) { sourceID in
                                                    moveCommand(sourceID, toDirectory: folderPath)
                                                }
                                            }
                                        }
                                    }
                                    if !isCollapsed {
                                        ForEach(group.entries) { entry in
                                            let item = entry.item
                                            let isRowSelected = !isCreatingNewDraft && (isBatchMode ? batchSelection.contains(item.id) : selectedID == item.id)
                                            let showsDirtyDot = editing?.id == item.id && window.isCommandLibraryDraftDirty
                                            CommandLibraryRow(
                                                item: item,
                                                number: entry.number,
                                                isSelected: isRowSelected,
                                                showsDirtyDot: showsDirtyDot,
                                                showsCheckbox: isBatchMode,
                                                isChecked: batchSelection.contains(item.id),
                                                allowsReordering: allowsReordering && !isDisabledGroup,
                                                select: { modifiers in select(item, modifiers: modifiers) },
                                                onDoubleClick: { startEditing(item) },
                                                onReorder: reorderCommand,
                                                actions: { rowContextActions(for: item) }
                                            )
                                            .id(item.id)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(Theme.Space.s)
                }
                .frame(maxHeight: .infinity)
                .onChange(of: selectedID) { _, id in
                    if let id, commands.contains(where: { $0.id == id }) { proxy.scrollTo(id) }
                }
            }
            .focusable(interactions: .edit)
            .focusEffectDisabled()
            .focused($isListFocused)
            .onKeyPress(keys: [.upArrow, .downArrow, .escape], phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
                switch press.key {
                case .upArrow: moveSelection(by: -1); return .handled
                case .downArrow: moveSelection(by: 1); return .handled
                case .escape:
                    if isBatchMode {
                        isBatchMode = false
                        batchSelection.removeAll()
                        return .handled
                    }
                    return .ignored
                default: return .ignored
                }
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "aA"), phases: .down) { press in
                guard press.modifiers == .command, !commands.isEmpty else { return .ignored }
                selectAllVisible()
                return .handled
            }
        }
        .background(isWorkspace || gradientStyle != .solid ? Color.clear : chrome.readingBackground)
        .clipShape(RoundedRectangle(cornerRadius: isWorkspace ? 0 : Theme.Radius.row))
        .modifier(FloatingContentSurface())
    }

    private var commandListHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if isWorkspace {
                HStack(spacing: Theme.Space.xs) {
                    if isBatchMode {
                        Text("Batch Organize")
                            .font(Theme.Font.sectionTitle)
                            .lineLimit(1)
                            .padding(.leading, titlebarLeadingInset)
                        Spacer(minLength: Theme.Space.xs)
                        Text(String(format: String(localized: "%lld Selected"), batchSelection.count))
                            .font(Theme.Font.rowMeta)
                            .foregroundStyle(chrome.secondary)
                        Button {
                            isBatchMode = false
                            batchSelection.removeAll()
                        } label: {
                            Text("Done")
                                .font(.system(size: Theme.Toolbar.textSize, weight: .semibold))
                                .foregroundStyle(chrome.accent)
                                .frame(height: Theme.Toolbar.height)
                        }
                        .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
                    } else {
                        Text(verbatim: collection.title)
                            .font(Theme.Font.sectionTitle)
                            .lineLimit(1)
                            .padding(.leading, titlebarLeadingInset)
                        Spacer(minLength: Theme.Space.xs)
                        if store.loadError == nil {
                            Button {
                                startNewCommand()
                            } label: {
                                HStack(spacing: Theme.Space.xs) {
                                    Image(systemName: "plus")
                                        .font(Theme.Toolbar.iconFont)
                                    Text("New Command")
                                        .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                                }
                                .foregroundStyle(chrome.accent)
                                .frame(height: Theme.Toolbar.height)
                            }
                            .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
                            .keyboardShortcut("n", modifiers: .command)
                            .accessibilityIdentifier("quickCommands.library.new")
                        }
                        FamilyMenu(items: { listOverflowActions }) {
                            Image(systemName: "ellipsis")
                                .font(Theme.Toolbar.iconFont)
                                .foregroundStyle(chrome.secondary)
                                .frame(width: SidebarLayout.iconButtonSize, height: SidebarLayout.iconButtonSize)
                                .contentShape(Rectangle())
                        }
                        .help("Actions")
                        .accessibilityLabel(Text("Actions"))
                        .accessibilityIdentifier("quickCommands.library.actions")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: ShellLayout.compactHeaderHeight)
                .background(WindowDragArea())
            }
            CommandTextField(text: $query, placeholder: String(localized: "Search names, commands or folders"),
                             identifier: "quickCommands.library.search", symbol: "magnifyingglass",
                             onMoveSelection: { moveSelection(by: $0) })
                .frame(height: Theme.Control.height)
            if let message = error ?? store.loadError {
                Text(verbatim: message)
                    .foregroundStyle(chrome.danger)
                    .font(Theme.Font.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.top, isWorkspace ? 2 : Theme.Space.m)
        .padding(.bottom, Theme.Space.s)
    }

    private var listOverflowActions: [FamilyMenuItem] {
        [
            FamilyMenuItem(
                title: isBatchMode ? String(localized: "Exit Batch Organize") : String(localized: "Batch Organize"),
                enabled: !commands.isEmpty,
                action: toggleBatchMode
            ),
            .separator,
            FamilyMenuItem(title: String(localized: "Expand All Groups"), enabled: !collapsedGroups.isEmpty, action: {
                collapsedGroups.removeAll()
            }),
            FamilyMenuItem(title: String(localized: "Copy Collection Commands"), enabled: store.commands.contains(where: collection.contains), action: {
                CommandClipboard.copy(store.commands.filter(collection.contains).sorted(by: QuickCommand.displayOrder).map(\.command).joined(separator: "\n"))
                notify(String(localized: "Copied collection commands"), level: .success)
            }),
        ]
    }

    @ViewBuilder
    private var rightPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isBatchMode {
                let selectedItems = commands.filter { batchSelection.contains($0.id) }
                QuickCommandBatchTransferPane(
                    selectedItems: selectedItems,
                    sourceCollection: collection,
                    destinations: allTargetCollections,
                    onCopy: { destination, directoryMode in
                        batchCopy(to: destination, directoryMode: directoryMode, switchToDestination: true)
                    },
                    onToggleDisabled: { shouldDisable in
                        setDisabled(shouldDisable, for: batchSelection, exitBatch: true)
                    },
                    onDelete: confirmBatchDelete
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if let draft = editing {
                QuickCommandEditorView(
                    item: draft,
                    window: window,
                    collections: allTargetCollections,
                    onDirtyChange: { isDirty in
                        window.isCommandLibraryDraftDirty = isDirty
                    },
                    onSaved: didSave,
                    onCancel: {
                        window.confirmDiscardCommandDraftIfNeeded {
                            window.isCommandLibraryDraftDirty = false
                            window.commandLibrarySaveHandler = nil
                            editing = nil
                        }
                    }
                )
                .id(draft.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if let item = selected {
                QuickCommandDetailView(
                    item: item,
                    collections: allTargetCollections,
                    onEdit: { startEditing(item) },
                    onUse: { model.openCommandInTerminal(item, in: window) },
                    onCopyCommand: {
                        CommandClipboard.copy(item.command)
                        notify(String(localized: "Copied"), level: .success)
                    },
                    onDuplicate: { duplicate(item) },
                    onCopyTo: { destination in
                        model.copyLibraryCommand(item.id, to: destination, in: window, switchCollection: false)
                    },
                    onToggleDisabled: { setDisabled(!item.isDisabled, for: Set([item.id])) },
                    onDelete: { confirmDelete(item) }
                )
                .id(item.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                emptyRightPane
            }
        }
        .background(isWorkspace || gradientStyle != .solid ? Color.clear : chrome.readingBackground)
        .clipShape(RoundedRectangle(cornerRadius: isWorkspace ? 0 : Theme.Radius.row))
        .modifier(FloatingContentSurface())
    }

    private var emptyRightPane: some View {
        VStack(spacing: Theme.Space.m) {
            if isWorkspace {
                WindowDragArea()
                    .frame(height: ShellLayout.compactHeaderHeight)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            Text("Select a command to view, or create a new one.")
                .font(Theme.Font.body)
                .foregroundStyle(chrome.secondary)
            if store.loadError == nil {
                Button {
                    startNewCommand()
                } label: {
                    Label("New Command", systemImage: "plus")
                        .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                }
                .buttonStyle(FamilyButtonStyle(kind: .primary))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Space.l)
    }

    private func moveCommand(_ sourceID: UUID, toDirectory directory: String?) {
        do {
            if let updated = try store.moveToDirectory(sourceID, directory: directory, collection: collection) {
                if editing?.id == updated.id { editing = nil }
                selectedID = updated.id
                error = nil
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func rowContextActions(for item: QuickCommand) -> [FamilyMenuItem] {
        if isBatchMode && batchSelection.contains(item.id) && batchSelection.count > 1 {
            let count = batchSelection.count
            let selectedItems = commands.filter { batchSelection.contains($0.id) }
            let allDisabled = !selectedItems.isEmpty && selectedItems.allSatisfy(\.isDisabled)
            return [
                FamilyMenuItem(
                    title: String(format: String(localized: "Copy %lld Selected to"), count),
                    children: allTargetCollections.map { destination in
                        FamilyMenuItem(title: destination.title, action: { batchCopy(to: destination) })
                    }
                ),
                FamilyMenuItem(
                    title: allDisabled
                        ? String(format: String(localized: "Enable %lld Selected"), count)
                        : String(format: String(localized: "Disable %lld Selected"), count),
                    action: { setDisabled(!allDisabled, for: batchSelection, exitBatch: true) }
                ),
                .separator,
                FamilyMenuItem(
                    title: String(format: String(localized: "Delete %lld Selected"), count),
                    destructive: true,
                    action: confirmBatchDelete
                ),
            ]
        }
        return rowActions(item)
    }

    private func rowActions(_ item: QuickCommand) -> [FamilyMenuItem] {
        [
            FamilyMenuItem(title: String(localized: "Use in Terminal"), enabled: !item.isDisabled, action: {
                window.confirmDiscardCommandDraftIfNeeded {
                    editing = nil
                    model.openCommandInTerminal(item, in: window)
                }
            }),
            FamilyMenuItem(title: String(localized: "Edit"), action: { startEditing(item) }),
            .separator,
            FamilyMenuItem(title: String(localized: "Copy Command Text"), action: {
                CommandClipboard.copy(item.command)
                notify(String(localized: "Copied"), level: .success)
            }),
            FamilyMenuItem(title: String(localized: "Duplicate"), action: { duplicate(item) }),
            FamilyMenuItem(title: String(localized: "Copy to"), children: hostCopyActions(item)),
            .separator,
            FamilyMenuItem(title: item.isDisabled ? String(localized: "Enable") : String(localized: "Disable"), action: {
                setDisabled(!item.isDisabled, for: Set([item.id]))
            }),
            FamilyMenuItem(title: String(localized: "Delete…"), destructive: true, action: {
                confirmDelete(item)
            }),
        ]
    }

    private func hostCopyActions(_ item: QuickCommand) -> [FamilyMenuItem] {
        allTargetCollections.map { destination in
            FamilyMenuItem(title: destination.title, action: {
                model.copyLibraryCommand(item.id, to: destination, in: window, switchCollection: false)
            })
        }
    }

    private func reorderCommand(sourceID: UUID, destinationID: UUID, isAfter: Bool) {
        do {
            try _ = store.move(sourceID, relativeTo: destinationID, after: isAfter)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 管理页右侧：只读查看命令详情，按高频顺序展示「编辑」「在终端使用」「更多」。
private struct QuickCommandDetailView: View {
    let item: QuickCommand
    let collections: [QuickCommandCollection]
    let onEdit: () -> Void
    let onUse: () -> Void
    let onCopyCommand: () -> Void
    let onDuplicate: () -> Void
    let onCopyTo: (QuickCommandCollection) -> Void
    let onToggleDisabled: () -> Void
    let onDelete: () -> Void

    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle

    private var owner: QuickCommandCollection { QuickCommandCollection.owner(of: item) }
    private var parameters: [QuickCommandFlagParameter] { QuickCommandLexer.extractLongFlags(item.command) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topActionBar
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    Text(verbatim: item.alias)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(chrome.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("quickCommands.library.title")

                    if item.isDisabled {
                        statusBanner(
                            symbol: "eye.slash",
                            message: String(localized: "Disabled and hidden from the terminal sidebar."),
                            buttonTitle: String(localized: "Enable"),
                            identifier: "quickCommands.library.toggleDisabled",
                            action: onToggleDisabled
                        )
                    }

                    if item.needsRepair {
                        statusBanner(
                            symbol: "exclamationmark.triangle",
                            message: String(localized: "Needs binding review before it can run in the terminal."),
                            buttonTitle: String(localized: "Review & Save"),
                            identifier: "quickCommands.library.repair",
                            action: onEdit
                        )
                    }

                    QuickCommandCodeBlock(command: item.command)

                    locationSection

                    if !parameters.isEmpty {
                        QuickCommandParametersGrid(parameters: parameters)
                            .padding(.top, Theme.Space.xs)
                    }
                }
                .padding(.horizontal, Theme.Space.xl)
                .padding(.top, Theme.Space.m)
                .padding(.bottom, Theme.Space.xl)
                .frame(maxWidth: 740, alignment: .leading)
            }
        }
    }

    private var topActionBar: some View {
        HStack(spacing: Theme.Space.xs) {
            Spacer(minLength: 0)
            Button(action: onEdit) {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: "pencil")
                        .font(Theme.Toolbar.iconFont)
                    Text("Edit")
                        .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                }
                .foregroundStyle(chrome.text)
                .frame(height: Theme.Toolbar.height)
            }
            .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
            .accessibilityIdentifier("quickCommands.library.edit")

            Button(action: onUse) {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: "play")
                        .font(Theme.Toolbar.iconFont)
                    Text("Use in Terminal")
                        .font(.system(size: Theme.Toolbar.textSize, weight: .semibold))
                }
                .foregroundStyle(item.isDisabled ? chrome.tertiary : chrome.accent)
                .frame(height: Theme.Toolbar.height)
            }
            .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
            .disabled(item.isDisabled)
            .help(item.isDisabled ? String(localized: "Enable this command before using it in a terminal.") : String(localized: "Open matching terminal and select this command"))
            .accessibilityIdentifier("quickCommands.library.use")

            FamilyMenu(items: { detailOverflowActions }) {
                Image(systemName: "ellipsis")
                    .font(Theme.Toolbar.iconFont)
                    .foregroundStyle(chrome.secondary)
                    .frame(width: SidebarLayout.iconButtonSize, height: SidebarLayout.iconButtonSize)
                    .contentShape(Rectangle())
            }
            .help("More Actions")
            .accessibilityLabel(Text("More Actions"))
            .accessibilityIdentifier("quickCommands.library.detailActions")
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.top, 2)
        .frame(height: ShellLayout.compactHeaderHeight)
        .background(WindowDragArea().accessibilityHidden(true))
    }

    private var detailOverflowActions: [FamilyMenuItem] {
        [
            FamilyMenuItem(title: String(localized: "Copy Command Text"), action: onCopyCommand),
            FamilyMenuItem(title: String(localized: "Duplicate"), action: onDuplicate),
            FamilyMenuItem(title: String(localized: "Copy to"), children: collections.map { destination in
                FamilyMenuItem(title: destination.title, action: { onCopyTo(destination) })
            }),
            .separator,
            FamilyMenuItem(title: item.isDisabled ? String(localized: "Enable") : String(localized: "Disable"), action: onToggleDisabled),
            FamilyMenuItem(title: String(localized: "Delete…"), destructive: true, action: onDelete),
        ]
    }

    private func statusBanner(symbol: String, message: String, buttonTitle: String,
                              identifier: String, action: @escaping () -> Void) -> some View {
        let colors = AppNotificationLevel.warning.colors(in: chrome)
        return HStack(spacing: Theme.Space.s) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(colors.icon)
            Text(verbatim: message)
                .font(Theme.Font.body)
                .foregroundStyle(chrome.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Space.s)
            Button(buttonTitle, action: action)
                .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                .buttonStyle(FamilyButtonStyle(kind: .secondary))
                .accessibilityIdentifier(identifier)
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, Theme.Space.s)
        .background(colors.background, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    private var locationSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("Display Location")
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(chrome.text)
            VStack(alignment: .leading, spacing: 0) {
                locationRow(label: String(localized: "Host"), value: hostValue, isMonospaced: false)
                if item.scope != .all {
                    locationRow(label: String(localized: "Directory"), value: directoryValue, isMonospaced: item.directory != nil)
                }
                if item.scope == .directory {
                    locationRow(
                        label: String(localized: "Subfolders"),
                        value: item.includesSubdirectories ? String(localized: "Also Shown") : String(localized: "Not Shown"),
                        isMonospaced: false
                    )
                }
            }
        }
        .padding(.top, Theme.Space.xs)
    }

    private func locationRow(label: String, value: String, isMonospaced: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.l) {
                Text(verbatim: label)
                    .font(Theme.Font.body)
                    .foregroundStyle(chrome.secondary)
                    .frame(width: 84, alignment: .leading)
                Text(verbatim: value)
                    .font(isMonospaced ? .system(size: 13.5, design: .monospaced) : Theme.Font.body)
                    .foregroundStyle(chrome.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, Theme.Space.s)
            Divider().overlay(chrome.hairline)
        }
    }

    private var hostValue: String {
        switch owner {
        case .common: return String(localized: "General (All Hosts)")
        case .local: return String(localized: "This Mac")
        case .host(let host): return host
        }
    }

    private var directoryValue: String {
        guard let dir = item.directory, !dir.isEmpty else { return String(localized: "Any Directory") }
        return owner == .local ? LocalTerminal.displayPath(dir) : dir
    }
}

/// 管理页右侧：编辑 / 新建命令表单；顶部只有「取消」「保存」，底部用一句话说明保存后的显示范围。
private struct QuickCommandEditorView: View {
    let initialItem: QuickCommand
    @ObservedObject var window: WindowState
    let collections: [QuickCommandCollection]
    let onDirtyChange: (Bool) -> Void
    let onSaved: (QuickCommand) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var command: String
    @State private var targetCollection: QuickCommandCollection
    @State private var directoryText: String
    @State private var includesSubdirectories: Bool
    @State private var showOriginal = false
    @State private var commandFocused = false
    @State private var showsRemotePicker = false
    @State private var isSaving = false
    @State private var error: String?
    @State private var saveTask: Task<Void, Never>?
    @StateObject private var localPicker = NativeFolderPicker()

    private let isNew: Bool
    private let initialCollection: QuickCommandCollection
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle

    init(item: QuickCommand, window: WindowState, collections: [QuickCommandCollection],
         onDirtyChange: @escaping (Bool) -> Void,
         onSaved: @escaping (QuickCommand) -> Void,
         onCancel: @escaping () -> Void) {
        self.initialItem = item
        self.window = window
        self.collections = collections
        self.onDirtyChange = onDirtyChange
        self.onSaved = onSaved
        self.onCancel = onCancel
        let owner = QuickCommandCollection.owner(of: item)
        self.initialCollection = owner
        self.isNew = !QuickCommandStore.shared.commands.contains { $0.id == item.id }
        _name = State(initialValue: item.alias)
        _command = State(initialValue: item.command)
        _targetCollection = State(initialValue: owner)
        _directoryText = State(initialValue: item.directory ?? "")
        _includesSubdirectories = State(initialValue: item.includesSubdirectories)
    }

    private var trimmedDirectory: String? {
        let value = directoryText.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private var isDirty: Bool {
        if isNew {
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || targetCollection != initialCollection
                || trimmedDirectory != initialItem.directory
                || includesSubdirectories != initialItem.includesSubdirectories
        }
        return name != initialItem.alias
            || command != initialItem.command
            || targetCollection != initialCollection
            || trimmedDirectory != initialItem.directory
            || includesSubdirectories != initialItem.includesSubdirectories
    }

    private var canSave: Bool {
        !isSaving
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    formRow(label: String(localized: "Name")) {
                        CommandTextField(
                            text: $name,
                            placeholder: String(localized: "Command Name"),
                            identifier: "quickCommands.library.title",
                            font: .systemFont(ofSize: 14)
                        )
                        .frame(height: Theme.Control.height)
                    }

                    formRow(label: String(localized: "Command")) {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            commandEditorBox
                            if !isNew && command != initialItem.command {
                                Button(showOriginal ? String(localized: "Hide Original") : String(localized: "View Original")) {
                                    showOriginal.toggle()
                                }
                                .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.xs))
                                .font(.system(size: Theme.Toolbar.textSize))
                                .foregroundStyle(chrome.secondary)

                                if showOriginal {
                                    Text(verbatim: initialItem.command)
                                        .font(.system(size: 13.5, design: .monospaced))
                                        .foregroundStyle(chrome.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(Theme.Space.m)
                                        .background(
                                            chrome.gradientControlFill(for: gradientStyle) ?? chrome.elevated,
                                            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                        )
                                }
                            }
                        }
                    }

                    formRow(label: String(localized: "Host")) {
                        FamilyMenu(items: {
                            collections.map { destination in
                                FamilyMenuItem(
                                    title: hostMenuTitle(destination),
                                    checked: targetCollection == destination,
                                    action: {
                                        let hostChanged = targetCollection != destination
                                        targetCollection = destination
                                        if destination == .common || hostChanged {
                                            directoryText = ""
                                            includesSubdirectories = false
                                        }
                                    }
                                )
                            }
                        }, selection: true) {
                            HStack(spacing: Theme.Space.s) {
                                Image(systemName: hostIcon(targetCollection))
                                    .font(Theme.Toolbar.iconFont)
                                    .foregroundStyle(chrome.secondary)
                                Text(verbatim: hostMenuTitle(targetCollection))
                                    .font(Theme.Font.body)
                                    .foregroundStyle(chrome.text)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(chrome.secondary)
                            }
                            .padding(.horizontal, Theme.Space.m)
                            .frame(height: Theme.Control.height)
                            .background(
                                chrome.gradientControlFill(for: gradientStyle) ?? chrome.elevated,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            )
                        }
                        .accessibilityIdentifier("quickCommand.host")
                    }

                    if targetCollection != .common {
                        formRow(label: String(localized: "Directory")) {
                            VStack(alignment: .leading, spacing: Theme.Space.s) {
                                HStack(spacing: Theme.Space.s) {
                                    CommandTextField(
                                        text: $directoryText,
                                        placeholder: String(localized: "Any Directory (leave empty for whole host)"),
                                        identifier: "quickCommand.directory",
                                        font: .monospacedSystemFont(ofSize: 13.5, weight: .regular)
                                    )
                                    .frame(height: Theme.Control.height)

                                    Button(String(localized: "Choose…"), action: chooseDirectory)
                                        .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                                        .buttonStyle(FamilyButtonStyle(kind: .secondary))

                                    if trimmedDirectory != nil {
                                        Button(String(localized: "Clear")) {
                                            directoryText = ""
                                            includesSubdirectories = false
                                        }
                                        .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                                        .foregroundStyle(chrome.secondary)
                                        .frame(height: Theme.Toolbar.height)
                                        .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
                                    }
                                }

                                if trimmedDirectory != nil {
                                    Toggle(isOn: $includesSubdirectories) {
                                        Text("Also show in subfolders")
                                            .font(Theme.Font.body)
                                            .foregroundStyle(chrome.text)
                                    }
                                    .toggleStyle(.checkbox)
                                }
                            }
                        }
                    }

                    formRow(label: "") {
                        VStack(alignment: .leading, spacing: Theme.Space.m) {
                            Divider().overlay(chrome.hairline)
                            scopeSummaryText
                                .font(Theme.Font.body)
                                .foregroundStyle(chrome.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let error {
                                Text(verbatim: error)
                                    .font(Theme.Font.body)
                                    .foregroundStyle(chrome.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.top, Theme.Space.xs)
                    }
                }
                .padding(.horizontal, Theme.Space.xl)
                .padding(.top, Theme.Space.m)
                .padding(.bottom, Theme.Space.xl)
                .frame(maxWidth: 740, alignment: .leading)
            }
            .disabled(isSaving)
        }
        .background(NativeFolderPickerAnchor(picker: localPicker))
        .familySheet(isPresented: $showsRemotePicker, width: SheetLayout.commandFolderPicker,
                     height: SheetLayout.commandFolderPickerHeight) {
            if let host = targetCollection.host {
                QuickCommandRemoteFolderPicker(host: host, directory: trimmedDirectory, onClose: { showsRemotePicker = false }) {
                    directoryText = $0
                    showsRemotePicker = false
                }
            }
        }
        .onAppear {
            onDirtyChange(isDirty)
            updateSaveHandler()
        }
        .onDisappear {
            saveTask?.cancel()
            window.commandLibrarySaveHandler = nil
        }
        .onChange(of: isDirty) { _, dirty in
            onDirtyChange(dirty)
            updateSaveHandler()
        }
        .onChange(of: canSave) { _, _ in
            updateSaveHandler()
        }
        .onChange(of: directoryText) { _, _ in error = nil }
    }

    private var topBar: some View {
        HStack(spacing: Theme.Space.xs) {
            Text(isNew ? "New Command" : "Edit Command")
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(chrome.text)
            Spacer(minLength: Theme.Space.s)
            if isSaving {
                ProgressView().controlSize(.small)
            }
            Button(action: onCancel) {
                Text("Cancel")
                    .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                    .foregroundStyle(chrome.secondary)
                    .frame(height: Theme.Toolbar.height)
            }
            .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("quickCommand.cancel")

            Button(action: save) {
                Text("Save")
                    .font(.system(size: Theme.Toolbar.textSize, weight: .semibold))
                    .foregroundStyle(canSave ? chrome.accent : chrome.tertiary)
                    .frame(height: Theme.Toolbar.height)
            }
            .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canSave)
            .accessibilityIdentifier("quickCommand.save")
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.top, 2)
        .frame(height: ShellLayout.compactHeaderHeight)
        .background(WindowDragArea().accessibilityHidden(true))
    }

    private func formRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.l) {
            Text(verbatim: label)
                .font(Theme.Font.body)
                .foregroundStyle(chrome.secondary)
                .frame(width: 64, alignment: .leading)
                .padding(.top, label.isEmpty ? 0 : 6)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var commandEditorBox: some View {
        let visibleLines = max(4, min(command.split(separator: "\n", maxSplits: 12, omittingEmptySubsequences: false).count, 12))
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        let fill = chrome.gradientControlFill(for: gradientStyle, isFocused: commandFocused)
            ?? (commandFocused ? chrome.sidebarBackground : chrome.elevated)
        return CommandLiteralEditor(
            text: $command,
            textColor: NSColor(chrome.text),
            backgroundColor: .clear,
            identifier: "quickCommand.script",
            onFocusChange: { commandFocused = $0 }
        )
        .frame(minHeight: max(96, CGFloat(visibleLines) * 22 + 16))
        .padding(Theme.Space.xs)
        .background(fill, in: shape)
        .inputFocusRing(commandFocused, cornerRadius: Theme.Radius.control)
    }

    private var scopeSummaryText: Text {
        if targetCollection == .common {
            return Text("After saving: Shown in the terminal sidebar on all hosts and folders.")
        }
        let hostText = Text(verbatim: targetCollection.title)
            .fontWeight(.semibold)
            .foregroundColor(chrome.text)
        guard let dir = trimmedDirectory else {
            return Text("After saving: Shown in the terminal sidebar in any folder on \(hostText).")
        }
        let displayDir = targetCollection == .local ? LocalTerminal.displayPath(dir) : dir
        let dirText = Text(verbatim: displayDir)
            .fontWeight(.semibold)
            .foregroundColor(chrome.text)
        if includesSubdirectories {
            return Text("After saving: Shown in the terminal sidebar when \(hostText) is in \(dirText) or its subfolders.")
        }
        return Text("After saving: Shown in the terminal sidebar when \(hostText) is in \(dirText).")
    }

    private func hostMenuTitle(_ collection: QuickCommandCollection) -> String {
        if collection == .common { return String(localized: "General (All Hosts)") }
        return collection.title
    }

    private func hostIcon(_ collection: QuickCommandCollection) -> String {
        switch collection {
        case .common: return "globe"
        case .local: return "desktopcomputer"
        case .host: return "terminal"
        }
    }

    private func updateSaveHandler() {
        if isDirty && canSave {
            window.commandLibrarySaveHandler = {
                saveSynchronouslyIfLocal()
            }
        } else {
            window.commandLibrarySaveHandler = nil
        }
    }

    private func chooseDirectory() {
        if targetCollection == .local {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let startingDirectory = trimmedDirectory.flatMap { ExternalOpen.validatedDirectory($0) } ?? home
            localPicker.present(directory: startingDirectory, prompt: String(localized: "Choose…"),
                                allowsMultipleSelection: false) { urls in
                if let url = urls.first { directoryText = url.path }
            }
        } else {
            showsRemotePicker = true
        }
    }

    private func buildCandidate() -> QuickCommand {
        var next = initialItem
        next.alias = name
        next.command = command
        next.host = targetCollection.host
        switch targetCollection {
        case .common:
            next.scope = .all
            next.directory = nil
            next.includesSubdirectories = false
        case .local:
            next.scope = trimmedDirectory == nil ? .local : .directory
            next.directory = next.scope == .directory ? trimmedDirectory : nil
            next.includesSubdirectories = next.scope == .directory ? includesSubdirectories : false
        case .host:
            next.scope = trimmedDirectory == nil ? .host : .directory
            next.directory = next.scope == .directory ? trimmedDirectory : nil
            next.includesSubdirectories = next.scope == .directory ? includesSubdirectories : false
        }
        return next
    }

    private func saveSynchronouslyIfLocal() -> Bool {
        guard canSave else { return false }
        let candidate = buildCandidate()
        if candidate.scope == .directory, candidate.host != nil {
            save()
            return false
        }
        do {
            var next = try candidate.validated()
            if let path = next.directory {
                guard ExternalOpen.validatedDirectory(path) != nil else { throw QuickCommandError.invalidDirectory }
            }
            next.needsRepair = false
            try QuickCommandStore.shared.save(next)
            onSaved(next)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        error = nil
        var next = buildCandidate()
        saveTask = Task {
            defer { isSaving = false }
            do {
                next = try next.validated()
                if let path = next.directory {
                    next.directory = try await QuickCommandDirectory.resolve(path, host: next.host)
                }
                try Task.checkCancellation()
                next.needsRepair = false
                try QuickCommandStore.shared.save(next)
                onSaved(next)
            } catch is CancellationError {
                // 取消后不写入命令库。
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// 批量整理右侧工作台：清晰分成「复制到其他主机」和「其他操作（停用 / 删除）」。
private struct QuickCommandBatchTransferPane: View {
    enum DirectoryOption: Hashable {
        case preserveOriginal
        case hostWide
        case specific
    }

    let selectedItems: [QuickCommand]
    let sourceCollection: QuickCommandCollection
    let destinations: [QuickCommandCollection]
    let onCopy: (QuickCommandCollection, QuickCommandStore.BatchCopyDirectoryMode) -> Void
    let onToggleDisabled: (Bool) -> Void
    let onDelete: () -> Void

    @State private var selectedDestination: QuickCommandCollection?
    @State private var directoryOption: DirectoryOption = .preserveOriginal
    @State private var specificDirectory: String?
    @State private var showsRemotePicker = false
    @StateObject private var localPicker = NativeFolderPicker()
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle

    private var availableDestinations: [QuickCommandCollection] {
        destinations.filter { $0 != sourceCollection }
    }

    private var activeDestination: QuickCommandCollection? {
        if let selectedDestination, availableDestinations.contains(selectedDestination) {
            return selectedDestination
        }
        return availableDestinations.first
    }

    private var hasDirectoryItems: Bool {
        selectedItems.contains { $0.scope == .directory && $0.directory != nil }
    }

    private var sharedOriginalDirectory: String? {
        let dirs = Set(selectedItems.compactMap { $0.scope == .directory ? $0.directory : nil })
        return dirs.count == 1 ? dirs.first : nil
    }

    private var canCopy: Bool {
        guard !selectedItems.isEmpty, let dest = activeDestination else { return false }
        if dest != .common && directoryOption == .specific {
            guard let dir = specificDirectory, QuickCommand.validPath(dir) else { return false }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowDragArea()
                .frame(height: ShellLayout.compactHeaderHeight)
                .accessibilityHidden(true)

            if selectedItems.isEmpty {
                VStack(spacing: Theme.Space.s) {
                    Spacer(minLength: 0)
                    Text("Select commands from the list to copy, disable or delete.")
                        .font(Theme.Font.body)
                        .foregroundStyle(chrome.secondary)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(Theme.Space.l)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: Theme.Space.xl) {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            Text(String(format: String(localized: "%lld Commands Selected"), selectedItems.count))
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(chrome.text)
                            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                ForEach(selectedItems.prefix(8)) { item in
                                    Text(verbatim: item.alias)
                                        .font(Theme.Font.body)
                                        .foregroundStyle(chrome.text)
                                        .lineLimit(1)
                                }
                                if selectedItems.count > 8 {
                                    Text(String(format: String(localized: "and %lld more…"), selectedItems.count - 8))
                                        .font(Theme.Font.body)
                                        .foregroundStyle(chrome.secondary)
                                }
                            }
                        }

                        if let dest = activeDestination {
                            copySection(destination: dest)
                        }

                        otherActionsSection
                    }
                    .padding(.horizontal, Theme.Space.xl)
                    .padding(.top, Theme.Space.m)
                    .padding(.bottom, Theme.Space.xl)
                    .frame(maxWidth: 740, alignment: .leading)
                }
            }
        }
        .background(NativeFolderPickerAnchor(picker: localPicker))
        .familySheet(isPresented: $showsRemotePicker, width: SheetLayout.commandFolderPicker,
                     height: SheetLayout.commandFolderPickerHeight) {
            if let host = activeDestination?.host {
                QuickCommandRemoteFolderPicker(host: host, directory: specificDirectory, onClose: { showsRemotePicker = false }) {
                    specificDirectory = $0
                    showsRemotePicker = false
                }
            }
        }
        .onAppear {
            if selectedDestination == nil { selectedDestination = availableDestinations.first }
            if !hasDirectoryItems && directoryOption == .preserveOriginal { directoryOption = .hostWide }
        }
        .onChange(of: hasDirectoryItems) { _, hasDirs in
            if !hasDirs && directoryOption == .preserveOriginal { directoryOption = .hostWide }
        }
        .onChange(of: selectedDestination) { _, _ in
            specificDirectory = nil
            if directoryOption == .specific { directoryOption = hasDirectoryItems ? .preserveOriginal : .hostWide }
        }
    }

    private func copySection(destination: QuickCommandCollection) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("Copy to Another Host")
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(chrome.text)

            HStack(alignment: .center, spacing: Theme.Space.l) {
                Text("Host")
                    .font(Theme.Font.body)
                    .foregroundStyle(chrome.secondary)
                    .frame(width: 64, alignment: .leading)
                FamilyMenu(items: {
                    availableDestinations.map { dest in
                        FamilyMenuItem(
                            title: dest == .common ? String(localized: "General (All Hosts)") : dest.title,
                            checked: dest == destination,
                            action: { selectedDestination = dest }
                        )
                    }
                }, selection: true) {
                    HStack(spacing: Theme.Space.s) {
                        Image(systemName: destination == .common ? "globe" : (destination == .local ? "desktopcomputer" : "terminal"))
                            .font(Theme.Toolbar.iconFont)
                            .foregroundStyle(chrome.secondary)
                        Text(verbatim: destination == .common ? String(localized: "General (All Hosts)") : destination.title)
                            .font(Theme.Font.body)
                            .foregroundStyle(chrome.text)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(chrome.secondary)
                    }
                    .padding(.horizontal, Theme.Space.m)
                    .frame(height: Theme.Control.height)
                    .background(
                        chrome.gradientControlFill(for: gradientStyle) ?? chrome.elevated,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    )
                }
            }

            if destination != .common {
                HStack(alignment: .top, spacing: 16) {
                    Text("Directory")
                        .font(Theme.Font.body)
                        .foregroundStyle(chrome.secondary)
                        .frame(width: 64, alignment: .leading)
                        .padding(.top, 3)

                    VStack(alignment: .leading, spacing: 10) {
                        if hasDirectoryItems {
                            radioOption(.preserveOriginal) {
                                HStack(spacing: 8) {
                                    Text("Keep Original Path")
                                        .font(Theme.Font.body)
                                        .foregroundStyle(chrome.text)
                                    if let dir = sharedOriginalDirectory {
                                        Text(verbatim: destination == .local ? LocalTerminal.displayPath(dir) : dir)
                                            .font(.system(size: 13.5, design: .monospaced))
                                            .foregroundStyle(chrome.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                        }

                        radioOption(.hostWide) {
                            Text("Any Directory")
                                .font(Theme.Font.body)
                                .foregroundStyle(chrome.text)
                        }

                        HStack(spacing: 8) {
                            radioOption(.specific) {
                                Text("Choose Another Folder")
                                    .font(Theme.Font.body)
                                    .foregroundStyle(chrome.text)
                            }
                            Button(String(localized: "Choose…")) {
                                directoryOption = .specific
                                chooseTargetDirectory(for: destination)
                            }
                            .font(.system(size: 13, weight: .medium))
                            .buttonStyle(FamilyButtonStyle(kind: .secondary))
                        }

                        if directoryOption == .specific, let dir = specificDirectory {
                            Text(verbatim: destination == .local ? LocalTerminal.displayPath(dir) : dir)
                                .font(.system(size: 13.5, design: .monospaced))
                                .foregroundStyle(chrome.secondary)
                                .padding(.leading, 26)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }

            HStack(spacing: 16) {
                Color.clear.frame(width: 64, height: 1)
                Button(String(format: String(localized: "Copy %lld Commands to %@"), selectedItems.count, destination.title)) {
                    let mode: QuickCommandStore.BatchCopyDirectoryMode
                    if destination == .common {
                        mode = .hostWide
                    } else {
                        switch directoryOption {
                        case .hostWide: mode = .hostWide
                        case .preserveOriginal: mode = .preserveOriginal
                        case .specific:
                            guard let dir = specificDirectory else { return }
                            mode = .specific(dir)
                        }
                    }
                    onCopy(destination, mode)
                }
                .font(.system(size: 13, weight: .medium))
                .buttonStyle(FamilyButtonStyle(kind: .primary))
                .disabled(!canCopy)
                .accessibilityIdentifier("quickCommands.batch.confirmCopy")
            }
            .padding(.top, 4)
        }
    }

    private func radioOption<Label: View>(_ option: DirectoryOption, @ViewBuilder label: () -> Label) -> some View {
        let active = directoryOption == option
        return Button {
            directoryOption = option
        } label: {
            HStack(spacing: 8) {
                Image(systemName: active ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(active ? chrome.accent : chrome.secondary)
                label()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyPlainButtonStyle())
    }

    private var otherActionsSection: some View {
        let allDisabled = !selectedItems.isEmpty && selectedItems.allSatisfy(\.isDisabled)
        return VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("Other Actions")
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(chrome.text)
            HStack(spacing: Theme.Space.s) {
                Button {
                    onToggleDisabled(!allDisabled)
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        Image(systemName: allDisabled ? "eye" : "eye.slash")
                            .font(Theme.Toolbar.iconFont)
                        Text(allDisabled
                             ? String(format: String(localized: "Enable %lld Commands"), selectedItems.count)
                             : String(format: String(localized: "Disable %lld Commands"), selectedItems.count))
                            .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                    }
                }
                .buttonStyle(FamilyButtonStyle(kind: .secondary))
                .accessibilityIdentifier("quickCommands.batch.toggleDisabled")

                Button(action: onDelete) {
                    Text(String(format: String(localized: "Delete %lld Commands…"), selectedItems.count))
                        .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                        .foregroundStyle(chrome.danger)
                }
                .buttonStyle(FamilyButtonStyle(kind: .secondary))
            }
        }
    }

    private func chooseTargetDirectory(for destination: QuickCommandCollection) {
        if destination == .local {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let starting = specificDirectory.flatMap { ExternalOpen.validatedDirectory($0) } ?? home
            localPicker.present(directory: starting, prompt: String(localized: "Choose…"),
                                allowsMultipleSelection: false) { urls in
                if let url = urls.first { specificDirectory = url.path }
            }
        } else {
            showsRemotePicker = true
        }
    }
}

private struct CommandLibraryRow: View {
    let item: QuickCommand
    let number: Int
    let isSelected: Bool
    var showsDirtyDot = false
    var showsCheckbox = false
    var isChecked = false
    let allowsReordering: Bool
    let select: (NSEvent.ModifierFlags) -> Void
    let onDoubleClick: () -> Void
    let onReorder: (UUID, UUID, Bool) -> Void
    let actions: () -> [FamilyMenuItem]
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled
    @FocusState private var isMenuFocused: Bool
    @State private var isHovered = false
    @State private var isMenuOpen = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        let isActive = controlActiveState != .inactive
        let rowChrome = chrome.auxiliaryRowChrome(isSelected: isSelected, isActive: isActive)
        let titleColor = item.isDisabled ? rowChrome.secondary : rowChrome.text
        let previewColor = item.isDisabled ? rowChrome.tertiary : rowChrome.secondary
        return Button(action: { select(NSEvent.modifierFlags) }) {
            HStack(alignment: .top, spacing: 8) {
                if showsCheckbox {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 16))
                        .foregroundStyle(isChecked ? chrome.accent : rowChrome.secondary)
                        .padding(.top, 2)
                }
                Text(verbatim: String(number))
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(rowChrome.tertiary)
                    .frame(width: 20, alignment: .leading)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 6) {
                        if item.needsRepair {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 12))
                                .foregroundStyle(rowChrome.warning)
                        }
                        Text(verbatim: item.alias)
                            .font(Theme.Font.row)
                            .fontWeight(item.isDisabled ? .regular : .medium)
                            .foregroundStyle(titleColor)
                            .lineLimit(1)
                        if showsDirtyDot {
                            Circle()
                                .fill(chrome.accent)
                                .frame(width: 7, height: 7)
                                .help(String(localized: "Unsaved changes"))
                        }
                    }
                    Text(verbatim: item.singleLinePreview)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(previewColor)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, Theme.Space.m)
            .padding(.trailing, showsCheckbox ? Theme.Space.m : 30)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyPlainButtonStyle())
        .accessibilityIdentifier("quickCommand." + item.id.uuidString)
        .accessibilityLabel(Text(verbatim: "\(number)-\(item.alias)"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay {
            if !showsCheckbox {
                QuickCommandDragHandle(item: item, chrome: chrome,
                                       onClick: { select([]) },
                                       onClickWithModifiers: select,
                                       onDoubleClick: onDoubleClick,
                                       onDragStart: { select([]) })
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .trailing) {
            if !showsCheckbox {
                FamilyMenu(items: actions, onPresentationChange: { isMenuOpen = $0 }) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13))
                        .foregroundStyle(rowChrome.secondary)
                        .frame(width: 26, height: 26)
                }
                .accessibilityLabel(Text("Command Actions"))
                .help("Command Actions")
                .padding(.trailing, Theme.Space.xs)
                .opacity(isHovered || isMenuOpen || isVoiceOverEnabled || isMenuFocused ? 1 : 0)
                .focused($isMenuFocused)
            }
        }
        .overlay {
            if allowsReordering {
                QuickCommandReorderTarget(item: item, chrome: chrome, onMove: onReorder)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background(RowHighlight(isSelected: isSelected, fill: rowFill(isActive: isActive), shape: shape))
        .onHover { isHovered = $0 }
        .familyContextMenu(actions)
        .help(item.alias + "\n" + item.command)
    }

    private func rowFill(isActive: Bool) -> Color {
        if isSelected { return chrome.auxiliarySelection(isActive: isActive) }
        if isHovered { return chrome.hoverFill }
        return Color.clear
    }
}

/// 分类标记和操作共用窗口通栏；管理弹窗仍可复用同一组控件。
struct QuickCommandLibraryHeader: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    var showsTitle = true
    var showsPlusButton = false
    @ObservedObject private var store = QuickCommandStore.shared
    @Environment(\.windowChrome) private var chrome
    private var collection: QuickCommandCollection { window.commandLibraryCollection }

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            if showsTitle { Text(verbatim: collection.title).font(.headline).lineLimit(1) }
            if showsTitle { Spacer(minLength: 0) }
            if showsPlusButton, store.loadError == nil {
                SidebarIconButton(
                    symbol: "plus",
                    help: String(localized: "New Command"),
                    accessibilityLabel: "New Command",
                    hoverFill: chrome.elevated,
                    action: startNewCommand
                )
                .accessibilityIdentifier("quickCommands.library.new")
            }
            FamilyMenu("Actions", items: { libraryActions })
                .font(Theme.Font.body).foregroundStyle(chrome.text)
                .padding(.horizontal, Theme.Space.xs)
                .fixedSize()
                .accessibilityLabel(Text("Actions"))
                .accessibilityIdentifier("quickCommands.library.actions")
        }
    }

    private func startNewCommand() {
        window.confirmDiscardCommandDraftIfNeeded {
            window.commandLibraryDraft = collection.draft(in: model.currentTerminalContext(in: window))
        }
    }

    private var libraryActions: [FamilyMenuItem] {
        [FamilyMenuItem(title: String(localized: "New Command"), enabled: store.loadError == nil,
                        action: startNewCommand),
         FamilyMenuItem(title: String(localized: "Copy Collection Commands"), enabled: store.commands.contains(where: collection.contains), action: {
             CommandClipboard.copy(store.commands.filter(collection.contains).sorted(by: QuickCommand.displayOrder).map(\.command).joined(separator: "\n"))
         })]
    }
}

/// 指令管理的分类属于主侧栏：展示通用、本机及有命令的 SSH 主机，支持跨主机拖放复制。
struct QuickCommandLibraryNavigation: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @ObservedObject private var store = QuickCommandStore.shared
    @Environment(\.windowChrome) private var chrome
    private var collections: [QuickCommandCollection] {
        var list = QuickCommandCollection.available(in: store.commands)
        if !list.contains(window.commandLibraryCollection) {
            list.append(window.commandLibraryCollection)
        }
        return list
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Categories").font(Theme.Font.sidebarCategory).foregroundStyle(chrome.secondary)
                    .padding(.horizontal, SidebarLayout.contentInset)
                    .frame(height: SidebarLayout.sectionHeaderHeight)
                ForEach(collections.filter { $0.host == nil }) { row($0) }
                if collections.contains(where: { $0.host != nil }) {
                    Text("SSH Hosts").font(Theme.Font.sidebarCategory).foregroundStyle(chrome.secondary)
                        .padding(.horizontal, SidebarLayout.contentInset)
                        .frame(height: SidebarLayout.sectionHeaderHeight)
                        .padding(.top, SidebarLayout.sectionGap)
                    ForEach(collections.filter { $0.host != nil }) { row($0) }
                }
            }.padding(.horizontal, SidebarLayout.rowInset).padding(.top, Theme.Space.s)
        }
    }

    private func row(_ value: QuickCommandCollection) -> some View {
        QuickCommandCollectionRow(
            title: value.title,
            symbol: value == .common ? "globe" : (value == .local ? "desktopcomputer" : "terminal"),
            count: store.commands.filter { value.contains($0) }.count,
            isSelected: window.commandLibraryCollection == value
        ) {
            guard window.commandLibraryCollection != value || window.commandLibraryDraft != nil else { return }
            window.confirmDiscardCommandDraftIfNeeded {
                window.commandLibraryDraft = nil
                window.commandLibraryMessage = nil
                window.commandLibraryCollection = value
            }
        }
        .accessibilityIdentifier("quickCommands.library.collection." + value.id)
        .background {
            QuickCommandCopyTarget(chrome: chrome, acceptsAnyCommand: true, destinationCollection: value) {
                model.copyLibraryCommand($0, to: value, in: window, switchCollection: false)
            }
        }
    }
}

private struct QuickCommandCollectionRow: View {
    let title: String
    let symbol: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var isHovered = false

    var body: some View {
        let isActive = controlActiveState != .inactive
        let rowChrome = chrome.sessionRowChrome(isSelected: isSelected, isActive: isActive)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? rowChrome.text : rowChrome.secondary)
                    .frame(width: 18)
                Text(verbatim: title).lineLimit(2)
                    .fontWeight(isSelected ? .semibold : .regular)
                Spacer(minLength: 0)
                Text(verbatim: String(count))
                    .font(.system(size: 13))
                    .foregroundStyle(count == 0 ? rowChrome.tertiary : rowChrome.secondary)
                    .monospacedDigit()
            }
            .font(Theme.Font.row).foregroundStyle(rowChrome.text)
            .padding(.horizontal, SidebarLayout.contentInset).padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RowHighlight(isSelected: isSelected, fill: isSelected ? chrome.sessionSelection(isActive: isActive)
                             : (isHovered ? chrome.hoverFill : Color.clear))
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
        }
        .buttonStyle(FamilyPlainButtonStyle())
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
