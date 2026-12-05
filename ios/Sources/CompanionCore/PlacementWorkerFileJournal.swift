import Darwin
import Foundation

/// A private, descriptor-relative journal for a single fixture worker. The
/// caller owns the existing directory and keeps its ancestors stable.
final class PlacementWorkerFileJournal: PlacementWorkerCoordinator.Journal, @unchecked Sendable {
    typealias Entry = PlacementWorkerCoordinator.Entry
    private typealias Worker = PlacementWorkerClient

    enum Failure: Error, Equatable {
        case unsafePath
        case alreadyOwned
        case invalidState
        case storageFailure
    }

    private enum Phase: String, Codable {
        case empty, held, starting, terminal
    }

    private struct State: Codable {
        var version = 1
        var workerHostId: String
        var phase: Phase
        var lease: Worker.Lease?
        var report: Worker.Report?

        init(workerHostId: String, entry: Entry?) {
            self.workerHostId = workerHostId
            switch entry {
            case nil:
                phase = .empty
            case .held(let lease):
                phase = .held
                self.lease = lease
            case .starting(let lease):
                phase = .starting
                self.lease = lease
            case .terminal(let lease, let report):
                phase = .terminal
                self.lease = lease
                self.report = report
            }
        }

        func entry(for hostId: String) throws -> Entry? {
            guard version == 1, workerHostId == hostId else { throw Failure.invalidState }
            if phase == .empty {
                guard lease == nil, report == nil else { throw Failure.invalidState }
                return nil
            }
            guard let lease, lease.host == hostId,
                  Worker.validWireHost(lease.controller.controllerId),
                  (0...9_007_199_254_740_991).contains(lease.controller.epoch),
                  !lease.jobId.isEmpty, !lease.leaseId.isEmpty else { throw Failure.invalidState }
            if phase == .terminal {
                guard let report, report.jobId == lease.jobId, report.leaseId == lease.leaseId,
                      report.endedAt.isFinite,
                      report.output.map({ $0.text.utf8.count <= Worker.CommandOutput.maxUTF8Bytes }) ?? true,
                      report.exitCode.map({ (-9_007_199_254_740_991...9_007_199_254_740_991).contains($0) }) ?? true
                else { throw Failure.invalidState }
                return .terminal(lease, report)
            }
            guard report == nil else { throw Failure.invalidState }
            return phase == .starting ? .starting(lease) : .held(lease)
        }
    }

    private static let lockName = "worker.lock"
    private static let stateName = "worker.json"
    private static let maxMetadataBytes = 16 * 1024
    // A one-byte control character can take six bytes when JSON-escaped.
    private static let maxBytes = maxMetadataBytes + 6 * Worker.CommandOutput.maxUTF8Bytes + 64

    private let path: String
    private let directory: Int32
    private let owner: Int32
    private let workerHostId: String
    private let mutex = NSLock()

    init(directory url: URL, workerHostId: String) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), url.path != "/",
              workerHostId.hasPrefix("mac:"), Worker.validWireHost(workerHostId) else { throw Failure.unsafePath }
        let path = url.path
        let directory = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw Failure.unsafePath }
        let owner: Int32
        do {
            try Self.validateDirectory(directory, path: path)
            let existingState = try Self.listedFile(in: directory, name: Self.stateName)
            let lockFlags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            var created = false
            if existingState == nil {
                let fresh = openat(directory, Self.lockName, lockFlags | O_CREAT | O_EXCL, 0o600)
                if fresh >= 0 {
                    owner = fresh
                    created = true
                } else if errno == EEXIST {
                    // Do not compete for a newly created lock until its
                    // creator publishes the first durable state.
                    guard try Self.listedFile(in: directory, name: Self.stateName) != nil else {
                        throw Failure.invalidState
                    }
                    owner = openat(directory, Self.lockName, lockFlags)
                } else {
                    throw Failure.unsafePath
                }
            } else {
                owner = openat(directory, Self.lockName, lockFlags)
            }
            guard owner >= 0 else { throw Failure.unsafePath }
            do {
                try Self.validateFile(owner, in: directory, name: Self.lockName)
                guard flock(owner, LOCK_EX | LOCK_NB) == 0 else {
                    throw errno == EWOULDBLOCK ? Failure.alreadyOwned : Failure.storageFailure
                }
                try Self.validateDirectory(directory, path: path)
                try Self.validateFile(owner, in: directory, name: Self.lockName)
                if created {
                    guard try Self.listedFile(in: directory, name: Self.stateName) == nil else { throw Failure.invalidState }
                    guard fsync(owner) == 0 else { throw Failure.storageFailure }
                    try Self.write(State(workerHostId: workerHostId, entry: nil), in: directory) {
                        try Self.validateDirectory(directory, path: path)
                        try Self.validateFile(owner, in: directory, name: Self.lockName)
                        guard try Self.listedFile(in: directory, name: Self.stateName) == nil else { throw Failure.invalidState }
                    }
                } else {
                    _ = try Self.read(in: directory, for: workerHostId)
                }
            } catch {
                Darwin.close(owner)
                throw error
            }
        } catch {
            Darwin.close(directory)
            throw error
        }
        self.path = path
        self.directory = directory
        self.owner = owner
        self.workerHostId = workerHostId
    }

    deinit {
        Darwin.close(owner)
        Darwin.close(directory)
    }

    func load() throws -> Entry? {
        try mutex.withLock {
            try validateOwner()
            return try Self.read(in: directory, for: workerHostId).entry
        }
    }

    func replace(with entry: Entry?) throws {
        try mutex.withLock {
            try validateOwner()
            let previous = try Self.read(in: directory, for: workerHostId)
            let state = State(workerHostId: workerHostId, entry: entry)
            _ = try state.entry(for: workerHostId)
            try Self.write(state, in: directory) {
                try validateOwner()
                let current = try Self.read(in: directory, for: workerHostId)
                guard current.bytes == previous.bytes, current.inode == previous.inode,
                      current.device == previous.device else { throw Failure.invalidState }
            }
        }
    }

    private func validateOwner() throws {
        try Self.validateDirectory(directory, path: path)
        try Self.validateFile(owner, in: directory, name: Self.lockName)
    }

    private static func validateDirectory(_ fd: Int32, path: String) throws {
        var opened = stat(), listed = stat()
        guard fstat(fd, &opened) == 0, lstat(path, &listed) == 0,
              opened.st_mode & S_IFMT == S_IFDIR, listed.st_mode & S_IFMT == S_IFDIR,
              opened.st_uid == getuid(), opened.st_mode & 0o077 == 0,
              opened.st_dev == listed.st_dev, opened.st_ino == listed.st_ino else { throw Failure.unsafePath }
    }

    private static func listedFile(in directory: Int32, name: String) throws -> stat? {
        var listed = stat()
        if fstatat(directory, name, &listed, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.unsafePath
        }
        guard listed.st_mode & S_IFMT == S_IFREG, listed.st_uid == getuid(),
              listed.st_mode & 0o7777 == 0o600, listed.st_nlink == 1 else { throw Failure.unsafePath }
        return listed
    }

    @discardableResult
    private static func validateFile(_ fd: Int32, in directory: Int32, name: String) throws -> stat {
        var opened = stat()
        guard fstat(fd, &opened) == 0, let listed = try listedFile(in: directory, name: name),
              opened.st_dev == listed.st_dev, opened.st_ino == listed.st_ino,
              opened.st_mode == listed.st_mode, opened.st_nlink == 1, opened.st_uid == getuid()
        else { throw Failure.unsafePath }
        return opened
    }

    private static func read(in directory: Int32, for hostId: String) throws ->
        (entry: Entry?, bytes: Data, device: dev_t, inode: ino_t) {
        guard try listedFile(in: directory, name: stateName) != nil else { throw Failure.invalidState }
        let fd = openat(directory, stateName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unsafePath }
        defer { Darwin.close(fd) }

        let observed = try validateFile(fd, in: directory, name: stateName)
        guard (1...Int64(maxBytes)).contains(observed.st_size) else { throw Failure.invalidState }
        var buffer = [UInt8](repeating: 0, count: Int(observed.st_size) + 1)
        let size = try buffer.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { throw Failure.storageFailure }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.read(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                if count < 0 { throw Failure.storageFailure }
                if count == 0 { break }
                offset += count
            }
            return offset
        }
        let after = try validateFile(fd, in: directory, name: stateName)
        guard size == observed.st_size, after.st_size == observed.st_size else { throw Failure.invalidState }
        let bytes = Data(buffer.prefix(size))
        try validateMetadataKeys(bytes)
        guard let state = try? JSONDecoder().decode(State.self, from: bytes) else { throw Failure.invalidState }
        return (try state.entry(for: hostId), bytes, observed.st_dev, observed.st_ino)
    }

    private static func validateMetadataKeys(_ bytes: Data) throws {
        let required: Set<String> = ["version", "workerHostId", "phase"]
        guard var root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              required.isSubset(of: root.keys),
              Set(root.keys).isSubset(of: required.union(["lease", "report"])) else { throw Failure.invalidState }
        if let rawLease = root["lease"] {
            guard let lease = rawLease as? [String: Any],
                  Set(lease.keys) == ["controllerId", "epoch", "host", "jobId", "leaseId"]
            else { throw Failure.invalidState }
        }
        if let rawReport = root["report"] {
            let required: Set<String> = ["jobId", "leaseId", "status", "exitCode", "signal", "endedAt"]
            guard var report = rawReport as? [String: Any],
                  required.isSubset(of: report.keys),
                  Set(report.keys).isSubset(of: required.union(["reason", "output"])),
                  report["reason"] == nil || report["reason"] is String else { throw Failure.invalidState }
            if let rawOutput = report.removeValue(forKey: "output") {
                guard let output = rawOutput as? [String: Any],
                      Set(output.keys) == ["text", "truncated"] else { throw Failure.invalidState }
                root["report"] = report
                let metadata = try JSONSerialization.data(withJSONObject: root)
                guard metadata.count <= maxMetadataBytes else { throw Failure.invalidState }
                return
            }
        }
        guard bytes.count <= maxMetadataBytes else { throw Failure.invalidState }
    }

    private static func encode(_ state: State) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if state.report?.output != nil {
            var metadata = state
            metadata.report?.output = nil
            guard try encoder.encode(metadata).count <= maxMetadataBytes else { throw Failure.invalidState }
        }
        let bytes = try encoder.encode(state)
        guard bytes.count <= (state.report?.output == nil ? maxMetadataBytes : maxBytes) else { throw Failure.invalidState }
        return bytes
    }

    private static func write(_ state: State, in directory: Int32, beforeRename: () throws -> Void) throws {
        let bytes = try encode(state)
        let name = ".worker-\(UUID().uuidString).tmp"
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.storageFailure }
        defer {
            _ = unlinkat(directory, name, 0)
            Darwin.close(fd)
        }
        try bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { throw Failure.storageFailure }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.storageFailure }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw Failure.storageFailure }
        try beforeRename()
        try validateFile(fd, in: directory, name: name)
        guard renameat(directory, name, directory, stateName) == 0, fsync(directory) == 0 else {
            throw Failure.storageFailure
        }
    }
}
