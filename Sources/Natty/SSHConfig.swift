import Darwin
import Foundation

/// One concrete `Host` alias from the user's OpenSSH config.
struct SSHHost: Identifiable, Equatable, Hashable {
    var alias: String
    var hostName: String?
    var user: String?
    var port: String?
    /// Name of the `Include`d file that declared this alias (without extension), such as
    /// `02-demo-main`. Nil for hosts declared in `~/.ssh/config` itself.
    var source: String? = nil
    var hasExplicitKeepalive = false

    var id: String { alias }

    /// `user@hostname:port` when the config says more than the alias.
    var subtitle: String {
        let target = (hostName?.isEmpty == false) ? hostName! : alias
        let at = (user?.isEmpty == false) ? "\(user!)@" : ""
        let withPort = (port?.isEmpty == false && port != "22") ? "\(at)\(target):\(port!)" : "\(at)\(target)"
        if withPort == alias { return "" }
        return withPort
    }

    /// Compact label for the terminal, like `root@demo-data · 192.0.2.20`.
    var sessionBadge: String {
        let endpoint = hostName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = user?.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointText = (endpoint?.isEmpty == false) ? endpoint : nil
        let accountText = (account?.isEmpty == false) ? account : nil
        let portSuffix = (port?.isEmpty == false && port != "22") ? ":\(port!)" : ""
        if let endpointText, endpointText != alias {
            let named = accountText.map { "\($0)@\(alias)" } ?? alias
            return "\(named) · \(endpointText)\(portSuffix)"
        }
        let target = endpointText ?? alias
        let login = accountText.map { "\($0)@\(target)" } ?? target
        return login + portSuffix
    }

    /// HostName. Hidden when it repeats the alias.
    var infoAddress: String? {
        let value = hostName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty || value == alias {
            return nil
        }
        return value
    }

    var infoUser: String? {
        let value = user?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty {
            return nil
        }
        return value
    }

    /// Non-interactive Git hosting SSH aliases (such as `git@github.com`) that are not login servers.
    var isGitHost: Bool {
        if infoUser?.lowercased() == "git" {
            return true
        }
        let target = (hostName?.isEmpty == false ? hostName! : alias)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Self.gitOnlyHostNames.contains(target)
    }

    private static let gitOnlyHostNames: Set<String> = [
        "github.com", "ssh.github.com", "gist.github.com",
        "gitlab.com", "ssh.gitlab.com",
        "gitee.com",
        "bitbucket.org", "altssh.bitbucket.org",
        "ssh.dev.azure.com",
        "codeberg.org",
        "sr.ht", "git.sr.ht",
    ]

    /// Alias, address, then user. Empty lines are left out. Port is never included.
    var connectionCopyText: String {
        var lines: [String] = []
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            lines.append(name)
        }
        if let infoAddress {
            lines.append(infoAddress)
        }
        if let infoUser {
            lines.append(infoUser)
        }
        return lines.joined(separator: "\n")
    }
}

struct SSHConfigLoadResult: Equatable {
    var hosts: [SSHHost]
    /// The user config file itself could not be read. A missing `Include` is not a failure.
    var failed: Bool
}

/// Reads `~/.ssh/config` the way OpenSSH lists hosts: `Include` (with `~` and globs)
/// is spliced in place, and only concrete `Host` aliases become rows.
/// Wildcard and `Match` blocks still supply the first `HostName` / `User` / `Port`
/// for those aliases. Connecting later is plain `ssh <alias>`, so OpenSSH applies
/// the rest of the file itself.
enum SSHConfig {
    static var userConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/config")
    }

    static func load(from url: URL = userConfigURL) -> SSHConfigLoadResult {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return SSHConfigLoadResult(hosts: [], failed: true)
        }
        var sections: [HostSection] = []
        var order: [String] = []
        var seen = Set<String>()
        var stack = Set<String>()
        var sources: [String: String] = [:]
        parse(
            url: url,
            sections: &sections,
            order: &order,
            seen: &seen,
            stack: &stack,
            sources: &sources,
            current: nil,
            sourceLabel: nil
        )
        let hosts = order.map { alias in
            var host = resolve(alias, sections: sections)
            host.source = sources[alias]
            return host
        }
        return SSHConfigLoadResult(hosts: hosts, failed: false)
    }

    /// `~/.ssh/config.d/02-demo-main.conf` shows as `02-demo-main`.
    static func sourceLabel(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    // MARK: - Parse

    private struct HostSection {
        var patterns: [String]
        var hostName: String?
        var user: String?
        var port: String?
        var keepalive: String?

        func applies(to alias: String) -> Bool {
            for pattern in patterns where pattern.hasPrefix("!") && pattern.count > 1 {
                if fnmatch(String(pattern.dropFirst()), alias) { return false }
            }
            return patterns.contains { pattern in
                !pattern.hasPrefix("!") && fnmatch(pattern, alias)
            }
        }
    }

    private final class ParseCursor {
        var section: Int?
        /// Set once a `Host` or `Match` has been seen. Keywords before that apply to every host.
        var sawBlock = false
        var matchPatterns: [String]?
    }

    private static func parse(
        url: URL,
        sections: inout [HostSection],
        order: inout [String],
        seen: inout Set<String>,
        stack: inout Set<String>,
        sources: inout [String: String],
        current: ParseCursor?,
        sourceLabel: String?
    ) {
        let path = url.resolvingSymlinksInPath().path
        guard stack.insert(path).inserted else { return }
        defer { stack.remove(path) }

        guard var text = try? String(contentsOf: url, encoding: .utf8) else { return }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }

        let cursor = current ?? ParseCursor()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let tokens = tokens(in: String(rawLine))
            guard let keyword = tokens.first?.lowercased() else { continue }
            let args = Array(tokens.dropFirst())
            switch keyword {
            case "host":
                guard !args.isEmpty else { continue }
                cursor.sawBlock = true
                cursor.matchPatterns = nil
                sections.append(HostSection(patterns: args, hostName: nil, user: nil, port: nil))
                cursor.section = sections.count - 1
                for alias in args where isConcreteAlias(alias) {
                    if seen.insert(alias).inserted {
                        order.append(alias)
                        if let sourceLabel {
                            sources[alias] = sourceLabel
                        }
                    }
                }
            case "match":
                cursor.sawBlock = true
                cursor.section = nil
                // 只缩小明确的 originalhost 范围。涉及最终主机名、exec 等条件时保守交由 OpenSSH 决定。
                if args.count == 2 && args[0].lowercased() == "originalhost" {
                    cursor.matchPatterns = args[1].split(separator: ",").map(String.init)
                } else {
                    cursor.matchPatterns = ["*"]
                }
            case "include":
                for pattern in args {
                    for file in expandInclude(pattern) {
                        parse(
                            url: file,
                            sections: &sections,
                            order: &order,
                            seen: &seen,
                            stack: &stack,
                            sources: &sources,
                            current: cursor,
                            sourceLabel: SSHConfig.sourceLabel(for: file)
                        )
                    }
                }
            case "serveralivecountmax", "serveraliveinterval":
                // ssh -G 无法区分显式设置的 0/3 和 OpenSSH 内置默认值。
                if let patterns = cursor.matchPatterns {
                    sections.append(HostSection(patterns: patterns, keepalive: args.first))
                } else {
                    assignIfEmpty(\.keepalive, args.first, cursor: cursor, sections: &sections)
                }
            case "hostname":
                assignIfEmpty(\.hostName, args.first, cursor: cursor, sections: &sections)
            case "user":
                assignIfEmpty(\.user, args.first, cursor: cursor, sections: &sections)
            case "port":
                assignIfEmpty(\.port, args.first, cursor: cursor, sections: &sections)
            default:
                break
            }
        }
    }

    private static func assignIfEmpty(
        _ keyPath: WritableKeyPath<HostSection, String?>,
        _ value: String?,
        cursor: ParseCursor,
        sections: inout [HostSection]
    ) {
        guard let value, !value.isEmpty else { return }
        if cursor.section == nil {
            guard !cursor.sawBlock else { return }
            sections.append(HostSection(patterns: ["*"], hostName: nil, user: nil, port: nil))
            cursor.section = sections.count - 1
        }
        guard let index = cursor.section, sections.indices.contains(index) else { return }
        if sections[index][keyPath: keyPath] == nil {
            sections[index][keyPath: keyPath] = value
        }
    }

    /// `Host *` and `Host *.example.com` are patterns, not destinations you can `ssh` to.
    private static func isConcreteAlias(_ token: String) -> Bool {
        !token.isEmpty && !token.hasPrefix("!") && !token.contains(where: { $0 == "*" || $0 == "?" })
    }

    private static func resolve(_ alias: String, sections: [HostSection]) -> SSHHost {
        var hostName: String?
        var user: String?
        var port: String?
        for section in sections where section.applies(to: alias) {
            if hostName == nil { hostName = section.hostName }
            if user == nil { user = section.user }
            if port == nil { port = section.port }
        }
        return SSHHost(alias: alias, hostName: hostName, user: user, port: port,
                       hasExplicitKeepalive: sections.contains { $0.keepalive != nil && $0.applies(to: alias) })
    }

    /// Relative include paths are read from `~/.ssh`, matching OpenSSH's user config.
    private static func expandInclude(_ token: String) -> [URL] {
        let pattern: String
        if token.hasPrefix("/") || token.hasPrefix("~") {
            pattern = token
        } else {
            pattern = "~/.ssh/\(token)"
        }
        var paths = glob_t()
        let status = pattern.withCString { glob($0, GLOB_TILDE, nil, &paths) }
        defer { if status == 0 { globfree(&paths) } }
        guard status == 0 else { return [] }
        var files: [URL] = []
        for index in 0..<Int(paths.gl_pathc) {
            guard let cString = paths.gl_pathv[index] else { continue }
            let path = String(cString: cString)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue
            else { continue }
            files.append(URL(fileURLWithPath: path))
        }
        return files.sorted { $0.path < $1.path }
    }

    /// One config line, the way OpenSSH splits it: `strdelim` for the keyword, then `argv_split`
    /// for the arguments. `#` ends the line only before the next argument, and one `=` may separate
    /// the keyword from its value, with or without spaces.
    private static func tokens(in line: String) -> [String] {
        let chars = Array(line)
        var index = 0
        func skipSpace() {
            while index < chars.count, chars[index] == " " || chars[index] == "\t" || chars[index] == "\r" {
                index += 1
            }
        }
        skipSpace()
        if index >= chars.count || chars[index] == "#" { return [] }
        let keywordStart = index
        while index < chars.count {
            let character = chars[index]
            if character == " " || character == "\t" || character == "\r" || character == "\n"
                || character == "\"" || character == "=" { break }
            index += 1
        }
        let keyword = String(chars[keywordStart..<index])
        guard !keyword.isEmpty else { return [] }
        let isEndedByEquals = index < chars.count && chars[index] == "="
        if isEndedByEquals { index += 1 }
        skipSpace()
        if !isEndedByEquals, index < chars.count, chars[index] == "=" {
            index += 1
            skipSpace()
        }
        return [keyword] + SSHConfig.splitArguments(String(chars[index...]))
    }

    /// OpenSSH `argv_split`: quotes concatenate with the surrounding text, and `\\`, `\"`, `\'`,
    /// and an unquoted `\ ` drop the backslash. Any other `\x` keeps the backslash.
    private static func splitArguments(_ text: String) -> [String] {
        let chars = Array(text)
        var index = 0
        var arguments: [String] = []
        while index < chars.count {
            if chars[index] == " " || chars[index] == "\t" {
                index += 1
                continue
            }
            if chars[index] == "#" { break }
            var quote: Character?
            var argument = ""
            while index < chars.count {
                let character = chars[index]
                if character == "\\" {
                    let next = index + 1 < chars.count ? chars[index + 1] : nil
                    if let next, next == "'" || next == "\"" || next == "\\" || (quote == nil && next == " ") {
                        argument.append(next)
                        index += 2
                        continue
                    }
                    argument.append(character)
                    index += 1
                    continue
                }
                if quote == nil, character == " " || character == "\t" { break }
                if quote == nil, character == "\"" || character == "'" {
                    quote = character
                    index += 1
                    continue
                }
                if character == quote {
                    quote = nil
                    index += 1
                    continue
                }
                argument.append(character)
                index += 1
            }
            arguments.append(argument)
            if index < chars.count, chars[index] == " " || chars[index] == "\t" { index += 1 }
        }
        return arguments
    }
}

private func fnmatch(_ pattern: String, _ value: String) -> Bool {
    pattern.withCString { pattern in
        value.withCString { value in
            Darwin.fnmatch(pattern, value, FNM_NOESCAPE) == 0
        }
    }
}

/// 每个关键词都可以在别名、地址、用户或来源分组中按字符顺序匹配。
enum HostSearch {
    /// Hosts that match `query`, best matches first. An empty query keeps the config order.
    static func filter(_ hosts: [SSHHost], query: String) -> [SSHHost] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return hosts }
        var scored: [(host: SSHHost, score: Int, index: Int)] = []
        hostLoop: for (index, host) in hosts.enumerated() {
            var score = 0
            for word in words {
                guard let match = HostSearch.score(host, needle: word) else { continue hostLoop }
                score += match
            }
            scored.append((host, score, index))
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        return scored.map(\.host)
    }

    /// Higher is better. Nil when nothing matches.
    /// Alias prefix 400, alias substring 300, other-field substring 200, alias subsequence 100, other subsequence 50.
    static func score(_ host: SSHHost, needle: String) -> Int? {
        let alias = host.alias.lowercased()
        if alias.hasPrefix(needle) { return 400 }
        if alias.contains(needle) { return 300 }
        let others = [host.hostName, host.user, host.source, host.port, host.subtitle].compactMap { $0?.lowercased() }
        if others.contains(where: { $0.contains(needle) }) { return 200 }
        if HostSearch.isSubsequence(needle, of: alias) { return 100 }
        if others.contains(where: { HostSearch.isSubsequence(needle, of: $0) }) { return 50 }
        return nil
    }

    static func isSubsequence(_ needle: String, of text: String) -> Bool {
        var cursor = needle.startIndex
        for character in text {
            guard cursor < needle.endIndex else { break }
            if character == needle[cursor] {
                cursor = needle.index(after: cursor)
            }
        }
        return cursor == needle.endIndex
    }
}
