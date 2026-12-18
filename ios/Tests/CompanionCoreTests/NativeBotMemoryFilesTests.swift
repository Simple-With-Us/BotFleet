#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

final class NativeBotMemoryFilesTests: XCTestCase {
    private let botID = "bot-a"
    private let threadID = "thread-a"

    func testStoreRejectsSaveAfterArchiveOrReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = root.appendingPathComponent("workspaces/bot-a")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseService(path: root.appendingPathComponent("fixture.sqlite").path)
        let json = """
        {"id":"bot-a","threadId":"thread-a","name":"Ava","title":"Assistant","description":"",
         "notifications":false,"color":"#3366ff","unread":false,"createdAt":1,
         "modelSelection":{"instanceId":"claude","model":"sonnet"}}
        """
        let bot = try JSONDecoder().decode(Bot.self, from: Data(json.utf8))
        try await database.upsertBot(.init(id: bot.id, name: bot.name, threadId: bot.threadId, createdAt: 1, rawJSON: json))
        try await database.upsertThread(.init(id: bot.threadId, title: bot.name, botId: bot.id, createdAt: 1, updatedAt: 1))
        let empty = try await database.readBotMemory(for: bot)
        let saved = try await database.saveBotMemory(for: bot, original: empty, text: "Original")
        for (thread, raw) in [
            (bot.threadId, json.replacingOccurrences(of: "\"unread\":false", with: "\"unread\":false,\"hidden\":true")),
            ("thread-b", json.replacingOccurrences(of: "thread-a", with: "thread-b")),
            (bot.threadId, json.replacingOccurrences(of: "\"createdAt\":1", with: "\"createdAt\":2"))
        ] {
            try await database.upsertBot(.init(id: bot.id, name: bot.name, threadId: thread, createdAt: 1, rawJSON: raw))
            do {
                _ = try await database.saveBotMemory(for: bot, original: saved, text: "Wrong target")
                XCTFail("The stale editor wrote a different bot profile")
            } catch NativeBotMemoryError.changed {}
            XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("MEMORY.md")), Data("Original".utf8))
        }
    }

    func testMissingWorkspaceCanBeEditedBeforeTheFirstTurn() throws {
        try withFixture(createWorkspace: false) { root, workspace in
            try FileManager.default.removeItem(at: workspace.deletingLastPathComponent())
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let empty = try files.read()
            XCTAssertFalse(empty.exists)
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.deletingLastPathComponent().path))
            XCTAssertTrue(try files.save(original: empty, text: "First note").exists)
            let attributes = try FileManager.default.attributesOfItem(atPath: workspace.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        }
    }

    func testRefreshAcceptsAnotherBotsFirstSaveAndPinsTheSharedParent() throws {
        try withFixture(createWorkspace: false) { root, workspace in
            let parent = workspace.deletingLastPathComponent()
            try FileManager.default.removeItem(at: parent)
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let original = try files.read()
            let other = NativeBotMemoryFiles(dataDirectory: root, botID: "other", threadID: "other-thread")
            _ = try other.save(original: other.read(), text: "Other note")
            let refreshed = try original.refreshingTopics(from: files.read())
            XCTAssertFalse(refreshed.exists)
            XCTAssertTrue(refreshed.topics.isEmpty)
            XCTAssertThrowsError(try refreshed.refreshingTopics(from: original))
            try FileManager.default.moveItem(at: parent, to: root.appendingPathComponent("prior"))
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            XCTAssertThrowsError(try refreshed.refreshingTopics(from: files.read()))
            XCTAssertThrowsError(try files.save(original: refreshed, text: "Replaced parent"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))
        }
    }

    func testRefreshAfterParentCreationSupportsFirstSaveButCannotAdoptAnotherWriter() throws {
        try withFixture(createWorkspace: false) { root, workspace in
            let parent = workspace.deletingLastPathComponent()
            try FileManager.default.removeItem(at: parent)
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let empty = try files.read()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            let refreshed = try empty.refreshingTopics(from: files.read())
            let saved = try files.save(original: refreshed, text: "First note")
            XCTAssertEqual(try files.read().text, "First note")
            XCTAssertThrowsError(try empty.refreshingTopics(from: saved))
        }
    }

    func testRemovedWorkspaceReportsAConflictForTopicAndSave() throws {
        for removeParent in [false, true] {
            try withFixture { root, workspace in
                let memory = workspace.appendingPathComponent("memory")
                try FileManager.default.createDirectory(at: memory, withIntermediateDirectories: false)
                try Data("topic".utf8).write(to: memory.appendingPathComponent("topic.md"))
                let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
                let snapshot = try files.read()
                let topic = try XCTUnwrap(snapshot.topics.first)
                try FileManager.default.removeItem(at: removeParent ? workspace.deletingLastPathComponent() : workspace)
                XCTAssertThrowsError(try files.readTopic(snapshot: snapshot, topic: topic)) {
                    guard case NativeBotMemoryError.changed = $0 else { return XCTFail("Expected a topic conflict") }
                }
                XCTAssertThrowsError(try files.save(original: snapshot, text: "Stale edit")) {
                    guard case NativeBotMemoryError.changed = $0 else { return XCTFail("Expected a save conflict") }
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))
            }
        }
    }

    func testFailedFirstSaveCanRetryWithTheSameSnapshot() throws {
        try withFixture(createWorkspace: false) { root, workspace in
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let empty = try files.read()
            XCTAssertThrowsError(try files.save(original: empty, text: "Draft") { throw CancellationError() })
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: workspace.deletingLastPathComponent().path).isEmpty)
            let saved = try files.save(original: empty, text: "Retry")
            XCTAssertEqual(saved.text, "Retry")
            XCTAssertEqual(try files.read().text, saved.text)
        }
    }

    func testTopicLimitIsDistinctFromMemoryLength() throws {
        try withFixture { root, workspace in
            let folder = workspace.appendingPathComponent("memory")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for number in 0...1024 {
                try Data().write(to: folder.appendingPathComponent("topic-\(number).md"))
            }
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            XCTAssertThrowsError(try files.read()) {
                guard case NativeBotMemoryError.tooManyTopics = $0 else { return XCTFail("Expected the topic limit") }
            }
        }
    }

    func testAnEmptyReadCannotAdoptAnotherWritersWorkspace() throws {
        try withFixture(createWorkspace: false) { root, workspace in
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let empty = try files.read()
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))
            let other = NativeBotMemoryFiles(dataDirectory: root, botID: "bot-b", threadID: threadID)
            XCTAssertThrowsError(try other.save(original: empty, text: "Wrong bot"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.deletingLastPathComponent()
                .appendingPathComponent("bot-b").path))
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
            XCTAssertThrowsError(try files.save(original: empty, text: "Stale edit")) {
                guard case NativeBotMemoryError.changed = $0 else { return XCTFail("Expected a workspace conflict") }
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: workspace.path).isEmpty)
            let current = try files.read()
            XCTAssertTrue(try files.save(original: current, text: "Reviewed edit").exists)
        }
    }

    func testMissingWorkspaceSaveRejectsAReplacedParent() throws {
        try withFixture(createWorkspace: false) { root, workspace in
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let empty = try files.read()
            let parent = workspace.deletingLastPathComponent()
            try FileManager.default.moveItem(at: parent, to: root.appendingPathComponent("original-parent"))
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            XCTAssertThrowsError(try files.save(original: empty, text: "Different workspace"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))
        }
    }

    func testConflictingWriterWinsAtTheCommitBoundary() throws {
        try withFixture { root, workspace in
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let main = workspace.appendingPathComponent("MEMORY.md")
            for value in ["First creator", "Replaced file", "Changed in place"] {
                let snapshot = try files.read()
                XCTAssertThrowsError(try files.save(original: snapshot, text: "Edited") {
                    try Data(value.utf8).write(to: main, options: value == "Changed in place" ? [] : .atomic)
                })
                XCTAssertEqual(try files.read().text, value)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workspace.path), ["MEMORY.md"])
            }
        }
    }

    func testRefreshingTopicsDoesNotOverwriteAnExternalMemoryEdit() throws {
        try withFixture { root, workspace in
            let folder = workspace.appendingPathComponent("memory")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let topic = folder.appendingPathComponent("plans.md")
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            try Data("Original".utf8).write(to: topic)
            let original = try files.read()
            try Data("Changed topic".utf8).write(to: topic)
            try Data("Changed memory".utf8).write(to: workspace.appendingPathComponent("MEMORY.md"))
            let refreshed = try original.refreshingTopics(from: files.read())
            XCTAssertEqual(try files.readTopic(snapshot: refreshed, topic: XCTUnwrap(refreshed.topics.first)), "Changed topic")
            XCTAssertThrowsError(try files.save(original: refreshed, text: "My draft"))
            XCTAssertEqual(try files.read().text, "Changed memory")
        }
    }

    func testAbsentMemoryStartsEmptyAndSavesExactUTF8() throws {
        try withFixture { root, workspace in
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let absent = try files.read()
            XCTAssertFalse(absent.exists)
            XCTAssertEqual(absent.text, "")
            XCTAssertTrue(absent.topics.isEmpty)

            let text = "Café 🐈\nSecond line\n"
            let saved = try files.save(original: absent, text: text)
            XCTAssertTrue(saved.exists)
            XCTAssertEqual(saved.text, text)
            XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("MEMORY.md")), Data(text.utf8))
            XCTAssertEqual(try files.read().text, text)
        }
    }

    func testStaleSnapshotRejectsExternalEditIncludingCanonicalEquivalentText() throws {
        try withFixture { root, workspace in
            let memoryURL = workspace.appendingPathComponent("MEMORY.md")
            try Data("café".utf8).write(to: memoryURL)
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let original = try files.read()
            try Data("other".utf8).write(to: memoryURL)
            XCTAssertThrowsError(try files.save(original: original, text: "replacement"))

            try Data("é".decomposedStringWithCanonicalMapping.utf8).write(to: memoryURL)
            let canonicallyEquivalentSnapshot = try files.read()
            XCTAssertEqual(canonicallyEquivalentSnapshot.text, "é".decomposedStringWithCanonicalMapping)
            try Data("é".precomposedStringWithCanonicalMapping.utf8).write(to: memoryURL)
            XCTAssertThrowsError(try files.save(original: canonicallyEquivalentSnapshot, text: "replacement"))
        }
    }

    func testMemoryIsLimitedTo256KiB() throws {
        try withFixture { root, workspace in
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let absent = try files.read()
            let maximum = String(repeating: "a", count: 256 * 1024)
            let saved = try files.save(original: absent, text: maximum)
            XCTAssertEqual(saved.text.utf8.count, 256 * 1024)
            XCTAssertThrowsError(try files.save(original: saved, text: maximum + "a"))
            try Data(repeating: 0x61, count: 256 * 1024 + 1)
                .write(to: workspace.appendingPathComponent("MEMORY.md"))
            XCTAssertThrowsError(try files.read()) {
                guard case NativeBotMemoryError.tooLarge = $0 else { return XCTFail("Expected the size limit") }
            }
        }
    }

    func testSnapshotCannotBeUsedAcrossBotsOrThreads() throws {
        try withFixture { root, _ in
            let source = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let original = try source.read()
            let otherBot = NativeBotMemoryFiles(dataDirectory: root, botID: "bot-b", threadID: threadID)
            let otherThread = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: "thread-b")
            XCTAssertThrowsError(try otherBot.save(original: original, text: "wrong bot"))
            XCTAssertThrowsError(try otherThread.save(original: original, text: "wrong thread"))
        }
    }

    func testWorkspaceAndMemorySymlinksAreDenied() throws {
        try withFixture(createWorkspace: false) { root, _ in
            let outside = root.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            let linkedWorkspace = root.appendingPathComponent("workspaces/bot-a", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: linkedWorkspace, withDestinationURL: outside)
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            XCTAssertThrowsError(try files.read())
        }

        try withFixture { root, workspace in
            let outsideMemory = root.appendingPathComponent("outside-memory.md")
            try Data("outside".utf8).write(to: outsideMemory)
            try FileManager.default.createSymbolicLink(
                at: workspace.appendingPathComponent("MEMORY.md"),
                withDestinationURL: outsideMemory
            )
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            XCTAssertThrowsError(try files.read())
        }
    }

    func testHardLinkedMemoryAndTopicFilesAreDenied() throws {
        try withFixture { root, workspace in
            let external = root.appendingPathComponent("external.md")
            try Data("linked".utf8).write(to: external)
            try FileManager.default.linkItem(at: external, to: workspace.appendingPathComponent("MEMORY.md"))
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            XCTAssertThrowsError(try files.read())
        }

        try withFixture { root, workspace in
            let memoryDirectory = workspace.appendingPathComponent("memory", isDirectory: true)
            try FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: false)
            let external = root.appendingPathComponent("topic.md")
            try Data("topic".utf8).write(to: external)
            try FileManager.default.linkItem(at: external, to: memoryDirectory.appendingPathComponent("linked.md"))
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            XCTAssertThrowsError(try files.read())
        }
    }

    func testTopicsAreSortedAndIncludeOnlyReadSafeRegularMarkdownFiles() throws {
        try withFixture { root, workspace in
            let memoryDirectory = workspace.appendingPathComponent("memory", isDirectory: true)
            try FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: false)
            try Data("second".utf8).write(to: memoryDirectory.appendingPathComponent("zeta topic.md"))
            try Data("first".utf8).write(to: memoryDirectory.appendingPathComponent("Alpha.md"))
            try Data("ignore".utf8).write(to: memoryDirectory.appendingPathComponent("notes.txt"))
            try Data("ignore".utf8).write(to: memoryDirectory.appendingPathComponent("hidden.md.tmp"))
            try FileManager.default.createDirectory(
                at: memoryDirectory.appendingPathComponent("folder.md"),
                withIntermediateDirectories: false
            )

            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let snapshot = try files.read()
            XCTAssertEqual(snapshot.topics.map(\.name), ["Alpha.md", "zeta topic.md"])
            XCTAssertEqual(snapshot.topics.map(\.bytes), [5, 6])
            XCTAssertEqual(try files.readTopic(snapshot: snapshot, topic: snapshot.topics[0]), "first")
        }
    }

    func testUnchangedTopicCanBeReadAndReplacementAfterListingIsRejected() throws {
        try withFixture { root, workspace in
            let memoryDirectory = workspace.appendingPathComponent("memory", isDirectory: true)
            try FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: false)
            let topicURL = memoryDirectory.appendingPathComponent("plans.md")
            try Data("original topic".utf8).write(to: topicURL)
            let files = NativeBotMemoryFiles(dataDirectory: root, botID: botID, threadID: threadID)
            let snapshot = try files.read()
            let topic = try XCTUnwrap(snapshot.topics.first)
            XCTAssertEqual(try files.readTopic(snapshot: snapshot, topic: topic), "original topic")
            try Data("replacement topic".utf8).write(to: topicURL)
            XCTAssertThrowsError(try files.readTopic(snapshot: snapshot, topic: topic))
        }
    }

    private func withFixture(
        createWorkspace: Bool = true,
        _ body: (URL, URL) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NativeBotMemoryFilesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspaces/\(botID)", isDirectory: true)
        if createWorkspace {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        } else {
            try FileManager.default.createDirectory(
                at: workspace.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        try body(root, workspace)
    }
}
#endif
