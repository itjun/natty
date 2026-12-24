import AppKit
import Combine
import GhosttyTerminal
import ObjectiveC
import QuartzCore
import SwiftUI
@testable import Natty

/// 完整预设、原生窗口与两个无进程终端；不启动 shell 或 SSH。
@main
enum FamilyAppearanceTests {
    @MainActor static func main() {
        let suite = "natty.family.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let getter = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults"))!
        let block: @convention(block) (AnyObject) -> UserDefaults = { _ in defaults }
        method_setImplementation(getter, imp_implementationWithBlock(block))
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        defaults.set("liquidGlass", forKey: "sidebar.material")
        defaults.set("light", forKey: TerminalAppearance.storageKey)
        defaults.set("GitHub Light Default", forKey: TerminalAppearance.lightThemeKey)
        defaults.set("GitHub Dark Default", forKey: TerminalAppearance.darkThemeKey)
        defaults.set("legacy-custom-theme", forKey: TerminalAppearance.legacyThemeKey)
        let driver = AppearanceDriver.shared
        driver.reapply()
        var windows: [NSWindow] = []
        var views: [SSHTerminalNSView] = []
        var sessions: [InMemoryTerminalSession] = []
        let sessionIDs = ["local", "remote"].map { "family-\($0)-\(UUID().uuidString)" }
        defer { sessionIDs.forEach { SSHTerminalRegistry.destroy($0) } }
        for index in sessionIDs.indices {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
            let view = SSHTerminalRegistry.view(for: sessionIDs[index]) { SSHTerminalNSView(frame: window.contentView!.bounds) }!
            view.sessionID = sessionIDs[index]
            view.controller = GhosttyRuntime.controller
            view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
            view.applyTerminalAppearance(dark: driver.terminalIsDark)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            windows.append(window); views.append(view); sessions.append(session)
        }
        let deadline = Date().addingTimeInterval(3)
        while sessions.contains(where: { !$0.hasAttachedSurface }), Date() < deadline { drain() }
        expect(sessions.allSatisfy(\.hasAttachedSurface), "two native surfaces attach without processes")
        for session in sessions {
            session.receive("family-session-marker\r\n中文输入保留\r\n")
            session.waitForPendingOutput()
        }
        func check(_ uiDark: Bool, _ terminalDark: Bool, _ context: String) {
            drain()
            expect(driver.interfaceIsDark == uiDark && driver.terminalIsDark == terminalDark, context + ": driver states")
            let theme = TerminalThemePreferences.selected(isDark: uiDark)
            let expectedChrome = theme.palette.applicationChrome()
            expect(WindowChrome.resolve(isDark: uiDark) == expectedChrome, context + ": selected theme palette")
            for (index, target) in ["local", "remote"].enumerated() {
                let runtime = GhosttyRuntime.controller
                let definition = theme.palette
                let value = Int(definition.background, radix: 16)!
                let expectedBackground = TerminalColor(red: UInt8((value >> 16) & 255), green: UInt8((value >> 8) & 255), blue: UInt8(value & 255))
                expect(runtime.backgroundColor == expectedBackground, context + ": actual engine background for " + target)
                let rendered = (terminalDark ? runtime.theme.dark : runtime.theme.light).rendered
                expect(rendered.contains("selection-background = #" + definition.selection),
                       context + ": terminal text selection follows the theme")
                expect((runtime.effectiveColorScheme == .dark) == terminalDark, context + ": shared engine scheme")
                expect((windows[index].effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == uiDark,
                       context + ": window chrome")
                expect((views[index].effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == terminalDark,
                       context + ": native terminal appearance")
                expect(windows[index].contentView === views[index], context + ": stable view identity")
                expect(sessions[index].readScreenText()?.text.contains("family-session-marker") == true, context + ": retained buffer")
            }
        }
        check(false, false, "light preset applies to both existing surfaces")
        expect(views.allSatisfy { $0.controller === GhosttyRuntime.controller }, "all terminals share one theme controller")
        let legacyKeys = [TerminalAppearance.lightThemeKey, TerminalAppearance.darkThemeKey, TerminalAppearance.legacyThemeKey]
        let legacyValues = legacyKeys.map { defaults.string(forKey: $0) }
        for isDark in [true, false, true] {
            defaults.set(isDark ? "dark" : "light", forKey: TerminalAppearance.storageKey)
            driver.reapply()
            check(isDark, isDark, "mode changes the whole app without replacing sessions")
        }
        for preset in AppThemePreset.allCases + AppThemePreset.allCases.reversed() {
            driver.selectPreset(preset)
            expect(AppTheme.stored() == preset && driver.preset == preset, "preset choice persists and publishes")
            expect(ApplicationIcon.stored() == .original, "only the original icon remains")
            for isDark in [false, true] {
                defaults.set(isDark ? "dark" : "light", forKey: TerminalAppearance.storageKey)
                driver.reapply()
                check(isDark, isDark, "preset switches preserve native sessions in both modes")
            }
        }
        for icon in (1...12).map({ String(format: "M%02d", $0) }) {
            defaults.set(icon, forKey: ApplicationIcon.storageKey)
            defaults.set(icon, forKey: "appearance.sharedPalette")
            defaults.set(icon, forKey: "appearance.localPalette")
            defaults.set(icon, forKey: "appearance.remotePalette")
            driver.reapply()
            GhosttyRuntime.applySelectedThemes()
            check(true, true, "icons and legacy colors cannot change the preset")
        }
        defaults.set(17.0, forKey: TerminalSettings.fontSizeKey)
        GhosttyRuntime.applyTerminalSettings()
        do {
            let rendered = GhosttyRuntime.controller.terminalConfiguration.rendered
            expect(rendered.contains("font-size = 17"), "font settings still apply")
        }
        check(true, true, "font settings preserve preset and buffer")
        TerminalThemeTests.run(defaults: defaults, views: views, sessions: sessions)
        let settingsModel = AppModel()
        let state = settingsModel.mainWindow
        state.section = .files
        state.presentation.filesVisible = true
        let savedPresentation = state.presentation
        MainWindowManager.shared.show(state, model: settingsModel)
        let settingsOwner = MainWindowManager.shared.window(for: state)!
        settingsOwner.setContentSize(MainWindowFrame.minimumSize)
        for _ in 0..<5 { drain() }
        let savedFrame = settingsOwner.frame
        driver.selectPreset(.system)
        settingsModel.showSettings()
        let settingsWindow = SettingsWindowController.shared.window!
        expect(settingsModel.showingSettings && settingsWindow !== settingsOwner
               && settingsWindow.identifier == SettingsWindowController.windowID
               && settingsWindow.parent === settingsOwner && settingsWindow.isMovable,
               "settings opens in its own movable native window attached above the main window")
        expect(settingsOwner.isVisible && settingsOwner.frame == savedFrame,
               "opening settings leaves the main window visible and unchanged")
        let settingsOriginBeforeMove = settingsWindow.frame.origin
        settingsWindow.setFrameOrigin(NSPoint(x: settingsOriginBeforeMove.x + 24, y: settingsOriginBeforeMove.y - 16))
        expect(settingsWindow.frame.origin != settingsOriginBeforeMove && settingsOwner.frame == savedFrame,
               "moving settings does not move the main window")
        settingsWindow.setFrameOrigin(settingsOriginBeforeMove)
        settingsOwner.makeKeyAndOrderFront(nil)
        for _ in 0..<2 { drain() }
        let orderedWindows = NSApp.orderedWindows
        if let settingsIndex = orderedWindows.firstIndex(where: { $0 === settingsWindow }),
           let ownerIndex = orderedWindows.firstIndex(where: { $0 === settingsOwner }) {
            expect(settingsIndex < ownerIndex && settingsWindow.parent === settingsOwner,
                   "activating the main window keeps settings ordered above it")
        }
        let mainIdentifiers = accessibilityElements(settingsOwner.contentView!).compactMap {
            accessibilityValue($0, "accessibilityIdentifier") as? String
        }
        expect(!mainIdentifiers.contains(where: { $0.hasPrefix("settings.") }),
               "settings is no longer embedded in the main workspace")
        settingsModel.showSettings()
        expect(SettingsWindowController.shared.window === settingsWindow
               && NSApp.windows.filter { $0.identifier == SettingsWindowController.windowID }.count == 1,
               "opening settings again reuses one window")
        func findBackdrop(in view: NSView) -> ShellBackdropView? {
            if let backdrop = view as? ShellBackdropView, backdrop.bounds.width > SettingsLayout.themeMaximumWidth { return backdrop }
            for child in view.subviews {
                if let backdrop = findBackdrop(in: child) { return backdrop }
            }
            return nil
        }
        for isDark in [false, true] {
            defaults.set(WorkspaceGradient.solid.rawValue, forKey: WorkspaceGradient.storageKey(isDark: isDark))
        }
        for preset in AppThemePreset.allCases + [.system] {
            driver.selectPreset(preset)
            for isDark in [false, true] {
                defaults.set(isDark ? "dark" : "light", forKey: TerminalAppearance.storageKey)
                driver.reapply()
                for _ in 0..<5 { drain() }
                FamilyAppearanceTests.checkSettingsPanelEdges(in: settingsWindow, style: .solid)
                let material = findBackdrop(in: settingsWindow.contentView!)
                let chrome = WindowChrome.workspace(isDark: isDark)
                expect(material?.isOpaque == true && material?.layer?.backgroundColor == NSColor(chrome.background).cgColor,
                       "settings keeps the opaque terminal base for each appearance")
            }
        }
        for isDark in [false, true] {
            defaults.set(WorkspaceGradient.defaultStyle(isDark: isDark).rawValue, forKey: WorkspaceGradient.storageKey(isDark: isDark))
        }
        for name in ["Springfield Resident", "Prismatica", "Nord"] {
            let theme = TerminalThemeCatalog.shared.theme(id: "ghostty:" + name)!
            defaults.set(theme.palette.isDark ? "dark" : "light", forKey: TerminalAppearance.storageKey)
            driver.reapply()
            expect(TerminalThemePreferences.shared.select(theme.id), "apply complete application theme: " + name)
            for _ in 0..<5 { drain() }
            let chrome = WindowChrome.workspace(isDark: driver.isDark)
            expect(chrome.background == theme.palette.paneChrome.background
                && chrome.sidebarBackground == theme.palette.paneChrome.sidebarBackground
                && chrome.sidebarBackground != chrome.background,
                "settings and navigation use the active B2 planes: " + name)
            let backing = findBackdrop(in: settingsWindow.contentView!)?.layer?.backgroundColor
            expect(backing == NSColor(chrome.background).cgColor, "open settings repaints with the active theme: " + name)
            expect((settingsWindow.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == theme.palette.isDark,
                   "open settings native controls follow the palette: " + name)
            if let output = ProcessInfo.processInfo.environment["NATTY_SETTINGS_QA_DIR"],
               let view = settingsWindow.contentView,
               let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let directory = URL(fileURLWithPath: output, isDirectory: true)
                try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try! bitmap.representation(using: .png, properties: [:])!.write(
                    to: directory.appendingPathComponent("theme-" + name + ".png"))
            }
        }
        expect(TerminalThemePreferences.shared.reset(), "restore default after live application theme checks")
        checkSettingsPages(in: settingsWindow)
        expect(settingsOwner.isVisible && settingsOwner.frame == savedFrame,
               "resizing settings never resizes or hides the workspace: visible=\(settingsOwner.isVisible), before=\(savedFrame), after=\(settingsOwner.frame)")
        settingsModel.dismissSettings()
        expect(!settingsModel.showingSettings && settingsWindow.parent == nil
               && state.section == .files && state.presentation == savedPresentation,
               "closing settings detaches it and preserves the files workspace")
        expect(settingsOwner.frame == savedFrame, "settings does not resize the main window")
        settingsModel.showSettings()
        expect(settingsModel.showingSettings && SettingsWindowController.shared.window === settingsWindow
               && settingsWindow.parent === settingsOwner,
               "settings reopens the retained window above the main window")
        let reopenedIdentifiers = accessibilityElements(settingsWindow).compactMap {
            accessibilityValue($0, "accessibilityIdentifier") as? String
        }
        expect(reopenedIdentifiers.contains("settings.section.about"), "reopening settings retains the selected page")
        expect(!reopenedIdentifiers.contains("settings.back"), "standalone settings uses native window closing")
        settingsModel.dismissSettings()
        expect(!settingsModel.showingSettings && settingsOwner.isVisible,
               "closing settings again leaves the main window open")
        check(true, true, "settings navigation and closing preserve appearance")
        for legacyStyle in ["classic", "transparent", "automatic", "unknown"] {
            defaults.set(legacyStyle, forKey: "appearance.shellStyle")
            driver.reapply()
            let isTransparent = !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            expect(driver.isShellTransparent == isTransparent, "legacy style cannot disable the material")
            do {
                let rendered = GhosttyRuntime.controller.terminalConfiguration.rendered
                // Metal 透明仅用于露出应用自己的实色底板，不代表窗口透出桌面。
                let opacityLines = rendered.split(separator: "\n").filter { $0.hasPrefix("background-opacity =") }
                expect(opacityLines == ["background-opacity = 0"],
                       "the shared engine expose the app-owned reading background without duplicate opacity overrides")
            }
            check(true, true, "legacy style preserves sessions")
        }
        let backdrop = ShellBackdropView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        expect(backdrop.isOpaque, "wallpaper backing must block other windows instead of sampling them")
        expect(!backdrop.subviews.contains { $0 is NSVisualEffectView },
               "reading background does not sample desktop or other windows")
        let shellWindow = NSWindow(contentRect: backdrop.bounds, styleMask: [], backing: .buffered, defer: false)
        shellWindow.contentView = backdrop
        for isDark in [false, true] {
            let chrome = WindowChrome.resolve(isDark: isDark)
            backdrop.applyStyle(chrome)
            expect(backdrop.isOpaque && shellWindow.isOpaque && backdrop.subviews.isEmpty,
                   "the shell blocks desktop sampling")
            expect(backdrop.layer?.backgroundColor == NSColor(chrome.background).cgColor
                && backdrop.layer?.backgroundColor?.alpha == 1 && backdrop.layer?.sublayers?.isEmpty != false,
                   "the backdrop only draws the theme base")
        }
        let wallpaperScreen = CGRect(x: -1920, y: 120, width: 1920, height: 1080)
        let squareWallpaper = CGSize(width: 1000, height: 1000)
        expect(DesktopWallpaperLayout.imageFrame(imageSize: squareWallpaper, screenFrame: wallpaperScreen,
            scaling: .scaleProportionallyUpOrDown, allowsClipping: true) == CGRect(x: -1920, y: -300, width: 1920, height: 1920),
               "fill wallpaper crops centrally and preserves the external screen origin")
        expect(DesktopWallpaperLayout.imageFrame(imageSize: squareWallpaper, screenFrame: wallpaperScreen,
            scaling: .scaleProportionallyUpOrDown, allowsClipping: false) == CGRect(x: -1500, y: 120, width: 1080, height: 1080),
               "fit wallpaper preserves desktop margins")
        expect(DesktopWallpaperLayout.imageFrame(imageSize: squareWallpaper, screenFrame: wallpaperScreen,
            scaling: .scaleAxesIndependently, allowsClipping: true) == wallpaperScreen, "stretch follows the desktop setting")
        expect(DesktopWallpaperLayout.imageFrame(imageSize: squareWallpaper, screenFrame: wallpaperScreen,
            scaling: .scaleNone, allowsClipping: false) == CGRect(x: -1460, y: 160, width: 1000, height: 1000),
               "center wallpaper keeps its original size")
        let content = CGRect(x: 80, y: 40, width: 400, height: 300)
        expect(ShellLayout.contentFrame(content, isFloating: false) == content, "accessibility fallback retains existing terminal geometry")
        let floating = ShellLayout.contentFrame(content, isFloating: true)
        expect(floating == content, "floating content fills its pane without extra outer spacing")
        expect(ShellLayout.contentFrame(CGRect(x: 0, y: 0, width: 1, height: 1), isFloating: true).width == 1, "collapsed geometry never produces a negative terminal size")
        defaults.set("system", forKey: TerminalAppearance.storageKey)
        defaults.set("Dark", forKey: "AppleInterfaceStyle")
        // Override only this isolated UserDefaults object's global-domain read for system-mode cases.
        let method = class_getInstanceMethod(UserDefaults.self, #selector(UserDefaults.persistentDomain(forName:)))!
        let original = method_getImplementation(method)
        typealias DomainGetter = @convention(c) (AnyObject, Selector, NSString) -> NSDictionary?
        let originalGetter = unsafeBitCast(original, to: DomainGetter.self)
        var systemDark = false
        let domainBlock: @convention(block) (AnyObject, NSString) -> NSDictionary? = { object, name in
            if name as String == UserDefaults.globalDomain { return systemDark ? ["AppleInterfaceStyle": "Dark"] : [:] }
            return originalGetter(object, #selector(UserDefaults.persistentDomain(forName:)), name)
        }
        method_setImplementation(method, imp_implementationWithBlock(domainBlock))
        defer { method_setImplementation(method, original) }
        driver.reapply()
        check(false, false, "follow system light switches every surface")
        systemDark = true
        driver.reapply()
        check(true, true, "follow system dark switches every surface")
        var settings = TerminalSettings.load()
        settings.fontSize = 19
        settings.save()
        GhosttyRuntime.applyTerminalSettings()
        expect(TerminalSettings.load().fontSize == 19, "direct terminal settings still apply")
        expect(legacyKeys.map { defaults.string(forKey: $0) } == legacyValues, "theme preferences stay intact when terminal settings change")
        check(true, true, "settings change preserves preset colors and sessions")
        settings.fontSize = 17
        settings.save()
        GhosttyRuntime.applyTerminalSettings()
        expect(TerminalSettings.load().fontSize == 17, "restoring font size writes back")
        check(true, true, "restored settings preserve preset colors and sessions")
        expect(legacyKeys.map { defaults.string(forKey: $0) } == legacyValues, "old Ghostty preferences remain available for rollback")
        expect(defaults.string(forKey: "sidebar.material") == "liquidGlass", "obsolete preferences are retained")
        print("FamilyAppearanceTests passed: preset modes, legacy preference preservation, blocked overrides, preset-owned icon, settings navigation, opaque reading backgrounds, two native surfaces and retained buffers")
    }

    @MainActor static func checkSettingsPanelEdges(in window: NSWindow, style: WorkspaceGradient? = nil) {
        func navigationSplit(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView,
               split.identifier?.rawValue == "settings.navigationSplit" { return split }
            return view.subviews.lazy.compactMap { navigationSplit(in: $0) }.first
        }
        guard let content = window.contentView,
              let split = navigationSplit(in: content), split.arrangedSubviews.count == 2 else {
            FamilyAppearanceTests.expect(false, "settings keeps its production navigation and detail split")
            return
        }
        content.layoutSubtreeIfNeeded()
        let frame = split.convert(split.bounds, to: content)
        FamilyAppearanceTests.expect(abs(frame.minX - content.bounds.minX) < 1
            && abs(frame.minY - content.bounds.minY) < 1
            && abs(content.bounds.maxX - frame.maxX) < 1
            && abs(content.bounds.maxY - frame.maxY) < 1,
            "settings panels reach all four window edges")
        let sidebar = split.arrangedSubviews[0]
        let detail = split.arrangedSubviews[1]
        FamilyAppearanceTests.expect(split.dividerThickness == 0 && split.dividerColor.alphaComponent == 0,
            "settings uses a draggable seam without a divider")
        let sidebarFrame = sidebar.convert(sidebar.bounds, to: content)
        let detailFrame = detail.convert(detail.bounds, to: content)
        FamilyAppearanceTests.expect(abs(detailFrame.minX - sidebarFrame.maxX) < 1
            && abs(sidebarFrame.minX - frame.minX) < 1 && abs(detailFrame.maxX - frame.maxX) < 1
            && abs(sidebarFrame.minY - frame.minY) < 1 && abs(sidebarFrame.maxY - frame.maxY) < 1
            && abs(detailFrame.minY - frame.minY) < 1 && abs(detailFrame.maxY - frame.maxY) < 1,
            "settings navigation and detail meet edge to edge")
        let chrome = WindowChrome.workspace(isDark: AppearanceDriver.shared.isDark)
        let image = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
        content.cacheDisplay(in: content.bounds, to: image)
        let seam = Int((sidebarFrame.maxX * CGFloat(image.pixelsWide) / content.bounds.width).rounded())
        // 按整窗坐标取样，防止两栏各画一遍渐变，或被分区底色盖住。
        let gradient: NSBitmapImageRep?
        let style = style ?? WorkspaceGradient.defaultStyle(isDark: chrome.isDark)
        if style == .solid {
            gradient = nil
        } else {
            let palette = TerminalThemePreferences.selected(isDark: chrome.isDark).palette
            let reference = WorkspaceGradientLayer(colors: palette, style: style)
                .frame(width: content.bounds.width, height: content.bounds.height)
                .background(chrome.background)
            // 直接按窗口截图的倍率和色彩空间合成，避免对 colorAt 的通用 RGB 二次转换。
            let sample = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
            let context = NSGraphicsContext(bitmapImageRep: sample)!.cgContext
            let scale = CGFloat(image.pixelsWide) / content.bounds.width
            context.scaleBy(x: sample.size.width / content.bounds.width, y: sample.size.height / content.bounds.height)
            ImageRenderer(content: reference).render(rasterizationScale: scale) { _, draw in draw(context) }
            gradient = sample
        }
        for dx in -2...1 {
            let pixel = image.colorAt(x: seam + dx, y: image.pixelsHigh / 2)!
            let expected: NSColor
            if let gradient {
                expected = gradient.colorAt(x: seam + dx, y: gradient.pixelsHigh / 2)!
            } else {
                expected = NSColor(dx < 0 ? chrome.sidebarBackground : chrome.background).usingColorSpace(image.colorSpace)!
            }
            FamilyAppearanceTests.expect(pixel.alphaComponent == 1 && abs(pixel.redComponent - expected.redComponent) < 0.006
                && abs(pixel.greenComponent - expected.greenComponent) < 0.006
                && abs(pixel.blueComponent - expected.blueComponent) < 0.006,
                "settings \(style) seam at offset \(dx), size=\(content.bounds.size), actual=\(pixel), expected=\(expected)")
        }
        guard let close = window.standardWindowButton(.closeButton) else {
            FamilyAppearanceTests.expect(false, "settings keeps its native close button")
            return
        }
        let navigationInWindow = sidebar.convert(sidebar.bounds, to: nil)
        let closeInWindow = close.convert(close.bounds, to: nil)
        FamilyAppearanceTests.expect(!close.isHidden && navigationInWindow.contains(closeInWindow)
            && closeInWindow.midY > navigationInWindow.maxY - ShellLayout.compactTitlebarHeight,
            "the native close button stays inside the settings navigation header")
    }

    @MainActor static func checkSettingsPages(in window: NSWindow) {
        let pages = ["appearance", "gradient", "font", "terminal", "shortcuts", "systemIntegration", "about"]
        for size in [SettingsLayout.windowMinimumSize, SettingsLayout.windowDefaultSize, CGSize(width: 1800, height: 1000)] {
            window.setContentSize(size)
            for page in pages {
                for _ in 0..<5 { drain() }
                let navigationID = "settings.navigation." + page
                guard let button = accessibilityElements(window).first(where: {
                    accessibilityValue($0, "accessibilityIdentifier") as? String == navigationID
                }) else { expect(false, "settings category exists: " + page); return }
                let selector = NSSelectorFromString("accessibilityPerformPress")
                typealias Press = @convention(c) (AnyObject, Selector) -> Bool
                expect(unsafeBitCast(button.method(for: selector), to: Press.self)(button, selector),
                       "settings category activates: " + page)
                for _ in 0..<5 { drain() }
                FamilyAppearanceTests.checkSettingsPanelEdges(in: window)
                let identifiers = accessibilityElements(window).compactMap {
                    accessibilityValue($0, "accessibilityIdentifier") as? String
                }
                expect(Set(identifiers.filter { $0.hasPrefix("settings.section.") }) == ["settings.section." + page],
                       "only the selected page heading is exposed: " + page)
                expect(Set(identifiers.filter { $0.hasPrefix("settings.content.") }) == ["settings.content." + page],
                       "only the selected page scroll area is exposed: " + page)
                if page == "gradient" {
                    expect(identifiers.contains("gradients.theme"), "gradient previews identify the active theme")
                    FamilyAppearanceTests.checkGradientCards(in: window, size: size)
                    expect(!identifiers.contains("themes.search"), "gradient previews do not expose the theme catalog")
                }
                if page == "appearance" {
                    expect(!identifiers.contains("appearance.gradientStyle") && !identifiers.contains(where: { $0.hasPrefix("gradients.card.") }),
                           "gradient controls live on their own page")
                    let cards = accessibilityElements(window).filter {
                        (accessibilityValue($0, "accessibilityIdentifier") as? String)?.hasPrefix("themes.card.") == true
                    }
                    let frames = cards.map { accessibilityFrame($0) }
                    let top = frames.map(\.maxY).max() ?? 0
                    let row = frames.filter { abs($0.maxY - top) < 1 }
                    let columns = size == SettingsLayout.windowMinimumSize ? 2 : size == SettingsLayout.windowDefaultSize ? 3 : 4
                    expect(row.count == columns, "theme grid has \(columns) columns at \(size.width)pt")
                    // 无障碍框含卡片下方名称；终端预览本身仍是 3:2。
                    let titleBlock: CGFloat = 6 + 20
                    expect(row.allSatisfy { abs($0.width - ($0.height - titleBlock) * 1.5) <= 1.5 },
                           "theme previews keep their 3:2 proportions under the title")
                    if size == SettingsLayout.windowDefaultSize {
                        expect(row.allSatisfy { abs($0.width - 288) <= 1 }, "default preview cards fit the sample at 288 × 192pt")
                        for themeID in ["ghostty:0x96f", "ghostty:3024 Day"] {
                            let theme = TerminalThemeCatalog.shared.theme(id: themeID)!
                            let isDark = theme.palette.isDark
                            UserDefaults.standard.set(isDark ? "dark" : "light", forKey: TerminalAppearance.storageKey)
                            AppearanceDriver.shared.reapply()
                            for _ in 0..<5 { drain() }
                            let catalogIDs = accessibilityElements(window).compactMap {
                                accessibilityValue($0, "accessibilityIdentifier") as? String
                            }
                            expect(!catalogIDs.contains("themes.filter"), "theme catalog has no independent brightness filter")
                            let visibleThemeIDs = catalogIDs.filter { $0.hasPrefix("themes.card.") }
                                .map { String($0.dropFirst("themes.card.".count)) }
                            expect(!visibleThemeIDs.isEmpty && visibleThemeIDs.allSatisfy {
                                let visible = TerminalThemeCatalog.shared.theme(id: $0)!
                                return visible.palette.isDark == isDark
                            }, "every visible card matches the selected appearance")
                            guard let card = accessibilityElements(window).first(where: {
                                accessibilityValue($0, "accessibilityIdentifier") as? String == "themes.card." + themeID
                            }) else { expect(false, "theme card is visible: " + themeID); return }
                            let candidateEdge = themePreviewTopEdge(of: card, in: window)
                            expect(unsafeBitCast(card.method(for: selector), to: Press.self)(card, selector),
                                   "theme card activates: " + themeID)
                            for _ in 0..<5 { drain() }
                            expect(TerminalThemePreferences.selected(isDark: isDark).id == themeID,
                                   "theme card saves to the current appearance")
                            expect(window.attachedSheet == nil, "applying a theme stays on the appearance page")
                            expect(TerminalAppearance.stored().resolvesDark() == isDark
                                   && (window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
                                       == isDark,
                                   "selecting a theme preserves the matching appearance and native window brightness")
                            expect(GhosttyRuntime.controller.theme == theme.configuration
                                   && (GhosttyRuntime.controller.effectiveColorScheme == .dark) == theme.palette.isDark,
                                   "theme card updates the engine and window together")
                            let selectedEdge = themePreviewTopEdge(of: card, in: window)
                            expect(zip(candidateEdge, selectedEdge).allSatisfy { abs($0 - $1) < 0.02 },
                                   "applying a theme leaves its B2 preview edge unchanged: " + themeID)
                        }
                        UserDefaults.standard.set("dark", forKey: TerminalAppearance.storageKey)
                        AppearanceDriver.shared.reapply()
                    }
                    expect(TerminalThemePreferences.shared.select("ghostty:TokyoNight", isDark: true),
                           "select a theme outside the first visible catalog rows")
                    for _ in 0..<5 { drain() }
                    for appearance in ["light", "dark"] {
                        let id = "themes.summary." + appearance
                        expect(identifiers.contains(id), "saved theme remains visible above the catalog: " + id)
                        if appearance == "dark" {
                            let summary = accessibilityElements(window).first {
                                accessibilityValue($0, "accessibilityIdentifier") as? String == id
                            }
                            expect(summary.map { (accessibilityValue($0, "accessibilityValue") as? String)?.contains("TokyoNight") == true } == true,
                                   "summary names the selected theme even when its card is off-screen")
                        }
                    }
                    expect(TerminalThemePreferences.shared.reset(), "restore theme after settings check")
                }
                expect(!accessibilityElements(window).contains {
                    accessibilityValue($0, "accessibilityRole") as? String == "AXScrollBar"
                }, "settings pages and sidebar expose no scrollbars: " + page)
                if page == "appearance" {
                    expect(!identifiers.contains(where: { $0.hasPrefix("settings.preset.") }),
                           "appearance has no obsolete preset or colored icon picker")
                    expect(!identifiers.contains("settings.navigation.appIcon"), "no separate icon settings remain")
                }

                if let output = ProcessInfo.processInfo.environment["NATTY_SETTINGS_QA_DIR"],
                   let view = window.contentView,
                   let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let directory = URL(fileURLWithPath: output, isDirectory: true)
                    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let file = directory.appendingPathComponent("\(page)-\(Int(size.width))x\(Int(size.height))-dark.png")
                    try! bitmap.representation(using: .png, properties: [:])!.write(to: file)
                }
            }
        }
        print("CHECKED: all seven independent settings pages at minimum, common and large window sizes; hidden pages excluded from accessibility; preset appearance retained")
    }

    @MainActor static func checkGradientCards(in window: NSWindow, size: CGSize) {
        let isDark = AppearanceDriver.shared.isDark
        let key = WorkspaceGradient.storageKey(isDark: isDark)
        let otherKey = WorkspaceGradient.storageKey(isDark: !isDark)
        let otherChoice = UserDefaults.standard.string(forKey: otherKey)
        let styles = WorkspaceGradient.allCases
        let columns = size == SettingsLayout.windowMinimumSize ? 2 : size == SettingsLayout.windowDefaultSize ? 3 : 4
        func element(_ identifier: String) -> NSObject? {
            accessibilityElements(window).first { accessibilityValue($0, "accessibilityIdentifier") as? String == identifier }
        }
        func press(_ button: NSObject) {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            typealias Press = @convention(c) (AnyObject, Selector) -> Bool
            expect(unsafeBitCast(button.method(for: selector), to: Press.self)(button, selector), "gradient control activates")
            for _ in 0..<3 { drain() }
        }
        guard let first = element("gradients.card." + styles[0].id), let content = window.contentView else {
            expect(false, "first gradient is accessible")
            return
        }
        let frame = window.convertFromScreen(accessibilityFrame(first))
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        guard let scroll = hit?.enclosingScrollView ?? (hit as? NSScrollView), let document = scroll.documentView else {
            expect(false, "gradient grid scrolls at \(size)")
            return
        }
        // LazyVGrid 只创建视口附近的卡片，逐行滚动后检查，不能要求首屏包含全部 16 项。
        let clip = scroll.contentView
        let start = clip.bounds.origin
        for rowStart in stride(from: 0, to: styles.count, by: columns) {
            let offset = CGFloat(rowStart / columns) * (frame.height + Theme.Space.xl)
            let y = document.isFlipped ? min(offset, max(0, document.bounds.height - clip.bounds.height)) : max(0, start.y - offset)
            clip.scroll(to: CGPoint(x: start.x, y: y))
            scroll.reflectScrolledClipView(clip)
            for _ in 0..<3 { drain() }
            var frames: [CGRect] = []
            for style in styles.dropFirst(rowStart).prefix(columns) {
                let id = "gradients.card." + style.id
                guard let card = element(id) else { expect(false, "missing gradient \(id) at \(size)"); return }
                let names = ["accessibilityTitle", "accessibilityLabel"].compactMap { accessibilityValue(card, $0) as? String }
                expect(names.contains(style.title), "gradient title \(id): \(names)")
                let rect = accessibilityFrame(card)
                expect(abs(rect.width - (rect.height - 26) * 16 / 9) <= 2, "16:9 gradient preview: " + id)
                if let previous = frames.last {
                    expect(abs(rect.midY - previous.midY) < 1 && rect.minX >= previous.maxX,
                           "\(columns) gradient columns at \(size)")
                }
                frames.append(rect)
                if size == SettingsLayout.windowDefaultSize {
                    press(card)
                    expect(UserDefaults.standard.string(forKey: key) == style.rawValue,
                           "gradient selection persists: " + id)
                    expect(element(id).flatMap { accessibilityValue($0, "accessibilityValue") as? String } == String(localized: "In Use"),
                           "selected gradient is announced: " + id)
                }
            }
        }
        clip.scroll(to: start)
        scroll.reflectScrolledClipView(clip)
        if size == SettingsLayout.windowDefaultSize {
            guard let reset = element("gradients.reset") else { expect(false, "gradient reset available"); return }
            press(reset)
            expect(UserDefaults.standard.string(forKey: key) == WorkspaceGradient.defaultStyle(isDark: isDark).rawValue,
                   "reset restores the active appearance’s gradient")
            expect(UserDefaults.standard.string(forKey: otherKey) == otherChoice,
                   "select and reset leave the other appearance unchanged")
        }
    }

    @MainActor static func themePreviewTopEdge(of card: NSObject, in window: NSWindow) -> [CGFloat] {
        let view = window.contentView!
        let frame = view.convert(window.convertFromScreen(accessibilityFrame(card)), from: nil)
        let top = view.isFlipped ? frame.minY : view.bounds.maxY - frame.maxY
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let x = Int(frame.midX * CGFloat(bitmap.pixelsWide) / view.bounds.width)
        let y = Int((top + 1.5) * CGFloat(bitmap.pixelsHigh) / view.bounds.height)
        let color = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        return [color.redComponent, color.greenComponent, color.blueComponent]
    }

    @MainActor static func accessibilityValue(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    @MainActor static func accessibilityFrame(_ object: NSObject) -> CGRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        typealias Frame = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(object.method(for: selector), to: Frame.self)(object, selector)
    }

    @MainActor static func accessibilityElements(_ root: NSObject) -> [NSObject] {
        var seen = Set<ObjectIdentifier>()
        func walk(_ object: NSObject) -> [NSObject] {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return [] }
            let children = accessibilityValue(object, "accessibilityChildren") as? [NSObject] ?? []
            return [object] + children.flatMap(walk)
        }
        return walk(root)
    }

    @MainActor static func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
}
