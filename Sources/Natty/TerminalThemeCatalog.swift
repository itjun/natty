import AppKit
import GhosttyTerminal
import SwiftUI

extension WindowChrome {
    /// 工作区与设置沿用聚焦终端的纯色底板。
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

    var workspaceChrome: WindowChrome { paneChrome }

    func applicationChrome() -> WindowChrome { paneChrome }

    /// B2 阅读区保留原色，左右侧栏分别混入少量主题色。
    var paneChrome: WindowChrome {
        let base = RGBColor(ghosttyHex: background)!
        let themeText = RGBColor(ghosttyHex: foreground)!
        let black = RGBColor(red: 0, green: 0, blue: 0)
        let white = RGBColor(red: 1, green: 1, blue: 1)
        func bestText(on surface: RGBColor) -> RGBColor {
            black.contrastRatio(with: surface) > white.contrastRatio(with: surface) ? black : white
        }

        let isDark = self.isDark
        let (seed, isChromatic) = themeSeed
        let target = bestText(on: base)
        let sideBase = base.mixed(with: seed.mixed(with: target, amount: 0.35), amount: isDark ? 0.065 : 0.045)
        let rightSideBase = base.mixed(with: seed.mixed(with: target, amount: 0.45), amount: isDark ? 0.045 : 0.03)
        let sideTarget = bestText(on: sideBase)
        let hover = sideBase.mixed(with: seed, amount: isDark ? 0.10 : 0.065)
        let track = base.mixed(with: target, amount: isDark ? 0.08 : 0.05)

        let hsv = seed.hsv
        let cleanHue = isChromatic
            ? RGBColor(hue: hsv.hue, saturation: min(0.85, max(hsv.saturation, isDark ? 0.52 : 0.62)),
                       value: max(hsv.value, isDark ? 0.86 : 0.88))
            : sideTarget
        let accentInk = isChromatic
            ? RGBColor.ensureContrast(
                RGBColor(hue: hsv.hue, saturation: min(0.92, max(hsv.saturation, 0.65)), value: isDark ? 0.94 : 0.56),
                against: sideBase, toward: sideTarget, minimum: 5.2)
            : sideTarget

        // 由命令、导航到会话逐级增强。各主题按实际底色校正，保留 ANSI 原色。
        func tint(on surface: RGBColor, amount: Double, minimum: Double) -> RGBColor {
            let tint = surface.mixed(with: cleanHue, amount: amount)
            if tint.contrastRatio(with: surface) >= minimum { return tint }
            var low = 0.0
            var high = 1.0
            for _ in 0..<12 {
                let mid = (low + high) / 2
                let fill = tint.mixed(with: sideTarget, amount: mid)
                if fill.contrastRatio(with: surface) >= minimum { high = mid } else { low = mid }
            }
            return tint.mixed(with: sideTarget, amount: high)
        }
        let tertiary = tint(on: rightSideBase, amount: isDark ? 0.095 : 0.075, minimum: isDark ? 1.12 : 1.07)
        let primary = tint(on: sideBase, amount: isDark ? 0.13 : 0.10,
                           minimum: max(isDark ? 1.20 : 1.13, tertiary.contrastRatio(with: rightSideBase) * 1.04,
                                        hover.contrastRatio(with: sideBase) * 1.04))
        let secondary = tint(on: sideBase, amount: isDark ? 0.28 : 0.20,
                             minimum: max(isDark ? 1.45 : 1.22, primary.contrastRatio(with: sideBase) * 1.08))
        let inactive = rightSideBase.mixed(with: tertiary, amount: 0.68)

        func ink(_ color: RGBColor, on fill: RGBColor, minimum: Double = 4.5) -> RGBColor {
            RGBColor.ensureContrast(color, against: fill, toward: bestText(on: fill), minimum: minimum)
        }
        func subtitle(_ text: RGBColor, on fill: RGBColor, amount: Double) -> Color {
            ink(text.mixed(with: fill, amount: amount), on: fill).color
        }
        let primaryText = ink(accentInk, on: primary, minimum: 5)
        let secondaryText = ink(themeText, on: secondary, minimum: 4.8)
        let tertiaryText = ink(themeText, on: tertiary)
        let inactiveText = ink(themeText, on: inactive)
        let secondaryIcon = ink(accentInk, on: secondary)
        func readable(_ color: RGBColor) -> RGBColor {
            [base, sideBase, rightSideBase, hover].reduce(color) {
                RGBColor.ensureContrast($0, against: $1, toward: target, minimum: 4.5)
            }
        }
        let text = readable(themeText)
        var chrome = WindowChrome(isDark: isDark)
        chrome.isThemeTinted = true
        chrome.terminalANSI = ansi
        chrome.background = base.color
        chrome.sidebarBackground = sideBase.color
        chrome.auxiliarySidebarBackground = rightSideBase.color
        chrome.panelHeader = base.color
        chrome.text = text.color
        chrome.secondary = readable(text.mixed(with: base, amount: 0.35)).color
        chrome.tertiary = chrome.secondary
        chrome.elevated = hover.color
        chrome.trackFill = track.color
        chrome.trackText = ink(text, on: track).color
        chrome.hairline = base.mixed(with: text, amount: 0.15).color
        chrome.lineStrong = text.color
        chrome.accent = readable(seed).color
        chrome.accentFill = secondary.color
        chrome.selectionText = secondaryText.color
        chrome.selection = secondary.color
        chrome.accentHover = chrome.accent.opacity(0.88)
        chrome.accentActive = chrome.accent.opacity(0.76)
        chrome.focus = chrome.accent
        chrome.danger = readable(RGBColor(ghosttyHex: ansi[1])!).color
        chrome.warning = readable(RGBColor(ghosttyHex: ansi[3])!).color
        chrome.success = readable(RGBColor(ghosttyHex: ansi[2])!).color
        chrome.primarySelectionFill = primary.color
        chrome.primarySelectionText = primaryText.color
        chrome.primarySelectionSecondary = subtitle(primaryText, on: primary, amount: 0.24)
        chrome.secondarySelectionFill = secondary.color
        chrome.secondarySelectionText = secondaryText.color
        chrome.secondarySelectionSecondary = subtitle(secondaryText, on: secondary, amount: 0.30)
        chrome.secondarySelectionIcon = secondaryIcon.color
        chrome.tertiarySelectionFill = tertiary.color
        chrome.tertiarySelectionText = tertiaryText.color
        chrome.tertiarySelectionSecondary = subtitle(tertiaryText, on: tertiary, amount: 0.32)
        chrome.tertiarySelectionIcon = ink(accentInk, on: tertiary).color
        chrome.inactiveSelectionFill = inactive.color
        chrome.inactiveSelectionText = inactiveText.color
        chrome.inactiveSelectionSecondary = subtitle(inactiveText, on: inactive, amount: 0.32)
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
    static let defaultDarkName = "Catppuccin Mocha"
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
                    background: "1E1E2E", foreground: "CDD6F4",
                    cursor: "F5E0DC", cursorText: "1E1E2E",
                    selection: "F5E0DC", selectionText: "1E1E2E",
                    ansi: ["45475A", "F38BA8", "A6E3A1", "F9E2AF", "89B4FA", "F5C2E7", "94E2D5", "BAC2DE",
                           "585B70", "F7AEC2", "C2ECBF", "FCD682", "AECCFC", "F398DA", "B1EAE1", "A6ADC8"]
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
