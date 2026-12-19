import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum MacAttachmentFileError: LocalizedError {
    case notRegularFile, tooLarge(Int), refused(String), unavailableStore

    public var errorDescription: String? {
        switch self {
        case .notRegularFile: return "Choose a regular file."
        case .tooLarge(let bytes): return "The file is larger than \(bytes / (1_024 * 1_024)) MB."
        case .refused(let message): return message
        case .unavailableStore: return "This Mac could not use its attachment folder."
        }
    }
}

/// Reads only the explicit file URLs handed over by the picker, paste or drop.
public enum MacSelectedAttachment {
    @concurrent public static func load(_ url: URL, copyContext: String? = nil) async throws -> PendingChatAttachment {
        try Task.checkCancellation()
        #if os(macOS)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        let name = url.lastPathComponent
        let data = try readRegularFile(url, limit: MacAttachmentRules.ceiling(forName: name))
        try Task.checkCancellation()
        let source = copyContext.flatMap { PendingChatAttachment.LocalSource(fileURL: url, context: $0) }
        let item = PendingChatAttachment(
            name: name, mime: MacAttachmentRules.mime(forName: name, bytes: data), data: data, localSource: source
        )
        try check(item)
        return item
    }

    fileprivate static func check(_ item: PendingChatAttachment) throws {
        let candidate = MacAttachmentCandidate(name: item.name, mime: item.mime, byteCount: item.data.count)
        if case .refused(let message) = MacAttachmentRules.assess(candidate) {
            throw MacAttachmentFileError.refused(message)
        }
    }

    fileprivate static func readRegularFile(_ url: URL, limit: Int) throws -> Data {
        guard url.isFileURL, !url.path.utf8.contains(0),
              url.host == nil || url.host == "" || url.host == "localhost" else {
            throw MacAttachmentFileError.notRegularFile
        }
        // Check the open descriptor, so a changed file or FIFO cannot bypass
        // the size limit or make the composer wait for a special file.
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw MacAttachmentFileError.notRegularFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw MacAttachmentFileError.notRegularFile
        }
        return try readBoundedFile(handle, size: metadata.st_size, limit: limit)
    }

    fileprivate static func readBoundedFile(_ handle: FileHandle, size: off_t, limit: Int) throws -> Data {
        guard size <= off_t(limit) else { throw MacAttachmentFileError.tooLarge(limit) }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw MacAttachmentFileError.tooLarge(limit) }
        return data
    }
}

/// The native window's private store, next to its SQLite database. Only a
/// saved batch can be rolled back, and preview reads use generated IDs.
public struct NativeMacChatAttachmentStore: Sendable {
    public struct Batch: Sendable {
        public let attachments: [ChatPromptAttachment]
        fileprivate let files: [URL]
    }

    private let directory: URL
    private let legacyRecordingsDirectory: URL?

    public init(directory: URL, legacyRecordingsDirectory: URL? = nil) {
        self.directory = directory.standardizedFileURL
        self.legacyRecordingsDirectory = legacyRecordingsDirectory
    }

    func planPairedFile(
        _ file: NativePairedFileSubmission, botID: String, authorization: NativeApprovalAuthorization
    ) -> NativePairedFileCommit {
        NativePairedFileCommit(directory: directory, botID: botID, authorization: authorization, submission: file)
    }

    private static let extensionsByMIME = [
        "image/png": "png", "image/jpeg": "jpg", "image/gif": "gif", "image/webp": "webp",
        "image/heic": "heic", "image/heif": "heif", "image/avif": "avif", "image/bmp": "bmp",
        "image/svg+xml": "svg", "application/pdf": "pdf", "text/plain": "txt", "text/markdown": "md",
        "text/csv": "csv", "application/json": "json", "application/zip": "zip", "application/gzip": "gz",
        "audio/mpeg": "mp3", "audio/wav": "wav", "audio/ogg": "ogg", "audio/opus": "opus", "audio/mp4": "m4a",
        "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/webm": "webm", "video/mp4": "mp4",
        "application/msword": "doc", "application/vnd.ms-excel": "xls",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
    ]

    @concurrent public func save(_ items: [PendingChatAttachment]) async throws -> Batch {
        // Validate the entire selection before creating anything. Retain the
        // composer's in-memory copies until its exact send is accepted.
        for item in items { try MacSelectedAttachment.check(item) }
        try Task.checkCancellation()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try checkDirectory()
        var files: [URL] = []
        var attachments: [ChatPromptAttachment] = []
        do {
            for item in items {
                try Task.checkCancellation()
                let mime = ChatAttachments.normalizeMIME(item.mime)
                let ext = Self.extensionsByMIME[mime] ?? "bin"
                let url = directory.appendingPathComponent("\(UUID().uuidString.lowercased()).\(ext)")
                try write(item.data, to: url)
                files.append(url)
                attachments.append(ChatPromptAttachment(kind: item.kind, path: url.path))
            }
            try Task.checkCancellation()
            return Batch(attachments: attachments, files: files)
        } catch {
            for file in files { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    @concurrent public func discard(_ batch: Batch) async {
        guard (try? checkDirectory()) != nil else { return }
        for file in batch.files where file.deletingLastPathComponent() == directory {
            try? FileManager.default.removeItem(at: file)
        }
    }

    @concurrent func validateQueuedFiles(_ paths: [String]) async throws {
        try checkDirectory()
        for path in paths {
            try Task.checkCancellation()
            guard let file = queuedFile(at: path) else { throw NativeMacQueueError.invalidAttachment }
            let descriptor = file.withUnsafeFileSystemRepresentation {
                $0.map { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
            }
            guard descriptor >= 0 else { throw NativeMacQueueError.invalidAttachment }
            var metadata = stat()
            let regular = fstat(descriptor, &metadata) == 0 && metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            _ = close(descriptor)
            guard regular else { throw NativeMacQueueError.invalidAttachment }
        }
    }

    @concurrent func discardQueuedFiles(_ paths: [String]) async {
        guard (try? checkDirectory()) != nil else { return }
        for path in paths {
            if let file = queuedFile(at: path) { try? FileManager.default.removeItem(at: file) }
        }
    }

    private func queuedFile(at path: String) -> URL? {
        guard !path.utf8.contains(0) else { return nil }
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        guard UUID(uuidString: (name as NSString).deletingPathExtension) != nil,
              ext == "bin" || Self.extensionsByMIME.values.contains(ext) else { return nil }
        let file = directory.appendingPathComponent(name)
        return file.path.utf8.elementsEqual(path.utf8) ? file : nil
    }

    public func containsImagePath(_ path: String) -> Bool {
        imageFile(at: path) != nil
    }

    @concurrent public func imageData(at path: String) async throws -> Data? {
        guard let file = imageFile(at: path) else { return nil }
        try checkDirectory()
        try Task.checkCancellation()
        let data = try MacSelectedAttachment.readRegularFile(file, limit: ChatAttachments.imageMaxBytes)
        guard let mime = ChatAttachments.sniffImageMIME(data), ChatAttachments.isDisplayImageMIME(mime) else { return nil }
        return data
    }

    /// Only a recording associated with an imported local message can name a
    /// file in the former harness's attachment directory.
    @concurrent public func recordingData(for reference: MacSavedRecording) async throws -> Data? {
        guard reference.target.address.host == .nativeThisMac,
              let directory = legacyRecordingsDirectory, directory.isFileURL,
              let name = MacSavedRecording.legacyFilename(for: reference.recording) else { return nil }
        try Task.checkCancellation()
        let parent = directory.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard parent >= 0 else { return nil }
        defer { _ = close(parent) }
        let descriptor = name.withCString { openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        var named = stat()
        // Check the open descriptor against the current entry in this directory.
        // A replaced entry or a file shared by hard links does not qualify.
        guard fstat(descriptor, &opened) == 0,
              name.withCString({ fstatat(parent, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              named.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              opened.st_nlink == 1, named.st_nlink == 1,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else { return nil }
        let data = try MacSelectedAttachment.readBoundedFile(handle, size: opened.st_size, limit: ChatAttachments.fileMaxBytes)
        try Task.checkCancellation()
        return MacSavedRecording.isWAV(data) ? data : nil
    }

    /// The caller has already pinned this content to an owned database row.
    /// Only this store's own file entries can satisfy the stored reference.
    @concurrent func messageFile(
        named name: String, threadId: String, referencedBy message: Message,
        documentPreview: Bool = false, progress: ConversationAttachmentProgressHandler? = nil
    ) async throws -> (data: Data, mime: String)? {
        guard let mime = ConversationAttachment.mime(for: name) else { return nil }
        let paths = [directory.appendingPathComponent(name).path, "/api/attachments/\(name)"]
        guard paths.contains(where: {
            ConversationAttachment(threadID: threadId, message: message, path: $0) != nil
        }) else { return nil }
        try Task.checkCancellation()
        guard let parent = Self.openOwnedDirectory(directory) else { return nil }
        defer { _ = close(parent) }
        let descriptor = name.withCString { openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let original = messageFileMetadata(descriptor, name: name, in: parent),
              original.st_size > 0, original.st_size <= off_t(ChatAttachments.fileMaxBytes) else { return nil }
        let size = Int(original.st_size)
        if documentPreview, size > DocumentFeedbackAttachment.maxBytes { throw DocumentFeedbackError.tooLarge }
        var data = Data()
        data.reserveCapacity(size)
        await progress?(0, size)
        while data.count < size {
            try Task.checkCancellation()
            let block = 512 * 1_024
            let count = min(block - data.count % block, size - data.count)
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { return nil }
            data.append(chunk)
            // The window reports completion only after file and message revalidation.
            if data.count < size, data.count.isMultiple(of: block), let progress {
                try Task.checkCancellation()
                await progress(data.count, size)
            }
        }
        try Task.checkCancellation()
        if let excess = try handle.read(upToCount: 1), !excess.isEmpty { return nil }
        try Task.checkCancellation()
        guard data.count == Int(original.st_size),
              let current = messageFileMetadata(descriptor, name: name, in: parent),
              sameMessageFile(original, current), messageFileDirectoryIsCurrent(parent) else { return nil }
        return (data, mime)
    }

    /// Walk every directory component without following symbolic links.
    static func openOwnedDirectory(_ directory: URL) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let path = directory.path
        let host = directory.host ?? ""
        guard directory.isFileURL, host.isEmpty || host == "localhost",
              path.hasPrefix("/"), !path.utf8.contains(0), path != "/" else { return nil }
        var components = path.split(separator: "/")
        guard !components.contains("."), !components.contains("..") else { return nil }
        var descriptor = open("/", flags)
        guard descriptor >= 0 else { return nil }
        #if os(macOS)
        // Foundation can spell the system data directory as /var/folders even
        // after resolving a URL. Verify the one system alias, then walk the
        // literal /private/var path with O_NOFOLLOW at every level.
        if components.first == "var", Self.isSystemVarAlias(in: descriptor) {
            components.insert("private", at: 0)
        }
        #endif
        for component in components {
            let next = String(component).withCString { openat(descriptor, $0, flags) }
            _ = close(descriptor)
            guard next >= 0 else { return nil }
            descriptor = next
        }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_uid == geteuid(), metadata.st_mode & 0o022 == 0 else {
            _ = close(descriptor)
            return nil
        }
        return descriptor
    }

    #if os(macOS)
    private static func isSystemVarAlias(in root: Int32) -> Bool {
        var metadata = stat()
        guard fstatat(root, "var", &metadata, AT_SYMLINK_NOFOLLOW) == 0,
              metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK), metadata.st_uid == 0 else { return false }
        var target = [CChar](repeating: 0, count: 32)
        let count = target.withUnsafeMutableBufferPointer { buffer -> Int in
            guard let bytes = buffer.baseAddress else { return -1 }
            return readlinkat(root, "var", bytes, buffer.count)
        }
        guard count > 0, count < target.count else { return false }
        let destination = target.prefix(count).map { UInt8(bitPattern: $0) }
        return destination.elementsEqual("private/var".utf8) || destination.elementsEqual("/private/var".utf8)
    }
    #endif

    private func messageFileDirectoryIsCurrent(_ parent: Int32) -> Bool {
        guard let current = Self.openOwnedDirectory(directory) else { return false }
        defer { _ = close(current) }
        var opened = stat()
        var named = stat()
        return fstat(parent, &opened) == 0 && fstat(current, &named) == 0
            && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
    }

    private func messageFileMetadata(_ descriptor: Int32, name: String, in parent: Int32) -> stat? {
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0,
              name.withCString({ fstatat(parent, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              named.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              opened.st_uid == geteuid(), opened.st_mode & 0o022 == 0,
              opened.st_nlink == 1, named.st_nlink == 1,
              sameMessageFile(opened, named) else { return nil }
        return opened
    }

    private func sameMessageFile(_ a: stat, _ b: stat) -> Bool {
        guard a.st_dev == b.st_dev, a.st_ino == b.st_ino, a.st_size == b.st_size else { return false }
        #if canImport(Darwin)
        return a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        #else
        return a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec
            && a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec
        #endif
    }

    private func imageFile(at path: String) -> URL? {
        let name = ChatAttachments.attachmentBasename(path)
        let file = directory.appendingPathComponent(name)
        let stem = (name as NSString).deletingPathExtension
        guard file.path.utf8.elementsEqual(path.utf8), UUID(uuidString: stem) != nil,
              ChatAttachments.isRenderableImageName(name) else { return nil }
        return file
    }

    private func checkDirectory() throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw MacAttachmentFileError.unavailableStore }
    }

    private func write(_ data: Data, to url: URL) throws {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) } ?? -1
        }
        guard descriptor >= 0 else { throw MacAttachmentFileError.unavailableStore }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
