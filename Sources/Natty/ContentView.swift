import AppKit
import QuartzCore
import SwiftUI

struct RootView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @ObservedObject private var appearanceDriver = AppearanceDriver.shared
    @ObservedObject private var themePreferences = TerminalThemePreferences.shared
    @WorkspaceGradientPreference private var gradientStyle
    @AppStorage(AppShortcuts.revisionKey) private var shortcutsRevision = 0
    @AppStorage(TerminalAppearance.storageKey) private var appearanceRaw = TerminalAppearance.system.rawValue
    @AppStorage(SidebarLayout.widthKey) private var sidebarWidth: Double = SidebarLayout.defaultWidth
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorSchemeContrast) private var contrast
    @StateObject private var dropRelay = CanvasDropRelay()
    @StateObject private var pinnedLocationDrag = PinnedLocationDragArea()
    @State private var renamingPanelID: UUID?
    @State private var panelNameDraft = ""
    @FocusState private var panelNameFocused: Bool
    @State private var renamingWorkspaceID: UUID?
    @State private var workspaceNameDraft = ""
    @State private var skipWorkspaceRenameCommit = false
    @State private var hoveredTabID: UUID?
    @Environment(\.accessibilityReduceMotion) private var isMotionReduced
    @State private var completedSidebarToggle: Int?
    @State private var availableWidth: CGFloat = 0
    @State private var availableHeight = MainWindowFrame.minimumSize.height
    @State private var requestedSearchHeight = SheetLayout.sessionBodyHeight
    private var searchHeight: CGFloat { min(requestedSearchHeight, availableHeight - 48) }
    @FocusState private var workspaceNameFocused: Bool

    /// 本机与远程共用强调色，切换连接不会改变外壳。
    private var chrome: WindowChrome {
        WindowChrome.workspace(isDark: appearanceDriver.isDark)
    }

    // 导航、会话选中态与终端共用当前主题，包括冷暖变化。
    private var sidebarChrome: WindowChrome {
        chrome
    }

    private var sidebarHoverFill: Color {
        sidebarChrome.hoverFill
    }

    var body: some View {
        let _ = shortcutsRevision
        let _ = themePreferences.revision
        let isGradientVisible = gradientStyle != .solid
        GeometryReader { geometry in
            let collapsed = sidebarIsCollapsed(totalWidth: geometry.size.width)
            let toggle = window.sidebarToggleRevision
            let animating = !isMotionReduced && completedSidebarToggle != nil && completedSidebarToggle != toggle
            let isHidden = collapsed && !animating
            let shownSidebarWidth = sidebarDisplayWidth(totalWidth: geometry.size.width)
            VStack(spacing: 0) {
                NativeSidebarSplit(
                    collapsed: isHidden, isDividerHidden: true,
                    dividerWidth: 0,
                    usesSystemSidebarMaterial: false,
                    toolbarIdentifier: "workspace.navigationSplit",
                    extendsSidebarIntoTitlebar: true, width: shownSidebarWidth,
                    minimumWidth: SidebarLayout.minWidth, maximumWidth: SidebarLayout.maxWidth,
                    defaultWidth: SidebarLayout.defaultWidth,
                    onWidthChange: {
                        // A temporary narrow-window fit must not replace the user's saved width.
                        if shownSidebarWidth >= CGFloat(sidebarWidth) { sidebarWidth = Double($0) }
                    }
                ) {
                    VStack(spacing: 0) {
                        WindowDragArea()
                            .frame(height: ShellLayout.compactHeaderHeight)
                            .accessibilityHidden(true)
                        sidebar
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(isGradientVisible ? Color.clear : sidebarChrome.sidebarBackground)
                    .modifier(SidebarReveal(isExpanded: !collapsed, edge: .leading, isAnimated: animating,
                                            toggle: toggle, completed: $completedSidebarToggle))
                    .clipped()
                    .scrollIndicators(.never)
                    .environment(\.windowChrome, sidebarChrome)
                    .environment(\.isShellTransparent, appearanceDriver.isShellTransparent)
                    .tint(sidebarChrome.accent).font(Theme.Font.body)
                    .preferredColorScheme(appearanceDriver.interfaceColorScheme)

                } detail: {
                    workspaceWithTools
                        .background(isGradientVisible ? Color.clear : chrome.readingBackground)
                        .environment(\.workspaceTitlebarLeadingInset, isHidden ? 132 : 0)
                        .ignoresSafeArea(edges: .top)
                        .scrollIndicators(.never)
                        .environment(\.workspaceGradientStyle, gradientStyle)
                        .environment(\.windowChrome, chrome)
                        .environment(\.isShellTransparent, appearanceDriver.isShellTransparent)
                        .tint(chrome.accent).font(Theme.Font.body)
                        .preferredColorScheme(appearanceDriver.interfaceColorScheme)

                }
            }
            .overlay(alignment: .topLeading) {
                if !collapsed {
                    WorkspaceSidebarToggle(shortcut: .globalSearch, systemImage: "magnifyingglass",
                                           identifier: "workspace.search") {
                        model.openSearch(in: window)
                    }
                    .frame(height: ShellLayout.compactHeaderHeight)
                    .padding(.leading, max(90, shownSidebarWidth - 2 * Theme.Toolbar.height - 12))
                }
                WorkspaceSidebarToggle(shortcut: .toggleSidebar, systemImage: "sidebar.left",
                                           identifier: "workspace.sidebar") {
                        model.toggleSidebar(in: window)
                    }
                    .frame(height: ShellLayout.compactHeaderHeight)
                    .padding(.leading, collapsed ? 90 : max(90, shownSidebarWidth - Theme.Toolbar.height - 8))
                    .animation(animating ? Theme.Motion.glide(Theme.Motion.sidebar) : nil, value: collapsed)
            }
            .onChange(of: toggle, initial: true) { _, current in
                if !animating { completedSidebarToggle = current }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                availableWidth = size.width
                availableHeight = max(size.height, MainWindowFrame.minimumSize.height)
            }
        }
        .ignoresSafeArea(edges: .top)
        .frame(minWidth: MainWindowFrame.minimumSize.width, minHeight: MainWindowFrame.minimumSize.height)
        .background {
            WorkspaceBackdrop(chrome: chrome, style: gradientStyle)
        }
        .background(ScrollBarAccessibilitySuppressor())
        .onChange(of: appearanceRaw) { _, _ in
            appearanceDriver.reapply()
        }
        .onChange(of: window.presentation.sidebarCollapsed) { _, collapsed in
            if collapsed { window.sidebarRevealed = false }
        }
        .onChange(of: panelNameFocused) { _, focused in
            if !focused { commitPanelRename() }
        }

        .task { model.reloadHosts() }
        .onAppear {
            window.relay = dropRelay
            dropRelay.windowBox = window
            appearanceDriver.reapply()
            LaunchSignpost.firstPaint()
        }
        .overlay {
            if window.hostPickerPresented { Color.black.opacity(0.15).ignoresSafeArea().allowsHitTesting(false) }
        }
        .background(WorkspaceToolbar(model: model, state: window))
        .modifier(HostInformationPresentation(model: model, window: window))
        .familySheet(isPresented: optionalBinding($window.quickCommandConfirmation), width: SheetLayout.quickCommand, height: SheetLayout.quickCommandHeight) {
            if let confirmation = window.quickCommandConfirmation {
                QuickCommandConfirmation(confirmation: confirmation, model: model, window: window) {
                    window.quickCommandConfirmation = nil
                }.id(confirmation.id)
            }
        }
        .familySheet(isPresented: $window.hostPickerPresented, width: SheetLayout.search, height: searchHeight,
                     onDismiss: { model.finishSearch(in: window) }) {
            HostPicker(model: model, window: window, onHeightChange: { requestedSearchHeight = $0 })
                .frame(width: SheetLayout.search, height: searchHeight)
                .environment(\.windowChrome, chrome)
                    .tint(chrome.accent).font(Theme.Font.body)
                .preferredColorScheme(appearanceDriver.interfaceColorScheme)
        }
        .onChange(of: window.hostPickerPresented) { _, presented in
            if !presented && window.section == .terminals && window.pendingSearchTargets.isEmpty {
                if let tab = model.selectedTab(in: window) {
                    SSHTerminalRegistry.focus(tab.sessionID)
                }
            }
        }
        // Environment flows inward: include every modal anchor in the workspace
        // appearance so its separate hosting view never captures the default palette.
        .environment(\.workspaceGradientStyle, gradientStyle)
        .environment(\.windowChrome, chrome)
        .tint(chrome.accent).font(Theme.Font.body)
        .preferredColorScheme(appearanceDriver.interfaceColorScheme)

    }

    /// Empty-state hint naming the host picker and local terminal shortcuts.
    private var emptyHint: String {
        String(
            format: String(localized: "Press %@ to open a host, or %@ for a local terminal."),
            AppShortcuts.display(for: .openHost),
            AppShortcuts.display(for: .newLocalTerminal)
        )
    }

    /// "root@host" or "~/path" for the selected terminal, else the app name.
    /// Shown in Mission Control and the Window menu.
    private var windowTitle: String {
        if selectedSessionBadge.isEmpty {
            return String(localized: "Natty")
        }
        return selectedSessionBadge
    }

    private var selectedWorkspace: Workspace? {
        guard let id = window.selectedTabID else { return nil }
        return model.workspaces.first { $0.members.contains(id) }
    }

    private var selectedIDs: [UUID] {
        model.sidebarOrder(in: window).filter { window.sidebarSelection.contains($0) }
    }

    private func sidebarIsCollapsed(totalWidth: CGFloat) -> Bool {
        model.sidebarIsCollapsed(in: window, totalWidth: totalWidth)
    }

    private func sidebarDisplayWidth(totalWidth: CGFloat) -> CGFloat {
        guard window.sidebarRevealed, filesMode else { return CGFloat(sidebarWidth) }
        let room = totalWidth - WorkspaceChromeLayout.minimumFilesWidth * 2 - WorkspaceChromeLayout.dividerWidth
        return min(CGFloat(sidebarWidth), max(SidebarLayout.minWidth, room))
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 4) {
                navigationRow("Terminal", symbol: "terminal", active: !filesMode && !commandsMode) {
                    if commandsMode {
                        window.confirmDiscardCommandDraftIfNeeded {
                            window.commandLibraryDraft = nil
                            model.hideFiles(in: window)
                        }
                    } else {
                        model.hideFiles(in: window)
                    }
                }
                    .accessibilityIdentifier("workspace.terminal")
                    .help(String(localized: "Switch Terminals and Files") + " (" + AppShortcuts.display(for: .openFileBrowser) + ")")
                navigationRow("Files", symbol: "folder", active: filesMode) {
                    if commandsMode {
                        window.confirmDiscardCommandDraftIfNeeded {
                            window.commandLibraryDraft = nil
                            model.openFilesPage(in: window)
                        }
                    } else {
                        model.openFilesPage(in: window)
                    }
                }
                .background(BoundsAnchor { dropRelay.filesButtonAnchor = $0 })
                .accessibilityIdentifier("workspace.files")
                .help(String(localized: "Switch Terminals and Files") + " (" + AppShortcuts.display(for: .openFileBrowser) + ")")
                navigationRow("Commands", symbol: "command", active: commandsMode) {
                    model.showSection(.commands, in: window)
                }.accessibilityIdentifier("workspace.commands")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, SidebarLayout.sectionGap)

            if filesMode {
                FilesSidebar(model: model, window: window, workspace: model.fileWorkspace(for: window), dragArea: pinnedLocationDrag)
            } else if commandsMode {
                QuickCommandLibraryNavigation(model: model, window: window)
            } else {
                sidebarList
                    .padding(.top, Theme.Space.s)
                if selectedPanelCount > 1 { selectionActions }
            }
        }
        .background(BoundsAnchor {
            dropRelay.sidebarAnchor = filesMode ? nil : $0
            pinnedLocationDrag.sidebar = filesMode ? $0 : nil
        })
        .onChange(of: filesMode) { _, _ in
            commitPanelRename()
            clearSidebarDrag()
        }
        .onDisappear {
            dropRelay.sidebarAnchor = nil
            pinnedLocationDrag.sidebar = nil
        }
    }

    private var selectedPanelCount: Int {
        model.panelRows(in: window).filter { !Set($0.leafIDs).isDisjoint(with: window.sidebarSelection) }.count
    }

    private func clearSidebarDrag() {
        // 返回终端时，新侧栏可能已注册锚点；不能在 onChange 中再清空。
        // 锚点持有弱视图引用，离开页面的视图会自然失效。
        model.endDrag(in: window)
        dropRelay.hidePreview()
    }

    private func navigationRow(_ title: LocalizedStringKey, symbol: String, active: Bool,
                               action: @escaping () -> Void) -> some View {
        SidebarNavigationRow(title: title, symbol: symbol, isSelected: active, action: action)
    }

    private var sidebarList: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 4) {
                    let rows = model.panelRows(in: window)
                    let blocks = model.sidebarBlocks(in: window)
                    if rows.isEmpty {
                        Text("No open terminals")
                            .font(Theme.Font.rowMeta).foregroundStyle(sidebarChrome.secondary).padding(16)
                    }
                    ForEach(SidebarConnectionGroup.allCases, id: \.self) { group in
                        let groupRows = rows.filter { model.connectionGroup(for: $0.block) == group }
                        if !groupRows.isEmpty || group == .remote {
                            VStack(spacing: 0) {
                                connectionGroupHeader(group, count: groupRows.reduce(0) { $0 + $1.leafIDs.count })
                                SidebarFold(isExpanded: !window.presentation.collapsedConnectionGroups.contains(group),
                                            topInset: groupRows.isEmpty ? 0 : 3) {
                                    ForEach(blocks.filter { block in groupRows.contains { $0.block == block } }, id: \.self) { block in
                                        sidebarBlock(block, rows: groupRows.filter { $0.block == block })
                                    }
                                }
                            }
                            .padding(.top, groupRows.first?.id == rows.first?.id ? 0 : SidebarLayout.sectionGap)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
            }
            .onChange(of: window.selectedTabID) { _, id in
                if let id, let row = model.panelRow(for: id, in: window) {
                    DispatchQueue.main.async { proxy.scrollTo(row.isSplit ? id : row.panelID) }
                }
            }
        }
    }

    private func sidebarBlock(_ block: SidebarBlock, rows: [TerminalPanelRow]) -> some View {
        let workspace: Workspace? = { if case .workspace(let id) = block { return model.workspace(for: id) }; return nil }()
        let dragging = window.draggingTabID != nil || window.draggingBlock != nil
        let isGrouped = workspace?.isGrouped == true
        let isCollapsed = workspace.map { window.presentation.collapsedWorkspaces.contains($0.id) } ?? false
        return VStack(spacing: 0) {
            if let workspace, isGrouped { workspaceHeader(workspace) }
            SidebarFold(isExpanded: !isGrouped || dragging || !isCollapsed, topInset: isGrouped ? 3 : 0,
                        isDragging: dragging) {
                ForEach(rows) { row in
                    panelRow(row).id(row.panelID)
                    if row.isSplit {
                        ForEach(row.leafIDs, id: \.self) { id in
                            if let tab = model.tabs.first(where: { $0.id == id }) {
                                panelTerminalRow(tab).id(id)
                            }
                        }
                    }
                }
            }
        }
        .background(blockFill(block))
        .padding(.horizontal, SidebarLayout.rowInset)
        .background(SidebarBlockAnchor(block: block, relay: dropRelay))
    }

    private func connectionGroupHeader(_ group: SidebarConnectionGroup, count: Int) -> some View {
        let collapsed = window.presentation.collapsedConnectionGroups.contains(group)
        let folderColor = sidebarChrome.secondary
        return HoverRevealingRegion { isHovered in
        Button {
            model.updatePresentation(in: window) { state in
                if !state.collapsedConnectionGroups.insert(group).inserted {
                    state.collapsedConnectionGroups.remove(group)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: group.title).font(Theme.Font.sidebarCategory)
                    .foregroundStyle(folderColor)
                Spacer(minLength: 0)
                Text(verbatim: String(count)).font(Theme.Font.rowMeta).monospacedDigit()
                    .foregroundStyle(sidebarChrome.secondary)
            }
            .padding(.horizontal, SidebarLayout.contentInset)
            .frame(height: SidebarLayout.sectionHeaderHeight).contentShape(Rectangle())
        }
        .buttonStyle(FamilyButtonStyle())
        .background(RowHighlight(isSelected: false, fill: isHovered ? sidebarHoverFill : .clear))
        .accessibilityIdentifier("sidebar.group.\(group.rawValue)")
        .accessibilityLabel(Text(String(format: String(localized: "Toggle %@ Group"), group.title)))
        .accessibilityValue(Text(collapsed ? "Collapsed" : "Expanded"))
        .foregroundStyle(sidebarChrome.secondary)
        }
        .padding(.horizontal, SidebarLayout.rowInset)
    }

    private var selectionActions: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(String(format: String(localized: "%lld Views Selected"), selectedPanelCount))
                .font(Theme.Font.rowMeta).foregroundStyle(sidebarChrome.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.s) { selectionActionButtons }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: Theme.Space.s) { selectionActionButtons }
            }
            .font(Theme.Font.rowMeta)
            .buttonStyle(.borderless).clickableCursor()
            .menuStyle(.borderlessButton)
        }
        .padding(Theme.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sidebarChrome.gradientControlFill(for: gradientStyle) ?? sidebarChrome.elevated)
    }

    @ViewBuilder private var selectionActionButtons: some View {
        Button("New Workspace") { model.createAreaFromSidebar(selectedIDs, in: window) }
            .disabled(!model.sidebarCanCreateArea(selectedIDs))
        moveSelectionMenu
        FamilyMenu("Merge Panels") { mergeSelectionItems }
    }

    private var moveSelectionMenu: some View {
        FamilyMenu("Move to Workspace") {
            model.workspaces.filter { $0.isGrouped && window.blocks.contains(.workspace($0.id)) }.map { workspace in
                FamilyMenuItem(title: workspaceTitle(workspace), action: {
                    model.joinWorkspace(selectedIDs, workspace.id, beside: nil, after: true)
                })
            }
        }
        .disabled(!model.workspaces.contains { window.blocks.contains(.workspace($0.id)) })
    }

    private var mergeSelectionItems: [FamilyMenuItem] {
        WorkspaceBoard.availableLayouts(paneCount: selectedIDs.count).map { layout in
            FamilyMenuItem(title: workspaceLayoutTitle(layout), action: {
                guard let target = window.selectedTabID.flatMap({ selectedIDs.contains($0) ? $0 : nil }) ?? selectedIDs.first else { return }
                model.mergeSidebar(selectedIDs, onto: target, as: layout, in: window)
            })
        }
    }

    private func sessionTitle(_ tab: TerminalTab) -> String {
        if let title = tab.contentTitle { return title }
        if tab.isLocal, let directory = tab.directory {
            let name = (directory as NSString).lastPathComponent
            return directory == FileManager.default.homeDirectoryForCurrentUser.path || name.isEmpty
                ? String(localized: "This Mac") : name
        }
        return tab.alias ?? String(localized: "New Tab")
    }

    private func numberedSessionTitle(_ tab: TerminalTab) -> String {
        guard let number = model.paneNumber(for: tab.id, in: window) else { return sessionTitle(tab) }
        return "\(number)-\(sessionTitle(tab))"
    }

    private var filesMode: Bool { window.presentation.filesVisible }
    private var commandsMode: Bool { window.section == .commands }

    private var workspaceSurface: some View {
        WorkspaceContentSplit(presentation: window.presentation) {
            detail
        } files: {
            FilesDockView(model: model, window: window, relay: dropRelay)
        }
        .background(Color.clear)
    }

    private var workspaceWithTools: some View {
        ZStack {
            workspaceSurface
                .opacity(commandsMode ? 0 : 1)
                .disabled(commandsMode)
                .allowsHitTesting(!commandsMode).accessibilityHidden(commandsMode)
            if commandsMode {
                QuickCommandLibraryView(model: model, window: window, isWorkspace: true) { model.hideFiles(in: window) }
                    .id(window.commandRevealRevision)
                    .accessibilityIdentifier("workspace.commandLibrary")
            }
        }
        .ignoresSafeArea(edges: .top)
    }

    private func shortcutHelp(_ id: AppShortcutID) -> String {
        let key = AppShortcuts.display(for: id)
        return key.isEmpty ? id.title : id.title + " (" + key + ")"
    }

    private func selectSession(_ id: UUID, command: Bool, shift: Bool) {
        model.clickSidebar(id, command: command, shift: shift, in: window)
    }

    private var selectedSessionBadge: String {
        guard let tab = model.selectedTab(in: window) else { return "" }
        if let title = tab.contentTitle {
            return title
        }
        if tab.isLocal, let directory = tab.directory {
            return LocalTerminal.displayPath(directory)
        }
        if let host = tab.alias.flatMap({ model.host($0) }) {
            return host.sessionBadge
        }
        return tab.alias ?? ""
    }

    private func panelDisplayTitle(_ row: TerminalPanelRow) -> String {
        if let title = window.panelTitles[row.panelID] { return title }
        if row.isSplit {
            let panels = model.panelRows(in: window).filter { $0.isSplit && window.panelTitles[$0.panelID] == nil }
            let number = (panels.firstIndex { $0.panelID == row.panelID } ?? 0) + 1
            return String(format: String(localized: "Workspace %lld"), number)
        }
        return model.tabs.first { $0.id == row.focusedTabID }.map(sessionTitle) ?? row.name
    }

    private func renamePanel(_ row: TerminalPanelRow) {
        commitPanelRename()
        panelNameDraft = window.panelTitles[row.panelID] ?? ""
        renamingPanelID = row.panelID
        panelNameFocused = true
    }

    private func commitPanelRename() {
        guard let id = renamingPanelID else { return }
        renamingPanelID = nil
        panelNameFocused = false
        model.renamePanel(id, to: panelNameDraft, in: window)
    }

    @ViewBuilder private func panelRow(_ row: TerminalPanelRow) -> some View {
        if let tab = model.tabs.first(where: { $0.id == row.focusedTabID }) {
            let selected = window.sidebarSelection.isEmpty
                ? window.selectedTabID.map { row.leafIDs.contains($0) } ?? false
                : !Set(row.leafIDs).isDisjoint(with: window.sidebarSelection)
            let rowChrome = sidebarChrome.sessionRowChrome(isSelected: selected && !row.isSplit,
                isActive: controlActiveState != .inactive)
            let labeledSubtitle = model.sessionSubtitle(tab)
            let folderColor = sidebarChrome.secondary
            HStack(spacing: 9) {
                if row.isSplit {
                    SidebarFolderIcon(color: folderColor)
                        .font(.system(size: 15)).frame(width: 20)
                        .accessibilityHidden(true)
                } else if tab.hasTerminal {
                    TerminalProgramIcon(tab: tab, isSelected: selected).environment(\.windowChrome, rowChrome)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if renamingPanelID == row.panelID {
                        TextField("Rename", text: $panelNameDraft, prompt: Text(verbatim: sessionTitle(tab)))
                            .textFieldStyle(.plain)
                            .focused($panelNameFocused).onSubmit { commitPanelRename() }
                            .onExitCommand {
                                renamingPanelID = nil
                                panelNameFocused = false
                            }
                            .onAppear { panelNameFocused = true }
                    } else {
                        Text(verbatim: panelDisplayTitle(row)).font(.system(size: 14, weight: selected ? .semibold : .regular))
                            .foregroundStyle(rowChrome.text)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if !row.isSplit {
                        SidebarSessionSubtitle(tab: tab, location: labeledSubtitle).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(rowChrome.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                SidebarBellMark(sessionID: tab.sessionID)
                if !row.isSplit { SidebarBusyIndicator(tab: tab) }
                SidebarConnectionIcon(tab: tab)
                if row.isSplit {
                    Text(verbatim: String(row.leafIDs.count)).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(folderColor)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                }
            }
            .foregroundStyle(rowChrome.text)
            .environment(\.windowChrome, rowChrome)
            .padding(.horizontal, SidebarLayout.contentInset).frame(height: SidebarLayout.rowHeight)
            .background(sessionBackground(row.focusedTabID, isSelected: selected && !row.isSplit,
                                          isHovered: hoveredTabID == row.panelID))
            .background(PanelRowAnchor(ids: row.leafIDs, relay: dropRelay))
            .background(QuickCommandCopyTarget(chrome: sidebarChrome) { id in
                model.copyLibraryCommand(id, to: tab.isLocal ? .local : .host(tab.alias ?? ""), in: window)
            })
            .overlay {
                TabDragHandle(
                    onClick: { command, shift in selectSession(row.focusedTabID, command: command, shift: shift) },
                    onHover: { hoveredTabID = $0 ? row.panelID : nil },
                    onBegan: { dropRelay.dragBegan(row.focusedTabID) },
                    onMoved: { dropRelay.dragMoved(windowPoint: $0) },
                    onEnded: { dropRelay.dragEnded(windowPoint: $0) },
                    onSecondaryClick: {
                        SidebarActions.show(SidebarActions.panelItems(row, model: model, window: window,
                            onRename: { renamePanel(row) }), in: window)
                    },
                    dragEnabled: renamingPanelID == nil
                ).accessibilityHidden(true).allowsHitTesting(renamingPanelID != row.panelID)
            }
            .help(labeledSubtitle).accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: panelDisplayTitle(row)))
            .accessibilityValue(Text(verbatim: labeledSubtitle))
            .accessibilityIdentifier("sidebar.panel.\(row.panelID.uuidString)")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
            .accessibilityAction { model.selectPanel(row.panelID, in: window) }
        }
    }

    private func panelTerminalRow(_ tab: TerminalTab) -> some View {
        let isSelected = window.selectedTabID == tab.id
        let subtitle = model.sessionSubtitle(tab)
        let rowChrome = sidebarChrome.sessionRowChrome(isSelected: isSelected,
            isActive: controlActiveState != .inactive)
        return HStack(spacing: 9) {
            if tab.hasTerminal { TerminalProgramIcon(tab: tab, isSelected: isSelected).environment(\.windowChrome, rowChrome) }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: numberedSessionTitle(tab))
                    .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle)
                SidebarSessionSubtitle(tab: tab, location: subtitle)
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(rowChrome.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            SidebarBellMark(sessionID: tab.sessionID)
            SidebarBusyIndicator(tab: tab)
            SidebarConnectionIcon(tab: tab)
        }
        .foregroundStyle(rowChrome.text)
        .environment(\.windowChrome, rowChrome)
        .padding(.leading, 29).padding(.trailing, SidebarLayout.contentInset)
        .frame(height: SidebarLayout.rowHeight)
        .background(sessionBackground(tab.id, isSelected: isSelected, isHovered: hoveredTabID == tab.id))
        .background(PanelRowAnchor(ids: [tab.id], relay: dropRelay, isPane: true))
        .overlay {
            TabDragHandle(
                onClick: { _, _ in model.selectOnly(tab.id, in: window) },
                onHover: { hoveredTabID = $0 ? tab.id : nil },
                onBegan: { dropRelay.dragBegan(tab.id, isSingleTerminal: true) },
                onMoved: { dropRelay.dragMoved(windowPoint: $0) },
                onEnded: { dropRelay.dragEnded(windowPoint: $0) },
                onSecondaryClick: { TerminalPaneActions.showContext(tab: tab, model: model, window: window) }
            ).accessibilityHidden(true)
        }
        .help(subtitle)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: numberedSessionTitle(tab)))
        .accessibilityValue(Text(verbatim: subtitle))
        .accessibilityIdentifier("sidebar.terminal." + tab.id.uuidString)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { model.selectOnly(tab.id, in: window) }
    }

    private func sidebarTitle(_ tab: TerminalTab) -> String {
        if let title = tab.contentTitle {
            return title
        }
        if tab.isLocal, let directory = tab.directory {
            return LocalTerminal.displayPath(directory)
        }
        return tab.alias ?? String(localized: "New Tab")
    }

    private func beginWorkspaceRename(_ workspace: Workspace) {
        if WorkspaceChromeLayout.temporarilyCollapseSidebar(totalWidth: availableWidth,
            sidebarWidth: CGFloat(sidebarWidth), filesVisible: window.presentation.filesVisible) {
            model.hideFiles(in: window)
        }
        model.updatePresentation(in: window) { $0.sidebarCollapsed = false }
        workspaceNameDraft = workspaceTitle(workspace)
        skipWorkspaceRenameCommit = false
        workspaceNameFocused = false
        renamingWorkspaceID = workspace.id
    }

    private func commitWorkspaceRename() {
        guard let id = renamingWorkspaceID else { return }
        model.renameWorkspace(id, to: workspaceNameDraft)
        renamingWorkspaceID = nil
    }

    private func workspaceHeader(_ workspace: Workspace) -> some View {
        let folderColor = sidebarChrome.secondary
        return HoverRevealingRegion { isHovered in
        HStack(spacing: Theme.Space.xs) {
            Button {
                model.updatePresentation(in: window) { state in
                    if state.collapsedWorkspaces.contains(workspace.id) {
                        state.collapsedWorkspaces.remove(workspace.id)
                    } else { state.collapsedWorkspaces.insert(workspace.id) }
                }
            } label: {
                SidebarFolderIcon(color: folderColor, isExpanded: !window.presentation.collapsedWorkspaces.contains(workspace.id))
                    .font(.system(size: 15))
                    .frame(width: 20, height: SidebarLayout.rowHeight)
            }
            .buttonStyle(FamilyButtonStyle())
            .accessibilityLabel(Text(String(format: String(localized: "Toggle Workspace %@"), workspaceTitle(workspace))))

            if renamingWorkspaceID == workspace.id {
                TextField("Workspace name", text: $workspaceNameDraft)
                    .textFieldStyle(.plain)
                    .font(Theme.Font.sidebarSection)
                    .focused($workspaceNameFocused)
                    .onAppear { workspaceNameFocused = true }
                    .onSubmit { commitWorkspaceRename() }
                    .onExitCommand {
                        skipWorkspaceRenameCommit = true
                        renamingWorkspaceID = nil
                        workspaceNameFocused = false
                    }
                    .onChange(of: workspaceNameFocused) { _, focused in
                        if focused {
                            DispatchQueue.main.async {
                                NSApp.keyWindow?.fieldEditor(false, for: nil)?.selectAll(nil)
                            }
                        } else if skipWorkspaceRenameCommit { skipWorkspaceRenameCommit = false }
                        else { commitWorkspaceRename() }
                    }
            } else {
                HStack(spacing: Theme.Space.xs) {
                    Text(workspaceTitle(workspace)).lineLimit(1).foregroundStyle(folderColor)
                    Spacer(minLength: 0)
                    Text(verbatim: String(workspace.panels.count))
                        .padding(.trailing, 2)
                        .font(Theme.Font.rowMeta)
                        .foregroundStyle(sidebarChrome.secondary)
                }
                .font(Theme.Font.sidebarSection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    BlockDragHandle(
                        onBegan: { dropRelay.blockDragBegan(.workspace(workspace.id)) },
                        onMoved: { dropRelay.blockDragMoved(windowPoint: $0) },
                        onEnded: { dropRelay.blockDragEnded(windowPoint: $0) },
                        onSecondaryClick: {
                            SidebarActions.show(workspaceContextItems(workspace), in: window)
                        }
                    )
                    .accessibilityHidden(true)
                }
            }

        }
        .foregroundStyle(sidebarChrome.text)
        .padding(.horizontal, Theme.Space.s)
        .frame(height: SidebarLayout.rowHeight)
        .background(RowHighlight(isSelected: false, fill: isHovered ? sidebarHoverFill : .clear))
        }
    }

    private func workspaceContextItems(_ workspace: Workspace) -> [FamilyMenuItem] {
        SidebarActions.workspaceItems(workspace, model: model, window: window,
            onRename: { beginWorkspaceRename(workspace) })
    }

    private func sessionBackground(_ tabID: UUID, isSelected: Bool, isHovered: Bool) -> some View {
        RowHighlight(isSelected: isSelected,
                     fill: rowFill(selected: isSelected, hovered: isHovered, tabID: tabID))
    }

    private func rowFill(selected: Bool, hovered: Bool, tabID: UUID) -> Color {
        if window.dropHighlight == .sidebarRow(tabID) || window.dropHighlight == .sidebar {
            if selected {
                return sidebarChrome.sessionSelection(isActive: controlActiveState != .inactive)
            }
            return sidebarChrome.hoverFill
        }
        if selected {
            return sidebarChrome.sessionSelection(isActive: controlActiveState != .inactive)
        }
        if hovered {
            return sidebarHoverFill
        }
        return Color.clear
    }

    /// 拖入分组时只改变底色。
    private func blockFill(_ block: SidebarBlock) -> some View {
        let isActive = window.dropHighlight == .block(block)
        return RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .fill(isActive ? sidebarChrome.hoverFill : Color.clear)
            .allowsHitTesting(false)
    }

    private var detail: some View {
        ZStack {
            TerminalCanvas(
                model: model,
                window: window,
                dropRelay: dropRelay,
                interfaceIsDark: appearanceDriver.interfaceIsDark
            )
            if model.selectedTab(in: window) == nil {
                Text("Terminal").font(Theme.Font.emptyTitle).foregroundStyle(chrome.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 只改变分组占用的高度，行始终按完整高度排版。收起后释放内容和拖放锚点。
private struct SidebarFold<Content: View>: View {
    let isExpanded: Bool
    let topInset: CGFloat
    var isDragging = false
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var isMotionReduced
    @State private var isOpen: Bool?
    @State private var isClosing = false
    @State private var revision = 0

    var body: some View {
        let shouldSnap = isMotionReduced || isDragging
        let shown = shouldSnap ? isExpanded : (isOpen ?? isExpanded)
        FoldLayout(fraction: shown ? 1 : 0) {
            if isExpanded || (isClosing && !shouldSnap) || shown {
                VStack(spacing: 3, content: content)
                    .padding(.top, topInset)
                    .transition(.identity)
            }
        }
        .clipped()
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
        .onChange(of: isExpanded, initial: true) { previous, expanded in
            revision += 1
            let ticket = revision
            guard previous != expanded, !shouldSnap else {
                isClosing = false
                isOpen = expanded
                return
            }
            isClosing = !expanded
            let duration = expanded ? Theme.Motion.expand : Theme.Motion.collapse
            withAnimation(Theme.Motion.glide(duration), completionCriteria: .removed) {
                isOpen = expanded
            } completion: {
                if revision == ticket && !expanded { isClosing = false }
            }
        }
    }

    private struct FoldLayout: Layout {
        var fraction: CGFloat
        var animatableData: CGFloat {
            get { fraction }
            set { fraction = newValue }
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let child = subviews.first else { return .zero }
            let size = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
            return CGSize(width: size.width, height: size.height * min(1, max(0, fraction)))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                                  proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
}

/// 顶部主导航行（终端 / 文件 / 命令），选中时使用柔色底和主题色文字。
private struct SidebarNavigationRow: View {
    let title: LocalizedStringKey
    let symbol: String
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var isHovered = false

    var body: some View {
        let isActive = controlActiveState != .inactive
        let rowChrome = chrome.categoryRowChrome(isSelected: isSelected, isActive: isActive)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 16, weight: isSelected ? .semibold : .regular)).frame(width: 20)
                    .foregroundStyle(isSelected ? rowChrome.text : chrome.secondary)
                Text(title).font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                Spacer()
            }
            .foregroundStyle(rowChrome.text)
            .padding(.horizontal, 12).frame(height: 40)
            .background(
                RowHighlight(isSelected: isSelected,
                             fill: isSelected ? chrome.categorySelection(isActive: isActive)
                                 : (isHovered ? chrome.hoverFill : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyButtonStyle())
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// Every leaf maps to the same row rectangle, while drag targets use whole-panel membership.
private struct PanelRowAnchor: NSViewRepresentable {
    var ids: [UUID]
    var relay: CanvasDropRelay
    var isPane = false
    func makeNSView(context: Context) -> BoundsAnchorView { BoundsAnchorView() }
    func updateNSView(_ view: BoundsAnchorView, context: Context) {
        for id in ids {
            if isPane { relay.paneRowAnchors[id] = AnchorBox(view) }
            else { relay.rowAnchors[id] = AnchorBox(view) }
        }
    }
}

/// 在原有图标槽位内显示文件夹，折叠箭头保留在文件夹内。
private struct SidebarFolderIcon: View {
    let color: Color
    var isExpanded: Bool? = nil
    @Environment(\.windowChrome) private var chrome

    var body: some View {
        Image(systemName: "folder.fill")
            .foregroundStyle(color)
            .overlay {
                if let isExpanded {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 5, weight: .heavy))
                        .foregroundStyle(chrome.sidebarBackground)
                        .offset(y: 1)
                }
            }
            .accessibilityHidden(true)
    }
}

/// File navigation owns its host and browsing position independently of the terminal selection.
private struct FilesSidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @ObservedObject var workspace: FileWorkspace
    var dragArea: PinnedLocationDragArea
    @Environment(\.windowChrome) private var chrome
    @Environment(\.isShellTransparent) private var isShellTransparent
    @StateObject private var localFolderPicker = NativeFolderPicker()

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .vertical) {
                openedTabs
                ScrollView(showsIndicators: false) { openedTabs }
            }
            .layoutPriority(1)
            PinnedLocationsSidebar(workspace: workspace, dragArea: dragArea) { model.focusFiles(in: window) }
        }
        .onDisappear { workspace.tabDrag.strips.removeAll() }
        .background(NativeFolderPickerAnchor(picker: localFolderPicker))
    }

    private var openedTabs: some View {
        let remoteGroups = workspace.groupIDs.filter { $0 != workspace.localGroupID && workspace.groups[$0]?.tabs.isEmpty == false }
        return VStack(spacing: 0) {
            sectionHeader("Local Folders") {
                Button(action: chooseLocalFolders) {
                    Image(systemName: "plus").frame(width: 22, height: 24)
                }
                .help(String(localized: "Open Folder…"))
                .accessibilityLabel(Text("Open Folder…"))
                .accessibilityIdentifier("files.openLocalFolder")
            }
            tabRows(in: workspace.localGroupID)
            sectionHeader("Remote Hosts") {
                Button { model.openHostPicker(in: window, purpose: .files) } label: {
                    Image(systemName: "plus").frame(width: 22, height: 24)
                }
                .help(String(localized: "Open Host…") + " (" + AppShortcuts.display(for: .openHost) + ")")
                .accessibilityLabel(Text("Open Host…"))
                .accessibilityIdentifier("files.openedTabs.add")
            }
            .padding(.top, Theme.Space.s)
            VStack(spacing: 4) {
                ForEach(remoteGroups, id: \.self) { groupID in
                    if remoteGroups.first != groupID {
                        Divider().padding(.horizontal, 10).opacity(isShellTransparent ? 0 : 1)
                    }
                    tabRows(in: groupID)
                }
            }
        }
        .padding(.horizontal, SidebarLayout.rowInset)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files.openedTabs")
    }

    private func chooseLocalFolders() {
        localFolderPicker.present(
            directory: workspace.localColumn.savedPath ?? NSHomeDirectory(),
            prompt: String(localized: "Open Folder"),
            allowsMultipleSelection: true
        ) { urls in
            for url in urls {
                workspace.openLocalFolder(at: url.standardizedFileURL.path)
            }
            model.focusFiles(in: window)
        }
    }

    private func sectionHeader<Action: View>(_ title: LocalizedStringKey, @ViewBuilder action: () -> Action = { EmptyView() }) -> some View {
        HStack(spacing: 6) {
            Text(title).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            action()
        }
        .frame(minHeight: 24)
        .font(Theme.Font.sidebarCategory)
        .foregroundStyle(chrome.secondary)
        .buttonStyle(FamilyButtonStyle())
        .padding(.horizontal, SidebarLayout.contentInset)
        .padding(.vertical, Theme.Space.xs)
    }

    private func tabRows(in groupID: UUID) -> some View {
        VStack(spacing: 4) {
            ForEach(workspace.groups[groupID]?.tabs ?? []) { column in
                FileTabButton(workspace: workspace, column: column, groupID: groupID, tabDrag: workspace.tabDrag)
            }
        }
        .background(BoundsAnchor { workspace.tabDrag.strips[groupID] = AnchorBox($0) })
    }
}

/// Sidebar geometry. The user drags the divider between `minWidth` and `maxWidth`.
enum SidebarLayout {
    static let defaultWidth: CGFloat = WorkspaceChromeLayout.defaultSidebarWidth
    static let minWidth: CGFloat = 200
    static let maxWidth: CGFloat = 420
    /// Top strip that holds the window controls and the new-tab button. As tall as the system
    /// title bar, so its content lines up with the traffic lights.
    static let headerHeight: CGFloat = Theme.PaneStyle.titlebarHeight
    /// Space between the header and the list. A list scroll view flush with the title bar
    /// edge takes over clicks on the header buttons.
    static let headerBottomGap: CGFloat = 12
    /// 工作区、终端组与会话共用同一背景高度。
    static let rowHeight: CGFloat = 44
    /// Width the traffic lights take from the window's left edge.
    static let trafficLightInset: CGFloat = 78
    /// 所有列表行的背景与侧栏边缘保持相同间距。
    static let rowInset: CGFloat = 8
    /// 文字行与分组标题共用的行内缩进。
    static let contentInset: CGFloat = 12
    static let sectionHeaderHeight: CGFloat = 28
    static let sectionGap: CGFloat = 24
    /// Space above a Local Group / Ungrouped title.
    static let sectionTopInset: CGFloat = 10
    /// Pane-count capsule on a workspace card.
    static let badgeHeight: CGFloat = 16
    /// Icon buttons in the header.
    static let iconButtonSize: CGFloat = 28
    /// UserDefaults key for the user width.
    static let widthKey = "sidebar.width"

    static func clamped(_ width: CGFloat) -> CGFloat {
        min(max(width, SidebarLayout.minWidth), SidebarLayout.maxWidth)
    }
}

/// 28×28 icon button for the sidebar header.
struct SidebarIconButton: View {
    var symbol: String
    var help: String
    var accessibilityLabel: LocalizedStringKey
    /// Only drawn on hover or while highlighted, so the button itself shows the surface behind it.
    var hoverFill: Color
    /// Symbol color when the button stands for the current state; nil keeps the default.
    var tint: Color? = nil
    /// Drawn with the hover fill even without the pointer, e.g. while something is dragged onto it.
    var highlighted = false
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
                .frame(width: SidebarLayout.iconButtonSize, height: SidebarLayout.iconButtonSize)
                // The frame keeps the hit here; without any layer AppKit turns the click into a drag.
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .fill(hovering || highlighted ? hoverFill : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(FamilyButtonStyle())
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(Text(accessibilityLabel))
    }
}

/// Fills the terminal area while nothing is open: a glyph, the hint, and the two ways to start.
struct TerminalEmptyState: View {
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    var chrome: WindowChrome
    var hint: String
    var localTerminalShortcut: String
    var openHostShortcut: String
    var onLocalTerminal: () -> Void
    var onOpenHost: () -> Void

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            Image(systemName: "terminal")
                .font(Theme.Font.emptySymbol)
                .foregroundStyle(chrome.tertiary)
            Text("No open terminals")
                .font(Theme.Font.emptyTitle)
                .foregroundStyle(chrome.text)
            Text(hint)
                .font(Theme.Font.body)
                .foregroundStyle(chrome.secondary)
                .multilineTextAlignment(.center)
            HStack(alignment: .top, spacing: Theme.Space.m) {
                VStack(spacing: Theme.Space.xs) {
                    Button("Local Terminal", action: onLocalTerminal)
                        .buttonStyle(FamilyButtonStyle(kind: .secondary))
                    Text(localTerminalShortcut)
                        .font(Theme.Font.rowMeta)
                        .foregroundStyle(chrome.tertiary)
                }
                VStack(spacing: Theme.Space.xs) {
                    Button("Open Host…", action: onOpenHost)
                        .buttonStyle(FamilyButtonStyle(kind: .primary))
                    Text(openHostShortcut)
                        .font(Theme.Font.rowMeta)
                        .foregroundStyle(chrome.tertiary)
                }
            }
            .padding(.top, Theme.Space.s)
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(gradientStyle == .solid ? chrome.readingBackground : Color.clear)
    }
}

/// Geometry of the file pane, after 1Panel's SFTP page.
enum FileBrowserLayout {
    static let compactHeaderThreshold: CGFloat = 440
    static let titleBarHeight: CGFloat = 40
    static let toolbarHeight: CGFloat = 36
    static let navigationHeight: CGFloat = 40
    static let headerHeight: CGFloat = 36
    static let rowHeight: CGFloat = 40
    static let filterWidth: CGFloat = 132
    /// Match 1Panel's bounded grid, leaving spare width after the type column.
    static let nameMinWidth: CGFloat = 120
    static let nameMaxWidth: CGFloat = 240
    static let modifiedMinWidth: CGFloat = 108
    static let modifiedWidth: CGFloat = 148
    static let sizeWidth: CGFloat = 64
    static let kindWidth: CGFloat = 56
    struct TableColumns {
        var name: CGFloat
        var modified: CGFloat?
        var size: Bool
        var kind: Bool
    }
    static func tableColumns(in width: CGFloat) -> TableColumns {
        let gap = Theme.Space.s
        let available = max(0, width - Theme.Space.m * 2 - gap)
        let size = available >= nameMinWidth + sizeWidth + gap
        let modified = size && available >= nameMinWidth + sizeWidth + modifiedMinWidth + 2 * gap
        let kind = modified && available >= nameMinWidth + sizeWidth + modifiedMinWidth + kindWidth + 3 * gap
        let reserved = (size ? sizeWidth + gap : 0) + (kind ? kindWidth + gap : 0)
        if modified {
            let room = available - reserved - gap
            let growth = max(0, room - nameMinWidth - modifiedMinWidth)
            let date = modifiedMinWidth + min(modifiedWidth - modifiedMinWidth, growth / 4)
            return TableColumns(name: min(nameMaxWidth, room - date), modified: date, size: size, kind: kind)
        }
        return TableColumns(name: min(nameMaxWidth, max(0, available - reserved)), size: size, kind: kind)
    }
    static let iconSize: CGFloat = 18
    static let toolbarButtonSize: CGFloat = 28
    /// Includes the gaps on both sides, so the entire inter-folder area edits the path.
    static let pathSeparatorWidth: CGFloat = 20
    static let folderColor = Color(red: 0x4C / 255, green: 0x8D / 255, blue: 0xFF / 255)
    static let previewByteLimit = 512 * 1024
    /// Tab strip above each side of the Files area, as in Xftp.
    static let tabStripHeight: CGFloat = ShellLayout.compactHeaderHeight
    static let tabMinWidth: CGFloat = 56
    static let tabMaxWidth: CGFloat = 180
    /// Share of a pane's width and height kept from each edge: dropping a tab inside joins the pane.
    static let joinZoneInset: CGFloat = 0.3
}

/// A small colored dot before a host title that is open more than once. The color is per alias,
/// so two panes of the same host share a dot and differ from another duplicated host.
struct DuplicateHostDot: View {
    var mark: Int?

    var body: some View {
        if let mark {
            Circle()
                .fill(Theme.duplicateHostMark(mark))
                .frame(width: 6, height: 6)
                .accessibilityLabel(Text("Opened more than once"))
        }
    }
}

/// Bell on a sidebar row whose terminal rang while the user was elsewhere (`bell-features = title`).
/// Observes the bell marks on its own, so a bell does not redraw the whole sidebar.
struct SidebarBellMark: View {
    @Environment(\.windowChrome) private var chrome
    @ObservedObject private var activity = TerminalActivity.shared
    var sessionID: String

    var body: some View {
        if activity.bellMarks.contains(sessionID) {
            Image(systemName: "bell.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(chrome.warning)
                .frame(width: 14, height: 14)
                .accessibilityLabel(Text("Bell Rang"))
        }
    }
}

struct SidebarBusyIndicator: View {
    @Environment(\.windowChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var shell = RemoteShellStatus.shared
    @ObservedObject private var programs = TerminalProgramStatus.shared
    let tab: TerminalTab

    static func isVisible(tab: TerminalTab, state: RemoteShellState?, foregroundProgram: TerminalProgram?, isProgramWorking: Bool = false) -> Bool {
        guard tab.hasTerminal, !tab.exited, !tab.reconnecting else { return false }
        var program: TerminalProgram?
        if let state {
            guard state.isRunning else { return false }
            program = state.runningCommand.flatMap { TerminalProgram.identify(command: $0) }
            if program == nil || program?.kind == .command, tab.isLocal, let foregroundProgram {
                program = foregroundProgram
            }
        } else {
            // A local shell without command markers can still report its foreground program.
            guard tab.isLocal, let foregroundProgram, foregroundProgram.kind != .shell else { return false }
            program = foregroundProgram
        }
        if program?.isAgent == true { return isProgramWorking }
        return true
    }

    var body: some View {
        if Self.isVisible(tab: tab, state: shell.states[tab.sessionID], foregroundProgram: programs.programs[tab.sessionID],
                          isProgramWorking: programs.workingSessions.contains(tab.sessionID)) {
            let arc = Circle().trim(from: 0, to: 0.25)
                .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            ZStack {
                Circle().stroke(lineWidth: 1.5).opacity(0.18)
                if reduceMotion {
                    arc
                } else {
                    arc.keyframeAnimator(initialValue: 0.0, repeating: true) { view, angle in
                        view.rotationEffect(.degrees(angle))
                    } keyframes: { _ in
                        MoveKeyframe(0.0)
                        LinearKeyframe(360.0, duration: 1)
                    }
                }
            }
            .foregroundStyle(chrome.accent)
            .frame(width: 11, height: 11)
            .frame(width: 14, height: 14)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Running"))
            .accessibilityIdentifier("sidebar.busy." + tab.id.uuidString)
        }
    }
}

/// Actionable session status takes priority over the current directory.
private struct SidebarConnectionIcon: View {
    @Environment(\.windowChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var tab: TerminalTab

    @ViewBuilder var body: some View {
        if tab.connectionNotice == .authenticating {
            Image(systemName: "key").foregroundStyle(chrome.warning)
        } else if tab.connectionNotice?.isStarting == true && !reduceMotion {
            ProgressView().controlSize(.mini)
        } else if tab.reconnecting || tab.connectionNotice?.isStarting == true {
            Image(systemName: "clock").foregroundStyle(chrome.warning)
        } else if tab.connectionNotice == .degraded {
            Image(systemName: "wifi.exclamationmark").foregroundStyle(chrome.warning)
        } else if tab.connectionNotice == .recovered {
            Image(systemName: "checkmark").foregroundStyle(chrome.secondary)
        } else if tab.showsDisconnected {
            Image(systemName: "link.slash")
                .foregroundStyle(tab.connectionNotice == .disconnected ? chrome.secondary : chrome.danger)
        }
    }
}

struct SidebarSessionSubtitle: View {
    @Environment(\.windowChrome) private var chrome
    @ObservedObject private var status = RemoteShellStatus.shared
    var tab: TerminalTab
    var location: String

    var body: some View {
        let state = status.states[tab.sessionID]
        let message = SidebarSessionSubtitle.message(tab: tab, location: location, state: state)
        let isFailed = !tab.isLocal && state?.hasFinished == true && (state?.lastExitCode ?? 0) != 0 && state?.isRunning != true
        if let deadline = tab.retryDeadline, case .waiting = tab.connectionNotice {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let seconds = Int(deadline.timeIntervalSince(tick.date).rounded(.up))
                Text(verbatim: seconds > 0 ? String(format: String(localized: "Retry in %lld s"), seconds)
                                          : String(localized: "Queued to reconnect"))
                    .monospacedDigit()
                    .foregroundStyle(chrome.warning)
            }
        } else {
            Text(verbatim: message)
                .foregroundStyle(tab.connectionNotice == .disconnected ? chrome.secondary :
                    tab.showsDisconnected ? chrome.danger : (tab.reconnecting || isFailed ? chrome.warning : chrome.secondary))
                .help(message == RemoteShellStatus.shortDirectory(location) ? location : message)
        }
    }

    static func message(tab: TerminalTab, location: String, state: RemoteShellState?) -> String {
        guard tab.hasTerminal else { return RemoteShellStatus.shortDirectory(location) }
        if let title = tab.connectionNotice?.sidebarTitle { return title }
        if tab.reconnecting {
            return String(localized: "Reconnecting…")
        }
        if tab.showsDisconnected {
            return tab.isLocal ? String(localized: "Terminal Exited") : String(localized: "Connection closed")
        }
        if !tab.isLocal, let state {
            if state.isRunning {
                guard let command = state.runningCommand else { return String(localized: "Running") }
                return String(format: String(localized: "Running · %@"), command)
            }
            if state.hasFinished, let exitCode = state.lastExitCode, exitCode != 0 {
                if let command = state.lastCommand {
                    return String(format: String(localized: "Failed (%lld) · %@"), exitCode, command)
                }
                return String(format: String(localized: "Command failed with exit code %d"), exitCode)
            }
        }
        return RemoteShellStatus.shortDirectory(location)
    }
}

/// Keep hover updates inside their hosting subtree, rather than rebuilding both split hosts.
private struct HoverRevealingRegion<Content: View>: View {
    @State private var hovering = false
    @ViewBuilder var content: (Bool) -> Content

    var body: some View {
        content(hovering)
            .background(SidebarHoverTracking { hovering = $0 })
            .onDisappear { hovering = false }
    }
}

/// Track the whole native hosting region without covering its interactive children.
private struct SidebarHoverTracking: NSViewRepresentable {
    var changed: (Bool) -> Void
    func makeNSView(context: Context) -> SidebarHoverTrackingView { SidebarHoverTrackingView() }
    func updateNSView(_ view: SidebarHoverTrackingView, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: SidebarHoverTrackingView, coordinator: ()) { view.stopTracking() }
}

final class SidebarHoverTrackingView: NSView {
    var changed: (Bool) -> Void = { _ in }
    private(set) var isHovered = false
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopTracking()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged]) { [weak self] event in
            if let self, event.window === self.window {
                self.updateHover(at: event.locationInWindow)
            }
            return event
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.updateHover(at: window.mouseLocationOutsideOfEventStream)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds.intersection(visibleRect),
            options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { updateHover(at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func updateHover(at windowPoint: NSPoint) {
        let point = convert(windowPoint, from: nil)
        // SwiftUI 的未裁切宿主可能把 visibleRect 扩展到整窗，命中仍须限制在自身范围。
        setHovered(!isHiddenOrHasHiddenAncestor && bounds.intersection(visibleRect).contains(point))
    }

    private func setHovered(_ value: Bool) {
        guard value != isHovered else { return }
        isHovered = value
        changed(value)
    }

    func stopTracking() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
