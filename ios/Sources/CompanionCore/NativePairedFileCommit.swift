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

/// The host chooses the filename.  The paired client supplies only the bytes.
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

    /// The caller owns these descriptors until the claim is committed or refused.
    struct Prepared: Sendable {
        fileprivate let plan: NativePairedFileCommit
        fileprivate let parent: FileHandle
        fileprivate let handle: FileHandle

        func finish(keepingFile: Bool) {
            if !keepingFile, plan.isCurrentFile(parent: parent.fileDescriptor, descriptor: handle.fileDescriptor) {
                _ = plan.name.withCString { unlinkat(parent.fileDescriptor, $0, 0) }
            }
            try? handle.close()
            try? parent.close()
        }

        /// Only the final identity check and the synchronous commit require
        /// both SQLite ownership and the live admission fences.
        func commit(_ commit: () throws -> Void) throws {
            let refused = NativeCompanionChat.Failure.unavailable
            guard let current = NativeMacChatAttachmentStore.openOwnedDirectory(plan.directory) else { throw refused }
            defer { _ = close(current) }
            var result: Result<Void, Error>?
            guard NativeApprovalAuthorization.whileAuthorized([plan.authorization, plan.listener, plan.admission], {
                result = Result {
                    try Task.checkCancellation()
                    guard plan.isCurrentFile(parent: current, descriptor: handle.fileDescriptor) else { throw refused }
                    try commit()
                }
            }), let result else { throw refused }
            try result.get()
        }
    }

    /// Keep writes and storage barriers off the database actor and outside
    /// any SQLite transaction.  The file has no readable message reference yet.
    @concurrent func prepare(beforeSync: (@Sendable () async -> Void)?) async throws -> Prepared {
        let refused = NativeCompanionChat.Failure.unavailable
        try Task.checkCancellation()
        guard authorization.isAuthorized, listener.isAuthorized, admission.isAuthorized,
              directory.lastPathComponent == "attachments",
              let root = NativeMacChatAttachmentStore.openOwnedDirectory(directory.deletingLastPathComponent())
        else { throw refused }
        defer { _ = close(root) }
        guard mkdirat(root, "attachments", mode_t(0o700)) == 0 || errno == EEXIST,
              let parent = NativeMacChatAttachmentStore.openOwnedDirectory(directory) else { throw refused }
        let descriptor = name.withCString {
            openat(parent, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else {
            _ = close(parent)
            throw refused
        }
        let prepared = Prepared(
            plan: self, parent: FileHandle(fileDescriptor: parent, closeOnDealloc: true),
            handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        )
        var handedOff = false
        defer { if !handedOff { prepared.finish(keepingFile: false) } }
        try Task.checkCancellation()
        guard isCurrentFile(parent: parent, descriptor: descriptor) else { throw refused }
        do { try prepared.handle.write(contentsOf: file.data) } catch { throw refused }
        await beforeSync?()
        try Task.checkCancellation()
        guard authorization.isAuthorized, listener.isAuthorized, admission.isAuthorized else { throw refused }
        do { try prepared.handle.synchronize() } catch { throw refused }
        for directoryFD in [parent, root] {
            guard fsync(directoryFD) == 0 || errno == EINVAL || errno == ENOTSUP else { throw refused }
        }
        try Task.checkCancellation()
        handedOff = true
        return prepared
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
