#if os(macOS)
import Foundation
import Testing
@testable import CompanionCore

struct NativeDesktopRoomServiceTests {
    @Test func creationAndSharedContext() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        let room = try await fixture.service.createRoom(.init(name: "  ", memberIds: ["b", "a", "b"],
            cwd: "", bulletin: "  Use the demo plan.  ", defaultResponder: .init(kind: "everyone")))
        #expect(room.name == "Ada Two & co.")
        #expect(room.memberIds == ["b", "a"])
        #expect(try await fixture.database.loadNativeRoom(id: room.id)?.threadId == room.threadId)
        let frames = try await fixture.send("hello", room: room)
        let messages = frames.compactMap { frame -> Message? in
            guard case .message(_, let message) = frame else { return nil }
            return message
        }
        #expect(messages.compactMap(\.text) == ["hello", "Reply from b", "Reply from a"])
        #expect(messages.compactMap(\.from?.botId) == ["b", "a"])
        let inputs = await fixture.engine.inputs
        #expect(inputs.map(\.botId) == ["b", "a"])
        #expect(inputs.allSatisfy { $0.threadId != room.threadId && $0.resumeSessionId == nil })
        #expect(Set(inputs.map(\.threadId)).count == 2)
        #expect(inputs.last?.prompt.contains("Ada Two: Reply from b") == true)
        #expect(inputs.allSatisfy { $0.prompt.contains("Use the demo plan.") })
        #expect(inputs.allSatisfy { $0.environment["FIXTURE_BOT"] == $0.botId })
        #expect(inputs.allSatisfy { $0.workingDirectory?.hasSuffix("/" + $0.botId) == true })
        let roomRows = try await fixture.database.loadMessages(forThread: room.threadId)
        #expect(roomRows.map(\.content) == messages.compactMap(\.text))
        #expect(try await fixture.database.loadThread(id: room.threadId)?.botId == nil)
        for input in inputs {
            #expect(try await fixture.database.loadThread(id: input.threadId) == nil)
            #expect(try await fixture.database.loadMessages(forThread: "main-" + input.botId).isEmpty)
        }
    }

    @Test func pairedRoomHistoryMasksOnlyAssistantTextAndKeepsAttribution() async throws {
        let sample = "npm_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let suffix = " and the ordinary reply stays visible."
        let plain = "The Room reply reported " + sample + suffix
        let masked = "The Room reply reported «redacted \(sample.utf16.count) chars»" + suffix
        let fixture = try await Fixture.make(replies: ["a": plain])
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "member", botId: "a"))
        let paired = try await fixture.service.send(
            roomId: room.id, threadId: room.threadId, text: "Paired question", userMessageId: "paired-room-redaction-fixture"
        )
        for await _ in paired.frames {}
        _ = try await fixture.send("Desktop question", room: room)

        let rows = try await fixture.database.loadAllMessages(forThread: room.threadId)
        let replies = rows.filter { $0.role == "assistant" }
        #expect(replies.map(\.content) == [masked, plain])
        #expect(replies.compactMap(NativeDesktopFleetSource.message).compactMap(\.from?.botId) == ["a", "a"])
        #expect(rows.filter { $0.role == "user" }.map(\.content) == ["Paired question", "Desktop question"])
    }

    @Test func roomStoresTheCompletedRouteForEachSpeaker() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        let backup = RoomFixtureEngine(engineId: "room-backup", hold: false, replies: ["a": "Backup reply"])
        await fixture.coordinator.registerDriver(backup)
        await fixture.coordinator.setFallbackChain(forBot: "a", engineIds: [fixture.engine.engineId, backup.engineId])
        await fixture.engine.rejectForQuota(botId: "a")
        let room = try await fixture.room(.init(kind: "everyone"))
        let frames = try await fixture.send("hello", room: room)
        let settled = frames.compactMap { frame -> Message? in
            guard case .message(_, let message) = frame, message.role == .bot else { return nil }
            return message
        }
        #expect(settled.map(\.from?.botId) == ["a", "b"])
        #expect(settled.first?.dispatchedModel == nil)
        #expect(settled.first?.replyTiming?.attempts == 2)
        #expect(settled.last?.replyTiming?.attempts == 1)
        #expect(settled.last?.replyTiming?.firstTextMS != nil)
        #expect(settled.last?.replyTiming?.reportedOutputTokens == nil)
        #expect(settled.last?.dispatchedModel?.instanceId == fixture.engine.engineId)
        #expect(settled.last?.dispatchedModel?.model == "fixture")

        let rows = try await fixture.database.loadAllMessages(forThread: room.threadId)
        let replies = rows.filter { $0.role == "assistant" }
        #expect(replies.map(\.content) == ["Backup reply", "Reply from b"])
        let fallbackReply = try #require(replies.first)
        let primaryReply = try #require(replies.last)
        #expect(fallbackReply.model == nil)
        #expect(StoredTranscriptMessage(fallbackReply).metadata["modelSelection"] == nil)
        #expect(primaryReply.model == "fixture")
        #expect(StoredTranscriptMessage(primaryReply).metadata["modelSelection"] as? [String: String] == [
            "instanceId": fixture.engine.engineId, "model": "fixture",
        ])
        let backupInputs = await backup.inputs
        #expect(backupInputs.count == 1)
        #expect(backupInputs.first?.modelId == nil)
    }

    @Test func pairedRoomReplaysOnceWithOrderedNativeAttribution() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        try await fixture.registerBot(id: "node", name: "Legacy Member")
        let room = try await fixture.service.createRoom(.init(
            name: "Paired", memberIds: ["b", "node", "a"], cwd: "", bulletin: "",
            defaultResponder: .init(kind: "everyone")
        ))
        let destination = NativeCompanionChat.Destination.room(id: room.id, threadId: room.threadId)
        let broker = fixture.pairedBroker()
        let events = await broker.events()
        async let first = broker.submit(destination, text: " hello ", requestID: "one-round", deviceID: "phone-fixture")
        async let second = broker.submit(destination, text: "hello", requestID: "one-round", deviceID: "phone-fixture")
        let (accepted, repeated) = try await (first, second)
        #expect(accepted == repeated)
        #expect(try await fixture.database.loadMessage(id: accepted.messageId)?.content == "hello")

        let settled = try await settledRoomEvents(events, destination: destination)
        let messages = settled.compactMap { event -> Message? in
            guard case .frame(.message(let id, let message)) = event, id == room.threadId else { return nil }
            return message
        }
        #expect(messages.filter { $0.role != .system }.compactMap(\.text) == ["hello", "Reply from b", "Reply from a"])
        #expect(messages.compactMap(\.from?.botId) == ["b", "a"])
        #expect(await fixture.engine.inputs.map(\.botId) == ["b", "a"])
        #expect(await fixture.engineSwitch.owner(for: "node") == .nodeHarness)
        let terminal = try #require(settled.indices.last(where: {
            if case .frame(.runtime(let event)) = settled[$0] { return event.type == "turn.completed" }
            return false
        }))
        #expect(terminal == settled.count - 2)
        let before = try await fixture.database.loadAllMessages(forThread: room.threadId)
        let reopened = fixture.pairedBroker()
        let durable = try await reopened.submit(destination, text: "hello", requestID: "one-round", deviceID: "phone-fixture")
        #expect(durable == accepted)
        await #expect(throws: NativeCompanionChat.Failure.conflict) {
            _ = try await reopened.submit(destination, text: "changed", requestID: "one-round", deviceID: "phone-fixture")
        }
        await #expect(throws: EngineDriverError.protocolError(
            code: "duplicate_user_message_id", message: "The message ID is already in use"
        )) {
            _ = try await fixture.service.send(
                roomId: room.id, threadId: room.threadId, text: "changed", userMessageId: accepted.messageId
            )
        }
        #expect(try await fixture.database.loadAllMessages(forThread: room.threadId) == before)
        #expect(await fixture.engine.inputs.count == 2)
    }

    @Test func pairedRoomRejectsLegacyAliasesAndWrongTypedThread() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        let room = try await fixture.room(nil)
        let other = try await fixture.room(nil)
        func saveLegacy(id: String, threadId: String, declaredId: String? = nil) async throws {
            var legacy = room
            legacy.id = declaredId ?? id
            legacy.threadId = threadId
            try await fixture.database.upsertRoom(.init(
                id: id, name: legacy.name, threadId: threadId, createdAt: 1,
                rawJSON: String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
            ))
        }
        try await saveLegacy(id: "aliases-native-thread", threadId: room.threadId)
        try await fixture.database.upsertThread(ThreadRecord(id: "legacy-thread", title: "Legacy"))
        try await saveLegacy(id: room.id, threadId: "legacy-thread")
        try await saveLegacy(id: "wrong-json-id", threadId: "legacy-thread", declaredId: "mismatched")
        try await saveLegacy(id: "standalone-legacy", threadId: "legacy-thread")
        let broker = fixture.pairedBroker()
        for destination: NativeCompanionChat.Destination in [
            .room(id: "aliases-native-thread", threadId: room.threadId),
            .room(id: room.id, threadId: "legacy-thread"),
            .room(id: "wrong-json-id", threadId: "legacy-thread"),
            .room(id: room.id, threadId: other.threadId),
        ] {
            await #expect(throws: NativeCompanionChat.Failure.missingConversation) {
                _ = try await broker.submit(destination, text: "do not run", requestID: "rejected", deviceID: "phone-fixture")
            }
        }
        await #expect(throws: NativeCompanionChat.Failure.unavailable) {
            _ = try await broker.submit(.room(id: "standalone-legacy", threadId: "legacy-thread"),
                                        text: "do not run", requestID: "legacy", deviceID: "phone-fixture")
        }
        #expect(try await fixture.database.loadAllMessages(forThread: room.threadId).isEmpty)
        #expect(try await fixture.database.loadAllMessages(forThread: "legacy-thread").isEmpty)
        #expect(await fixture.engine.inputs.isEmpty)
    }

    @Test("An edit cannot redirect a prepared phone or Mac send to the new audience")
    func roomEditsFencePreparedSubmissions() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        try await fixture.addNativeBot(id: "c", name: "Chris")
        let bots = try await NativeDesktopFleetSource(database: fixture.database).snapshot().fleet.bots
        let b = try #require(bots.first { $0.id == "b" })
        let c = try #require(bots.first { $0.id == "c" })
        #expect(await fixture.service.isAvailableMember(c))
        var unregistered = c
        unregistered.id = "unregistered"
        #expect(await fixture.service.isAvailableMember(unregistered) == false)
        var wrongThread = c
        wrongThread.threadId = "other"
        #expect(await fixture.service.isAvailableMember(wrongThread) == false)
        var hidden = b
        hidden.hidden = true
        var off = c
        off.off = true
        let available = await fixture.service.availableMembers([hidden, c, wrongThread, unregistered, off, b])
        #expect(available.map(\.id) == ["c", "b"])
        let committed = try await fixture.service.changeMembers(room, members: [b, c])
        let updated = try #require(try await fixture.database.loadNativeRoom(id: room.id))
        #expect(committed.hasSameNativeAudience(as: updated))
        #expect(updated.memberIds == ["b", "c"])
        await #expect(throws: NativeRoomOrganizationError.membershipChanged) {
            _ = try await fixture.service.send(
                roomId: room.id, threadId: room.threadId, text: "Earlier phone draft",
                userMessageId: "stale-phone", expectedRoom: room
            )
        }
        await #expect(throws: NativeRoomOrganizationError.membershipChanged) {
            _ = try await fixture.service.sendFromMacWindow(
                roomId: room.id, threadId: room.threadId, text: "Earlier window draft",
                foreground: NativeForegroundChatActivity(), expectedRoom: room
            )
        }
        #expect(try await fixture.database.loadAllMessages(forThread: room.threadId).isEmpty)
        #expect(await fixture.engine.inputs.isEmpty)
        let fresh = try await fixture.service.send(
            roomId: room.id, threadId: room.threadId, text: "New message",
            userMessageId: "fresh-phone", expectedRoom: committed
        )
        for await _ in fresh.frames {}
        #expect(await fixture.engine.inputs.map(\.botId) == ["b", "c"])
    }

    @Test("A changed bulletin invalidates prepared sends and only the new lead gets the next message")
    func roomEditsUpdateTheActualProviderPrompt() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        let bots = try await NativeDesktopFleetSource(database: fixture.database).snapshot().fleet.bots
        let a = try #require(bots.first { $0.id == "a" })
        let b = try #require(bots.first { $0.id == "b" })
        let brief = "Check all three invoices."
        try await fixture.service.changeMembers(room, members: [a, b], bulletin: brief)
        await #expect(throws: NativeRoomOrganizationError.membershipChanged) {
            _ = try await fixture.service.send(
                roomId: room.id, threadId: room.threadId, text: "Stale request",
                userMessageId: "old-brief", expectedRoom: room
            )
        }
        let changed = try #require(try await fixture.database.loadNativeRoom(id: room.id))
        try await fixture.service.changeMembers(changed, members: [a, b], responder: .init(kind: "member", botId: "b"))
        let fresh = try #require(try await fixture.database.loadNativeRoom(id: room.id))
        _ = try await fixture.send("Review this batch", room: fresh)
        let inputs = await fixture.engine.inputs
        #expect(inputs.map(\.botId) == ["b"])
        #expect(inputs.first?.prompt.contains(brief) == true)
        #expect(inputs.first?.prompt.contains("Stale request") == false)
    }

    @Test("Edits are refused throughout a phone round, including cancellation cleanup")
    func membershipWaitsForRoomDrain() async throws {
        let fixture = try await Fixture.make(holdEngine: true)
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        let bots = try await NativeDesktopFleetSource(database: fixture.database).snapshot().fleet.bots
        let b = try #require(bots.first { $0.id == "b" })
        let turn = try await fixture.service.send(
            roomId: room.id, threadId: room.threadId, text: "Pause",
            userMessageId: "held-phone", expectedRoom: room
        )
        try await waitUntil { await fixture.engine.inputs.count == 1 }
        await #expect(throws: NativeRoomOrganizationError.busy) {
            try await fixture.service.changeMembers(room, members: [b])
        }
        await fixture.engine.holdNextCancellation()
        let drain = Task { await turn.cancelAndDrain() }
        try await waitUntil { await fixture.engine.cancellationWaiting }
        await #expect(throws: NativeRoomOrganizationError.busy) {
            try await fixture.service.changeMembers(room, members: [b])
        }
        await fixture.engine.releaseCancellation()
        await drain.value
        try await fixture.service.changeMembers(room, members: [b])
        #expect(try await fixture.database.loadNativeRoom(id: room.id)?.memberIds == ["b"])
    }

    @Test func pairedRoomStopWaitsForExactRoundAndRejectsStaleStops() async throws {
        let fixture = try await Fixture.make(holdEngine: true)
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        let destination = NativeCompanionChat.Destination.room(id: room.id, threadId: room.threadId)
        let broker = fixture.pairedBroker()
        let stream = await broker.events()
        let first = try await broker.submit(destination, text: "hold one", requestID: "stop-one", deviceID: "phone-fixture")
        let original = try #require(await broker.generation(for: destination))
        try await waitUntil { await fixture.engine.inputs.count == 1 }
        #expect(await broker.interrupt(.room(id: room.id, threadId: "wrong-thread"), generation: original) == false)
        await fixture.service.stopCompanion(roomId: room.id, threadId: "wrong-thread", userMessageId: first.messageId)
        #expect(await fixture.engine.cancelled.isEmpty)

        await fixture.engine.holdNextCancellation()
        let stopping = Task { await broker.interrupt(destination, generation: original) }
        try await waitUntil { await fixture.engine.cancellationWaiting }
        #expect(await broker.activeDestinations() == [destination])
        await #expect(throws: NativeCompanionChat.Failure.busy) {
            _ = try await broker.submit(destination, text: "too soon", requestID: "too-soon", deviceID: "phone-fixture")
        }
        await fixture.engine.releaseCancellation()
        #expect(await stopping.value)
        let stopped = try await settledRoomEvents(stream, destination: destination)
        #expect(stopped.contains {
            if case .frame(.runtime(let event)) = $0 { return event.type == "turn.aborted" }
            return false
        })

        let replacement = try await broker.submit(destination, text: "hold two", requestID: "stop-two", deviceID: "phone-fixture")
        let current = try #require(await broker.generation(for: destination))
        try await waitUntil { await fixture.engine.inputs.count == 2 }
        let providerIDs = await fixture.engine.inputs.map(\.threadId)
        #expect(await broker.interrupt(destination, generation: original) == false)
        await fixture.service.stopCompanion(roomId: room.id, threadId: room.threadId, userMessageId: first.messageId)
        #expect(await fixture.engine.cancelled == [providerIDs[0]])
        #expect(await broker.interrupt(destination, generation: current))
        #expect(await fixture.engine.cancelled == providerIDs)
        #expect(try await fixture.database.loadAllMessages(forThread: room.threadId).map(\.id) == [
            first.messageId, replacement.messageId,
        ])
    }

    private func settledRoomEvents(
        _ stream: AsyncStream<NativeCompanionChat.Event>, destination: NativeCompanionChat.Destination
    ) async throws -> [NativeCompanionChat.Event] {
        try await withThrowingTaskGroup(of: [NativeCompanionChat.Event].self) { group in
            group.addTask {
                var events: [NativeCompanionChat.Event] = []
                for await event in stream {
                    events.append(event)
                    if case .busy(let current, false) = event, current == destination { return events }
                }
                throw FixtureError.timedOut
            }
            group.addTask {
                try await Task.sleep(for: .seconds(4))
                throw FixtureError.timedOut
            }
            defer { group.cancelAll() }
            return try #require(try await group.next())
        }
    }

    @Test func responderPoliciesAndValidation() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        let mentions = try await fixture.room(.init(kind: "mentions"))
        _ = try await fixture.send("user@Ada then @AdaBottle", room: mentions)
        #expect(await fixture.engine.inputs.isEmpty)
        _ = try await fixture.send("@ADA TWO, then @Ada! and @Ada Two.", room: mentions)
        #expect(await fixture.engine.inputs.map(\.botId) == ["b", "a"])
        try await fixture.registerBot(id: "b", name: "Ada Two", off: true)
        _ = try await fixture.send("@everyone", room: mentions)
        let lead = try await fixture.room(.init(kind: "member", botId: "b"))
        _ = try await fixture.send("plain", room: lead)
        _ = try await fixture.send("@Ada", room: lead)
        try await fixture.registerBot(id: "a", name: "Ada", hidden: true)
        _ = try await fixture.send("@everyone @Ada", room: lead)
        #expect(await fixture.engine.inputs.map(\.botId) == ["b", "a", "a", "a"])
        let plain = try await fixture.room(nil)
        #expect(plain.defaultResponder == .init(kind: "member", botId: "a"))
        await #expect(throws: NativeDesktopRoomError.invalidResponder) {
            _ = try await fixture.room(.init(kind: "member", botId: "unlisted"))
        }
        await #expect(throws: NativeDesktopRoomError.invalidMembers) {
            _ = try await fixture.service.createRoom(.init(name: "Test", memberIds: ["missing"], cwd: "",
                                                           bulletin: "", defaultResponder: nil))
        }
        await #expect(throws: NativeDesktopRoomError.wrongThread) {
            _ = try await fixture.service.send(roomId: mentions.id, threadId: "main-a", text: "go")
        }
        await #expect(throws: NativeDesktopRoomError.folderOutsideWorkspace) {
            _ = try await fixture.service.createRoom(.init(name: "Escaped", memberIds: ["a"],
                cwd: fixture.base.path, bulletin: "", defaultResponder: nil))
        }
        let workspace = fixture.base.appendingPathComponent("workspaces/a").path
        let confined = try await fixture.service.createRoom(.init(name: "Confined", memberIds: ["a"],
            cwd: workspace, bulletin: "", defaultResponder: nil))
        #expect(confined.cwd == URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path)
    }

    @Test func olderRoomKeepsItsDefaultResponderAndHonorsExplicitMentions() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        let legacy = NativeDesktopChatService(
            database: fixture.database, executionContext: fixture.context,
            engineCoordinator: fixture.coordinator, engineSwitch: fixture.engineSwitch
        )
        let room = try await legacy.createRoom(name: "Existing Room", memberIds: ["a", "b"])
        #expect(room.defaultResponder == .init(kind: "agent", botId: "a"))

        _ = try await fixture.send("Send an update.", room: room)
        _ = try await fixture.send("@Ada Two, check the update.", room: room)
        try await fixture.registerBot(id: "a", name: "Ada", off: true)
        _ = try await fixture.send("Continue the update.", room: room)

        #expect(await fixture.engine.inputs.map(\.botId) == ["a", "b"])
    }

    @Test func botMentionsRunOnceInReplyOrderAndStopAfterOneHop() async throws {
        let fixture = try await Fixture.make(
            replies: ["a": "Check this, @Chloe @Chloe and @Ada.", "c": "Thanks, @Ada Two."])
        defer { fixture.clean() }
        try await fixture.addNativeBot(id: "c", name: "Chloe")
        let room = try await fixture.service.createRoom(.init(name: "Group", memberIds: ["a", "b", "c"],
            cwd: "", bulletin: "", defaultResponder: .init(kind: "everyone")))
        // C was already an initial target, and A mentions itself.  C goes
        // immediately after A and appears only once in the shared transcript.
        let frames = try await fixture.send("hello", room: room)
        let authors = frames.compactMap { frame -> String? in
            if case .message(_, let message) = frame { return message.from?.botId }
            return nil
        }
        #expect(authors == ["a", "c", "b"])

        // With only A directly addressed, C's attempt to summon B is hop two.
        _ = try await fixture.send("@Ada, begin", room: room)
        #expect(await fixture.engine.inputs.map(\.botId) == ["a", "c", "b", "a", "c"])
        try await fixture.registerBot(id: "c", name: "Chloe", off: true)
        _ = try await fixture.send("@Ada, begin", room: room)
        #expect(await fixture.engine.inputs.map(\.botId) == ["a", "c", "b", "a", "c", "a"])
    }

    @Test func stopAndExclusiveSpeaker() async throws {
        let fixture = try await Fixture.make(holdEngine: true)
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        let turn = try await fixture.service.send(roomId: room.id, threadId: room.threadId, text: "start")
        let consumer = Task { for await _ in turn.frames {} }
        try await waitUntil { await fixture.engine.inputs.count == 1 }
        let direct = NativeDesktopChatService(database: fixture.database, executionContext: fixture.context,
                                               engineCoordinator: fixture.coordinator, engineSwitch: fixture.engineSwitch)
        await #expect(throws: NativeDesktopChatError.turnAlreadyActive(threadId: "main-a")) {
            _ = try await direct.send(botId: "a", threadId: "main-a", text: "overlap")
        }
        await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: room.threadId)) {
            _ = try await direct.send(botId: "a", threadId: room.threadId, text: "private")
        }
        consumer.cancel()
        await consumer.value
        try await waitUntil { await fixture.engine.cancelled.count == 1 }
        await fixture.service.shutdownAndDrain()
        #expect(await fixture.engine.inputs.map(\.botId) == ["a"])
        #expect(try await fixture.database.loadMessages(forThread: room.threadId).map(\.content) == ["start"])
    }

    @Test func stopDrainsTheExactRoundBeforeImmediateResend() async throws {
        let fixture = try await Fixture.make(holdEngine: true)
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        let first = try await fixture.service.send(roomId: room.id, threadId: room.threadId, text: "first")
        try await waitUntil { await fixture.engine.inputs.count == 1 }
        await fixture.engine.holdNextCancellation()
        let resend = Task {
            await first.cancelAndDrain()
            return try await fixture.service.send(roomId: room.id, threadId: room.threadId, text: "second")
        }
        try await waitUntil { await fixture.engine.cancellationWaiting }
        await #expect(throws: NativeDesktopChatError.turnAlreadyActive(threadId: room.threadId)) {
            _ = try await fixture.service.send(roomId: room.id, threadId: room.threadId, text: "too soon")
        }
        await fixture.engine.releaseCancellation()
        let second = try await resend.value
        try await waitUntil { await fixture.engine.inputs.count == 2 }
        let ids = await fixture.engine.inputs.map(\.threadId)
        await first.cancelAndDrain()
        #expect(await fixture.engine.cancelled == [ids[0]])
        #expect(await fixture.coordinator.isTurnActive(threadId: ids[1]))
        await second.cancelAndDrain()
        #expect(await fixture.engine.cancelled == ids)
        #expect(try await fixture.database.loadMessages(forThread: room.threadId).map(\.content) == ["first", "second"])
    }

    @Test func aMemberSwitchedOffDuringPreparationNeverSpeaks() async throws {
        let credentials = RoomFixtureCredentials(pause: true)
        let fixture = try await Fixture.make(credentials: credentials)
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        let turn = try await fixture.service.send(roomId: room.id, threadId: room.threadId, text: "start")
        try await waitUntil { await credentials.waiting }
        try await fixture.registerBot(id: "a", name: "Ada", off: true)
        await credentials.release()
        for await _ in turn.frames {}
        #expect(await fixture.engine.inputs.map(\.botId) == ["b"])
    }

    @Test func aNodeOwnedMemberAndAnUnconfiguredEngineStayFenced() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.clean() }
        _ = try await fixture.engineSwitch.switchBackToNodeHarness(botId: "a")
        await fixture.coordinator.setFallbackChain(forBot: "b", engineIds: ["unregistered"])
        let room = try await fixture.room(.init(kind: "everyone"))
        let frames = try await fixture.send("hello", room: room)
        #expect(await fixture.engine.inputs.isEmpty)
        let reason = try #require(NativeDesktopChatError.runtimeNotNative(botId: "a").errorDescription)
        #expect(frames.contains {
            if case .message(_, let message) = $0 {
                return message.role == .system && message.text == "Ada: \(reason)"
            }
            return false
        })
    }

    @Test func stoppingDuringPreparationStartsNoEngine() async throws {
        let credentials = RoomFixtureCredentials(pause: true)
        let fixture = try await Fixture.make(credentials: credentials)
        defer { fixture.clean() }
        let room = try await fixture.room(.init(kind: "everyone"))
        let turn = try await fixture.service.send(roomId: room.id, threadId: room.threadId, text: "start")
        let consumer = Task { for await _ in turn.frames {} }
        try await waitUntil { await credentials.waiting }
        consumer.cancel()
        await consumer.value
        await credentials.release()
        await fixture.service.shutdownAndDrain()
        #expect(await fixture.engine.inputs.isEmpty)
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw FixtureError.timedOut
    }

    private enum FixtureError: Error { case timedOut }

    private struct Fixture {
        var base: URL
        var database: DatabaseService
        var engine: RoomFixtureEngine
        var context: MacExecutionContext
        var coordinator: EngineCoordinatorActor
        var engineSwitch: BotNativeEngineSwitchActor
        var service: NativeDesktopRoomService

        static func make(holdEngine: Bool = false, credentials: RoomFixtureCredentials = .init(), replies: [String: String] = [:]) async throws -> Self {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("room-test-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let db = try DatabaseService(path: base.appendingPathComponent("fixture.sqlite").path)
            let engine = RoomFixtureEngine(hold: holdEngine, replies: replies)
            let coordinator = EngineCoordinatorActor(drivers: [engine], dispatcher: TurnDispatcherActor(
                database: db, maxRetriesPerEngine: 0, requiresDurablePersistence: true))
            let context = MacExecutionContext(workspaceSource: DatabaseBotWorkspaceSource(
                database: db, workspacesRoot: base.appendingPathComponent("workspaces")), credentials: credentials)
            let engineSwitch = BotNativeEngineSwitchActor(database: db)
            let fixture = Self(base: base, database: db, engine: engine, context: context,
                coordinator: coordinator, engineSwitch: engineSwitch,
                service: NativeDesktopRoomService(database: db, engineCoordinator: coordinator,
                                                  executionContext: context, engineSwitch: engineSwitch))
            for (id, name) in [("a", "Ada"), ("b", "Ada Two")] {
                try await fixture.addNativeBot(id: id, name: name)
            }
            return fixture
        }

        func addNativeBot(id: String, name: String) async throws {
            let thread = ThreadRecord(id: "main-" + id, title: name, botId: id)
            try await registerBot(id: id, name: name)
            try await context.register(.init(id: id, threadId: thread.id, engineId: engine.engineId, modelId: "fixture"))
            await coordinator.setFallbackChain(forBot: id, engineIds: [engine.engineId])
            _ = try await engineSwitch.switchToNativeSwift(botId: id,
                historySnapshot: .init(botId: id, threads: [thread], messagesByThread: [:]))
        }

        func registerBot(id: String, name: String, off: Bool = false, hidden: Bool = false) async throws {
            let bot = Bot(id: id, threadId: "main-" + id, name: name, title: "Fixture", description: "",
                          notifications: false, color: "blue", unread: false,
                          modelSelection: .init(instanceId: engine.engineId, model: "fixture"),
                          createdAt: 1, hidden: hidden, off: off)
            let json = try JSONEncoder().encode(bot)
            try await database.upsertBot(.init(id: id, name: name, threadId: bot.threadId, createdAt: 1,
                                               rawJSON: String(decoding: json, as: UTF8.self)))
        }

        func pairedBroker() -> NativeCompanionChat {
            let service = self.service
            return NativeCompanionChat(database: database, roomTurns: .init(send: { room, text, messageId in
                try await service.send(roomId: room.id, threadId: room.threadId, text: text,
                                       userMessageId: messageId, expectedRoom: room).frames
            }, stop: { roomId, threadId, messageId in
                await service.stopCompanion(roomId: roomId, threadId: threadId, userMessageId: messageId)
            }), stop: { _, _ in }) { _, _, _, _ in
                Issue.record("A paired Room must never fall through to a bot")
                throw NativeCompanionChat.Failure.unavailable
            }
        }

        func room(_ responder: GroupResponder?) async throws -> Room {
            try await service.createRoom(.init(name: "Test", memberIds: ["a", "b"], cwd: "",
                                               bulletin: "", defaultResponder: responder))
        }

        func send(_ text: String, room: Room) async throws -> [Frame] {
            let turn = try await service.send(roomId: room.id, threadId: room.threadId, text: text)
            var frames: [Frame] = []
            for await frame in turn.frames { frames.append(frame) }
            return frames
        }

        func clean() { try? FileManager.default.removeItem(at: base) }
    }
}

private actor RoomFixtureEngine: EngineDriver {
    nonisolated let engineId: String
    private let hold: Bool
    private let replies: [String: String]
    private var quotaBots: Set<String> = []
    private var pending: [String: AsyncStream<TurnEvent>.Continuation] = [:]
    private(set) var inputs: [TurnInput] = []
    private(set) var cancelled: [String] = []

    init(engineId: String = "room-fixture", hold: Bool, replies: [String: String]) {
        self.engineId = engineId
        self.hold = hold
        self.replies = replies
    }

    func rejectForQuota(botId: String) { quotaBots.insert(botId) }

    func sendTurn(input: TurnInput) -> AsyncStream<TurnEvent> {
        inputs.append(input)
        let (stream, output) = AsyncStream<TurnEvent>.makeStream()
        if quotaBots.contains(input.botId) {
            output.yield(.error(code: "quota_exceeded", message: "Weekly usage limit reached"))
            output.finish()
            return stream
        }
        output.yield(.textDelta(replies[input.botId] ?? "Reply from " + input.botId))
        if hold { pending[input.threadId] = output }
        else {
            output.yield(.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil))
            output.finish()
        }
        return stream
    }

    private var shouldHoldCancellation = false
    private var cancellationGate: CheckedContinuation<Void, Never>?
    var cancellationWaiting: Bool { cancellationGate != nil }

    func holdNextCancellation() { shouldHoldCancellation = true }

    func releaseCancellation() {
        cancellationGate?.resume()
        cancellationGate = nil
    }

    func cancelTurn(threadId: String) async {
        cancelled.append(threadId)
        if shouldHoldCancellation {
            shouldHoldCancellation = false
            await withCheckedContinuation { cancellationGate = $0 }
        }
        pending.removeValue(forKey: threadId)?.finish()
    }
}

private actor RoomFixtureCredentials: NativeServiceCredentialSource {
    private var pause: Bool
    private var waiter: CheckedContinuation<Void, Never>?
    var waiting: Bool { waiter != nil }

    init(pause: Bool = false) { self.pause = pause }

    func credentials(forBotId botId: String) async -> NativeServiceCredentialResult {
        if pause { await withCheckedContinuation { waiter = $0 } }
        return .available(environment: ["FIXTURE_BOT": botId])
    }

    func release() {
        pause = false
        waiter?.resume()
        waiter = nil
    }
}
#endif
