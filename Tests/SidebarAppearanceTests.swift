import AppKit
import ObjectiveC
import SwiftUI
@testable import Natty

/// 切换工作区时检查面板交界和窗口边缘；不启动终端或 SSH。
@main enum SidebarAppearanceTests {
    @MainActor static func main() {
        let suite = "natty.sidebar-appearance.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let getter = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults"))!
        let previous = method_getImplementation(getter)
        let block: @convention(block) (AnyObject) -> UserDefaults = { _ in defaults }
        method_setImplementation(getter, imp_implementationWithBlock(block))
        defer {
            method_setImplementation(getter, previous)
            defaults.removePersistentDomain(forName: suite)
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let model = AppModel()
        let state = model.mainWindow
        state.commandLibrarySplitRatio = 0.5
        state.presentation.sidebarCollapsed = false
        let host = NSHostingController(rootView: RootView(model: model, window: state))
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .resizable, .fullSizeContentView]
        window.setContentSize(NSSize(width: 1100, height: 720))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let driver = AppearanceDriver.shared
        checkTerminalCardFill()
        for isDark in [false, true] {
            defaults.set(isDark ? "dark" : "light", forKey: TerminalAppearance.storageKey)
            for preset in AppThemePreset.allCases {
                driver.selectPreset(preset)
                for section in [AppSection.terminals, .files, .commands] {
                    model.showSection(section, in: state)
                    for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                    window.contentView?.layoutSubtreeIfNeeded()
                    guard let split = SidebarAppearanceTests.navigationSplit(in: host.view),
                          let item = split.splitViewItems.first else { fatalError("missing production navigation split") }
                    SidebarAppearanceTests.expect(item.canCollapse, "工作区导航仍可折叠")
                    let backdrops = views(of: ShellBackdropView.self, in: host.view)
                    expect(backdrops.count == 1 && backdrops.first?.isOpaque == true,
                           "\(section) 的面板共用不透明主题底板")
                    let materials = views(of: NSVisualEffectView.self, in: split.splitView.arrangedSubviews[0])
                    SidebarAppearanceTests.expect(!materials.contains { $0.material == .sidebar && $0.blendingMode == .behindWindow },
                        "导航不采样桌面材质")
                    SidebarAppearanceTests.expect(split.splitView.dividerColor.alphaComponent == 0
                        && split.splitView.dividerThickness == 0,
                        "navigation hides its separator while preserving the resize geometry: section=\(section), width=\(split.splitView.dividerThickness), alpha=\(split.splitView.dividerColor.alphaComponent)")
                    let chrome = WindowChrome.workspace(isDark: isDark)
                    let styles: [WorkspaceGradient] = section == .terminals && preset == .system
                        ? WorkspaceGradient.allCases : [.solid, .diagonal, .sidebarDiffusion]
                    for style in styles {
                        defaults.set(style.rawValue, forKey: WorkspaceGradient.storageKey)
                        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                        SidebarAppearanceTests.checkSidebarSeam(in: host.view, split: split.splitView, chrome: chrome, style: style)
                    }
                    let edge = split.splitView.arrangedSubviews[0].frame.maxX
                    let drawn = NSRect(x: edge, y: 0, width: 0, height: split.splitView.bounds.height)
                    let handle = split.splitView(split.splitView, effectiveRect: drawn, forDrawnRect: drawn, ofDividerAt: 0)
                    expect(handle.minX <= edge - 4 && handle.maxX >= edge + 4,
                           "相接的两栏之间保留可拖动的命中区域")
                    SidebarAppearanceTests.expect(SidebarAppearanceTests.navigationSplit(in: host.view,
                        identifier: "workspace.inspectorSplit") == nil, "旧右栏没有保留隐藏占位")
                    SidebarAppearanceTests.expect(split.splitView.arrangedSubviews.count == 2,
                        "主窗口仅有导航和内容两列")
                    do {
                        SidebarAppearanceTests.expect(window.toolbar == nil, "各页标题与操作位于各自面板内")
                        SidebarAppearanceTests.expect(split.splitView.arrangedSubviews.allSatisfy {
                            ($0.layer?.cornerRadius ?? 0) == 0
                        },
                            "导航与正文在上下两端均为直角")
                        let content = window.contentView!
                        if section == .commands {
                            let detail = split.splitView.arrangedSubviews[1]
                            for distance in [-3, 3] {
                                let point = CGPoint(x: detail.bounds.midX + CGFloat(distance), y: detail.bounds.midY)
                                let hit = content.hitTest(content.superview!.convert(point, from: detail))
                                expect(hit is PaneDividerView, "命令交界的左右两侧均可拖动")
                            }
                        }
                        let frame = split.splitView.convert(split.splitView.bounds, to: content)
                        SidebarAppearanceTests.expect(abs(frame.minX - content.bounds.minX) < 1
                            && abs(frame.minY - content.bounds.minY) < 1
                            && abs(content.bounds.maxX - frame.maxX) < 1
                            && abs(content.bounds.maxY - frame.maxY) < 1,
                            "terminal, files and commands reach all four window edges")
                        let hasScrollBar = SidebarAppearanceTests.accessibilityElements(window).contains {
                            SidebarAppearanceTests.accessibilityValue($0, "accessibilityRole") as? String == "AXScrollBar"
                        }
                        SidebarAppearanceTests.expect(!hasScrollBar, "\(section) 页面不暴露 AXScrollBar")
                    }
                }
            }
        }
        checkSplitShade()
        checkSplitFocusCutout()
        defaults.set("system", forKey: TerminalAppearance.storageKey)
        driver.reapply()
        SidebarAppearanceTests.expect(driver.isDark == TerminalAppearance.systemIsDark, "follow system appearance")
        print("SidebarAppearanceTests passed: opaque B2 panes, accessibility fallback, square navigation and native split geometry")
    }

    @MainActor static func checkTerminalCardFill() {
        for isDark in [false, true] {
            let chrome = WindowChrome.workspace(isDark: isDark)
            let fill = TerminalCardFill(color: chrome.readingBackground).frame(width: 16, height: 16)
            let image = ImageRenderer(content: fill).cgImage!
            let pixel = NSBitmapImageRep(cgImage: image).colorAt(x: 8, y: 8)!
            SidebarAppearanceTests.expect(pixel.alphaComponent == 1, "阅读区始终不透明")
        }
    }

    @MainActor static func checkSplitShade() {
        let white = Natty.RGBColor(red: 1, green: 1, blue: 1)
        let black = Natty.RGBColor(red: 0, green: 0, blue: 0)
        let warm = RGBColor(ghosttyHex: "F3E6C8")!
        let neutralDark = RGBColor(ghosttyHex: "1B1B1B")!
        let neutralLight = RGBColor(ghosttyHex: "E6E6E6")!
        let focusWhite = TerminalCanvas.splitFocusShade(background: white, isTransparencyReduced: false, isContrastIncreased: false)
        let recessWhite = TerminalCanvas.splitRecessShade(background: white, isTransparencyReduced: false, isContrastIncreased: false)
        expect(focusWhite.opacity < 0.02, "纯白底不再铺一层看不见的白")
        expect(recessWhite.opacity > 0.05, "纯白底靠压暗非焦点拉开差别")
        let focusBlack = TerminalCanvas.splitFocusShade(background: black, isTransparencyReduced: false, isContrastIncreased: false)
        let recessBlack = TerminalCanvas.splitRecessShade(background: black, isTransparencyReduced: false, isContrastIncreased: false)
        expect(recessBlack.opacity < 0.02, "纯黑底不再铺一层看不见的黑")
        expect(focusBlack.opacity > 0.08, "纯黑底靠提亮焦点拉开差别")
        let focusWarm = TerminalCanvas.splitFocusShade(background: warm, isTransparencyReduced: false, isContrastIncreased: false)
        let recessWarm = TerminalCanvas.splitRecessShade(background: warm, isTransparencyReduced: false, isContrastIncreased: false)
        expect(focusWarm.red > focusWarm.blue + 0.04 && recessWarm.red > recessWarm.blue + 0.04,
               "暖色光影沿原色变化，不被洗成灰白")
        expect(focusWarm.opacity < 0.46, "暖色聚焦罩比纯白叠层更收着")
        let solidRecess = TerminalCanvas.splitRecessShade(background: white, isTransparencyReduced: true, isContrastIncreased: false)
        let solidFocus = TerminalCanvas.splitFocusShade(background: black, isTransparencyReduced: false, isContrastIncreased: true)
        expect(solidRecess.opacity > recessWhite.opacity && solidFocus.opacity > focusBlack.opacity,
               "减少透明度或增强对比度时光影对比更实")
        let darkFocus = TerminalCanvas.splitFocusShade(background: neutralDark, isTransparencyReduced: false, isContrastIncreased: false)
        let darkRecess = TerminalCanvas.splitRecessShade(background: neutralDark, isTransparencyReduced: false, isContrastIncreased: false)
        let lightFocus = TerminalCanvas.splitFocusShade(background: neutralLight, isTransparencyReduced: false, isContrastIncreased: false)
        let lightRecess = TerminalCanvas.splitRecessShade(background: neutralLight, isTransparencyReduced: false, isContrastIncreased: false)
        expect(abs(darkFocus.opacity - 0.055) < 0.001 && abs(darkRecess.opacity - 0.24) < 0.001,
               "普通深色主题保持原来的提亮和压暗")
        expect(abs(lightFocus.opacity - 0.46) < 0.001 && abs(lightRecess.opacity - 0.036) < 0.001,
               "普通浅色主题保持原来的提亮和压暗")
    }

    /// 挖空滑移：聚焦区露出底色，其余分屏压暗，分屏以外不铺；不能滑移时动画为空。
    @MainActor static func checkSplitFocusCutout() {
        let canvas = CGSize(width: 80, height: 40)
        let layout = CGRect(x: 0, y: 0, width: 60, height: 40)
        let focused = CGRect(x: 0, y: 0, width: 30, height: 40)
        let recess = SplitShade(red: 0, green: 0, blue: 0, opacity: 0.5)
        let plain = cutoutImage(canvas: canvas, layout: layout, focused: focused, isSplit: true,
            recess: recess, light: SplitShade(red: 1, green: 1, blue: 1, opacity: 0), background: .white)
        let hole = pixel(plain, canvas: canvas, x: 15, y: 20)
        let dimmed = pixel(plain, canvas: canvas, x: 45, y: 20)
        let aside = pixel(plain, canvas: canvas, x: 70, y: 20)
        expect(hole.redComponent > 0.92 && hole.alphaComponent > 0.95, "挖空后的聚焦区保持底色，不另铺白")
        expect(dimmed.redComponent < hole.redComponent - 0.25, "未聚焦分屏被整块压暗")
        expect(aside.redComponent > 0.92, "压暗层停在分屏区域，不盖住右侧命令栏")
        let single = cutoutImage(canvas: canvas, layout: layout, focused: focused, isSplit: false,
            recess: recess, light: SplitShade(red: 1, green: 1, blue: 1, opacity: 0), background: .white)
        expect(pixel(single, canvas: canvas, x: 45, y: 20).redComponent > 0.92, "单屏不渲染压暗层")
        let lit = cutoutImage(canvas: canvas, layout: layout, focused: focused, isSplit: true,
            recess: recess, light: SplitShade(red: 1, green: 1, blue: 1, opacity: 0.5), background: Color(white: 0.2))
        let litHole = pixel(lit, canvas: canvas, x: 15, y: 20)
        let litDim = pixel(lit, canvas: canvas, x: 45, y: 20)
        expect(litHole.redComponent > litDim.redComponent + 0.2, "提亮层与挖空对齐，焦点比压暗区更亮")
        let signature = "v(a+b)"
        expect(TerminalCanvas.focusLightAnimation(animated: PaneLayout.animatesFocusSlide(
            previousSignature: signature, signature: signature, isSplit: true, isDragging: true, isMotionReduced: false)) == nil,
            "拖动分隔线时挖空不滑移")
        expect(TerminalCanvas.focusLightAnimation(animated: PaneLayout.animatesFocusSlide(
            previousSignature: signature, signature: signature, isSplit: true, isDragging: false, isMotionReduced: false)) != nil
            && TerminalCanvas.focusLightDuration == 0.30,
            "只改焦点时挖空按 0.30 秒光影曲线滑移")
    }

    @MainActor static func cutoutImage(canvas: CGSize, layout: CGRect, focused: CGRect, isSplit: Bool, recess: SplitShade, light: SplitShade, background: Color) -> NSBitmapImageRep {
        let root = SplitFocusBackdrop(
            isSplit: isSplit, layout: layout, focusedFrame: focused, focusedID: UUID(),
            recessFill: recess.color, focusShade: light, focusLightAnimation: nil,
            cutoutID: "test.splitFocusCutout", lightID: "test.splitFocusLight"
        )
        .frame(width: canvas.width, height: canvas.height)
        .background(background)
        let renderer = ImageRenderer(content: root)
        renderer.scale = 1
        return NSBitmapImageRep(cgImage: renderer.cgImage!)
    }

    @MainActor static func pixel(_ bitmap: NSBitmapImageRep, canvas: CGSize, x: CGFloat, y: CGFloat) -> NSColor {
        let px = min(bitmap.pixelsWide - 1, max(0, Int(x / canvas.width * CGFloat(bitmap.pixelsWide))))
        let py = min(bitmap.pixelsHigh - 1, max(0, Int(y / canvas.height * CGFloat(bitmap.pixelsHigh))))
        return bitmap.colorAt(x: px, y: py)!.usingColorSpace(.sRGB)!
    }

    @MainActor static func checkSidebarSeam(in root: NSView, split: NSSplitView, chrome: WindowChrome, style: WorkspaceGradient) {
        let sidebar = split.arrangedSubviews[0]
        let edge = sidebar.convert(sidebar.bounds, to: root).maxX
        let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
        root.cacheDisplay(in: root.bounds, to: bitmap)
        let x = Int(((edge - root.bounds.minX) * CGFloat(bitmap.pixelsWide) / root.bounds.width).rounded())
        let left = NSColor(chrome.sidebarBackground).usingColorSpace(bitmap.colorSpace)!
        let right = NSColor(chrome.background).usingColorSpace(bitmap.colorSpace)!
        // 以整窗渐变为参照，两侧都要与对应位置的颜色一致。
        let gradient: NSBitmapImageRep?
        if style == .solid {
            gradient = nil
        } else {
            let palette = TerminalThemePreferences.selected(isDark: chrome.isDark).palette
            let reference = WorkspaceGradientLayer(colors: palette, style: style)
                .frame(width: root.bounds.width, height: root.bounds.height)
                .background(chrome.background)
            // 直接按窗口截图的倍率和色彩空间合成，避免对 colorAt 的通用 RGB 二次转换。
            let sample = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
            let context = NSGraphicsContext(bitmapImageRep: sample)!.cgContext
            let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
            context.scaleBy(x: sample.size.width / root.bounds.width, y: sample.size.height / root.bounds.height)
            ImageRenderer(content: reference).render(rasterizationScale: scale) { _, draw in draw(context) }
            gradient = sample
        }
        for y in [2, bitmap.pixelsHigh / 4, bitmap.pixelsHigh * 3 / 4, bitmap.pixelsHigh - 3] {
            for dx in -3...2 {
                let expected: NSColor
                if let gradient {
                    expected = gradient.colorAt(x: x + dx, y: y)!
                } else {
                    expected = dx < 0 ? left : right
                }
                let pixel = bitmap.colorAt(x: x + dx, y: y)!
                SidebarAppearanceTests.expect(pixel.alphaComponent == 1
                    && abs(pixel.redComponent - expected.redComponent) < 0.006
                    && abs(pixel.greenComponent - expected.greenComponent) < 0.006
                    && abs(pixel.blueComponent - expected.blueComponent) < 0.006,
                    "\(style) 交界两侧无竖线、阴影或漏底，dx=\(dx), y=\(y), actual=\(pixel), expected=\(expected)")
            }
        }
    }

    @MainActor static func views<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        let children = view.subviews.flatMap { views(of: type, in: $0) }
        return (view as? T).map { [$0] + children } ?? children
    }

    @MainActor static func navigationSplit(in view: NSView, identifier: String = "workspace.navigationSplit") -> NSSplitViewController? {
        if let split = view as? NSSplitView,
           split.identifier?.rawValue == identifier { return split.delegate as? NSSplitViewController }
        for child in view.subviews {
            if let split = SidebarAppearanceTests.navigationSplit(in: child, identifier: identifier) { return split }
        }
        return nil
    }

    @MainActor static func accessibilityValue(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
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

    static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
}
