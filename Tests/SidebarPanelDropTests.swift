import AppKit
import ObjectiveC
import SwiftUI
@testable import Natty

/// Exercises production sidebar hit testing and delivery without shells or network access.
@main enum SidebarPanelDropTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        Task { @MainActor in
            do { try await run(); print("SidebarPanelDropTests passed"); exit(0) }
            catch { fputs("SidebarPanelDropTests failed: \(error)\n", stderr); exit(1) }
        }
        NSApp.run()
    }

    struct Failure: Error { let message: String }
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }

    @MainActor static func checkTitlebarHover(native: NSWindow, model: AppModel,
                                             window: WindowState, terminal: SSHTerminalNSView) async throws {
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        guard AppearanceDriver.shared.isShellTransparent else {
            throw Failure(message: "Hover fixture requires the transparent shell")
        }
        func movePointer(to point: NSPoint) async throws {
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: native.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
            NSApp.postEvent(event, atStart: false)
            try await Task.sleep(for: .milliseconds(80))
            native.contentView?.layoutSubtreeIfNeeded()
        }
        func accessibilityElement(_ object: NSObject, identifier: String) -> NSObject? {
            if object.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               object.value(forKey: "accessibilityIdentifier") as? String == identifier { return object }
            guard object.responds(to: NSSelectorFromString("accessibilityChildren")),
                  let children = object.value(forKey: "accessibilityChildren") as? [NSObject] else { return nil }
            return children.lazy.compactMap { accessibilityElement($0, identifier: identifier) }.first
        }
        guard let tabID = window.selectedTabID else { throw Failure(message: "The fixture selects a terminal") }
        let commandState = model.commandSidebars[tabID]
        // 覆盖导航和当前终端命令栏的展开、收起，悬停不能调整终端尺寸或重建输入视图。
        for (collapsed, commandsOpen) in [(false, false), (false, true), (true, true), (true, false)] {
            window.presentation.sidebarCollapsed = collapsed
            model.commandSidebars[tabID, default: TerminalCommandSidebarState()].isExpanded = commandsOpen
            try await Task.sleep(for: .milliseconds(150))
            native.contentView?.layoutSubtreeIfNeeded()
            let root = native.contentView!
            let bounds = root.convert(root.bounds, to: nil)
            try await movePointer(to: NSPoint(x: bounds.midX, y: bounds.midY))
            guard let toggle = accessibilityElement(native, identifier: "workspace.sidebar"),
                  let screenFrame = (toggle.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue else {
                throw Failure(message: "The titlebar exposes its persistent sidebar toggle")
            }
            let toggleFrame = native.convertFromScreen(screenFrame)
            try check(toggleFrame.width > 0 && toggleFrame.height > 0,
                      "The sidebar toggle remains visible without hovering")
            let before = terminal.convert(terminal.bounds, to: nil)
            try check(terminal.window === native && before.width > 0, "The active terminal remains mounted")
            try check(abs(bounds.maxY - before.maxY - ShellLayout.compactHeaderHeight) < 1,
                      "The terminal places its integrated title at the top window edge")
            try check(abs(before.minY - bounds.minY) < 1,
                      "The reading surface reaches the bottom window edge")
            let titleCenterY = before.maxY + ShellLayout.compactHeaderHeight / 2
            let titleCenter = NSPoint(x: before.midX, y: titleCenterY)
            let titlePoint = root.superview!.convert(titleCenter, from: nil)
            guard let title = root.hitTest(titlePoint) as? TabDragHandleView else {
                throw Failure(message: "The center of the terminal header hits its title")
            }
            let titleFrame = title.convert(title.bounds, to: nil)
            try check(abs(titleFrame.midX - before.midX) < 1,
                      "The title group stays centered over the terminal as either sidebar changes")
            try check(abs(toggleFrame.midY - titleCenterY) < 1,
                      "The sidebar toggle aligns with the inset terminal title")
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = native.standardWindowButton(kind) else {
                    throw Failure(message: "The window keeps its native traffic lights")
                }
                let buttonFrame = button.convert(button.bounds, to: nil)
                try check(abs(buttonFrame.midY - titleCenterY) < 1 && buttonFrame.minX > bounds.minX,
                          "Native traffic lights stay inside the inset island and align with its title")
            }
            if collapsed {
                try check(abs(before.minX - bounds.minX) < 1,
                          "Collapsing the sidebar places the terminal at the left window edge (terminal \(before), content \(bounds), commands \(commandsOpen))")
            } else if let sidebar = window.relay?.sidebarAnchor {
                let sidebarFrame = sidebar.convert(sidebar.bounds, to: nil)
                try check(abs(sidebarFrame.minX - bounds.minX) < 1
                          && abs(sidebarFrame.minY - bounds.minY) < 1,
                          "The expanded navigation reaches the left and bottom window edges")
                try check(abs(before.minX - sidebarFrame.maxX) < 1,
                          "The terminal meets the expanded navigation without a gap")
            }
            if commandsOpen {
                guard let commands = accessibilityElement(native, identifier: "quickCommands.pane." + tabID.uuidString),
                      let commandsScreenFrame = (commands.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue else {
                    throw Failure(message: "The current terminal exposes its expanded command island")
                }
                let commandsFrame = native.convertFromScreen(commandsScreenFrame)
                try check(abs(commandsFrame.minX - before.maxX) < 1,
                          "The terminal and its command island meet without a gap")
                try check(abs(bounds.maxX - commandsFrame.maxX) < 1
                          && abs(bounds.maxY - commandsFrame.maxY) < 1
                          && abs(commandsFrame.minY - bounds.minY) < 1,
                          "The command island reaches the top, right and bottom window edges")
            } else {
                try check(abs(bounds.maxX - before.maxX) < 1,
                          "The reading surface reaches the right window edge")
            }
            let points = [NSPoint(x: toggleFrame.midX, y: toggleFrame.midY),
                          NSPoint(x: bounds.maxX - 20, y: bounds.maxY - 16),
                          NSPoint(x: bounds.midX, y: bounds.midY)]
            for point in points {
                try await movePointer(to: point)
                try check(accessibilityElement(native, identifier: "workspace.sidebar") != nil,
                          "Pointer movement must not hide the sidebar toggle")
                try check(terminal.window === native && terminal.convert(terminal.bounds, to: nil) == before,
                          "Showing and hiding either titlebar control must preserve terminal geometry and identity")
            }
        }
        window.presentation.sidebarCollapsed = false
        model.commandSidebars[tabID] = commandState
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
    }

    @MainActor static func run() async throws {
        let home = ProcessInfo.processInfo.environment["NATTY_TEST_HOME"]!
        precondition(home.hasPrefix("/private/tmp/natty-sidebar-panel-drop."))
        precondition(URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
                     == URL(fileURLWithPath: home).resolvingSymlinksInPath())
        let suite = "natty.sidebar-panel-drop.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let getter = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults"))!
        let previous = method_getImplementation(getter)
        let block: @convention(block) (AnyObject) -> UserDefaults = { _ in defaults }
        method_setImplementation(getter, imp_implementationWithBlock(block))
        defer { method_setImplementation(getter, previous); defaults.removePersistentDomain(forName: suite) }

        let first = UUID(), second = UUID(), outsider = UUID(), panelID = UUID()
        let otherFirst = UUID(), otherSecond = UUID()
        let split = Workspace(id: UUID(), number: 1, members: [first, second], panels: [
            TerminalPanel(id: panelID, layout: .split(SplitNode(id: UUID(), axis: .vertical, ratio: 0.4,
                                                               leading: .leaf(first), trailing: .leaf(second))))
        ], isGrouped: false)
        let otherSplit = Workspace(id: UUID(), number: 2, members: [otherFirst, otherSecond], panels: [
            TerminalPanel(layout: .split(SplitNode(id: UUID(), axis: .horizontal, ratio: 0.6,
                                                  leading: .leaf(otherFirst), trailing: .leaf(otherSecond))))
        ], isGrouped: false)
        let snapshot = SessionSnapshot(tabs: [
            .init(id: first, directory: home), .init(id: second, directory: home),
            .init(id: outsider, directory: home), .init(id: otherFirst, directory: home),
            .init(id: otherSecond, directory: home)
        ], workspaces: [split, otherSplit], windows: [
            .init(id: UUID(), blocks: [.localGroup], localGroup: [first, second, outsider, otherFirst, otherSecond], ungrouped: [], selected: outsider)
        ], keyWindow: nil)
        defaults.set(try JSONEncoder().encode(snapshot), forKey: SessionSnapshot.storageKey)
        let model = AppModel(), window = model.mainWindow
        model.restoreLastSession()
        let native = MainWindowManager.shared.window(for: window)!
        native.contentViewController = nil
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        native.contentView = content
        defer { native.orderOut(nil) }
        let deadline = Date().addingTimeInterval(3)
        while model.tabs.count != 5, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try check(model.tabs.count == 5, "Fixture restores all terminals")

        let relay = CanvasDropRelay()
        relay.modelBox = model; relay.windowBox = window
        let sidebar = BoundsAnchorView(frame: NSRect(x: 0, y: 0, width: 220, height: 600))
        content.addSubview(sidebar)
        relay.sidebarAnchor = sidebar
        let category = BoundsAnchorView(frame: sidebar.bounds)
        sidebar.addSubview(category)
        relay.blockAnchors[.localGroup] = AnchorBox(category)
        let header = BoundsAnchorView(frame: NSRect(x: 8, y: 60, width: 204, height: 44))
        category.addSubview(header)
        relay.rowAnchors[first] = AnchorBox(header)
        relay.rowAnchors[second] = AnchorBox(header)
        let source = BoundsAnchorView(frame: NSRect(x: 8, y: 180, width: 204, height: 44))
        category.addSubview(source)
        relay.rowAnchors[outsider] = AnchorBox(source)
        let initialBlocks = window.blocks, initialLooseMembers = window.looseMembers
        func reset() {
            model.moveToLooseGroup([outsider], .localGroup, in: window, beside: nil, after: true)
            window.blocks = initialBlocks
            window.looseMembers = initialLooseMembers
            window.selectedTabID = outsider
            window.sidebarSelection = [outsider]
            window.panelLastFocused = [:]
            window.dropHighlight = nil
        }

        relay.performDrop(of: .tabs([outsider], source: window),
                          windowPoint: header.convert(NSPoint(x: 80, y: 22), to: nil), model: model)
        try check(model.panelRow(for: outsider, in: window)?.panelID == panelID,
                  "Dragging onto an existing split-group header must join that panel")
        try check(model.panelRow(for: first, in: window)?.leafIDs.count == 3,
                  "Sidebar drop adds the terminal to the existing group")
        reset()

        // Use the actual SwiftUI sidebar so missing or incorrectly registered member anchors fail.
        var terminalViews: [SSHTerminalNSView] = []
        for tab in model.tabs {
            let terminal = SSHTerminalRegistry.view(for: tab.sessionID) {
                let view = SSHTerminalNSView(frame: .zero)
                view.sessionID = tab.sessionID
                return view
            }
            terminalViews.append(terminal!)
        }
        TerminalAutomation.model = model
        defer { TerminalAutomation.model = nil }
        window.panelTitles = [panelID: "拖放目标组", outsider: "待加入终端"]
        window.presentation.sidebarCollapsed = false
        native.contentViewController = NSHostingController(rootView: RootView(model: model, window: window))
        native.setContentSize(NSSize(width: 1100, height: 760))
        native.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(350))
        native.contentView?.layoutSubtreeIfNeeded()
        let productionRelay = window.relay!
        let activeTerminal = terminalViews[model.tabs.firstIndex { $0.id == outsider }!]
        try await checkTitlebarHover(native: native, model: model, window: window, terminal: activeTerminal)
        try check(productionRelay.paneRowAnchors[first]?.view?.window === native &&
                  productionRelay.paneRowAnchors[second]?.view?.window === native,
                  "Production sidebar registers both member rows as drop targets")
        let memberHeight = productionRelay.paneRowAnchors[first]!.view!.bounds.height
        let standaloneHeight = productionRelay.rowAnchors[outsider]!.view!.bounds.height
        try check(abs(memberHeight - standaloneHeight) < 0.1 && memberHeight == 44,
                  "Grouped and standalone terminal rows share the same height")

        // 复现截图中的落点：从独立机子拖到“本机”标题下、第一组上方的空白。
        let looseRow = productionRelay.rowAnchors[outsider]!.view!
        let firstGroup = productionRelay.rowAnchors[first]!.view!
        let looseStart = looseRow.convert(NSPoint(x: 80, y: looseRow.bounds.midY), to: nil)
        let beforeGroups = firstGroup.convert(NSPoint(x: 80, y: -8), to: nil)
        productionRelay.showPreview(for: .tabs([outsider], source: window), windowPoint: beforeGroups)
        let overlay = productionRelay.catcher!.overlay
        try check(overlay.drawsInsertionLine && overlay.preview != nil,
                  "The category gap previews a row insertion")
        let previewFrame = overlay.convert(overlay.preview!, to: nil)
        try check(abs(previewFrame.midY - firstGroup.convert(firstGroup.bounds, to: nil).maxY) < 1,
                  "The preview line matches the eventual position above the first group")
        productionRelay.hidePreview()
        for (type, point) in [(NSEvent.EventType.leftMouseDown, looseStart),
                              (.leftMouseDragged, NSPoint(x: looseStart.x, y: looseStart.y + 12)),
                              (.leftMouseDragged, beforeGroups), (.leftMouseUp, beforeGroups)] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: native.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(200))
        native.contentView?.layoutSubtreeIfNeeded()
        try check(model.panelRows(in: window).map(\.focusedTabID) == [outsider, first, otherFirst],
                  "Dropping in the gap above the first group must put the standalone terminal first, not last")
        try check(model.workspaces == [split, otherSplit],
                  "Moving above the groups preserves standalone status and both split layouts")
        let movedRow = productionRelay.rowAnchors[outsider]!.view!
        let movedGroup = productionRelay.rowAnchors[first]!.view!
        try check(movedRow.convert(movedRow.bounds, to: nil).midY > movedGroup.convert(movedGroup.bounds, to: nil).midY,
                  "The production sidebar visibly renders the standalone terminal above the group")
        model.flushSession()
        let gapSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: defaults.data(forKey: SessionSnapshot.storageKey)!)
        let restoredWindow = WindowState()
        gapSnapshot.apply(to: restoredWindow, keeping: Set(model.tabs.map(\.id)))
        try check(restoredWindow.looseMembers[.localGroup] == [outsider, first, second, otherFirst, otherSecond],
                  "The gap drop order survives saving and session restoration")
        if let output = ProcessInfo.processInfo.environment["NATTY_SIDEBAR_DROP_PREVIEW_OUTPUT"],
           let view = native.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: image)
            try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
        }
        let sidebarBottom = productionRelay.sidebarAnchor!
        let belowGroups = sidebarBottom.convert(NSPoint(x: 80, y: sidebarBottom.bounds.maxY - 8), to: nil)
        productionRelay.dragBegan(outsider)
        productionRelay.dragEnded(windowPoint: belowGroups)
        try check(model.panelRows(in: window).map(\.focusedTabID) == [first, otherFirst, outsider],
                  "The blank area below the groups still appends a standalone terminal")
        reset()
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
        // 直接切页会走这条路径；返回后新注册的锚点不能被清空。
        model.showSection(.files, in: window)
        try await Task.sleep(for: .milliseconds(200))
        model.showSection(.terminals, in: window)
        try await Task.sleep(for: .milliseconds(200))
        native.contentView?.layoutSubtreeIfNeeded()
        try check(productionRelay.rowAnchors[outsider]?.view?.window === native &&
                  productionRelay.rowAnchors[first]?.view?.window === native &&
                  productionRelay.paneRowAnchors[second]?.view?.window === native,
                  "Returning from Files must retain current standalone, group and member drop anchors")
        let outsiderRow = productionRelay.rowAnchors[outsider]!.view!
        let startPoint = outsiderRow.convert(NSPoint(x: 80, y: outsiderRow.bounds.midY), to: nil)
        let pointerRoot = native.contentView!.superview!
        let sourceHit = pointerRoot.hitTest(pointerRoot.convert(startPoint, from: nil))
        try check(sourceHit is TabDragHandleView,
                  "A standalone row must expose its native drag handle, got \(String(describing: sourceHit))")
        let targetHeader = productionRelay.rowAnchors[first]!.view!
        let targetPoint = targetHeader.convert(NSPoint(x: 80, y: targetHeader.bounds.midY), to: nil)
        for (type, point) in [(NSEvent.EventType.leftMouseDown, startPoint),
                              (.leftMouseDragged, NSPoint(x: startPoint.x, y: startPoint.y + 12)),
                              (.leftMouseDragged, targetPoint), (.leftMouseUp, targetPoint)] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: native.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(200))
        try check(model.panelRow(for: outsider, in: window)?.panelID == panelID,
                  "A real mouse drag from a standalone row must join the target group")
        reset()
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()

        let member = productionRelay.paneRowAnchors[second]!.view!
        let memberPoint = member.convert(NSPoint(x: 80, y: member.bounds.midY), to: nil)
        productionRelay.dragBegan(outsider)
        productionRelay.dragMoved(windowPoint: memberPoint)
        try check(window.dropHighlight == nil, "Member hover uses an insertion line instead of highlighting the entire group")
        try check(model.workspaces == [split, otherSplit], "Hover never changes group membership")
        productionRelay.dragEnded(windowPoint: memberPoint)
        try check(model.panelRow(for: outsider, in: window)?.panelID == panelID,
                  "Dropping on a production member row joins the existing panel")
        try check(model.panelRow(for: outsider, in: window)?.leafIDs == [first, second, outsider],
                  "Dropping after a member inserts at that position in the actual split")
        try check(model.tabs.count == 5 && Set(model.workspaces.flatMap(\.members)).count == 5,
                  "Merging keeps every terminal exactly once")
        try check(window.draggingTabID == nil && window.draggingTabIDs.isEmpty && window.dropHighlight == nil,
                  "Releasing the drag clears its state and hover highlight")
        model.flushSession()
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: defaults.data(forKey: SessionSnapshot.storageKey)!)
        try check(saved.workspaces.first { $0.id == split.id }?.panels.first?.id == panelID &&
                  saved.workspaces.first { $0.id == split.id }?.members.contains(outsider) == true,
                  "Group identity and new membership persist")
        reset()
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()

        let productionHeader = productionRelay.rowAnchors[first]!.view!
        productionRelay.performDrop(of: .tabs([outsider], source: window),
                                    windowPoint: productionHeader.convert(NSPoint(x: 80, y: 2), to: nil), model: model)
        try check(model.workspaces == [split, otherSplit] && model.panelRows(in: window).first?.focusedTabID == outsider,
                  "The header's upper edge still reorders instead of merging")
        reset()
        productionRelay.performDrop(of: .tabs([first, second], source: window), windowPoint: memberPoint, model: model)
        try check(model.workspaces.flatMap(\.panels) == split.panels + otherSplit.panels &&
                  model.panelRow(for: first, in: window)?.leafIDs == [first, second],
                  "Dropping a group on itself preserves its panel identity and split")
        let beforeOutside = model.workspaces
        productionRelay.performDrop(of: .tabs([outsider], source: window), windowPoint: NSPoint(x: -20, y: -20), model: model)
        try check(model.workspaces == beforeOutside, "Outside drops leave membership unchanged")

        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
        let frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        let originalFrames = PaneLayout.frames(of: model.workspaces.first!.panels.first!.layout, in: frame)
        let firstMember = productionRelay.paneRowAnchors[first]!.view!
        let secondMember = productionRelay.paneRowAnchors[second]!.view!
        let secondPoint = secondMember.convert(NSPoint(x: 80, y: secondMember.bounds.midY), to: nil)
        let hitRoot = native.contentView!.superview!
        guard let memberHandle = hitRoot.hitTest(hitRoot.convert(secondPoint, from: nil)) as? TabDragHandleView else {
            throw Failure(message: "A member row must expose its native drag handle")
        }
        try check(memberHandle.dragEnabled, "The production member row enables native dragging")
        memberHandle.onBegan()
        try check(window.draggingTabIDs == [second], "Dragging a member takes only that terminal")
        let beforeFirst = firstMember.convert(NSPoint(x: 80, y: 3), to: nil)
        memberHandle.onMoved(beforeFirst)
        memberHandle.onEnded(beforeFirst)
        try check(model.panelRow(for: second, in: window)?.leafIDs == [second, first] &&
                  WorkspaceBoard.leafIDs(model.displayRoot(in: window)!) == [second, first],
                  "Member reorder updates both sidebar order and right-side layout")
        let swappedFrames = PaneLayout.frames(of: model.displayRoot(in: window)!, in: frame)
        try check(swappedFrames[second] == originalFrames[first] && swappedFrames[first] == originalFrames[second],
                  "Member reorder preserves the original split proportions")
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
        let selfRow = productionRelay.paneRowAnchors[second]!.view!
        let selfPoint = selfRow.convert(NSPoint(x: 80, y: selfRow.bounds.midY), to: nil)
        let beforeSelf = model.workspaces
        productionRelay.dragBegan(second, isSingleTerminal: true)
        productionRelay.dragEnded(windowPoint: selfPoint)
        try check(model.workspaces == beforeSelf, "Dropping a member on itself never extracts it")

        // Keep two survivors when extracting one member, so dragging it back exercises the group target.
        model.dropTerminals([outsider], beside: first, after: true, in: window)
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
        let sidebarView = productionRelay.sidebarAnchor!
        let outsideGroup = sidebarView.convert(NSPoint(x: sidebarView.bounds.maxX - 3, y: sidebarView.bounds.maxY - 8), to: nil)
        productionRelay.dragBegan(second, isSingleTerminal: true)
        productionRelay.dragEnded(windowPoint: outsideGroup)
        try check(model.panelRow(for: second, in: window)?.isSplit == false &&
                  model.panelRow(for: first, in: window)?.leafIDs == [first, outsider],
                  "Dragging out extracts only the member and retains the remaining group")
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
        let returnRow = productionRelay.paneRowAnchors[outsider]!.view!
        productionRelay.dragBegan(second)
        productionRelay.dragEnded(windowPoint: returnRow.convert(NSPoint(x: 80, y: 3), to: nil))
        try check(model.panelRow(for: second, in: window)?.leafIDs == [first, second, outsider],
                  "Dragging back into a group inserts before the hovered member")
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
        let otherMember = productionRelay.paneRowAnchors[otherSecond]!.view!
        productionRelay.dragBegan(second, isSingleTerminal: true)
        productionRelay.dragEnded(windowPoint: otherMember.convert(NSPoint(x: 80, y: 3), to: nil))
        try check(model.panelRow(for: first, in: window)?.leafIDs == [first, outsider] &&
                  model.panelRow(for: second, in: window)?.leafIDs == [otherFirst, second, otherSecond] &&
                  WorkspaceBoard.leafIDs(model.displayRoot(in: window)!) == [otherFirst, second, otherSecond],
                  "Dragging across groups moves just one terminal and updates the displayed layout")
        try await Task.sleep(for: .milliseconds(150))
        native.contentView?.layoutSubtreeIfNeeded()
        let originalGroupMember = productionRelay.paneRowAnchors[outsider]!.view!
        productionRelay.dragBegan(second, isSingleTerminal: true)
        productionRelay.dragEnded(windowPoint: originalGroupMember.convert(NSPoint(x: 80, y: 3), to: nil))
        try check(model.panelRow(for: second, in: window)?.leafIDs == [first, second, outsider] &&
                  model.workspaces.first { $0.id == otherSplit.id } == otherSplit,
                  "Dragging between groups is reversible and leaves the other group's layout intact")
        model.flushSession()
        let reorderedSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: defaults.data(forKey: SessionSnapshot.storageKey)!)
        try check(WorkspaceBoard.leafIDs(reorderedSnapshot.workspaces.first!.panels.first!.layout) == [first, second, outsider],
                  "The right-side order persists across session restoration")
        let panelLayouts = Dictionary(uniqueKeysWithValues: model.workspaces.flatMap(\.panels).map { ($0.id, $0.layout) })
        let beforeFirstGroup = productionRelay.rowAnchors[first]!.view!.convert(NSPoint(x: 80, y: -8), to: nil)
        productionRelay.dragBegan(otherFirst)
        productionRelay.dragEnded(windowPoint: beforeFirstGroup)
        try check(model.panelRows(in: window).first?.focusedTabID == otherFirst &&
                  Dictionary(uniqueKeysWithValues: model.workspaces.flatMap(\.panels).map { ($0.id, $0.layout) }) == panelLayouts,
                  "A complete split panel can move into the same top gap without changing panel identities or layouts")
        try check(terminalViews.allSatisfy { $0.processHost == nil },
                  "Drop verification never starts a shell")
        print("Verified matching row heights, member reorder and split proportions, extraction/rejoin, header/member delivery, self/outside drops and persistence")
    }
}
