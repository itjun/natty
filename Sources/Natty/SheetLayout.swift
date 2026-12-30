import Foundation

enum SheetLayout {
    static let terminalCommandSidebarWidth: CGFloat = 270
    static let terminalCommandSidebarMinimumWidth: CGFloat = 230
    static let terminalCommandSidebarMaximumWidth: CGFloat = 420
    static let terminalMinimumContentWidth: CGFloat = 180
    static let hostInformation: CGFloat = 520
    static let hostInformationHeight: CGFloat = 640
    static let quickCommand: CGFloat = 880
    static let quickCommandHeight: CGFloat = 760
    static let quickCommandPreviewHeight: CGFloat = 280
    static let commandEditor: CGFloat = 760
    static let commandEditorHeight: CGFloat = 620
    static let commandLibrary: CGFloat = 1040
    static let commandLibraryHeight: CGFloat = 760
    static let commandLibraryNavigation: CGFloat = 180
    static let commandLibraryPaneMinWidth: CGFloat = 260
    static let commandLibraryDefaultSplitRatio: CGFloat = 0.38
    static let commandLibraryNameColumn: CGFloat = 240
    static let commandLibraryPreviewHeight: CGFloat = 76
    static let commandFolderPicker: CGFloat = 800
    static let commandFolderPickerHeight: CGFloat = 400
    static let commandFolderColumnWidth: CGFloat = 190
    static let commandSidebarPreviewHeight: CGFloat = 180
    static let commandSidebarPreviewWidth: CGFloat = 420
    static let commandSidebarPreviewMaxWidth: CGFloat = 900
    static let commandSidebarRowHeight: CGFloat = 40
    static let commandSidebarUsageRowHeight: CGFloat = 60
    static let commandSidebarDetailsHeight: CGFloat = 220
    static let commandPreviewInset: CGFloat = 16
    static let commandPreviewCodeInset: CGFloat = 10
    static let commandPreviewCodeSpacing: CGFloat = 8
    static let confirmation: CGFloat = 420
    static let dialogInset: CGFloat = 32
    static let search: CGFloat = 652
    static let searchCategoryHeight: CGFloat = 37
    static let searchBottomInset: CGFloat = 11
    static let searchBatchHeight: CGFloat = 49
    static let searchVisibleRows = 8
    static let sessionBodyHeight = searchFieldHeight + searchCategoryHeight + CGFloat(searchVisibleRows) * pickerRowHeight + searchBottomInset
    static let searchMaximumHeight = sessionBodyHeight - searchBottomInset + searchBatchHeight
    static let settings: CGFloat = 880
    static let settingsBodyHeight: CGFloat = 720
    /// Search field at the top of the host picker.
    static let searchFieldHeight: CGFloat = 58
    /// One host row in the host picker.
    static let pickerRowHeight: CGFloat = 48
    /// File list in the "convert to UTF-8 + LF before upload" alert.
    static let uploadCheckListWidth: CGFloat = 460
    static let uploadCheckListMaxHeight: CGFloat = 240
    /// Update notes dialog. The short height is only used before any release notes are known.
    static let appUpdate: CGFloat = 480
    static let appUpdateHeight: CGFloat = 420
    static let appUpdateCompactHeight: CGFloat = 220
}
