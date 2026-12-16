import Foundation
import Testing
@testable import CompanionCore

struct MacChatFilesTests {
    private let name = "6ed0427d-39d9-4bab-9ad5-49a6c38fc624.pdf"
    private let connection = MacChatFileConnection(generation: UUID(), host: .nativeThisMac)

    @Test func includesRetainedBotChatsAndRejectsSharedOrAmbiguousOwnership() throws {
        var editor = try bot(id: "editor", thread: "main", name: "Editor")
        editor.tasks = [
            .init(threadId: "main", title: "Main", createdAt: 1),
            .init(threadId: "retained", title: "Planning", createdAt: 2, archivedAt: 3),
            .init(threadId: "shared", title: "Shared", createdAt: 3),
            .init(threadId: "room-thread", title: "Room", createdAt: 4),
        ]
        let reviewer = try bot(id: "reviewer", thread: "shared", name: "Reviewer")
        let room = try JSONDecoder().decode(Room.self, from: Data(#"""
        {"id":"room","threadId":"room-thread","name":"Room","memberIds":[],
        "defaultResponder":{"kind":"mentions"},"bulletin":"","unread":false,"createdAt":1}
        """#.utf8))
        let authorized = MacChatFileConversation.authorized(bots: [editor, reviewer], rooms: [room], connection: connection)

        #expect(authorized.map(\.target.threadId) == ["retained", "main"])
        #expect(authorized.allSatisfy { $0.botID == "editor" && connection.owns($0.target) })
        let reconnected = MacChatFileConnection(generation: UUID(), host: connection.host)
        #expect(authorized.allSatisfy { !reconnected.owns($0.target) })
        let origin = try #require(URL(string: "https://fixture.invalid"))
        let foreign = MacChatFileConnection(generation: connection.generation, host: .thisMac(origin: origin))
        #expect(authorized.allSatisfy { !foreign.owns($0.target) })
    }

    @Test func searchesAcrossBotsWhileKeepingTheSameFileInDifferentMessagesDistinct() throws {
        let first = try bot(id: "editor", thread: "one", name: "Editor")
        let second = try bot(id: "reviewer", thread: "two", name: "Reviewer")
        let conversations = MacChatFileConversation.authorized(bots: [first, second], rooms: [], connection: connection)
        let editor = try #require(conversations.first { $0.botID == first.id })
        let reviewer = try #require(conversations.first { $0.botID == second.id })
        let path = "/data/attachments/\(name)"
        let row = message(id: "same-id", text: """
        The budget appendix is ready.
        <attached-file path="\(path)" />
        <attached-file path="\(path)" />
        """)
        let firstItems = MacChatFileItem.referenced(in: row, conversation: editor)
        let secondItems = MacChatFileItem.referenced(in: row, conversation: reviewer)
        let file = try #require(firstItems.first)

        #expect(firstItems.count == 1)
        #expect(secondItems.first?.id != file.id)
        #expect(file.filename == name)
        #expect(file.matches(query: "editor budget PDF", conversation: editor))
        #expect(!file.matches(query: "reviewer", conversation: editor))
        #expect(!file.matches(query: "", conversation: reviewer))
        #expect(!file.isStillReferenced(in: [row], conversation: reviewer))
    }

    @Test func requiresTheExactStoredOccurrenceAndRefusesQueuedOrUnregisteredPaths() throws {
        let editor = try bot(id: "editor", thread: "one", name: "Editor")
        let conversation = try #require(
            MacChatFileConversation.authorized(bots: [editor], rooms: [], connection: connection).first
        )
        let row = message(id: "original", text: """
        <attached-file path="/data/attachments/\(name)" />
        <attached-file path="https://example.invalid/attachments/\(name)" />
        <attached-file path="/data/../attachments/\(name)" />
        <attached-file path="/data/workspaces/\(name)" />
        <attached-file path="/data/attachments/other.pdf" />
        """)
        let items = MacChatFileItem.referenced(in: row, conversation: conversation)
        let file = try #require(items.first)
        #expect(items.count == 1)
        #expect(file.isStillReferenced(in: [row], conversation: conversation))
        #expect(!file.isStillReferenced(in: [row, row], conversation: conversation))

        let replacement = message(id: row.id, text: #"<attached-file path="/other/attachments/\#(name)" />"#)
        #expect(!file.isStillReferenced(in: [replacement], conversation: conversation))
        var queued = row
        queued.queued = true
        #expect(MacChatFileItem.referenced(in: queued, conversation: conversation).isEmpty)
        queued.queued = nil
        queued.queueId = queued.id
        #expect(MacChatFileItem.referenced(in: queued, conversation: conversation).isEmpty)
    }

    private func bot(id: String, thread: String, name: String) throws -> Bot {
        let url = try #require(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        var bot = try #require(JSONDecoder().decode(Fleet.self, from: Data(contentsOf: url)).bots.first)
        bot.id = id
        bot.threadId = thread
        bot.name = name
        bot.tasks = []
        return bot
    }

    private func message(id: String, text: String) -> Message {
        var row = Message(id: id, role: .user, kind: .text, at: 1)
        row.text = text
        return row
    }
}
