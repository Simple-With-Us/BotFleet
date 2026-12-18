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
        #expect(store.containsImagePath(imagePath))
        #expect(!store.containsImagePath(filePath))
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
        #expect(!store.containsImagePath(unrelated.path))
        #expect(!store.containsImagePath("/api/attachments/\(name)"))
        #expect(!store.containsImagePath("\(directory.path)/../attachments/\(name)"))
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

    @Test func aRefusedBatchCreatesNoFilesAndKeepsTheOriginalPathOutOfThePrompt() async throws {
        let base = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = base.appendingPathComponent("attachments", isDirectory: true)
        let store = NativeMacChatAttachmentStore(directory: directory)
        let picked = base.appendingPathComponent("Selected Picture.png")
        try png.write(to: picked)
        let accepted = try await MacSelectedAttachment.load(picked, copyContext: "fixture/attached")
        #expect(accepted.localSource?.path(in: "fixture/attached") == picked.path)
        let refused = PendingChatAttachment(name: "empty.txt", mime: "text/plain", data: Data())
        await #expect(throws: MacAttachmentFileError.self) { _ = try await store.save([accepted, refused]) }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let batch = try await store.save([accepted])
        #expect(batch.attachments.count == 1)
        let prompt = ChatAttachments.composeMessage(text: "Review this", attachments: batch.attachments)
        #expect(!prompt.contains(picked.path))
        #expect(!prompt.contains(picked.lastPathComponent))
        #expect(ChatAttachments.split(prompt).images.count == 1)
    }

    private func streamingMessageFile(in base: URL) async throws -> (
        store: NativeMacChatAttachmentStore, saved: URL, message: Message, bytes: Data
    ) {
        let directory = base.appendingPathComponent("attachments", isDirectory: true)
        let store = NativeMacChatAttachmentStore(directory: directory)
        let bytes = Data(repeating: 65, count: 512 * 1_024)
            + Data(repeating: 66, count: 512 * 1_024) + Data([67, 68, 69])
        let batch = try await store.save([PendingChatAttachment(name: "report.txt", mime: "text/plain", data: bytes)])
        let attached = try #require(batch.attachments.first)
        let saved = URL(fileURLWithPath: attached.path)
        var message = Message(id: "message-a", role: .bot, kind: .text, at: 1)
        message.text = ChatAttachments.composeMessage(
            text: "Report", attachments: [.init(kind: .file, path: "/api/attachments/\(saved.lastPathComponent)")]
        )
        return (store, saved, message, bytes)
    }

    @Test @MainActor func messageFileReportsPartialProgressAndReturnsExactBytes() async throws {
        let base = try fixtureDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try await streamingMessageFile(in: base)
        var samples: [(received: Int, total: Int)] = []

        let result = try await fixture.store.messageFile(
            named: fixture.saved.lastPathComponent, threadId: "thread-a", referencedBy: fixture.message
        ) { received, total in
            samples.append((received, total))
        }

        #expect(result?.data == fixture.bytes)
        #expect(result?.mime == "text/plain")
        #expect(samples.map(\.received) == [0, 512 * 1_024, 1_024 * 1_024])
        #expect(samples.allSatisfy { $0.total == fixture.bytes.count })
    }

    @Test @MainActor func messageFileCancellationStopsAfterFirstPartialSample() async throws {
        let base = try fixtureDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try await streamingMessageFile(in: base)
        var samples: [Int] = []

        let download = Task {
            try await fixture.store.messageFile(
                named: fixture.saved.lastPathComponent, threadId: "thread-a", referencedBy: fixture.message
            ) { received, _ in
                samples.append(received)
                if received > 0 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }

        await #expect(throws: CancellationError.self) { _ = try await download.value }
        #expect(samples == [0, 512 * 1_024])
    }

    @Test @MainActor func messageFileRejectsAReplacementDuringPartialProgress() async throws {
        let base = try fixtureDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try await streamingMessageFile(in: base)
        let replacement = Data(repeating: 90, count: fixture.bytes.count)
        var replaced = false

        let result = try await fixture.store.messageFile(
            named: fixture.saved.lastPathComponent, threadId: "thread-a", referencedBy: fixture.message
        ) { received, _ in
            guard received > 0, !replaced else { return }
            do {
                try replacement.write(to: fixture.saved, options: .atomic)
                replaced = true
            } catch {
                Issue.record("Could not replace the attachment fixture: \(error)")
            }
        }

        #expect(replaced)
        #expect(try Data(contentsOf: fixture.saved) == replacement)
        #expect(result == nil)
    }

    @Test func messageFilesRejectLinksNonregularFilesAndOverLimitData() async throws {
        let base = try fixtureDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let files = FileManager.default
        let directory = base.appendingPathComponent("real/attachments", isDirectory: true)
        let store = NativeMacChatAttachmentStore(directory: directory)
        let bytes = Data("Owned attachment".utf8)
        let batch = try await store.save([PendingChatAttachment(name: "report.txt", mime: "text/plain", data: bytes)])
        let attached = try #require(batch.attachments.first)
        let saved = URL(fileURLWithPath: attached.path)
        let name = saved.lastPathComponent
        let markerPath = "/api/attachments/\(name)"
        var message = Message(id: "message-a", role: .bot, kind: .text, at: 1)
        message.text = ChatAttachments.composeMessage(
            text: "Report", attachments: [.init(kind: .file, path: markerPath)]
        )
        try #require(ConversationAttachment(threadID: "thread-a", message: message, path: markerPath) != nil)
        #expect(try await store.messageFile(named: name, threadId: "thread-a", referencedBy: message)?.data == bytes)
        #if os(macOS)
        let path = directory.path
        let alias = path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : "/private" + path
        if path.hasPrefix("/var/") || path.hasPrefix("/private/var/") {
            let otherSpelling = NativeMacChatAttachmentStore(directory: URL(fileURLWithPath: alias, isDirectory: true))
            #expect(try await otherSpelling.messageFile(named: name, threadId: "thread-a", referencedBy: message)?.data == bytes)
        }
        #endif

        let hardLink = base.appendingPathComponent("hard-link")
        try files.linkItem(at: saved, to: hardLink)
        #expect(try await store.messageFile(named: name, threadId: "thread-a", referencedBy: message) == nil)
        try files.removeItem(at: hardLink)
        #expect(try await store.messageFile(named: name, threadId: "thread-a", referencedBy: message)?.data == bytes)

        let directoryLink = base.appendingPathComponent("directory-link", isDirectory: true)
        try files.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
        let replacedDirectory = NativeMacChatAttachmentStore(directory: directoryLink)
        #expect(try await replacedDirectory.messageFile(named: name, threadId: "thread-a", referencedBy: message) == nil)
        let ancestorLink = base.appendingPathComponent("ancestor-link", isDirectory: true)
        try files.createSymbolicLink(at: ancestorLink, withDestinationURL: directory.deletingLastPathComponent())
        let replacedAncestor = NativeMacChatAttachmentStore(directory: ancestorLink.appendingPathComponent("attachments"))
        #expect(try await replacedAncestor.messageFile(named: name, threadId: "thread-a", referencedBy: message) == nil)

        let fileHandle = try FileHandle(forWritingTo: saved)
        try fileHandle.truncate(atOffset: UInt64(ChatAttachments.fileMaxBytes) + 1)
        try fileHandle.close()
        #expect(try await store.messageFile(named: name, threadId: "thread-a", referencedBy: message) == nil)

        let outside = base.appendingPathComponent("outside.txt")
        try bytes.write(to: outside)
        try files.removeItem(at: saved)
        try files.createSymbolicLink(at: saved, withDestinationURL: outside)
        #expect(try await store.messageFile(named: name, threadId: "thread-a", referencedBy: message) == nil)
        try files.removeItem(at: saved)
        try files.createDirectory(at: saved, withIntermediateDirectories: false)
        #expect(try await store.messageFile(named: name, threadId: "thread-a", referencedBy: message) == nil)
    }
}
