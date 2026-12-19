import Foundation
import Testing
@testable import CompanionCore

struct NativeRoomReplyTests {
    private let requestID = "9a7ce8c4-6220-4731-9c2a-138a9cf68344"

    @Test("A typed room reply is scoped to its exact member and contiguous branch")
    func typedRoomReplyUsesExactSenderAndBranch() throws {
        let (room, state, source) = try fixture()
        let index = NativeMessageReply.Index(room: room, state: state)

        let reply = try #require(index.target(for: source))
        #expect(reply.sourceID == source.id)
        #expect(reply.leafID == "leaf")
        #expect(reply.isCurrent(room: room, state: state))

        let request = try #require(NativeMacReplyRequest(
            reply: reply, text: "Continue from here", requestID: requestID
        ))
        #expect(request.requestID == requestID)
        #expect(request.text == "Continue from here")

        var reordered = state
        var tiedLeaf = try #require(reordered.messages[room.threadId]?.last)
        tiedLeaf.at = source.at
        reordered.messages[room.threadId]?[3] = source
        reordered.messages[room.threadId]?[2] = tiedLeaf
        #expect(reply.isCurrent(room: room, state: reordered))
        tiedLeaf.at = 0
        reordered.messages[room.threadId]?[2] = tiedLeaf
        #expect(reply.isCurrent(room: room, state: reordered))

        var foreignSender = source
        foreignSender.from = Sender(botId: "outside", name: "Outside", color: "#000000")
        var changed = state
        changed.messages[room.threadId]?[2] = foreignSender
        #expect(!reply.isCurrent(room: room, state: changed))
        #expect(NativeMessageReply.Index(room: room, state: changed).target(for: foreignSender) == nil)

        var missingSender = source
        missingSender.from = nil
        changed = state
        changed.messages[room.threadId]?[2] = missingSender
        #expect(NativeMessageReply.Index(room: room, state: changed).target(for: missingSender) == nil)
    }

    @Test("Room replies require a unique idle non-DM room with no pending card")
    func unavailableRoomsAndDuplicateOwnershipBlockReply() throws {
        let (room, initial, source) = try fixture()
        let changes: [(inout Room) -> Void] = [
            { $0.supportsScopedMessagePins = nil },
            { $0.dm = true },
            { $0.working = true }
        ]
        for mutate in changes {
            var changedRoom = room
            mutate(&changedRoom)
            #expect(NativeMessageReply.Index(room: changedRoom, state: initial).target(for: source) == nil)
        }

        var changed = initial
        changed.rooms.append(room)
        #expect(NativeMessageReply.Index(room: room, state: changed).target(for: source) == nil)

        changed = initial
        var pending = Message(id: "pending", role: .bot, kind: .options, at: 5)
        pending.card = OptionCard(title: "Approval", subtitle: "Choose", options: ["Allow"], requestId: "approval")
        pending.parentId = "leaf"
        changed.messages[room.threadId, default: []].append(pending)
        #expect(NativeMessageReply.Index(room: room, state: changed).target(for: source) == nil)

        changed = initial
        changed.rooms[0].memberIds = ["bot-a", "bot-b"]
        #expect(NativeMessageReply.Index(room: room, state: changed).target(for: source) == nil)
    }

    @Test("Room reply anchors invalidate on source edits, branch changes, and recipient changes")
    func currentRoomReplyTracksSourceLeafAndRecipient() throws {
        let (room, initial, source) = try fixture()
        let reply = try #require(NativeMessageReply.Index(room: room, state: initial).target(for: source))

        var changed = initial
        var edited = source
        edited.text = "Edited source"
        changed.messages[room.threadId]?[2] = edited
        #expect(!reply.isCurrent(room: room, state: changed))

        changed = initial
        var replacedLeaf = changed.messages[room.threadId]![3]
        replacedLeaf.id = "replacement-leaf"
        replacedLeaf.parentId = source.id
        changed.messages[room.threadId]?[3] = replacedLeaf
        #expect(!reply.isCurrent(room: room, state: changed))

        changed = initial
        var brokenBranch = changed.messages[room.threadId]![1]
        brokenBranch.parentId = "missing-parent"
        changed.messages[room.threadId]?[1] = brokenBranch
        #expect(NativeMessageReply.Index(room: room, state: changed).target(for: source) == nil)

        changed = initial
        changed.rooms[0].memberIds = ["bot-a", "bot-b"]
        #expect(!reply.isCurrent(room: changed.rooms[0], state: changed))

        var renamed = room
        renamed.name = "A room with a new name"
        changed = initial
        changed.rooms[0] = renamed
        #expect(reply.isCurrent(room: renamed, state: changed))
    }

    private func fixture() throws -> (Room, CompanionState, Message) {
        let room = Room(
            id: "room-a", threadId: "thread-room-a", name: "Room A",
            memberIds: ["bot-b", "bot-a"], defaultResponder: .init(kind: "everyone"),
            bulletin: "", unread: false, createdAt: 1,
            supportsScopedMessagePins: true
        )
        let bots = try ["bot-a", "bot-b"].map { id in
            try JSONDecoder().decode(Bot.self, from: Data("""
                {"id":"\(id)","threadId":"thread-\(id)","name":"\(id)","title":"Assistant","description":"","notifications":false,"color":"#3366ff","unread":false,"createdAt":1,"modelSelection":{"instanceId":"claude","model":"sonnet"}}
                """.utf8))
        }
        var root = Message(id: "root", role: .user, kind: .text, at: 1)
        root.text = "Root"
        var middle = Message(id: "middle", role: .bot, kind: .text, at: 2)
        middle.text = "Middle"
        middle.parentId = root.id
        var source = Message(id: "source", role: .bot, kind: .text, at: 3)
        source.text = "Quoted room message"
        source.from = Sender(botId: "bot-a", name: "bot-a", color: "#3366ff")
        source.parentId = middle.id
        var leaf = Message(id: "leaf", role: .user, kind: .text, at: 4)
        leaf.text = "Latest room message"
        middle.from = Sender(botId: "bot-b", name: "bot-b", color: "#3366ff")
        leaf.parentId = source.id

        var state = CompanionState()
        state.hydrate(Fleet(bots: bots, groups: [room], usesChronologicalTranscript: true))
        state.messages[room.threadId] = [root, middle, source, leaf]
        return (room, state, source)
    }
}
