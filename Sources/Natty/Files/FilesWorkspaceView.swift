import AppKit
import SwiftUI

/// The independent file page has a local pane and a remote workspace with movable tabs.
struct FilesWorkspaceView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    var relay: CanvasDropRelay

    var body: some View { FilesDockView(model: model, window: window, relay: relay) }
}

/// Kept as a compatibility entry point for saved presentations. It now renders the same page.
struct FilesDockView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @ObservedObject var workspace: FileWorkspace
    var relay: CanvasDropRelay
    @Environment(\.windowChrome) private var chrome
    @Environment(\.isShellTransparent) private var isShellTransparent

    init(model: AppModel, window: WindowState, relay: CanvasDropRelay) {
        self.model = model
        self.window = window
        workspace = model.fileWorkspace(for: window)
        self.relay = relay
    }

    var body: some View {
        FilePairGrid(workspace: workspace, model: model, window: window, relay: relay, tabDrag: workspace.tabDrag)
        .padding(.horizontal, 0)
        .padding(.vertical, 0)
        .background(Color.clear)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.files.content")
        .simultaneousGesture(TapGesture().onEnded { model.focusFiles(in: window) })
        .onDisappear { relay.filesSideAnchors.removeAll() }
    }

}

private struct FilePairGrid: View {
    @ObservedObject var workspace: FileWorkspace
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    var relay: CanvasDropRelay
    @ObservedObject var tabDrag: FileTabDragTracker
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceTitlebarLeadingInset) private var titlebarLeadingInset
    @Environment(\.accessibilityReduceMotion) private var isMotionReduced
    @Environment(\.accessibilityReduceTransparency) private var isTransparencyReduced
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var ratioDrag: (id: UUID, start: CGFloat)?
    @State private var hoveredDividerID: UUID?
    /// 上一帧的分屏树。结构或叶子顺序变了就直接落位，只有纯切换焦点才滑移。
    @State private var focusLayoutSignature = ""

    var body: some View {
        GeometryReader { geometry in
            let panelInset: CGFloat = 0
            let rect = CGRect(origin: .zero, size: geometry.size)
            let layout = workspace.visibleLayout
            let frames = ShellLayout.paneFrames(of: layout, in: rect)
            let isSplit = frames.count > 1
            let focusedID = workspace.focusedGroupID
            let focusedFrame = frames[focusedID]
            let layoutSignature = PaneLayout.focusMotionSignature(layout)
            let canAnimateFocus = PaneLayout.animatesFocusSlide(
                previousSignature: focusLayoutSignature,
                signature: layoutSignature,
                isSplit: isSplit,
                isDragging: ratioDrag != nil,
                isMotionReduced: isMotionReduced)
            let focusLightAnimation = TerminalCanvas.focusLightAnimation(animated: canAnimateFocus)
            let focusShadeAnimation = TerminalCanvas.focusShadeAnimation(animated: canAnimateFocus)
            let paneBackground = TerminalCanvas.splitBackgroundRGB(chrome.background)
            let isContrastIncreased = contrast == .increased
            let focusFill = TerminalCanvas.splitFocusLightFill(
                background: paneBackground, isTransparencyReduced: isTransparencyReduced, isContrastIncreased: isContrastIncreased)
            let recessFill = TerminalCanvas.splitRecessFill(
                background: paneBackground, isTransparencyReduced: isTransparencyReduced, isContrastIncreased: isContrastIncreased)
            ZStack(alignment: .topLeading) {
                if isSplit, focusedFrame != nil {
                    // 与终端分屏同一套：未选中栏压暗，一块高亮滑到当前栏。
                    ForEach(workspace.groupIDs, id: \.self) { id in
                        if let frame = frames[id] {
                            Rectangle()
                                .fill(recessFill)
                                .opacity(focusedID == id ? 0 : 1)
                                .frame(width: frame.width, height: frame.height)
                                .position(x: frame.midX, y: frame.midY)
                                .animation(focusShadeAnimation, value: focusedID)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                                .zIndex(0.4)
                        }
                    }
                    if let focusedFrame {
                        Rectangle()
                            .fill(focusFill)
                            .frame(width: focusedFrame.width, height: focusedFrame.height)
                            .position(x: focusedFrame.midX, y: focusedFrame.midY)
                            .id("files.splitFocusLight")
                            .animation(focusLightAnimation, value: focusedID)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .zIndex(0.6)
                    }
                }
                ForEach(workspace.groupIDs, id: \.self) { id in
                    if let frame = frames[id] {
                        FileEndpointWithPreview(workspace: workspace, groupID: id, model: model, window: window,
                            relay: relay, tabDrag: tabDrag, width: max(0, frame.width - panelInset * 2),
                            isPreviewEqualSplitByDefault: frames.count == 1,
                            isDimmed: isSplit && focusedID != id, shadeAnimation: focusShadeAnimation)
                            .environment(\.workspaceTitlebarLeadingInset, frame.minX < 1 && frame.minY < 1 ? titlebarLeadingInset : 0)
                            .padding(.horizontal, panelInset)
                            .frame(width: frame.width, height: frame.height, alignment: .topLeading)
                            .clipped()
                            .offset(x: frame.minX, y: frame.minY)
                            .zIndex(1)
                    }
                }
                if isSplit {
                    ForEach(PaneLayout.dividers(of: layout, in: rect)) { divider in
                        let isVertical = divider.axis == .vertical
                        Rectangle()
                            .fill(TerminalCanvas.splitDividerFill(isDark: chrome.isDark))
                            .frame(
                                width: isVertical ? 1 : divider.frame.width,
                                height: isVertical ? divider.frame.height : 1
                            )
                            .position(x: divider.frame.midX, y: divider.frame.midY)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .zIndex(3)
                    }
                }
                ForEach(PaneLayout.dividers(of: layout, in: rect)) { divider in
                    dividerControl(divider)
                }
                if let zone = tabDrag.zone, !zone.reordering, let frame = frames[zone.group] {
                    let area = PaneLayout.reminder(for: zone.edge, in: frame)
                    RoundedRectangle(cornerRadius: Theme.Radius.card)
                        .fill(chrome.accentFill.opacity(0.65))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(chrome.accent, lineWidth: 2))
                        .frame(width: area.width, height: area.height)
                        .offset(x: area.minX, y: area.minY)
                        .allowsHitTesting(false)
                        .zIndex(5)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .onAppear { focusLayoutSignature = layoutSignature }
            .onChange(of: layoutSignature) { _, signature in focusLayoutSignature = signature }
        }
    }

    private func dividerControl(_ divider: PaneDivider) -> some View {
        let vertical = divider.axis == .vertical
        return Color.clear
            .frame(width: divider.frame.width, height: divider.frame.height)
            .overlay {
                PaneDividerHandle(
                    vertical: vertical,
                    onHover: { inside in
                        if inside {
                            hoveredDividerID = divider.id
                        } else if hoveredDividerID == divider.id {
                            hoveredDividerID = nil
                        }
                    },
                    onDragChanged: { delta in
                        if ratioDrag?.id != divider.id {
                            ratioDrag = (divider.id, workspace.ratio(of: divider.splitID))
                        }
                        guard let drag = ratioDrag, divider.span > 1 else { return }
                        workspace.setSplitRatio(divider.splitID, to: drag.start + delta / divider.span)
                    },
                    onDragEnded: { ratioDrag = nil },
                    onDoubleClick: { workspace.evenOutSplit(divider.splitID) }
                )
            }
            .offset(x: divider.frame.minX, y: divider.frame.minY)
            .zIndex(4)
    }
}

/// 每个文件面板都在自己的列表右侧展开预览。
private struct FileEndpointWithPreview: View {
    @ObservedObject var workspace: FileWorkspace
    var groupID: UUID
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    var relay: CanvasDropRelay
    @ObservedObject var tabDrag: FileTabDragTracker
    var width: CGFloat
    var isPreviewEqualSplitByDefault: Bool
    var isDimmed = false
    var shadeAnimation: Animation? = nil
    var showsHeader = true
    @Environment(\.windowChrome) private var chrome
    @State private var previewWidth = WorkspacePreviewLayout.defaultWidth
    @State private var previewDragStart: Double?
    @State private var isPreviewEqualSplitOverride: Bool?

    private var column: FileColumn? { workspace.groups[groupID]?.active }

    var body: some View {
        let isPreviewOpen = column?.preview != nil
        let cardWidth = WorkspacePreviewLayout.visibleWidth(available: width, isOpen: isPreviewOpen,
            preferred: previewWidth, isEqualSplit: isPreviewEqualSplitOverride ?? isPreviewEqualSplitByDefault,
            spacing: 0)
        let listWidth = max(0, width - cardWidth)
        HStack(spacing: 0) {
            FileEndpointPanel(workspace: workspace, groupID: groupID, model: model, window: window,
                              relay: relay, tabDrag: tabDrag, width: listWidth, showsHeader: showsHeader,
                              isDimmed: isDimmed, shadeAnimation: shadeAnimation)
                .frame(width: listWidth, alignment: .leading)
            if let column, isPreviewOpen, cardWidth > 0 {
                TextPreviewDrawer(column: column, onClose: { column.preview = nil }, isWorkspaceCard: true,
                                  isDimmed: isDimmed, shadeAnimation: shadeAnimation)
                    .id(column.id)
                    .frame(width: cardWidth)
                    .modifier(FloatingContentSurface())
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("files.preview.\(column.id)")
                    .simultaneousGesture(TapGesture().onEnded { workspace.focus(column) })
            }
        }
        .frame(width: width, alignment: .leading)
        .background(FilePointerObserver {
            if workspace.focusedGroupID != groupID {
                workspace.focusGroup(groupID)
            }
        })
        .overlay(alignment: .leading) {
            if cardWidth > 0 {
                PaneDividerHandle(vertical: true, onHover: { _ in }, onDragChanged: { delta in
                    if previewDragStart == nil { previewDragStart = Double(cardWidth) }
                    isPreviewEqualSplitOverride = false
                    previewWidth = WorkspacePreviewLayout.storedWidth((previewDragStart ?? Double(cardWidth)) - delta)
                }, onDragEnded: { previewDragStart = nil }, onDoubleClick: {
                    isPreviewEqualSplitOverride = true
                })
                .frame(width: 8)
                .offset(x: listWidth - 4)
                .accessibilityLabel(Text("Resize File Preview"))
            }
        }
        .onChange(of: isPreviewOpen) { _, _ in
            previewWidth = WorkspacePreviewLayout.defaultWidth
            previewDragStart = nil
            isPreviewEqualSplitOverride = nil
        }
    }
}

private struct FileEndpointPanel: View {
    @ObservedObject var workspace: FileWorkspace
    var groupID: UUID
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    var relay: CanvasDropRelay
    @ObservedObject var tabDrag: FileTabDragTracker
    var width: CGFloat
    var showsHeader = true
    var isDimmed = false
    var shadeAnimation: Animation? = nil
    @Environment(\.windowChrome) private var parentChrome
    @Environment(\.isShellTransparent) private var isShellTransparent

    private var column: FileColumn? { workspace.groups[groupID]?.active }

    private var chrome: WindowChrome {
        parentChrome
    }

    var body: some View {
        VStack(spacing: 0) {
            if let column {
                if showsHeader {
                    FileColumnHeader(workspace: workspace, column: column, width: width) {
                        FileEndpointTitle(workspace: workspace, column: column)
                    }
                    .opacity(isDimmed ? TerminalCanvas.unfocusedHeaderOpacity : 1)
                    .animation(shadeAnimation, value: isDimmed)
                }
                FileColumnView(workspace: workspace, column: column).id(column.id)
                    .opacity(isDimmed ? TerminalCanvas.unfocusedBodyOpacity : 1)
                    .animation(shadeAnimation, value: isDimmed)
                    .onChange(of: column.id, initial: true) { workspace.loadIfNeeded(column) }
            } else {
                VStack(spacing: Theme.Space.m) {
                    Image(systemName: SidebarConnectionGroup.remote.symbol).font(Theme.Font.emptySymbol).foregroundStyle(chrome.tertiary)
                    Text("Choose a server").font(Theme.Font.emptyTitle)

                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(isDimmed ? TerminalCanvas.unfocusedBodyOpacity : 1)
                .animation(shadeAnimation, value: isDimmed)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .modifier(FloatingContentSurface())
        .background(BoundsAnchor {
            relay.filesSideAnchors[.group(groupID)] = AnchorBox($0)
            tabDrag.panes[groupID] = AnchorBox($0)
        })
        .background(FilePointerObserver {
            if workspace.focusedGroupID != groupID { workspace.focusGroup(groupID) }
        })
        .onDisappear {
            relay.filesSideAnchors.removeValue(forKey: .group(groupID))
            tabDrag.panes.removeValue(forKey: groupID)
        }
        .overlay {
            if window.filesDropTarget == .group(groupID) {
                RoundedRectangle(cornerRadius: Theme.Radius.card)
                    .fill(chrome.accentFill.opacity(0.65))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(chrome.accent, lineWidth: 2))
                    .overlay { Text("Release to open files").font(Theme.Font.sectionTitle) }
                    .padding(4).allowsHitTesting(false)
            }
        }
        .environment(\.windowChrome, chrome)
    }

}

private struct FileEndpointTitle: View {
    @ObservedObject var workspace: FileWorkspace
    @ObservedObject var column: FileColumn

    var body: some View {
        Text(verbatim: column.title).font(.headline).lineLimit(1)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .familyContextMenu {
            [FamilyMenuItem(title: String(localized: "Open in Terminal"), enabled: !column.directory.isEmpty, action: {
                workspace.openTerminal([], in: column)
            })]
        }
        .background(FilePointerObserver { workspace.focus(column) })
        .accessibilityIdentifier(column.isRemote ? "files.remoteLocation" : "files.localLocation")
    }
}
