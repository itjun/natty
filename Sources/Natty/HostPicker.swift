import AppKit
import SwiftUI

/// ⌘P 和 ⌘O 共用同一个原生搜索框，只有主机分类允许多选。
struct HostPicker: View {
    @Environment(\.windowChrome) private var chrome
    @Environment(\.controlActiveState) private var controlActiveState
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    var onHeightChange: (CGFloat) -> Void = { _ in }
    @State private var catalog = SearchCatalog()
    @State private var scope: SearchScope = .host
    @State private var input = ""
    @State private var results: [SearchEntry] = []
    @State private var selection: SearchTarget?
    @State private var hovered: SearchTarget?
    @State private var checked = Set<SearchTarget>()
    @State private var focusRequest = 0
    @State private var isSubmitting = false

    private var query: SearchQuery { SearchQuery(input, scope: scope) }
    private var isFiles: Bool { window.hostPickerPurpose == .files }
    private var isHostScope: Bool { query.scope == .host }
    private var isActive: Bool { controlActiveState != .inactive }
    private var height: CGFloat {
        let rows = results.isEmpty ? 2 : min(SheetLayout.searchVisibleRows, results.count)
        let bottom: CGFloat = checked.count > 1 ? SheetLayout.searchBatchHeight : SheetLayout.searchBottomInset
        return SheetLayout.searchFieldHeight + SheetLayout.searchCategoryHeight + CGFloat(rows) * SheetLayout.pickerRowHeight + bottom
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            categories
            if results.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            ForEach(results) { entry in
                                resultRow(entry).id(entry.id)
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                    .onChange(of: selection) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                    .onChange(of: input) { _, _ in
                        if let id = results.first?.id { proxy.scrollTo(id, anchor: .top) }
                    }
                }
            }
            if checked.count > 1 { multiSelectBar }
            else { Color.clear.frame(height: SheetLayout.searchBottomInset) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .buttonStyle(FamilyPlainButtonStyle())
        .background {
            Button("") { submit(isReturning: true) }
                .keyboardShortcut(.return, modifiers: .command)
                .labelsHidden().frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
        .onChange(of: window.searchRequest, initial: true) { _, request in
            scope = request.scope
            input = ""
            catalog = SearchCatalog.load(model: model, window: window)
            refresh()
            focusRequest += 1
        }
        .onChange(of: model.hosts) { _, _ in
            catalog = SearchCatalog.load(model: model, window: window)
            refresh()
        }
        .onChange(of: checked.count > 1) { _, _ in onHeightChange(height) }
    }

    private var placeholder: String {
        switch query.scope {
        case .all: String(localized: "Search terminals, hosts, commands, folders and workspaces")
        case .terminal: String(localized: "Search open terminals")
        case .host: isFiles ? String(localized: "Search server to browse files…") : String(localized: "Search host, group, user, IP or port")
        case .command: String(localized: "Search commands")
        case .folder: String(localized: "Search folders")
        case .workspace: String(localized: "Search workspaces")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").font(.system(size: 19)).foregroundStyle(chrome.accent)
            NativeSearchField(
                text: Binding(get: { input }, set: { input = $0; refresh() }),
                placeholder: placeholder, identifier: "hosts.search",
                onMoveSelection: moveHighlight, textColor: NSColor(chrome.text),
                showsNativeChrome: false, font: .systemFont(ofSize: 19),
                onCommand: handleSearchCommand, focusRequest: focusRequest
            )
            .frame(maxWidth: .infinity)
            if !input.isEmpty {
                Button {
                    scope = query.scope
                    input = ""
                    refresh()
                    focusRequest += 1
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14))
                }
                .accessibilityLabel(Text("Clear search"))
                .foregroundStyle(chrome.tertiary)
            }
            Button { window.hostPickerPresented = false } label: {
                Text(verbatim: "esc").font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(chrome.hoverFill, in: RoundedRectangle(cornerRadius: 5))
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(Text("Close"))
            .foregroundStyle(chrome.secondary)
        }
        .padding(.leading, 22).padding(.trailing, 16)
        .frame(height: SheetLayout.searchFieldHeight)
    }

    private var categories: some View {
        HStack(spacing: 2) {
            ForEach(SearchScope.allCases, id: \.self) { category in
                let isSelected = category == query.scope
                Button { choose(category) } label: {
                    Text(verbatim: category.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? chrome.accent : chrome.secondary)
                        .padding(.horizontal, 13).frame(height: 28)
                        .background(isSelected ? chrome.auxiliarySelection(isActive: isActive) : .clear,
                                    in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }
                .help(category.title + "  " + category.rawValue)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Spacer(minLength: 4)
            Text(verbatim: String(format: String(localized: "%lld Results"), results.count))
                .font(.system(size: 12)).foregroundStyle(chrome.secondary)
        }
        .lineLimit(1).padding(.leading, 16).padding(.trailing, 21).frame(height: SheetLayout.searchCategoryHeight, alignment: .top)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            if isHostScope && model.configFailed {
                Text("Could not read SSH config.")
                Text("Check SSH Config Access").font(Theme.Font.rowMeta)
            } else if isHostScope && !catalog.entries.contains(where: { $0.host != nil }) {
                Text("SSH config has no hosts to connect to.")
            } else {
                Text("No Results")
                if query.scope != .all {
                    Button("Search All") { choose(.all) }.foregroundStyle(chrome.accent)
                } else if !input.isEmpty {
                    Button("Clear search") { input = ""; refresh(); focusRequest += 1 }.foregroundStyle(chrome.accent)
                }
            }
        }
        .foregroundStyle(chrome.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func iconColor(for category: SearchScope, on fill: Color) -> Color {
        let ansi = chrome.terminalANSI ?? AppTheme.colors(isDark: chrome.isDark).ansi
        func ink(_ index: Int) -> RGBColor { RGBColor(ghosttyHex: ansi[index])! }
        let color: RGBColor
        switch category {
        case .all: return chrome.accent
        case .terminal: color = ink(4)
        case .host: color = ink(6)
        case .command: color = ink(5)
        case .folder: color = ink(3)
        // 有些主题的普通和高亮洋红相同，混入主题红以区分命令和工作区。
        case .workspace: color = ink(13).mixed(with: ink(1), amount: 0.5)
        }
        guard let base = NSColor(chrome.background).usingColorSpace(.sRGB),
              let overlay = NSColor(fill).usingColorSpace(.sRGB) else { return color.color }
        let surface = RGBColor(red: base.redComponent, green: base.greenComponent, blue: base.blueComponent)
            .mixed(with: RGBColor(red: overlay.redComponent, green: overlay.greenComponent, blue: overlay.blueComponent),
                   amount: overlay.alphaComponent)
        let target = surface.relativeLuminance > 0.179
            ? RGBColor(red: 0, green: 0, blue: 0) : RGBColor(red: 1, green: 1, blue: 1)
        return RGBColor.ensureContrast(color, against: surface, toward: target, minimum: 3).color
    }

    private func resultRow(_ entry: SearchEntry) -> some View {
        let isHighlighted = selection == entry.id
        let isChecked = checked.contains(entry.id)
        let colors = isChecked ? chrome.categoryRowChrome(isSelected: true, isActive: isActive)
            : chrome.sessionRowChrome(isSelected: isHighlighted, isActive: isActive)
        let fill = isChecked ? chrome.categorySelection(isActive: isActive)
            : isHighlighted ? chrome.sessionSelection(isActive: isActive)
            : hovered == entry.id ? chrome.hoverFill : Color.clear
        let tint = iconColor(for: entry.id.scope, on: fill)
        return HStack(spacing: 11) {
            if isHostScope {
                Button { toggle(entry.id) } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 16)).foregroundStyle(isChecked ? chrome.accent : chrome.tertiary)
                        .frame(width: 22, height: 34).contentShape(Rectangle())
                }
                .accessibilityLabel(Text(verbatim: entry.title))
                .accessibilityAddTraits(isChecked ? .isSelected : [])
            }
            HStack(spacing: 12) {
                if let tab = entry.terminal {
                    TerminalProgramIcon(tab: tab, tint: tint)
                } else {
                    Image(systemName: entry.id.scope.symbol)
                        .font(.system(size: 16)).foregroundStyle(tint).frame(width: 19)
                }
                VStack(alignment: .leading, spacing: 1) {
                    highlight(entry.title, accent: colors.accent, isAlias: entry.host != nil)
                        .font(.system(size: 14, weight: isHighlighted ? .semibold : .medium))
                        .foregroundStyle(colors.text)
                    highlight(entry.subtitle, accent: colors.accent)
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(colors.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    if entry.isOpen { Circle().fill(chrome.success).frame(width: 6, height: 6) }
                    if !entry.detail.isEmpty { Text(verbatim: String(entry.detail.prefix(24))) }
                    if !isHostScope || entry.detail.isEmpty {
                        if !entry.detail.isEmpty { Divider().frame(height: 12) }
                        Text(verbatim: entry.host == nil ? entry.id.scope.title : isHostScope ? "SSH" : String(localized: "SSH Host"))
                    }
                }
                .font(.system(size: 12)).foregroundStyle(colors.secondary).layoutPriority(1)
            }
            .frame(maxHeight: .infinity).contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier(entry.host.map { "hosts.row." + $0.alias } ?? "search.row." + entry.title)
            .accessibilityLabel(Text(verbatim: entry.title))
            .accessibilityValue(Text(verbatim: entry.subtitle + " " + entry.detail))
            .accessibilityAddTraits(isHighlighted ? [.isButton, .isSelected] : [.isButton])
            .accessibilityAction { perform([entry.id]) }
            .onTapGesture(count: 2) {
                perform([entry.id], isReturning: NSEvent.modifierFlags.contains(.command))
            }
            .onTapGesture {
                if isHostScope && NSEvent.modifierFlags.contains(.command) { toggle(entry.id) }
                else { checked.removeAll(); selection = entry.id; focusRequest += 1 }
            }
            if checked.count < 2 && (checked.first ?? selection) == entry.id {
                rowActions(entry).font(.system(size: 12, weight: .medium)).fixedSize()
            }
        }
        .lineLimit(1).padding(.horizontal, 14).frame(height: SheetLayout.pickerRowHeight)
        .background(fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clickableCursor()
        .onHover { inside in
            if inside { hovered = entry.id }
            else if hovered == entry.id { hovered = nil }
        }
    }

    @ViewBuilder private func rowActions(_ entry: SearchEntry) -> some View {
        if entry.host != nil && !isFiles {
            Divider().frame(height: 14)
            if entry.isOpen {
                Button("Switch Back") { perform([entry.id], isReturning: true) }
                    .help(String(localized: "Return to Terminal") + "  ⌘↵")
                    .foregroundStyle(chrome.accent)
            }
            Button("Search.New") { perform([entry.id]) }
                .help(String(localized: "New Connection") + "  ↵")
                .foregroundStyle(chrome.text)
        } else {
            Button { perform([entry.id]) } label: {
                Image(systemName: "return").frame(width: 18, height: 28).foregroundStyle(chrome.secondary)
            }
            .accessibilityLabel(Text("Search.Open"))
        }
    }

    private var multiSelectBar: some View {
        HStack(spacing: 12) {
            Text(verbatim: String(format: String(localized: "Search.SelectedHosts"), checked.count))
                .font(Theme.Font.rowMeta).foregroundStyle(chrome.secondary)
            Button("Clear") { checked.removeAll(); focusRequest += 1 }.foregroundStyle(chrome.accent)
            Spacer()
            Button(isFiles ? String(format: String(localized: "Open %lld as Tabs"), checked.count) : String(localized: "Search.NewWorkspace")) {
                submit()
            }
            .accessibilityIdentifier("hosts.connect")
            .buttonStyle(FamilyButtonStyle(kind: .primary))
        }
        .padding(.horizontal, 18).frame(height: SheetLayout.searchBatchHeight)
    }

    private func refresh() {
        checked.removeAll()
        results = catalog.results(for: query)
        selection = results.first?.id
        onHeightChange(height)
    }

    private func choose(_ category: SearchScope) {
        let parsed = query
        if parsed.hasPrefix { input = parsed.text.hasPrefix("/") ? String(parsed.text.dropFirst()) : parsed.text }
        scope = category
        refresh()
        focusRequest += 1
    }

    private func toggle(_ id: SearchTarget) {
        if !checked.insert(id).inserted { checked.remove(id) }
        selection = id
        focusRequest += 1
    }

    private func moveHighlight(_ delta: Int) {
        guard !results.isEmpty else { return }
        let current = results.firstIndex { $0.id == selection } ?? 0
        selection = results[(current + delta + results.count) % results.count].id
    }

    private func handleSearchCommand(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.isARepeat != true { submit(isReturning: NSEvent.modifierFlags.contains(.command)) }
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            let scopes = SearchScope.allCases
            let index = scopes.firstIndex(of: query.scope) ?? 0
            let shift = selector == #selector(NSResponder.insertTab(_:)) ? 1 : -1
            choose(scopes[(index + shift + scopes.count) % scopes.count])
        case #selector(NSResponder.cancelOperation(_:)):
            window.hostPickerPresented = false
        default:
            return false
        }
        return true
    }

    private func submit(isReturning: Bool = false) {
        let targets = checked.isEmpty ? [selection].compactMap { $0 } : results.map(\.id).filter(checked.contains)
        perform(targets, isReturning: isReturning)
    }

    private func perform(_ targets: [SearchTarget], isReturning: Bool = false) {
        guard window.hostPickerPresented, !isSubmitting, !targets.isEmpty else { return }
        isSubmitting = true
        if isReturning, targets.count == 1, case .host(let alias) = targets[0], !isFiles,
           let tab = model.existingTerminal(for: alias, in: window) {
            window.pendingSearchTargets = [.terminal(tab.id)]
        } else {
            window.pendingSearchTargets = targets
        }
        window.hostPickerPresented = false
    }

    private func highlight(_ value: String, accent: Color, isAlias: Bool = false) -> Text {
        let words = query.words
        guard !words.isEmpty else { return Text(verbatim: value) }
        var label = AttributedString(value)
        for word in words {
            // 别名中不连续的命中也逐字标出，例如 dbn 匹配 debian。
            if isAlias && !value.localizedCaseInsensitiveContains(word) && HostSearch.isSubsequence(word, of: value.lowercased()) {
                var cursor = label.startIndex
                for letter in word {
                    guard let range = label[cursor...].range(of: String(letter), options: .caseInsensitive) else { break }
                    label[range].foregroundColor = accent
                    label[range].inlinePresentationIntent = .stronglyEmphasized
                    cursor = range.upperBound
                }
                continue
            }
            var searchStart = label.startIndex
            while searchStart < label.endIndex,
                  let range = label[searchStart...].range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                label[range].foregroundColor = accent
                label[range].inlinePresentationIntent = .stronglyEmphasized
                searchStart = range.upperBound
            }
        }
        return Text(label)
    }
}
