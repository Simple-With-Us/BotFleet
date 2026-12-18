import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Keeps avatar reads and cleanup within the cache under the system's app-group root.
struct ActivityAvatarFile {
    static let directoryName = "live-activity-avatars-v1"
    static let markerName = "active.json"

    enum Namespace {
        case selected
        case pushedMacApproval

        var directoryName: String {
            switch self {
            case .selected: return ActivityAvatarFile.directoryName
            case .pushedMacApproval: return "live-activity-mac-approval-avatars-v1"
            }
        }
    }

    let container: URL
    var namespace: Namespace = .selected

    var directory: URL { container.appendingPathComponent(namespace.directoryName, isDirectory: true) }

    func prepareDirectory() -> Bool {
        withDirectory(create: true) { _ in true } ?? false
    }

    func read(_ name: String, limit: Int) -> Data? {
        guard name == Self.markerName || Self.isAvatarName(name), (1...65_536).contains(limit) else { return nil }
        return withDirectory { cache in
            guard let entry = cache.list(name), entry.info.st_size > 0, entry.info.st_size <= limit else { return nil }
            return cache.withFile(entry) { fd in
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                guard let data = try? handle.read(upToCount: limit + 1), data.count == entry.info.st_size,
                      cache.hasCurrentIdentity(entry, opened: fd) else { return nil }
                return data
            }
        }
    }

    /// Creates a cache entry without following links and verifies the new
    /// file's identity against the listed directory entry before, during
    /// and after the write.  An existing entry is never replaced: callers
    /// remove the old entry through the verified cleanup first.
    @discardableResult
    func writeVerified(_ data: Data, to name: String, beforeProtection: () -> Void = {}) -> Bool {
        guard name == Self.markerName || Self.isAvatarName(name),
              !data.isEmpty, data.count <= 65_536 else { return false }
        return withDirectory { cache in cache.createVerified(data, as: name, beforeProtection: beforeProtection) } ?? false
    }

    func removeAvatar(_ name: String) {
        guard Self.isAvatarName(name) else { return }
        _ = withDirectory { cache in cache.list(name).map { cache.remove($0) } }
    }

    func trim(keeping limit: Int) {
        _ = withDirectory { cache in
            let oldest = cache.images().sorted { $0.modified < $1.modified }
            for entry in oldest.prefix(max(0, oldest.count - max(0, limit))) { _ = cache.remove(entry) }
            return true
        }
    }

    @discardableResult
    func deactivate() -> Bool {
        withDirectory { cache in
            // Revoke readers before unlinking the known image names. Leave
            // the directory and any unrelated entries in place.
            if let marker = cache.list(Self.markerName) {
                guard cache.remove(marker) else { return false }
            } else {
                var existing = stat()
                guard fstatat(cache.fd, Self.markerName, &existing, AT_SYMLINK_NOFOLLOW) != 0,
                      errno == ENOENT else { return false }
            }
            for entry in cache.images() { _ = cache.remove(entry) }
            return cache.isCurrent()
        } ?? false
    }

    private static func isAvatarName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard bytes.count == 142, bytes[36] == 45, bytes[73] == 45, bytes.suffix(4).elementsEqual(".png".utf8)
        else { return false }
        let generation = String(decoding: bytes[0..<36], as: UTF8.self)
        let id = String(decoding: bytes[37..<73], as: UTF8.self)
        return UUID(uuidString: generation)?.uuidString == generation && UUID(uuidString: id)?.uuidString == id
            && bytes[74..<138].allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func withDirectory<T>(create: Bool = false, _ action: (Directory) -> T?) -> T? {
        guard container.isFileURL, let root = Self.openContainer(container.path) else { return nil }
        defer { close(root) }
        let name = namespace.directoryName
        if create, mkdirat(root, name, mode_t(S_IRWXU)) != 0, errno != EEXIST { return nil }
        let fd = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let cache = Directory(containerPath: container.path, name: name, root: root, fd: fd)
        guard cache.isCurrent() else { return nil }
        return action(cache)
    }

    private static func openContainer(_ path: String) -> Int32? {
        // The app-group API supplies the root. Only the cache and its entries
        // live under writable app control. Never resolve a link at the root.
        let parts = path.split(separator: "/")
        guard path.hasPrefix("/"), !parts.isEmpty, !path.utf8.contains(0),
              parts.allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
        let fd = open("/" + parts.joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var folder = stat()
        guard fstat(fd, &folder) == 0, folder.st_uid == geteuid() else {
            close(fd)
            return nil
        }
        return fd
    }

    private struct Entry {
        let name: String
        let info: stat

        var modified: TimeInterval {
            #if canImport(Darwin)
            let stamp = info.st_mtimespec
            #else
            let stamp = info.st_mtim
            #endif
            return TimeInterval(stamp.tv_sec) + TimeInterval(stamp.tv_nsec) / 1_000_000_000
        }
    }

    private struct Directory {
        let containerPath: String
        let name: String
        let root: Int32
        let fd: Int32

        func isCurrent() -> Bool {
            guard let reopened = ActivityAvatarFile.openContainer(containerPath) else { return false }
            defer { close(reopened) }
            var oldRoot = stat()
            var currentRoot = stat()
            var folder = stat()
            var currentFolder = stat()
            return fstat(root, &oldRoot) == 0 && fstat(reopened, &currentRoot) == 0
                && sameIdentity(oldRoot, currentRoot)
                && fstat(fd, &folder) == 0 && folder.st_uid == geteuid()
                && fstatat(root, name, &currentFolder, AT_SYMLINK_NOFOLLOW) == 0
                && currentFolder.st_mode & S_IFMT == S_IFDIR && sameIdentity(folder, currentFolder)
        }

        func list(_ name: String) -> Entry? {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, isOwnedFile(info) else { return nil }
            return Entry(name: name, info: info)
        }

        func images() -> [Entry] {
            let iteratorFD = dup(fd)
            guard iteratorFD >= 0 else { return [] }
            guard let iterator = fdopendir(iteratorFD) else {
                close(iteratorFD)
                return []
            }
            defer { closedir(iterator) }
            var entries: [Entry] = []
            while let row = readdir(iterator) {
                let name = withUnsafeBytes(of: &row.pointee.d_name) { buffer in
                    String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
                }
                if ActivityAvatarFile.isAvatarName(name), let entry = list(name) { entries.append(entry) }
            }
            return entries
        }

        func withFile<T>(_ entry: Entry, _ action: (Int32) -> T?) -> T? {
            let opened = openat(fd, entry.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard opened >= 0 else { return nil }
            defer { close(opened) }
            guard hasCurrentIdentity(entry, opened: opened) else { return nil }
            return action(opened)
        }

        func createVerified(_ data: Data, as name: String, beforeProtection: () -> Void) -> Bool {
            let createdFD = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
            guard createdFD >= 0 else { return false }
            let handle = FileHandle(fileDescriptor: createdFD, closeOnDealloc: true)
            defer { try? handle.close() }
            var created = stat()
            guard fstat(createdFD, &created) == 0 else { return false }
            guard isOwnedFile(created), created.st_size == 0,
                  let listed = list(name), sameIdentity(created, listed.info) else {
                removeCreated(name: name, identity: created)
                return false
            }
            beforeProtection()
            // Apply protection to the open file before writing any avatar
            // bytes. A new entry at the same path must never be modified.
            guard protectCreatedFile(createdFD), hasCurrentIdentity(listed, opened: createdFD) else {
                removeCreated(name: name, identity: created)
                return false
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                removeCreated(name: name, identity: created)
                return false
            }
            var finished = stat()
            guard fstat(createdFD, &finished) == 0, sameIdentity(created, finished),
                  finished.st_size == data.count,
                  hasCurrentIdentity(Entry(name: name, info: finished), opened: createdFD) else {
                removeCreated(name: name, identity: created)
                return false
            }
            return true
        }

        private func protectCreatedFile(_ fd: Int32) -> Bool {
            #if (os(iOS) || os(tvOS) || os(watchOS)) && !targetEnvironment(simulator)
            // Darwin protection class C is protected until first user
            // authentication. The simulator has no device keybag.
            let untilFirstAuthentication: Int32 = 3
            if fcntl(fd, F_GETPROTECTIONCLASS) == untilFirstAuthentication { return true }
            return fcntl(fd, F_SETPROTECTIONCLASS, untilFirstAuthentication) == 0
                && fcntl(fd, F_GETPROTECTIONCLASS) == untilFirstAuthentication
            #else
            return true
            #endif
        }

        private func removeCreated(name: String, identity: stat) {
            guard let current = list(name), sameIdentity(current.info, identity) else { return }
            _ = remove(current)
        }

        func hasCurrentIdentity(_ entry: Entry, opened: Int32) -> Bool {
            var actual = stat()
            guard isCurrent(), fstat(opened, &actual) == 0, isOwnedFile(actual),
                  sameIdentity(entry.info, actual), entry.info.st_size == actual.st_size,
                  let current = list(entry.name) else { return false }
            return sameIdentity(actual, current.info) && current.info.st_size == actual.st_size
        }

        func remove(_ entry: Entry) -> Bool {
            // The final identity check is adjacent to descriptor-relative
            // unlink. Even a late substitution cannot cause link traversal
            // or recursive removal of a directory.
            withFile(entry) { _ in unlinkat(fd, entry.name, 0) == 0 } ?? false
        }

        private func isOwnedFile(_ file: stat) -> Bool {
            file.st_mode & S_IFMT == S_IFREG && file.st_uid == geteuid() && file.st_nlink == 1
        }

        private func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
            lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
        }
    }
}
