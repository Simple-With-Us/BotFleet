import Foundation
import Testing
@testable import CompanionCore

struct NativeMacChatAttachmentTests {
    private let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])

    private func fixtureDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func picksOnlyRegularFilesWithinTheExistingCeiling() async throws {
        let base = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("notes.txt")
        let data = Data("hello from the selected file".utf8)
        try data.write(to: source)
        let selected = try await MacSelectedAttachment.load(source)
        #expect(selected.name == "notes.txt")
        #expect(selected.mime == "text/plain")
        #expect(selected.data == data)

        let link = base.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        await #expect(throws: MacAttachmentFileError.self) { _ = try await MacSelectedAttachment.load(link) }
        await #expect(throws: MacAttachmentFileError.self) { _ = try await MacSelectedAttachment.load(base) }
        let large = base.appendingPathComponent("large.png")
        try Data().write(to: large)
        let file = try FileHandle(forWritingTo: large)
        try file.truncate(atOffset: UInt64(ChatAttachments.imageMaxBytes) + 1)
        try file.close()
        await #expect(throws: MacAttachmentFileError.self) { _ = try await MacSelectedAttachment.load(large) }
    }

    @Test func storesGeneratedPrivateFilesAndKeepsThePromptContract() async throws {
        let base = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = base.appendingPathComponent("attachments", isDirectory: true)
        let store = NativeMacChatAttachmentStore(directory: directory)
        let image = PendingChatAttachment(name: "picture.png", mime: "image/png", data: png)
        let script = PendingChatAttachment(name: "../../original.command", mime: "application/octet-stream", data: Data("ordinary bytes".utf8))
        let imageBatch = try await store.save([image])
        let fileBatch = try await store.save([script])
        let imagePath = try #require(imageBatch.attachments.first?.path)
        let filePath = try #require(fileBatch.attachments.first?.path)
        #expect(imagePath.hasSuffix(".png"))
        #expect(filePath.hasSuffix(".bin"))
        for path in [imagePath, filePath] {
            let url = URL(fileURLWithPath: path)
            #expect(url.deletingLastPathComponent().path == directory.path)
            #expect(UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil)
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: filePath)) == script.data)
        let prompt = ChatAttachments.composeMessage(text: "Review these", attachments: imageBatch.attachments + fileBatch.attachments)
        let attached = ChatAttachments.split(prompt)
        #expect(attached.display == "Review these")
        #expect(attached.images == [imagePath])
        #expect(attached.files == [filePath])
        #expect(try await store.imageData(at: imagePath) == png)
        await store.discard(fileBatch)
        #expect(!FileManager.default.fileExists(atPath: filePath))
        #expect(try await store.imageData(at: imagePath) == png)
    }

    @Test func neverFollowsAnImageOrDirectoryLink() async throws {
        let base = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = base.appendingPathComponent("attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let store = NativeMacChatAttachmentStore(directory: directory)
        let name = "\(UUID().uuidString).png"
        let unrelated = base.appendingPathComponent(name)
        try png.write(to: unrelated)
        #expect(try await store.imageData(at: unrelated.path) == nil)
        #expect(try await store.imageData(at: name) == nil)
        let link = directory.appendingPathComponent(name)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unrelated)
        await #expect(throws: MacAttachmentFileError.self) { _ = try await store.imageData(at: link.path) }
        #expect(try Data(contentsOf: unrelated) == png)

        let linkedDirectory = base.appendingPathComponent("linked-attachments", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: directory)
        let linkedStore = NativeMacChatAttachmentStore(directory: linkedDirectory)
        await #expect(throws: MacAttachmentFileError.self) {
            _ = try await linkedStore.save([PendingChatAttachment(name: "picture.png", mime: "image/png", data: png)])
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [name])
    }

    @Test func refusalLeavesTheDraftRetryableAndOldImportsCannotFollowTheNextDraft() async throws {
        let base = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = base.appendingPathComponent("attachments", isDirectory: true)
        let store = NativeMacChatAttachmentStore(directory: directory)
        var shelf = MacComposerAttachmentShelf<String>()
        let ticket = shelf.ticket(for: "local/conversation")
        let accepted = PendingChatAttachment(name: "picture.png", mime: "image/png", data: png)
        let refused = PendingChatAttachment(name: "empty.txt", mime: "text/plain", data: Data())
        #expect(shelf.append(accepted, for: ticket))
        #expect(shelf.append(refused, for: ticket))
        let first = shelf.submission(for: ticket.scope)
        await #expect(throws: MacAttachmentFileError.self) { _ = try await store.save(first.attachments) }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(shelf.matches(first))
        shelf.remove(refused, in: ticket.scope)
        #expect(!shelf.matches(first))
        let retry = shelf.submission(for: ticket.scope)
        let batch = try await store.save(retry.attachments)
        #expect(batch.attachments.count == 1)
        shelf.accept(retry)
        #expect(!shelf.matches(retry))
        #expect(!shelf.append(accepted, for: ticket))
    }

    @Test func shelvesNeverLeakAcrossHostsThreadsOrReplacedDrafts() {
        var shelf = MacComposerAttachmentShelf<String>()
        let attachment = PendingChatAttachment(name: "picture.png", mime: "image/png", data: png)
        let original = shelf.ticket(for: "local/bot-a/task-a")
        #expect(shelf.append(attachment, for: original))
        #expect(shelf.attachments(in: "local/bot-a/task-b").isEmpty)
        #expect(shelf.attachments(in: "server/bot-a/task-a").isEmpty)
        let outdated = shelf.submission(for: original.scope)
        shelf.restore([attachment], in: original.scope)
        let current = shelf.submission(for: original.scope)
        #expect(!shelf.matches(outdated))
        shelf.accept(outdated)
        #expect(shelf.matches(current))
        shelf.removeAll()
        _ = shelf.ticket(for: original.scope)
        #expect(!shelf.append(attachment, for: original))
        #expect(shelf.attachments(in: original.scope).isEmpty)
    }
}
