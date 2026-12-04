import Foundation
import CoreGraphics

@main
struct WorkspacePresentationTests {
    static func main() throws {
        for width in [CGFloat(600), 1420, 2200] {
            let preview = WorkspacePreviewLayout.visibleWidth(available: width, isOpen: true, preferred: 480, isEqualSplit: true)
            precondition(preview == width - 8 - preview, "double click evenly splits at every window width")
        }
        precondition(WorkspacePreviewLayout.visibleWidth(available: 1600, isOpen: true, preferred: 1100) == 1100,
                     "wide diff can grow past the old fixed cap")
        let fresh = WorkspacePresentation.restored(nil, legacyFiles: false)
        precondition(!fresh.filesVisible && fresh.filesWidth == 360)
        precondition(fresh.sidebarCollapsed, "new windows start with a hidden sidebar")
        let legacy = WorkspacePresentation.restored(nil, legacyFiles: true)
        precondition(legacy.filesVisible, "legacy Files opens the Files page")
        var saved = fresh
        saved.sidebarCollapsed = true
        saved.filesVisible = true
        saved.filesWidth = 512
        saved.filesHeightRatio = 0.7
        saved.commandPreviewHeight = 496
        saved.commandPreviewExpanded = false
        saved.collapsedWorkspaces = [UUID(), UUID()]
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(WorkspacePresentation.self, from: data)
        precondition(WorkspacePresentation.restored(decoded, legacyFiles: false) == saved)
        var closed = saved
        closed.filesVisible = false
        precondition(!WorkspacePresentation.restored(closed, legacyFiles: true).filesVisible,
                     "explicit new presentation wins over a legacy focused area")
        precondition(WorkspaceChromeLayout.storedFilesWidth(.nan) == 360)
        precondition(WorkspaceChromeLayout.storedFilesWidth(.infinity) == 360)
        precondition(WorkspaceChromeLayout.storedFilesWidth(-10) == 300)
        precondition(WorkspaceChromeLayout.storedFilesWidth(-.infinity) == 360)
        precondition(WorkspaceChromeLayout.storedFilesWidth(100_000) == 1600)
        var invalidDimensions = saved
        invalidDimensions.filesWidth = .nan
        let repairedDimensions = WorkspacePresentation.restored(invalidDimensions, legacyFiles: false)
        precondition(repairedDimensions.filesWidth == 360)
        precondition(WorkspaceChromeLayout.storedFilesHeightRatio(.nan) == 0.6)
        precondition(WorkspaceChromeLayout.storedFilesHeightRatio(.infinity) == 0.6)
        precondition(WorkspaceChromeLayout.storedFilesHeightRatio(-10) == 0.25)
        precondition(WorkspaceChromeLayout.storedFilesHeightRatio(10) == 0.75)

        let previousDock = Data(#"{"filesVisible":true,"filesExpanded":false,"filesWidth":360,"sidebarCollapsed":false,"collapsedWorkspaces":[]}"#.utf8)
        let migratedDock = try JSONDecoder().decode(WorkspacePresentation.self, from: previousDock)
        precondition(migratedDock.filesVisible && !migratedDock.sidebarCollapsed,
                     "previous narrow-dock snapshots restore into the Files page")
        precondition(migratedDock.filesWidth == 360)
        let collapsedGroup = UUID()
        let previousWorkspace = try JSONSerialization.data(withJSONObject: [
            "presentationVersion": 1,
            "filesVisible": true,
            "filesExpanded": true,
            "filesWorkspace": false,
            "filesWidth": 612,
            "sidebarCollapsed": true,
            "collapsedWorkspaces": [collapsedGroup.uuidString]
        ])
        let migratedWorkspace = try JSONDecoder().decode(WorkspacePresentation.self, from: previousWorkspace)
        precondition(migratedWorkspace.filesVisible && !migratedWorkspace.sidebarCollapsed)
        precondition(migratedWorkspace.filesWidth == 612
                        && migratedWorkspace.collapsedWorkspaces == [collapsedGroup],
                     "the version-two chrome migration keeps saved widths and workspace identities")
        let obsoleteKeys = ["filesWorkspace", "filesLayout", "filesExpanded", "toolSidebarOpen", "toolSidebarWidth"]
        let migratedJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(migratedWorkspace)) as! [String: Any]
        precondition(migratedJSON["presentationVersion"] as? Int == 8)
        precondition(obsoleteKeys.allSatisfy { migratedJSON[$0] == nil }, "obsolete layout keys are not written")
        let minimalSnapshot = try JSONDecoder().decode(WorkspacePresentation.self, from: Data("{}".utf8))
        precondition(minimalSnapshot == fresh, "snapshots missing new fields use safe defaults")
        let previousSeven = try JSONDecoder().decode(WorkspacePresentation.self, from: Data(#"""
            {"presentationVersion":7,"filesVisible":true,"filesLayout":"belowTerminal","filesExpanded":true,
             "filesWidth":480,"filesHeightRatio":0.7,"sidebarCollapsed":false,
             "toolSidebarOpen":true,"toolSidebarWidth":410,"commandPreviewExpanded":true,"commandPreviewHeight":400}
            """#.utf8))
        precondition(previousSeven.filesVisible && previousSeven.filesWidth == 480 && previousSeven.filesHeightRatio == 0.7
                        && !previousSeven.sidebarCollapsed
                        && previousSeven.commandPreviewExpanded && previousSeven.commandPreviewHeight == 400,
                     "version-seven snapshots with obsolete layout keys keep every live preference")
        let resavedSeven = try JSONSerialization.jsonObject(with: JSONEncoder().encode(previousSeven)) as! [String: Any]
        precondition(resavedSeven["presentationVersion"] as? Int == 8
                        && obsoleteKeys.allSatisfy { resavedSeven[$0] == nil })
        let previousPreview = try JSONDecoder().decode(WorkspacePresentation.self,
            from: Data(#"{"presentationVersion":5,"toolSidebarOpen":true,"toolSidebarWidth":410}"#.utf8))
        precondition(!previousPreview.commandPreviewExpanded && previousPreview.commandPreviewHeight == 320)
        for (stored, expected) in [(-200.0, 160.0), (496, 496), (9000, 1200)] {
            let payload = Data("{\"presentationVersion\":6,\"commandPreviewHeight\":\(stored),\"commandPreviewExpanded\":false}".utf8)
            let state = try JSONDecoder().decode(WorkspacePresentation.self, from: payload)
            precondition(state.commandPreviewHeight == expected && !state.commandPreviewExpanded)
        }
        for invalid in [Double.nan, .infinity, -.infinity] {
            precondition(CommandPreviewLayout.storedHeight(invalid) == 320)
            var corrupt = fresh
            corrupt.commandPreviewHeight = invalid
            let repaired = try JSONDecoder().decode(WorkspacePresentation.self, from: JSONEncoder().encode(corrupt))
            precondition(repaired.commandPreviewHeight == 320)
        }
        for available: CGFloat in [200, 300, 500, 900, 1800] {
            for preferred in [160.0, 320, 496, 1200] {
                let height = CommandPreviewLayout.visibleHeight(available: available, expanded: true, preferred: preferred)
                precondition(height >= 0 && height <= preferred)
                precondition(available - height - CommandPreviewLayout.dividerHeight >= CommandPreviewLayout.minimumListHeight,
                             "resizing the preview must leave room for commands")
                precondition(CommandPreviewLayout.visibleHeight(available: available, expanded: false, preferred: preferred) == 32)
            }
        }
        precondition(CommandPreviewLayout.compactHeight(available: 600, contentHeight: 16) == 76)
        precondition(CommandPreviewLayout.compactHeight(available: 600, contentHeight: 900) == 200)
        precondition(CommandPreviewLayout.compactHeight(available: 220, contentHeight: 900) == 83)
        // Temporary fitting and collapse do not replace the preferred expanded size.
        _ = CommandPreviewLayout.visibleHeight(available: 250, expanded: true, preferred: saved.commandPreviewHeight)
        _ = CommandPreviewLayout.visibleHeight(available: 900, expanded: false, preferred: saved.commandPreviewHeight)
        precondition(CommandPreviewLayout.visibleHeight(available: 900, expanded: true, preferred: saved.commandPreviewHeight) == 496)
        var reopened = migratedDock
        reopened.sidebarCollapsed = true
        let reopenedSaved = try JSONEncoder().encode(reopened)
        let reopenedRestored = try JSONDecoder().decode(WorkspacePresentation.self, from: reopenedSaved)
        precondition(reopenedRestored == reopened)
        precondition(reopenedRestored.sidebarCollapsed,
                     "an explicit sidebar choice survives after the one-time migration")
        let previousBottom = Data(#"{"presentationVersion":2,"filesVisible":true,"filesWorkspace":false,"filesHeightRatio":0.65,"sidebarCollapsed":true}"#.utf8)
        let restoredBottom = try JSONDecoder().decode(WorkspacePresentation.self, from: previousBottom)
        precondition(restoredBottom.filesVisible)
        precondition(restoredBottom.sidebarCollapsed && restoredBottom.filesHeightRatio == 0.65,
                     "old bottom layout becomes independent Files while preserving user sizing")
        precondition(!WorkspaceChromeLayout.temporarilyCollapseSidebar(totalWidth: 880, sidebarWidth: 260,
                        filesVisible: true))
        precondition(WorkspaceChromeLayout.temporarilyCollapseSidebar(totalWidth: 880, sidebarWidth: 420,
                        filesVisible: true))

        for total: CGFloat in [880, 960, 1100, 1440, 1800] {
            for sidebar: CGFloat in [200, 260, 420] {
                let collapse = WorkspaceChromeLayout.temporarilyCollapseSidebar(
                    totalWidth: total, sidebarWidth: sidebar, filesVisible: true)
                precondition(total - (collapse ? 0 : sidebar) >= WorkspaceChromeLayout.minimumFilesWidth * 2,
                             "both file panes stay usable, even at the smallest window")
                precondition(!WorkspaceChromeLayout.temporarilyCollapseSidebar(
                    totalWidth: total, sidebarWidth: sidebar, filesVisible: false),
                             "closing files restores the user's sidebar preference")
            }
        }

        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let group = WorkspaceBoard.create([a, b, c, d], in: [])[0]
        precondition(WorkspaceBoard.splitNumber(for: a, in: group) == nil)
        let paired = WorkspaceBoard.drop(dragged: b, onto: a, edge: .right, in: [group])
        let twoPairs = WorkspaceBoard.drop(dragged: d, onto: c, edge: .bottom, in: paired)
        let markers = [a, b, c, d].map { WorkspaceBoard.splitNumber(for: $0, in: twoPairs[0]) }
        precondition(markers == [1, 1, 2, 2])
        let reordered = WorkspaceBoard.moveLeaf(d, beside: a, after: false, in: twoPairs)
        precondition(reordered[0].panels == twoPairs[0].panels)
        precondition([a, b, c, d].map { WorkspaceBoard.splitNumber(for: $0, in: reordered[0]) } == markers,
                     "sidebar reordering cannot change split identities or geometry")
        let detached = WorkspaceBoard.detach([a], in: twoPairs)
        precondition(WorkspaceBoard.splitNumber(for: a, in: detached[0]) == nil)
        precondition(WorkspaceBoard.splitNumber(for: b, in: detached[0]) == nil)
        print("WorkspacePresentationTests passed")
    }
}
