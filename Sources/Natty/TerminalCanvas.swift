import AppKit
import QuartzCore
import SwiftUI

/// 分屏光影罩。颜色沿底色走，opacity 决定叠多少。
struct SplitShade: Equatable {
    var red: Double
    var green: Double
    var blue: Double
    var opacity: Double

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: opacity)
    }
}

/// 蒙层在当前分屏处挖空，切换焦点时滑移。只有文件页在挖空处额外补光。
struct SplitFocusBackdrop: View {
    var isSplit: Bool
    var layout: CGRect
    var focusedFrame: CGRect?
    var focusedID: UUID?
    var recessFill: Color
    var focusShade: SplitShade? = nil
    var focusLightAnimation: Animation?
    var cutoutID: String
    var lightID: String? = nil

    var body: some View {
        if isSplit, let focusedFrame, let focusedID {
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(recessFill)
                        .frame(width: layout.width, height: layout.height)
                        .position(x: layout.midX, y: layout.midY)
                    Rectangle()
                        .fill(Color.black)
                        .frame(width: focusedFrame.width, height: focusedFrame.height)
                        .position(x: focusedFrame.midX, y: focusedFrame.midY)
                        .blendMode(.destinationOut)
                        .id(cutoutID)
                        .animation(focusLightAnimation, value: focusedID)
                }
                .compositingGroup()
                if let focusShade, focusShade.opacity > 0 {
                    Rectangle()
                        .fill(focusShade.color)
                        .frame(width: focusedFrame.width, height: focusedFrame.height)
                        .position(x: focusedFrame.midX, y: focusedFrame.midY)
                        .id(lightID)
                        .animation(focusLightAnimation, value: focusedID)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

struct TerminalCanvas: View {
    static func focusLightAnimation(animated: Bool) -> Animation? {
        animated ? Theme.Motion.glide(Theme.Motion.focus) : nil
    }

    static func focusShadeAnimation(animated: Bool) -> Animation? {
        animated ? Theme.Motion.glide(Theme.Motion.selection) : nil
    }

    /// 选中分屏保留主题原色。蒙层盖在内容上方，让显式 ANSI 色块也随失焦淡化。
    static func terminalSplitMask(layout: CGRect, frames: [UUID: CGRect], focusedID: UUID?,
                                  isDark: Bool, isContrastProtected: Bool, animation: Animation?) -> some View {
        let opacity = isContrastProtected ? 0.025 : (isDark ? 0.11 : 0.04)
        return SplitFocusBackdrop(
            isSplit: frames.count > 1,
            layout: layout,
            focusedFrame: focusedID.flatMap { frames[$0] },
            focusedID: focusedID,
            recessFill: Color.black.opacity(opacity),
            focusLightAnimation: animation,
            cutoutID: "terminal.splitFocusCutout"
        )
        .zIndex(4.5)
    }

    @Environment(\.windowChrome) private var chrome
    @Environment(\.isShellTransparent) private var isShellTransparent
    @Environment(\.workspaceTitlebarLeadingInset) private var titlebarLeadingInset
    @Environment(\.accessibilityReduceMotion) private var isMotionReduced
    @Environment(\.accessibilityReduceTransparency) private var isTransparencyReduced
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @ObservedObject private var themePreferences = TerminalThemePreferences.shared
    @ObservedObject private var find = TerminalFind.shared
    var dropRelay: CanvasDropRelay
    var interfaceIsDark: Bool
    @State private var completedCommandToggle: Int?
    @State private var commandToggleTabID: UUID?
    @State private var commandWidthDrag: (id: UUID, start: CGFloat, width: CGFloat)?
    /// `id` is the dragged divider, `split` the split it resizes (a detached segment gets its own split).
    /// A drag lays out from these values and reaches the model only when it ends.
    @State private var ratioDrag: (id: UUID, split: UUID, start: CGFloat, ratio: CGFloat)?
    /// Last on-screen content rect per tab. Hidden tabs keep this size/position so Ghostty
    /// does not resize the PTY to 1×1 (which reflows scrollback and jumps the cursor).
    @State private var lastContentFrame: [UUID: CGRect] = [:]
    /// 上一帧的分屏树。结构或叶子顺序变了就直接落位，只有纯切换焦点才滑移。
    @State private var focusLayoutSignature = ""

    /// 所有终端各有一条标题；搜索栏另行预留，通知浮在终端中央。
    static func headerHeight(for frame: CGRect, isFloating: Bool = false) -> CGFloat { ShellLayout.compactHeaderHeight }

    /// 分屏之间的 1pt 内部细缝。没有外框，也没有圆角。
    static func splitDividerFill(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06)
    }

    /// 把 SwiftUI 颜色收成 sRGB，供光影按底色明度取值。
    static func splitBackgroundRGB(_ color: Color) -> RGBColor {
        guard let resolved = NSColor(color).usingColorSpace(.sRGB) else {
            return RGBColor(red: 0, green: 0, blue: 0)
        }
        return RGBColor(red: resolved.redComponent, green: resolved.greenComponent, blue: resolved.blueComponent)
    }

    /// 非焦点压暗。纯黑压不下去时留空，纯白则加重压暗，暖色沿原色变深。
    static func splitRecessFill(background: RGBColor, isTransparencyReduced: Bool, isContrastIncreased: Bool) -> Color {
        TerminalCanvas.splitRecessShade(background: background, isTransparencyReduced: isTransparencyReduced, isContrastIncreased: isContrastIncreased).color
    }

    static func splitFocusShade(background: RGBColor, isTransparencyReduced: Bool, isContrastIncreased: Bool) -> SplitShade {
        let brightness = TerminalCanvas.perceivedBrightness(background)
        let isSolid = isTransparencyReduced || isContrastIncreased
        if brightness >= 0.97 {
            return SplitShade(red: 1, green: 1, blue: 1, opacity: 0)
        }
        if brightness <= 0.02 {
            return SplitShade(red: 1, green: 1, blue: 1, opacity: isSolid ? 0.18 : 0.12)
        }
        if TerminalCanvas.chroma(background) > 0.06 {
            let lifted = background.mixed(with: RGBColor(red: 1, green: 1, blue: 1), amount: isSolid ? 0.16 : 0.08)
            return SplitShade(red: lifted.red, green: lifted.green, blue: lifted.blue, opacity: isSolid ? 0.50 : 0.30)
        }
        let isDark = brightness < 0.5
        return SplitShade(red: 1, green: 1, blue: 1, opacity: isDark ? (isSolid ? 0.10 : 0.055) : (isSolid ? 0.62 : 0.46))
    }

    static func splitRecessShade(background: RGBColor, isTransparencyReduced: Bool, isContrastIncreased: Bool) -> SplitShade {
        let brightness = TerminalCanvas.perceivedBrightness(background)
        let isSolid = isTransparencyReduced || isContrastIncreased
        if brightness <= 0.02 {
            return SplitShade(red: 0, green: 0, blue: 0, opacity: 0)
        }
        if brightness >= 0.97 {
            return SplitShade(red: 0, green: 0, blue: 0, opacity: isSolid ? 0.10 : 0.07)
        }
        if TerminalCanvas.chroma(background) > 0.06 {
            let sunk = background.mixed(with: RGBColor(red: 0, green: 0, blue: 0), amount: isSolid ? 0.20 : 0.12)
            return SplitShade(red: sunk.red, green: sunk.green, blue: sunk.blue, opacity: isSolid ? 0.46 : 0.26)
        }
        let isDark = brightness < 0.5
        return SplitShade(red: 0, green: 0, blue: 0, opacity: isDark ? (isSolid ? 0.36 : 0.24) : (isSolid ? 0.07 : 0.036))
    }

    private static func perceivedBrightness(_ color: RGBColor) -> Double {
        0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue
    }

    private static func chroma(_ color: RGBColor) -> Double {
        max(color.red, color.green, color.blue) - min(color.red, color.green, color.blue)
    }

    var body: some View {
        GeometryReader { geo in
            let root = model.displayRoot(in: window).map { root in
                ratioDrag.map { PaneLayout.setRatio($0.split, to: $0.ratio, in: root) } ?? root
            }
            let bounds = CGRect(origin: .zero, size: geo.size)
            let commandTab = model.commandSidebarTab(in: window)
            let toggle = window.commandToggleRevision
            // 收展动画只属于发起它的会话，切换到别的终端立刻采用该终端自己的布局。
            let animating = !isMotionReduced && commandToggleTabID == commandTab?.id
                && completedCommandToggle != nil && completedCommandToggle != toggle
            let commandState = commandTab.flatMap { model.sharedCommandSidebar(for: $0.id) }
            let commandWidth = commandTab.map { tab in
                var state = commandState
                if animating && state == nil {
                    state = model.commandSidebars[tab.id]
                    state?.isExpanded = true
                }
                if let drag = commandWidthDrag, drag.id == tab.id { state?.width = drag.width }
                return Self.commandSidebarWidth(state, canvasWidth: bounds.width)
            } ?? 0
            let layout = Self.paneArea(bounds, commandSidebarWidth: commandWidth)
            let zoomed = model.zoomedPane(in: window)
            let frames = Self.paneFrames(root, zoomed: zoomed, in: layout)
            let dividers = Self.paneDividers(root, zoomed: zoomed, in: layout)
            let isSplit = frames.count > 1
            let layoutSignature = PaneLayout.focusMotionSignature(root)
            let focusedTabID = window.section == .terminals ? window.selectedTabID : nil
            let canAnimateFocusLight = PaneLayout.animatesFocusSlide(
                previousSignature: focusLayoutSignature,
                signature: layoutSignature,
                isSplit: isSplit,
                isDragging: ratioDrag != nil || commandWidthDrag != nil,
                isMotionReduced: isMotionReduced)
            let focusLightAnimation = Self.focusLightAnimation(animated: canAnimateFocusLight)
            let theme = TerminalThemePreferences.selected(isDark: interfaceIsDark)
            let paneHeaderHeight = Self.headerHeight(for: layout)
            let fallbackContent = Self.contentFrame(layout, headerHeight: 0)
            // Only this window's terminals get a view here. A terminal shown in another window
            // keeps its process; the registry hands the same view over when it moves.
            let shown = Set(model.sidebarOrder(in: window))
            let ownTabs = model.tabs.filter { $0.hasTerminal && shown.contains($0.id) }
            let liveIDs = Set(ownTabs.map(\.id))
            let _ = dropRelay.sync(frames: frames, model: model, window: window)
            ZStack(alignment: .topLeading) {
                // 背景由整窗统一绘制，分屏只在上方叠加焦点蒙层。
                Color.clear
                ForEach(ownTabs) { tab in
                    let content = frames[tab.id].map { Self.terminalContentFrame($0, isFloating: isShellTransparent, accessoryHeight: findBarInset(tab)) }
                    let drawn = content ?? lastContentFrame[tab.id] ?? fallbackContent
                    let visible = content != nil
                    let isSelected = window.selectedTabID == tab.id && window.section == .terminals
                    let cardHeader = paneHeaderHeight + findBarInset(tab)
                    SSHTerminalView(
                        sessionID: tab.sessionID,
                        alias: tab.alias ?? "",
                        directory: tab.isLocal ? tab.directory : nil,
                        remoteDirectory: tab.remoteDirectory,
                        environment: ShellIntegrationEnvironment.merged(model.launchEnvironment, overrides: tab.creationEnvironment),
                        dark: theme.isDark,
                        initialFontSize: tab.creationFontSize,
                        restoration: tab.restoration,
                        isPresented: visible && window.section == .terminals && !window.presentation.filesVisible,
                        isSelected: isSelected,
                        canFocus: {
                            window.selectedTabID == tab.id && window.section == .terminals &&
                                !window.presentation.filesVisible
                        },
                        holdsRestoredSSH: !tab.isLocal && tab.exited,
                        launchIntent: tab.launchIntent,
                        onHostUnavailable: { [weak owner = model, session = tab.sessionID] in
                            owner?.hostUnavailable(session)
                        },
                        permitsLaunch: { [weak owner = model, session = tab.sessionID] in
                            await owner?.sshConnections.permitsLaunch(session) == true
                        },
                        onSSHEvent: { [weak owner = model, session = tab.sessionID] event in
                            owner?.sshConnections.receive(event, for: session)
                        },
                        takeInitialInput: { model.takeInitialInput(for: tab.id) },
                        takeRemoteStartupCommand: { model.takeRemoteStartupCommand(for: tab.id) },
                        takeLocalStartupCommand: { model.takeLocalStartupCommand(for: tab.id) },
                        onExit: { code, lived in
                            guard model.tab(forSession: tab.sessionID) != nil else { return }
                            model.terminalDidExit(tab.id, code: code, lived: lived)
                        },
                        onClose: { model.closeTab(tab.id) },
                        onFocus: { model.notePaneFocused(tab.id, in: window) },
                        onSplit: { edge in model.duplicate(tab.id, edge: edge) },
                        onRevealFiles: { model.showFiles(for: tab.id, in: window) },
                        paneMenuItems: { TerminalPaneActions.items(tab: tab, model: model, window: window, includingFind: false) },
                        onFileDrop: { urls, zone in model.openDropped(urls, zone: zone, on: tab.id, in: window) },
                        canDropQuickCommand: { model.commandForDrop($0, on: tab.id, in: window) != nil },
                        onQuickCommandDrop: { model.runDroppedQuickCommand($0, on: tab.id, in: window) }
                    )
                    .id(tab.sessionID)
                    .frame(
                        width: max(drawn.width, 1),
                        height: max(drawn.height, 1)
                    )
                    .padding(.top, cardHeader)
                    .clipped()
                    .environment(\.windowChrome, chrome)
                    .position(
                        x: drawn.midX,
                        y: drawn.midY - cardHeader / 2
                    )
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
                    .zIndex(visible ? 1 : 0)
                    .onChange(of: content) { _, newContent in
                        guard let newContent else { return }
                        lastContentFrame[tab.id] = newContent
                    }
                    .onAppear {
                        if let content {
                            lastContentFrame[tab.id] = content
                        }
                    }
                }
                ForEach(model.tabs.filter { !$0.content.isTerminal && frames[$0.id] != nil }) { tab in
                    if let frame = frames[tab.id] {
                        let content = ShellLayout.contentFrame(frame, isFloating: isShellTransparent)
                        PaneContentView(model: model, window: window, tab: tab)
                            .frame(width: content.width, height: content.height)
                            .modifier(FloatingContentSurface())
                            .environment(\.windowChrome, chrome)
                            .position(x: content.midX, y: content.midY)
                            .zIndex(1)
                    }
                }
                ForEach(model.tabs.filter { frames[$0.id] != nil }) { tab in
                    if let frame = frames[tab.id] {
                        let isDimmed = isSplit && focusedTabID != tab.id
                        paneChromeView(tab, frame: ShellLayout.contentFrame(frame, isFloating: isShellTransparent),
                                       headerHeight: tab.hasTerminal ? paneHeaderHeight : 0,
                                       isDimmed: isDimmed)
                    }
                }
                TerminalCanvas.terminalSplitMask(
                    layout: layout, frames: frames, focusedID: focusedTabID, isDark: theme.isDark,
                    isContrastProtected: isTransparencyReduced || contrast == .increased, animation: focusLightAnimation)
                ForEach(dividers) { divider in
                    dividerControl(divider, in: layout)
                }
                if let commandTab, commandWidth > 0 {
                    commandSidebar(commandTab, width: commandWidth, in: bounds, isSplit: isSplit,
                                   isExpanded: commandState != nil, isAnimated: animating)
                }
            }
            .overlay {
                PaneDropCatcher(relay: dropRelay, chrome: chrome)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .allowsHitTesting(false)
            }
            .onChange(of: commandTab?.id, initial: true) { _, id in
                commandToggleTabID = id
                completedCommandToggle = toggle
            }
            // 极窄窗口与减弱动态效果下可能没有右栏视图，直接结束本次收展。
            .onChange(of: commandWidth == 0 ? toggle : nil) { _, skipped in
                if let skipped { completedCommandToggle = skipped }
            }
            .onAppear { focusLayoutSignature = layoutSignature }
            .onChange(of: layoutSignature) { _, next in focusLayoutSignature = next }
            .onChange(of: liveIDs) { _, ids in
                lastContentFrame = lastContentFrame.filter { ids.contains($0.key) }
            }
        }
    }

    private func dividerControl(_ divider: PaneDivider, in layout: CGRect) -> some View {
        let vertical = divider.axis == .vertical
        return PaneDividerHandle(
            vertical: vertical,
            onHover: { _ in },
            onDragChanged: { delta in
                if ratioDrag?.id != divider.id {
                    let start = currentRatio(divider.splitID)
                    var split = divider.splitID
                    if let segment = divider.segment,
                       let detached = model.detachDividerSegment(segment, of: divider.splitID, in: layout) {
                        split = detached
                    }
                    ratioDrag = (divider.id, split, start, start)
                }
                guard let drag = ratioDrag else { return }
                guard divider.span > 1 else { return }
                ratioDrag?.ratio = drag.start + delta / divider.span
            },
            onDragEnded: {
                if let drag = ratioDrag, drag.ratio != drag.start { model.setSplitRatio(drag.split, to: drag.ratio) }
                ratioDrag = nil
            },
            onDoubleClick: {
                var split = divider.splitID
                if let segment = divider.segment,
                   let detached = model.detachDividerSegment(segment, of: divider.splitID, in: layout) {
                    split = detached
                }
                model.evenOutSplit(split)
            }
        )
        .frame(width: divider.frame.width, height: divider.frame.height)
        .offset(x: divider.frame.minX, y: divider.frame.minY)
        .zIndex(5)
    }

    private func currentRatio(_ id: UUID) -> CGFloat {
        func find(_ node: PaneNode) -> CGFloat? {
            guard case .split(let split) = node else { return nil }
            if split.id == id { return split.ratio }
            if let leading = find(split.leading) {
                return leading
            }
            return find(split.trailing)
        }
        for panel in model.workspaces.flatMap(\.panels) {
            if let ratio = find(panel.layout) {
                return ratio
            }
        }
        return 0.5
    }

    @ViewBuilder
    private func paneChromeView(
        _ tab: TerminalTab,
        frame: CGRect,
        headerHeight: CGFloat,
        isDimmed: Bool
    ) -> some View {
        let theme = TerminalThemePreferences.selected(isDark: interfaceIsDark)
        let paneChrome = themedPaneChrome(theme)
        if tab.hasTerminal && headerHeight > 0 {
            terminalHeader(tab, chrome: paneChrome, isDimmed: isDimmed)
                // SSH 可能在面板打开后才首次报告目录。
                .onChange(of: tab.remoteDirectory != nil, initial: true) { _, _ in
                    model.expandCommandSidebarIfNeeded(for: tab)
                }
                .padding(.horizontal, frame.minY < 1 && frame.minX < 1 ? titlebarLeadingInset : 0)
                .frame(width: frame.width, height: headerHeight)
                .background(WindowDragArea().accessibilityHidden(true))
                .clipped()
                .environment(\.windowChrome, paneChrome)
                .environment(\.colorScheme, paneChrome.isDark ? .dark : .light)
                .position(x: frame.midX, y: frame.minY + headerHeight / 2)
                .zIndex(4)
        }
        // 查找栏与输入框同时就位，输入首字符时文字和光标已经可见。
        let isFinding = find.openSessionIDs.contains(tab.sessionID)
        ZStack {
            if isFinding, let findState = find.states[tab.sessionID] {
                TerminalFindBar(state: findState, onFocus: { model.notePaneFocused(tab.id, in: window) })
                    .environment(\.windowChrome, paneChrome)
                    .environment(\.colorScheme, paneChrome.isDark ? .dark : .light)
                    .transition(.identity)
            }
        }
        .frame(width: frame.width, height: Theme.PaneStyle.findBarHeight)
        .clipped()
        .allowsHitTesting(isFinding)
        .position(x: frame.midX, y: frame.minY + headerHeight + Theme.PaneStyle.findBarHeight / 2)
        .zIndex(4)
    }

    /// 整个分屏共用的命令栏，占画布最右一列，内容跟着当前终端走。
    @ViewBuilder
    private func commandSidebar(_ tab: TerminalTab, width: CGFloat, in bounds: CGRect, isSplit: Bool,
                                isExpanded: Bool, isAnimated: Bool) -> some View {
        let paneChrome = themedPaneChrome(TerminalThemePreferences.selected(isDark: interfaceIsDark))
        QuickCommandSidebar(model: model, window: window, tabID: tab.id,
                            targetTitle: isSplit ? numberedPaneTitle(tab) : nil)
            // 换终端时重建，选中的命令、拷贝提示和键盘焦点都回到新终端自己的状态。
            .id(tab.id)
            .environment(\.windowChrome, paneChrome)
            .environment(\.colorScheme, paneChrome.isDark ? .dark : .light)
            .frame(width: width, height: bounds.height)
            .modifier(SidebarReveal(isExpanded: isExpanded, edge: .trailing, isAnimated: isAnimated,
                                    toggle: window.commandToggleRevision, completed: $completedCommandToggle))
            .clipped()
            .position(x: bounds.maxX - width / 2, y: bounds.midY)
            .zIndex(3)
        PaneDividerHandle(vertical: true, onHover: { _ in }, onDragChanged: { delta in
            if commandWidthDrag?.id != tab.id { commandWidthDrag = (tab.id, width, width) }
            guard let drag = commandWidthDrag else { return }
            commandWidthDrag?.width = min(SheetLayout.terminalCommandSidebarMaximumWidth,
                                          max(SheetLayout.terminalCommandSidebarMinimumWidth, drag.start - delta))
        }, onDragEnded: {
            if let drag = commandWidthDrag, drag.width != drag.start {
                model.updateSharedCommandSidebar(for: drag.id) { $0.width = drag.width }
            }
            commandWidthDrag = nil
        }, onDoubleClick: {
            model.updateSharedCommandSidebar(for: tab.id) { $0.width = SheetLayout.terminalCommandSidebarWidth }
        })
        .frame(width: 8, height: bounds.height)
        .position(x: bounds.maxX - width, y: bounds.midY)
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
        .accessibilityLabel("Resize Quick Commands")
        .zIndex(5)
    }

    private func themedPaneChrome(_ theme: TerminalThemeDescriptor) -> WindowChrome {
        theme.palette.paneChrome
    }

    private func terminalHeader(_ tab: TerminalTab, chrome: WindowChrome, isDimmed: Bool) -> some View {
        HStack(spacing: Theme.Space.s) {
            Text(verbatim: numberedPaneTitle(tab))
                .font(Theme.Font.paneTitle)
                .fontWeight(.semibold)
                .lineLimit(1).truncationMode(.middle)
            if let path = TerminalPaneActions.workingDirectory(of: tab) {
                Text(verbatim: tab.isLocal ? LocalTerminal.displayPath(path) : path)
                    .font(Theme.Font.rowMeta).foregroundStyle(chrome.secondary)
                    .lineLimit(1).truncationMode(.middle).help(path)
            }
            RemoteTitleStatus(tab: tab)
        }
        .frame(maxHeight: .infinity)
        .overlay {
            TabDragHandle(
                onClick: { _, _ in model.notePaneFocused(tab.id, in: window) },
                onBegan: { dropRelay.dragBegan(tab.id, fromPane: true) },
                onMoved: { dropRelay.dragMoved(windowPoint: $0) },
                onEnded: { dropRelay.dragEnded(windowPoint: $0) },
                onSecondaryClick: { TerminalPaneActions.showContext(tab: tab, model: model, window: window) },
                freezesWindow: true
            ).accessibilityHidden(true)
        }
        .foregroundStyle(isDimmed ? chrome.secondary : chrome.text)
        .padding(.horizontal, Theme.Space.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    /// 搜索栏仍预留空间；右下角通知不再改变终端尺寸或滚动位置。
    private func findBarInset(_ tab: TerminalTab) -> CGFloat {
        find.openSessionIDs.contains(tab.sessionID) ? Theme.PaneStyle.findBarHeight : 0
    }

    private func numberedPaneTitle(_ tab: TerminalTab) -> String {
        guard let number = model.paneNumber(for: tab.id, in: window) else { return paneTitle(tab) }
        return "\(number)-\(paneTitle(tab))"
    }

    private func paneTitle(_ tab: TerminalTab) -> String {
        if let title = tab.contentTitle {
            return title
        }
        if tab.isLocal, let directory = tab.directory {
            if isShellTransparent {
                let name = (directory as NSString).lastPathComponent
                return directory == FileManager.default.homeDirectoryForCurrentUser.path || name.isEmpty
                    ? String(localized: "This Mac") : name
            }
            return LocalTerminal.displayPath(directory)
        }
        return tab.alias ?? ""
    }

}

/// Alias, address, and user for a remote host. The directory path for a local terminal.
@MainActor
func copySessionInfo(_ tab: TerminalTab, model: AppModel) {
    let text: String
    if case .preview(let path) = tab.content {
        text = path
    } else if tab.isLocal {
        text = tab.directory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    } else if let alias = tab.alias {
        let copied = model.host(alias)?.connectionCopyText ?? ""
        if copied.isEmpty {
            text = alias
        } else {
            text = copied
        }
    } else {
        text = ""
    }
    guard !text.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

extension TerminalCanvas {
    /// 先确定整张浮动卡片，再预留内部标题、搜索及连接状态区域。
    static func terminalContentFrame(_ frame: CGRect, isFloating: Bool, accessoryHeight: CGFloat = 0) -> CGRect {
        Self.contentFrame(ShellLayout.contentFrame(frame, isFloating: isFloating),
                          headerHeight: Self.headerHeight(for: frame, isFloating: isFloating) + accessoryHeight)
    }

    /// 命令栏占画布最右一列，分屏在剩下的区域里排布，与命令栏直接相接。
    static func paneArea(_ bounds: CGRect, commandSidebarWidth: CGFloat) -> CGRect {
        guard commandSidebarWidth > 0 else { return bounds }
        var area = bounds
        area.size.width = max(1, bounds.width - commandSidebarWidth)
        return area
    }

    static func commandSidebarWidth(_ state: TerminalCommandSidebarState?, canvasWidth: CGFloat) -> CGFloat {
        guard let state, state.isExpanded else { return 0 }
        let available = canvasWidth - SheetLayout.terminalMinimumContentWidth
        // 窗口太窄时临时让出正文空间，放大后恢复，不改变展开状态。
        guard available >= SheetLayout.terminalCommandSidebarMinimumWidth else { return 0 }
        return min(max(state.width, SheetLayout.terminalCommandSidebarMinimumWidth),
                   SheetLayout.terminalCommandSidebarMaximumWidth, available)
    }

    /// A zoomed pane takes the whole area. The other panes get no frame, so their terminals stay
    /// alive, hidden at their last size, like any tab that is not shown.
    static func paneFrames(_ root: PaneNode?, zoomed: UUID?, in layout: CGRect) -> [UUID: CGRect] {
        if let zoomed {
            return [zoomed: layout]
        }
        guard let root else { return [:] }
        return ShellLayout.paneFrames(of: root, in: layout)
    }

    static func paneDividers(_ root: PaneNode?, zoomed: UUID?, in layout: CGRect) -> [PaneDivider] {
        if zoomed != nil {
            return []
        }
        guard let root else { return [] }
        return PaneLayout.dividers(of: root, in: layout)
    }

    static func contentFrame(_ frame: CGRect, headerHeight: CGFloat) -> CGRect {
        CGRect(
            x: frame.minX,
            y: frame.minY + headerHeight,
            width: frame.width,
            height: max(frame.height - headerHeight, 1)
        )
    }
}

/// Grab area of a divider between panes. Reports hover and the drag distance in points
/// (rightward / downward positive), and keeps the resize cursor while over it or dragging.
struct PaneDividerHandle: NSViewRepresentable {
    var vertical: Bool
    var onHover: (Bool) -> Void
    var onDragChanged: (CGFloat) -> Void
    var onDragEnded: () -> Void
    var onDoubleClick: () -> Void

    func makeNSView(context: Context) -> PaneDividerView {
        PaneDividerView()
    }

    func updateNSView(_ view: PaneDividerView, context: Context) {
        view.vertical = vertical
        view.onHover = onHover
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        view.onDoubleClick = onDoubleClick
        view.window?.invalidateCursorRects(for: view)
    }
}

final class PaneDividerView: NSView {
    var vertical = true
    var onHover: (Bool) -> Void = { _ in }
    var onDragChanged: (CGFloat) -> Void = { _ in }
    var onDragEnded: () -> Void = {}
    var onDoubleClick: () -> Void = {}

    private var cursor: NSCursor {
        if vertical {
            return NSCursor.resizeLeftRight
        }
        return NSCursor.resizeUpDown
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: cursor)
    }

    override func layout() {
        super.layout()
        window?.invalidateCursorRects(for: self)
    }

    override func cursorUpdate(with event: NSEvent) {
        cursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        claimCursor()
        onHover(true)
    }

    /// The terminal under the grab area gets the same moves and resets its own cursor,
    /// so set ours again after it has run.
    override func mouseMoved(with event: NSEvent) {
        claimCursor()
    }

    private func claimCursor() {
        cursor.set()
        DispatchQueue.main.async {
            self.cursor.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        onHover(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            onDoubleClick()
            return
        }
        let start = event.locationInWindow
        var resizingTerminals: [TerminalHostView] = []
        func terminalHosts(in view: NSView) -> [TerminalHostView] {
            guard !view.isHidden else { return [] }
            if let host = view as? TerminalHostView { return [host] }
            return view.subviews.flatMap { terminalHosts(in: $0) }
        }
        defer {
            window.contentView?.layoutSubtreeIfNeeded()
            resizingTerminals.forEach { $0.endDividerResize() }
        }
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: 3600,
            mode: .eventTracking
        ) { event, stop in
            guard let event else {
                stop.pointee = true
                return
            }
            self.cursor.set()
            if event.type == .leftMouseUp {
                self.onDragEnded()
                stop.pointee = true
                return
            }
            let point = event.locationInWindow
            if resizingTerminals.isEmpty, let content = window.contentView {
                resizingTerminals = terminalHosts(in: content)
                resizingTerminals.forEach { $0.beginDividerResize() }
            }
            if self.vertical {
                self.onDragChanged(point.x - start.x)
            } else {
                // Window coordinates grow upward; the layout grows downward.
                self.onDragChanged(start.y - point.y)
            }
        }
    }
}
