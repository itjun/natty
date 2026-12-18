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

/// 右键菜单单独绘制，按钮弹出的下拉菜单仍交给系统。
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
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        // TextKit 的系统服务、替换菜单和辅助功能跟踪由 AppKit 处理。
        if let owner = view.window, !(view is NSTextView), let screen = Self.contextScreen(at: point, owner: owner) {
            showContext(FamilyMenuItem.commands(from: menu), at: point, owner: owner, screen: screen)
            return
        }
        prepareKeyEquivalent(in: menu)
        activeMenu = menu
        let origin = Self.contextMenuOrigin(for: menu, at: point, owner: view.window)
        if origin == point {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        } else {
            menu.popUp(positioning: nil, at: origin, in: nil)
        }
        activeMenu = nil
    }

    func show(_ items: [FamilyMenuItem], with event: NSEvent, for view: NSView) {
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        if let owner = view.window, let screen = Self.contextScreen(at: point, owner: owner) {
            showContext(items, at: point, owner: owner, screen: screen)
            return
        }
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
        if let screen = Self.contextScreen(at: point, owner: owner) {
            showContext(items, at: point, owner: owner, screen: screen)
            return
        }
        let menu = Self.menu(items)
        prepareKeyEquivalent(in: menu)
        activeMenu = menu
        let origin = Self.contextMenuOrigin(for: menu, at: point, owner: owner)
        menu.popUp(positioning: nil, at: origin, in: nil)
        activeMenu = nil
    }

    private func showContext(_ items: [FamilyMenuItem], at point: NSPoint, owner: NSWindow, screen: NSScreen) {
        guard items.contains(where: { !$0.isSeparator }) else { return }
        let menu = QuietContextMenu()
        Self.populate(menu, with: items)
        prepareKeyEquivalent(in: menu)
        activeMenu = menu
        let action = menu.track(items, at: point, owner: owner, screen: screen)
        if activeMenu === menu { activeMenu = nil }
        action?()
    }

    private static func contextScreen(at point: NSPoint, owner: NSWindow) -> NSScreen? {
        guard NSApp.isActive, owner.isVisible, !NSWorkspace.shared.isVoiceOverEnabled else { return nil }
        return Self.screen(at: point, owner: owner)
    }

    private static func screen(at point: NSPoint, owner: NSWindow?) -> NSScreen? {
        // 窗口跨屏时，鼠标可能不在窗口占比最大的屏幕上。
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? owner?.screen
    }

    private static func contextMenuOrigin(for menu: NSMenu, at point: NSPoint, owner: NSWindow?) -> NSPoint {
        guard let screen = Self.screen(at: point, owner: owner) else { return point }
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
        Self.populate(menu, with: commands)
        return menu
    }

    private static func populate(_ menu: NSMenu, with commands: [FamilyMenuItem]) {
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
    }
}

@MainActor
private final class NativeMenuAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func invokeMenuCommand(_ sender: NSMenuItem) { action() }
}

/// 跟 NSMenu 一样同步跟踪，弹出期间不把键盘焦点从终端移走。
@MainActor
private final class QuietContextMenu: NSMenu {
    private var panels: [QuietMenuPanel] = []
    private var isCancelled = false
    private var prefix = ""
    private var lastKeyTime: TimeInterval = 0
    private var pendingClose: (panel: QuietMenuPanel, index: Int?, due: Date)?

    override func cancelTracking() { isCancelled = true }

    func track(_ commands: [FamilyMenuItem], at point: NSPoint, owner: NSWindow, screen: NSScreen) -> (() -> Void)? {
        let root = QuietMenuPanel(commands, at: point, screen: screen, appearance: owner.effectiveAppearance)
        panels.append(root)
        let wasAcceptingMoves = owner.acceptsMouseMovedEvents
        owner.acceptsMouseMovedEvents = true
        defer {
            owner.acceptsMouseMovedEvents = wasAcceptingMoves
            pendingClose = nil
            closePanels(after: -1)
        }

        // 有的入口在按下时打开，有的在松开时打开。首次原地松开不选中菜单项。
        var isSelecting = false
        while !isCancelled && owner.isVisible && NSApp.isActive {
            if let close = pendingClose, close.due <= Date() {
                pendingClose = nil
                select(close.index, in: close.panel)
            }
            guard let event = NSApp.nextEvent(matching: .any, until: pendingClose?.due ?? Date(timeIntervalSinceNow: 0.15),
                                              inMode: .eventTracking, dequeue: true) else { continue }
            if isCancelled {
                NSApp.postEvent(event, atStart: true)
                break
            }
            switch event.type {
            case .keyDown:
                pendingClose = nil
                if let action = handleKey(event) { return action }
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp,
                 .mouseMoved, .leftMouseDragged, .rightMouseDragged, .scrollWheel:
                let location = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
                let isDown = event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown
                let isUp = event.type == .leftMouseUp || event.type == .rightMouseUp
                if isUp && !isSelecting { continue }
                let isDrag = event.type == .leftMouseDragged || event.type == .rightMouseDragged
                if isDown || (isDrag && hypot(location.x - point.x, location.y - point.y) >= 4) { isSelecting = true }
                if isUp { isSelecting = false }
                guard let panel = panels.last(where: { $0.menuFrame.contains(location) }) else {
                    pendingClose = nil
                    if isDown || isUp || event.type == .scrollWheel { return nil }
                    panels.last?.list.selected = nil
                    continue
                }
                if event.type == .scrollWheel {
                    pendingClose = nil
                    closeChildren(of: panel)
                    panel.scroll.scrollWheel(with: event)
                }
                let local = panel.list.convert(panel.convertPoint(fromScreen: location), from: nil)
                let index = panel.list.index(at: local)
                if isDown || isUp {
                    pendingClose = nil
                    select(index, in: panel)
                    panel.list.isPressed = isDown
                    if isUp, let index, let action = activate(index, in: panel, keyboard: false) { return action }
                } else {
                    hover(index, in: panel)
                }
            default:
                NSApp.sendEvent(event)
            }
        }
        return nil
    }

    private func closePanels(after depth: Int) {
        while panels.count > depth + 1 {
            let panel = panels.removeLast()
            if panels.isEmpty {
                panel.dismiss()
            } else {
                panel.orderOut(nil)
            }
        }
    }

    private func closeChildren(of panel: QuietMenuPanel) {
        if let depth = panels.firstIndex(of: panel) { closePanels(after: depth) }
    }

    private func select(_ index: Int?, in panel: QuietMenuPanel) {
        if panel.list.selected != index {
            closeChildren(of: panel)
            panel.list.selected = index
        }
    }

    private func hover(_ index: Int?, in panel: QuietMenuPanel) {
        // 子菜单立即展开。只有掠过相邻行时才稍等，移入子菜单就取消收起。
        pendingClose = nil
        if let index, !panel.list.commands[index].children.isEmpty {
            select(index, in: panel)
            _ = activate(index, in: panel, keyboard: false)
        } else if panel !== panels.last {
            pendingClose = (panel, index, Date(timeIntervalSinceNow: 0.145))
        } else {
            select(index, in: panel)
        }
    }

    private func activate(_ index: Int, in panel: QuietMenuPanel, keyboard: Bool) -> (() -> Void)? {
        let command = panel.list.commands[index]
        guard !command.children.isEmpty else { return command.action }
        if panel === panels.last, let screen = panel.screen {
            let row = panel.convertToScreen(panel.list.convert(panel.list.rects[index], to: nil))
            let point = NSPoint(x: panel.menuFrame.maxX - 2, y: row.maxY + 5)
            let child = QuietMenuPanel(command.children, at: point, screen: screen,
                                       appearance: panel.effectiveAppearance, parentFrame: panel.menuFrame)
            panels.append(child)
            if keyboard { child.list.selected = child.list.enabledIndices.first }
        }
        return nil
    }

    private func handleKey(_ event: NSEvent) -> (() -> Void)? {
        guard let panel = panels.last else { return nil }
        let list = panel.list
        let enabled = list.enabledIndices
        let current = list.selected.flatMap { enabled.firstIndex(of: $0) }
        let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value ?? 0
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty ||
            (UInt32(NSF1FunctionKey)...UInt32(NSF19FunctionKey)).contains(key) {
            // 仍按原 NSMenu 的顺序匹配快捷键，应用的关闭快捷键优先。
            return { [self] in
                if !performKeyEquivalent(with: event) { NSApp.postEvent(event, atStart: true) }
            }
        }
        switch event.keyCode {
        case 48: cancelTracking()
        case 53, 123:
            if panels.count > 1 {
                closePanels(after: panels.count - 2)
            } else if event.keyCode == 53 {
                cancelTracking()
            }
        case 124, 36, 76, 49:
            if let index = list.selected, event.keyCode != 124 || !list.commands[index].children.isEmpty {
                return activate(index, in: panel, keyboard: true)
            }
        case 125, 126:
            guard !enabled.isEmpty else { return nil }
            let next = event.keyCode == 125 ? (current ?? -1) + 1 : (current ?? 0) + enabled.count - 1
            list.selected = enabled[next % enabled.count]
        case 115: list.selected = enabled.first
        case 119: list.selected = enabled.last
        default:
            if event.timestamp - lastKeyTime > 0.7 { prefix = "" }
            lastKeyTime = event.timestamp
            prefix += event.characters?.lowercased() ?? ""
            if let match = enabled.first(where: { list.commands[$0].title.localizedLowercase.hasPrefix(prefix) }) {
                list.selected = match
            }
        }
        if let index = list.selected { list.scrollToVisible(list.rects[index]) }
        return nil
    }
}

private final class QuietMenuPanel: NSPanel {
    let list: QuietMenuList
    let scroll = NSScrollView()
    let menuFrame: NSRect
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(_ commands: [FamilyMenuItem], at point: NSPoint, screen: NSScreen, appearance: NSAppearance,
         parentFrame: NSRect? = nil) {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let safe = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let isSubmenu = parentFrame != nil
        list = QuietMenuList(commands, isDark: isDark, minWidth: isSubmenu ? 164 : 225, maxWidth: safe.width)
        let width = list.frame.width + 10
        let height = min(safe.height, list.frame.height + 10)
        var origin = FamilyMenuPresenter.contextMenuOrigin(at: point, menuHeight: height, visibleFrame: screen.visibleFrame)
        if let parentFrame, origin.x + width > safe.maxX { origin.x = parentFrame.minX - width + 2 }
        origin.x = max(safe.minX, min(origin.x, safe.maxX - width))
        origin.y -= height
        menuFrame = NSRect(x: origin.x, y: origin.y, width: width, height: height)

        // 透明边距只用于绘制阴影，定位和命中都按菜单本体计算。
        let frame = menuFrame.insetBy(dx: -36, dy: -36)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.appearance = appearance
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        let host = NSView(frame: NSRect(origin: .zero, size: frame.size))
        host.wantsLayer = true
        contentView = host
        let surface = NSVisualEffectView(frame: host.bounds.insetBy(dx: 36, dy: 36))
        let settings = NSWorkspace.shared
        let isOpaqueMenu = settings.accessibilityDisplayShouldReduceTransparency
        let isContrast = settings.accessibilityDisplayShouldIncreaseContrast
        surface.material = .menu
        surface.blendingMode = .behindWindow
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 14
        surface.layer?.masksToBounds = true
        host.addSubview(surface)
        let tint = NSView(frame: surface.bounds)
        tint.wantsLayer = true
        let base = isDark ? NSColor.menuRGB(0x2b2d3b) : NSColor.menuRGB(0xfcfdff)
        let alpha: CGFloat = isOpaqueMenu ? 1 : (isDark ? 0.88 : 0.90)
        tint.layer?.backgroundColor = base.withAlphaComponent(alpha).cgColor
        let rim = isDark ? NSColor.menuRGB(0xecf0ff, 0.17) : NSColor.menuRGB(0x1f2e48, 0.115)
        tint.layer?.cornerRadius = 14
        tint.layer?.borderColor = (isContrast ? list.meta : rim).cgColor
        tint.layer?.borderWidth = 1
        surface.addSubview(tint)
        scroll.frame = surface.bounds.insetBy(dx: 5, dy: 5)
        scroll.drawsBackground = false
        scroll.documentView = list
        surface.addSubview(scroll)
        list.scroll(.zero)

        // 静雅只让底色和两层阴影过渡，文字从第一帧起保持原位、完全可见。
        let duration = isSubmenu ? 0.100 : 0.135
        func animate(_ layer: CALayer?, _ key: String, from: Any) {
            guard !settings.accessibilityDisplayShouldReduceMotion else { return }
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.21, 0.78, 0.26, 1)
            layer?.add(animation, forKey: key)
        }
        if !isOpaqueMenu { animate(tint.layer, "backgroundColor", from: base.withAlphaComponent(0.98).cgColor) }
        for isContact in [false, true] {
            let shadow = CALayer()
            shadow.frame = surface.frame
            shadow.shadowPath = CGPath(roundedRect: shadow.bounds, cornerWidth: 14, cornerHeight: 14, transform: nil)
            shadow.shadowColor = NSColor.menuRGB(isDark ? 0x040710 : 0x18274a).cgColor
            shadow.shadowOpacity = isContact ? (isDark ? 0.16 : 0.076) : (isDark ? 0.26 : 0.17)
            shadow.shadowRadius = isContact ? 2 : 12.5
            shadow.shadowOffset = CGSize(width: 0, height: isContact ? -2 : -10)
            host.layer?.insertSublayer(shadow, at: 0)
            if isContact {
                animate(shadow, "shadowOpacity", from: 0)
            } else {
                animate(shadow, "shadowRadius", from: 1.5)
                animate(shadow, "shadowOffset", from: NSValue(size: NSSize(width: 0, height: -1)))
            }
        }
        orderFront(nil)
    }

    func dismiss() {
        ignoresMouseEvents = true
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { orderOut(nil); return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.075
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 0
        } completionHandler: { [self] in
            orderOut(nil)
        }
    }
}

private extension NSColor {
    static func menuRGB(_ rgb: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }
}

private final class QuietMenuList: NSView {
    let commands: [FamilyMenuItem]
    let rects: [NSRect]
    let meta: NSColor
    private let ink: NSColor
    private let danger: NSColor
    private let font = NSFont.menuFont(ofSize: 13)
    private let titleInset: CGFloat
    override var isFlipped: Bool { true }
    var enabledIndices: [Int] { commands.indices.filter { commands[$0].enabled && !commands[$0].isSeparator } }
    var isPressed = false {
        didSet {
            if let selected { setNeedsDisplay(rects[selected]) }
        }
    }
    var selected: Int? {
        didSet {
            guard selected != oldValue else { return }
            if let oldValue { setNeedsDisplay(rects[oldValue]) }
            if let selected { setNeedsDisplay(rects[selected]) }
        }
    }

    init(_ items: [FamilyMenuItem], isDark: Bool, minWidth: CGFloat, maxWidth: CGFloat) {
        commands = items
        ink = .menuRGB(isDark ? 0xf5f5f7 : 0x222225)
        meta = .menuRGB(isDark ? 0xc4c7d4 : 0x555967)
        danger = .menuRGB(isDark ? 0xff655d : 0xcf2825)
        let hasChecks = items.contains(where: { $0.checked })
        titleInset = 14 + (hasChecks ? 14 : 0) + (items.contains(where: { $0.image != nil }) ? 21 : 0)
        var width = minWidth - 10
        for item in items {
            let text = item.title + item.shortcut
            let measured = (text as NSString).size(withAttributes: [.font: font]).width
            width = max(width, ceil(measured) + titleInset + (item.children.isEmpty ? 26 : 36))
        }
        width = min(width, maxWidth - 10)
        var y: CGFloat = 0
        rects = items.map { item in
            let height: CGFloat = item.isSeparator ? 9 : 25
            defer { y += height }
            return NSRect(x: 0, y: y, width: width, height: height)
        }
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: y))
    }

    required init?(coder: NSCoder) { nil }

    func index(at point: NSPoint) -> Int? {
        guard visibleRect.contains(point) else { return nil }
        return enabledIndices.first { rects[$0].contains(point) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let heading = String(localized: "Working Directory")
        for (index, row) in rects.enumerated() where dirtyRect.intersects(row) {
            let item = commands[index]
            if item.isSeparator {
                ink.withAlphaComponent(0.16).setFill()
                NSRect(x: 9, y: row.minY + 4, width: row.width - 18, height: 1).fill()
                continue
            }
            let highlighted = selected == index
            if highlighted {
                NSColor.menuRGB(isPressed ? 0x0f57af : 0x1165cb).setFill()
                NSBezierPath(roundedRect: row, xRadius: 6, yRadius: 6).fill()
            }
            let isMetadata = !item.enabled && (item.title == heading || (index > 0 && commands[index - 1].title == heading))
            let opacity: CGFloat = item.enabled || isMetadata ? 1 : 0.48
            let primary = isMetadata ? meta : (item.destructive ? danger : ink)
            let color = highlighted ? NSColor.white : primary.withAlphaComponent(opacity)
            let detail = highlighted ? NSColor.white : meta.withAlphaComponent(opacity)
            let suffix = item.children.isEmpty ? item.shortcut : "›"
            let trailing = (suffix as NSString).size(withAttributes: [.font: font]).width
            let textY = row.minY + 4
            if item.checked {
                ("✓" as NSString).draw(at: NSPoint(x: 7, y: textY), withAttributes: [.font: font, .foregroundColor: color])
            }
            item.image?.draw(in: NSRect(x: titleInset - 21, y: row.minY + 4, width: 16, height: 16),
                             from: .zero, operation: .sourceOver, fraction: opacity, respectFlipped: true, hints: nil)
            let title = NSRect(x: titleInset, y: textY, width: row.width - titleInset - trailing - 16, height: 18)
            (item.title as NSString).draw(in: title, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
            (suffix as NSString).draw(at: NSPoint(x: row.width - 10 - trailing, y: textY),
                                      withAttributes: [.font: font, .foregroundColor: detail])
        }
    }
}
