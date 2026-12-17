import AppKit
import SwiftUI

@main
enum RemotePaletteTests {
    static func main() {
        _ = NSApplication.shared
        let suite = "natty.system-theme.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        expect(AppThemePreset.allCases == [.system], "Only the system theme is available")
        expect(ApplicationIcon.allCases == [.original], "Only the original icon is available")
        for oldID in (1...12).map({ String(format: "M%02d", $0) }) + ["unknown"] {
            defaults.set(oldID, forKey: AppTheme.storageKey)
            defaults.set(oldID, forKey: ApplicationIcon.storageKey)
            expect(AppTheme.stored(defaults: defaults) == .system, "Old theme resolves to macOS: \(oldID)")
            expect(ApplicationIcon.stored(defaults: defaults) == .original, "Old icon resolves to original: \(oldID)")
        }
        for isDark in [false, true] {
            let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)!
            appearance.performAsCurrentDrawingAppearance {
                let chrome = WindowChrome(isDark: isDark)
                let pairs: [(Color, NSColor)] = [
                    (chrome.background, .textBackgroundColor),
                    (chrome.panelHeader, .windowBackgroundColor),
                    (chrome.text, .labelColor), (chrome.secondary, .secondaryLabelColor),
                    (chrome.accent, .controlAccentColor), (chrome.hairline, .separatorColor),
                    (chrome.selectionText, .selectedTextColor),
                    (chrome.categorySelection(isActive: true), .selectedContentBackgroundColor),
                    (chrome.sessionSelection(isActive: false), .unemphasizedSelectedContentBackgroundColor),
                    (chrome.categoryRowChrome(isSelected: true, isActive: true).text, .alternateSelectedControlTextColor),
                    (chrome.sessionRowChrome(isSelected: true, isActive: false).text, .unemphasizedSelectedTextColor),
                ]
                for (actual, expected) in pairs {
                    expect(matches(NSColor(actual), expected), "Native semantic colors match macOS, dark=\(isDark)")
                }
                let colors = AppTheme.colors(isDark: isDark)
                let sidebar = NSColor(chrome.sidebarBackground).usingColorSpace(.sRGB)!
                expect(sidebar.alphaComponent > 0.99 && !matches(sidebar, NSColor(colors.color(colors.background))),
                       "Sidebars are opaque and stand apart from the terminal background, dark=\(isDark)")
                let auxiliary = NSColor(chrome.auxiliarySidebarBackground).usingColorSpace(.sRGB)!
                RemotePaletteTests.expect(auxiliary.alphaComponent == 1 && !RemotePaletteTests.matches(auxiliary, sidebar)
                    && !RemotePaletteTests.matches(auxiliary, NSColor(chrome.background)),
                    "Native fallback preserves both opaque sidebar planes")
                RemotePaletteTests.expect(chrome.readingBackground == chrome.background
                    && chrome.categorySelection(isActive: false) == chrome.sessionSelection(isActive: true)
                    && chrome.sessionSelection(isActive: false) == chrome.auxiliarySelection(isActive: true)
                    && chrome.auxiliarySelection(isActive: false) == chrome.inactiveSelectionFill,
                    "Inactive rows step down one level")
                expect(matches(NSColor(colors.color(colors.background)), .textBackgroundColor), "Terminal uses the native reading background")
                expect(colors.ansi.count == 16, "All terminal ANSI slots remain available")
                for isFocused in [false, true] {
                    let background = AppTheme.terminalPaneBackground(isDark: isDark, isFocused: isFocused)
                    expect(RGBColor(ghosttyHex: colors.foreground)!.contrastRatio(with: background) >= 7,
                           "Terminal output stays readable in active and inactive panes")
                    // 黑白槽位会被 TUI 用作显式前景／背景，不能都强制变成默认底色的反色。
                    for (index, hex) in colors.ansi.enumerated() where ![0, 7, 15].contains(index) {
                        expect(RGBColor(ghosttyHex: hex)!.contrastRatio(with: background) >= (isFocused ? 4.5 : 4),
                               "ANSI output stays readable: \(hex)")
                    }
                }
                let black = RGBColor(ghosttyHex: colors.ansi[0])!
                for index in [2, 6, 7, 15] {
                    expect(black.contrastRatio(with: RGBColor(ghosttyHex: colors.ansi[index])!) >= 4.5,
                           "TUI black text stays readable on green/cyan/white backgrounds: \(index)")
                }
            }
        }
        expect(AppTheme.light.background != AppTheme.dark.background, "Light and dark resolve independently")
        print("RemotePaletteTests passed: native semantic colors, old palette migration, ANSI readability")
    }

    static func matches(_ actual: NSColor, _ expected: NSColor) -> Bool {
        let a = actual.usingColorSpace(.sRGB)!, b = expected.usingColorSpace(.sRGB)!
        return abs(a.redComponent - b.redComponent) < 0.005
            && abs(a.greenComponent - b.greenComponent) < 0.005
            && abs(a.blueComponent - b.blueComponent) < 0.005
            && abs(a.alphaComponent - b.alphaComponent) < 0.005
    }

    static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
}
