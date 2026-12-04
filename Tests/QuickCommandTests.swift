import Foundation

@main
struct QuickCommandTests {
    @MainActor static func main() throws {
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--startup-command" {
            let item = QuickCommand(alias: "Fixture", command: CommandLine.arguments[4], scope: .local)
            let request = try QuickCommandRunRequest(item: item, context: QuickCommandContext(), directory: CommandLine.arguments[3])
            print(request.startupCommand(shell: CommandLine.arguments[2]))
            return
        }
        try commandTransportTests()
        try storageTests()
        try orderingTests()
        collectionTests()
        groupingAndLexerTests()
        try publicLibraryTests()
        let local = QuickCommandContext(sessionID: "a#0", directory: "/work/project", isLive: true)
        var item = QuickCommand(alias: "Pull", command: "python project.py git pull", directory: "/work/project")
        assert(item.matches(local))
        assert(!item.matches(QuickCommandContext(host: "dev", directory: "/work/project")))
        assert(!item.matches(QuickCommandContext(directory: "/work/project-two")))
        assert(!item.matches(QuickCommandContext(directory: "/work/project/child")))
        item.includesSubdirectories = true
        assert(item.matches(QuickCommandContext(directory: "/work/project/child")))
        assert(!item.matches(QuickCommandContext(directory: "/work/project-two")))
        assert(!item.matches(QuickCommandContext()))
        assert(item.executionDirectory(in: QuickCommandContext(directory: "/work/project/child")) == "/work/project")
        item.needsRepair = true
        assert(!item.matches(local))
        item.needsRepair = false
        let encoded = try QuickCommandLibrary(commands: [item]).encoded()
        let decoded = try QuickCommandLibrary.decode(encoded)
        assert(decoded.commands == [item])
        var newer = QuickCommandLibrary(commands: [item]); newer.version = 99
        do { _ = try QuickCommandLibrary.decode(newer.encoded()); fatalError("unknown version accepted") } catch {}
        do { _ = try QuickCommandLibrary.decode(QuickCommandLibrary(commands: [item, item]).encoded()); fatalError("duplicate ids accepted") } catch {}
        var invalid = item; invalid.command = "echo hi\u{1b}[31m"
        do { _ = try invalid.validated(); fatalError("control accepted") } catch {}
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("quick-command-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = QuickCommandStore(url: temp.appendingPathComponent("commands.json"))
        try store.save(item)
        assert(QuickCommandStore(url: store.url).commands.first?.command == item.command)
        try Data("bad".utf8).write(to: store.url)
        let broken = QuickCommandStore(url: store.url)
        do { try broken.save(item); fatalError("corrupt library overwritten") } catch {}
        let preserved = try Data(contentsOf: store.url)
        assert(String(data: preserved, encoding: .utf8) == "bad")
        let presentation = WorkspacePresentation()
        let restored = try JSONDecoder().decode(WorkspacePresentation.self, from: JSONEncoder().encode(presentation))
        assert(restored == presentation)
        for removedTab in ["files", "info"] {
            var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(presentation)) as! [String: Any]
            payload["toolSidebarTab"] = removedTab
            let migrated = try JSONDecoder().decode(WorkspacePresentation.self, from: JSONSerialization.data(withJSONObject: payload))
            assert(migrated == presentation, "removed tabs must not change sidebar visibility, sizing or file layout")
            let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(migrated)) as! [String: Any]
            assert(saved["toolSidebarTab"] == nil, "obsolete tab selection is no longer persisted")
        }
        let scriptItem = QuickCommand(alias: "Script", command: "printf '%s\\n' '你好'; exit 7", scope: .local)
        let request = try QuickCommandRunRequest(item: scriptItem, context: local, directory: "/work/project")
        assert(request.currentShellCommand == scriptItem.command)
        let sameFolder = try QuickCommandRunRequest(item: item, context: local, directory: "/work/project/")
        assert(sameFolder.currentShellCommand == "python project.py git pull")
        do {
            _ = try QuickCommandRunRequest(item: scriptItem, context: local, directory: "/tmp")
            fatalError("different directory accepted")
        } catch QuickCommandError.directoryMismatch(let current, let required) {
            assert(current == "/work/project" && required == "/tmp")
        }
        let child = QuickCommandContext(sessionID: "a#0", directory: "/work/project/child", isLive: true)
        assert(item.matches(child))
        do { _ = try QuickCommandRunRequest(item: item, context: child, directory: "/work/project"); fatalError("subdirectory accepted") } catch {}
        assert(request.startupCommand(shell: "/bin/zsh").contains("exec /bin/sh -c"))
        try QuickCommandExecution.claim(request.id)
        do { try QuickCommandExecution.claim(request.id); fatalError("duplicate delivery accepted") } catch {}
        var remoteItem = item; remoteItem.host = "remote"
        do { _ = try QuickCommandRunRequest(item: remoteItem, context: local, directory: "/tmp"); fatalError("wrong host accepted") } catch {}
        print("Quick command model, migration, storage and layout tests passed")
    }
}

extension QuickCommandTests {
    @MainActor static func commandTransportTests() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-command-raw-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work ' 中文")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let shell = root.appendingPathComponent("zsh")
        // Capture the actual shell argument without executing the fixture command.
        try """
        #!/bin/sh
        if [ "$1" = -lic ]; then
            printf '%s' "$2" > received-command
            pwd > received-directory
        fi
        """.write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let store = QuickCommandStore(url: root.appendingPathComponent("commands.json"))
        for command in [
            #"printf '%s\n' "quote's 中文" '' '$HOME' '\path' && echo "$(pwd)" | cat > output"#,
            "  printf 'first\\n'\n\tprintf 'second\\n'\n\n",
            String(repeating: "'\\\"$", count: 16_384)
        ] {
            let item = QuickCommand(alias: "Raw", command: command, scope: .local)
            try store.save(item)
            let saved = QuickCommandStore(url: store.url).commands.first { $0.id == item.id }!
            let request = try QuickCommandRunRequest(item: saved, context: QuickCommandContext(), directory: work.path)
            assert(request.currentShellCommand == command)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", request.startupCommand(shell: shell.path)]
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            assert(process.terminationStatus == 0)
            let received = try Data(contentsOf: work.appendingPathComponent("received-command"))
            assert(received == Data(command.utf8), "saved command must reach the login shell byte-for-byte")
            let directory = try String(contentsOf: work.appendingPathComponent("received-directory"), encoding: .utf8)
            assert(URL(fileURLWithPath: directory.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath() == work.resolvingSymlinksInPath())
        }
        print("Quick command transport: saved text reaches the shell unchanged, including quotes, whitespace, Unicode and 64 KiB payloads")
    }

    @MainActor static func orderingTests() throws {
        func check(_ condition: Bool, _ message: String = "Unexpected command order") { precondition(condition, message) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("command-order-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = QuickCommandStore(url: root.appendingPathComponent("commands.json"))
        let first = QuickCommand(alias: "A", command: "printf a", scope: .host, host: "dev", order: 5)
        let hidden = QuickCommand(alias: "Hidden", command: "printf hidden", scope: .host, host: "other", order: 8)
        let second = QuickCommand(alias: "B", command: "printf b", scope: .host, host: "dev", order: 10)
        let last = QuickCommand(alias: "C", command: "printf c", scope: .host, host: "dev", order: 10)
        let common = QuickCommand(alias: "Common", command: "pwd", scope: .all, order: 2)
        let originals = [common, last, second, hidden, first] // Storage order differs from display order.
        try store.replace(originals)
        func ids() -> [UUID] { store.commands.sorted(by: QuickCommand.displayOrder).map(\.id) }
        check(try store.move(last.id, relativeTo: first.id, after: false))
        check(ids() == [last.id, first.id, hidden.id, second.id, common.id])
        check(try store.move(last.id, relativeTo: second.id, after: true))
        check(ids() == [first.id, hidden.id, second.id, last.id, common.id])
        check(QuickCommandStore(url: store.url).commands.sorted(by: QuickCommand.displayOrder).map(\.id) == ids())
        for original in originals {
            var saved = store.commands.first { $0.id == original.id }!
            saved.order = original.order
            check(saved == original, "Only ordering may change; preserve scripts and host/folder bindings")
        }
        let snapshot = try Data(contentsOf: store.url)
        check(try !store.move(first.id, relativeTo: first.id, after: true))
        check(try !store.move(last.id, relativeTo: second.id, after: true))
        check(try !store.move(first.id, relativeTo: common.id, after: false))
        check(try !store.move(UUID(), relativeTo: first.id, after: false))
        check(try Data(contentsOf: store.url) == snapshot, "No-op or stale/cross-group drops must not rewrite storage")
        print("Quick command ordering: upward/downward moves, hidden rows, ties, persistence, unchanged bindings and no-op drops passed")
    }

    @MainActor static func storageTests() throws {
        func rejects(_ action: () throws -> Void) {
            do { try action(); fatalError("invalid batch accepted") } catch {}
        }
        let original = QuickCommand(alias: "查看仓库", command: "source ./init.sh && python project.py\nprintf '%s\\n' hello",
                                    group: "sample-project", directory: "/Users/source/sample-project", includesSubdirectories: true)
        var second = original; second.id = UUID(); second.alias = "拉取代码"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("command-storage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = QuickCommandStore(url: root.appendingPathComponent("commands.json"))
        try store.replace([original, second])
        assert(QuickCommandStore(url: store.url).commands == store.commands)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as! [String: Any]
        assert(saved["hostHints"] != nil, "older builds require hostHints to read the library")
        let attributes = try FileManager.default.attributesOfItem(atPath: store.url.path)
        assert((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let committed = store.commands
        // Invalid batch is rejected before touching the existing file.
        var bad = original; bad.id = UUID(); bad.command += "\u{1b}"
        rejects { try store.replace(committed + [bad]) }
        assert(store.commands == committed && QuickCommandStore(url: store.url).commands == committed)
        // Force failure at the atomic rename, after successfully writing the private temp file.
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)
        var third = original; third.id = UUID()
        rejects { try store.replace(committed + [third]) }
        assert(store.commands == committed)
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
        assert(remainingFiles == ["commands.json"])
        print("Quick command storage: private file, invalid batches and failed commits leave the library unchanged")
    }
}


extension QuickCommandTests {
    @MainActor static func publicLibraryTests() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = QuickCommandStore(url: folder.appendingPathComponent("commands.json"))
        var source = QuickCommand(alias: "磁盘空间", command: "df -h\nprintf '%s\\n' '文本'", scope: .all)
        try store.save(source)
        let remote = try store.copyCommand(source.id, to: .host("offline-host"))
        let local = try store.copyCommand(source.id, to: .local)
        assert(remote.id != source.id && local.id != source.id && remote.id != local.id)
        assert(remote.command == source.command && local.command == source.command)
        assert(remote.scope == .host && remote.host == "offline-host" && remote.directory == nil)
        assert(local.scope == .local && local.host == nil && local.directory == nil)
        source.command = "changed library text"
        try store.save(source)
        try store.remove(source.id)
        let reloaded = QuickCommandStore(url: store.url)
        assert(reloaded.commands.first { $0.id == remote.id }?.command == remote.command)
        assert(reloaded.commands.first { $0.id == local.id }?.command == local.command)
        let common = try store.copyCommand(remote.id, to: .common)
        assert(common.scope == .all && common.host == nil && common.directory == nil)
        assert(common.command == remote.command)
        do { _ = try store.copyCommand(source.id, to: .local); fatalError("deleted source copied") } catch {}
        print("Public library: literal independent copies, offline host, no directory binding, deletion independence and persistence passed")
    }

    static func collectionTests() {
        let local = QuickCommand(alias: "构建", command: "build", scope: .local)
        let folder = QuickCommand(alias: "目录指令", command: "pwd", host: "build", directory: "/srv/project")
        let deploy = QuickCommand(alias: "发布 production", command: "deploy --host production", scope: .host, host: "build")
        let common = QuickCommand(alias: "通用", command: "pwd", scope: .all)
        var repair = QuickCommand(alias: "待修复", command: "pwd", scope: .host, host: "removed")
        repair.needsRepair = true
        let commands = [local, folder, deploy, common, repair]
        let collections = QuickCommandCollection.available(in: commands)
        assert(collections == [.common, .local, .host("build"), .host("removed")])
        assert(!collections.contains(.host("production")), "命令中的发布目标不是执行主机")
        assert(QuickCommandCollection.available(in: []) == [.common])
        assert(QuickCommandCollection.available(in: [local]) == [.common, .local])
        assert(QuickCommandCollection.available(in: [folder, deploy]) == [.common, .host("build")])
        assert(QuickCommandCollection.host("build").contains(folder))
        assert(!QuickCommandCollection.host("build").contains(common))
        assert(folder.matchesSearch(" BUILD ") && folder.matchesSearch("/srv/project"))
        assert(deploy.matchesSearch("production") && !deploy.matchesSearch("other"))
        assert(repair.matchesSearch("removed"), "失联主机的指令仍可检索修复")
        let context = QuickCommandContext(host: "build", directory: "/srv/project")
        let otherFolder = QuickCommand(alias: "其他目录", command: "ls", host: "build", directory: "/another")
        let allItems = commands + [otherFolder]
        let libraryOrder = QuickCommandCollection.host("build").orderedCommands(in: allItems, sidebarContext: context)
        let sidebar = allItems.filter { $0.appearsInSidebar(for: context) }.sorted(by: QuickCommand.displayOrder)
        assert(libraryOrder == sidebar + [otherFolder] && sidebar == [folder, deploy])
        assert(QuickCommandCollection.common.orderedCommands(in: allItems, sidebarContext: context) == [common])
        let draft = QuickCommandCollection.host("build").draft(in: context)
        assert(draft.scope == .directory && draft.host == "build" && draft.directory == context.directory)
        let other = QuickCommandCollection.host("empty").draft(in: context)
        assert(other.scope == .host && other.host == "empty" && other.directory == nil)
        let onMac = QuickCommandCollection.local.draft(in: context)
        assert(onMac.scope == .local && onMac.host == nil && onMac.directory == nil)
        let shared = QuickCommandCollection.common.draft(in: context)
        assert(shared.scope == .all && shared.host == nil && shared.directory == nil)
        print("Command collections: bound hosts only, folder ownership, missing-host repair, search and draft context passed")
    }

    static func groupingAndLexerTests() {
        let cmd1 = QuickCommand(alias: "建立环境", command: "source ./init.sh", host: "zhetai-build", directory: "/root/diteng-script", order: 0)
        let cmd2 = QuickCommand(alias: "更新发布", command: "python diteng.py deploy --host cdcp-raven --services rc --mode new", host: "zhetai-build", directory: "/root/diteng-script", order: 1)
        let cmd3 = QuickCommand(alias: "日志巡检", command: "tail -n 100 app.log", host: "zhetai-build", directory: "/var/log/app", includesSubdirectories: true, order: 2)
        let cmd4 = QuickCommand(alias: "整机状态", command: "uptime", scope: .host, host: "zhetai-build", order: 3)
        let entries = [cmd1, cmd2, cmd3, cmd4].enumerated().map { ($0.offset, $0.element) }
        let groups = QuickCommandDirectoryGroup.group(entries: entries, in: .host("zhetai-build"))
        assert(groups.count == 3, "相同目录自动合并为同一组头")
        assert(groups[0].showsHeader && groups[0].kind == .directory(path: "/root/diteng-script", includesSubdirectories: false))
        assert(groups[0].entries.map(\.number) == [1, 2])
        assert(groups[1].kind == .directory(path: "/var/log/app", includesSubdirectories: true) && groups[1].entries.map(\.number) == [3])
        assert(groups[2].kind == .hostWide(isLocal: false) && groups[2].entries.map(\.number) == [4])

        let commonItem = QuickCommand(alias: "通用", command: "df -h", scope: .all)
        let commonGroups = QuickCommandDirectoryGroup.group(entries: [(0, commonItem)], in: .common)
        assert(commonGroups.count == 1 && !commonGroups[0].showsHeader)

        let deployLine = "python diteng.py deploy --host cdcp-raven --services rc --mode=new"
        let deployTokens = QuickCommandLexer.tokenizeLine(deployLine)
        assert(deployTokens.map(\.text).joined() == deployLine)
        assert(deployTokens.first?.role == .command && deployTokens.first?.text == "python")
        let flags = QuickCommandLexer.extractLongFlags(deployLine)
        assert(flags.map(\.flag) == ["--host", "--services", "--mode"])
        assert(flags.map(\.value) == ["cdcp-raven", "rc", "new"] && flags.allSatisfy { !$0.isFlagOnly })

        assert(QuickCommandLexer.extractLongFlags("source ./init.sh").isEmpty)

        let complexLines = [
            #"NATTY_ENV=prod sudo nginx -t && printf '%s\n' "--quoted-not-flag" | cat # trailing comment"#,
            "# 独立注释行 --ignored value",
            "git log -8 --oneline --graph --author=\"Alice Bob\""
        ]
        for line in complexLines {
            assert(QuickCommandLexer.tokenizeLine(line).map(\.text).joined() == line, "词法切分必须保持原文无损")
        }
        let gitFlags = QuickCommandLexer.extractLongFlags(complexLines.joined(separator: "\n"))
        assert(gitFlags.map(\.flag) == ["--oneline", "--graph", "--author"])
        assert(gitFlags[0].isFlagOnly && gitFlags[1].isFlagOnly && !gitFlags[2].isFlagOnly && gitFlags[2].value == "Alice Bob")
        print("Directory grouping and command lexer tests passed")
    }
}
