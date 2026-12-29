import Foundation

@main
enum SSHConfigTests {
    static func main() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("natty-ssh-config-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let included = root.appendingPathComponent("extra.conf")
        try! """
        Host beta gamma
            HostName beta.internal
            User ops
            Port 2222
        Host *.wild
            User skipped
        """.write(to: included, atomically: true, encoding: .utf8)

        let config = root.appendingPathComponent("config")
        try! """
        # comment
        Include "\(included.path)"
        Host alpha
            HostName alpha.example
            User me
        Host alpha
            HostName ignored.example
            User ignored
        Host quoted
            HostName "name with space"
        Host plain
        Host * !alpha
            Port 2200
        Host *
            User shared
            HostName fallback.example
        """.write(to: config, atomically: true, encoding: .utf8)

        let result = SSHConfig.load(from: config)
        expect(!result.failed, "readable config is not a failure")
        let byAlias = Dictionary(uniqueKeysWithValues: result.hosts.map { ($0.alias, $0) })
        expect(
            result.hosts.map(\.alias) == ["beta", "gamma", "alpha", "quoted", "plain"],
            "alias order \(result.hosts.map(\.alias))"
        )
        expect(byAlias["alpha"]?.hostName == "alpha.example", "first HostName wins")
        expect(byAlias["alpha"]?.user == "me", "first User wins over a later Host *")
        expect(byAlias["alpha"]?.port == nil, "negated wildcard does not give alpha a port")
        expect(byAlias["beta"]?.subtitle == "ops@beta.internal:2222", "subtitle \(byAlias["beta"]?.subtitle ?? "")")
        expect(byAlias["gamma"]?.hostName == "beta.internal", "second alias on the same Host line")
        expect(byAlias["quoted"]?.hostName == "name with space", "quoted hostname")
        expect(byAlias["quoted"]?.user == "shared", "later Host * fills a missing user")
        expect(byAlias["quoted"]?.port == "2200", "later match fills a missing port")
        expect(byAlias["plain"]?.hostName == "fallback.example", "later Host * fills a missing hostname")
        expect(byAlias["plain"]?.port == "2200", "plain picks up the earlier wildcard port")
        expect(byAlias["plain"]?.subtitle == "shared@fallback.example:2200", "plain subtitle \(byAlias["plain"]?.subtitle ?? "")")
        expect(
            byAlias["beta"]?.sessionBadge == "ops@beta · beta.internal:2222",
            "badge \(byAlias["beta"]?.sessionBadge ?? "")"
        )
        expect(byAlias["alpha"]?.sessionBadge == "me@alpha · alpha.example", "alpha badge \(byAlias["alpha"]?.sessionBadge ?? "")")
        expect(byAlias["beta"]?.infoAddress == "beta.internal", "beta address")
        expect(byAlias["beta"]?.infoUser == "ops", "beta user")
        expect(
            byAlias["beta"]?.connectionCopyText == "beta\nbeta.internal\nops",
            "beta copy \(byAlias["beta"]?.connectionCopyText ?? "")"
        )
        let same = SSHHost(alias: "box", hostName: "box", user: "root", port: "22")
        expect(same.infoAddress == nil, "address that repeats the alias is hidden")
        expect(same.connectionCopyText == "box\nroot", "copy \(same.connectionCopyText)")
        let bare = SSHHost(alias: "only", hostName: "  ", user: nil, port: nil)
        expect(bare.connectionCopyText == "only", "copy without address or user")
        expect(!result.hosts.contains { $0.alias.contains("*") }, "wildcard host is not a destination")

        let leading = root.appendingPathComponent("leading.conf")
        try! """
        User shared
        Host only
            HostName only.example
            User mine
        """.write(to: leading, atomically: true, encoding: .utf8)
        let leadingResult = SSHConfig.load(from: leading)
        expect(leadingResult.hosts.first?.user == "shared", "a user before the first Host is the first obtained value")
        expect(leadingResult.hosts.first?.hostName == "only.example", "host name still comes from the Host block")

        let conditional = root.appendingPathComponent("conditional.conf")
        try! """
        Host alpha beta
        Match originalhost alpha
            ServerAliveInterval 0
        """.write(to: conditional, atomically: true, encoding: .utf8)
        let settings = SSHConfig.load(from: conditional).hosts
        expect(settings.first?.hasExplicitKeepalive == true && settings.last?.hasExplicitKeepalive == false,
               "显式关闭保活应只影响匹配的别名")
        try! """
        Host alpha
        Match all
            ServerAliveCountMax 3
        """.write(to: conditional, atomically: true, encoding: .utf8)
        expect(SSHConfig.load(from: conditional).hosts.first?.hasExplicitKeepalive == true,
               "Match 中显式配置的默认值也要保留")

        let equals = root.appendingPathComponent("equals.conf")
        try! """
        Host eq
        HostName=from-equals
        """.write(to: equals, atomically: true, encoding: .utf8)
        expect(SSHConfig.load(from: equals).hosts.first?.hostName == "from-equals", "Keyword=value form")

        let escapes = root.appendingPathComponent("escapes.conf")
        try! """
        Host spaced
            HostName = spaced.example
            User my\\ name
            Port = 2200
        Host glued
            HostName pre"mid dle"post
            User foo#bar
        Host joined
            HostName "ab"c
        """.write(to: escapes, atomically: true, encoding: .utf8)
        let escaped = Dictionary(uniqueKeysWithValues: SSHConfig.load(from: escapes).hosts.map { ($0.alias, $0) })
        expect(escaped["spaced"]?.hostName == "spaced.example", "spaces around = are a separator")
        expect(escaped["spaced"]?.user == "my name", "an unquoted backslash-space is one argument")
        expect(escaped["spaced"]?.port == "2200", "Port = 2200")
        expect(escaped["glued"]?.hostName == "premid dlepost", "quotes concatenate with the surrounding text")
        expect(escaped["glued"]?.user == "foo#bar", "a hash inside an argument is not a comment")
        expect(escaped["joined"]?.hostName == "abc", "a quote can end in the middle of an argument")

        let missing = SSHConfig.load(from: root.appendingPathComponent("missing"))
        expect(missing.failed && missing.hosts.isEmpty, "missing file fails closed")

        expect(byAlias["beta"]?.source == "extra", "included hosts remember their file name")
        expect(byAlias["alpha"]?.source == nil, "hosts in the main config have no source group")

        let searched = HostSearch.filter(result.hosts, query: "ga")
        expect(searched.first?.alias == "gamma", "alias prefix ranks first: \(searched.map(\.alias))")
        expect(HostSearch.filter(result.hosts, query: "ops").map(\.alias) == ["beta", "gamma"], "user field matches")
        expect(HostSearch.filter(result.hosts, query: "extra").map(\.alias) == ["beta", "gamma"], "source group matches")
        expect(HostSearch.filter(result.hosts, query: "qtd").map(\.alias) == ["quoted"], "subsequence matches")
        expect(HostSearch.filter(result.hosts, query: "zzz").isEmpty, "no match")
        expect(HostSearch.filter(result.hosts, query: "  ").map(\.alias) == result.hosts.map(\.alias), "blank keeps order")
        let readOnly = root.appendingPathComponent("readonly")
        let link = root.appendingPathComponent("linked-config")
        let contents = "Host readonly\n  HostName 192.0.2.10\n"
        try! contents.write(to: readOnly, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: readOnly.path)
        try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: readOnly)
        let beforeFiles = try! FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        let beforeAttributes = try! FileManager.default.attributesOfItem(atPath: readOnly.path)
        let readOnlyResult = SSHConfig.load(from: link)
        expect(readOnlyResult.hosts.first?.hostName == "192.0.2.10", "read-only symlink config loads")
        expect((try! String(contentsOf: readOnly, encoding: .utf8)) == contents, "loading preserves config contents")
        let afterAttributes = try! FileManager.default.attributesOfItem(atPath: readOnly.path)
        expect(beforeAttributes[.modificationDate] as? Date == afterAttributes[.modificationDate] as? Date,
               "loading preserves modification time")
        expect(afterAttributes[.posixPermissions] as? NSNumber == 0o400, "loading preserves permissions")
        expect((try! FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == readOnly.path,
               "loading preserves the symlink")
        expect((try! FileManager.default.contentsOfDirectory(atPath: root.path).sorted()) == beforeFiles,
               "loading creates no backup or staging files")
        expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("missing").path),
               "loading a missing config must not create it")
        let hosts = [SSHHost(alias: "DEMO-Gray", hostName: "192.0.2.10", source: "生产环境"),
                     SSHHost(alias: "build", hostName: "198.51.100.2", source: "staging")]
        expect(HostSearch.filter(hosts, query: "demo-gray").map(\.alias) == ["DEMO-Gray"], "name search is case insensitive")
        expect(HostSearch.filter(hosts, query: "生产").map(\.alias) == ["DEMO-Gray"], "Chinese group search")
        expect(HostSearch.filter(hosts, query: "192.0.2").map(\.alias) == ["DEMO-Gray"], "partial IP search")
        expect(HostSearch.filter(hosts, query: "STAGING").map(\.alias) == ["build"], "group search is case insensitive")
        expect(HostSearch.filter(hosts, query: "生产 dgy 192.0").map(\.alias) == ["DEMO-Gray"], "group, fuzzy alias and IP can be combined")
        expect(HostSearch.filter(hosts, query: "生产 build").isEmpty, "all terms must match the same host")
        expect(SSHHost(alias: "github.com", hostName: "ssh.github.com", user: "git", port: "443").isGitHost, "git@ssh.github.com is identified as a Git host")
        expect(SSHHost(alias: "my-gitlab", hostName: "git.internal", user: "git").isGitHost, "User git is identified as a Git host")
        expect(!SSHHost(alias: "build-server", hostName: "192.0.2.21", user: "demo").isGitHost, "normal SSH server is not a Git host")
        print("ok: SSH config read-only loading and name/group/IP search")
    }

    static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL \(message)\n", stderr)
            exit(1)
        }
    }
}
