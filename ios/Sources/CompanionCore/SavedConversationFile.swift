#if os(macOS)
import Darwin
import Foundation

/// A short-lived receipt for a URL returned by the system file exporter.
/// The transcript never supplies a local file URL or a path to Finder.
struct SavedConversationFile: Sendable {
    private struct Identity: Equatable, Sendable {
        let volume: dev_t
        let file: ino_t
        let size: off_t
        let changed: Int
        let nanoseconds: Int
        let modified: Int
        let modifiedNanoseconds: Int

        init?(_ url: URL) {
            guard url.isFileURL, (url.host ?? "").isEmpty, url.user == nil,
                  url.password == nil, url.port == nil, url.query == nil,
                  url.fragment == nil, url.baseURL == nil, url.path.hasPrefix("/"),
                  !url.path.utf8.contains(0) else { return nil }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var info = stat()
            let success = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return false }
                return Darwin.lstat(path, &info) == 0
            }
            guard success, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
            volume = info.st_dev
            file = info.st_ino
            size = info.st_size
            changed = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
            modified = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    let id = UUID()
    private let exportedURL: URL
    private let identity: Identity

    init?(exportedURL: URL) {
        guard let identity = Identity(exportedURL) else { return nil }
        self.exportedURL = exportedURL
        self.identity = identity
    }

    func destination(isCurrent: Bool) -> URL? {
        guard isCurrent, Identity(exportedURL) == identity else { return nil }
        return exportedURL
    }
}
#endif
