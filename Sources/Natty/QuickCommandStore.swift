import Combine
import Foundation
import Darwin

@MainActor
final class QuickCommandStore: ObservableObject {
    static let shared = QuickCommandStore()
    @Published private(set) var commands: [QuickCommand] = []
    @Published private(set) var loadError: String?
    let url: URL

    init(url: URL? = nil) {
        // This data directory predates the current bundle identifier.
        self.url = url ?? LegacyDefaultsMigration.supportURL("quick-commands.json")
        guard FileManager.default.fileExists(atPath: self.url.path) else { return }
        do { commands = try QuickCommandLibrary.decode(Data(contentsOf: self.url)).commands }
        catch { loadError = error.localizedDescription }
    }

    func save(_ item: QuickCommand) throws {
        var item = try item.validated()
        item.updatedAt = Date()
        var next = commands
        if let i = next.firstIndex(where: { $0.id == item.id }) { next[i] = item }
        else { item.order = (next.map(\.order).max() ?? -1) + 1; next.append(item) }
        try replace(next)
    }
    /// 公共文本或跨主机命令生成独立副本，不保留来源 ID，也不校验或连接目标主机。
    @discardableResult
    func copyCommand(_ id: UUID, to destination: QuickCommandCollection, directory: String? = nil) throws -> QuickCommand {
        guard let source = commands.first(where: { $0.id == id }), !source.needsRepair else { throw QuickCommandError.invalidCommand }
        let targetScope: QuickCommandScope
        let targetDirectory: String?
        if destination == .common {
            targetScope = .all
            targetDirectory = nil
        } else if let directory, QuickCommand.validPath(directory) {
            targetScope = .directory
            targetDirectory = QuickCommand.path(directory)
        } else {
            targetScope = destination == .local ? .local : .host
            targetDirectory = nil
        }
        var copy = QuickCommand(alias: source.alias, command: source.command, group: source.group,
                                scope: targetScope,
                                host: destination.host,
                                directory: targetDirectory)
        copy = try copy.validated()
        try save(copy)
        return copy
    }

    /// 批量复制到目标主机/命令库（单次原子写入），支持整机通用、保留原目录或指定目标目录。
    enum BatchCopyDirectoryMode: Equatable {
        case hostWide
        case preserveOriginal
        case specific(String)
    }

    @discardableResult
    func copyCommands(_ ids: [UUID], to destination: QuickCommandCollection,
                      directoryMode: BatchCopyDirectoryMode = .hostWide) throws -> [QuickCommand] {
        let sources = ids.compactMap { id in commands.first(where: { $0.id == id && !$0.needsRepair }) }
        guard !sources.isEmpty else { return [] }
        var next = commands
        var nextOrder = (next.map(\.order).max() ?? -1) + 1
        var created: [QuickCommand] = []
        let now = Date()
        for source in sources {
            let targetScope: QuickCommandScope
            let targetDirectory: String?
            if destination == .common {
                targetScope = .all
                targetDirectory = nil
            } else {
                switch directoryMode {
                case .hostWide:
                    targetScope = destination == .local ? .local : .host
                    targetDirectory = nil
                case .preserveOriginal:
                    if source.scope == .directory, let dir = source.directory, QuickCommand.validPath(dir) {
                        targetScope = .directory
                        targetDirectory = QuickCommand.path(dir)
                    } else {
                        targetScope = destination == .local ? .local : .host
                        targetDirectory = nil
                    }
                case .specific(let dir):
                    guard QuickCommand.validPath(dir) else { throw QuickCommandError.invalidDirectory }
                    targetScope = .directory
                    targetDirectory = QuickCommand.path(dir)
                }
            }
            var copy = QuickCommand(
                alias: source.alias,
                command: source.command,
                group: source.group,
                scope: targetScope,
                host: destination.host,
                directory: targetDirectory,
                order: nextOrder,
                updatedAt: now
            )
            copy = try copy.validated()
            nextOrder += 1
            next.append(copy)
            created.append(copy)
        }
        try replace(next)
        return created
    }

    func remove(_ id: UUID) throws { try replace(commands.filter { $0.id != id }) }

    func removeMany(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        try replace(commands.filter { !ids.contains($0.id) })
    }

    func setDisabled(_ isDisabled: Bool, for id: UUID) throws {
        try setDisabled(isDisabled, for: Set([id]))
    }

    func setDisabled(_ isDisabled: Bool, for ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        let now = Date()
        var changed = false
        let next = commands.map { item -> QuickCommand in
            guard ids.contains(item.id), item.isDisabled != isDisabled else { return item }
            var copy = item
            copy.isDisabled = isDisabled
            copy.updatedAt = now
            changed = true
            return copy
        }
        guard changed else { return }
        try replace(next)
    }

    /// 将命令移动到同一主机下的另一个目录，或清除目录限制改为整机通用。
    @discardableResult
    func moveToDirectory(_ id: UUID, directory: String?, collection: QuickCommandCollection) throws -> QuickCommand? {
        guard collection != .common,
              var item = commands.first(where: { $0.id == id }),
              QuickCommandCollection.owner(of: item) == collection else { return nil }
        if let directory, !directory.isEmpty {
            let normalized = QuickCommand.path(directory)
            guard item.scope != .directory || item.directory != normalized else { return nil }
            item.scope = .directory
            item.directory = normalized
            item.includesSubdirectories = false
        } else {
            let targetScope: QuickCommandScope = collection == .local ? .local : .host
            guard item.scope != targetScope || item.directory != nil else { return nil }
            item.scope = targetScope
            item.directory = nil
            item.includesSubdirectories = false
        }
        item = try item.validated()
        try save(item)
        return item
    }
    @discardableResult
    func move(_ id: UUID, relativeTo targetID: UUID, after: Bool) throws -> Bool {
        guard id != targetID, let source = commands.first(where: { $0.id == id }),
              let target = commands.first(where: { $0.id == targetID }), source.section == target.section else { return false }
        let original = commands.filter { $0.section == source.section }.sorted(by: QuickCommand.displayOrder)
        var reordered = original.filter { $0.id != id }
        guard let index = reordered.firstIndex(where: { $0.id == targetID }) else { return false }
        reordered.insert(source, at: index + (after ? 1 : 0))
        guard reordered.map(\.id) != original.map(\.id) else { return false }
        let ranks = Dictionary(uniqueKeysWithValues: reordered.enumerated().map { ($0.element.id, $0.offset) })
        // Reorder the complete group, including commands hidden by search/context.
        // Only ranks change; bindings, scripts and the hidden commands' relative order survive.
        try replace(commands.map { item in
            var item = item
            if let rank = ranks[item.id] { item.order = rank }
            return item
        })
        return true
    }
    func replace(_ next: [QuickCommand]) throws {
        // Do not overwrite an unreadable/unknown-version library with an empty one.
        if let loadError { throw NSError(domain: "QuickCommands", code: 1, userInfo: [NSLocalizedDescriptionKey: loadError]) }
        let data = try QuickCommandLibrary(commands: next).encoded()
        _ = try QuickCommandLibrary.decode(data)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        // Prepare the complete private file before the commit point. Nothing fallible runs
        // between a successful rename and publishing the new in-memory snapshot.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".commands-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard rename(temporary.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        commands = next
    }
}
