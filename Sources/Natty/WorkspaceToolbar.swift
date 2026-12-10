import AppKit
import SwiftUI

/// 维护原生窗口标题与红绿灯位置；各页操作区由各自的岛承载。
struct WorkspaceToolbar: NSViewRepresentable {
    @ObservedObject var model: AppModel
    @ObservedObject var state: WindowState
    @ObservedObject private var appearance = AppearanceDriver.shared

    func makeCoordinator() -> Coordinator { Coordinator(model: model, state: state) }

    func makeNSView(context: Context) -> ToolbarAttachmentView {
        let view = ToolbarAttachmentView()
        view.onWindow = { [weak coordinator = context.coordinator] in coordinator?.attach(to: $0) }
        return view
    }

    func updateNSView(_ view: ToolbarAttachmentView, context: Context) {
        context.coordinator.update()
    }

    @MainActor
    final class Coordinator: NSObject {
        let model: AppModel
        let state: WindowState
        private weak var window: NSWindow?

        init(model: AppModel, state: WindowState) {
            self.model = model
            self.state = state
        }

        func attach(to window: NSWindow) {
            guard self.window !== window else { return }
            self.window = window
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isOpaque = true
            window.styleMask.insert(.fullSizeContentView)
            window.toolbar = nil
            window.titlebarSeparatorStyle = .none
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResize(_:)),
                name: NSWindow.didResizeNotification, object: window)
            update()
        }

        func update() {
            window?.backgroundColor = NSColor(WindowChrome.workspace(isDark: AppearanceDriver.shared.isDark).background)
            DispatchQueue.main.async { [weak self] in self?.updateTitleAndWindowButtons() }
            FocusedTerminal.shared.refreshSoon()
        }

        private func updateTitleAndWindowButtons() {
            guard let window else { return }
            let tab = model.selectedTab(in: state)
            let title = state.section == .commands ? String(localized: "Command Library")
                : state.presentation.filesVisible ? String(localized: "Files")
                : tab.map { model.sessionTitle($0) } ?? String(localized: "Natty")
            // 等当前布局完成后再更新标题。AppKit 会重置红绿灯，因此需要立即把它们对齐。
            if window.title != title { window.title = title }
            positionWindowButtons(in: window)
        }

        private func positionWindowButtons(in window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
            // 原生红绿灯放在导航岛内部，与各岛的 32pt 标题共用中心线。
            // 使用窗口坐标，避免每次布局在已移动的位置上累计偏移。
            for (index, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
                guard let button = window.standardWindowButton(kind), let parent = button.superview else { continue }
                let center = parent.convert(NSPoint(x: 18 + CGFloat(index) * 20,
                    y: window.frame.height - ShellLayout.compactHeaderHeight / 2), from: nil)
                button.setFrameOrigin(NSPoint(x: center.x - button.frame.width / 2,
                                              y: center.y - button.frame.height / 2))
            }
        }

        @objc private func windowDidResize(_ notification: Notification) { update() }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}

/// 左右侧栏共用扁平按钮，只在悬停和按下时显示底色。
struct WorkspaceSidebarToggle: View {
    let shortcut: AppShortcutID
    let systemImage: String
    let identifier: String
    let action: () -> Void
    @ObservedObject private var appearance = AppearanceDriver.shared

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Theme.Toolbar.iconFont)
                .frame(width: Theme.Toolbar.height, height: Theme.Toolbar.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceSidebarButtonStyle(chrome: WindowChrome.resolve(isDark: appearance.isDark)))
        .help(shortcut.title + " (" + AppShortcuts.display(for: shortcut) + ")")
        .accessibilityLabel(shortcut.title)
        .accessibilityIdentifier(identifier)
        .preferredColorScheme(appearance.interfaceColorScheme)
    }
}

private struct WorkspaceSidebarButtonStyle: ButtonStyle {
    let chrome: WindowChrome
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(chrome.text)
            .background(configuration.isPressed ? chrome.secondarySelectionFill
                        : isHovered ? chrome.hoverFill : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .onHover { isHovered = $0 }
            .clickableCursor()
    }
}

final class ToolbarAttachmentView: NSView {
    var onWindow: ((NSWindow) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.onWindow?(window)
            }
        }
    }
}
