import AppKit
import SwiftUI

struct TerminalCommandSidebarState: Codable, Equatable {
    var isExpanded = false
    var width = SheetLayout.terminalCommandSidebarWidth
    var selectedCommandID: UUID?
}

struct QuickCommandSidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    let tabID: UUID
    /// 分屏共用一列命令栏时，标题里写明命令会发给哪个终端。
    let targetTitle: String?
    @ObservedObject private var store = QuickCommandStore.shared
    @WorkspaceGradientPreference private var gradientStyle
    @ObservedObject private var execution: QuickCommandSidebarExecution
    @Environment(\.windowChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var isMotionReduced
    @State private var isKeyboardSelection = false
    @State private var copiedCommandID: UUID?
    @State private var filledCommandID: UUID?
    @State private var isSearchOpen = false
    @State private var searchQuery = ""
    @State private var collapsedCategories: Set<QuickCommandSidebarCategory> = []
    @State private var localError: String?
    @State private var measuredDetailCodeHeight: CGFloat = 20
    @FocusState private var isListFocused: Bool
    private static let listSpacing: CGFloat = 4
    private static let listInset: CGFloat = 8

    init(model: AppModel, window: WindowState, tabID: UUID, targetTitle: String? = nil) {
        self.model = model
        self.window = window
        self.tabID = tabID
        self.targetTitle = targetTitle
        execution = model.commandExecution(for: tabID)
    }

    private var context: QuickCommandContext { model.commandContext(in: window, targetTabID: tabID) }

    private var categorizedSections: [(category: QuickCommandSidebarCategory, items: [QuickCommand])] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = store.commands
            .filter { $0.matches(context) && $0.matchesSearch(query) }
            .sorted(by: QuickCommand.displayOrder)
        return QuickCommandSidebarCategory.allCases.compactMap { category in
            let items = matching.filter { $0.sidebarCategory == category }
            return items.isEmpty ? nil : (category, items)
        }
    }

    private var numberedSections: [(category: QuickCommandSidebarCategory, entries: [QuickCommandNumberedEntry])] {
        var nextNumber = 1
        return categorizedSections.map { section in
            let entries = section.items.map { item -> QuickCommandNumberedEntry in
                let entry = QuickCommandNumberedEntry(number: nextNumber, item: item)
                nextNumber += 1
                return entry
            }
            return (section.category, entries)
        }
    }

    private var visibleCommands: [QuickCommand] {
        categorizedSections.flatMap(\.items)
    }

    private var hasOwnCommands: Bool {
        store.commands.contains { $0.appearsInSidebar(for: context) }
    }

    private var allowsReordering: Bool {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var selectedCommandID: UUID? {
        get { model.commandSidebars[tabID]?.selectedCommandID }
        nonmutating set { model.commandSidebars[tabID, default: TerminalCommandSidebarState()].selectedCommandID = newValue }
    }

    var body: some View {
        GeometryReader { geometry in
            browseBody(in: geometry)
        }
        .foregroundStyle(chrome.text)
        .background(gradientStyle == .solid ? chrome.auxiliarySidebarBackground : Color.clear)
        .environment(\.workspaceGradientStyle, gradientStyle)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quickCommands.pane." + tabID.uuidString)
        .onChange(of: visibleCommands.map(\.id), initial: true) { _, ids in
            if let selectedCommandID, ids.contains(selectedCommandID) { return }
            selectedCommandID = ids.first
        }
        .onChange(of: context.sessionID) { _, _ in
            execution.error = nil
            localError = nil
        }
        .task(id: copiedCommandID) {
            guard copiedCommandID != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copiedCommandID = nil
        }
        .task(id: filledCommandID) {
            guard filledCommandID != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            filledCommandID = nil
        }
    }

    private func browseBody(in geometry: GeometryProxy) -> some View {
        let sections = numberedSections
        let allItems = visibleCommands
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            sidebarHeader
            if isSearchOpen {
                CommandTextField(
                    text: $searchQuery,
                    placeholder: String(localized: "Search commands"),
                    identifier: "quickCommands.sidebar.search",
                    symbol: "magnifyingglass",
                    onMoveSelection: moveSelection(by:)
                )
                .frame(height: Theme.Control.height)
                .padding(.horizontal, Theme.Space.m)
                .padding(.bottom, Theme.Space.s)
            }
            if let message = execution.error ?? localError ?? store.loadError {
                Text(verbatim: message)
                    .font(Theme.Font.body)
                    .foregroundStyle(chrome.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .accessibilityIdentifier("quickCommands.error." + tabID.uuidString)
            }
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !hasOwnCommands && !isSearching {
                            ownCommandsEmptyCard
                                .padding(.bottom, 10)
                        }
                        if allItems.isEmpty {
                            if isSearching {
                                Text("No matching commands")
                                    .font(Theme.Font.body).foregroundStyle(chrome.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                        } else {
                            ForEach(sections, id: \.category) { section in
                                let isCollapsed = collapsedCategories.contains(section.category) && !isSearching
                                QuickCommandSidebarCategoryHeader(
                                    title: section.category.title(for: context),
                                    path: section.category.pathLabel(for: context),
                                    tooltip: section.category.tooltip(for: context),
                                    count: section.entries.count,
                                    isCollapsed: isCollapsed,
                                    onToggle: {
                                        if !collapsedCategories.insert(section.category).inserted {
                                            collapsedCategories.remove(section.category)
                                        }
                                    }
                                )
                                .padding(.top, section.category == sections.first?.category ? 0 : 12)
                                if !isCollapsed {
                                    VStack(alignment: .leading, spacing: Self.listSpacing) {
                                        ForEach(section.entries) { entry in
                                            commandRow(entry.item, number: entry.number).id(entry.id)
                                        }
                                    }
                                    .padding(.top, 4)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Self.listInset)
                    .padding(.vertical, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: selectedCommandID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .focusable(interactions: .edit)
            .focusEffectDisabled()
            .focused($isListFocused)
            .onKeyPress(keys: [.upArrow, .downArrow, .escape], phases: [.down, .repeat], action: handleKey)

            if let item = allItems.first(where: { $0.id == selectedCommandID }) {
                let maxCodeHeight = min(180, max(48, geometry.size.height * 0.34))
                commandDetailsFooter(item, maxCodeHeight: maxCodeHeight)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !isSearchOpen { focusTerminal() }
        }
    }

    private var sidebarHeader: some View {
        HStack(spacing: Theme.Space.xs) {
            Text("Commands")
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(chrome.text)
            if let targetTitle {
                Text(verbatim: targetTitle)
                    .font(Theme.Font.paneTitle)
                    .foregroundStyle(chrome.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("quickCommands.target." + tabID.uuidString)
            }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                headerIconButton(
                    symbol: "magnifyingglass",
                    help: String(localized: "Filter Commands"),
                    accessibilityLabel: "Filter Commands",
                    isActive: isSearchOpen,
                    identifier: "quickCommands.sidebar.filter"
                ) {
                    isSearchOpen.toggle()
                    if !isSearchOpen { searchQuery = "" }
                }
                if store.loadError == nil {
                    headerIconButton(
                        symbol: "plus",
                        help: String(localized: "New command in current folder"),
                        accessibilityLabel: "New Command",
                        isActive: false,
                        identifier: "quickCommands.sidebar.new"
                    ) {
                        openNewCommandInLibrary(in: .directory)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, Theme.Space.m)
        .padding(.trailing, Theme.Space.s)
        .frame(height: ShellLayout.compactHeaderHeight)
        .background(WindowDragArea(onClick: focusTerminal).accessibilityHidden(true))
    }

    private func headerIconButton(symbol: String, help: String, accessibilityLabel: LocalizedStringKey,
                                  isActive: Bool, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Theme.Toolbar.iconFont)
                .foregroundStyle(isActive ? chrome.accent : chrome.secondary)
                .frame(width: SidebarLayout.iconButtonSize, height: SidebarLayout.iconButtonSize)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .fill(isActive ? chrome.auxiliarySelection(isActive: true) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(FlatActionStyle(chrome: chrome))
        .help(help)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityIdentifier(identifier)
    }

    private var ownCommandsEmptyCard: some View {
        let hostTitle = context.host ?? String(localized: "Current Folder")
        return VStack(alignment: .leading, spacing: 10) {
            Text(String(format: String(localized: "No commands for %@ yet"), hostTitle))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(chrome.text)
            if let directory = context.directory, !directory.isEmpty {
                let shown = context.host == nil ? LocalTerminal.displayPath(directory) : directory
                Text(verbatim: shown)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(chrome.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(directory)
            }
            if store.loadError == nil {
                Button {
                    openNewCommandInLibrary(in: .directory)
                } label: {
                    Label("New Command", systemImage: "plus")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(FamilyButtonStyle(kind: .primary))
                .accessibilityIdentifier("quickCommands.sidebar.emptyNew")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            chrome.gradientControlFill(for: gradientStyle) ?? chrome.elevated,
            in: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        )
        .padding(.top, 4)
    }

    private func openNewCommandInLibrary(in category: QuickCommandSidebarCategory) {
        localError = nil
        execution.error = nil
        let draft = category.draft(in: context)
        window.confirmDiscardCommandDraftIfNeeded {
            window.commandLibraryCollection = QuickCommandCollection.owner(of: draft)
            window.commandLibraryDraft = draft
            model.showSection(.commands, in: window)
        }
    }

    private func openEditInLibrary(_ item: QuickCommand) {
        localError = nil
        execution.error = nil
        window.confirmDiscardCommandDraftIfNeeded {
            window.commandLibraryCollection = QuickCommandCollection.owner(of: item)
            window.commandLibrarySelection = item.id
            window.commandLibraryDraft = item
            model.showSection(.commands, in: window)
        }
    }

    private func moveSelection(by delta: Int) {
        let commands = visibleCommands
        guard !commands.isEmpty else { return }
        let current = commands.firstIndex { $0.id == selectedCommandID }
        let next = current.map { min(max($0 + delta, 0), commands.count - 1) }
            ?? (delta > 0 ? 0 : commands.count - 1)
        isKeyboardSelection = true
        selectedCommandID = commands[next].id
        execution.error = nil
        localError = nil
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard model.sharedCommandSidebar(for: tabID) != nil, window.selectedTabID == tabID,
              window.section == .terminals, !window.presentation.filesVisible,
              window.quickCommandConfirmation == nil,
              press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
        switch press.key {
        case .upArrow:
            moveSelection(by: -1)
            return .handled
        case .downArrow:
            moveSelection(by: 1)
            return .handled
        case .escape:
            if isSearchOpen {
                isSearchOpen = false
                searchQuery = ""
                return .handled
            }
            window.commandToggleRevision += 1
            model.updateSharedCommandSidebar(for: tabID) { $0.isExpanded = false }
            if let sessionID = context.sessionID { SSHTerminalRegistry.focus(sessionID) }
            return .handled
        default:
            return .ignored
        }
    }

    private func focusTerminal() {
        isListFocused = false
        model.selectOnly(tabID, in: window)
    }

    private func copy(_ item: QuickCommand) {
        focusTerminal()
        CommandClipboard.copy(item.command)
        copiedCommandID = item.id
    }

    private func fill(_ item: QuickCommand) {
        isListFocused = false
        execution.error = nil
        localError = nil
        if model.fillQuickCommand(item, in: window, targetTabID: tabID) {
            filledCommandID = item.id
        }
    }

    private func executeOrFill(_ item: QuickCommand) {
        isListFocused = false
        localError = nil
        if item.scope == .all {
            fill(item)
        } else {
            model.runSidebarQuickCommand(item.id, in: window, targetTabID: tabID)
        }
    }

    private func selectCommand(_ item: QuickCommand) {
        if let sessionID = context.sessionID { SSHTerminalRegistry.selectForCommandList(sessionID) }
        model.selectOnly(tabID, in: window, focusTerminal: false)
        isKeyboardSelection = false
        selectedCommandID = item.id
        execution.error = nil
        localError = nil
        isListFocused = true
    }

    private func adoptLibraryCommand(_ item: QuickCommand) {
        let destination: QuickCommandCollection = context.host.map { .host($0) } ?? .local
        do {
            let copy = try store.copyCommand(item.id, to: destination, directory: context.directory)
            collapsedCategories.remove(copy.sidebarCategory)
            selectedCommandID = copy.id
            localError = nil
        } catch {
            localError = error.localizedDescription
        }
    }

    private func confirmDelete(_ item: QuickCommand) {
        guard let owner = MainWindowManager.shared.window(for: window) ?? NSApp.keyWindow, owner.isVisible else {
            try? store.remove(item.id)
            return
        }
        let alert = FamilyAlert()
        alert.alertStyle = .critical
        alert.messageText = String(format: String(localized: "Delete “%@”?"), item.alias)
        alert.informativeText = String(localized: "Deleted commands cannot be restored. To hide it from the terminal without deleting, disable it instead.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Disable Instead"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: owner) { response in
            switch response {
            case .alertFirstButtonReturn:
                do {
                    try store.remove(item.id)
                    localError = nil
                } catch {
                    localError = error.localizedDescription
                }
            case .alertSecondButtonReturn:
                do {
                    try store.setDisabled(true, for: item.id)
                    localError = nil
                } catch {
                    localError = error.localizedDescription
                }
            default:
                break
            }
        }
    }

    private func rowActions(_ item: QuickCommand) -> [FamilyMenuItem] {
        let hostLabel = context.host ?? String(localized: "This Mac")
        var items: [FamilyMenuItem] = []
        if item.scope == .all {
            items.append(FamilyMenuItem(title: String(localized: "Fill in Terminal"), action: { fill(item) }))
        } else {
            items.append(FamilyMenuItem(title: String(localized: "Run Command"), action: { executeOrFill(item) }))
            items.append(FamilyMenuItem(title: String(localized: "Fill in Terminal"), action: { fill(item) }))
        }
        items.append(.separator)
        items.append(FamilyMenuItem(title: String(localized: "Edit"), action: { openEditInLibrary(item) }))
        items.append(FamilyMenuItem(title: String(localized: "Copy Command Text"), action: { copy(item) }))
        items.append(FamilyMenuItem(title: String(localized: "Duplicate Command"), action: {
            var copy = item
            copy.id = UUID()
            copy.alias = item.alias + String(localized: " (Copy)")
            openEditInLibrary(copy)
        }))
        if item.scope == .all {
            items.append(FamilyMenuItem(title: String(format: String(localized: "Add to %@"), hostLabel), action: {
                adoptLibraryCommand(item)
            }))
        } else {
            items.append(FamilyMenuItem(title: String(localized: "Save to General"), action: {
                do {
                    _ = try store.copyCommand(item.id, to: .common)
                    collapsedCategories.remove(.common)
                    localError = nil
                } catch {
                    localError = error.localizedDescription
                }
            }))
        }
        items.append(.separator)
        items.append(FamilyMenuItem(title: String(localized: "Disable"), action: {
            do {
                try store.setDisabled(true, for: item.id)
                localError = nil
            } catch {
                localError = error.localizedDescription
            }
        }))
        items.append(FamilyMenuItem(title: String(localized: "Delete…"), destructive: true, action: {
            confirmDelete(item)
        }))
        return items
    }

    private func reorderCommand(sourceID: UUID, destinationID: UUID, isAfter: Bool) {
        do {
            try _ = store.move(sourceID, relativeTo: destinationID, after: isAfter)
            localError = nil
        } catch {
            localError = error.localizedDescription
        }
    }

    private func commandRow(_ item: QuickCommand, number: Int) -> some View {
        QuickCommandSidebarRow(
            item: item,
            number: number,
            isSelected: selectedCommandID == item.id,
            isKeyboardTarget: isListFocused && isKeyboardSelection && selectedCommandID == item.id,
            allowsReordering: allowsReordering,
            select: { selectCommand(item) },
            onDoubleClick: { executeOrFill(item) },
            onReorder: reorderCommand,
            actions: { rowActions(item) }
        )
    }

    private func commandDetailsFooter(_ item: QuickCommand, maxCodeHeight: CGFloat) -> some View {
        let surfaceFill: Color = gradientStyle == .solid ? chrome.hoverFill.opacity(0.35) : .clear
        let palette = QuickCommandCodePalette(
            chrome: chrome,
            gradientFill: gradientStyle == .solid ? chrome.auxiliarySidebarBackground : chrome.gradientControlFill(for: gradientStyle)
        )
        let isFilled = filledCommandID == item.id
        let isCopied = copiedCommandID == item.id
        return VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(chrome.hairline)
                .frame(height: 0.5)

            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(alignment: .center, spacing: Theme.Space.xs) {
                    Text(verbatim: item.alias)
                        .font(Theme.Font.row)
                        .fontWeight(.semibold)
                        .foregroundStyle(chrome.text)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        openEditInLibrary(item)
                    } label: {
                        HStack(spacing: Theme.Space.xs) {
                            Image(systemName: "pencil")
                                .font(Theme.Toolbar.iconFont)
                            Text("Edit")
                                .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                        }
                        .foregroundStyle(chrome.secondary)
                        .frame(height: Theme.Control.compactHeight)
                    }
                    .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.xs))
                    .help(String(localized: "Edit in Command Library"))
                    .accessibilityIdentifier("quickCommands.edit." + item.id.uuidString)
                }

                ScrollView(showsIndicators: false) {
                    Text(QuickCommandCodePalette.attributedCommand(item.command, palette: palette, fontSize: 13))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("quickCommands.code." + item.id.uuidString)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredDetailCodeHeight = $0 }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: min(max(measuredDetailCodeHeight, 20), maxCodeHeight))
                .id(item.id)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("quickCommands.preview." + tabID.uuidString)

                HStack(spacing: Theme.Space.xs) {
                    Button { fill(item) } label: {
                        HStack(spacing: Theme.Space.xs) {
                            Image(systemName: isFilled ? "checkmark" : "arrow.right.to.line")
                                .font(Theme.Toolbar.iconFont)
                                .frame(width: 14)
                                .contentTransition(.opacity)
                                .animation(isMotionReduced ? nil : Theme.Motion.glide(Theme.Motion.selection), value: isFilled)
                            ZStack(alignment: .leading) {
                                Text("Fill in Terminal").opacity(isFilled ? 0 : 1)
                                Text("Filled").opacity(isFilled ? 1 : 0)
                            }
                            .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                        }
                        .foregroundStyle(chrome.accent)
                        .frame(height: Theme.Control.compactHeight)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(isFilled ? Text("Filled") : Text("Fill in Terminal"))
                    }
                    .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
                    .help(String(localized: "Insert into terminal prompt without running"))
                    .accessibilityIdentifier("quickCommands.fill." + item.id.uuidString)

                    Button { copy(item) } label: {
                        HStack(spacing: Theme.Space.xs) {
                            Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                                .font(Theme.Toolbar.iconFont)
                                .frame(width: 14)
                                .contentTransition(.opacity)
                                .animation(isMotionReduced ? nil : Theme.Motion.glide(Theme.Motion.selection), value: isCopied)
                            ZStack(alignment: .leading) {
                                Text("Copy").opacity(isCopied ? 0 : 1)
                                Text("Copied").opacity(isCopied ? 1 : 0)
                            }
                            .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                        }
                        .foregroundStyle(isCopied ? chrome.accent : chrome.secondary)
                        .frame(height: Theme.Control.compactHeight)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(isCopied ? Text("Copied") : Text("Copy"))
                    }
                    .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
                    .help(String(localized: "Copy Command Text"))
                    .accessibilityIdentifier("quickCommands.copy." + item.id.uuidString)

                    Spacer(minLength: 0)
                }
                .padding(.leading, -Theme.Space.s)
            }
            .padding(.horizontal, Theme.Space.m)
            .padding(.top, Theme.Space.m)
            .padding(.bottom, Theme.Space.m)
            .background(surfaceFill)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("quickCommands.codeBlock." + tabID.uuidString)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quickCommands.details." + tabID.uuidString)
    }
}

private struct QuickCommandSidebarCategoryHeader: View {
    let title: String
    let path: String?
    let tooltip: String
    let count: Int
    let isCollapsed: Bool
    let onToggle: () -> Void
    @Environment(\.windowChrome) private var chrome
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(chrome.tertiary)
                        .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                        .opacity(isHovered || isCollapsed ? 1 : 0.7)
                        .frame(width: 12)
                    Text(verbatim: title)
                        .font(Theme.Font.sidebarSection)
                        .foregroundStyle(chrome.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    if let path, !path.isEmpty {
                        Text(verbatim: path)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(chrome.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(FamilyPlainButtonStyle())

            Text(verbatim: String(count))
                .font(Theme.Font.rowMeta)
                .monospacedDigit()
                .foregroundStyle(chrome.tertiary)
                .frame(minWidth: 16, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(RowHighlight(isSelected: false, fill: isHovered ? chrome.hoverFill : .clear))
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

private struct QuickCommandSidebarRow: View {
    let item: QuickCommand
    let number: Int
    let isSelected: Bool
    let isKeyboardTarget: Bool
    let allowsReordering: Bool
    let select: () -> Void
    let onDoubleClick: () -> Void
    let onReorder: (UUID, UUID, Bool) -> Void
    let actions: () -> [FamilyMenuItem]
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @FocusState private var isMenuFocused: Bool
    @State private var isHovered = false
    @State private var isMenuOpen = false

    var body: some View {
        let isActive = controlActiveState != .inactive
        let rowChrome = chrome.auxiliaryRowChrome(isSelected: isSelected, isActive: isActive)
        let selectedFill = chrome.auxiliarySelection(isActive: isActive)
            .opacity(reduceTransparency || contrast == .increased ? 1 : 0.88)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        Button(action: select) {
            HStack(alignment: .top, spacing: Theme.Space.s) {
                Text(verbatim: String(number))
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(rowChrome.tertiary)
                    .frame(width: 20, alignment: .leading)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 5) {
                        if item.needsRepair {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 12))
                                .foregroundStyle(rowChrome.warning)
                        }
                        Text(verbatim: item.alias)
                            .font(Theme.Font.row)
                            .fontWeight(isSelected ? .semibold : .medium)
                            .lineLimit(1)
                            .foregroundStyle(rowChrome.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text(verbatim: item.singleLinePreview)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(rowChrome.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.leading, Theme.Space.s)
            .padding(.trailing, 28)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyPlainButtonStyle())
        .accessibilityIdentifier("quickCommand." + item.id.uuidString)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay {
            QuickCommandDragHandle(item: item, chrome: chrome, onClick: select,
                                   onDoubleClick: onDoubleClick, onDragStart: select)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .trailing) {
            FamilyMenu(items: actions, onPresentationChange: { isMenuOpen = $0 }) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13))
                    .foregroundStyle(rowChrome.secondary)
                    .frame(width: 24, height: 24)
            }
            .accessibilityLabel(Text("Command Actions"))
            .help("Command Actions")
            .padding(.trailing, 4)
            .opacity(isHovered || isMenuOpen || isVoiceOverEnabled || isMenuFocused ? 1 : 0)
            .focused($isMenuFocused)
        }
        .overlay {
            if allowsReordering {
                QuickCommandReorderTarget(item: item, chrome: chrome, onMove: onReorder)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .help(item.alias + "\n" + item.command + "\n" + (item.scope == .all
              ? String(localized: "Double-click to fill; drag into a terminal to paste")
              : String(localized: "Double-click or drag into a terminal to run")))
        .clipShape(shape)
        .background(RowHighlight(isSelected: isSelected,
                                 fill: isSelected ? selectedFill : (isHovered ? chrome.hoverFill : .clear),
                                 shape: shape,
                                 isKeyboardTarget: isKeyboardTarget))
        .onHover { isHovered = $0 }
        .familyContextMenu(actions)
    }
}

func optionalBinding<T>(_ value: Binding<T?>) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
}

enum CommandClipboard {
    static func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
}

struct CommandListRow: View {
    let item: QuickCommand
    let action: () -> Void
    var menu: (() -> [FamilyMenuItem])? = nil
    var allowsDragging = false
    var isSelected = false
    var onDoubleClick: () -> Void = {}
    var onDragStart: () -> Void = {}
    var showsSelection = false
    var isCompact = false
    var onReorder: (UUID, UUID, Bool) -> Void = { _, _, _ in }
    var namePreview: AnyView? = nil
    var showsCommandPreview = false
    var inlineDetails: AnyView? = nil
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var hovered = false
    var body: some View {
        let isActive = controlActiveState != .inactive
        let rowChrome = chrome.auxiliaryRowChrome(isSelected: isSelected, isActive: isActive)
        VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 6) {
            Group {
                if allowsDragging {
                    commandButton(rowChrome: rowChrome).overlay {
                        QuickCommandDragHandle(item: item, chrome: chrome, onClick: action, onDoubleClick: onDoubleClick, onDragStart: onDragStart)
                            .accessibilityHidden(true)
                    }
                        .help(item.scope == .all ? "Drag to a host to copy, or to a terminal to paste text" : "Drag up or down to reorder; drag into a terminal to run")
                } else { commandButton(rowChrome: rowChrome) }
            }
            .background { if let namePreview { namePreview } }
            if let menu {
                FamilyMenu(items: menu) {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(rowChrome.secondary)
                        .frame(width: 24, height: 28)
                }
                .help("Command Actions")
            }
        }
            if let inlineDetails { inlineDetails }
        }
        .padding(.horizontal, isCompact ? 8 : 10)
        .padding(.vertical, isCompact ? 0 : 10)
        .frame(minHeight: isCompact ? SheetLayout.commandSidebarRowHeight : nil)
        .defaultRowSurface(selected: isSelected,
                           legacyFill: isSelected ? chrome.auxiliarySelection(isActive: isActive)
                               : hovered ? chrome.hoverFill : .clear)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
        .overlay {
            if allowsDragging {
                QuickCommandReorderTarget(item: item, chrome: chrome, onMove: onReorder)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onHover { hovered = $0 }
        .help(isCompact ? "" : item.alias + "\n" + item.command)
    }

    private func commandButton(rowChrome: WindowChrome) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                if showsSelection {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square").foregroundStyle(rowChrome.accent)
                }
                if item.needsRepair {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(rowChrome.warning)
                        .frame(width: isCompact ? Theme.DefaultLayout.iconWidth : nil, height: isCompact ? 18 : nil)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.alias).font(Theme.Font.row).fontWeight(isSelected ? .semibold : .regular)
                        .foregroundStyle(rowChrome.text).lineLimit(isCompact ? 2 : 1)
                        .frame(minHeight: isCompact ? Theme.DefaultLayout.commandTextHeight : nil, alignment: .topLeading)
                    if !isCompact || showsCommandPreview {
                    Text(verbatim: item.command.replacingOccurrences(of: "\n", with: " ↵ "))
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(rowChrome.secondary).lineLimit(1)
                    if !isCompact && !item.group.isEmpty { Text(verbatim: item.group).font(Theme.Font.rowMeta).foregroundStyle(rowChrome.secondary) }
                    }
                }
                Spacer(minLength: 0)
            }.contentShape(Rectangle())
        }.buttonStyle(FamilyPlainButtonStyle()).accessibilityIdentifier("quickCommand." + item.id.uuidString)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .frame(minHeight: isCompact ? SheetLayout.commandSidebarRowHeight : nil)
    }
}

struct CommandInfoRow: View {
    let title: LocalizedStringKey
    let value: String
    @Environment(\.windowChrome) private var chrome
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Theme.Font.rowMeta).foregroundStyle(chrome.secondary)
            Text(verbatim: value).font(Theme.Font.body).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CommandTextField: View {
    @Binding var text: String
    let placeholder: String
    var identifier = "quickCommands.field"
    var symbol: String?
    var font: NSFont? = nil
    var onMoveSelection: ((Int) -> Void)?
    @State private var isFocused = false
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle

    var body: some View {
        let surfaceFill = chrome.gradientControlFill(for: gradientStyle, isFocused: isFocused)
            ?? (isFocused ? chrome.sidebarBackground : chrome.elevated)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        HStack(spacing: Theme.Space.s) {
            if let symbol {
                Image(systemName: symbol)
                    .font(Theme.Toolbar.iconFont)
                    .foregroundStyle(isFocused ? chrome.accent : chrome.secondary)
                    .accessibilityHidden(true)
            }
            if symbol == "magnifyingglass" {
                NativeSearchField(
                    text: $text,
                    placeholder: placeholder,
                    identifier: identifier,
                    onMoveSelection: onMoveSelection,
                    textColor: NSColor(chrome.text),
                    backgroundColor: .clear,
                    showsNativeChrome: false,
                    font: font ?? .systemFont(ofSize: 14),
                    onFocusChange: { isFocused = $0 }
                )
            } else {
                CommandLiteralField(
                    text: $text,
                    placeholder: placeholder,
                    textColor: NSColor(chrome.text),
                    backgroundColor: .clear,
                    identifier: identifier,
                    font: font ?? .systemFont(ofSize: 14),
                    fillsProposedHeight: true,
                    onFocusChange: { isFocused = $0 }
                )
            }
            if symbol == "magnifyingglass" && !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(chrome.secondary)
                }
                .buttonStyle(FamilyPlainButtonStyle())
                .accessibilityLabel(Text("Clear Search"))
            }
        }
        .padding(.horizontal, Theme.Space.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceFill, in: shape)
        .inputFocusRing(isFocused)
    }
}

struct CommandDialog<Content: View, Actions: View>: View {
    let title: LocalizedStringKey
    let close: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.windowChrome) private var chrome
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(title).font(.system(size: 20, weight: .semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 28, height: 28) }
                    .buttonStyle(FamilyButtonStyle()).help("Close").keyboardShortcut(.cancelAction)
            }
            Divider()
            content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack { Spacer(); actions() }
        }.padding(SheetLayout.dialogInset).foregroundStyle(chrome.text)
            .background(gradientStyle == .solid ? chrome.background : Color.clear)
    }
}

struct CommandCodePreview: View {
    let text: String
    var wrapsLines = false
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.windowChrome) private var chrome
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Full Command").font(Theme.Font.rowMeta).foregroundStyle(chrome.secondary)
            ScrollView(wrapsLines ? .vertical : [.horizontal, .vertical], showsIndicators: false) {
                Text(verbatim: text).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(12)
            }.background(chrome.gradientControlFill(for: gradientStyle) ?? chrome.elevated).clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }
}
