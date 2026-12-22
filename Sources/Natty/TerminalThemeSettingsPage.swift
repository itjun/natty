import SwiftUI

/// 所有终端共用浅深色主题；缩略图不创建 Ghostty surface。
struct TerminalThemeSettingsPage: View {
    let gradientStyle: WorkspaceGradient
    @Environment(\.windowChrome) private var chrome
    @ObservedObject private var preferences = TerminalThemePreferences.shared
    @ObservedObject private var appearance = AppearanceDriver.shared
    @State private var search = ""
    @State private var isSearchFocused = false

    private var themes: [TerminalThemeDescriptor] {
        TerminalThemeCatalog.shared.filtered(search: search, isDark: appearance.interfaceIsDark)
    }

    var body: some View {
        GeometryReader { geometry in
            let count = SettingsLayout.themeColumnCount(width: geometry.size.width)
            let searchFill = chrome.gradientControlFill(for: gradientStyle, isFocused: isSearchFocused)
                ?? (isSearchFocused ? chrome.sidebarBackground : chrome.elevated)
            VStack(spacing: Theme.Space.l) {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    HStack(alignment: .top, spacing: Theme.Space.xl) {
                        themeSummary(isDark: false)
                        themeSummary(isDark: true)
                    }
                    Text("Only matching themes are shown. Each appearance remembers its own theme.")
                        .font(Theme.Font.rowMeta).foregroundStyle(chrome.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isSearchFocused ? chrome.accent : chrome.secondary)
                        .accessibilityHidden(true)
                    NativeSearchField(text: $search, placeholder: String(localized: "Search Ghostty Themes"),
                                      identifier: "themes.search", textColor: NSColor(chrome.text),
                                      backgroundColor: .clear, showsNativeChrome: false,
                                      onFocusChange: { isSearchFocused = $0 })
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(chrome.secondary)
                        }
                        .buttonStyle(FamilyPlainButtonStyle())
                        .accessibilityLabel(Text("Clear Search"))
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: SettingsLayout.shortcutSearchHeight)
                .background(searchFill, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .inputFocusRing(isSearchFocused)
                if let issue = preferences.error ?? TerminalThemeCatalog.shared.issue {
                    Text(verbatim: issue)
                        .foregroundStyle(chrome.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("themes.error")
                }
                if themes.isEmpty {
                    VStack(spacing: Theme.Space.m) {
                        Text("No matching themes")
                            .foregroundStyle(chrome.secondary)
                        Button("Clear Search") { search = "" }
                            .buttonStyle(FamilyButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, Theme.Space.xl * 2)
                } else {
                    let selected = TerminalThemePreferences.selected(isDark: appearance.interfaceIsDark)
                    TerminalPreviewGrid(items: themes, columns: count) { theme, isFocused in
                        TerminalPreviewCard(title: theme.displayName, colors: theme.palette, gradientStyle: gradientStyle,
                                            isSelected: selected.id == theme.id, isFocused: isFocused) {
                            preferences.select(theme.id)
                        }
                        .accessibilityIdentifier("themes.card.\(theme.id)")
                    }
                    .id(search)
                    .id(appearance.interfaceIsDark)
                }
            }
            .padding(Theme.Space.xl)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("themes.catalog")
    }

    private func themeSummary(isDark: Bool) -> some View {
        let theme = TerminalThemePreferences.selected(isDark: isDark)
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                Text(isDark ? "Theme for Dark Appearance" : "Theme for Light Appearance")
                    .foregroundStyle(chrome.secondary)
                if appearance.interfaceIsDark == isDark {
                    Text("In Use").foregroundStyle(chrome.accent)
                }
            }
            .font(Theme.Font.rowMeta)
            Text(verbatim: theme.displayName)
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(chrome.text)
                .lineLimit(2).help(theme.displayName)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("themes.summary.\(isDark ? "dark" : "light")")
    }
}

/// 同一主题下并排比较风格，沿用主题选择的键盘操作和选中标记。
struct TerminalGradientSettingsPage: View {
    @Binding var style: WorkspaceGradient
    @ObservedObject private var appearance = AppearanceDriver.shared
    @Environment(\.windowChrome) private var chrome

    var body: some View {
        let theme = TerminalThemePreferences.selected(isDark: appearance.interfaceIsDark)
        GeometryReader { geometry in
            let count = SettingsLayout.themeColumnCount(width: geometry.size.width)
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                HStack(spacing: Theme.Space.s) {
                    Text("Theme").foregroundStyle(chrome.secondary)
                    Text(verbatim: theme.displayName)
                        .font(Theme.Font.sectionTitle)
                        .foregroundStyle(chrome.text)
                        .lineLimit(1)
                        .help(theme.displayName)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("gradients.theme")
                TerminalPreviewGrid(items: WorkspaceGradient.allCases, columns: count) { candidate, isFocused in
                    TerminalPreviewCard(title: candidate.title, colors: theme.palette, gradientStyle: candidate,
                                        isSelected: style == candidate, isFocused: isFocused,
                                        isGradientPreview: true) {
                        style = candidate
                    }
                    .accessibilityIdentifier("gradients.card.\(candidate.id)")
                }
            }
            .padding(Theme.Space.xl)
        }
    }
}

private struct TerminalPreviewGrid<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let columns: Int
    @ViewBuilder let card: (Item, Bool) -> Card
    @FocusState private var focusedID: Item.ID?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                let column = GridItem(.flexible(maximum: SettingsLayout.themeMaximumWidth), spacing: SettingsLayout.themeGridSpacing)
                LazyVGrid(columns: Array(repeating: column, count: columns), alignment: .leading, spacing: Theme.Space.xl) {
                    ForEach(items) { item in
                        card(item, focusedID == item.id)
                            .focused($focusedID, equals: item.id)
                            .id(item.id)
                    }
                }
                .padding(SettingsLayout.themeGridFocusInset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
            .onMoveCommand { direction in
                guard let current = focusedID, let index = items.firstIndex(where: { $0.id == current }) else { return }
                let offset: Int
                switch direction {
                case .left: offset = -1
                case .right: offset = 1
                case .up: offset = -columns
                case .down: offset = columns
                default: return
                }
                let next = min(max(index + offset, 0), items.count - 1)
                focusedID = items[next].id
                proxy.scrollTo(items[next].id)
            }
        }
    }
}

private struct TerminalPreviewCard: View {
    let title: String
    let colors: TerminalThemeColors
    let gradientStyle: WorkspaceGradient
    let isSelected: Bool
    let isFocused: Bool
    var isGradientPreview = false
    let action: () -> Void
    @Environment(\.windowChrome) private var chrome

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                TerminalThemePreview(colors: colors, gradientStyle: gradientStyle, isGradientPreview: isGradientPreview)
                HStack(spacing: Theme.Space.s) {
                    Text(verbatim: title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1).truncationMode(.tail)
                    if isSelected {
                        Label("In Use", systemImage: "checkmark")
                            .font(Theme.Font.rowMeta)
                            .foregroundStyle(chrome.accent)
                            .fixedSize()
                    }
                }
                .foregroundStyle(chrome.text)
                .frame(height: 20, alignment: .leading)
                .background(isFocused ? chrome.hoverFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.tag))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyPlainButtonStyle())
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(keys: [.space, .return]) { _ in
            action()
            return .handled
        }
        .help(title)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(isSelected ? Text("In Use") : Text(verbatim: ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct TerminalThemePreview: View {
    static let sidebarWidth: CGFloat = 38
    private static let sampleFontSize = CGFloat(TerminalDefaults.defaultFontSize)
    let colors: TerminalThemeColors
    let gradientStyle: WorkspaceGradient
    var isGradientPreview = false

    private func color(_ hex: String) -> Color { RGBColor(ghosttyHex: hex)!.color }
    private func ansi(_ index: Int) -> Color { color(colors.ansi[index]) }

    var body: some View {
        let chrome = colors.workspaceChrome
        HStack(spacing: 0) {
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(chrome.primarySelectionFill).frame(height: 12)
                RoundedRectangle(cornerRadius: 3).fill(chrome.secondarySelectionFill).frame(height: 8)
                if !isGradientPreview { Spacer(minLength: 0) }
            }
            .padding(.horizontal, 5)
            .padding(.top, isGradientPreview ? 0 : Theme.Space.m)
            .frame(width: TerminalThemePreview.sidebarWidth)
            .frame(maxHeight: .infinity)
            .background(gradientStyle == .solid ? chrome.sidebarBackground : Color.clear)
            sample
                .padding(.vertical, Theme.Space.s)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isGradientPreview ? .leading : .topLeading)
        }
        .background {
            chrome.readingBackground
            WorkspaceGradientLayer(colors: colors, style: gradientStyle)
        }
        .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.cardRadius))
        .overlay {
            if isGradientPreview {
                RoundedRectangle(cornerRadius: SettingsLayout.cardRadius).strokeBorder(chrome.hairline, lineWidth: 1)
            }
        }
        .aspectRatio(isGradientPreview ? 16.0 / 9 : SettingsLayout.themePreviewAspectRatio, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private var sample: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 0) {
                line(.ansi("~/project ", 4), .ansi("(main) ", 2), .text(" $ ls"))
                line(.ansi("src/  ", 4), .text("README.md  "), .ansi("run.sh", 2))
            }
            if !isGradientPreview {
                line(.ansi("12  ", 7), .ansi("def ", 5), .ansi("greet", 4), .selection("(name: str):"))
                VStack(alignment: .leading, spacing: 0) {
                    line(.ansi("CPU", 6), .text("["), .ansi("|||||", 2), .text("    12.5%]"))
                    line(.ansi("  PID  CPU%  Command", 0), fill: ansi(2))
                    line(.ansi("  421   2.1  python", 0), fill: ansi(6))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: Self.sampleFontSize, design: .monospaced))
        .foregroundStyle(color(colors.foreground))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private enum SampleSpan {
        case text(String)
        case ansi(String, Int)
        case selection(String)

        var content: String {
            switch self {
            case .text(let text), .ansi(let text, _), .selection(let text): return text
            }
        }
    }

    private func line(_ spans: SampleSpan..., fill: Color? = nil) -> some View {
        let selectionBackground = color(colors.selection)
        let selectionForeground = color(colors.selectionText)
        let text = spans.reduce(into: AttributedString()) { line, span in
            var fragment = AttributedString(span.content)
            switch span {
            case .text:
                break
            case .ansi(_, let colorIndex):
                fragment.foregroundColor = ansi(colorIndex)
            case .selection:
                fragment.backgroundColor = selectionBackground
                fragment.foregroundColor = selectionForeground
            }
            line.append(fragment)
        }
        return Text(text)
            .padding(.horizontal, Theme.Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Self.sampleFontSize + 4)
            .background(fill ?? Color.clear)
    }
}
