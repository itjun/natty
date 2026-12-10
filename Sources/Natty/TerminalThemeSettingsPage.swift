import SwiftUI

/// 所有终端共用浅深色主题；缩略图不创建 Ghostty surface。
struct TerminalThemeSettingsPage: View {
    @Environment(\.windowChrome) private var chrome
    @ObservedObject private var preferences = TerminalThemePreferences.shared
    @ObservedObject private var appearance = AppearanceDriver.shared
    @State private var search = ""
    @FocusState private var focusedTheme: String?

    private var themes: [TerminalThemeDescriptor] {
        TerminalThemeCatalog.shared.filtered(search: search, isDark: appearance.interfaceIsDark)
    }

    var body: some View {
        GeometryReader { geometry in
            let count = SettingsLayout.themeColumnCount(width: geometry.size.width)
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
                NativeSearchField(text: $search, placeholder: String(localized: "Search Ghostty Themes"),
                                  identifier: "themes.search", textColor: NSColor(chrome.text),
                                  backgroundColor: NSColor(chrome.elevated))
                    .frame(height: SettingsLayout.shortcutSearchHeight)
                if let issue = preferences.error ?? TerminalThemeCatalog.shared.issue {
                    Text(verbatim: issue)
                        .foregroundStyle(chrome.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("themes.error")
                }
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        if themes.isEmpty {
                            VStack(spacing: Theme.Space.m) {
                                Text("No matching themes")
                                    .foregroundStyle(chrome.secondary)
                                Button("Clear Search") { search = "" }
                                    .buttonStyle(FamilyButtonStyle())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, Theme.Space.xl * 2)
                        } else {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(maximum: SettingsLayout.themeMaximumWidth),
                                                                        spacing: SettingsLayout.themeGridSpacing), count: count),
                                      alignment: .leading, spacing: Theme.Space.xl) {
                                ForEach(themes) { theme in
                                    themeCard(theme)
                                        .id(theme.id)
                                }
                            }
                            .padding(SettingsLayout.themeGridFocusInset)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .scrollIndicators(.never)
                    .onMoveCommand { direction in
                        guard let current = focusedTheme, let index = themes.firstIndex(where: { $0.id == current }) else { return }
                        let offset: Int
                        switch direction {
                        case .left: offset = -1
                        case .right: offset = 1
                        case .up: offset = -count
                        case .down: offset = count
                        default: return
                        }
                        let next = min(max(index + offset, 0), themes.count - 1)
                        focusedTheme = themes[next].id
                        proxy.scrollTo(themes[next].id)
                    }
                    .onChange(of: search) { _, _ in
                        focusedTheme = nil
                        if let first = themes.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                    .onChange(of: appearance.interfaceIsDark) { _, _ in
                        focusedTheme = nil
                        if let first = themes.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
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

    private func themeCard(_ theme: TerminalThemeDescriptor) -> some View {
        let selected = TerminalThemePreferences.selected(isDark: appearance.interfaceIsDark).id == theme.id
        let colors = theme.palette
        return Button {
            preferences.select(theme.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                TerminalThemePreview(colors: colors)
                    .overlay {
                        RoundedRectangle(cornerRadius: SettingsLayout.cardRadius)
                            .strokeBorder(focusedTheme == theme.id ? chrome.lineStrong : .clear, lineWidth: 1)
                            .padding(-SettingsLayout.themeGridFocusInset).allowsHitTesting(false)
                    }
                HStack(spacing: Theme.Space.s) {
                    Text(verbatim: theme.displayName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1).truncationMode(.tail)
                    if selected {
                        Label("In Use", systemImage: "checkmark")
                            .font(Theme.Font.rowMeta)
                            .foregroundStyle(chrome.accent)
                            .fixedSize()
                    }
                }
                .foregroundStyle(chrome.text)
                .frame(height: 20, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FamilyPlainButtonStyle())
        .focusable()
        .focusEffectDisabled()
        .focused($focusedTheme, equals: theme.id)
        .onKeyPress(keys: [.space, .return]) { _ in
            preferences.select(theme.id)
            return .handled
        }
        .help(theme.displayName)
        .accessibilityLabel(Text(verbatim: theme.displayName))
        .accessibilityValue(selected ? Text("In Use") : Text(verbatim: ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("themes.card.\(theme.id)")
    }
}

struct TerminalThemePreview: View {
    private static let sampleFontSize = CGFloat(TerminalDefaults.defaultFontSize)
    let colors: TerminalThemeColors

    private func color(_ hex: String) -> Color { RGBColor(ghosttyHex: hex)!.color }
    private func ansi(_ index: Int) -> Color { color(colors.ansi[index]) }

    var body: some View {
        sample
            .padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(color(colors.background))
            .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.cardRadius))
            .overlay {
                RoundedRectangle(cornerRadius: SettingsLayout.cardRadius)
                    .strokeBorder((colors.isDark ? Color.white : Color.black).opacity(colors.isDark ? 0.08 : 0.12),
                                  lineWidth: 1)
            }
            .aspectRatio(SettingsLayout.themePreviewAspectRatio, contentMode: .fit)
            .accessibilityHidden(true)
    }

    private var sample: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 0) {
                line(.ansi("~/project ", 4), .ansi("(main) ", 2), .text(" $ ls"))
                line(.ansi("src/  ", 4), .text("README.md  "), .ansi("run.sh", 2))
            }
            line(.ansi("12  ", 7), .ansi("def ", 5), .ansi("greet", 4), .selection("(name: str):"))
            VStack(alignment: .leading, spacing: 0) {
                line(.ansi("CPU", 6), .text("["), .ansi("|||||", 2), .text("    12.5%]"))
                line(.ansi("  PID  CPU%  Command", 0), fill: ansi(2))
                line(.ansi("  421   2.1  python", 0), fill: ansi(6))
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
            .padding(.horizontal, Theme.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Self.sampleFontSize + 4)
            .background(fill ?? Color.clear)
    }
}
