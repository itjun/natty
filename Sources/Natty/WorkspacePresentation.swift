import Foundation
import CoreGraphics

/// Fixed connection categories; classification never follows the focused split pane.
enum SidebarConnectionGroup: String, Codable, CaseIterable {
    case local, remote, mixed

    var title: String {
        switch self {
        case .local: String(localized: "This Mac")
        case .remote: String(localized: "Remote")
        case .mixed: String(localized: "Mixed")
        }
    }

    var symbol: String {
        switch self {
        case .local: "desktopcomputer"
        case .remote: "cloud"
        case .mixed: "square.grid.2x2"
        }
    }
}

/// Window chrome only. Session identities, sidebar ordering and pane trees stay in their
/// existing models. Files always opens as an independent page over the terminal.
struct WorkspacePresentation: Codable, Equatable {
    private static let currentVersion = 8
    private var presentationVersion = currentVersion
    var filesVisible = false
    // Retained so older saved layouts and width-based callers can still round-trip.
    var filesHeightRatio: Double = WorkspaceChromeLayout.defaultFilesHeightRatio
    var filesWidth: Double = WorkspaceChromeLayout.defaultFilesWidth
    var sidebarCollapsed = true
    var commandPreviewExpanded = false
    var commandPreviewHeight: Double = CommandPreviewLayout.defaultHeight
    var collapsedWorkspaces: Set<UUID> = []
    var collapsedConnectionGroups: Set<SidebarConnectionGroup> = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case presentationVersion, filesVisible, filesWidth, filesHeightRatio
        case sidebarCollapsed, collapsedWorkspaces
        case commandPreviewExpanded, commandPreviewHeight, collapsedConnectionGroups
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        filesVisible = try values.decodeIfPresent(Bool.self, forKey: .filesVisible) ?? false
        filesHeightRatio = WorkspaceChromeLayout.storedFilesHeightRatio(
            try values.decodeIfPresent(Double.self, forKey: .filesHeightRatio) ?? WorkspaceChromeLayout.defaultFilesHeightRatio)
        filesWidth = WorkspaceChromeLayout.storedFilesWidth(
            try values.decodeIfPresent(Double.self, forKey: .filesWidth) ?? WorkspaceChromeLayout.defaultFilesWidth)
        sidebarCollapsed = try values.decodeIfPresent(Bool.self, forKey: .sidebarCollapsed) ?? true
        commandPreviewExpanded = try values.decodeIfPresent(Bool.self, forKey: .commandPreviewExpanded) ?? false
        commandPreviewHeight = CommandPreviewLayout.storedHeight(
            try values.decodeIfPresent(Double.self, forKey: .commandPreviewHeight) ?? CommandPreviewLayout.defaultHeight)
        collapsedWorkspaces = try values.decodeIfPresent(Set<UUID>.self, forKey: .collapsedWorkspaces) ?? []
        collapsedConnectionGroups = try values.decodeIfPresent(Set<SidebarConnectionGroup>.self, forKey: .collapsedConnectionGroups) ?? []
        let savedVersion = try values.decodeIfPresent(Int.self, forKey: .presentationVersion) ?? 0
        if savedVersion < 2 && values.contains(.sidebarCollapsed) { sidebarCollapsed = false }
        presentationVersion = max(savedVersion, Self.currentVersion)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(presentationVersion, forKey: .presentationVersion)
        try values.encode(filesVisible, forKey: .filesVisible)
        try values.encode(filesWidth, forKey: .filesWidth)
        try values.encode(filesHeightRatio, forKey: .filesHeightRatio)
        try values.encode(sidebarCollapsed, forKey: .sidebarCollapsed)
        try values.encode(commandPreviewExpanded, forKey: .commandPreviewExpanded)
        try values.encode(CommandPreviewLayout.storedHeight(commandPreviewHeight), forKey: .commandPreviewHeight)
        try values.encode(collapsedWorkspaces, forKey: .collapsedWorkspaces)
        try values.encode(collapsedConnectionGroups, forKey: .collapsedConnectionGroups)
    }

    static func restored(_ saved: Self?, legacyFiles: Bool) -> Self {
        var result = saved ?? Self()
        if saved == nil { result.filesVisible = legacyFiles }
        result.filesWidth = WorkspaceChromeLayout.storedFilesWidth(result.filesWidth)
        result.filesHeightRatio = WorkspaceChromeLayout.storedFilesHeightRatio(result.filesHeightRatio)
        result.commandPreviewHeight = CommandPreviewLayout.storedHeight(result.commandPreviewHeight)
        return result
    }
}

enum CommandPreviewLayout {
    /// 短命令按内容收紧，长命令保留滚动，始终给指令列表留出空间。
    static func compactHeight(available: CGFloat, contentHeight: CGFloat) -> CGFloat {
        min(max(0, available - minimumListHeight - 17), min(200, max(76, ceil(contentHeight) + 56)))
    }
    static let defaultHeight: Double = 320
    static let minimumHeight: Double = 160
    static let maximumHeight: Double = 1200
    static let collapsedHeight: CGFloat = 32
    static let dividerHeight: CGFloat = 9
    static let minimumListHeight: CGFloat = 120

    static func storedHeight(_ height: Double) -> Double {
        height.isFinite ? min(maximumHeight, max(minimumHeight, height)) : defaultHeight
    }

    /// Fitting a short window never changes the user's stored height.
    static func visibleHeight(available: CGFloat, expanded: Bool, preferred: Double) -> CGFloat {
        if !expanded { return min(collapsedHeight, max(0, available - dividerHeight)) }
        let maximum = max(0, available - minimumListHeight - dividerHeight)
        return min(CGFloat(storedHeight(preferred)), maximum)
    }
}

/// 预览是工作区内的并排卡片；临时适配窄窗口，不写入分屏树或比例。
enum WorkspacePreviewLayout {
    static let defaultWidth: Double = 480
    static let minimumWidth: CGFloat = 280
    static let minimumTerminalWidth: CGFloat = 200
    static func storedWidth(_ width: Double) -> Double {
        width.isFinite ? max(minimumWidth, width) : defaultWidth
    }
    static func visibleWidth(available: CGFloat, isOpen: Bool, preferred: Double,
                             isEqualSplit: Bool = false, spacing: CGFloat = 8) -> CGFloat {
        guard isOpen else { return 0 }
        if isEqualSplit { return max(0, (available - spacing) / 2) }
        return min(CGFloat(storedWidth(preferred)), max(0, available - minimumTerminalWidth - spacing))
    }
}

enum WorkspaceChromeLayout {
    static let defaultSidebarWidth: Double = 260
    static let toolbarHeight: CGFloat = 48
    static let searchHeight: CGFloat = 34
    static let selectionBarHeight: CGFloat = 32
    static let defaultFilesWidth: Double = 360
    static let minimumFilesWidth: CGFloat = 300
    static let dividerWidth: CGFloat = 5
    static let gridMinimumWidth: CGFloat = 640
    static let maximumStoredFilesWidth: Double = 1600
    static let defaultFilesHeightRatio: Double = 0.60

    static func storedFilesHeightRatio(_ ratio: Double) -> Double {
        guard ratio.isFinite else { return defaultFilesHeightRatio }
        return min(max(ratio, 0.25), 0.75)
    }

    static func storedFilesWidth(_ width: Double) -> Double {
        guard width.isFinite else { return defaultFilesWidth }
        return min(max(width, Double(minimumFilesWidth)), maximumStoredFilesWidth)
    }

    static func temporarilyCollapseSidebar(totalWidth: CGFloat, sidebarWidth: CGFloat, filesVisible: Bool) -> Bool {
        filesVisible && totalWidth - sidebarWidth < minimumFilesWidth * 2 + dividerWidth
    }
}
