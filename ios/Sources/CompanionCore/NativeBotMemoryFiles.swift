#if os(macOS)
import Darwin
import Foundation

public enum NativeBotMemoryError: Error, Sendable {
    case unavailable, changed, tooLarge, tooManyTopics
}

fileprivate struct MemoryNode: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

/// An absent workspace is scoped to the directories that were actually inspected.
fileprivate struct MissingMemoryWorkspace: Error, Equatable {
    let root: MemoryNode
    let parent: MemoryNode?
}

fileprivate enum MemoryWorkspace: Equatable, Sendable {
    case existing(MemoryNode)
    case absent(MissingMemoryWorkspace)
}

fileprivate struct MemoryVersion: Hashable, Sendable {
    let node: MemoryNode
    let bytes: Int
    let seconds: Int
    let nanoseconds: Int

    init(_ info: stat) throws {
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size >= 0 else { throw NativeBotMemoryError.unavailable }
        guard info.st_size <= NativeBotMemoryFiles.byteLimit else { throw NativeBotMemoryError.tooLarge }
        node = MemoryNode(info)
        bytes = Int(info.st_size)
        seconds = info.st_ctimespec.tv_sec
        nanoseconds = info.st_ctimespec.tv_nsec
    }
}

public struct NativeBotMemoryTopic: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public var bytes: Int { version.bytes }
    fileprivate let version: MemoryVersion
}

public struct NativeBotMemorySnapshot: Sendable {
    public let text: String
    public var exists: Bool { version != nil }
    public let topics: [NativeBotMemoryTopic]
    fileprivate let botID: String
    fileprivate let threadID: String
    fileprivate let workspace: MemoryWorkspace
    fileprivate let version: MemoryVersion?

    /// Refresh topic metadata without rebasing an unsaved MEMORY.md draft.
    public func refreshingTopics(from updated: Self) throws -> Self {
        guard botID.utf8.elementsEqual(updated.botID.utf8),
              threadID.utf8.elementsEqual(updated.threadID.utf8) else { throw NativeBotMemoryError.changed }
        if workspace != updated.workspace {
            // Another bot may have created the common parent while this bot
            // still has no workspace.  Pin that parent for subsequent saves.
            guard case .absent(let prior) = workspace, case .absent(let next) = updated.workspace,
                  prior.root == next.root, prior.parent == nil, next.parent != nil else {
                throw NativeBotMemoryError.changed
            }
        }
        return Self(text: text, topics: updated.topics, botID: botID, threadID: threadID,
                    workspace: updated.workspace, version: version)
    }
}

/// A memory edit is local to the main conversation that opened the sheet.
/// All child lookups are relative to open directories. Neither a working
/// directory from bot settings nor an imported host path is accepted here.
struct NativeBotMemoryFiles {
    let dataDirectory: URL
    let botID: String
    let threadID: String
    static let byteLimit = 256 * 1024
    private typealias Failure = NativeBotMemoryError
    private let main = "MEMORY.md"
    private let directoryFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW

    func read() throws -> NativeBotMemorySnapshot {
        do {
            return try inspectWorkspace { directory, identity in
                try snapshot(directory, identity)
            }
        } catch let missing as MissingMemoryWorkspace {
            return NativeBotMemorySnapshot(text: "", topics: [], botID: botID, threadID: threadID,
                                           workspace: .absent(missing), version: nil)
        }
    }

    func readTopic(snapshot: NativeBotMemorySnapshot, topic: NativeBotMemoryTopic) throws -> String {
        try withWorkspace { directory, identity in
            try checkScope(snapshot, identity)
            guard snapshot.topics.contains(topic), Self.allowsTopic(topic.name) else { throw Failure.changed }
            let folder = openat(directory, "memory", directoryFlags)
            guard folder >= 0 else { throw Failure.changed }
            defer { close(folder) }
            guard let file = try readFile(topic.name, in: folder), file.version == topic.version else {
                throw Failure.changed
            }
            return file.text
        }
    }

    func save(
        original: NativeBotMemorySnapshot, text: String,
        beforeCommit: (() throws -> Void)? = nil
    ) throws -> NativeBotMemorySnapshot {
        guard text.utf8.count <= Self.byteLimit else { throw Failure.tooLarge }
        guard original.botID.utf8.elementsEqual(botID.utf8),
              original.threadID.utf8.elementsEqual(threadID.utf8) else { throw Failure.changed }
        try Task.checkCancellation()
        let missing: MissingMemoryWorkspace?
        switch original.workspace {
        case .absent(let scope): missing = scope
        case .existing: missing = nil
        }
        return try withWorkspace(creating: missing) { directory, identity in
            if missing == nil { try checkScope(original, identity) }
            guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Failure.changed }
            defer { flock(directory, LOCK_UN) }
            let temporary = ".memory-\(UUID().uuidString)"
            let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw Failure.unavailable }
            var mayRemove = true
            defer {
                if mayRemove { unlinkat(directory, temporary, 0) }
                close(fd)
            }
            try Data(text.utf8).withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    guard let base = bytes.baseAddress else { throw Failure.unavailable }
                    let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw Failure.unavailable }
                    offset += count
                }
            }
            guard fsync(fd) == 0 else { throw Failure.unavailable }

            // Revalidate after the potentially slow write. Swift String equality
            // would miss a byte-level edit between equivalent Unicode forms.
            let previous = try readFile(main, in: directory)
            guard previous?.version == original.version,
                  (previous?.text ?? "").utf8.elementsEqual(original.text.utf8),
                  try (missing != nil || currentWorkspace() == identity),
                  try version(fd) == listed(temporary, in: directory) else { throw Failure.changed }
            try Task.checkCancellation()
            try beforeCommit?()
            if let expected = original.version {
                // A bot or another editor can write without taking our directory lock.
                // Keep the displaced file until its identity and exact bytes agree.
                guard renameatx_np(directory, temporary, directory, main, UInt32(RENAME_SWAP)) == 0 else {
                    throw Failure.changed
                }
                mayRemove = false
                let displaced = try? readFile(temporary, in: directory)
                guard displaced?.version.node == expected.node,
                      displaced?.text.utf8.elementsEqual(original.text.utf8) == true else {
                    // Roll back only while our replacement still owns the public name.
                    // Under a second racing writer, preserve the displaced file too.
                    if let published = try? readFile(main, in: directory),
                       try version(fd) == published.version, published.text.utf8.elementsEqual(text.utf8),
                       renameatx_np(directory, temporary, directory, main, UInt32(RENAME_SWAP)) == 0 {
                        if let restored = try? listed(temporary, in: directory) {
                            mayRemove = restored == (try? version(fd))
                        }
                    }
                    throw Failure.changed
                }
                mayRemove = true
            } else {
                // A competing creator must win even if it appeared after the check.
                guard renameatx_np(directory, temporary, directory, main, UInt32(RENAME_EXCL)) == 0 else {
                    throw Failure.changed
                }
                mayRemove = false
            }
            guard let result = try readFile(main, in: directory),
                  result.text.utf8.elementsEqual(text.utf8), try version(fd) == result.version else {
                throw Failure.changed
            }
            return NativeBotMemorySnapshot(text: text, topics: original.topics, botID: botID,
                                           threadID: threadID, workspace: .existing(identity), version: result.version)
        }
    }

    private func snapshot(_ directory: Int32, _ identity: MemoryNode) throws -> NativeBotMemorySnapshot {
        let file = try readFile(main, in: directory)
        let topics = try listTopics(in: directory)
        return NativeBotMemorySnapshot(text: file?.text ?? "", topics: topics, botID: botID,
                                       threadID: threadID, workspace: .existing(identity), version: file?.version)
    }

    private func checkScope(_ snapshot: NativeBotMemorySnapshot, _ identity: MemoryNode) throws {
        guard snapshot.botID.utf8.elementsEqual(botID.utf8), snapshot.threadID.utf8.elementsEqual(threadID.utf8),
              snapshot.workspace == .existing(identity) else { throw Failure.changed }
    }

    private func currentWorkspace() throws -> MemoryNode {
        try withWorkspace { _, identity in identity }
    }

    private func childDirectory(_ name: String, in parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, directoryFlags)
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), matchesName(fd, name) else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    private func isMissing(_ name: String, in parent: Int32) throws -> Bool {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return false }
        guard errno == ENOENT else { throw Failure.unavailable }
        return true
    }

    private func withWorkspace<T>(
        creating missing: MissingMemoryWorkspace? = nil, _ action: (Int32, MemoryNode) throws -> T
    ) throws -> T {
        // Only a fresh read can represent absence as an empty editor.  An
        // operation on an existing snapshot must report a stale workspace.
        do {
            return try inspectWorkspace(creating: missing, action)
        } catch is MissingMemoryWorkspace {
            throw Failure.changed
        }
    }

    private func inspectWorkspace<T>(
        creating missing: MissingMemoryWorkspace? = nil, _ action: (Int32, MemoryNode) throws -> T
    ) throws -> T {
        guard dataDirectory.isFileURL, dataDirectory.path.hasPrefix("/"), dataDirectory.path != "/",
              !threadID.isEmpty, (1...128).contains(botID.utf8.count),
              botID.utf8.allSatisfy({ Self.word($0) || $0 == 45 }) else { throw Failure.unavailable }
        let root = Darwin.open(dataDirectory.path, directoryFlags)
        guard root >= 0 else { throw Failure.unavailable }
        defer { close(root) }
        var rootInfo = stat()
        guard fstat(root, &rootInfo) == 0 else { throw Failure.unavailable }
        let rootID = MemoryNode(rootInfo)
        if let missing, missing.root != rootID { throw Failure.changed }
        if try isMissing("workspaces", in: root) {
            guard let missing else { throw MissingMemoryWorkspace(root: rootID, parent: nil) }
            guard missing.parent == nil else { throw Failure.changed }
            // The common parent can also appear when another bot saves its first note.
            if mkdirat(root, "workspaces", 0o700) != 0, errno != EEXIST { throw Failure.unavailable }
        }
        let parent = try childDirectory("workspaces", in: root)
        defer { close(parent) }
        var parentInfo = stat()
        guard fstat(parent, &parentInfo) == 0 else { throw Failure.unavailable }
        let name: String
        if let missing {
            if let expected = missing.parent, expected != MemoryNode(parentInfo) { throw Failure.changed }
            // Publish the folder and first note together.  A failed first write
            // leaves the original absent snapshot valid for another Save.
            name = ".memory-workspace-\(UUID().uuidString)"
            guard mkdirat(parent, name, 0o700) == 0 else { throw Failure.unavailable }
        } else {
            guard try !isMissing(botID, in: parent) else {
                throw MissingMemoryWorkspace(root: rootID, parent: MemoryNode(parentInfo))
            }
            name = botID
        }
        let directory = try childDirectory(name, in: parent)
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0 else {
            throw Failure.unavailable
        }
        var discardStage = missing != nil
        defer {
            var stage = stat()
            if discardStage, fstatat(parent, name, &stage, AT_SYMLINK_NOFOLLOW) == 0,
               MemoryNode(stage) == MemoryNode(info) {
                unlinkat(directory, main, 0)
                unlinkat(parent, name, AT_REMOVEDIR)
            }
        }
        let result = try action(directory, MemoryNode(info))
        var end = stat()
        guard fstatat(parent, name, &end, AT_SYMLINK_NOFOLLOW) == 0,
              MemoryNode(end) == MemoryNode(info) else { throw Failure.changed }
        if missing != nil {
            try Task.checkCancellation()
            var liveRoot = stat(), liveParent = stat()
            guard lstat(dataDirectory.path, &liveRoot) == 0, MemoryNode(liveRoot) == rootID,
                  fstatat(root, "workspaces", &liveParent, AT_SYMLINK_NOFOLLOW) == 0,
                  MemoryNode(liveParent) == MemoryNode(parentInfo),
                  renameatx_np(parent, name, parent, botID, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.changed
            }
            discardStage = false
        }
        return result
    }

    // Case-insensitive volumes may otherwise select a different registered bot.
    private func matchesName(_ fd: Int32, _ name: String) -> Bool {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return false }
        let component = URL(fileURLWithPath: String(cString: path)).lastPathComponent
        return component.utf8.elementsEqual(name.utf8)
    }

    private func version(_ fd: Int32) throws -> MemoryVersion {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.unavailable }
        return try MemoryVersion(info)
    }

    private func listed(_ name: String, in directory: Int32) throws -> MemoryVersion? {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        return try MemoryVersion(info)
    }

    private func readFile(_ name: String, in directory: Int32) throws -> (text: String, version: MemoryVersion)? {
        guard let expected = try listed(name, in: directory) else { return nil }
        let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.changed }
        defer { close(fd) }
        guard try version(fd) == expected, matchesName(fd, name) else { throw Failure.changed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try file.read(upToCount: expected.bytes + 1) ?? Data()
        guard bytes.count == expected.bytes, let text = String(data: bytes, encoding: .utf8),
              try version(fd) == expected, try listed(name, in: directory) == expected else {
            throw Failure.changed
        }
        return (text, expected)
    }

    private static func word(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 95
    }

    private static func allowsTopic(_ name: String) -> Bool {
        guard name.hasSuffix(".md"), (4...203).contains(name.utf8.count),
              let first = name.utf8.first, word(first) else { return false }
        return name.utf8.allSatisfy { word($0) || $0 == 32 || $0 == 45 || $0 == 46 }
    }

    private func listTopics(in directory: Int32) throws -> [NativeBotMemoryTopic] {
        let folder = openat(directory, "memory", directoryFlags)
        guard folder >= 0 else {
            if errno == ENOENT { return [] }
            throw Failure.unavailable
        }
        guard let iterator = fdopendir(folder) else {
            close(folder)
            throw Failure.unavailable
        }
        defer { closedir(iterator) }
        var topics: [NativeBotMemoryTopic] = []
        while true {
            errno = 0
            guard let entry = readdir(iterator) else {
                guard errno == 0 else { throw Failure.unavailable }
                break
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard Self.allowsTopic(name) else { continue }
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_size <= Self.byteLimit else { continue }
            guard topics.count < 1024 else { throw Failure.tooManyTopics }
            topics.append(NativeBotMemoryTopic(name: name, version: try MemoryVersion(info)))
        }
        return topics.sorted { $0.name < $1.name }
    }
}
#endif
