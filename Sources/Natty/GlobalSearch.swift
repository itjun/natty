import Foundation

enum SearchScope: String, CaseIterable {
    case all = "", terminal = ":", host = "@", command = ">", folder = "/", workspace = "#"

    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .terminal: String(localized: "Terminal")
        case .host: String(localized: "Host")
        case .command: String(localized: "Command")
        case .folder: String(localized: "Search.Category.Folder")
        case .workspace: String(localized: "Workspace")
        }
    }

    var symbol: String {
        switch self {
        case .all: "magnifyingglass"
        case .terminal: "terminal"
        case .host: "server.rack"
        case .command: "command"
        case .folder: "folder"
        case .workspace: "rectangle.split.2x1"
        }
    }
}

struct SearchRequest: Equatable {
    let id = UUID()
    let scope: SearchScope
}

/// 窗口内的最近记录只存目标，不复制命令正文，也不写入会话存档。
enum SearchTarget: Hashable {
    case terminal(UUID)
    case host(String)
    case command(UUID)
    case folder(host: String?, path: String)
    case workspace(UUID)

    var scope: SearchScope {
        switch self {
        case .terminal: .terminal
        case .host: .host
        case .command: .command
        case .folder: .folder
        case .workspace: .workspace
        }
    }
}

struct SearchQuery {
    let scope: SearchScope
    let text: String
    let words: [String]
    let hasPrefix: Bool

    init(_ input: String, scope: SearchScope) {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = text.first.flatMap { SearchScope(rawValue: String($0)) }
        self.scope = prefix ?? scope
        hasPrefix = prefix != nil
        if let prefix, prefix != .folder || !text.dropFirst().contains("/") {
            text = text.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        self.text = text
        words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

struct SearchEntry: Identifiable {
    let id: SearchTarget
    let title: String
    let subtitle: String
    var detail = ""
    var isOpen = false
    var host: SSHHost?
    var terminal: TerminalTab?
    var keywords = ""

    func score(_ words: [String]) -> Int? {
        let name = title.lowercased()
        var total = 0
        for word in words {
            if let host {
                guard let score = HostSearch.score(host, needle: word) else { return nil }
                total += score
            } else if name.hasPrefix(word) {
                total += 400
            } else if title.localizedCaseInsensitiveContains(word) {
                total += 300
            } else if [subtitle, detail, keywords].contains(where: { $0.localizedCaseInsensitiveContains(word) }) {
                total += 200
            } else {
                return nil
            }
        }
        return total
    }
}

/// 只在打开面板时收集当前窗口的数据。输入时不访问文件系统或 SSH。
struct SearchCatalog {
    var entries: [SearchEntry] = []
    var recent: [SearchEntry] = []

    /// 首屏保留最近四项，再让其他类型各出现一次。后续仍可滚动浏览全部结果。
    private var overview: [SearchEntry] {
        let ordered = recent + entries
        var top = Array(recent.prefix(4))
        var scopes = Set(top.map { $0.id.scope })
        for entry in ordered where scopes.insert(entry.id.scope).inserted {
            top.append(entry)
        }
        var seen = Set(top.map(\.id))
        return top + ordered.filter { seen.insert($0.id).inserted }
    }

    func results(for query: SearchQuery) -> [SearchEntry] {
        if query.scope == .all && query.words.isEmpty { return overview }
        let candidates = entries.filter { query.scope == .all || $0.id.scope == query.scope }
        guard !query.words.isEmpty else { return candidates }
        var scored: [(entry: SearchEntry, score: Int)] = []
        for entry in candidates {
            if let score = entry.score(query.words) { scored.append((entry, score)) }
        }
        // 已有终端始终排在新连接前，其余按匹配程度稳定排序。
        return scored.sorted { lhs, rhs in
            let isTerminal = lhs.entry.id.scope == .terminal
            if isTerminal != (rhs.entry.id.scope == .terminal) { return isTerminal }
            return lhs.score > rhs.score
        }.map(\.entry)
    }

    @MainActor
    static func load(model: AppModel, window: WindowState) -> Self {
        var catalog = Self()
        let rows = model.panelRows(in: window)
        let tabs = Dictionary(uniqueKeysWithValues: model.tabs.map { ($0.id, $0) })
        var titles: [UUID: String] = [:]
        for row in rows {
            for id in row.leafIDs { titles[id] = window.panelTitles[row.id] }
        }
        let orderedIDs = rows.flatMap(\.leafIDs)
        let owned = Set(orderedIDs)
        var seen = Set<UUID>()
        let terminals = (window.terminalMRU + orderedIDs).compactMap { id -> TerminalTab? in
            guard owned.contains(id), seen.insert(id).inserted, let tab = tabs[id],
                  tab.hasTerminal, !tab.exited else { return nil }
            return tab
        }
        let local = String(localized: "This Mac")
        var counts: [String: Int] = [:]
        var order: [String: Int] = [:]
        for tab in terminals {
            if let alias = tab.alias {
                counts[alias, default: 0] += 1
                if order[alias] == nil { order[alias] = order.count }
            }
            let path = model.sessionSubtitle(tab)
            let name = titles[tab.id] ?? tab.alias ?? (path as NSString).lastPathComponent
            let subtitle = titles[tab.id] != nil && !tab.isLocal ? [tab.alias, path].compactMap { $0 }.joined(separator: "   ") : path
            catalog.entries.append(SearchEntry(id: .terminal(tab.id), title: name, subtitle: subtitle,
                detail: TerminalProgramIcon.program(for: tab).name, terminal: tab,
                keywords: [tab.alias ?? local, tab.directory, tab.remoteDirectory, model.sessionTitle(tab)].compactMap { $0 }.joined(separator: " ")))
        }

        let files = FileBrowserStore.shared.existingWorkspace(for: window)
        let columns = files?.allTabs ?? []
        let fileHosts = Set(columns.compactMap { $0.fileSystem.host })
        let isFiles = window.hostPickerPurpose == .files
        let hosts = model.hosts.filter { !$0.isGitHost }.sorted { lhs, rhs in
            if isFiles { return fileHosts.contains(lhs.alias) && !fileHosts.contains(rhs.alias) }
            return (order[lhs.alias] ?? Int.max) < (order[rhs.alias] ?? Int.max)
        }
        for host in hosts {
            let count = counts[host.alias, default: 0]
            let isOpen = isFiles ? fileHosts.contains(host.alias) : count > 0
            let detail = isOpen ? (isFiles ? String(localized: "Already Open") : String(format: String(localized: "Search.TerminalsCount"), count)) : ""
            let info = [host.subtitle, host.source].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "   ")
            catalog.entries.append(SearchEntry(id: .host(host.alias), title: host.alias, subtitle: info.isEmpty ? "SSH" : info,
                                               detail: detail, isOpen: isOpen, host: host))
        }
        for command in QuickCommandStore.shared.commands.sorted(by: QuickCommand.displayOrder) {
            let owner = QuickCommandCollection.owner(of: command).title
            let preview = command.command.prefix(180).replacingOccurrences(of: "\n", with: " ↵ ")
            catalog.entries.append(SearchEntry(id: .command(command.id), title: command.alias,
                subtitle: owner + "   " + preview, keywords: [command.directory, command.group, command.command].compactMap { $0 }.joined(separator: " ")))
        }

        var folders = Set<SearchTarget>()
        func addFolder(_ path: String?, host: String?, name: String? = nil) {
            guard let path, path.hasPrefix("/") else { return }
            let target = SearchTarget.folder(host: host, path: path)
            guard folders.insert(target).inserted else { return }
            let display = host == nil ? LocalTerminal.displayPath(path) : path
            catalog.entries.append(SearchEntry(id: target, title: name ?? (path as NSString).lastPathComponent,
                subtitle: (host ?? local) + "   " + display, keywords: path))
        }
        for pin in PinnedLocations.shared.items { addFolder(pin.path, host: nil, name: pin.name) }
        for column in columns { addFolder(column.savedPath, host: column.fileSystem.host) }
        for tab in terminals { addFolder(tab.isLocal ? tab.directory : tab.remoteDirectory, host: tab.alias) }

        for space in model.workspacesByNumber {
            let members = space.members.filter { owned.contains($0) }.compactMap { tabs[$0] }
            guard !members.isEmpty else { continue }
            var sources: [String] = []
            for tab in members where !sources.contains(tab.alias ?? local) { sources.append(tab.alias ?? local) }
            let keywords = members.map { (titles[$0.id] ?? model.sessionTitle($0)) + " " + model.sessionSubtitle($0) }
            catalog.entries.append(SearchEntry(id: .workspace(space.id), title: workspaceTitle(space),
                subtitle: sources.joined(separator: " / ") + "   " + String(format: String(localized: "Search.TerminalsCount"), members.count),
                keywords: keywords.joined(separator: " ")))
        }

        let lookup = Dictionary(catalog.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var history = window.recentSearchTargets
        if window.section == .files, let current = files?.focusedColumn, let path = current.savedPath {
            history.insert(.folder(host: current.fileSystem.host, path: path), at: 0)
        }
        if let id = window.commandLibrarySelection {
            if window.section == .commands { history.insert(.command(id), at: 0) }
            else { history.append(.command(id)) }
        }
        history += window.terminalMRU.map(SearchTarget.terminal)
        var included = Set<SearchTarget>()
        catalog.recent = history.compactMap { included.insert($0).inserted ? lookup[$0] : nil }
        return catalog
    }
}

extension AppModel {
    /// 先关闭搜索面板，再让命令库处理未保存的修改，避免两个 sheet 争抢焦点。
    func finishSearch(in window: WindowState) {
        let targets = window.pendingSearchTargets
        window.pendingSearchTargets = []
        guard let first = targets.first else { return }
        let purpose = window.hostPickerPurpose
        window.confirmDiscardCommandDraftIfNeeded { [weak self, weak window] in
            guard let self, let window else { return }
            window.commandLibraryDraft = nil
            switch first {
            case .terminal(let id):
                guard self.sidebarOrder(in: window).contains(id),
                      self.tabs.contains(where: { $0.id == id && $0.hasTerminal && !$0.exited }) else { return }
                self.selectOnly(id, in: window)
            case .host:
                let wanted = Set(targets)
                let aliases = self.hosts.filter { !$0.isGitHost && wanted.contains(.host($0.alias)) }.map(\.alias)
                guard aliases.count == targets.count else { return }
                if purpose == .files {
                    self.openFilesTabs(hosts: aliases, in: window)
                } else {
                    let layout: WorkspaceLayout? = aliases.count < 2 ? nil : (aliases.count < 4 ? .columns : .grid)
                    self.openHosts(aliases, in: window, layout: layout)
                }
            case .command(let id):
                guard let command = QuickCommandStore.shared.commands.first(where: { $0.id == id }) else { return }
                window.commandLibraryCollection = QuickCommandCollection.owner(of: command)
                window.commandLibrarySelection = id
                window.commandRevealRevision += 1
                self.showSection(.commands, in: window)
            case .folder(let host, let path):
                let files = self.fileWorkspace(for: window)
                if let column = files.allTabs.first(where: { $0.fileSystem.host == host && $0.savedPath == path }) {
                    files.openBrowserTab(column)
                } else if let host {
                    files.openRemote(host: host, at: path)
                } else {
                    files.openLocalFolder(at: path)
                    files.showLocal(nil)
                }
                self.showSection(.files, in: window)
            case .workspace(let id):
                guard let space = self.workspace(for: id), space.isGrouped else { return }
                let owned = Set(self.sidebarOrder(in: window))
                let members = space.members.filter { owned.contains($0) }
                guard let target = window.terminalMRU.first(where: members.contains) ?? members.first else { return }
                self.selectOnly(target, in: window)
            }
            window.rememberSearchTargets(targets)
        }
    }
}
