import AppKit
import GhosttyTerminal
import SwiftUI

extension WindowChrome {
    /// 工作区与设置沿用聚焦终端的底色和整窗渐变。
    @MainActor static func workspace(isDark: Bool) -> WindowChrome {
        TerminalThemePreferences.selected(isDark: isDark).palette.workspaceChrome
    }
}

/// 预览与实际终端共用配色，避免两处各自猜测主题颜色。
struct TerminalThemeColors: Equatable {
    let background: String
    let foreground: String
    let cursor: String
    let cursorText: String
    let selection: String
    let selectionText: String
    let ansi: [String]

    /// 与 Ghostty list-themes 的明暗筛选一致，不使用 WCAG 的线性化亮度。
    var isDark: Bool {
        let rgb = RGBColor(ghosttyHex: background)!
        return 0.2126 * rgb.red + 0.7152 * rgb.green + 0.0722 * rgb.blue < 0.5
    }

    var configuration: TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withBackground("#" + background)
            builder.withForeground("#" + foreground)
            builder.withCursorColor("#" + cursor)
            builder.withCursorText("#" + cursorText)
            builder.withSelectionBackground("#" + selection)
            builder.withSelectionForeground("#" + selectionText)
            for (index, color) in ansi.enumerated() {
                builder.withPalette(index, color: "#" + color)
            }
        }
    }

    /// 窗口底层渐变取当前主题的蓝、紫、青槽位。
    var gradientColors: [RGBColor] {
        let base = RGBColor(ghosttyHex: background)!
        func tint(_ index: Int, amount: Double) -> RGBColor {
            let accent = RGBColor(ghosttyHex: ansi[index])!
            return base.mixed(with: accent, amount: amount)
        }
        return [tint(4, amount: isDark ? 0.55 : 0.30),
                tint(5, amount: isDark ? 0.35 : 0.18),
                tint(5, amount: isDark ? 0.65 : 0.35),
                tint(6, amount: isDark ? 0.55 : 0.30)]
    }

    /// 模拟整窗左上角渐变与 58% 终端卡片叠层后的实际渲染底板。
    var effectiveBackdrop: RGBColor {
        let base = RGBColor(ghosttyHex: background)!
        let ansi4 = RGBColor(ghosttyHex: ansi[4])!
        let grad0 = base.mixed(with: ansi4, amount: isDark ? 0.55 : 0.30)
        let under = base.mixed(with: grad0, amount: isDark ? 0.45 : 0.80)
        return under.mixed(with: base, amount: 0.58)
    }

    /// 优先取 ANSI 4 作为主题种子色；低饱和槽位时回退首个高饱和 ANSI 色。
    var themeSeed: (color: RGBColor, isChromatic: Bool) {
        let primary = RGBColor(ghosttyHex: ansi[4])!
        if primary.hsv.saturation >= 0.20 {
            return (primary, true)
        }
        for index in [12, 6, 14, 5, 13, 2, 10, 3, 11, 1, 9] {
            let candidate = RGBColor(ghosttyHex: ansi[index])!
            if candidate.hsv.saturation >= 0.25 {
                return (candidate, true)
            }
        }
        return (primary, false)
    }

    private struct SelectionTokens {
        let seed: RGBColor
        let primaryFill: RGBColor
        let primaryText: RGBColor
        let primarySecondary: RGBColor
        let secondaryFill: RGBColor
        let secondaryText: RGBColor
        let secondarySecondary: RGBColor
        let inactiveFill: RGBColor
        let inactiveText: RGBColor
        let inactiveSecondary: RGBColor
        let hoverFill: RGBColor
        let trackFill: RGBColor
    }

    /// 基于真实底色与渐变叠层底板推导四级无描边纯色块与配套文字。
    private func selectionTokens(base: RGBColor, backdrop: RGBColor) -> SelectionTokens {
        let black = RGBColor(red: 0, green: 0, blue: 0)
        let white = RGBColor(red: 1, green: 1, blue: 1)
        let target = black.contrastRatio(with: base) > white.contrastRatio(with: base) ? black : white
        let themeText = RGBColor(ghosttyHex: foreground)!
        let (seed, isChromatic) = themeSeed
        func bestText(on surface: RGBColor) -> RGBColor {
            black.contrastRatio(with: surface) >= white.contrastRatio(with: surface) ? black : white
        }

        // 1. 主选中实心色块（强焦点区）
        var primaryFill: RGBColor
        var primaryText: RGBColor
        if isChromatic {
            let hsv = seed.hsv
            let saturation = max(hsv.saturation, 0.50)
            let value = isDark
                ? min(max(hsv.value, 0.58), 0.70)
                : min(max(hsv.value, 0.68), 0.76)
            var candidate = RGBColor(hue: hsv.hue, saturation: saturation, value: value)
            var darkSteps = 0
            while white.contrastRatio(with: candidate) < 4.6 && darkSteps < 60 {
                candidate = candidate.mixed(with: black, amount: 0.05)
                darkSteps += 1
            }
            if candidate.contrastRatio(with: base) >= 2.2 && candidate.contrastRatio(with: backdrop) >= 1.85 {
                primaryFill = candidate
                primaryText = white
            } else {
                var pushed = seed
                var pushSteps = 0
                while (pushed.contrastRatio(with: base) < 2.6 || pushed.contrastRatio(with: backdrop) < 2.1) && pushSteps < 60 {
                    pushed = pushed.mixed(with: target, amount: 0.06)
                    pushSteps += 1
                }
                primaryFill = pushed
                primaryText = bestText(on: primaryFill)
            }
        } else {
            var pushed = base
            var pushSteps = 0
            while (pushed.contrastRatio(with: base) < 3.0 || pushed.contrastRatio(with: backdrop) < 2.4) && pushSteps < 60 {
                pushed = pushed.mixed(with: target, amount: 0.06)
                pushSteps += 1
            }
            primaryFill = pushed
            primaryText = bestText(on: primaryFill)
        }
        var primaryFallbackSteps = 0
        while (primaryFill.contrastRatio(with: base) < 2.0 || primaryFill.contrastRatio(with: backdrop) < 1.7) && primaryFallbackSteps < 60 {
            primaryFill = primaryFill.mixed(with: target, amount: 0.06)
            primaryFallbackSteps += 1
        }
        if primaryText.contrastRatio(with: primaryFill) < 4.5 {
            primaryText = bestText(on: primaryFill)
        }
        let primarySecondary = RGBColor.ensureContrast(
            primaryText.mixed(with: primaryFill, amount: 0.16),
            against: primaryFill, toward: primaryText, minimum: 4.5
        )

        // 2. 次级饱满柔色块（顶栏导航、右侧命令栏、命令/文件列表、主机选择器）
        let vivid: RGBColor
        if isChromatic {
            let hsv = seed.hsv
            vivid = RGBColor(
                hue: hsv.hue,
                saturation: max(hsv.saturation, isDark ? 0.52 : 0.58),
                value: max(hsv.value, isDark ? 0.82 : 0.88)
            )
        } else {
            vivid = target
        }
        let initialSoftAmount = isChromatic ? (isDark ? 0.44 : 0.34) : (isDark ? 0.28 : 0.22)
        var softFill = base.mixed(with: vivid, amount: initialSoftAmount)
        let targetSoftBase = isDark ? 1.95 : 1.62
        let targetSoftBackdrop = isDark ? 1.65 : 1.42
        var softSteps = 0
        while (softFill.contrastRatio(with: base) < targetSoftBase || softFill.contrastRatio(with: backdrop) < targetSoftBackdrop) && softSteps < 25 {
            if isChromatic {
                var hsv = softFill.hsv
                if isDark {
                    if hsv.value < 0.98 {
                        hsv.value = min(1.0, hsv.value + 0.035)
                        hsv.saturation = max(hsv.saturation, 0.35)
                        softFill = RGBColor(hue: hsv.hue, saturation: hsv.saturation, value: hsv.value)
                    } else {
                        softFill = softFill.mixed(with: target, amount: 0.06)
                    }
                } else {
                    if hsv.value > 0.22 {
                        hsv.value = max(0.18, hsv.value - 0.035)
                        hsv.saturation = max(hsv.saturation, 0.40)
                        softFill = RGBColor(hue: hsv.hue, saturation: hsv.saturation, value: hsv.value)
                    } else {
                        softFill = softFill.mixed(with: target, amount: 0.06)
                    }
                }
            } else {
                softFill = softFill.mixed(with: target, amount: 0.06)
            }
            softSteps += 1
        }
        var softFallbackSteps = 0
        while (softFill.contrastRatio(with: base) < 1.80 || softFill.contrastRatio(with: backdrop) < 1.55) && softFallbackSteps < 50 {
            softFill = softFill.mixed(with: target, amount: 0.06)
            softFallbackSteps += 1
        }
        let softTarget = bestText(on: softFill)
        let softTinted = isChromatic ? softTarget.mixed(with: seed, amount: 0.20) : softTarget
        var secondaryText = RGBColor.ensureContrast(softTinted, against: softFill, toward: softTarget, minimum: 5.5)
        if secondaryText.contrastRatio(with: softFill) < 4.5 {
            secondaryText = softTarget
        }
        let secondarySecondary = RGBColor.ensureContrast(
            secondaryText.mixed(with: softFill, amount: 0.20),
            against: softFill, toward: softTarget, minimum: 4.5
        )

        // 3. 失焦主题柔色块（失焦时保留主题色相，不退化为纯灰）
        var inactiveFill = base.mixed(with: softFill, amount: 0.58)
        let minInactiveBase = isDark ? 1.32 : 1.20
        var inactiveSteps = 0
        while inactiveFill.contrastRatio(with: base) < minInactiveBase && inactiveSteps < 40 {
            if inactiveSteps < 10 && softFill.contrastRatio(with: base) > inactiveFill.contrastRatio(with: base) {
                inactiveFill = inactiveFill.mixed(with: softFill, amount: 0.12)
            } else {
                inactiveFill = inactiveFill.mixed(with: target, amount: 0.05)
            }
            inactiveSteps += 1
        }
        let inactiveTarget = bestText(on: inactiveFill)
        let inactiveText = RGBColor.ensureContrast(themeText, against: inactiveFill, toward: inactiveTarget, minimum: 4.5)
        let inactiveSecondary = RGBColor.ensureContrast(
            inactiveText.mixed(with: inactiveFill, amount: 0.22),
            against: inactiveFill, toward: inactiveTarget, minimum: 4.5
        )

        // 4. 悬停色块与凹槽轨道（轻于失焦选中，但仍保留主题色相）
        let hoverFill = base.mixed(with: softFill, amount: isDark ? 0.30 : 0.24)
        let trackFill = base.mixed(with: softFill, amount: isDark ? 0.38 : 0.30)

        return SelectionTokens(
            seed: seed,
            primaryFill: primaryFill,
            primaryText: primaryText,
            primarySecondary: primarySecondary,
            secondaryFill: softFill,
            secondaryText: secondaryText,
            secondarySecondary: secondarySecondary,
            inactiveFill: inactiveFill,
            inactiveText: inactiveText,
            inactiveSecondary: inactiveSecondary,
            hoverFill: hoverFill,
            trackFill: trackFill
        )
    }

    /// 主题卡片和实际工作区都用同一套终端底色与外框渐变。
    var workspaceChrome: WindowChrome {
        var chrome = paneChrome
        chrome.gradientColors = gradientColors.map(\.color)
        return chrome
    }

    /// 标题、侧栏、搜索和命令栏保留终端原色，并按真实底板动态推导四级纯色块。
    var paneChrome: WindowChrome {
        var chrome = applicationChrome()
        let base = RGBColor(ghosttyHex: background)!
        let themeText = RGBColor(ghosttyHex: foreground)!
        let black = RGBColor(red: 0, green: 0, blue: 0)
        let white = RGBColor(red: 1, green: 1, blue: 1)
        let contrastTarget = black.contrastRatio(with: base) > white.contrastRatio(with: base) ? black : white
        let tokens = selectionTokens(base: base, backdrop: effectiveBackdrop)
        let text = RGBColor.ensureContrast(
            RGBColor.ensureContrast(themeText, against: base, toward: contrastTarget, minimum: 4.5),
            against: tokens.hoverFill, toward: contrastTarget, minimum: 4.5
        )
        chrome.background = base.color
        chrome.sidebarBackground = base.color
        chrome.panelHeader = base.color
        chrome.text = text.color
        chrome.secondary = RGBColor.ensureContrast(text.mixed(with: base, amount: 0.35),
                                                   against: base, toward: contrastTarget, minimum: 4.5).color
        chrome.tertiary = chrome.secondary
        chrome.elevated = tokens.hoverFill.color
        chrome.trackFill = tokens.trackFill.color
        chrome.hairline = base.mixed(with: text, amount: 0.15).color
        chrome.lineStrong = text.color
        chrome.accent = RGBColor.ensureContrast(tokens.seed, against: base, toward: contrastTarget, minimum: 4.5).color
        chrome.accentFill = tokens.secondaryFill.color
        chrome.selectionText = tokens.secondaryText.color
        chrome.selection = tokens.secondaryFill.color
        chrome.accentHover = chrome.accent.opacity(0.88)
        chrome.accentActive = chrome.accent.opacity(0.76)
        chrome.focus = chrome.accent
        chrome.danger = RGBColor.ensureContrast(RGBColor(ghosttyHex: ansi[1])!, against: base, toward: contrastTarget, minimum: 4.5).color
        chrome.warning = RGBColor.ensureContrast(RGBColor(ghosttyHex: ansi[3])!, against: base, toward: contrastTarget, minimum: 4.5).color
        chrome.success = RGBColor.ensureContrast(RGBColor(ghosttyHex: ansi[2])!, against: base, toward: contrastTarget, minimum: 4.5).color
        chrome.primarySelectionFill = tokens.primaryFill.color
        chrome.primarySelectionText = tokens.primaryText.color
        chrome.primarySelectionSecondary = tokens.primarySecondary.color
        chrome.secondarySelectionFill = tokens.secondaryFill.color
        chrome.secondarySelectionText = tokens.secondaryText.color
        chrome.secondarySelectionSecondary = tokens.secondarySecondary.color
        chrome.inactiveSelectionFill = tokens.inactiveFill.color
        chrome.inactiveSelectionText = tokens.inactiveText.color
        chrome.inactiveSelectionSecondary = tokens.inactiveSecondary.color
        return chrome
    }

    /// 正文保留主题色；导航与控件向中性色收敛，强饱和主题仍有清晰层次。
    func applicationChrome() -> WindowChrome {
        var chrome = WindowChrome(isDark: isDark)
        chrome.isThemeTinted = true
        let base = RGBColor(ghosttyHex: background)!
        let neutral = RGBColor(ghosttyHex: isDark ? "18191C" : "F7F7F9")!
        let surface = base.mixed(with: neutral, amount: isDark ? 0.18 : 0.72)
        let sidebar = base.mixed(with: neutral, amount: isDark ? 0.30 : 0.82)
        let black = RGBColor(red: 0, green: 0, blue: 0)
        let white = RGBColor(red: 1, green: 1, blue: 1)
        let target = black.contrastRatio(with: surface) > white.contrastRatio(with: surface) ? black : white
        let tokens = selectionTokens(base: base, backdrop: effectiveBackdrop)
        func readable(_ color: RGBColor, minimum: Double = 4.5) -> RGBColor {
            var result = RGBColor.ensureContrast(color, against: surface, toward: target, minimum: minimum)
            result = RGBColor.ensureContrast(result, against: sidebar, toward: target, minimum: minimum)
            return result
        }
        let accent = readable(tokens.seed)
        // 外壳悬停/凹槽轻微靠向次级柔色块；混太重会和正文底板拉开，单一文字色无法两边都够对比。
        let elevated = sidebar.mixed(with: tokens.secondaryFill, amount: isDark ? 0.20 : 0.14)
        let track = sidebar.mixed(with: tokens.secondaryFill, amount: isDark ? 0.26 : 0.18)
        let selection = sidebar.mixed(with: accent, amount: isDark ? 0.18 : 0.12)
        func readableOnControls(_ color: RGBColor) -> RGBColor {
            var result = readable(color)
            for background in [elevated, selection] {
                let toward = black.contrastRatio(with: background) > white.contrastRatio(with: background) ? black : white
                result = RGBColor.ensureContrast(result, against: background, toward: toward, minimum: 4.5)
            }
            return result
        }
        let text = readableOnControls(RGBColor(ghosttyHex: foreground)!)
        chrome.background = surface.color
        chrome.sidebarBackground = sidebar.color
        chrome.panelHeader = sidebar.color
        chrome.text = text.color
        chrome.secondary = readableOnControls(text.mixed(with: surface, amount: 0.32)).color
        chrome.tertiary = chrome.secondary
        chrome.elevated = elevated.color
        chrome.trackFill = track.color
        chrome.hairline = sidebar.mixed(with: text, amount: 0.18).color
        chrome.accent = accent.color
        chrome.accentFill = selection.color
        chrome.selectionText = text.color
        chrome.selection = chrome.accentFill
        chrome.accentHover = chrome.accent.opacity(0.88)
        chrome.accentActive = chrome.accent.opacity(0.76)
        chrome.focus = chrome.accent
        chrome.lineStrong = text.color
        chrome.danger = readable(RGBColor(ghosttyHex: ansi[1])!).color
        chrome.warning = readable(RGBColor(ghosttyHex: ansi[3])!).color
        chrome.success = readable(RGBColor(ghosttyHex: ansi[2])!).color
        chrome.primarySelectionFill = tokens.primaryFill.color
        chrome.primarySelectionText = tokens.primaryText.color
        chrome.primarySelectionSecondary = tokens.primarySecondary.color
        chrome.secondarySelectionFill = tokens.secondaryFill.color
        chrome.secondarySelectionText = tokens.secondaryText.color
        chrome.secondarySelectionSecondary = tokens.secondarySecondary.color
        chrome.inactiveSelectionFill = tokens.inactiveFill.color
        chrome.inactiveSelectionText = tokens.inactiveText.color
        chrome.inactiveSelectionSecondary = tokens.inactiveSecondary.color
        return chrome
    }
}

struct TerminalThemeDescriptor: Identifiable, Equatable {
    let id: String
    let name: String
    let palette: TerminalThemeColors
    var displayName: String { name }
    var isDark: Bool { palette.isDark }

    func matchesAppearance(isDark: Bool) -> Bool {
        palette.isDark == isDark
    }

    var configuration: TerminalTheme {
        TerminalTheme(light: palette.configuration, dark: palette.configuration)
    }
}

struct TerminalThemeCatalog {
    static let defaultLightName = "GitHub Light Default"
    static let defaultDarkName = "Ghostty Default Style Dark"
    static let defaultLightID = "ghostty:" + defaultLightName
    static let defaultDarkID = "ghostty:" + defaultDarkName

    static func defaultID(isDark: Bool) -> String {
        isDark ? defaultDarkID : defaultLightID
    }

    /// 优先从包内加载默认 Ghostty 主题；仅在资源目录损坏的极端异常下使用内联静态色板。
    static func fallbackDefaultTheme(isDark: Bool) -> TerminalThemeDescriptor {
        let id = defaultID(isDark: isDark)
        if let loaded = loadTheme(id: id) { return loaded }
        if isDark {
            return TerminalThemeDescriptor(
                id: defaultDarkID,
                name: defaultDarkName,
                palette: TerminalThemeColors(
                    background: "282C34", foreground: "FFFFFF",
                    cursor: "FFFFFF", cursorText: "353A44",
                    selection: "FFFFFF", selectionText: "282C34",
                    ansi: ["1D1F21", "CC6566", "B6BD68", "F0C674", "82A2BE", "B294BB", "8ABEB7", "C4C8C6",
                           "666666", "D54E53", "B9CA4B", "E7C547", "7AA6DA", "C397D8", "70C0B1", "EAEAEA"]
                )
            )
        }
        return TerminalThemeDescriptor(
            id: defaultLightID,
            name: defaultLightName,
            palette: TerminalThemeColors(
                background: "FFFFFF", foreground: "1F2328",
                cursor: "0969DA", cursorText: "3C9CFF",
                selection: "1F2328", selectionText: "FFFFFF",
                ansi: ["24292F", "CF222E", "116329", "4D2D00", "0969DA", "8250DF", "1B7C83", "6E7781",
                       "57606A", "A40E26", "1A7F37", "633C01", "218BFF", "A475F9", "3192AA", "8C959F"]
            )
        )
    }

    static let shared: TerminalThemeCatalog = {
        let signpost = LaunchSignpost.signposter.beginInterval("Theme Catalog")
        defer { LaunchSignpost.signposter.endInterval("Theme Catalog", signpost) }
        do {
            guard let directory = Bundle.main.url(forResource: "GhosttyThemes", withExtension: nil) else {
                throw CatalogError.invalid("GhosttyThemes")
            }
            return try TerminalThemeCatalog(directory: directory)
        } catch {
            return TerminalThemeCatalog(
                themes: [fallbackDefaultTheme(isDark: false), fallbackDefaultTheme(isDark: true)],
                issue: error.localizedDescription
            )
        }
    }()

    let themes: [TerminalThemeDescriptor]
    let issue: String?
    private let byID: [String: TerminalThemeDescriptor]

    private init(themes: [TerminalThemeDescriptor], issue: String? = nil) {
        self.themes = themes
        self.issue = issue
        byID = Dictionary(uniqueKeysWithValues: themes.map { ($0.id, $0) })
    }

    init(directory: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "ghostty" }
        guard !files.isEmpty else { throw CatalogError.invalid("GhosttyThemes") }
        let parsed = try files.map { file in
            try TerminalThemeCatalog.parse(name: file.deletingPathExtension().lastPathComponent,
                                           text: String(contentsOf: file, encoding: .utf8))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.init(themes: parsed)
    }

    func theme(id: String) -> TerminalThemeDescriptor? { byID[id] }

    /// Reads only this theme's file, so launch does not parse the whole catalog.
    static func loadTheme(id: String) -> TerminalThemeDescriptor? {
        let prefix = "ghostty:"
        let name = String(id.dropFirst(prefix.count))
        guard id.hasPrefix(prefix), !name.isEmpty, !name.contains("/"),
              let file = Bundle.main.url(forResource: name, withExtension: "ghostty", subdirectory: "GhosttyThemes"),
              let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return try? TerminalThemeCatalog.parse(name: name, text: text)
    }

    func filtered(search: String, isDark: Bool) -> [TerminalThemeDescriptor] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return themes.filter { theme in
            let isMatch = query.isEmpty || theme.displayName.localizedStandardContains(query)
            guard isMatch else { return false }
            return theme.matchesAppearance(isDark: isDark)
        }
    }

    static func parse(name: String, text: String) throws -> TerminalThemeDescriptor {
        var values: [String: String] = [:]
        var palette: [Int: String] = [:]
        let keys: Set<String> = ["background", "foreground", "cursor-color", "cursor-text", "selection-background", "selection-foreground"]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { throw CatalogError.invalid(name) }
            if parts[0] == "palette" {
                let entry = parts[1].split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard entry.count == 2, let index = Int(entry[0]), (0..<16).contains(index), palette[index] == nil,
                      let color = TerminalThemeCatalog.hex(entry[1]) else { throw CatalogError.invalid(name) }
                palette[index] = color
            } else {
                guard keys.contains(parts[0]), values[parts[0]] == nil,
                      let color = TerminalThemeCatalog.hex(parts[1]) else { throw CatalogError.invalid(name) }
                values[parts[0]] = color
            }
        }
        guard Set(values.keys) == keys, palette.count == 16 else { throw CatalogError.invalid(name) }
        return TerminalThemeDescriptor(id: "ghostty:" + name, name: name, palette: TerminalThemeColors(
            background: values["background"]!, foreground: values["foreground"]!,
            cursor: values["cursor-color"]!, cursorText: values["cursor-text"]!,
            selection: values["selection-background"]!, selectionText: values["selection-foreground"]!,
            ansi: (0..<16).map { palette[$0]! }
        ))
    }

    private static func hex(_ value: String) -> String? {
        let hex = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard hex.count == 6, hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
        return hex.uppercased()
    }

    private enum CatalogError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self {
            case .invalid(let name): String(format: String(localized: "Could not load theme %@."), name)
            }
        }
    }
}

@MainActor
final class TerminalThemePreferences: ObservableObject {
    static let shared = TerminalThemePreferences()
    @Published private(set) var revision = 0
    @Published private(set) var error: String?

    static let legacyDefaultID = "default"

    static func storageKey(isDark: Bool) -> String {
        "appearance.terminalTheme.shared." + (isDark ? "dark" : "light")
    }

    /// Views ask for the selected theme on every update; each file is read once.
    private static var loadedThemes: [String: TerminalThemeDescriptor] = [:]

    private static func theme(id: String) -> TerminalThemeDescriptor? {
        if let theme = TerminalThemePreferences.loadedThemes[id] { return theme }
        let theme = TerminalThemeCatalog.loadTheme(id: id)
        TerminalThemePreferences.loadedThemes[id] = theme
        return theme
    }

    static func defaultTheme(isDark: Bool) -> TerminalThemeDescriptor {
        TerminalThemePreferences.theme(id: TerminalThemeCatalog.defaultID(isDark: isDark))
            ?? TerminalThemeCatalog.fallbackDefaultTheme(isDark: isDark)
    }

    static func selected(isDark: Bool? = nil,
                         defaults: UserDefaults = .standard) -> TerminalThemeDescriptor {
        let isDark = isDark ?? TerminalAppearance.stored(defaults: defaults).resolvesDark()
        func matchingTheme(_ id: String?) -> TerminalThemeDescriptor? {
            guard let id, let theme = TerminalThemePreferences.theme(id: id),
                  theme.matchesAppearance(isDark: isDark) else { return nil }
            return theme
        }
        // 共用配置一旦保存（包括旧版 "default"），就不再读取旧的本地／远程选择。
        if let id = defaults.string(forKey: TerminalThemePreferences.storageKey(isDark: isDark)) {
            if id == TerminalThemePreferences.legacyDefaultID {
                return TerminalThemePreferences.defaultTheme(isDark: isDark)
            }
            // 旧版本允许混用；不匹配或未知选择回到该外观的默认 Ghostty 主题。
            return matchingTheme(id) ?? TerminalThemePreferences.defaultTheme(isDark: isDark)
        }
        // 合并时优先沿用本地配置；没有匹配选择时再读取远程配置。
        for target in ["local", "remote"] {
            let key = "appearance.terminalTheme." + target
            let savedID = defaults.string(forKey: key + (isDark ? ".dark" : ".light"))
            // 更早版本保存的裸主题名不参与迁移，避免复活已废弃的选择。
            let configuredID = savedID.flatMap { $0 == TerminalThemePreferences.legacyDefaultID || $0.hasPrefix("ghostty:") ? $0 : nil }
            if configuredID == TerminalThemePreferences.legacyDefaultID {
                return TerminalThemePreferences.defaultTheme(isDark: isDark)
            }
            if let theme = matchingTheme(configuredID ?? defaults.string(forKey: key)) {
                return theme
            }
        }
        return TerminalThemePreferences.defaultTheme(isDark: isDark)
    }

    @discardableResult
    func select(_ id: String, isDark: Bool? = nil) -> Bool {
        let interfaceIsDark = TerminalAppearance.stored().resolvesDark()
        let isDark = isDark ?? interfaceIsDark
        guard let theme = TerminalThemePreferences.theme(id: id) else {
            error = String(format: String(localized: "Could not load theme %@."), id)
            return false
        }
        guard theme.matchesAppearance(isDark: isDark) else {
            error = isDark
                ? String(localized: "Choose a dark theme for Dark Appearance.")
                : String(localized: "Choose a light theme for Light Appearance.")
            return false
        }
        // 主题必须匹配目标外观；配置另一种外观时只保存选择。
        if isDark == interfaceIsDark,
           let issue = GhosttyRuntime.applyTheme(theme, interfaceIsDark: isDark) {
            error = issue
            return false
        }
        UserDefaults.standard.set(theme.id, forKey: TerminalThemePreferences.storageKey(isDark: isDark))
        if isDark == interfaceIsDark {
            AppearanceDriver.shared.reapply()
        }
        error = nil
        revision += 1
        return true
    }

    @discardableResult
    func reset() -> Bool {
        let interfaceIsDark = TerminalAppearance.stored().resolvesDark()
        let activeDefault = TerminalThemePreferences.defaultTheme(isDark: interfaceIsDark)
        if let issue = GhosttyRuntime.applyTheme(activeDefault, interfaceIsDark: interfaceIsDark) {
            error = issue
            return false
        }
        for isDark in [false, true] {
            UserDefaults.standard.set(TerminalThemeCatalog.defaultID(isDark: isDark),
                                      forKey: TerminalThemePreferences.storageKey(isDark: isDark))
        }
        AppearanceDriver.shared.reapply()
        error = nil
        revision += 1
        return true
    }

    func report(_ issue: String?) {
        if error != issue { error = issue }
    }
}
