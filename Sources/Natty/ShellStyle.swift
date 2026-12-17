import AppKit
import QuartzCore
import SwiftUI

enum ShellStyle {
    // 仅保留辅助功能偏好，底板始终不透明。
    static var isTransparent: Bool {
        !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }
}

/// 阅读区和导航区直接铺各自的不透明底色。
struct TerminalCardFill: View {
    let color: Color
    var body: some View { color }
}

enum ShellLayout {
    static let paneInset: CGFloat = 0
    static let paneVerticalInset: CGFloat = 0
    static let compactTitlebarHeight: CGFloat = 32
    static let compactHeaderHeight: CGFloat = 32
    static let titlebarActionWidth: CGFloat = 48
    static let fileOpacity: Double = 0
    /// 输入框与次级按钮保留主题底色。
    static let controlOpacity: Double = 0.45

    static func paneFrames(of node: PaneNode, in bounds: CGRect) -> [UUID: CGRect] {
        // 布局树为分隔器预留 1 pt。两侧共用同一条对齐像素的中线，拖动时也不会透出细缝。
        let halfDivider = PaneLayout.dividerSpacing / 2
        return PaneLayout.frames(of: node, in: bounds).mapValues { frame in
            let left = frame.minX > bounds.minX ? (frame.minX - halfDivider).rounded() : frame.minX
            let top = frame.minY > bounds.minY ? (frame.minY - halfDivider).rounded() : frame.minY
            let right = frame.maxX < bounds.maxX ? (frame.maxX + halfDivider).rounded() : frame.maxX
            let bottom = frame.maxY < bounds.maxY ? (frame.maxY + halfDivider).rounded() : frame.maxY
            return CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top))
        }
    }

    static func contentFrame(_ frame: CGRect, isFloating: Bool) -> CGRect {
        guard isFloating else { return frame }
        let horizontal = min(ShellLayout.paneInset, max(0, (frame.width - 1) / 2))
        let vertical = min(ShellLayout.paneVerticalInset, max(0, (frame.height - 1) / 2))
        return frame.insetBy(dx: horizontal, dy: vertical)
    }
}

private struct TransparentShellKey: EnvironmentKey {
    static let defaultValue = false
}

private struct WorkspaceTitlebarLeadingInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// 收起左栏后，首个面板标题为红绿灯和悬停按钮保留横向空间。
    var workspaceTitlebarLeadingInset: CGFloat {
        get { self[WorkspaceTitlebarLeadingInsetKey.self] }
        set { self[WorkspaceTitlebarLeadingInsetKey.self] = newValue }
    }

    var isShellTransparent: Bool {
        get { self[TransparentShellKey.self] }
        set { self[TransparentShellKey.self] = newValue }
    }
}

/// 主窗口和设置都按整窗尺寸绘制背景，切换页面或拖动分栏时光源位置不变。
struct WorkspaceBackdrop: View {
    let chrome: WindowChrome
    let style: WorkspaceGradient

    var body: some View {
        ShellBackdrop(chrome: chrome)
            .overlay {
                if style != .solid {
                    WorkspaceGradientLayer(
                        colors: TerminalThemePreferences.selected(isDark: chrome.isDark).palette,
                        style: style
                    )
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 用主题原色铺满不透明底板，不采样桌面。
struct ShellBackdrop: NSViewRepresentable {
    let chrome: WindowChrome

    func makeNSView(context: Context) -> ShellBackdropView {
        ShellBackdropView()
    }

    func updateNSView(_ view: ShellBackdropView, context: Context) {
        view.applyStyle(chrome)
    }
}

final class ShellBackdropView: NSView {
    override var isOpaque: Bool { true }

    func applyStyle(_ chrome: WindowChrome) {
        wantsLayer = true
        appearance = SystemTheme.appearance(isDark: chrome.isDark)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor(chrome.background).cgColor
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

enum DesktopWallpaperLayout {
    static func imageFrame(imageSize: CGSize, screenFrame: CGRect, scaling: NSImageScaling,
                           allowsClipping: Bool) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return screenFrame }
        if scaling == .scaleAxesIndependently { return screenFrame }
        var scale: CGFloat = 1
        if scaling != .scaleNone {
            let ratios = (screenFrame.width / imageSize.width, screenFrame.height / imageSize.height)
            scale = allowsClipping ? max(ratios.0, ratios.1) : min(ratios.0, ratios.1)
            if scaling == .scaleProportionallyDown { scale = min(1, scale) }
        }
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: screenFrame.midX - size.width / 2, y: screenFrame.midY - size.height / 2,
                      width: size.width, height: size.height)
    }
}

/// 滚动条已经从界面上拿掉，辅助功能树里也不再报 AXScrollBar。
struct ScrollBarAccessibilitySuppressor: NSViewRepresentable {
    func makeNSView(context: Context) -> Suppressor { Suppressor() }
    func updateNSView(_ view: Suppressor, context: Context) { view.suppress() }

    final class Suppressor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            suppress()
        }

        override func layout() {
            super.layout()
            suppress()
        }

        func suppress() {
            guard let root = window?.contentView else { return }
            suppress(in: root)
        }

        private func suppress(in view: NSView) {
            if let scroll = view as? NSScrollView {
                scroll.verticalScroller?.setAccessibilityElement(false)
                scroll.horizontalScroller?.setAccessibilityElement(false)
            }
            if let scroller = view as? NSScroller {
                scroller.setAccessibilityElement(false)
            }
            for child in view.subviews { suppress(in: child) }
        }
    }
}

/// 工作区连续铺满；边界由分栏容器负责，不再叠加卡片外框。
struct FloatingContentSurface: ViewModifier {
    var showsShadow = true
    @Environment(\.isShellTransparent) private var isTransparent
    @Environment(\.windowChrome) private var chrome

    func body(content: Content) -> some View {
        content.clipped()
    }
}
