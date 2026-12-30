import AppKit
import SwiftUI

/// 只有底色参与过渡。键盘巡览和拖放落点即时显示，行本身始终留在原位。
struct RowHighlight: View {
    @Environment(\.accessibilityReduceMotion) private var isMotionReduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.windowChrome) private var chrome
    let isSelected: Bool
    let fill: Color
    var shape = RoundedRectangle(cornerRadius: Theme.Radius.control)
    var isKeyboardTarget = false

    private var pointerFeedback: Bool {
        guard !isMotionReduced, !isKeyboardTarget else { return false }
        switch NSApp?.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .mouseMoved, .mouseEntered, .mouseExited: return true
        default: return false
        }
    }

    var body: some View {
        let animate = pointerFeedback
        let hoverDuration = fill == .clear ? Theme.Motion.rowExit : Theme.Motion.rowEnter
        shape.fill(fill)
            .animation(animate && !isSelected ? Theme.Motion.glide(hoverDuration) : nil, value: fill == .clear)
            // 选中底色立即到位，仅让少量强调色退去，首帧即可读。
            .overlay {
                if isSelected && !isMotionReduced && !isKeyboardTarget {
                    shape.fill(chrome.accent)
                        .keyframeAnimator(initialValue: animate ? 0.06 : 0, repeating: false) { view, tint in
                            view.opacity(tint)
                        } keyframes: { _ in
                            LinearKeyframe(0, duration: Theme.Motion.selection)
                        }
                }
            }
            .overlay {
                if isKeyboardTarget || (isSelected && contrast == .increased) {
                    shape.strokeBorder(isKeyboardTarget ? chrome.focus : chrome.secondary,
                                       lineWidth: isKeyboardTarget ? 2 : 1)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

enum Theme {
    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static func hex(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha
        )
    }

    static let sidebarRowTitle = SwiftUI.Font.system(size: 14, weight: .medium)
    static let sidebarRowMeta = Theme.Font.rowMeta

    /// Type scale shared by the sidebar, pane headers, and sheets.
    enum Font {
        /// 本机、远程等上级分类，用字重和留白区分列表层级。
        static let sidebarCategory = SwiftUI.Font.system(size: 13, weight: .semibold)
        /// Sidebar section and workspace header labels.
        static let sidebarSection = SwiftUI.Font.system(size: 12, weight: .semibold)
        /// One sidebar row (host alias or local path).
        static let row = SwiftUI.Font.system(size: 14)
        /// Secondary line under a row, or a small status label.
        static let rowMeta = SwiftUI.Font.system(size: 12)
        /// Pane title bar above each terminal; monospaced so paths align with the terminal.
        static let paneTitle = SwiftUI.Font.system(size: 12, weight: .medium, design: .monospaced)
        static let floatingPaneTitle = SwiftUI.Font.system(size: 12)
        /// Section headline inside settings and sheets.
        static let sectionTitle = SwiftUI.Font.system(size: 14, weight: .semibold)
        /// Default body text.
        static let body = SwiftUI.Font.system(size: 14)
        /// Headline of an empty state ("No open terminals").
        static let emptyTitle = SwiftUI.Font.system(size: 17, weight: .semibold)
        /// Large SF Symbol above an empty-state headline.
        static let emptySymbol = SwiftUI.Font.system(size: 40)
    }

    /// Spacing steps. Use these instead of ad-hoc padding values.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// Corner radii, from a selected row up to a card.
    enum Radius {
        static let tag: CGFloat = 3
        static let row: CGFloat = 8
        static let control: CGFloat = 6
        static let card: CGFloat = 10
    }

    /// 工作区动效只改变呈现，不延后选择或键盘焦点。
    enum Motion {
        static let hover = 0.100
        static let press = 0.045
        static let release = 0.120
        static let rowEnter = 0.085
        static let rowExit = 0.032
        static let selection = 0.120
        static let expand = 0.180
        static let collapse = 0.145
        static let sidebar = 0.200
        static let focus = 0.235

        static func glide(_ duration: TimeInterval) -> Animation {
            .timingCurve(0.21, 0.78, 0.26, 1, duration: duration)
        }
    }

    /// 主窗口的共用排版尺寸。
    enum DefaultLayout {
        static let toolInset: CGFloat = 16
        static let commandTextHeight: CGFloat = 18
        static let iconWidth: CGFloat = 20
        static let badgeHeight: CGFloat = 22
    }

    enum Control {
        static let height: CGFloat = 32
        static let compactHeight: CGFloat = 28
    }

    /// 原生通栏内的标签、分支和操作按钮共用尺寸。
    enum Toolbar {
        static let height = Control.compactHeight
        static let textSize: CGFloat = 13
        static let iconFont = SwiftUI.Font.system(size: 13, weight: .medium)
        /// 右侧工具组前预留终端边界的留白，分支不能占用侧栏顶部。
        static let sectionInset = Space.l
    }

    /// Geometry of the title bar and status banner above each terminal pane.
    enum PaneStyle {
        /// Divider line between panes, at rest and while hovered or dragged.
        static let dividerActiveLineWidth: CGFloat = 2
        /// Height of the system title bar band; the traffic lights sit centered in it.
        /// A lone pane gets a strip this tall instead of a title bar, and the sidebar header matches it.
        static let titlebarHeight: CGFloat = 32
        /// Strip above a lone pane. Shorter than the title bar band so the terminal starts close under the title.
        static let stripHeight: CGFloat = 26
        /// Vertical center of the traffic lights from the window top; the lone pane's title sits on it.
        static let trafficLightCenterY: CGFloat = 16
        /// Kept free on both sides of the lone pane's centered title, so it never runs under the zoom button.
        static let stripTitleInset: CGFloat = 40
        /// Title bar of each pane in a split. Dragging the title text merges panes; the terminal starts right below.
        static let headerHeight: CGFloat = 28
        static let titlebarAccessoryInset: CGFloat = 44
        /// Icon size next to the pane title (reconnecting / disconnected).
        static let statusIconSize: CGFloat = 11
        /// ⌘F find bar, under the title bar.
        static let findBarHeight: CGFloat = 36
        /// Query field inside the find bar.
        static let findFieldHeight: CGFloat = 28
        static let findFieldMaxWidth: CGFloat = 280
        /// Hit area of the previous / next / close buttons in the find bar.
        static let findButtonSize: CGFloat = 28
        /// Magnifying glass and button symbols in the find bar.
        static let findIconSize: CGFloat = 12
        static let bellFlashDuration: Double = 0.6
        /// OSC 9;4 progress bar along the bottom of the title bar (or of the lone pane's strip).
        static let progressBarHeight: CGFloat = 2
        static let progressFadeDuration: Double = 0.3
        /// Indeterminate progress: a segment this share of the width sweeps back and forth.
        static let progressSweepWidthRatio: CGFloat = 0.25
        static let progressSweepDuration: Double = 1.2
        /// URL shown bottom left while the pointer is over a link.
        static let linkBannerFontSize: CGFloat = 11
        /// The banner never takes more than this share of the terminal's width.
        static let linkBannerMaxWidthRatio: CGFloat = 0.75
        static let dropHighlightFillOpacity: Double = 0.08
        /// Hit area of a button in the title bar (the zoom mark).
        static let headerButtonSize: CGFloat = 20
    }

    /// Dot colors for a host alias that is open more than once. No red: red means a broken connection.
    static let duplicateHostMarks: [Color] = [
        dynamic(hex(0x0052D9), hex(0x366EF4)),
        dynamic(hex(0xE37318), hex(0xE37318)),
        dynamic(hex(0x2BA471), hex(0x2BA471)),
        dynamic(hex(0x8E56DD), hex(0xAD75FE)),
        dynamic(hex(0x029CD4), hex(0x029CD4)),
        dynamic(hex(0xC9489B), hex(0xE06CB8)),
    ]

    static func duplicateHostMark(_ index: Int) -> Color {
        let palette = Theme.duplicateHostMarks
        let wrapped = ((index % palette.count) + palette.count) % palette.count
        return palette[wrapped]
    }

}

/// 保留旧偏好的读取边界；已移除的配色统一回到系统外观。
enum AppThemePreset: String, CaseIterable, Identifiable {
    case system
    var id: String { rawValue }
}

/// 在指定外观下解析系统颜色，避免预览和终端误用当前窗口的浅深色。
enum SystemTheme {
    static func appearance(isDark: Bool) -> NSAppearance {
        let isHighContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        return NSAppearance(named: isHighContrast
            ? (isDark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
            : (isDark ? .darkAqua : .aqua))!
    }

    static func resolved(_ color: NSColor, isDark: Bool) -> NSColor {
        var resolved: NSColor!
        SystemTheme.appearance(isDark: isDark).performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)!
        }
        return resolved
    }

    static func color(_ color: NSColor, isDark: Bool) -> Color {
        Color(nsColor: SystemTheme.resolved(color, isDark: isDark))
    }

    /// 终端配置只接受不透明 RGB；先将语义色的透明度合成到对应背景上。
    static func hex(_ color: NSColor, isDark: Bool, over background: NSColor = .textBackgroundColor) -> String {
        let value = SystemTheme.resolved(color, isDark: isDark)
        let base = SystemTheme.resolved(background, isDark: isDark)
        let alpha = value.alphaComponent
        let channels = [
            value.redComponent * alpha + base.redComponent * (1 - alpha),
            value.greenComponent * alpha + base.greenComponent * (1 - alpha),
            value.blueComponent * alpha + base.blueComponent * (1 - alpha),
        ]
        return channels.map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
    }
}

/// 窗口和终端共用系统语义色；旧主题偏好不参与取色。
enum AppTheme {
    static let storageKey = "appearance.preset"
    static let defaultPreset: AppThemePreset = .system

    static func stored(defaults: UserDefaults = .standard) -> AppThemePreset {
        AppThemePreset(rawValue: defaults.string(forKey: AppTheme.storageKey) ?? "") ?? AppTheme.defaultPreset
    }

    static var id: String { AppTheme.stored().rawValue }

    struct Colors {
        let background: String
        let foreground: String
        let secondary: String
        let accent: String
        let selection: String
        let hover: String
        let border: String
        let outline: String
        let ansi: [String]

        func color(_ hex: String) -> Color { RGBColor(ghosttyHex: hex)!.color }
    }

    /// 聚焦保持实色底板；失焦使用轻微灰阶色差，文字和 ANSI 色保持清晰。
    static func terminalPaneBackground(isDark: Bool, isFocused: Bool,
                                       preset: AppThemePreset = AppTheme.stored()) -> RGBColor {
        let colors = AppTheme.colors(isDark: isDark, preset: preset)
        let base = RGBColor(ghosttyHex: colors.background)!
        guard !isFocused else { return base }
        // 系统窗口底色可能与终端底色完全相同，直接混合侧栏色无法区分分屏。
        let neutral = RGBColor(ghosttyHex: isDark ? "FFFFFF" : "000000")!
        return base.mixed(with: neutral, amount: isDark ? 0.06 : 0.05)
    }

    static var light: Colors { AppTheme.colors(isDark: false) }
    static var dark: Colors { AppTheme.colors(isDark: true) }

    static func colors(isDark: Bool, preset: AppThemePreset = AppTheme.stored()) -> Colors {
        return Colors(
            background: SystemTheme.hex(.textBackgroundColor, isDark: isDark),
            foreground: SystemTheme.hex(.textColor, isDark: isDark),
            secondary: SystemTheme.hex(.secondaryLabelColor, isDark: isDark),
            accent: SystemTheme.hex(.controlAccentColor, isDark: isDark),
            selection: SystemTheme.hex(.selectedTextBackgroundColor, isDark: isDark),
            hover: SystemTheme.hex(.controlColor, isDark: isDark),
            border: SystemTheme.hex(.separatorColor, isDark: isDark),
            outline: SystemTheme.hex(.keyboardFocusIndicatorColor, isDark: isDark),
            // ANSI 也用于 TUI 背景；黑白槽位保留本义，避免 htop 表头与功能键浅底浅字。
            ansi: isDark
                ? ["1B1B1B", "E58D96", "9DCEA8", "D8C18B", "96B9DE", "C2A2D5", "8AC9C6", "B8B8B8",
                   "B8B8B8", "F3A4AC", "B4DFBB", "EAD5A4", "B0CDED", "D6BBE5", "A5DEDA", "E3EDF2"]
                : ["000000", "A54450", "4F7F61", "80601E", "0064E1", "79557F", "437E87", "D9D9D9",
                   "666666", "B13E50", "3D714F", "846116", "0064E1", "845183", "26737C", "FFFFFF"]
        )
    }

}

/// 所有窗口共用当前预设，终端读取同一组底色、文字和强调色。
struct WindowChrome: Equatable {
    /// 由外观驱动统一刷新；键表示浅／深色偏好槽位，值可有不同的实际明暗。
    static var themeOverrides: [Bool: WindowChrome] = [:]
    let isDark: Bool
    let isSystem: Bool
    var isThemeTinted = false
    var terminalANSI: [String]?
    var readingBackground: Color { background }
    var background: Color
    var sidebarBackground: Color
    var auxiliarySidebarBackground: Color
    var elevated: Color
    var text: Color
    var secondary: Color
    var tertiary: Color
    var hairline: Color
    var accent: Color
    var accentFill: Color
    var selectionText: Color
    var panelHeader: Color
    var danger: Color
    var warning: Color
    var success: Color
    var accentHover: Color
    var accentActive: Color
    var focus: Color
    var selection: Color
    var lineStrong: Color
    var primarySelectionFill: Color
    var primarySelectionText: Color
    var primarySelectionIcon: Color { primarySelectionText }
    var primarySelectionSecondary: Color
    var secondarySelectionFill: Color
    var secondarySelectionText: Color
    var secondarySelectionIcon: Color
    var secondarySelectionSecondary: Color
    var tertiarySelectionFill: Color
    var tertiarySelectionText: Color
    var tertiarySelectionIcon: Color
    var tertiarySelectionSecondary: Color
    var inactiveSelectionFill: Color
    var inactiveSelectionText: Color
    var inactiveSelectionSecondary: Color
    var trackFill: Color
    var trackText: Color

    /// 通知保留系统中性底色，浅色下比窗口标题背景更轻，深色下仍有清楚的层次。
    var notificationBackground: Color {
        Color(nsColor: NSColor(background).blended(withFraction: 0.35, of: NSColor(panelHeader)) ?? NSColor(background))
    }

    var hoverFill: Color { elevated }

    func categorySelection(isActive: Bool) -> Color {
        isActive ? primarySelectionFill : (isThemeTinted ? tertiarySelectionFill : secondarySelectionFill)
    }

    func sessionSelection(isActive: Bool) -> Color {
        isActive ? secondarySelectionFill : (isThemeTinted ? primarySelectionFill : tertiarySelectionFill)
    }

    func auxiliarySelection(isActive: Bool) -> Color {
        isActive ? tertiarySelectionFill : inactiveSelectionFill
    }

    func categoryRowChrome(isSelected: Bool, isActive: Bool) -> WindowChrome {
        guard isSelected else { return self }
        if isThemeTinted && !isActive {
            return selectedRow(text: tertiarySelectionIcon, secondary: tertiarySelectionSecondary)
        }
        return isActive ? selectedRow(text: primarySelectionText, secondary: primarySelectionSecondary)
            : selectedRow(text: secondarySelectionIcon, secondary: secondarySelectionSecondary)
    }

    func sessionRowChrome(isSelected: Bool, isActive: Bool) -> WindowChrome {
        guard isSelected else { return self }
        if isThemeTinted && !isActive {
            return selectedRow(text: primarySelectionText, secondary: primarySelectionSecondary)
        }
        return isActive ? selectedRow(text: secondarySelectionText, secondary: secondarySelectionSecondary, accent: secondarySelectionIcon)
            : selectedRow(text: tertiarySelectionText, secondary: tertiarySelectionSecondary, accent: tertiarySelectionIcon)
    }

    func auxiliaryRowChrome(isSelected: Bool, isActive: Bool) -> WindowChrome {
        guard isSelected else { return self }
        return isActive ? selectedRow(text: tertiarySelectionText, secondary: tertiarySelectionSecondary)
            : selectedRow(text: inactiveSelectionText, secondary: inactiveSelectionSecondary)
    }

    private func selectedRow(text: Color, secondary: Color, accent: Color? = nil) -> WindowChrome {
        var row = self
        row.text = text
        row.secondary = secondary
        row.tertiary = row.secondary
        row.accent = accent ?? row.text
        row.danger = row.text
        row.warning = row.text
        row.success = row.text
        return row
    }

    var inactiveIcon: Color { secondary }

    /// 实心控件根据系统强调色选择清晰的黑字或白字。
    func filledForeground(on fill: Color) -> Color {
        let resolved = NSColor(fill).usingColorSpace(.sRGB)!
        let background = RGBColor(red: resolved.redComponent, green: resolved.greenComponent, blue: resolved.blueComponent)
        let black = RGBColor(red: 0, green: 0, blue: 0)
        let white = RGBColor(red: 1, green: 1, blue: 1)
        return black.contrastRatio(with: background) >= white.contrastRatio(with: background) ? .black : .white
    }

    static func resolve(isDark: Bool) -> WindowChrome {
        WindowChrome.themeOverrides[isDark] ?? WindowChrome(isDark: isDark, preset: AppTheme.stored())
    }

    init(isDark: Bool, preset: AppThemePreset = AppTheme.stored()) {
        self.isDark = isDark
        isSystem = preset == .system
        background = SystemTheme.color(.textBackgroundColor, isDark: isDark)
        // 新系统上窗口底色与文本底色相同；页底色在部分环境下是半透明灰，侧栏只能自行合成不透明的异色。
        let readingBackground = SystemTheme.resolved(.textBackgroundColor, isDark: isDark)
        sidebarBackground = Color(nsColor: readingBackground.blended(withFraction: 0.02,
                                                                     of: isDark ? .white : .black)!)
        auxiliarySidebarBackground = Color(nsColor: readingBackground.blended(withFraction: 0.012,
                                                                              of: isDark ? .white : .black)!)
        elevated = SystemTheme.color(.controlColor, isDark: isDark)
        text = SystemTheme.color(.labelColor, isDark: isDark)
        secondary = SystemTheme.color(.secondaryLabelColor, isDark: isDark)
        tertiary = SystemTheme.color(.tertiaryLabelColor, isDark: isDark)
        hairline = SystemTheme.color(.separatorColor, isDark: isDark)
        accent = SystemTheme.color(.controlAccentColor, isDark: isDark)
        accentFill = SystemTheme.color(.selectedTextBackgroundColor, isDark: isDark)
        selectionText = SystemTheme.color(.selectedTextColor, isDark: isDark)
        panelHeader = SystemTheme.color(.windowBackgroundColor, isDark: isDark)
        danger = SystemTheme.color(.systemRed, isDark: isDark)
        warning = SystemTheme.color(.systemOrange, isDark: isDark)
        success = SystemTheme.color(.systemGreen, isDark: isDark)
        accentHover = accent.opacity(0.88)
        accentActive = accent.opacity(0.76)
        focus = SystemTheme.color(.keyboardFocusIndicatorColor, isDark: isDark)
        selection = accentFill
        lineStrong = SystemTheme.color(.controlTextColor, isDark: isDark)
        primarySelectionFill = SystemTheme.color(.selectedContentBackgroundColor, isDark: isDark)
        primarySelectionText = SystemTheme.color(.alternateSelectedControlTextColor, isDark: isDark)
        primarySelectionSecondary = primarySelectionText
        secondarySelectionFill = accentFill
        secondarySelectionText = selectionText
        secondarySelectionIcon = secondarySelectionText
        secondarySelectionSecondary = secondary
        inactiveSelectionFill = SystemTheme.color(.unemphasizedSelectedContentBackgroundColor, isDark: isDark)
        inactiveSelectionText = SystemTheme.color(.unemphasizedSelectedTextColor, isDark: isDark)
        inactiveSelectionSecondary = inactiveSelectionText
        tertiarySelectionFill = inactiveSelectionFill
        tertiarySelectionText = inactiveSelectionText
        tertiarySelectionIcon = tertiarySelectionText
        tertiarySelectionSecondary = inactiveSelectionSecondary
        trackFill = elevated
        trackText = text

    }

}

struct RGBColor {
    var red: Double
    var green: Double
    var blue: Double

    var color: Color { Color(red: red, green: green, blue: blue) }

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(ghosttyHex raw: String) {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = Int(hex, radix: 16) else { return nil }
        red = Double((value >> 16) & 0xFF) / 255
        green = Double((value >> 8) & 0xFF) / 255
        blue = Double(value & 0xFF) / 255
    }

    func mixed(with other: RGBColor, amount: Double) -> RGBColor {
        RGBColor(
            red: red + (other.red - red) * amount,
            green: green + (other.green - green) * amount,
            blue: blue + (other.blue - blue) * amount
        )
    }

    /// WCAG relative luminance: sRGB channels linearized, then weighted.
    var relativeLuminance: Double {
        func linear(_ channel: Double) -> Double {
            if channel <= 0.04045 {
                return channel / 12.92
            }
            return pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio, from 1 (same color) to 21 (black on white).
    func contrastRatio(with other: RGBColor) -> Double {
        let lighter = max(relativeLuminance, other.relativeLuminance)
        let darker = min(relativeLuminance, other.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Nudges `color` 10% toward `target` until it reaches `minimum` contrast against `background`.
    /// Bounded so a target that itself lacks contrast cannot loop forever.
    static func ensureContrast(_ color: RGBColor, against background: RGBColor, toward target: RGBColor, minimum: Double) -> RGBColor {
        var adjusted = color
        var steps = 0
        while adjusted.contrastRatio(with: background) < minimum && steps < 30 {
            adjusted = adjusted.mixed(with: target, amount: 0.1)
            steps += 1
        }
        // 极端底色下，有限次混色后仍可能差一点才达到文字对比度。
        if adjusted.contrastRatio(with: background) < minimum {
            return target
        }
        return adjusted
    }

    struct HSV {
        var hue: Double
        var saturation: Double
        var value: Double
    }

    var hsv: HSV {
        let r = min(max(red, 0), 1)
        let g = min(max(green, 0), 1)
        let b = min(max(blue, 0), 1)
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let saturation = maxC > 0 ? delta / maxC : 0
        var hue = 0.0
        if delta > 0 {
            if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        return HSV(hue: hue, saturation: saturation, value: maxC)
    }

    init(hue: Double, saturation: Double, value: Double) {
        let h = ((hue.truncatingRemainder(dividingBy: 1)) + 1).truncatingRemainder(dividingBy: 1) * 6
        let s = min(max(saturation, 0), 1)
        let v = min(max(value, 0), 1)
        let c = v * s
        let x = c * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1))
        let m = v - c
        let (r, g, b): (Double, Double, Double)
        switch Int(floor(h)) % 6 {
        case 0: (r, g, b) = (c, x, 0)
        case 1: (r, g, b) = (x, c, 0)
        case 2: (r, g, b) = (0, c, x)
        case 3: (r, g, b) = (0, x, c)
        case 4: (r, g, b) = (x, 0, c)
        default: (r, g, b) = (c, 0, x)
        }
        self.init(red: r + m, green: g + m, blue: b + m)
    }
}

private struct WindowChromeKey: EnvironmentKey {
    static let defaultValue = WindowChrome(isDark: false)
}

extension EnvironmentValues {
    var windowChrome: WindowChrome {
        get { self[WindowChromeKey.self] }
        set { self[WindowChromeKey.self] = newValue }
    }
}

struct CompactToolbarLabelStyle: LabelStyle {
    var compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
            if !compact { configuration.title }
        }
    }
}

extension Color {
    init?(ghosttyHex raw: String) {
        guard let rgb = RGBColor(ghosttyHex: raw) else { return nil }
        self = rgb.color
    }
}
