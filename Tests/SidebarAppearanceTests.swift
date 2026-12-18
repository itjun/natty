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
                        defaults.set(style.rawValue, forKey: WorkspaceGradient.storageKey(isDark: isDark))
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
        SidebarAppearanceTests.checkSplitFrames()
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

    @MainActor static func checkSplitFrames() {
        let left = UUID(), right = UUID()
        let layout = PaneNode.split(SplitNode(id: UUID(), axis: .vertical, ratio: 0.5, leading: .leaf(left), trailing: .leaf(right)))
        for width in [801, 802] {
            let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: 400)
            let frames = ShellLayout.paneFrames(of: layout, in: bounds)
            SidebarAppearanceTests.expect(frames[left]!.maxX == frames[right]!.minX
                && frames[left]!.union(frames[right]!) == bounds, "分屏直角贴合，不预留灰缝")
        }
        SidebarAppearanceTests.expect(TerminalCanvas.focusShadeAnimation(animated: false) == nil
            && TerminalCanvas.focusShadeAnimation(animated: true) != nil, "拖动分屏时停用标题淡化动画")
        let bounds = CGRect(x: 0, y: 0, width: 80, height: 40)
        let frames = ShellLayout.paneFrames(of: layout, in: bounds)
        for isDark in [false, true] {
            for focusedID in [left, right] {
                let panes = ZStack {
                    // 用不透明色块模拟终端前景，确保蒙层也能盖住 ANSI 背景。
                    Color(.sRGB, red: 0, green: 1, blue: 0).zIndex(1)
                    TerminalCanvas.terminalSplitMask(
                        layout: bounds, frames: frames, focusedID: focusedID, isDark: isDark,
                        isContrastProtected: false, animation: nil)
                }
                .frame(width: bounds.width, height: bounds.height)
                let bitmap = NSBitmapImageRep(cgImage: ImageRenderer(content: panes).cgImage!)
                    .converting(to: .sRGB, renderingIntent: .default)!
                for (id, frame) in frames {
                    let pixel = bitmap.colorAt(x: Int(frame.midX), y: Int(frame.midY))!
                    if id == focusedID {
                        SidebarAppearanceTests.expect(pixel.redComponent < 0.01 && pixel.greenComponent > 0.99,
                            "选中分屏保留 ANSI 原色，actual=\(pixel)")
                    } else {
                        SidebarAppearanceTests.expect(pixel.redComponent < 0.01 && pixel.greenComponent < 0.99,
                            "深浅主题都只压暗未选中的分屏")
                    }
                }
            }
        }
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
