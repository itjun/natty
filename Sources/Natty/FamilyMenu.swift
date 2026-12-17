import AppKit
import SwiftUI

/// Commands are independent of presentation. Existing AppKit menus remain command models,
/// so their targets, validation, shortcuts and submenus survive native presentation.
@MainActor
struct FamilyMenuItem {
    var title: String
    var image: NSImage? = nil
    var enabled = true
    var checked = false
    var destructive = false
    var key = ""
    var modifiers: NSEvent.ModifierFlags = []
    var children: [FamilyMenuItem] = []
    var action: () -> Void = {}
    var isSeparator = false

    static var separator: Self { Self(title: "", enabled: false, isSeparator: true) }

    var shortcut: String {
        guard !key.isEmpty else { return "" }
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let special = ["\r": "↩", "\u{1b}": "⎋", "\t": "⇥", "\u{7f}": "⌫", " ": "␣",
                       "\u{f700}": "↑", "\u{f701}": "↓", "\u{f702}": "←", "\u{f703}": "→",
                       "\u{f728}": "⌦", "\u{f729}": "↖", "\u{f72b}": "↘", "\u{f72c}": "⇞", "\u{f72d}": "⇟"]
        let scalar = key.unicodeScalars.first?.value ?? 0
        let function = key.unicodeScalars.count == 1 && (0xf704...0xf726).contains(scalar) ? "F\(scalar - 0xf704 + 1)" : nil
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + (special[key] ?? function ?? key.uppercased())
    }

    static func commands(from menu: NSMenu) -> [Self] {
        menu.delegate?.menuWillOpen?(menu)
        menu.update()
        return menu.items.filter { !$0.isHidden }.map { item in
            if item.isSeparatorItem { return .separator }
            return Self(
                title: item.title, image: item.image, enabled: item.isEnabled, checked: item.state != .off,
                destructive: item.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) != nil,
                key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask,
                children: item.submenu.map { commands(from: $0) } ?? [],
                action: {
                    if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
                }
            )
        }
    }
}

/// 系统菜单负责绘制、键盘导航、子菜单和关闭行为。
@MainActor
final class FamilyMenuPresenter {
    static let shared = FamilyMenuPresenter()
    private(set) var activeMenu: NSMenu?
    static let applicationShortcutID = NSUserInterfaceItemIdentifier("app.menu.closeSelectedTerminal")
    var applicationShortcut: (() -> FamilyMenuItem?)?

    /// 菜单跟踪会绕过应用按键监视器。优先匹配应用的关闭目标，鼠标动作仍属于菜单行。
    private func prepareKeyEquivalent(in menu: NSMenu) {
        for item in menu.items where item.identifier == Self.applicationShortcutID { menu.removeItem(item) }
        guard let command = applicationShortcut?(), !command.key.isEmpty else { return }
        let shortcuts = Self.menu([command])
        let item = shortcuts.items[0]
        shortcuts.removeItem(item)
        item.identifier = Self.applicationShortcutID
        item.isHidden = true
        item.allowsKeyEquivalentWhenHidden = true
        menu.insertItem(item, at: 0)
    }

    func show(_ menu: NSMenu, with event: NSEvent, for view: NSView) {
        prepareKeyEquivalent(in: menu)
        activeMenu = menu
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        let origin = Self.contextMenuOrigin(for: menu, at: point, owner: view.window)
        if origin == point {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        } else {
            menu.popUp(positioning: nil, at: origin, in: nil)
        }
        activeMenu = nil
    }

    func show(_ items: [FamilyMenuItem], with event: NSEvent, for view: NSView) {
        show(Self.menu(items), with: event, for: view)
    }

    func show(_ items: [FamilyMenuItem], below view: NSView, selection: Bool = false,
              onDismiss: @escaping () -> Void = {}) {
        let menu = Self.menu(items)
        prepareKeyEquivalent(in: menu)
        activeMenu = menu
        let point = NSPoint(x: view.bounds.minX, y: view.isFlipped ? view.bounds.maxY : view.bounds.minY)
        menu.popUp(positioning: selection ? menu.items.first { $0.state == .on } : nil, at: point, in: view)
        activeMenu = nil
        onDismiss()
    }

    func show(_ items: [FamilyMenuItem], centeredBelow view: NSView) {
        show(items, below: view)
    }

    func show(_ items: [FamilyMenuItem], at point: NSPoint, owner: NSWindow,
              minWidth: CGFloat = 180, maxHeight: CGFloat = 640, above: CGFloat? = nil, centered: Bool = false) {
        let menu = Self.menu(items)
        prepareKeyEquivalent(in: menu)
        activeMenu = menu
        let origin = Self.contextMenuOrigin(for: menu, at: point, owner: owner)
        menu.popUp(positioning: nil, at: origin, in: nil)
        activeMenu = nil
    }

    private static func contextMenuOrigin(for menu: NSMenu, at point: NSPoint, owner: NSWindow?) -> NSPoint {
        // 窗口跨屏时，鼠标可能不在窗口占比最大的屏幕上。
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? owner?.screen else {
            return point
        }
        return Self.contextMenuOrigin(at: point, menuHeight: menu.size.height, visibleFrame: screen.visibleFrame)
    }

    static func contextMenuOrigin(at point: NSPoint, menuHeight: CGFloat, visibleFrame: NSRect) -> NSPoint {
        // AppKit 屏幕坐标向上递增。菜单从左上角向下展开，给上下边缘留出间距。
        let margin = min(8, max(0, (visibleFrame.height - menuHeight) / 2))
        let top = min(visibleFrame.maxY - margin, max(point.y, visibleFrame.minY + menuHeight + margin))
        return NSPoint(x: point.x, y: top)
    }

    /// macOS 27 起 AppKit 会隐藏菜单图标；preferredImageVisibility 声明只在最新 SDK 里。
    /// 运行时探测 setter，编译期不引用符号，旧 Xcode 也能编译。
    static func forceMenuImageVisible(_ item: NSMenuItem) {
        let selector = NSSelectorFromString("setPreferredImageVisibility:")
        guard item.responds(to: selector) else { return }
        let setter = unsafeBitCast(item.method(for: selector),
                                   to: (@convention(c) (NSObject, Selector, Int) -> Void).self)
        setter(item, selector, 1) // NSMenuItemImageVisibilityVisible
    }

    static func styleDestructiveTitle(_ item: NSMenuItem) {
        item.attributedTitle = NSAttributedString(
            string: item.title,
            attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)]
        )
    }

    func dismiss() {
        activeMenu?.cancelTracking()
        activeMenu = nil
    }

    static func menu(_ commands: [FamilyMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for command in commands {
            if command.isSeparator { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: command.title, action: nil, keyEquivalent: command.key)
            if command.destructive { Self.styleDestructiveTitle(item) }
            item.image = command.image
            if command.image != nil { Self.forceMenuImageVisible(item) }
            item.keyEquivalentModifierMask = command.modifiers
            item.isEnabled = command.enabled
            item.state = command.checked ? .on : .off
            if command.children.isEmpty {
                let target = NativeMenuAction(command.action)
                item.target = target
                item.action = #selector(NativeMenuAction.invokeMenuCommand(_:))
                item.representedObject = target
            } else {
                item.submenu = Self.menu(command.children)
            }
            menu.addItem(item)
        }
        return menu
    }
}

@MainActor
private final class NativeMenuAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func invokeMenuCommand(_ sender: NSMenuItem) { action() }
}
