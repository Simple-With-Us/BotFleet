import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A paired send carries only validated UTF-8 bytes from one selected text file.
public struct NativePairedTextFile: Sendable {
    public static let maxBytes = 131_072
    // The host chooses the path. Reserve space for its escaped attribute
    // (up to six bytes per path byte), tag and separators in the stored prompt.
    static let markerBudget = 8 * 1024
    static let maxCaptionBytes = CompanionFieldLimits.messageContent - markerBudget
    public let data: Data

    public init?(data: Data) {
        guard data.count <= Self.maxBytes, (try? DocumentFeedbackAttachment.decodeText(data)) != nil else { return nil }
        self.data = data
    }

    public init?(selection: PendingChatAttachment) {
        let name = selection.name
        guard selection.kind == .file, !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains) else { return nil }
        let isPlainText = ChatAttachments.normalizeMIME(selection.mime) == "text/plain"
            && (name as NSString).pathExtension.lowercased() == "txt"
        guard isPlainText || ChatAttachments.isSourceFile(named: name) else { return nil }
        self.init(data: selection.data)
    }

    /// Reads the selected file while the caller holds its security scope.
    public static func readSelectedFile(at fileURL: URL) throws -> Data {
        try readSelectedFile(at: fileURL, afterRead: {})
    }

    // The test seam lets a fixture replace the named file before revalidation.
    static func readSelectedFile(at fileURL: URL, afterRead: () throws -> Void) throws -> Data {
        guard fileURL.isFileURL, !fileURL.path.utf8.contains(0),
              fileURL.host == nil || fileURL.host == "" || fileURL.host == "localhost" else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let original = fileURL.path
        guard original.hasPrefix("/"), !original.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw CocoaError(.fileReadUnknown)
        }
        #if canImport(Darwin)
        // The security grant can cover just the leaf. Do not require directory
        // read grants for its ancestors. The kernel refuses links at every
        // component, including on the final named check after the read.
        var selected = fileURL
        if original.hasPrefix("/var/"), NativeMacChatAttachmentStore.isSystemVarAlias() {
            selected = URL(fileURLWithPath: "/private" + original)
        }
        let parent = AT_FDCWD
        let statFlags = AT_SYMLINK_NOFOLLOW_ANY
        let openFlags = O_NOFOLLOW_ANY
        #else
        let directory = fileURL.deletingLastPathComponent()
        guard let parent = NativeMacChatAttachmentStore.openOwnedDirectory(directory) else { throw CocoaError(.fileReadUnknown) }
        defer { _ = close(parent) }
        let statFlags = AT_SYMLINK_NOFOLLOW
        let openFlags = O_NOFOLLOW
        #endif
        func read(_ path: UnsafePointer<CChar>) throws -> Data {
            var listed = stat()
            guard fstatat(parent, path, &listed, statFlags) == 0, isSingleRegularFile(listed) else {
                throw CocoaError(.fileReadUnknown)
            }
            guard listed.st_size <= off_t(maxBytes) else { throw CocoaError(.fileReadTooLarge) }

            let descriptor = openat(parent, path, O_RDONLY | openFlags | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
            defer { _ = close(descriptor) }
            var opened = stat()
            guard fstat(descriptor, &opened) == 0, isSameFile(opened, as: listed) else {
                throw CocoaError(.fileReadUnknown)
            }

            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            let limit = maxBytes + 1
            var data = Data()
            while data.count < limit, let chunk = try handle.read(upToCount: limit - data.count), !chunk.isEmpty {
                data.append(chunk)
            }
            guard data.count <= maxBytes else { throw CocoaError(.fileReadTooLarge) }

            try afterRead()
            var current = stat()
            var named = stat()
            guard data.count == Int(opened.st_size),
                  fstat(descriptor, &current) == 0, isSameFile(current, as: opened),
                  fstatat(parent, path, &named, statFlags) == 0, isSameFile(named, as: opened) else {
                throw CocoaError(.fileReadUnknown)
            }
            #if !canImport(Darwin)
            guard let currentParent = NativeMacChatAttachmentStore.openOwnedDirectory(directory) else { throw CocoaError(.fileReadUnknown) }
            defer { _ = close(currentParent) }
            guard fstatat(currentParent, path, &named, statFlags) == 0, isSameFile(named, as: opened) else {
                throw CocoaError(.fileReadUnknown)
            }
            #endif
            return data
        }
        #if canImport(Darwin)
        return try selected.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadUnknown) }
            return try read(path)
        }
        #else
        return try fileURL.lastPathComponent.withCString { try read($0) }
        #endif
    }

    private static func isSingleRegularFile(_ info: stat) -> Bool {
        info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1 && info.st_size >= 0
    }

    private static func isSameFile(_ current: stat, as original: stat) -> Bool {
        guard isSingleRegularFile(current), current.st_dev == original.st_dev, current.st_ino == original.st_ino,
              current.st_size == original.st_size else { return false }
        #if canImport(Darwin)
        return current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec
            && current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec
            && current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec
            && current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
        #else
        return current.st_mtim.tv_sec == original.st_mtim.tv_sec && current.st_mtim.tv_nsec == original.st_mtim.tv_nsec
            && current.st_ctim.tv_sec == original.st_ctim.tv_sec && current.st_ctim.tv_nsec == original.st_ctim.tv_nsec
        #endif
    }
}

enum NativePairedTextFileInputError: LocalizedError {
    case invalidPrompt
    case promptTooLong
    case requestTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidPrompt: "Enter a message to send with this text file."
        case .promptTooLong: "The message is too long to send with this text file."
        case .requestTooLarge: "This message and text file are too large to send together."
        }
    }
}
