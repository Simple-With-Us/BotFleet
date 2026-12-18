import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One private PDF staged for the system preview. The transcript never names its local path.
public final class MacPDFPreviewFile: Sendable {
    private static let basename = "Preview.pdf"
    private let root: URL
    private let name: String
    private let parentFD: Int32
    private let directoryFD: Int32
    // Keep the created inode alive even if its directory entry is removed.
    private let fileFD: Int32
    private let length: off_t

    @MainActor
    public static func prepare(
        _ file: ConversationAttachment,
        isCurrent: @MainActor () -> Bool,
        load: @MainActor () async throws -> Data
    ) async throws -> MacPDFPreviewFile {
        guard file.contentType == "application/pdf", isCurrent() else { throw ConversationAttachmentError.unavailable }
        try Task.checkCancellation()
        let data = try await load()
        try Task.checkCancellation()
        guard isCurrent() else { throw ConversationAttachmentError.unavailable }
        let staging = Task.detached(priority: .userInitiated) {
            try MacPDFPreviewFile.stage(file, bytes: data, in: FileManager.default.temporaryDirectory)
        }
        let preview = try await withTaskCancellationHandler {
            try await staging.value
        } onCancel: {
            staging.cancel()
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw ConversationAttachmentError.unavailable }
        return preview
    }

    static func stage(
        _ file: ConversationAttachment, bytes: Data, in root: URL,
        didOpen: ((URL) throws -> Void)? = nil
    ) throws -> MacPDFPreviewFile {
        try Task.checkCancellation()
        guard file.accepts(data: bytes, mime: "application/pdf"), hasPDFHeader(bytes),
              let parentFD = NativeMacChatAttachmentStore.openOwnedDirectory(root) else {
            throw ConversationAttachmentError.unavailable
        }
        let name = "BotFleet-PDF-\(UUID().uuidString)"
        guard name.withCString({ mkdirat(parentFD, $0, mode_t(0o700)) }) == 0 else {
            _ = close(parentFD)
            throw ConversationAttachmentError.unavailable
        }
        let directoryFD = name.withCString { openat(parentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard directoryFD >= 0 else {
            _ = close(parentFD)
            throw ConversationAttachmentError.unavailable
        }
        let fileFD = basename.withCString {
            openat(directoryFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fileFD >= 0 else {
            Self.cleanup(parentFD: parentFD, directoryFD: directoryFD, name: name, fileFD: nil)
            throw ConversationAttachmentError.unavailable
        }
        do {
            if let didOpen {
                try didOpen(root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(basename))
            }
            try Task.checkCancellation()
            let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: false)
            guard Self.matchingFile(fileFD, in: directoryFD, requiresPrivateFile: true) != nil else {
                throw ConversationAttachmentError.unavailable
            }
            try handle.write(contentsOf: bytes)
            try Task.checkCancellation()
            guard let file = Self.matchingFile(fileFD, in: directoryFD, requiresPrivateFile: true),
                  file.st_size == off_t(bytes.count) else {
                throw ConversationAttachmentError.unavailable
            }
            return MacPDFPreviewFile(
                root: root, name: name, parentFD: parentFD, directoryFD: directoryFD, fileFD: fileFD, length: file.st_size
            )
        } catch {
            Self.cleanup(parentFD: parentFD, directoryFD: directoryFD, name: name, fileFD: fileFD)
            throw error
        }
    }

    private static func hasPDFHeader(_ bytes: Data) -> Bool {
        let header = Array(bytes.prefix(9))
        return header.count == 9 && header.starts(with: "%PDF-".utf8)
            && (49...50).contains(header[5]) && header[6] == 46 && (48...57).contains(header[7])
            && (header[8] == 10 || header[8] == 13)
    }

    private init(root: URL, name: String, parentFD: Int32, directoryFD: Int32, fileFD: Int32, length: off_t) {
        self.root = root
        self.name = name
        self.parentFD = parentFD
        self.directoryFD = directoryFD
        self.fileFD = fileFD
        self.length = length
    }

    /// Recheck that the URL still resolves to this lease's own directory and PDF.
    public var previewURL: URL? {
        guard let namedParent = NativeMacChatAttachmentStore.openOwnedDirectory(root) else { return nil }
        defer { _ = close(namedParent) }
        var originalParent = stat()
        var currentParent = stat()
        guard fstat(parentFD, &originalParent) == 0, fstat(namedParent, &currentParent) == 0,
              originalParent.st_dev == currentParent.st_dev, originalParent.st_ino == currentParent.st_ino,
              Self.ownsDirectory(named: name, parentFD: namedParent, directoryFD: directoryFD),
              let file = Self.matchingFile(fileFD, in: directoryFD, requiresPrivateFile: true),
              file.st_size == length else { return nil }
        return root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(Self.basename)
    }

    deinit { Self.cleanup(parentFD: parentFD, directoryFD: directoryFD, name: name, fileFD: fileFD) }

    private static func matchingFile(_ fileFD: Int32, in directoryFD: Int32, requiresPrivateFile: Bool) -> stat? {
        var opened = stat()
        var listed = stat()
        guard fstat(fileFD, &opened) == 0,
              basename.withCString({ fstatat(directoryFD, $0, &listed, AT_SYMLINK_NOFOLLOW) }) == 0,
              listed.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), listed.st_uid == geteuid(),
              opened.st_dev == listed.st_dev, opened.st_ino == listed.st_ino else { return nil }
        if requiresPrivateFile {
            guard opened.st_nlink == 1, listed.st_nlink == 1,
                  opened.st_mode & 0o077 == 0, listed.st_mode & 0o077 == 0 else { return nil }
        }
        return listed
    }

    private static func ownsDirectory(named name: String, parentFD: Int32, directoryFD: Int32) -> Bool {
        var opened = stat()
        var listed = stat()
        return fstat(directoryFD, &opened) == 0
            && name.withCString({ fstatat(parentFD, $0, &listed, AT_SYMLINK_NOFOLLOW) }) == 0
            && listed.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) && listed.st_mode & 0o077 == 0
            && opened.st_dev == listed.st_dev && opened.st_ino == listed.st_ino && listed.st_uid == geteuid()
    }

    private static func cleanup(parentFD: Int32, directoryFD: Int32, name: String, fileFD: Int32?) {
        if let fileFD {
            if matchingFile(fileFD, in: directoryFD, requiresPrivateFile: false) != nil {
                _ = basename.withCString { unlinkat(directoryFD, $0, 0) }
            }
            _ = close(fileFD)
        }
        if ownsDirectory(named: name, parentFD: parentFD, directoryFD: directoryFD) {
            _ = name.withCString { unlinkat(parentFD, $0, AT_REMOVEDIR) }
        }
        _ = close(directoryFD)
        _ = close(parentFD)
    }
}
