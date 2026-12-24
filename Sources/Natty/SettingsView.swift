import AppKit
import SwiftUI

enum SettingsLayout {
    static let windowMinimumSize = CGSize(width: SheetLayout.settings, height: SheetLayout.settingsBodyHeight)
    static let windowDefaultSize = CGSize(width: 1280, height: 820)
    static let sidebarWidthKey = "settings.sidebarWidth"
    static let pageHeaderHeight: CGFloat = 76
    static let pageTitleSize: CGFloat = 28
    static let contentMaxWidth: CGFloat = 960
    static let sectionSpacing: CGFloat = Theme.Space.xl
    static let cardRadius: CGFloat = Theme.Radius.card
    static let stackedRowBreakpoint: CGFloat = 560
    static let rowMinimumHeight: CGFloat = 44
    static let configurationHelpWidth: CGFloat = 320
    /// One page row in the left navigation.
    static let navRowHeight: CGFloat = 40
    /// One segment of the appearance-mode control.
    static let segmentHeight: CGFloat = 28
    /// Font preview box; fixed so the card does not jump while the size slider moves.
    static let fontPreviewHeight: CGFloat = 96
    /// Advanced snippet editor.
    /// Read-only view of the configuration Ghostty is running with.
    static let renderedConfigHeight: CGFloat = 260
    /// Control column on the right of a `SettingsRow`: sliders, segmented pickers, menus.
    static let rowControlWidth: CGFloat = 320
    /// Current value printed after a slider, e.g. "80%".
    static let valueLabelWidth: CGFloat = 64
    /// Key-combination field on the Shortcuts page; wide enough for "⌃⌥⇧⌘←" and "按下快捷键…".
    static let shortcutRecorderWidth: CGFloat = 150
    static let shortcutRecorderHeight: CGFloat = 26
    /// Per-row "restore default" button, kept in place even when hidden so the fields stay aligned.
    static let shortcutResetButtonSize: CGFloat = 22
    /// Search field above the shortcut cards, the height of a regular push button row.
    static let shortcutSearchHeight: CGFloat = 32
    static let integrationTitleSize: CGFloat = 14
    static let integrationStatusSize: CGFloat = 10
    static let integrationAppColumn: CGFloat = 150
    static let integrationChoiceColumn: CGFloat = 112
    static let integrationHeaderHeight: CGFloat = 38
    static let integrationRowHeight: CGFloat = 58
    static let integrationIconSize: CGFloat = 22
    static let themeGridSpacing: CGFloat = 16
    static let themeGridFocusInset: CGFloat = 3
    static let themeMinimumWidth: CGFloat = 264
    static let themeMaximumWidth: CGFloat = 288
    static let themePreviewAspectRatio: CGFloat = 3.0 / 2
    static func themeColumnCount(width: CGFloat) -> Int {
        let availableWidth = width - 2 * (Theme.Space.xl + themeGridFocusInset)
        return min(4, max(1, Int((availableWidth + themeGridSpacing) / (themeMinimumWidth + themeGridSpacing))))
    }
}

private enum SettingsPage: String, CaseIterable, Identifiable {
    case appearance
    case gradient
    case font
    case terminal
    case shortcuts
    case systemIntegration
    case about

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .appearance: "Appearance"
        case .gradient: "Gradient"
        case .font: "Font"
        case .terminal: "Terminal"
        case .shortcuts: "Hotkeys"
        case .systemIntegration: "System Integration"
        case .about: "About"
        }
    }
}

/// 设置分组直接排在统一底壳上，用标题和间距区分。
struct SettingsCard<Content: View, Accessory: View>: View {
    @Environment(\.windowChrome) private var chrome
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content
    @ViewBuilder let accessory: () -> Accessory

    init(
        _ title: LocalizedStringKey,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.title = title
        self.content = content
        self.accessory = accessory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.s) {
                Text(title)
                    .font(Theme.Font.sectionTitle)
                    .foregroundStyle(chrome.text)
                Spacer(minLength: Theme.Space.s)
                accessory()
            }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SettingsCard where Accessory == EmptyView {
    init(_ title: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.init(title, content: content, accessory: { EmptyView() })
    }
}

struct SettingsView: View {
    @ObservedObject private var appearanceDriver = AppearanceDriver.shared
    @Environment(\.isShellTransparent) private var isShellTransparent
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedPage: SettingsPage = .appearance
    @State private var pageContentBounds: [SettingsPage: CGRect] = [:]
    @FocusState private var focusedPage: SettingsPage?
    @AppStorage(SettingsLayout.sidebarWidthKey) private var savedSidebarWidth: Double = SidebarLayout.defaultWidth
    @AppStorage(TerminalAppearance.storageKey) private var appearanceRaw = TerminalAppearance.system.rawValue
    @WorkspaceGradientPreference private var gradientStyle
    @AppStorage(TerminalFontSettings.familyKey) private var fontFamily = TerminalDefaults.defaultFontFamily
    @AppStorage(TerminalFontSettings.sizeKey) private var fontSize = TerminalDefaults.defaultFontSize

    private var chrome: WindowChrome { WindowChrome.workspace(isDark: appearanceDriver.isDark) }
    private var sidebarChrome: WindowChrome { chrome }
    private let onRestart: () -> Void

    init(onRestart: @escaping () -> Void) {
        self.onRestart = onRestart
    }

    private var appearance: TerminalAppearance {
        TerminalAppearance(rawValue: appearanceRaw) ?? .system
    }

    private var fontFamilies: [String] {
        TerminalFontSettings.availableFamilies()
    }

    private var fontFamilyOptions: [(String, String)] {
        var options = fontFamilies.map { ($0, $0) }
        if !fontFamilies.contains(fontFamily) {
            options.append((fontFamily, String(format: String(localized: "%@ (Not installed)"), fontFamily)))
        }
        return options
    }

    var body: some View {
        let isGradientVisible = gradientStyle != .solid
        NativeSidebarSplit(
            isDividerHidden: true,
            dividerWidth: 0,
            usesSystemSidebarMaterial: false,
            toolbarIdentifier: "settings.navigationSplit",
            width: CGFloat(savedSidebarWidth),
            minimumWidth: SidebarLayout.minWidth, maximumWidth: SidebarLayout.maxWidth,
            defaultWidth: SidebarLayout.defaultWidth,
            onWidthChange: { savedSidebarWidth = Double($0) }
        ) {
            VStack(spacing: 0) {
                WindowDragArea()
                    .frame(height: isShellTransparent ? ShellLayout.compactTitlebarHeight : Theme.PaneStyle.titlebarHeight)
                settingsNavigation
            }
                .background(TerminalCardFill(color: isGradientVisible ? .clear : sidebarChrome.sidebarBackground))
                .clipped()
                .ignoresSafeArea(edges: .top)
                .environment(\.windowChrome, sidebarChrome)
                .environment(\.isShellTransparent, isShellTransparent)
                .preferredColorScheme(colorScheme)
                    .tint(chrome.accent).font(Theme.Font.body)
        } detail: {
            VStack(spacing: 0) {
                HStack {
                    Text(selectedPage.title)
                        .font(.system(size: SettingsLayout.pageTitleSize, weight: .semibold))
                        .foregroundStyle(chrome.text)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("settings.section.\(selectedPage.rawValue)")
                    Spacer()
                    if selectedPage == .appearance {
                        RestorePageDefaultsButton {
                            restoreAppearancePageDefaults()
                        }
                        .accessibilityIdentifier("themes.reset")
                    } else if selectedPage == .gradient {
                        RestorePageDefaultsButton {
                            gradientStyle = WorkspaceGradient.defaultStyle(isDark: appearanceDriver.isDark)
                        }
                        .accessibilityIdentifier("gradients.reset")
                    }
                }
                .padding(.leading, pageContentBounds[selectedPage]?.minX ?? Theme.Space.xl)
                .padding(.trailing, Theme.Space.xl)
                .frame(height: SettingsLayout.pageHeaderHeight)
                .background(WindowDragArea())
                settingsContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: "settings.detail")
            .background(TerminalCardFill(color: isGradientVisible ? .clear : chrome.readingBackground))
            .clipped()
            .ignoresSafeArea(edges: .top)
            // 原生分栏各有独立的 hosting root，材质和配色须传给所有设置卡片。
            .environment(\.workspaceGradientStyle, gradientStyle)
            .environment(\.windowChrome, chrome)
            .environment(\.isShellTransparent, isShellTransparent)
            .preferredColorScheme(colorScheme)
                    .tint(chrome.accent).font(Theme.Font.body)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            WorkspaceBackdrop(chrome: chrome, style: gradientStyle)
        }
        .background(ScrollBarAccessibilitySuppressor())

        .onAppear {
            GhosttyRuntime.applyTerminalSettings()
        }
        .onChange(of: selectedPage) { old, new in
            if old == .shortcuts && new != .shortcuts {
                ShortcutRecorder.shared.stop()
            }
        }
    }

    private var settingsNavigation: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Settings")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(sidebarChrome.text)
                .padding(.horizontal, Theme.Space.l)
                .padding(.top, Theme.Space.xs)
                .padding(.bottom, Theme.Space.l)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(SettingsPage.allCases) { page in
                        SettingsNavigationRow(
                            title: page.title,
                            isSelected: selectedPage == page,
                            isKeyboardFocused: focusedPage == page
                        ) {
                            // 鼠标选中使用主选中纯色块；键盘导航保留独立的焦点提示。
                            focusedPage = nil
                            selectedPage = page
                        }
                        .focusable()
                        .focusEffectDisabled()
                        .focused($focusedPage, equals: page)
                        .onKeyPress(keys: [.space, .return]) { _ in
                            selectedPage = page
                            return .handled
                        }
                        .accessibilityLabel(Text(page.title))
                        .accessibilityAddTraits(selectedPage == page ? .isSelected : [])
                        .accessibilityIdentifier("settings.navigation.\(page.rawValue)")
                        .padding(.horizontal, Theme.Space.s)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.clear)
    }

    private var settingsContent: some View {
        // 分类只显示当前页；稳定保留其他页，切换不会清空搜索、配置草稿或预览。
        ZStack(alignment: .topLeading) {
            ForEach(SettingsPage.allCases) { page in
                Group {
                    if page == .appearance || page == .gradient {
                        settingsPage(page)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("settings.content.\(page.rawValue)")
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView(showsIndicators: false) {
                                settingsPage(page)
                                    .frame(maxWidth: SettingsLayout.contentMaxWidth, alignment: .leading)
                                    .onGeometryChange(for: CGRect.self) { geometry in
                                        let frame = geometry.frame(in: .named("settings.detail"))
                                        return CGRect(x: frame.minX, y: 0, width: frame.width, height: 0)
                                    } action: { bounds in
                                        // 标题与操作栏跟随表单的真实边界。
                                        pageContentBounds[page] = bounds
                                    }
                                    .padding(Theme.Space.xl)
                                    .frame(maxWidth: .infinity)
                                    .id(page)
                            }
                            .scrollIndicators(.never)
                            .accessibilityIdentifier("settings.content.\(page.rawValue)")
                            .onChange(of: selectedPage) { _, selected in
                                if selected == page { proxy.scrollTo(page, anchor: .top) }
                            }
                        }
                    }
                }
                .opacity(selectedPage == page ? 1 : 0)
                .allowsHitTesting(selectedPage == page)
                .disabled(selectedPage != page)
                .accessibilityHidden(selectedPage != page)
                .zIndex(selectedPage == page ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func settingsPage(_ page: SettingsPage) -> some View {
        Group {
            switch page {
            case .appearance:
                appearancePage
            case .gradient:
                if selectedPage == .gradient {
                    TerminalGradientSettingsPage(style: $gradientStyle)
                }
            case .font:
                fontPage
            case .terminal:
                TerminalSettingsPage()
            case .shortcuts:
                ShortcutsSettingsPage()
            case .systemIntegration:
                SystemIntegrationSettingsPage()
            case .about:
                AppUpdateSettingsPage(onRestart: onRestart)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var appearancePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard("Appearance Mode") { appearanceModeControl }
                .padding(.horizontal, Theme.Space.xl)
                .padding(.top, Theme.Space.xl)

            TerminalThemeSettingsPage(gradientStyle: gradientStyle)
        }
    }

    private func restoreAppearancePageDefaults() {
        guard TerminalThemePreferences.shared.reset() else { return }
        appearanceRaw = TerminalAppearance.system.rawValue
        AppearanceDriver.shared.selectPreset(AppTheme.defaultPreset)
        GhosttyRuntime.applyTerminalSettings()
    }

    private var fontPage: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            fontFamilyCard
            RestorePageDefaultsButton {
                restoreFontPageDefaults()
            }
        }
    }

    private var fontFamilyCard: some View {
        SettingsCard("Terminal Font") {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                SettingsRow("Font", showsSeparator: true) {
                    FamilyPicker(value: $fontFamily, options: fontFamilyOptions)
                }

                SettingsRow("Size") {
                    HStack(spacing: Theme.Space.s) {
                        FamilySlider(
                            value: $fontSize,
                            range: TerminalDefaults.minFontSize...TerminalDefaults.maxFontSize,
                            step: 1
                        )
                        Text(String(format: String(localized: "%lld px"), Int(fontSize.rounded())))
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(chrome.secondary)
                            .frame(width: SettingsLayout.valueLabelWidth, alignment: .trailing)
                    }
                }

                fontPreview

            }
            .onChange(of: fontFamily) { _, _ in
                GhosttyRuntime.applyTerminalSettings()
            }
            .onChange(of: fontSize) { _, newValue in
                let clamped = min(max(newValue, TerminalDefaults.minFontSize), TerminalDefaults.maxFontSize)
                if clamped != newValue {
                    fontSize = clamped
                }
                GhosttyRuntime.applyTerminalSettings()
            }
        }
    }

    private func restoreFontPageDefaults() {
        let defaults = TerminalSettings.defaults
        fontFamily = defaults.fontFamily
        fontSize = defaults.fontSize
        GhosttyRuntime.applyTerminalSettings()
    }

    /// Sample text in the chosen font, drawn with the terminal's own colors: plain text, then
    /// prompt-like tokens in accent / success / warning / danger.
    private var fontPreview: some View {
        Group {
            if let font = TerminalFontSettings.previewFont(family: fontFamily, size: CGFloat(fontSize)) {
                fontPreviewText.font(Font(font))
            } else {
                Text("This font is not installed. The terminal is using a fallback font. Choose an installed font to preview it.")
                    .font(Theme.Font.body)
                    .foregroundStyle(chrome.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: SettingsLayout.fontPreviewHeight, alignment: .leading)
        .padding(.horizontal, Theme.Space.m)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(chrome.gradientControlFill(for: gradientStyle) ?? chrome.background)
        )
    }

    private var fontPreviewText: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Ghostty 你好 abc 0123456789 -> =>")
                .foregroundStyle(chrome.text)
            HStack(spacing: 0) {
                Text(verbatim: "developer@mac ~").foregroundStyle(chrome.accent)
                Text(verbatim: "  ✔ 200").foregroundStyle(chrome.success)
                Text(verbatim: "  ⚠ 302").foregroundStyle(chrome.warning)
                Text(verbatim: "  ✘ 500").foregroundStyle(chrome.danger)
            }
        }
        .lineLimit(1)
    }

    /// Follow System / Light / Dark as one segmented control. Picking a segment applies at once, as before.
    private var appearanceModeControl: some View {
        HStack(spacing: 2) {
            ForEach(TerminalAppearance.allCases) { mode in
                appearanceSegment(mode)
            }
        }
        .padding(3)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(chrome.gradientControlFill(for: gradientStyle) ?? chrome.trackFill)
        )
    }

    private func appearanceSegment(_ mode: TerminalAppearance) -> some View {
        AppearanceModeSegment(
            title: mode.title,
            symbol: SettingsView.appearanceSymbol(mode),
            isSelected: appearance == mode
        ) {
            appearanceRaw = mode.rawValue
            AppearanceDriver.shared.reapply()
        }
    }

    private static func appearanceSymbol(_ mode: TerminalAppearance) -> String {
        switch mode {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

}

private struct SettingsNavigationRow: View {
    let title: LocalizedStringKey
    let isSelected: Bool
    let isKeyboardFocused: Bool
    let action: () -> Void
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var isHovered = false

    var body: some View {
        let isActive = controlActiveState != .inactive
        let rowChrome = chrome.categoryRowChrome(isSelected: isSelected, isActive: isActive)
        Button(action: action) {
            Text(title)
                .font(Theme.Font.row.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(rowChrome.text)
                .lineLimit(1)
                .padding(.horizontal, Theme.Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: SettingsLayout.navRowHeight)
                .background(
                    RowHighlight(isSelected: isSelected, fill: isSelected ? chrome.categorySelection(isActive: isActive)
                                 : (isHovered || isKeyboardFocused ? chrome.hoverFill : Color.clear),
                                 shape: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous),
                                 isKeyboardTarget: isKeyboardFocused)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(FamilyButtonStyle(showsFocusRing: false))
        .onHover { isHovered = $0 }
    }
}

private struct AppearanceModeSegment: View {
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
            HStack(spacing: Theme.Space.xs + 2) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? rowChrome.text : (isHovered ? chrome.text : chrome.trackText))
            .padding(.horizontal, Theme.Space.m)
            .frame(height: SettingsLayout.segmentHeight)
            .background(
                RowHighlight(isSelected: isSelected, fill: isSelected ? chrome.categorySelection(isActive: isActive)
                             : (isHovered ? chrome.hoverFill : Color.clear),
                             shape: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyButtonStyle())
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SettingsWindowRoot: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var appearanceDriver = AppearanceDriver.shared
    @AppStorage(TerminalAppearance.storageKey) private var appearanceRaw = TerminalAppearance.system.rawValue

    var body: some View {
        SettingsView(onRestart: { model.requestRestart() })
            .environment(\.isShellTransparent, appearanceDriver.isShellTransparent)
            .preferredColorScheme(appearanceDriver.interfaceColorScheme)
            .frame(minWidth: SettingsLayout.windowMinimumSize.width, minHeight: SettingsLayout.windowMinimumSize.height)
            .ignoresSafeArea(edges: .top)
            .onAppear { appearanceDriver.reapply() }
            .onChange(of: appearanceRaw) { _, _ in appearanceDriver.reapply() }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    static let windowID = NSUserInterfaceItemIdentifier("settings")
    private(set) var window: NSWindow?
    private weak var model: AppModel?
    private weak var owner: NSWindow?

    func show(model: AppModel) {
        self.model = model
        let activeMain = NSApp.keyWindow?.identifier == MainWindowManager.windowID ? NSApp.keyWindow : nil
        owner = activeMain ?? MainWindowManager.shared.window(for: model.mainWindow) ?? owner
        let settings = window ?? makeWindow(model: model)
        let isOpening = !settings.isVisible
        window = settings
        present(settings)
        if isOpening {
            // 打开时不自动聚焦首个分类；用户按 Tab 后再显示键盘焦点。
            settings.makeFirstResponder(nil)
        }
    }

    func attachIfVisible(to mainWindow: NSWindow) {
        owner = mainWindow
        guard let settings = window, settings.isVisible else { return }
        attach(settings, to: mainWindow)
    }

    func detach(from mainWindow: NSWindow) {
        guard let settings = window, settings.parent === mainWindow else { return }
        mainWindow.removeChildWindow(settings)
    }

    private func present(_ settings: NSWindow) {
        if let owner, owner.isVisible, !owner.isMiniaturized {
            attach(settings, to: owner)
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            settings.makeKeyAndOrderFront(nil)
        } else {
            settings.parent?.removeChildWindow(settings)
            MainWindowManager.bringToActiveSpace(settings)
        }
    }

    private func attach(_ settings: NSWindow, to parent: NSWindow) {
        guard settings !== parent, parent.isVisible, !parent.isMiniaturized else { return }
        if settings.parent !== parent {
            settings.parent?.removeChildWindow(settings)
            settings.collectionBehavior.remove(.moveToActiveSpace)
            parent.addChildWindow(settings, ordered: .above)
        }
    }

    private func makeWindow(model: AppModel) -> NSWindow {
        let host = NSHostingController(rootView: SettingsWindowRoot(model: model))
        host.sizingOptions = [.minSize]
        let settings = NSWindow(contentViewController: host)
        settings.identifier = Self.windowID
        settings.title = String(localized: "Settings")
        settings.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        settings.titlebarAppearsTransparent = true
        settings.titleVisibility = .hidden
        settings.titlebarSeparatorStyle = .none
        settings.tabbingMode = .disallowed
        settings.collectionBehavior.formUnion([.fullScreenAuxiliary, .fullScreenDisallowsTiling, .auxiliary])
        settings.standardWindowButton(.zoomButton)?.isEnabled = false
        settings.standardWindowButton(.zoomButton)?.isHidden = true
        settings.standardWindowButton(.miniaturizeButton)?.isHidden = true
        settings.isMovable = true
        settings.isRestorable = false
        settings.isReleasedWhenClosed = false
        settings.delegate = self
        settings.contentMinSize = SettingsLayout.windowMinimumSize
        settings.setContentSize(SettingsLayout.windowDefaultSize)
        if let visible = (owner?.screen ?? NSScreen.main)?.visibleFrame {
            let anchor = owner?.frame ?? visible
            var frame = settings.frame
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = min(max(anchor.midX - frame.width / 2, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(anchor.midY - frame.height / 2, visible.minY), visible.maxY - frame.height)
            settings.setFrame(frame, display: false)
        }
        return settings
    }

    func windowWillClose(_ notification: Notification) {
        if let settings = notification.object as? NSWindow {
            settings.parent?.removeChildWindow(settings)
        }
        ShortcutRecorder.shared.stop()
        guard model?.isQuitting != true, let owner, owner.isVisible else { return }
        owner.makeKeyAndOrderFront(nil)
        FocusedTerminal.shared.refresh()
    }
}
