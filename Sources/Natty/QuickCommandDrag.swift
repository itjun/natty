import AppKit
import SwiftUI

/// Like the sidebar's pane drags, commands stay inside native event tracking.
/// 主机指令在落点终端执行；公共文本可复制给主机或走终端粘贴保护。
struct QuickCommandDragHandle: NSViewRepresentable {
    let item: QuickCommand
    let chrome: WindowChrome
    let onClick: () -> Void
    var onClickWithModifiers: ((NSEvent.ModifierFlags) -> Void)? = nil
    let onDoubleClick: () -> Void
    let onDragStart: () -> Void

    func makeNSView(context: Context) -> QuickCommandDragHandleView { QuickCommandDragHandleView() }
    func updateNSView(_ view: QuickCommandDragHandleView, context: Context) {
        view.commandID = item.id
        view.section = item.section
        view.title = item.alias
        view.chrome = chrome
        view.onClick = onClick
        view.onClickWithModifiers = onClickWithModifiers
        view.onDoubleClick = onDoubleClick
        view.onDragStart = onDragStart
    }
}

final class QuickCommandDragHandleView: NSView {
    var commandID: UUID?
    var section = 0
    var title = ""
    var chrome = WindowChrome(isDark: false)
    var onClick: () -> Void = {}
    var onClickWithModifiers: ((NSEvent.ModifierFlags) -> Void)?
    var onDoubleClick: () -> Void = {}
    var onDragStart: () -> Void = {}
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.intersection(visibleRect).contains(convert(point, from: superview)) ? self : nil
    }
    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }

    override func resetCursorRects() {
        super.resetCursorRects()
        addVisibleCursorRect(.pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseEntered(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    /// 跟踪队列可能收到其他窗口的事件；无所属窗口时位置已经是屏幕坐标。
    /// 预览、拖动阈值和释放落点必须使用同一坐标系，不能一直套用起始窗口。
    static func screenLocation(of event: NSEvent) -> NSPoint {
        event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
    }

    /// 按屏幕上的最上层窗口命中，不能穿过工具箱或其他应用落到后台终端。
    static func dropDestination(at screenPoint: NSPoint) -> (window: NSWindow, point: NSPoint)? {
        var number = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
        while number > 0, let window = NSApp.window(withWindowNumber: number) {
            if !window.ignoresMouseEvents {
                guard window.isVisible, !window.isMiniaturized, window.attachedSheet == nil else { return nil }
                return (window, window.convertPoint(fromScreen: screenPoint))
            }
            number = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: number)
        }
        return nil
    }

    static func terminal(at point: NSPoint, in window: NSWindow) -> SSHTerminalNSView? {
        guard let content = window.contentView else { return nil }
        let location = content.superview?.convert(point, from: nil) ?? point
        var view = content.hitTest(location)
        while let current = view {
            if let terminal = current as? SSHTerminalNSView { return terminal }
            view = current.superview
        }
        return nil
    }

    static func reorderTarget(at point: NSPoint, in window: NSWindow, sourceID: UUID, section: Int) -> QuickCommandReorderTargetView? {
        func find(in view: NSView) -> QuickCommandReorderTargetView? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let row = view as? QuickCommandReorderTargetView, row.commandID != sourceID, row.section == section,
               row.bounds.intersection(row.visibleRect).contains(row.convert(point, from: nil)) { return row }
            for child in view.subviews {
                if let row = find(in: child) { return row }
            }
            return nil
        }
        return window.contentView.flatMap { find(in: $0) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, let id = commandID else { return }
        let wasMovable = window.isMovable
        window.isMovable = false
        let start = Self.screenLocation(of: event)
        let clickCount = event.clickCount
        var dragging = false
        var target: SSHTerminalNSView?
        var reorderTarget: QuickCommandReorderTargetView?
        var copyTarget: QuickCommandCopyTargetView?
        var folderTarget: QuickCommandFolderDropTargetView?
        var preview: NSPanel?
        defer {
            target?.highlightQuickCommand(nil)
            reorderTarget?.insertionAfter = nil
            copyTarget?.isHighlighted = false
            folderTarget?.isHighlighted = false
            preview?.close()
            let pointer = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            (bounds.intersection(visibleRect).contains(pointer) ? NSCursor.pointingHand : NSCursor.arrow).set()
            window.isMovable = wasMovable
        }
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown], timeout: 3600, mode: .eventTracking) { event, stop in
            guard let event else { stop.pointee = true; return }
            if event.type == .keyDown {
                if event.keyCode == 53 { stop.pointee = true }
                return
            }
            if event.type == .leftMouseUp {
                if dragging {
                    // Re-resolve at release; a pane or its command can change mid-drag.
                    guard let drop = Self.dropDestination(at: Self.screenLocation(of: event)) else {
                        stop.pointee = true
                        return
                    }
                    if let destination = QuickCommandCopyTargetView.target(at: drop.point, in: drop.window, commandID: id) {
                        destination.onCopy(id)
                    } else if let folder = QuickCommandFolderDropTargetView.target(at: drop.point, in: drop.window, commandID: id) {
                        folder.onMove(id)
                    } else if let row = Self.reorderTarget(at: drop.point, in: drop.window, sourceID: id, section: self.section) {
                        row.move(id, after: row.isAfter(drop.point))
                    } else {
                        Self.terminal(at: drop.point, in: drop.window)?.dropQuickCommand(id)
                    }
                } else if clickCount == 2 {
                    self.onDoubleClick()
                } else if clickCount == 1 {
                    if let onClickWithModifiers = self.onClickWithModifiers {
                        onClickWithModifiers(event.modifierFlags)
                    } else {
                        self.onClick()
                    }
                }
                stop.pointee = true
                return
            }
            let screen = Self.screenLocation(of: event)
            if !dragging, hypot(screen.x - start.x, screen.y - start.y) >= 6 {
                dragging = true
                self.onDragStart() // 拖拽只更新选择，不能在拖动途中打开卡片并改变终端位置。
                let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: min(self.bounds.width, 260), height: 42),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = true
                panel.level = .popUpMenu
                panel.ignoresMouseEvents = true
                let content = NSHostingView(rootView:
                    HStack { Text(verbatim: self.title).lineLimit(1); Spacer(minLength: 0) }
                        .font(Theme.Font.row).foregroundStyle(self.chrome.text).padding(10)
                        .frame(maxHeight: .infinity)
                        .background(self.chrome.elevated).clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control)))
                // 浮窗的尺寸由拖动手柄决定，避免标题布局改变浮窗高度和鼠标偏移。
                content.sizingOptions = []
                panel.contentView = content
                preview = panel
            }
            guard dragging else { return }
            let drop = Self.dropDestination(at: screen)
            let destination = drop.flatMap { QuickCommandCopyTargetView.target(at: $0.point, in: $0.window, commandID: id) }
            if destination !== copyTarget { copyTarget?.isHighlighted = false; copyTarget = destination }
            copyTarget?.isHighlighted = true
            let folder = destination == nil ? drop.flatMap { QuickCommandFolderDropTargetView.target(at: $0.point, in: $0.window, commandID: id) } : nil
            if folder !== folderTarget { folderTarget?.isHighlighted = false; folderTarget = folder }
            folderTarget?.isHighlighted = true
            let row = destination == nil && folder == nil ? drop.flatMap { Self.reorderTarget(at: $0.point, in: $0.window, sourceID: id, section: self.section) } : nil
            if row !== reorderTarget { reorderTarget?.insertionAfter = nil; reorderTarget = row }
            row?.insertionAfter = drop.map { row?.isAfter($0.point) ?? false }
            let candidate = row == nil && destination == nil && folder == nil ? drop.flatMap { Self.terminal(at: $0.point, in: $0.window) } : nil
            if candidate !== target { target?.highlightQuickCommand(nil); target = candidate }
            let accepted = target?.acceptsQuickCommand(id) == true
            target?.highlightQuickCommand(accepted ? id : nil)
            preview?.setFrameOrigin(NSPoint(x: screen.x + 12, y: screen.y - 36))
            preview?.orderFrontRegardless()
            (row != nil || folder != nil ? NSCursor.closedHand : accepted || destination != nil ? NSCursor.dragCopy : NSCursor.operationNotAllowed).set()
        }
    }
}

/// A transparent native destination covers the whole row, including its padding.
/// It draws feedback without changing SwiftUI row identities during event tracking.
struct QuickCommandReorderTarget: NSViewRepresentable {
    let item: QuickCommand
    let chrome: WindowChrome
    let onMove: (UUID, UUID, Bool) -> Void
    func makeNSView(context: Context) -> QuickCommandReorderTargetView { QuickCommandReorderTargetView() }
    func updateNSView(_ view: QuickCommandReorderTargetView, context: Context) {
        view.commandID = item.id
        view.section = item.section
        view.accent = NSColor(chrome.accent)
        view.onMove = onMove
    }
}

final class QuickCommandReorderTargetView: NSView {
    var commandID: UUID?
    var section = 0
    var accent = NSColor.controlAccentColor
    var onMove: (UUID, UUID, Bool) -> Void = { _, _, _ in }
    var insertionAfter: Bool? { didSet { if insertionAfter != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func isAfter(_ point: NSPoint) -> Bool { convert(point, from: nil).y >= bounds.midY }
    func move(_ sourceID: UUID, after: Bool) {
        guard let commandID, commandID != sourceID else { return }
        onMove(sourceID, commandID, after)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let insertionAfter else { return }
        accent.setFill()
        NSRect(x: bounds.minX, y: insertionAfter ? bounds.maxY - 2 : bounds.minY, width: bounds.width, height: 2).fill()
    }
}

/// 主机或分类行的复制接收区只落盘副本，不连接主机或执行命令。
struct QuickCommandCopyTarget: NSViewRepresentable {
    let chrome: WindowChrome
    var acceptsAnyCommand = false
    var destinationCollection: QuickCommandCollection? = nil
    let onCopy: (UUID) -> Void
    @Environment(\.isEnabled) private var isEnabled
    func makeNSView(context: Context) -> QuickCommandCopyTargetView { QuickCommandCopyTargetView() }
    func updateNSView(_ view: QuickCommandCopyTargetView, context: Context) {
        view.accent = NSColor(chrome.accent)
        view.isEnabled = isEnabled
        view.acceptsAnyCommand = acceptsAnyCommand
        view.destinationCollection = destinationCollection
        view.onCopy = onCopy
    }
}

final class QuickCommandCopyTargetView: NSView {
    var onCopy: (UUID) -> Void = { _ in }
    var isEnabled = true
    var acceptsAnyCommand = false
    var destinationCollection: QuickCommandCollection?
    var accent = NSColor.controlAccentColor
    var isHighlighted = false { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    static func target(at point: NSPoint, in window: NSWindow, commandID: UUID) -> QuickCommandCopyTargetView? {
        guard let command = QuickCommandStore.shared.commands.first(where: { $0.id == commandID }),
              !command.needsRepair else { return nil }
        let sourceOwner = QuickCommandCollection.owner(of: command)
        func accepts(_ target: QuickCommandCopyTargetView) -> Bool {
            guard target.isEnabled else { return false }
            if target.acceptsAnyCommand {
                if let dest = target.destinationCollection, dest == sourceOwner { return false }
                return true
            }
            return command.scope == .all
        }
        func find(in view: NSView) -> QuickCommandCopyTargetView? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let target = view as? QuickCommandCopyTargetView, accepts(target),
               target.bounds.intersection(target.visibleRect).contains(target.convert(point, from: nil)) { return target }
            for child in view.subviews { if let target = find(in: child) { return target } }
            return nil
        }
        return window.contentView.flatMap { find(in: $0) }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard isHighlighted else { return }
        accent.withAlphaComponent(0.22).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.control, yRadius: Theme.Radius.control).fill()
    }
}

/// 命令管理页的目录分组标题接收区：拖入同主机命令可更改其绑定目录或取消目录限制。
struct QuickCommandFolderDropTarget: NSViewRepresentable {
    let chrome: WindowChrome
    let collection: QuickCommandCollection
    let targetDirectory: String?
    let onMove: (UUID) -> Void
    @Environment(\.isEnabled) private var isEnabled
    func makeNSView(context: Context) -> QuickCommandFolderDropTargetView { QuickCommandFolderDropTargetView() }
    func updateNSView(_ view: QuickCommandFolderDropTargetView, context: Context) {
        view.accent = NSColor(chrome.accent)
        view.isEnabled = isEnabled
        view.collection = collection
        view.targetDirectory = targetDirectory
        view.onMove = onMove
    }
}

final class QuickCommandFolderDropTargetView: NSView {
    var onMove: (UUID) -> Void = { _ in }
    var isEnabled = true
    var collection: QuickCommandCollection = .common
    var targetDirectory: String?
    var accent = NSColor.controlAccentColor
    var isHighlighted = false { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    static func target(at point: NSPoint, in window: NSWindow, commandID: UUID) -> QuickCommandFolderDropTargetView? {
        guard let command = QuickCommandStore.shared.commands.first(where: { $0.id == commandID }),
              !command.needsRepair else { return nil }
        let owner = QuickCommandCollection.owner(of: command)
        let currentDir = command.scope == .directory ? command.directory : nil
        func accepts(_ target: QuickCommandFolderDropTargetView) -> Bool {
            guard target.isEnabled, target.collection != .common, target.collection == owner else { return false }
            return currentDir != target.targetDirectory
        }
        func find(in view: NSView) -> QuickCommandFolderDropTargetView? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let target = view as? QuickCommandFolderDropTargetView, accepts(target),
               target.bounds.intersection(target.visibleRect).contains(target.convert(point, from: nil)) { return target }
            for child in view.subviews { if let target = find(in: child) { return target } }
            return nil
        }
        return window.contentView.flatMap { find(in: $0) }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard isHighlighted else { return }
        accent.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.control, yRadius: Theme.Radius.control).fill()
    }
}
