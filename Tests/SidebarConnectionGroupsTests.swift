import AppKit
import Foundation
import ObjectiveC
import SwiftUI
@testable import Natty

/// Exercises the production model and session codec with isolated storage, no PTYs or network.
@main enum SidebarConnectionGroupsTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["NATTY_SIDEBAR_PREVIEW"] == "1" { NSApp.setActivationPolicy(.regular) }
        Task { @MainActor in
            do { try await run(); print("SidebarConnectionGroupsTests passed"); exit(0) }
            catch { fputs("SidebarConnectionGroupsTests failed: \(error)\n", stderr); exit(1) }
        }
        NSApp.run()
    }

    struct Failure: Error { let message: String }
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }

    @MainActor static func run() async throws {
        let home = ProcessInfo.processInfo.environment["NATTY_TEST_HOME"]!
        precondition(home.hasPrefix("/private/tmp/natty-sidebar-groups."))
        precondition(URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
                     == URL(fileURLWithPath: home).resolvingSymlinksInPath())
        let suite = "natty.sidebar-groups.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let getter = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults"))!
        let previous = method_getImplementation(getter)
        let block: @convention(block) (AnyObject) -> UserDefaults = { _ in defaults }
        method_setImplementation(getter, imp_implementationWithBlock(block))
        defer { method_setImplementation(getter, previous); defaults.removePersistentDomain(forName: suite) }

        let l1 = UUID(), l2 = UUID(), r1 = UUID(), r2 = UUID(), ml = UUID(), mr = UUID()
        let wl = UUID(), wr = UUID(), preview = UUID(), panelID = UUID(), workspaceID = UUID()
        let previewPath = home + "/preview.txt"
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: previewPath))
        let mixed = Workspace(id: UUID(), number: 1, members: [ml, mr], panels: [
            TerminalPanel(id: panelID, layout: .split(SplitNode(id: UUID(), axis: .vertical, ratio: 0.4,
                                                              leading: .leaf(ml), trailing: .leaf(mr))))
        ], isGrouped: false)
        let grouped = Workspace(id: workspaceID, number: 2, members: [wl, wr], name: "Mixed workspace")
        let snapshot = SessionSnapshot(tabs: [
            .init(id: l1, directory: home), .init(id: l2, directory: home),
            .init(id: r1, alias: "fixture-remote-a"), .init(id: r2, alias: "fixture-remote-b"),
            .init(id: ml, directory: home), .init(id: mr, alias: "fixture-mixed"),
            .init(id: wl, directory: home), .init(id: wr, alias: "fixture-workspace"),
            .init(id: preview, preview: previewPath)
        ], workspaces: [mixed, grouped], windows: [
            .init(id: UUID(), blocks: [.ungrouped, .workspace(workspaceID), .localGroup],
                  localGroup: [r1, l1, ml], ungrouped: [r2, l2, mr, preview], selected: l1)
        ], keyWindow: nil)
        // The old format has no mixedGroup field or collapsedConnectionGroups.
        defaults.set(try JSONEncoder().encode(snapshot), forKey: SessionSnapshot.storageKey)
        let model = AppModel(), window = model.mainWindow
        model.restoreLastSession()
        let native = MainWindowManager.shared.window(for: window)!
        native.contentViewController = nil
        native.contentView = NSView(frame: native.contentLayoutRect)
        defer { native.orderOut(nil) }
        try await wait { model.tabs.count == 9 }
        try check(model.tabs.count == 9, "Restore must preserve every terminal and preview")
        try check(window.presentation.collapsedConnectionGroups.isEmpty, "Legacy groups start expanded")
        let rows = model.panelRows(in: window)
        let groups = rows.map { model.connectionGroup(for: $0.block) }
        try check(groups == [.local, .local, .local, .remote, .remote, .mixed, .mixed, .mixed], "Fixed category order and panel counts")
        try check(Set(rows.flatMap(\.leafIDs)).count == 9 && rows.count == 8, "Every terminal appears exactly once; split counts once")
        try checkSidebarMenus(model: model, window: window, local: l1, remote: r1,
                              splitLeaf: ml, workspace: grouped)
        try check(model.panelRow(for: preview, in: window)?.block == .localGroup, "Preview is local")
        try check(model.sessionSubtitle(model.tabs.first { $0.id == preview }!) == LocalTerminal.displayPath(previewPath), "Preview subtitle shows its path without repeating its category")
        try check(model.sessionSubtitle(model.tabs.first { $0.id == l1 }!) == LocalTerminal.displayPath(home), "Local subtitle shows its directory without repeating its category")
        var remote = model.tabs.first { $0.id == r1 }!
        remote.remoteDirectory = "/srv/workspace/project"
        let location = model.sessionSubtitle(remote)
        try check(location == "/srv/workspace/project", "Remote subtitle retains the full directory for hover")
        try check(SidebarSessionSubtitle.message(tab: remote, location: location, state: nil) == "…/workspace/project", "Idle remote subtitle preserves the useful end of a deep path")
        var commandState = RemoteShellState()
        commandState.hasFinished = true
        commandState.lastCommand = "fixture-command"
        commandState.lastExitCode = 2
        let failed = SidebarSessionSubtitle.message(tab: remote, location: location, state: commandState)
        try check(failed == String(format: String(localized: "Failed (%lld) · %@"), 2, "fixture-command"), "Failed command and exit code replace the directory")
        commandState.isRunning = true
        commandState.runningCommand = "fixture-running"
        try check(SidebarSessionSubtitle.message(tab: remote, location: location, state: commandState) == String(format: String(localized: "Running · %@"), "fixture-running"), "Current command takes priority over a previous failure")
        remote.exited = true
        try check(SidebarSessionSubtitle.message(tab: remote, location: location, state: commandState) == String(localized: "Connection closed"), "Disconnect cannot show a stale running command")
        remote.reconnecting = true
        try check(SidebarSessionSubtitle.message(tab: remote, location: location, state: commandState) == String(localized: "Reconnecting…"), "Reconnection takes priority over stale command and exit state")
        remote.exited = false
        remote.reconnecting = false
        commandState.isRunning = false
        commandState.lastExitCode = 0
        try check(SidebarSessionSubtitle.message(tab: remote, location: location, state: commandState) == "…/workspace/project", "A successful command returns to the directory")
        let local = model.tabs.first { $0.id == l1 }!
        let filePreview = model.tabs.first { $0.id == preview }!
        let program = TerminalProgram.identify(command: "sleep 10")
        let running = RemoteShellState(isRunning: true)
        for tab in [local, remote] {
            try check(SidebarBusyIndicator.isVisible(tab: tab, state: running, foregroundProgram: nil), "An unnamed running job has a busy ring")
            try check(!SidebarBusyIndicator.isVisible(tab: tab, state: commandState, foregroundProgram: program), "A finished command clears the ring despite a stale program sample")
        }
        try check(SidebarBusyIndicator.isVisible(tab: local, state: nil, foregroundProgram: program), "Local foreground jobs are visible without shell integration")
        try check(!SidebarBusyIndicator.isVisible(tab: local, state: nil, foregroundProgram: .init(kind: .shell, name: "zsh")), "An idle local shell has no ring")
        try check(!SidebarBusyIndicator.isVisible(tab: remote, state: nil, foregroundProgram: program), "The SSH transport alone is never a remote job")
        try check(!SidebarBusyIndicator.isVisible(tab: filePreview, state: running, foregroundProgram: program), "File previews have no busy ring")
        let pi = TerminalProgram.identify(command: "pi")
        try check(!SidebarBusyIndicator.isVisible(tab: local, state: nil, foregroundProgram: pi), "An agent waiting for input has no ring")
        try check(SidebarBusyIndicator.isVisible(tab: local, state: nil, foregroundProgram: pi, isProgramWorking: true), "A working agent has a ring")
        try check(!SidebarBusyIndicator.isVisible(tab: local, state: running, foregroundProgram: pi), "An unnamed local job is the agent the process table shows")
        var grok = running
        grok.runningCommand = "grok --resume fixture"
        try check(!SidebarBusyIndicator.isVisible(tab: remote, state: grok, foregroundProgram: nil), "A remote agent waiting for input has no ring")
        try check(SidebarBusyIndicator.isVisible(tab: remote, state: grok, foregroundProgram: nil, isProgramWorking: true), "A working remote agent has a ring")
        var unavailable = remote
        unavailable.reconnecting = true
        try check(!SidebarBusyIndicator.isVisible(tab: unavailable, state: running, foregroundProgram: nil), "Reconnecting hides a stale running job")
        unavailable.reconnecting = false
        unavailable.exited = true
        try check(!SidebarBusyIndicator.isVisible(tab: unavailable, state: running, foregroundProgram: nil), "Disconnected terminals have no busy ring")
        try check(model.panelRow(for: r1, in: window)?.block == .ungrouped, "Legacy wrong local placement is repaired")
        try check(model.panelRow(for: l2, in: window)?.block == .localGroup, "Legacy wrong remote placement is repaired")
        try check(model.panelRow(for: ml, in: window)?.block == .mixedGroup, "Mixed split has its own category")
        try check(model.panelRows(in: .workspace(workspaceID), window: window).count == 2, "Mixed workspace remains intact")
        try check(model.workspace(for: workspaceID)?.name == "Mixed workspace", "Workspace name survives")

        if ProcessInfo.processInfo.environment["NATTY_SIDEBAR_PREVIEW"] == "1" {
            for tab in model.tabs where tab.hasTerminal {
                _ = SSHTerminalRegistry.view(for: tab.sessionID) {
                    let view = SSHTerminalNSView(frame: .zero)
                    view.sessionID = tab.sessionID
                    return view
                }
            }
            window.presentation.sidebarCollapsed = false
            native.contentViewController = NSHostingController(rootView: RootView(model: model, window: window))
            native.setContentSize(NSSize(width: 1100, height: 760))
            native.orderFrontRegardless()
            print("Isolated sidebar preview ready")
            fflush(stdout)
            try await Task.sleep(for: .milliseconds(350))
            native.contentView?.layoutSubtreeIfNeeded()
            if let view = native.contentView,
               let image = view.bitmapImageRepForCachingDisplay(in: view.bounds),
               let output = ProcessInfo.processInfo.environment["NATTY_SIDEBAR_PREVIEW_OUTPUT"] {
                view.cacheDisplay(in: view.bounds, to: image)
                try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
                try check(model.tabs.count == 9, "Rendering must not launch or close terminal fixtures")
                print("Rendered production RootView to \(output)")
            }
            return
        }

        model.selectTab(ml, in: window, focusTerminal: false)
        let order = model.panelRows(in: window).map(\.id)
        model.selectTab(mr, in: window, focusTerminal: false)
        try check(model.panelRows(in: window).map(\.id) == order, "Focus inside mixed split cannot move the row")
        try check(model.workspaces.first(where: { $0.id == mixed.id })?.panels == mixed.panels, "Split geometry and identity survive")

        model.moveToLooseGroup([l1], .ungrouped, in: window, beside: r1, after: false)
        try check(model.panelRow(for: l1, in: window)?.block == .localGroup, "Cross-category drop cannot change connection type")
        model.moveToLooseGroup([l2], .localGroup, in: window, beside: l1, after: false)
        let localOrder = model.panelRows(in: .localGroup, window: window).map(\.focusedTabID)
        try check(localOrder.firstIndex(of: l2)! < localOrder.firstIndex(of: l1)!, "Within-category reorder works")
        model.reorderSidebarBlock(.workspace(workspaceID), toIndex: 0, in: window)
        try check(model.panelRows(in: window).first?.block == .localGroup, "Workspace dragging cannot reorder categories")

        model.selectOnly(l2, in: window, focusTerminal: false)
        model.clickSidebar(r1, command: false, shift: true, in: window, focusTerminal: false)
        let rangeRows = model.panelRows(in: window)
        let lower = rangeRows.firstIndex(where: { $0.leafIDs.contains(l2) })!
        let upper = rangeRows.firstIndex(where: { $0.leafIDs.contains(r1) })!
        try check(window.sidebarSelection == Set(rangeRows[min(lower, upper)...max(lower, upper)].flatMap(\.leafIDs)), "Shift range follows displayed categories")
        model.clickSidebar(mr, command: true, shift: false, in: window, focusTerminal: false)
        try check(window.sidebarSelection.contains(ml) && window.sidebarSelection.contains(mr), "Command multi-select includes the whole mixed panel")
        model.createAreaFromSidebar([l1, l2], in: window)
        let localWorkspace = model.panelRow(for: l1, in: window)!.workspaceID!
        try check(model.connectionGroup(for: .workspace(localWorkspace)) == .local, "Pure local workspace stays in Local")
        model.dissolveWorkspace(localWorkspace)
        model.createAreaFromSidebar([r1, r2], in: window)
        let remoteWorkspace = model.panelRow(for: r1, in: window)!.workspaceID!
        try check(model.connectionGroup(for: .workspace(remoteWorkspace)) == .remote, "Pure remote workspace stays in Remote")
        model.dissolveWorkspace(remoteWorkspace)

        model.updatePresentation(in: window) { $0.collapsedConnectionGroups = [.remote, .mixed]; $0.collapsedWorkspaces = [workspaceID] }
        try check(model.visiblePanelRows(in: window).allSatisfy { model.connectionGroup(for: $0.block) == .local }, "Collapsed groups excluded from range selection")
        model.selectTab(wr, in: window, focusTerminal: false)
        try check(!window.presentation.collapsedConnectionGroups.contains(.mixed) && !window.presentation.collapsedWorkspaces.contains(workspaceID), "Explicit selection reveals category and workspace")
        model.selectTab(l1, in: window, focusTerminal: false)
        try check(model.selectAdjacentTerminal(forward: true, in: window), "Next-terminal navigation succeeds")
        let currentRows = model.panelRows(in: window)
        let index = currentRows.firstIndex(where: { $0.leafIDs.contains(l1) })!
        try check(window.selectedTabID == currentRows[(index + 1) % currentRows.count].focusedTabID, "Keyboard order matches sidebar")

        // Traverse every row in both directions, including category/workspace boundaries and wrapping.
        let navigationOrder = currentRows.map(\.focusedTabID)
        model.selectTab(navigationOrder[0], in: window, focusTerminal: false)
        for step in 1...navigationOrder.count {
            try check(model.selectAdjacentTerminal(forward: true, in: window), "Forward cycling succeeds")
            try check(window.selectedTabID == navigationOrder[step % navigationOrder.count], "Forward cycling follows sidebar rows and wraps")
        }
        for step in 1...navigationOrder.count {
            try check(model.selectAdjacentTerminal(forward: false, in: window), "Reverse cycling succeeds")
            try check(window.selectedTabID == navigationOrder[(navigationOrder.count - step) % navigationOrder.count], "Reverse cycling follows sidebar rows and wraps")
        }

        model.mergeSidebar([l1, r1], onto: l1, as: .columns, in: window)
        try check(model.panelRow(for: l1, in: window)?.block == .mixedGroup, "Cross-category merge enters Mixed")
        try check(Set(model.panelRow(for: l1, in: window)!.leafIDs) == [l1, r1], "Merge preserves both terminals")
        model.splitSidebar([l1, r1], in: window)
        try check(model.panelRow(for: l1, in: window)?.block == .localGroup && model.panelRow(for: r1, in: window)?.block == .ungrouped, "Detach returns each terminal to its type")
        model.dissolveWorkspace(workspaceID)
        try check(model.panelRow(for: wl, in: window)?.block == .localGroup && model.panelRow(for: wr, in: window)?.block == .ungrouped, "Dissolving workspace preserves sessions and reclassifies")

        model.updatePresentation(in: window) { $0.collapsedConnectionGroups = [.local, .remote, .mixed] }
        model.flushSession()
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: defaults.data(forKey: SessionSnapshot.storageKey)!)
        try check(saved.windows?.first?.presentation?.collapsedConnectionGroups == Set(SidebarConnectionGroup.allCases), "Collapse state persisted")
        try check(Set(saved.windows?.first?.mixedGroup ?? []) == [ml, mr], "Mixed split membership persisted")
        let restored = WindowState()
        saved.apply(to: restored, keeping: Set(model.tabs.map(\.id)))
        try check(restored.presentation.collapsedConnectionGroups == Set(SidebarConnectionGroup.allCases), "Collapse state restored")
        try check(restored.looseMembers == window.looseMembers, "Ordering and mixed members round-trip")
        model.openLocalTerminal(at: home, in: window)
        try await wait { model.tabs.count == 10 }
        try check(!window.presentation.collapsedConnectionGroups.contains(.local), "New local terminal reveals Local")
        model.openHost("fixture-new-remote", in: window)
        try await wait { model.tabs.count == 11 }
        try check(!window.presentation.collapsedConnectionGroups.contains(.remote), "New remote terminal reveals Remote")
        print("Verified legacy migration, preview, mixed focus, workspace integrity, order, selection, drag constraints, merge/detach, persistence, and new-terminal reveal")
        // A context action remains bound to its original row after keyboard selection changes.
        let target = model.panelRow(for: l2, in: window)!
        window.sidebarSelection = [l2]
        let close = SidebarActions.panelItems(target, model: model, window: window, onRename: {}).last!
        model.selectOnly(r1, in: window, focusTerminal: false)
        close.action()
        try check(!model.tabs.contains { $0.id == l2 } && model.tabs.contains { $0.id == r1 },
                  "Close must target the clicked row, not the subsequently focused terminal")
        print("Verified sidebar menus and frozen action targets")
        // Shell exit must remove the pane, history and saved session just like context-close.
        model.selectOnly(ml, in: window, focusTerminal: false)
        window.terminalMRU = [ml, mr]
        model.terminalDidExit(ml, code: 0, lived: 10)
        try check(!model.tabs.contains { $0.id == ml }, "Local shell exit removes its terminal")
        try check(model.panelRow(for: mr, in: window)?.leafIDs == [mr], "Exit collapses the split to its surviving pane")
        try check(window.selectedTabID == mr, "Exit selects the surviving split pane")
        try check(!window.terminalMRU.contains(ml) && !window.sidebarSelection.contains(ml), "Exit clears terminal history and sidebar selection")
        model.terminalDidExit(ml, code: 0, lived: 10)
        try check(model.tabs.contains { $0.id == mr }, "A repeated exit cannot close a different pane")
        model.terminalDidExit(l1, code: 255, lived: 1)
        model.terminalDidExit(wl, code: nil, lived: 1)
        try check(!model.tabs.contains { $0.id == l1 || $0.id == wl }, "Every local exit closes, including nonzero or signalled exit")
        model.terminalDidExit(r1, code: 0, lived: 10)
        model.terminalDidExit(wr, code: 1, lived: 10)
        try check(!model.tabs.contains { $0.id == r1 || $0.id == wr }, "Remote shell exit closes on zero or nonzero shell status")
        model.terminalDidExit(r2, code: 255, lived: 1)
        model.terminalDidExit(mr, code: nil, lived: 1)
        try check(model.tabs.first { $0.id == r2 }?.exited == true && model.tabs.first { $0.id == mr }?.exited == true,
                  "SSH failures retain disconnected terminals for reconnect")
        model.flushSession()
        let afterExit = try JSONDecoder().decode(SessionSnapshot.self, from: defaults.data(forKey: SessionSnapshot.storageKey)!)
        let closedIDs: Set<UUID> = [ml, l1, wl, r1, wr]
        try check(closedIDs.isDisjoint(with: afterExit.tabs.map(\.id)), "Closed shells are absent from the saved session")
        print("Verified shell-exit cleanup, split selection, persistence, duplicate callbacks and SSH failure retention")
    }

    @MainActor static func checkSidebarMenus(model: AppModel, window: WindowState, local: UUID,
                                             remote: UUID, splitLeaf: UUID, workspace: Workspace) throws {
        let selection = window.sidebarSelection, focused = window.selectedTabID
        defer { window.sidebarSelection = selection; window.selectedTabID = focused }
        func items(_ id: UUID) -> [FamilyMenuItem] {
            SidebarActions.panelItems(model.panelRow(for: id, in: window)!, model: model, window: window, onRename: {})
        }
        func named(_ key: String.LocalizationValue, in items: [FamilyMenuItem]) -> FamilyMenuItem? {
            items.first { $0.title == String(localized: key) }
        }
        func checkSeparators(_ items: [FamilyMenuItem]) throws {
            try check(items.first?.isSeparator != true && items.last?.isSeparator != true, "No edge separator")
            for pair in zip(items, items.dropFirst()) {
                try check(!(pair.0.isSeparator && pair.1.isSeparator), "No consecutive separators")
            }
            for item in items where !item.children.isEmpty { try checkSeparators(item.children) }
        }
        window.sidebarSelection = [remote]
        let localItems = items(local)
        try check(window.sidebarSelection == [remote] && window.selectedTabID == focused, "Right-click does not move focus or selection")
        try check(named("New Terminal Here", in: localItems) != nil, "Local row opens another terminal at cwd")
        try check(named("Reconnect", in: localItems) == nil, "Local row cannot use SSH reconnect")
        try check(named("Move out of Workspace", in: localItems) == nil, "Loose panel does not offer removal")
        window.selectedTabID = local
        let selectedItems = items(local)
        try check(named("Open Files", in: selectedItems) != nil && named("Split View", in: selectedItems) != nil &&
                  named("Close Terminal", in: selectedItems) != nil,
                  "Selected and unselected terminals retain their file, split and close actions")
        let closeChord = KeyChord(key: "w", modifiers: [.command, .control])
        AppShortcuts.setChords([.closeTab: closeChord], store: .standard)
        for id in [local, remote] {
            let menu = FamilyMenuPresenter.menu(items(id))
            let closeItem = menu.item(withTitle: String(localized: "Close Terminal"))!
            try check(closeItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed,
                      "Sidebar Close Terminal has a red title in the native menu")
            try check(closeItem.keyEquivalent == closeChord.key && closeItem.keyEquivalentModifierMask == closeChord.menuModifierMask,
                      "Sidebar close uses the current configured shortcut")
        }
        let remoteItems = items(remote)
        try check(named("New Connection", in: remoteItems) != nil, "Remote connection action exists")
        try check(named("Reveal in Finder", in: remoteItems) == nil, "Remote row cannot reveal a local path")
        try check(named("Copy Info", in: remoteItems) == nil, "Host copying belongs to the information dialog")
        try check(named("Copy Path", in: remoteItems)?.enabled == false, "Unknown remote cwd is disabled")
        let pageItems = TerminalPaneActions.items(tab: model.tabs.first { $0.id == remote }!, model: model, window: window)
        let sharedKeys: [String.LocalizationValue] = ["New Connection", "Reconnect", "Open Files", "Copy Path", "Host Information", "Split View"]
        for key in sharedKeys {
            try check(named(key, in: remoteItems) != nil && named(key, in: pageItems) != nil,
                      "Sidebar and terminal page share the same terminal actions")
        }
        let split = items(splitLeaf)
        try check(named("Arrange Panel", in: split) != nil && named("Detach Panels", in: split)?.enabled == true,
                  "Split row operates on all its panes")
        try check(split.first?.children.isEmpty == false, "Single-terminal actions are nested for a split")
        let splitIDs = model.panelRow(for: splitLeaf, in: window)!.leafIDs
        window.sidebarSelection = Set(splitIDs + [remote])
        let batch = items(splitLeaf)
        try check(named("Rename…", in: batch) == nil && named("New Connection", in: batch) == nil, "Batch omits single-target operations")
        try check(named("Merge Panels", in: batch) != nil, "Batch supports merge")
        let workspaceItems = SidebarActions.workspaceItems(workspace, model: model, window: window, onRename: {})
        try check(named("Add Selected Panels", in: workspaceItems)?.enabled == true, "Workspace can adopt selected panels")
        try check(named("Dissolve Workspace…", in: workspaceItems)?.destructive == false, "Dissolve does not terminate sessions")
        try check(named("Close All Terminals…", in: workspaceItems)?.destructive == true, "Closing workspace is explicitly destructive")
        for menu in [localItems, remoteItems, split, batch, workspaceItems] { try checkSeparators(menu) }
        for commands in [localItems, remoteItems, split, batch, workspaceItems] {
            let native = FamilyMenuPresenter.menu(commands)
            try check(native.items.count == commands.count, "Native sidebar menu retains every command")
            try check(zip(native.items, commands).allSatisfy { $0.isEnabled == $1.enabled }, "Native sidebar menu retains command availability")
        }
        // Reconnect/reopen availability is based on actual connection state, not directory or focus.
        var remoteTab = model.tabs.first { $0.id == remote }!
        remoteTab.exited = false
        try check(named("Reconnect", in: SidebarActions.terminalItems(remoteTab, model: model, window: window))?.enabled == false,
                  "Connected terminal cannot be restarted by reconnect")
        remoteTab.exited = true
        try check(named("Reconnect", in: SidebarActions.terminalItems(remoteTab, model: model, window: window))?.enabled == true,
                  "Disconnected terminal can reconnect")
        remoteTab.reconnecting = true
        remoteTab.connectionNotice = .waiting(1)
        let waiting = SidebarActions.terminalItems(remoteTab, model: model, window: window)
        try check(named("Reconnect Now", in: waiting)?.enabled == true && named("Cancel Reconnect", in: waiting)?.enabled == true,
                  "A waiting retry can be expedited or cancelled")
        remoteTab.reconnecting = false
        remoteTab.exited = false
        remoteTab.connectionNotice = .connecting(2)
        let connecting = SidebarActions.terminalItems(remoteTab, model: model, window: window)
        try check(named("Reconnect", in: connecting)?.enabled == false && named("Connection Diagnostics", in: connecting) != nil,
                  "An active retry permits diagnostics but cannot be started twice")
        var localTab = model.tabs.first { $0.id == local }!
        localTab.exited = true
        try check(named("Reopen Terminal", in: SidebarActions.terminalItems(localTab, model: model, window: window)) != nil,
                  "Exited local shell can reopen")
        let original = model.tabs.first { $0.id == local }!
        let originalRows = model.panelRows(in: window).map(\.panelID)
        model.markClosed(local, lived: 10)
        model.reopenLocalTerminal(local)
        let reopened = model.tabs.first { $0.id == local }!
        try check(!reopened.exited && reopened.generation == original.generation + 1 && reopened.directory == original.directory,
                  "Reopen starts a fresh shell at the same directory and identity")
        try check(model.panelRows(in: window).map(\.panelID) == originalRows, "Reopen preserves sidebar panels and order")
        model.reopenLocalTerminal(local)
        try check(model.tabs.first { $0.id == local }!.generation == reopened.generation, "Reopen cannot restart a running shell")
    }

    @MainActor static func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try check(predicate(), "Timed out waiting for model")
    }
}
