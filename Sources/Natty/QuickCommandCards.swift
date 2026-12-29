import AppKit
import SwiftUI

/// 渐变模式按衬色叠在主题底色上的结果计算语法对比度，绘制时只铺衬色。
struct QuickCommandCodePalette {
    let backgroundRGB: RGBColor
    let background: Color
    let plain: Color
    let command: Color
    let operatorColor: Color
    let flag: Color
    let flagValue: Color
    let stringOrVariable: Color
    let comment: Color

    init(chrome: WindowChrome, gradientFill: Color? = nil) {
        func rgb(_ color: Color) -> RGBColor {
            let resolved = NSColor(color).usingColorSpace(.sRGB)!
            return RGBColor(red: resolved.redComponent, green: resolved.greenComponent, blue: resolved.blueComponent)
        }
        let pane = rgb(chrome.background)
        let surface: RGBColor
        if let gradientFill {
            surface = pane.mixed(with: rgb(gradientFill), amount: NSColor(gradientFill).alphaComponent)
        } else {
            let sink = chrome.isDark ? RGBColor(red: 0.04, green: 0.05, blue: 0.08) : RGBColor(red: 0.88, green: 0.90, blue: 0.95)
            surface = pane.mixed(with: sink, amount: chrome.isDark ? 0.36 : 0.34)
        }
        let target = surface.relativeLuminance > 0.179
            ? RGBColor(red: 0, green: 0, blue: 0) : RGBColor(red: 1, green: 1, blue: 1)

        func readable(_ candidate: RGBColor, minimum: Double = 4.5) -> Color {
            RGBColor.ensureContrast(candidate, against: surface, toward: target, minimum: minimum).color
        }

        let ink = rgb(chrome.text)
        let accent = rgb(chrome.accent)
        let flagRaw = RGBColor(ghosttyHex: chrome.isDark ? "C7A4FF" : "6D28D9")!
        let valueRaw = RGBColor(ghosttyHex: chrome.isDark ? "6EE7B7" : "047857")!
        let stringRaw = RGBColor(ghosttyHex: chrome.isDark ? "FCD34D" : "B45309")!

        backgroundRGB = surface
        background = gradientFill ?? surface.color
        plain = readable(ink)
        command = readable(accent)
        operatorColor = readable(ink.mixed(with: surface, amount: 0.28))
        flag = readable(flagRaw)
        flagValue = readable(valueRaw)
        stringOrVariable = readable(stringRaw)
        comment = readable(ink.mixed(with: surface, amount: 0.36))
    }

    func color(for role: QuickCommandTokenRole) -> Color {
        switch role {
        case .plain: return plain
        case .command: return command
        case .operatorToken: return operatorColor
        case .flag: return flag
        case .flagValue: return flagValue
        case .stringOrVariable: return stringOrVariable
        case .comment: return comment
        }
    }

    static func attributedCommand(_ command: String, palette: QuickCommandCodePalette, fontSize: CGFloat = 13) -> AttributedString {
        let baseFont = Font.system(size: fontSize, design: .monospaced)
        guard command.utf8.count <= QuickCommandLexer.highlightByteLimit else {
            var plainText = AttributedString(command)
            plainText.font = baseFont
            plainText.foregroundColor = palette.plain
            return plainText
        }
        let lines = command.components(separatedBy: "\n")
        var result = AttributedString()
        for (lineIndex, line) in lines.enumerated() {
            if lineIndex > 0 {
                var newline = AttributedString("\n")
                newline.font = baseFont
                newline.foregroundColor = palette.plain
                result.append(newline)
            }
            for token in QuickCommandLexer.tokenizeLine(line) {
                var piece = AttributedString(token.text)
                if token.role == .command || token.role == .flagValue {
                    piece.font = Font.system(size: fontSize, weight: .medium, design: .monospaced)
                } else {
                    piece.font = baseFont
                }
                piece.foregroundColor = palette.color(for: token.role)
                result.append(piece)
            }
        }
        return result
    }
}

/// 命令列表同目录合并组头：同一路径只标一次，避免每行重复刷屏；支持点击折叠、悬停定向新建与多选整组勾选。
enum QuickCommandGroupSelectionState {
    case hidden
    case none
    case partial
    case all
}

struct QuickCommandDirectorySectionHeader: View {
    let kind: QuickCommandDirectoryGroupKind
    let isLocalCollection: Bool
    let count: Int
    var isCollapsed: Bool = false
    var selectionState: QuickCommandGroupSelectionState = .hidden
    var onToggle: (() -> Void)? = nil
    var onToggleSelection: (() -> Void)? = nil
    var onAdd: (() -> Void)? = nil
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.windowChrome) private var chrome
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            if selectionState != .hidden, let onToggleSelection {
                Button(action: onToggleSelection) {
                    Image(systemName: selectionSymbol)
                        .font(.system(size: 15))
                        .foregroundStyle(selectionState == .none ? chrome.secondary : chrome.accent)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(FamilyPlainButtonStyle())
                .help(selectionState == .all ? String(localized: "Deselect Group") : String(localized: "Select Group"))
            }
            if let onToggle {
                Button(action: onToggle) {
                    headerLabel
                }
                .buttonStyle(FamilyPlainButtonStyle())
            } else {
                headerLabel
            }
            if selectionState == .hidden, let onAdd {
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(chrome.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(FlatActionStyle(chrome: chrome))
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .help(String(format: String(localized: "New command in %@"), titleText))
                .accessibilityLabel(Text(String(format: String(localized: "New command in %@"), titleText)))
            }
            Text(verbatim: String(count))
                .font(Theme.Font.rowMeta)
                .monospacedDigit()
                .foregroundStyle(chrome.secondary)
                .frame(minWidth: 16, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 32)
        .background(RowHighlight(isSelected: false, fill: (onToggle != nil && isHovered) ? chrome.hoverFill : .clear))
        .onHover { isHovered = $0 }
    }

    private var selectionSymbol: String {
        switch selectionState {
        case .all: return "checkmark.square.fill"
        case .partial: return "minus.square.fill"
        case .none, .hidden: return "square"
        }
    }

    private var headerLabel: some View {
        HStack(spacing: 6) {
            if onToggle != nil {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(chrome.tertiary)
                    .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    .opacity(isHovered || isCollapsed ? 1 : 0.7)
                    .frame(width: 12)
                    .accessibilityHidden(true)
            }
            Image(systemName: symbolName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(chrome.secondary)
                .accessibilityHidden(true)
            Text(verbatim: titleText)
                .font(titleFont)
                .foregroundStyle(isDirectoryPath ? chrome.text : chrome.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(helpText)
            if showsSubfoldersBadge {
                Text("Includes Subfolders")
                    .font(Theme.Font.rowMeta)
                    .foregroundStyle(chrome.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(chrome.gradientControlFill(for: gradientStyle) ?? chrome.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var titleFont: Font {
        switch kind {
        case .directory: return .system(size: 13, weight: .medium, design: .monospaced)
        case .disabled: return .system(size: 13, weight: .semibold)
        case .hostWide, .common: return .system(size: 13, weight: .medium)
        }
    }

    private var isDirectoryPath: Bool {
        if case .directory = kind { return true }
        return false
    }

    private var showsSubfoldersBadge: Bool {
        if case .directory(_, let isSub) = kind { return isSub }
        return false
    }

    private var symbolName: String {
        switch kind {
        case .directory: return "folder"
        case .hostWide(let isLocal): return isLocal ? "desktopcomputer" : "terminal"
        case .common: return "globe"
        case .disabled: return "eye.slash"
        }
    }

    private var titleText: String {
        switch kind {
        case .directory(let path, _):
            return isLocalCollection ? LocalTerminal.displayPath(path) : path
        case .hostWide(let isLocal):
            return isLocal ? String(localized: "All Folders on This Mac") : String(localized: "All Folders on Host")
        case .common:
            return String(localized: "General")
        case .disabled:
            return String(localized: "Disabled")
        }
    }

    private var helpText: String {
        if case .directory(let path, _) = kind { return path }
        return titleText
    }
}

/// 代码块显示保存的原文，包含命令自身的变量和换行。
struct QuickCommandCodeBlock: View {
    let command: String
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @State private var isCopied = false

    var body: some View {
        let gradientFill = chrome.gradientControlFill(for: gradientStyle)
        let palette = QuickCommandCodePalette(chrome: chrome, gradientFill: gradientFill)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        HStack(alignment: .top, spacing: Theme.Space.m) {
            Text(QuickCommandCodePalette.attributedCommand(command, palette: palette, fontSize: 14))
                .lineSpacing(4)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("quickCommands.library.code")
                .padding(.vertical, Theme.Space.m)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)

            Button {
                CommandClipboard.copy(command)
                isCopied = true
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(Theme.Toolbar.iconFont)
                    Text(isCopied ? "Copied" : "Copy")
                        .font(.system(size: Theme.Toolbar.textSize, weight: .medium))
                }
                .foregroundStyle(isCopied ? chrome.accent : chrome.secondary)
                .frame(height: Theme.Control.compactHeight)
            }
            .buttonStyle(FlatActionStyle(chrome: chrome, inset: Theme.Space.s))
            .padding(.top, Theme.Space.s)
            .help(isCopied ? String(localized: "Copied") : String(localized: "Copy Command Text"))
            .accessibilityLabel(Text(isCopied ? "Copied" : "Copy Command Text"))
            .accessibilityIdentifier("quickCommands.library.copy")
        }
        .padding(.leading, Theme.Space.l)
        .padding(.trailing, Theme.Space.s)
        .background(palette.background, in: shape)
        .task(id: isCopied) {
            guard isCopied else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            isCopied = false
        }
    }
}

/// 仅当命令包含 `--flag` 长选项时展示圆角参数卡片网格，随编辑实时更新。
struct QuickCommandParametersGrid: View {
    let parameters: [QuickCommandFlagParameter]
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle

    private let columns = [
        GridItem(.adaptive(minimum: 170, maximum: 340), spacing: 10, alignment: .top)
    ]

    var body: some View {
        let gradientFill = chrome.gradientControlFill(for: gradientStyle)
        let palette = QuickCommandCodePalette(chrome: chrome, gradientFill: gradientFill)
        let cardShape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("Parameters")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(chrome.secondary)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(parameters) { parameter in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: parameter.flag)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.flag)
                            .lineLimit(1)
                        Text(verbatim: parameter.isFlagOnly ? String(localized: "Enabled") : parameter.value)
                            .font(parameter.isFlagOnly
                                  ? .system(size: 12.5)
                                  : .system(size: 12.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(parameter.isFlagOnly ? chrome.secondary : chrome.text)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.background, in: cardShape)
                }
            }
        }
    }
}

extension QuickCommand {
    var singleLinePreview: String {
        command.replacingOccurrences(of: "\n", with: " ↵ ")
    }
}
