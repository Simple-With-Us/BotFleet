import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct NativePairedFileSubmission: Sendable {
    let file: NativePairedTextFile
    let listener: NativeApprovalAuthorization
}

/// A planned filename, with no side effects until the bot has claimed the
/// exact prompt in SQLite. The caller never supplies a local path.
struct NativePairedFileCommit: Sendable {
    let directory: URL
    let botID: String
    let authorization: NativeApprovalAuthorization
    let listener: NativeApprovalAuthorization
    let admission = NativeApprovalAuthorization()
    let file: NativePairedTextFile
    private let name = UUID().uuidString.lowercased() + ".txt"

    init(directory: URL, botID: String, authorization: NativeApprovalAuthorization, submission: NativePairedFileSubmission) {
        self.directory = directory
        self.botID = botID
        self.authorization = authorization
        self.listener = submission.listener
        self.file = submission.file
    }

    private var path: String { directory.appendingPathComponent(name).path }

    func compose(_ text: String) -> String {
        ChatAttachments.composeMessage(text: text, attachments: [.init(kind: .file, path: path)])
    }

    func matches(prompt: String, messageID: String, threadID: String) -> Bool {
        var row = Message(id: messageID, role: .user, kind: .text, at: 0)
        row.text = prompt
        return ConversationAttachment(threadID: threadID, message: row, path: path) != nil
    }

    func matchesReplay(prior: MessageRecord, text: String) -> Bool {
        let documents = DocumentFeedbackAttachment.referenced(in: prior.content)
        guard documents.count == 1, let document = documents.first,
              ConversationAttachment.mime(for: document.name) == "text/plain",
              document.path.utf8.elementsEqual(directory.appendingPathComponent(document.name).path.utf8) else {
            return false
        }
        let stored = ChatAttachments.composeMessage(text: text, attachments: [.init(kind: .file, path: document.path)])
        return prior.content.utf8.elementsEqual(stored.utf8)
    }

    /// The caller holds a write transaction. Create the private file only
    /// after a new insert, and fence the final commit against revocation.
    func persistAndCommit(_ commit: () throws -> Void) throws {
        let refused = NativeCompanionChat.Failure.unavailable
        guard authorization.isAuthorized, listener.isAuthorized, admission.isAuthorized,
              directory.lastPathComponent == "attachments",
              let root = NativeMacChatAttachmentStore.openOwnedDirectory(directory.deletingLastPathComponent())
        else { throw refused }
        defer { _ = close(root) }
        guard mkdirat(root, "attachments", mode_t(0o700)) == 0 || errno == EEXIST,
              let parent = NativeMacChatAttachmentStore.openOwnedDirectory(directory) else { throw refused }
        defer { _ = close(parent) }
        let descriptor = name.withCString {
            openat(parent, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw refused }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var committed = false
        defer {
            if !committed, isCurrentFile(parent: parent, descriptor: descriptor) {
                _ = name.withCString { unlinkat(parent, $0, 0) }
            }
            try? handle.close()
        }
        try Task.checkCancellation()
        do {
            try handle.write(contentsOf: file.data)
            try handle.synchronize()
        } catch {
            // A failed attachment write is recoverable after SQL rollback.
            // Reserve the dispatcher's persistence failure for database errors.
            throw refused
        }
        // Flush the new directory entries where the volume supports it.
        for directoryFD in [parent, root] {
            guard fsync(directoryFD) == 0 || errno == EINVAL || errno == ENOTSUP else { throw refused }
        }
        guard let current = NativeMacChatAttachmentStore.openOwnedDirectory(directory) else { throw refused }
        defer { _ = close(current) }
        guard isCurrentFile(parent: current, descriptor: descriptor) else { throw refused }
        var result: Result<Void, Error>?
        guard NativeApprovalAuthorization.whileAuthorized([authorization, listener, admission], {
            result = Result {
                try Task.checkCancellation()
                try commit()
            }
        }), let result else { throw refused }
        try result.get()
        committed = true
    }

    private func isCurrentFile(parent: Int32, descriptor: Int32) -> Bool {
        var opened = stat()
        var named = stat()
        return fstat(descriptor, &opened) == 0
            && name.withCString { fstatat(parent, $0, &named, AT_SYMLINK_NOFOLLOW) } == 0
            && opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            && opened.st_nlink == 1 && named.st_nlink == 1
            && named.st_ino == opened.st_ino && named.st_dev == opened.st_dev
    }
}
