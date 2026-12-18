import AppKit
import GhosttyTerminal
import QuartzCore
import SwiftUI
@testable import Natty

@MainActor
enum TerminalThemeTests {
    static func run(defaults: UserDefaults, views: [SSHTerminalNSView], sessions: [InMemoryTerminalSession]) {
        let expect = FamilyAppearanceTests.expect
        let catalog = TerminalThemeCatalog.shared
        expect(catalog.issue == nil && catalog.themes.count == 819, "819 bundled Ghostty themes without virtual default")
        expect(Set(catalog.themes.map(\.id)).count == 819, "unique theme IDs")
        expect(Set(catalog.themes.map(\.name)).count == 819, "unique original names")
        expect(catalog.theme(id: TerminalThemePreferences.legacyDefaultID) == nil, "virtual default theme is removed from catalog")
        expect(catalog.theme(id: TerminalThemeCatalog.defaultLightID) != nil
               && catalog.theme(id: TerminalThemeCatalog.defaultDarkID) != nil,
               "bundled Ghostty default themes exist for both appearances")
        TerminalThemeTests.checkPalettes(catalog)
        TerminalThemeTests.checkGradientMigration()
        TerminalThemeTests.checkSoftGradients(catalog)
        for background in ["000000", "FFFFFF", "FF0000", "00FF00"] {
            var ansi = Array(repeating: "808080", count: 16)
            ansi[4] = "0000FF"
            ansi[5] = "FF00FF"
            ansi[6] = "00FFFF"
            let colors = TerminalThemeColors(background: background, foreground: "000000", cursor: "FFFFFF",
                cursorText: "000000", selection: "FF00FF", selectionText: "FFFFFF", ansi: ansi)
            TerminalThemeTests.checkBackdrop(colors, name: "Saturated " + background)
        }
        expect(catalog.filtered(search: "", isDark: false).count == 182, "182 light Ghostty themes")
        expect(catalog.filtered(search: "", isDark: true).count == 637, "637 dark Ghostty themes")
        for isDark in [false, true] {
            expect(catalog.filtered(search: "", isDark: isDark).allSatisfy {
                $0.palette.isDark == isDark
            }, "catalog never offers a theme from the opposite appearance")
            expect(catalog.filtered(search: "Default", isDark: isDark).contains {
                $0.id == TerminalThemeCatalog.defaultID(isDark: isDark)
            }, "default Ghostty theme is searchable in its appearance")
        }
        expect(catalog.filtered(search: "tOkYoNiGhT", isDark: true).contains { $0.name == "TokyoNight" }, "case insensitive search")
        expect(catalog.filtered(search: "Aardvark Ink", isDark: false).isEmpty, "search cannot bypass appearance matching")
        expect(catalog.filtered(search: "not-a-theme-938723", isDark: true).isEmpty, "empty search results")
        do {
            _ = try TerminalThemeCatalog.parse(name: "invalid", text: "background = #FFFFFF")
            expect(false, "incomplete theme rejected")
        } catch {}
        // 纯色模式保留候选主题的双区底板和原始终端样例。
        let defaultLight = TerminalThemePreferences.defaultTheme(isDark: false)
        let defaultDark = TerminalThemePreferences.defaultTheme(isDark: true)
        expect(defaultLight.id == TerminalThemeCatalog.defaultLightID && defaultDark.id == TerminalThemeCatalog.defaultDarkID,
               "default themes resolve to GitHub Light Default and Ghostty Default Style Dark")
        let preview = NSHostingView(rootView: TerminalThemePreview(colors: defaultLight.palette, gradientStyle: .solid))
        let previewWidth = SettingsLayout.themeMaximumWidth
        let previewSize = CGSize(width: previewWidth, height: previewWidth / SettingsLayout.themePreviewAspectRatio)
        let previewWindow = NSWindow(contentRect: CGRect(origin: .zero, size: previewSize),
                                     styleMask: [], backing: .buffered, defer: false)
        previewWindow.isReleasedWhenClosed = false
        previewWindow.contentView = preview
        previewWindow.orderFront(nil)
        func colorDistance(_ left: NSColor, _ right: NSColor) -> CGFloat {
            max(abs(left.redComponent - right.redComponent), abs(left.greenComponent - right.greenComponent),
                abs(left.blueComponent - right.blueComponent))
        }
        // 可见滚动条会占用栅格空间，覆盖略窄于列宽下限的实际卡片。
        for (themeID, width) in [("ghostty:Afterimage", CGFloat(255)),
                                 ("ghostty:Argonaut", previewWidth),
                                 ("ghostty:GitHub Light Default", previewWidth)] {
            let candidate = catalog.theme(id: themeID)!.palette
            let previewSize = CGSize(width: width, height: width / SettingsLayout.themePreviewAspectRatio)
            previewWindow.setContentSize(previewSize)
            preview.rootView = TerminalThemePreview(colors: candidate, gradientStyle: .solid)
            FamilyAppearanceTests.drain()
            preview.layoutSubtreeIfNeeded()
            expect(preview.bounds.size == previewSize, "preview fills the 3:2 card: " + themeID)

            let bitmap = preview.bitmapImageRepForCachingDisplay(in: preview.bounds)!
            preview.cacheDisplay(in: preview.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsHigh) / previewSize.height
            let x = bitmap.pixelsWide - Int(20 * CGFloat(bitmap.pixelsWide) / previewSize.width)
            let base = NSColor(Natty.RGBColor(ghosttyHex: candidate.background)!.color).usingColorSpace(bitmap.colorSpace)!
            let selection = NSColor(Natty.RGBColor(ghosttyHex: candidate.selection)!.color).usingColorSpace(bitmap.colorSpace)!
            let selectionText = NSColor(Natty.RGBColor(ghosttyHex: candidate.selectionText)!.color).usingColorSpace(bitmap.colorSpace)!
            let chrome = candidate.workspaceChrome
            let sidebar = NSColor(chrome.sidebarBackground).usingColorSpace(bitmap.colorSpace)!
            let seam = Int((TerminalThemePreview.sidebarWidth * scale).rounded())
            for dx in -2...1 {
                let pixel = bitmap.colorAt(x: seam + dx, y: Int(5 * scale))!
                expect(pixel.alphaComponent == 1 && colorDistance(pixel, dx < 0 ? sidebar : base) < 0.006,
                       "preview sidebar meets the original base without a rim: " + themeID)
            }
            for (y, fill) in [(18, chrome.primarySelectionFill), (36, chrome.secondarySelectionFill)] {
                let pixel = bitmap.colorAt(x: seam / 2, y: Int(CGFloat(y) * scale))!
                expect(colorDistance(pixel, NSColor(fill).usingColorSpace(bitmap.colorSpace)!) < 0.006,
                       "preview shows the candidate T1 steps: " + themeID)
            }
            // 选中块同时带 selection 底与 selectionText 字，避免与前景色混淆。
            var isSelectionVisible = false
            yLoop: for y in 0..<bitmap.pixelsHigh {
                for px in 0..<bitmap.pixelsWide {
                    guard let fill = bitmap.colorAt(x: px, y: y), colorDistance(fill, selection) < 0.04 else { continue }
                    for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1), (2, 0), (-2, 0)] {
                        let nx = px + dx, ny = y + dy
                        guard nx >= 0, ny >= 0, nx < bitmap.pixelsWide, ny < bitmap.pixelsHigh,
                              let ink = bitmap.colorAt(x: nx, y: ny) else { continue }
                        if colorDistance(ink, selectionText) < 0.05 {
                            isSelectionVisible = true
                            break yLoop
                        }
                    }
                }
            }
            expect(isSelectionVisible, "preview shows the candidate selection color: " + themeID)
            // 名称移出卡片后样例靠上；表格右侧空白有 ANSI 背景，取样避开字形。
            let tableRows = [2, 6].map { slot in
                let color = Natty.RGBColor(ghosttyHex: candidate.ansi[slot])!.color
                let expected = NSColor(color).usingColorSpace(bitmap.colorSpace)!
                let matchingRows = (0..<bitmap.pixelsHigh).filter { y in
                    guard let pixel = bitmap.colorAt(x: x, y: y) else { return false }
                    return colorDistance(pixel, expected) < 0.025
                }
                expect(abs(CGFloat(matchingRows.count) - 18 * scale) <= 1,
                       "htop ANSI slot \(slot) fills an 18pt row at the default terminal font size: " + themeID)
                return matchingRows
            }
            expect(abs(tableRows[0].count - tableRows[1].count) <= 1
                   && tableRows[0].last! + 1 == tableRows[1].first!,
                   "htop header and selection render as adjacent rows of equal height: " + themeID)
        }
        previewWindow.close()
        let prefs = TerminalThemePreferences.shared
        let light = catalog.theme(id: "ghostty:Ayu Light")!
        let otherLight = catalog.theme(id: "ghostty:Spring")!
        let dark = catalog.theme(id: "ghostty:TokyoNight")!
        let otherDark = catalog.theme(id: "ghostty:Dracula")!
        for target in ["local", "remote"] {
            let legacyKey = "appearance.terminalTheme." + target
            defaults.set("Ayu Light", forKey: legacyKey + ".light")
            defaults.set("TokyoNight", forKey: legacyKey + ".dark")
            expect(TerminalThemePreferences.selected(isDark: false).id == defaultLight.id
                   && TerminalThemePreferences.selected(isDark: true).id == defaultDark.id,
                   "obsolete bare theme names do not reactivate")
            for theme in [light, dark] {
                defaults.set(theme.id, forKey: legacyKey)
                let isDark = theme.palette.isDark
                expect(TerminalThemePreferences.selected(isDark: isDark).id == theme.id,
                       "existing theme is preserved in its matching appearance")
                expect(TerminalThemePreferences.selected(isDark: !isDark).id == TerminalThemeCatalog.defaultID(isDark: !isDark),
                       "opposite appearance starts with default Ghostty theme")
            }
            defaults.removeObject(forKey: legacyKey)
            defaults.removeObject(forKey: legacyKey + ".light")
            defaults.removeObject(forKey: legacyKey + ".dark")
        }
        defaults.set(light.id, forKey: "appearance.terminalTheme.local.light")
        defaults.set(dark.id, forKey: "appearance.terminalTheme.local.dark")
        defaults.set(otherLight.id, forKey: "appearance.terminalTheme.remote.light")
        defaults.set(otherDark.id, forKey: "appearance.terminalTheme.remote.dark")
        expect(TerminalThemePreferences.selected(isDark: false).id == light.id
               && TerminalThemePreferences.selected(isDark: true).id == dark.id,
               "merging prefers the existing local pair")
        defaults.removeObject(forKey: "appearance.terminalTheme.local.light")
        expect(TerminalThemePreferences.selected(isDark: false).id == otherLight.id,
               "remote choice is preserved if local choice is absent")
        for isDark in [false, true] {
            let key = TerminalThemePreferences.storageKey(isDark: isDark)
            let expectedDefaultID = TerminalThemeCatalog.defaultID(isDark: isDark)
            for id in [TerminalThemePreferences.legacyDefaultID, "ghostty:missing"] {
                defaults.set(id, forKey: key)
                expect(TerminalThemePreferences.selected(isDark: isDark).id == expectedDefaultID,
                       "legacy default or invalid choice falls back to Ghostty default without reviving legacy settings")
            }
            let oppositeTheme = isDark ? light : dark
            defaults.set(oppositeTheme.id, forKey: key)
            expect(TerminalThemePreferences.selected(isDark: isDark).id == expectedDefaultID,
                   "old mixed-brightness choices fall back to Ghostty default without reviving legacy settings")
            defaults.removeObject(forKey: key)
            for target in ["local", "remote"] {
                defaults.removeObject(forKey: "appearance.terminalTheme." + target + (isDark ? ".dark" : ".light"))
            }
        }
        func check(_ theme: TerminalThemeDescriptor, uiDark: Bool) {
            FamilyAppearanceTests.drain()
            let terminalIsDark = theme.isDark
            expect(AppearanceDriver.shared.interfaceIsDark == uiDark
                   && AppearanceDriver.shared.terminalIsDark == terminalIsDark,
                   "appearance, theme and complete window have matching brightness")
            expect(terminalIsDark == uiDark, "theme cannot override the selected appearance")
            let chrome = WindowChrome.resolve(isDark: uiDark)
            let expectedChrome = theme.palette.applicationChrome()
            expect(chrome == expectedChrome,
                   "whole application refreshes for same-brightness theme switches")
            for index in views.indices {
                let colors = theme.palette
                let runtime = GhosttyRuntime.controller
                let rgb = Int(colors.background, radix: 16)!
                let expected = TerminalColor(red: UInt8((rgb >> 16) & 255), green: UInt8((rgb >> 8) & 255), blue: UInt8(rgb & 255))
                expect(runtime.backgroundColor == expected, "preview and running engine agree: " + String(index))
                expect((runtime.effectiveColorScheme == .dark) == terminalIsDark, "engine follows selected theme brightness")
                expect((views[index].effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == terminalIsDark,
                       "native terminal appearance follows selected theme brightness")
                expect((views[index].window!.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == terminalIsDark,
                       "surrounding window follows the active theme brightness")
                expect(runtime.theme == theme.configuration, "cursor, selection, foreground and ANSI share catalog data")
                expect(sessions[index].readScreenText()?.text.contains("family-session-marker") == true,
                       "theme switching keeps existing buffer and surface")
                expect(TerminalThemePreferences.selected().id == theme.id, "active selection follows appearance")
            }
        }
        func switchAppearance(_ isDark: Bool) {
            defaults.set(isDark ? "dark" : "light", forKey: TerminalAppearance.storageKey)
            AppearanceDriver.shared.reapply()
        }
        switchAppearance(false)
        expect(prefs.select(light.id), "save light theme before appearance switch")
        switchAppearance(true)
        expect(GhosttyRuntime.controller.effectiveColorScheme == .dark,
               "switching to dark appearance must not retain the light terminal theme")
        check(defaultDark, uiDark: true)
        switchAppearance(false)
        check(light, uiDark: false)
        expect(prefs.select(dark.id, isDark: true), "save shared dark while light")
        check(light, uiDark: false)
        for isDark in [true, false, true, false] {
            switchAppearance(isDark)
            check(isDark ? dark : light, uiDark: isDark)
        }
        defaults.set("system", forKey: TerminalAppearance.storageKey)
        AppearanceDriver.shared.reapply()
        let isSystemDark = TerminalAppearance.systemIsDark
        check(isSystemDark ? dark : light, uiDark: isSystemDark)
        switchAppearance(true)
        views[1].isHidden = true
        expect(prefs.select(dark.id, isDark: true), "hidden terminal theme applies")
        expect(views[1].appliedDarkAppearance == 1, "hidden native view updates immediately")
        views[1].isHidden = false
        for theme in [dark, otherDark, dark, otherDark, dark] {
            expect(prefs.select(theme.id, isDark: true), "rapid switch succeeds")
        }
        check(dark, uiDark: true)
        expect(TerminalThemePreferences.selected(isDark: false).id == light.id,
               "rapid dark switches preserve light selection")
        let runtime = GhosttyRuntime.controller
        let previousTheme = runtime.theme
        let previousScheme = runtime.effectiveColorScheme
        let sharedKey = TerminalThemePreferences.storageKey(isDark: true)
        let previousID = defaults.string(forKey: sharedKey)
        let directory = TerminalController.managedConfigDirectory
        let backup = directory.appendingPathExtension("theme-test-backup-" + UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: directory, to: backup)
            defer {
                try? FileManager.default.removeItem(at: directory)
                try! FileManager.default.moveItem(at: backup, to: directory)
            }
            try Data("blocked".utf8).write(to: directory)
            expect(!prefs.select(otherDark.id, isDark: true), "engine write failure is reported")
            expect(!prefs.select(otherLight.id), "opposite-brightness theme is rejected before engine writes")
            expect(TerminalAppearance.stored() == .dark && AppearanceDriver.shared.interfaceIsDark,
                   "failed activation preserves the saved and visible appearance")
            expect(!prefs.reset(), "failed reset leaves both selections intact")
            expect(runtime.theme == previousTheme && runtime.effectiveColorScheme == previousScheme,
                   "failed transaction preserves engine palette and scheme")
            expect(defaults.string(forKey: sharedKey) == previousID && prefs.error != nil,
                   "failure does not persist selection or show it as active")
            expect(TerminalThemePreferences.selected(isDark: false).id == light.id,
                   "failed reset preserves inactive appearance")
        } catch { expect(false, "failed to set up isolated failure case: " + error.localizedDescription) }
        expect(prefs.select(dark.id) && prefs.error == nil, "recovery clears error")
        expect(!prefs.select("ghostty:missing"), "unknown choice is rejected")
        expect(defaults.string(forKey: sharedKey) == previousID, "invalid choices preserve preference")
        expect(prefs.select(otherLight.id, isDark: false), "configure inactive appearance")
        check(dark, uiDark: true)
        switchAppearance(false)
        check(otherLight, uiDark: false)
        expect(TerminalThemePreferences.selected(isDark: false).id == otherLight.id
               && TerminalThemePreferences.selected(isDark: true).id == dark.id,
               "shared theme pair survives unrelated settings changes")
        for mode in [TerminalAppearance.light, .dark, .system] {
            defaults.set(mode.rawValue, forKey: TerminalAppearance.storageKey)
            AppearanceDriver.shared.reapply()
            let isDark = mode.resolvesDark()
            for theme in [dark, light, otherLight, otherDark] {
                let previous = TerminalThemePreferences.selected()
                let previousRevision = prefs.revision
                let previousConfiguration = GhosttyRuntime.controller.theme
                let inactiveID = TerminalThemePreferences.selected(isDark: !isDark).id
                let isMatching = theme.palette.isDark == isDark
                expect(prefs.select(theme.id) == isMatching, "only matching themes can be selected in every appearance mode")
                if !isMatching {
                    expect(prefs.error != nil && prefs.revision == previousRevision,
                           "rejected choice reports an error without publishing a selection")
                    expect(GhosttyRuntime.controller.theme == previousConfiguration,
                           "rejected choice leaves the running engine unchanged")
                }
                expect(TerminalAppearance.stored() == mode, "theme selection preserves light, dark and follow system modes")
                expect(TerminalThemePreferences.selected(isDark: !isDark).id == inactiveID,
                       "theme selection preserves the other appearance's theme")
                AppearanceDriver.shared.reapply()
                check(isMatching ? theme : previous, uiDark: isDark)
            }
        }
        switchAppearance(false)
        let inactiveDarkID = TerminalThemePreferences.selected(isDark: true).id
        expect(!prefs.select(light.id, isDark: true), "inactive dark appearance also rejects a light theme")
        expect(TerminalThemePreferences.selected(isDark: true).id == inactiveDarkID,
               "invalid inactive choice preserves its saved theme")
        expect(!prefs.select(TerminalThemePreferences.legacyDefaultID), "legacy virtual default ID is rejected")
        expect(TerminalAppearance.stored() == .light, "rejected selection preserves the current appearance")
        defaults.set(dark.id, forKey: "appearance.terminalTheme.local")
        expect(prefs.reset(), "reset both shared appearances")
        for isDark in [false, true] {
            expect(TerminalThemePreferences.selected(isDark: isDark).id == TerminalThemeCatalog.defaultID(isDark: isDark),
                   "reset sets both appearances to bundled Ghostty defaults without reviving legacy choice")
        }
        check(defaultLight, uiDark: false)
        defaults.synchronize()
        expect(defaults.string(forKey: TerminalThemePreferences.storageKey(isDark: false)) == TerminalThemeCatalog.defaultLightID
               && defaults.string(forKey: TerminalThemePreferences.storageKey(isDark: true)) == TerminalThemeCatalog.defaultDarkID,
               "shared reset persists Ghostty default theme IDs")
        switchAppearance(true)
        check(defaultDark, uiDark: true)
        defaults.set(true, forKey: "appearance.gradientEnabled")
        let backdrop = ShellBackdropView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        for theme in [dark, otherDark, light, otherLight, defaultDark, defaultLight] {
            switchAppearance(theme.isDark)
            expect(prefs.select(theme.id), "B2 theme selection succeeds")
            let chrome = WindowChrome.resolve(isDark: theme.isDark)
            backdrop.applyStyle(chrome)
            backdrop.setFrameSize(NSSize(width: 960, height: 640))
            backdrop.layoutSubtreeIfNeeded()
            expect(backdrop.layer?.backgroundColor == NSColor(theme.palette.paneChrome.background).cgColor
                && backdrop.layer?.sublayers?.isEmpty != false && backdrop.subviews.isEmpty,
                "resizing and legacy preferences preserve the current solid base")
            for index in sessions.indices {
                expect(sessions[index].hasAttachedSurface && views[index].controller === runtime,
                       "theme switches retain the existing terminal surface")
                expect(sessions[index].readScreenText()?.text.contains("family-session-marker") == true,
                       "theme switches retain existing terminal output")
            }
        }
        defaults.removeObject(forKey: "appearance.gradientEnabled")
        expect(prefs.reset(), "restore themes after backdrop coverage")
        switchAppearance(true)
        print("PASS terminal themes: 819 palettes, T1 selection levels, B2 opaque surfaces, extreme palettes, legacy preservation, shared appearance pair, live switching, retained buffers, failure and resets")
    }

    private static func checkSoftGradients(_ catalog: TerminalThemeCatalog) {
        let expect = FamilyAppearanceTests.expect
        let entries: [(WorkspaceGradient, String, String, String)] = [
            (.topMist, "S1", "Top Mist", "顶栏微晕"),
            (.bottomGround, "S2", "Bottom Ground", "底边沉雾"),
            (.sidebarDiffusion, "S3", "Sidebar Diffusion", "侧栏沁光"),
            (.upperRight, "C1", "Upper Right Wash", "右上柔光"),
            (.warmWhisper, "C3", "Warm Whisper", "柔暖微曦"),
            (.airyDiagonal, "C4", "Airy Diagonal Mist", "青岚斜韵"),
            (.twinHorizon, "V1", "Twin Horizon Veil", "上下轻幕"),
            (.cornerCanopy, "V3", "Corner Canopy", "顶角流弧"),
            (.gentleDome, "V4", "Gentle Dome", "浅穹微光")
        ]
        expect(WorkspaceGradient.defaultStyle(isDark: false) == .topMist &&
               WorkspaceGradient.defaultStyle(isDark: true) == .gentleDome &&
               WorkspaceGradient.allCases.map(\.id) == ["A", "B", "E", "F1", "F2", "F3"] + entries.map { $0.1 } + ["solid"],
               "stable gradient identifiers and order with appearance-specific defaults")
        for (style, id, english, chinese) in entries {
            expect(WorkspaceGradient(rawValue: id) == style && style.title == NSLocalizedString(english, comment: ""),
                   "gradient preference and title: " + id)
            for (language, title) in [("en", english), ("zh-Hans", chinese)] {
                let url = Bundle.main.url(forResource: language, withExtension: "lproj")
                let bundle = url.flatMap { Bundle(url: $0) }
                expect(bundle?.localizedString(forKey: english, value: "missing", table: nil) == title,
                       "compiled gradient title: \(language) \(id)")
            }
        }
        func gray(_ background: String, _ foreground: String) -> TerminalThemeColors {
            TerminalThemeColors(background: background, foreground: foreground, cursor: foreground,
                cursorText: background, selection: foreground, selectionText: background,
                ansi: Array(repeating: "808080", count: 16))
        }
        let themes = [TerminalThemeCatalog.defaultLightName, TerminalThemeCatalog.defaultDarkName,
                      "Isocon Dark", "TokyoNight Day", "Darkermatrix", "Poimandres White", "iTerm2 Solarized Dark"]
        let palettes = themes.map { catalog.theme(id: "ghostty:" + $0)!.palette }
            + [gray("FFFFFF", "000000"), gray("000000", "FFFFFF"), gray("777777", "000000"),
               gray("767676", "FFFFFF"), gray("808080", "999999")]
        for palette in palettes {
            let base = Natty.RGBColor(ghosttyHex: palette.background)!
            let text = Natty.RGBColor(ghosttyHex: palette.foreground)!
            let chrome = palette.workspaceChrome
            let inks = [chrome.text, chrome.secondary, chrome.accent].map(TerminalThemeTests.rgb)
            let contrast = base.contrastRatio(with: text)
            let isMonochrome = !palette.themeSeed.isChromatic
            let minimum = contrast >= 4.5 ? 4.5 : contrast * 0.92
            var signatures = Set<Data>()
            for (style, id, _, _) in entries {
                let label = "\(id) #\(palette.background) / #\(palette.foreground)"
                let layer = WorkspaceGradientLayer(colors: palette, style: style)
                    .frame(width: 128, height: 80).background(base.color)
                guard let image = ImageRenderer(content: layer).cgImage else {
                    expect(false, "missing gradient: " + label)
                    return
                }
                let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
                let count = context.bytesPerRow * image.height
                expect(signatures.insert(Data(bytes: bytes, count: count)).inserted, "distinct gradient: " + label)
                var darkest = base, lightest = base
                var low = SIMD3<UInt8>(repeating: 255), high = SIMD3<UInt8>(repeating: 0)
                for i in stride(from: 0, to: count, by: 4) {
                    let r = bytes[i], g = bytes[i + 1], b = bytes[i + 2]
                    let pixel = Natty.RGBColor(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
                    if pixel.relativeLuminance < darkest.relativeLuminance { darkest = pixel }
                    if pixel.relativeLuminance > lightest.relativeLuminance { lightest = pixel }
                    low = pointwiseMin(low, SIMD3(r, g, b))
                    high = pointwiseMax(high, SIMD3(r, g, b))
                    if bytes[i + 3] != 255 || (isMonochrome && (r != g || g != b)) {
                        expect(false, "opaque gradient respecting monochrome: " + label)
                    }
                }
                let range = (high &- low).max()
                expect(range >= 4, "visible gradient: \(label), range=\(range)")
                for background in [darkest, lightest] {
                    let ratio = background.contrastRatio(with: text)
                    expect(ratio >= minimum, "gradient contrast: \(label), \(ratio) < \(minimum)")
                    for ink in inks {
                        expect(background.contrastRatio(with: ink) >= min(4.5, base.contrastRatio(with: ink) * 0.92),
                               "workspace text contrast: " + label)
                    }
                }
            }
        }
        print("PASS 9 soft gradients: \(palettes.count) palettes, rendered contrast, distinct textures, en/zh-Hans")
    }

    private static func rgb(_ color: Color) -> Natty.RGBColor {
        let value = NSColor(color).usingColorSpace(.sRGB)!
        FamilyAppearanceTests.expect(value.alphaComponent == 1, "B2 and T1 colors must be opaque")
        return Natty.RGBColor(red: value.redComponent, green: value.greenComponent, blue: value.blueComponent)
    }

    private static func checkBackdrop(_ colors: TerminalThemeColors, name: String) {
        let expect = FamilyAppearanceTests.expect
        let view = ShellBackdropView(frame: CGRect(x: 0, y: 0, width: 64, height: 48))
        view.applyStyle(colors.workspaceChrome)
        let layer = view.layer!
        let base = Natty.RGBColor(ghosttyHex: colors.background)!
        expect(view.isOpaque && view.subviews.isEmpty && layer.sublayers?.isEmpty != false
               && layer.backgroundColor == NSColor(base.color).cgColor && layer.opacity == 1
               && layer.borderWidth == 0 && layer.shadowOpacity == 0 && layer.mask == nil,
               "no glow, desktop sampling, shadow or outline: " + name)
        expect((view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == colors.isDark,
               "backdrop follows the palette: " + name)
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        layer.render(in: context)
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        let expected = [base.red, base.green, base.blue, 1].map { UInt8(($0 * 255).rounded()) }
        for y in 0..<48 {
            for x in 0..<64 {
                let offset = y * context.bytesPerRow + x * 4
                if pixels[offset] != expected[0] || pixels[offset + 1] != expected[1]
                    || pixels[offset + 2] != expected[2] || pixels[offset + 3] != 255 {
                    expect(false, "unexpected backdrop pixel (\(x), \(y)): " + name)
                }
            }
        }
    }

    private static func checkPalettes(_ catalog: TerminalThemeCatalog) {
        let expect = FamilyAppearanceTests.expect
        let black = Natty.RGBColor(red: 0, green: 0, blue: 0)
        let white = Natty.RGBColor(red: 1, green: 1, blue: 1)
        func target(_ surface: Natty.RGBColor) -> Natty.RGBColor {
            black.contrastRatio(with: surface) > white.contrastRatio(with: surface) ? black : white
        }
        let samples = [
            "Adwaita": ["FFFFFF", "F4F6F8", "F8F9FA", "C6DAF2", "DDE8F5", "E8EFF8"],
            "Catppuccin Mocha": ["1E1E2E", "28293B", "252637", "405075", "343E5A", "2E354D"],
            "TokyoNight": ["1A1B26", "232634", "212330", "3C4A6E", "313953", "2A3146"]
        ]
        for (name, expected) in samples {
            let pane = catalog.theme(id: "ghostty:" + name)!.palette.paneChrome
            let actual = [pane.background, pane.sidebarBackground, pane.auxiliarySidebarBackground,
                          pane.primarySelectionFill, pane.secondarySelectionFill, pane.tertiarySelectionFill].map { color in
                let rgb = TerminalThemeTests.rgb(color)
                return [rgb.red, rgb.green, rgb.blue].map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
            }
            expect(actual == expected, "B2/T1 reference colors: \(name), \(actual)")
            expect(pane.primarySelectionText != .black && pane.primarySelectionText != .white
                && pane.secondarySelectionIcon != pane.secondarySelectionText, "T1 uses accent ink: " + name)
        }
        for isDark in [false, true] {
            let themes = catalog.filtered(search: "", isDark: isDark)
            var minima = [String: Double]()
            for theme in themes {
                let colors = theme.palette
                let hexes = [colors.background, colors.foreground, colors.cursor, colors.cursorText,
                             colors.selection, colors.selectionText] + colors.ansi
                expect(colors.ansi.count == 16 && hexes.allSatisfy { $0.count == 6 && UInt32($0, radix: 16) != nil },
                       "complete palette: " + theme.name)
                expect(theme.configuration.light == theme.configuration.dark, "fixed theme independent of app appearance")
                let pane = colors.paneChrome
                let base = Natty.RGBColor(ghosttyHex: colors.background)!
                let side = TerminalThemeTests.rgb(pane.sidebarBackground)
                let right = TerminalThemeTests.rgb(pane.auxiliarySidebarBackground)
                let seed = colors.themeSeed.color
                expect(pane.isDark == isDark && pane == colors.workspaceChrome && pane == colors.applicationChrome()
                    && pane.background == base.color && pane.readingBackground == base.color
                    && pane.sidebarBackground != pane.background && pane.auxiliarySidebarBackground != pane.background
                    && pane.auxiliarySidebarBackground != pane.sidebarBackground, "distinct B2 planes: " + theme.name)
                let sideBase = base.mixed(with: seed.mixed(with: target(base), amount: 0.35), amount: isDark ? 0.065 : 0.045)
                expect(pane.sidebarBackground == sideBase.color
                    && pane.auxiliarySidebarBackground == base.mixed(with: seed.mixed(with: target(base), amount: 0.45),
                                                                   amount: isDark ? 0.045 : 0.03).color,
                    "B2 side tints: " + theme.name)
                TerminalThemeTests.checkBackdrop(colors, name: theme.name)
                let primary = TerminalThemeTests.rgb(pane.primarySelectionFill)
                let secondary = TerminalThemeTests.rgb(pane.secondarySelectionFill)
                let tertiary = TerminalThemeTests.rgb(pane.tertiarySelectionFill)
                let inactive = TerminalThemeTests.rgb(pane.inactiveSelectionFill)
                func check(_ key: String, _ ratio: Double, _ minimum: Double) {
                    expect(ratio >= minimum, "\(theme.name) \(key) \(ratio) < \(minimum)")
                    minima[key] = min(minima[key] ?? 21, ratio)
                }
                check("primary", primary.contrastRatio(with: side), isDark ? 1.42 : 1.24)
                check("secondary", secondary.contrastRatio(with: side), isDark ? 1.18 : 1.10)
                check("tertiary", tertiary.contrastRatio(with: right), isDark ? 1.12 : 1.07)
                check("gap", primary.contrastRatio(with: secondary), 1.12)
                expect(primary.contrastRatio(with: side) > secondary.contrastRatio(with: side)
                    && secondary.contrastRatio(with: side) > tertiary.contrastRatio(with: right)
                    && tertiary.contrastRatio(with: right) > inactive.contrastRatio(with: right)
                    && secondary.contrastRatio(with: side) > TerminalThemeTests.rgb(pane.hoverFill).contrastRatio(with: side),
                    "T1 remains ordered and stronger than hover: " + theme.name)
                let faded = right.mixed(with: tertiary, amount: 0.68)
                expect(abs(inactive.red - faded.red) < 0.00001 && abs(inactive.green - faded.green) < 0.00001
                    && abs(inactive.blue - faded.blue) < 0.00001, "inactive auxiliary preserves its hue: " + theme.name)
                expect(pane.hoverFill == sideBase.mixed(with: target(side), amount: isDark ? 0.055 : 0.04).color
                    && pane.trackFill == base.mixed(with: target(base), amount: isDark ? 0.08 : 0.05).color,
                    "hover and track follow the correct base: " + theme.name)
                for surface in [pane.background, pane.sidebarBackground, pane.auxiliarySidebarBackground, pane.hoverFill] {
                    for ink in [pane.text, pane.secondary, pane.accent] {
                        check("plain", TerminalThemeTests.rgb(ink).contrastRatio(with: TerminalThemeTests.rgb(surface)), 4.5)
                    }
                }
                check("track", TerminalThemeTests.rgb(pane.trackText).contrastRatio(with: TerminalThemeTests.rgb(pane.trackFill)), 4.5)
                check("categoryInk", TerminalThemeTests.rgb(pane.primarySelectionText).contrastRatio(with: primary),
                      min(5, target(primary).contrastRatio(with: primary)))
                check("sessionInk", TerminalThemeTests.rgb(pane.secondarySelectionText).contrastRatio(with: secondary),
                      min(4.8, target(secondary).contrastRatio(with: secondary)))
                if target(primary).contrastRatio(with: primary) < 5 || target(secondary).contrastRatio(with: secondary) < 4.8 {
                    print("Ink limit \(theme.name): category=\(target(primary).contrastRatio(with: primary)), session=\(target(secondary).contrastRatio(with: secondary))")
                }
                for isActive in [true, false] {
                    let rows = [pane.categoryRowChrome(isSelected: true, isActive: isActive),
                                pane.sessionRowChrome(isSelected: true, isActive: isActive),
                                pane.auxiliaryRowChrome(isSelected: true, isActive: isActive)]
                    let fills = [pane.categorySelection(isActive: isActive), pane.sessionSelection(isActive: isActive),
                                 pane.auxiliarySelection(isActive: isActive)]
                    expect(fills == (isActive ? [pane.primarySelectionFill, pane.secondarySelectionFill, pane.tertiarySelectionFill]
                        : [pane.secondarySelectionFill, pane.tertiarySelectionFill, pane.inactiveSelectionFill]),
                        "inactive levels step down together: " + theme.name)
                    expect(rows[0].text == (isActive ? pane.primarySelectionIcon : pane.secondarySelectionIcon)
                        && rows[0].accent == rows[0].text
                        && rows[1].accent == (isActive ? pane.secondarySelectionIcon : pane.tertiarySelectionIcon)
                        && rows[1].text == (isActive ? pane.secondarySelectionText : pane.tertiarySelectionText),
                        "category and session icons retain accent ink: " + theme.name)
                    for (row, fill) in zip(rows, fills) {
                        let surface = TerminalThemeTests.rgb(fill)
                        check("title", TerminalThemeTests.rgb(row.text).contrastRatio(with: surface), 4.5)
                        check("subtitle", TerminalThemeTests.rgb(row.secondary).contrastRatio(with: surface), 4.5)
                        for icon in [row.accent, row.warning, row.danger, row.success] {
                            check("icon", TerminalThemeTests.rgb(icon).contrastRatio(with: surface), 4.5)
                        }
                    }
                }
            }
            print("B2/T1 dark=\(isDark) count=\(themes.count) minimum ratios \(minima)")
        }
    }

    private static func checkGradientMigration() {
        let expect = FamilyAppearanceTests.expect
        let suite = "Natty.GradientMigration." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let light = WorkspaceGradient.storageKey(isDark: false)
        let dark = WorkspaceGradient.storageKey(isDark: true)
        let legacy = "appearance.gradientStyle"
        defaults.set("unknown", forKey: legacy)
        WorkspaceGradient.migrateIfNeeded(defaults: defaults)
        expect(defaults.object(forKey: light) == nil && defaults.object(forKey: dark) == nil,
               "invalid legacy preferences leave both defaults available")
        defaults.set(WorkspaceGradient.solid.rawValue, forKey: legacy)
        WorkspaceGradient.migrateIfNeeded(defaults: defaults)
        expect([light, dark].allSatisfy { defaults.string(forKey: $0) == WorkspaceGradient.solid.rawValue },
               "explicit solid applies to both appearances")
        defaults.removeObject(forKey: dark)
        defaults.set(WorkspaceGradient.diagonal.rawValue, forKey: legacy)
        WorkspaceGradient.migrateIfNeeded(defaults: defaults)
        expect(defaults.string(forKey: dark) == WorkspaceGradient.diagonal.rawValue, "migrate missing dark choice")
        defaults.set(WorkspaceGradient.canopy.rawValue, forKey: dark)
        WorkspaceGradient.migrateIfNeeded(defaults: defaults)
        expect(defaults.string(forKey: light) == WorkspaceGradient.solid.rawValue
            && defaults.string(forKey: dark) == WorkspaceGradient.canopy.rawValue
            && defaults.string(forKey: legacy) == WorkspaceGradient.diagonal.rawValue,
            "migration preserves independent preferences and the legacy value")
    }
}
