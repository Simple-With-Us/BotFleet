import Foundation
import SQLite3
import Testing
@testable import CompanionCore

@Suite("The Mac chat window on the native engine (BF-2705)")
struct NativeDesktopChatTests {
    @Test("The host opens the store and runtime once and shares them")
    func hostOpensOnce() async throws {
        let counter = BuildCounter()
        let host = NativeMacRuntimeHost {
            counter.increment()
            let database = try DatabaseService(path: ":memory:")
            return (database, Self.runtime(over: database))
        }
        #expect(host.current == nil)

        let first = try host.open()
        let second = try host.open()

        #expect(counter.value == 1)
        #expect(first.database === second.database)
        #expect(host.current?.database === first.database)
        // The one registration ran over an empty store and found nothing.
        let report = await first.registration.value
        #expect(report.registered.isEmpty)
        #expect(report.loadFailure == nil)
    }

    @Test("Repeated opens attach the same broker without replacing server settings")
    func openedHostAttachesBrokerOnce() async throws {
        let database = try DatabaseService(path: ":memory:")
        let runtime = Self.runtime(over: database)
        let host = NativeMacRuntimeHost { (database, runtime) }
        let otherHost = NativeMacRuntimeHost { (database, runtime) }
        let config = CompanionServerConfig(allowRemoteDesktopLaunch: true, autoUpdateEnabled: false)
        let server = NativeCompanionServer(database: database, config: config, nativeRuntime: runtime.runtime)
        let otherDatabase = try DatabaseService(path: ":memory:")
        let unrelated = NativeCompanionServer(database: otherDatabase)

        let first = try host.open()
        let second = try host.open()
        let replacement = try otherHost.open()
        #expect(await first.attachPairedChat(to: server))
        #expect(await second.attachPairedChat(to: server))
        #expect(await !replacement.attachPairedChat(to: server))
        #expect(await !first.attachPairedChat(to: unrelated))
        #expect(await server.currentConfig() == config)
    }

    #if os(macOS)
    @Test("The socket advertises paired writes only after its configured host attaches")
    func listenerAdvertisesOnlyBoundPairedCapabilities() async throws {
        let database = try DatabaseService(path: ":memory:")
        let opened = try NativeMacRuntimeHost { (database, Self.runtime(over: database)) }.open()
        let unrelated = try DatabaseService(path: ":memory:")
        let failedHost = try NativeMacRuntimeHost { (unrelated, Self.runtime(over: unrelated)) }.open()
        let config = CompanionServerConfig(allowRemoteDesktopLaunch: true, autoUpdateEnabled: false)
        for (host, expectWrites) in [
            (nil, false), (failedHost, false), (opened, true)
        ] as [(NativeMacRuntimeHost.Opened?, Bool)] {
            let pairCode = String(format: "%06d", Int.random(in: 0..<1_000_000))
            let server = NativeCompanionServer(
                database: database, pairingCode: pairCode, config: config, pairedChatHost: host
            )
            let port = try #require(try await server.startListening(port: 0))
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            do {
                let connection = Connection(name: "Fixture", host: "127.0.0.1", port: Int(port))
                let unpaired = CompanionClient(connection: connection, token: nil, session: session)
                let denied = await #expect(throws: APIError.self) { _ = try await unpaired.fleet(messages: 0) }
                #expect(denied?.isUnauthorized == true)
                let pair = try await CompanionClient.pair(
                    connection: connection, credential: pairCode, deviceName: "Fixture phone", session: session
                )
                let client = CompanionClient(connection: connection, token: pair.token, session: session)
                let fleet = try await client.fleet(messages: 0)
                #expect(fleet.usesChronologicalTranscript)
                #expect(fleet.supportsDirectConversationSend == expectWrites)
                #expect(fleet.nativeChatTextOnly == expectWrites)
                let headers = ["Authorization": "Bearer \(pair.token)"]
                let wire = await server.handleRequest(.init(method: "GET", path: "/api/bots?messages=0", headers: headers))
                let fields = try #require(JSONSerialization.jsonObject(with: wire.body) as? [String: Any])
                #expect((fields["supportsDirectConversationSend"] as? Bool) == (expectWrites ? true : nil))
                #expect((fields["nativeChatTextOnly"] as? Bool) == (expectWrites ? true : nil))
                let unqueried = await server.handleRequest(.init(method: "GET", path: "/api/bots", headers: headers))
                #expect(try unqueried.decodeJSON([CompanionBotRecord].self).isEmpty)
                #expect(await server.currentConfig() == config)
                #expect(await server.revokeDevice(id: pair.device.id))
                let revoked = await #expect(throws: APIError.self) { _ = try await client.fleet(messages: 0) }
                #expect(revoked?.isUnauthorized == true)
            } catch {
                await server.stopListening()
                throw error
            }
            await server.stopListening()
        }
    }
    #endif

    #if os(macOS)
    @Test("Phone-first typed Room observes the Node owner fence and moves only its selected responder")
    func phoneFirstTypedRoom() async throws {
        struct Receipt: Decodable {
            let threadId: String
            let messageId: String
        }

        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        for (botID, threadID) in [("bot-a", "thread-a"), ("bot-b", "thread-b")] {
            let json = Self.botJSON(id: botID, threadId: threadID)
                .replacingOccurrences(of: "claude", with: "fixture-unsupported")
            try await fixture.database.upsertBot(.init(
                id: botID, name: botID, threadId: threadID, createdAt: 1, rawJSON: json
            ))
        }
        let room = Room(
            id: "room-cold", threadId: "thread-cold", name: "Cold Room",
            memberIds: ["bot-a", "bot-b"], defaultResponder: .init(kind: "member", botId: "bot-a"),
            bulletin: "", unread: false, createdAt: 2
        )
        try await fixture.database.insertNativeRoom(room)
        try await fixture.runtime.runtime.engineSwitch.beginTurn(
            botId: "bot-a", callerRuntime: .nodeHarness, turnId: "fixture-node"
        )

        let host = NativeMacRuntimeHost(prepare: { _ in
            try? await fixture.register("bot-a", thread: "thread-a")
            try? await fixture.register("bot-b", thread: "thread-b")
        }) { (fixture.database, fixture.runtime) }
        let opened = try host.open()
        let fixtureIdentity = UUID().uuidString
        let server = NativeCompanionServer(
            database: fixture.database, pairedTokens: [fixtureIdentity], nativeRuntime: fixture.runtime.runtime
        )
        let headers = ["Authorization": "Bearer \(fixtureIdentity)"]
        let request = CompanionHTTPRequest(
            method: "POST", path: "/api/groups/room-cold/messages", headers: headers,
            jsonString: #"{"threadId":"thread-cold","text":"Phone first","idempotencyKey":"cold-room"}"#
        )
        #expect(await server.handleRequest(request).statusCode == 404)
        #expect(await opened.attachPairedChat(to: server))
        let fleetResponse = await server.handleRequest(.init(method: "GET", path: "/api/bots?messages=0", headers: headers))
        let fleet = try fleetResponse.decodeJSON(Fleet.self)
        #expect(fleet.usesChronologicalTranscript && fleet.supportsDirectConversationSend && fleet.nativeChatTextOnly)
        #expect(fleet.groups.map(\.id) == [room.id])
        #expect(await server.handleRequest(request).statusCode == 503)
        try #require(await fixture.runtime.macExecutionContext.registeredProfile(forBotId: "bot-a") != nil)
        #expect(await fixture.owner("bot-a") == .nodeHarness)
        #expect(try await fixture.database.loadRecentMessages(forThread: room.threadId, limit: 10).messages.isEmpty)

        await fixture.runtime.runtime.engineSwitch.endTurn(botId: "bot-a", turnId: "fixture-node")
        let accepted = await server.handleRequest(request)
        try #require(accepted.statusCode == 202)
        let receipt = try accepted.decodeJSON(Receipt.self)
        #expect(receipt.threadId == room.threadId)
        #expect(try await fixture.database.loadMessage(id: receipt.messageId)?.content == "Phone first")
        #expect(await fixture.owner("bot-a") == .nativeSwift)
        #expect(await fixture.owner("bot-b") == .nodeHarness)

        let replay = await server.handleRequest(request)
        #expect(try replay.decodeJSON(Receipt.self).messageId == receipt.messageId)
        let wrongThread = CompanionHTTPRequest(
            method: "POST", path: "/api/groups/room-cold/interrupt", headers: headers,
            jsonString: #"{"threadId":"thread-b"}"#
        )
        #expect(await server.handleRequest(wrongThread).statusCode == 409)

        for _ in 0..<100 {
            let page = try await fixture.database.loadRecentMessages(forThread: room.threadId, limit: 10)
            if page.messages.contains(where: { $0.role == "assistant" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let history = try await fixture.database.loadRecentMessages(forThread: room.threadId, limit: 10).messages
        #expect(history.filter { $0.role == "user" }.count == 1)
        #expect(history.filter { $0.role == "assistant" }.compactMap(NativeDesktopFleetSource.message)
            .compactMap(\.from?.botId) == ["bot-a"])

        let botRequest = CompanionHTTPRequest(
            method: "POST", path: "/api/bots/bot-b/messages", headers: headers,
            jsonString: #"{"threadId":"thread-b","text":"Direct phone turn","idempotencyKey":"cold-bot"}"#
        )
        let botAccepted = await server.handleRequest(botRequest)
        try #require(botAccepted.statusCode == 202)
        let botReceipt = try botAccepted.decodeJSON(Receipt.self)
        #expect(try await fixture.database.loadMessage(id: botReceipt.messageId)?.content == "Direct phone turn")
        #expect(await fixture.owner("bot-b") == .nativeSwift)
        try await fixture.runtime.shutdownAndDrain()
    }

    @Test("Paired clients see only eligible Mac activity and stop its exact turn", .timeLimit(.minutes(1)))
    func pairedMacForegroundActivity() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        await fixture.engine.holdReplies()
        for (botID, threadID) in [("bot-a", "thread-a"), ("bot-b", "thread-b")] {
            let json = Self.botJSON(id: botID, threadId: threadID)
                .replacingOccurrences(of: "claude", with: "fixture-unsupported")
            try await fixture.database.upsertBot(.init(
                id: botID, name: botID, threadId: threadID, createdAt: 1, rawJSON: json
            ))
        }
        let host = NativeMacRuntimeHost(prepare: { _ in
            try? await fixture.register("bot-a", thread: "thread-a")
            try? await fixture.register("bot-b", thread: "thread-b")
        }) { (fixture.database, fixture.runtime) }
        let opened = try host.open()
        _ = await opened.registration.value
        let chat = fixture.chat(registered: ["bot-a", "bot-b"])
        let start = try await chat.start()
        try #require(start.nativeBots == ["bot-a", "bot-b"])
        let detached = try await chat.createThread(botId: "bot-a")
        let room = Room(
            id: "room-window", threadId: "thread-room-window", name: "Window Room",
            memberIds: ["bot-b"], defaultResponder: .init(kind: "member", botId: "bot-b"),
            bulletin: "", unread: false, createdAt: 2
        )
        try await fixture.database.insertNativeRoom(room)

        let code = String(format: "%06d", Int.random(in: 0..<1_000_000))
        let server = NativeCompanionServer(
            database: fixture.database, pairingCode: code, pairedChatHost: opened
        )
        let port = try #require(try await server.startListening(port: 0))
        let session = URLSession(configuration: .ephemeral)
        let streamSession = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        defer { streamSession.invalidateAndCancel() }
        do {
            let connection = Connection(name: "Fixture", host: "127.0.0.1", port: Int(port))
            let pair = try await CompanionClient.pair(
                connection: connection, credential: code, deviceName: "Fixture phone", session: session
            )
            let client = CompanionClient(connection: connection, token: pair.token, session: session)
            let streamClient = CompanionClient(connection: connection, token: pair.token, session: streamSession)
            let connected = try await Self.readActivityFrames(streamClient, count: 1)
            guard case .hello(let cursor, false) = connected[0].frame else { throw HostFixtureError.missingActivity }
            await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: "thread-a")) {
                _ = try await chat.sendFromMacWindow(botId: "bot-b", threadId: "thread-a", text: "Wrong bot")
            }
            await #expect(throws: NativeDesktopRoomError.wrongThread) {
                _ = try await chat.sendFromMacWindow(roomId: room.id, threadId: "thread-a", text: "Wrong room")
            }
            #expect(try await fixture.database.loadAllMessages(forThread: "thread-a").isEmpty)

            let original = try await chat.sendFromMacWindow(botId: "bot-a", threadId: "thread-a", text: "Mac original")
            var originalFrames = original.makeAsyncIterator()
            try #require(await originalFrames.next() != nil)
            let exact = NativeCompanionChat.Destination.bot(id: "bot-a", threadId: "thread-a")
            let activity = fixture.runtime.foregroundChat
            let priorGeneration = try #require(activity.generation(for: exact))
            let fresh = try await client.fleet(messages: 0)
            #expect(fresh.bots.first { $0.id == "bot-a" }?.busy == true)
            let beginning = try await Self.readActivityFrames(streamClient, since: cursor, count: 2)
            guard case .bot(let began) = beginning[1].frame else { throw HostFixtureError.missingActivity }
            #expect(began.busy == true)
            let headers = ["Authorization": "Bearer \(pair.token)"]
            let wrongBot = await server.handleRequest(.init(
                method: "POST", path: "/api/bots/bot-b/interrupt", headers: headers, jsonString: #"{"threadId":"thread-a"}"#
            ))
            let wrongThread = await server.handleRequest(.init(
                method: "POST", path: "/api/bots/bot-a/interrupt", headers: headers,
                jsonString: #"{"threadId":"\#(detached.threadId)"}"#
            ))
            let denied = await server.handleRequest(.init(
                method: "POST", path: "/api/bots/bot-a/interrupt", jsonString: #"{"threadId":"thread-a"}"#
            ))
            #expect(wrongBot.statusCode == 404)
            #expect(wrongThread.statusCode == 409)
            #expect(denied.statusCode == 401)
            #expect(await fixture.engine.cancelledThreads.isEmpty)

            try await client.interrupt(botId: "bot-a", threadId: "thread-a")
            while await originalFrames.next() != nil {}
            let replay = try await Self.readActivityFrames(streamClient, since: cursor, count: 4)
            guard case .hello(_, true) = replay[0].frame, case .bot(let active) = replay[1].frame,
                  case .runtime(let ended) = replay[2].frame, case .bot(let idle) = replay[3].frame else {
                throw HostFixtureError.missingActivity
            }
            #expect(active.busy == true && active.messages == nil && idle.busy == false)
            #expect(ended.type == "turn.aborted" && ended.threadId == "thread-a" && ended.delta == nil)
            let sequence = replay.dropFirst().compactMap(\.seq)
            #expect(sequence.count == 3 && sequence == sequence.sorted() && Set(sequence).count == 3)
            let streamID = try #require(cursor.split(separator: ":").first)
            let lastSequence = try #require(replay.last?.seq)
            let afterOriginal = "\(streamID):\(lastSequence)"

            let replacement = try await chat.sendFromMacWindow(botId: "bot-a", threadId: "thread-a", text: "Mac replacement")
            var replacementFrames = replacement.makeAsyncIterator()
            try #require(await replacementFrames.next() != nil)
            #expect(activity.generation(for: exact) != priorGeneration)
            #expect(await !activity.interrupt(exact, generation: priorGeneration))
            let secondary = try await chat.sendFromMacWindow(botId: "bot-a", threadId: detached.threadId, text: "Mac secondary")
            var secondaryFrames = secondary.makeAsyncIterator()
            try #require(await secondaryFrames.next() != nil)
            #expect(activity.generation(for: .bot(id: "bot-a", threadId: detached.threadId)) == nil)

            let round = try await chat.sendFromMacWindow(roomId: room.id, threadId: room.threadId, text: "Mac Room")
            var roomFrames = round.frames.makeAsyncIterator()
            while let frame = await roomFrames.next() {
                if case .runtime(let event) = frame, event.type == "content.delta" { break }
            }
            let working = try await client.fleet(messages: 0)
            #expect(working.groups.first { $0.id == room.id }?.isWorking == true)
            let roomBegan = try await Self.readActivityFrames(streamClient, since: afterOriginal, count: 3)
            guard case .room(let activeRoom) = roomBegan[2].frame else { throw HostFixtureError.missingActivity }
            #expect(activeRoom.id == room.id && activeRoom.isWorking && activeRoom.messages == nil)
            try await client.interrupt(groupId: room.id, threadId: room.threadId)
            while await roomFrames.next() != nil {}
            let stopped = try await client.fleet(messages: 0)
            #expect(stopped.groups.first { $0.id == room.id }?.isWorking == false)
            #expect(stopped.bots.first { $0.id == "bot-a" }?.busy == true)
            let roomEnded = try await Self.readActivityFrames(streamClient, since: afterOriginal, count: 5)
            guard case .runtime(let roomTerminal) = roomEnded[3].frame,
                  case .room(let idleRoom) = roomEnded[4].frame else { throw HostFixtureError.missingActivity }
            #expect(roomTerminal.type == "turn.aborted" && roomTerminal.threadId == room.threadId && roomTerminal.delta == nil)
            #expect(idleRoom.id == room.id && !idleRoom.isWorking)
            let cancellations = await fixture.engine.cancelledThreads
            #expect(cancellations.count == 2 && cancellations.first == "thread-a")
            #expect(cancellations.last?.hasPrefix("room-turn-") == true)

            await fixture.engine.complete(threadId: "thread-a")
            while await replacementFrames.next() != nil {}
            let afterMain = try await client.fleet(messages: 0)
            let idleBot = try #require(afterMain.bots.first { $0.id == "bot-a" })
            #expect(idleBot.busy != true)
            #expect(await fixture.runtime.runtime.engineCoordinator.isTurnActive(threadId: detached.threadId))
            await fixture.engine.complete(threadId: detached.threadId)
            while await secondaryFrames.next() != nil {}
        } catch {
            await server.stopListening()
            try await fixture.runtime.shutdownAndDrain()
            throw error
        }
        await server.stopListening()
        try await fixture.runtime.shutdownAndDrain()
    }

    private static func readActivityFrames(
        _ client: CompanionClient, since: String? = nil, count: Int
    ) async throws -> [StreamFrame] {
        try await withThrowingTaskGroup(of: [StreamFrame].self) { group in
            group.addTask {
                var frames: [StreamFrame] = []
                for try await frame in try client.events(since: since) {
                    frames.append(frame)
                    if frames.count == count { return frames }
                }
                throw HostFixtureError.missingActivity
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw HostFixtureError.missingActivity
            }
            defer { group.cancelAll() }
            guard let frames = try await group.next() else { throw HostFixtureError.missingActivity }
            return frames
        }
    }
    #endif

    @Test("A build that throws opens nothing, and the next open tries again")
    func hostRetriesAfterFailedBuild() throws {
        let counter = BuildCounter()
        let host = NativeMacRuntimeHost {
            counter.increment()
            if counter.value == 1 { throw HostFixtureError.storeUnavailable }
            let database = try DatabaseService(path: ":memory:")
            return (database, Self.runtime(over: database))
        }

        #expect(throws: HostFixtureError.storeUnavailable) { _ = try host.open() }
        #expect(host.current == nil)
        _ = try host.open()
        #expect(counter.value == 2)
        #expect(host.current != nil)
    }

    @Test("Start moves each registered bot onto the native runtime and reads the fleet")
    func startMovesRegisteredBots() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")

        let start = try await fixture.chat(registered: ["bot-a"]).start()

        #expect(start.nativeBots == ["bot-a"])
        #expect(start.cutoverSkipped.isEmpty)
        #expect(start.snapshot.fleet.bots.map(\.id).sorted() == ["bot-a", "bot-b"])
        #expect(start.snapshot.fleet.usesChronologicalTranscript)
        #expect(await fixture.owner("bot-a") == .nativeSwift)
        // A stored bot that did not register is never moved.
        #expect(await fixture.owner("bot-b") == .nodeHarness)
    }

    @Test("A registered bot whose thread is missing stays fenced and is named")
    func botWithoutThreadStaysFenced() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        try await fixture.register("bot-b", thread: "thread-missing")

        let start = try await fixture.chat(registered: ["bot-a", "bot-b"]).start()

        #expect(start.nativeBots == ["bot-a"])
        #expect(start.cutoverSkipped == [
            NativeDesktopCutoverSkip(botId: "bot-b", reason: "its thread is not in the native store"),
        ])
        #expect(await fixture.owner("bot-b") == .nodeHarness)
    }

    @Test("A report naming a bot with no profile leaves it fenced")
    func reportedBotWithoutProfileStaysFenced() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let start = try await fixture.chat(registered: ["bot-a"]).start()

        #expect(start.nativeBots.isEmpty)
        #expect(start.cutoverSkipped.map(\.botId) == ["bot-a"])
        #expect(await fixture.owner("bot-a") == .nodeHarness)
    }

    @Test("Starting twice keeps a moved bot on the native runtime")
    func startIsRepeatable() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])

        _ = try await chat.start()
        let again = try await chat.start()

        #expect(again.nativeBots == ["bot-a"])
        #expect(again.cutoverSkipped.isEmpty)
    }

    @Test("A message streams its reply and settles the stored transcript in the window")
    func sendStreamsAndSettles() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        var state = CompanionState()
        state.hydrate(try await chat.start().snapshot.fleet)

        var frames: [Frame] = []
        for await frame in try await chat.send(botId: "bot-a", threadId: "thread-a", text: "hello") {
            frames.append(frame)
            state.apply(frame)
        }

        #expect(frames.contains { frame in
            if case let .runtime(event) = frame { return event.type == "content.delta" && event.delta == "hi from native" }
            return false
        })
        if case let .runtime(event)? = frames.last {
            #expect(event.type == "turn.completed")
        } else {
            Issue.record("expected the turn's end last")
        }
        let transcript = try #require(state.messages["thread-a"])
        #expect(transcript.count == 2)
        #expect(transcript.first?.role == .user)
        #expect(transcript.first?.text == "hello")
        #expect(transcript.last?.role == .bot)
        #expect(state.streaming["thread-a"] == nil)
        #expect(await fixture.engine.prompts == ["hello"])
    }

    @Test("A paired text file is committed before the desktop engine begins", .timeLimit(.minutes(1)))
    func pairedTextFileCommitsBeforeDispatch() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.base.path)
        let botID = "bot-a"
        let threadID = "thread-a"
        let requestID = "paired-file-dispatch"
        let text = "Review the attachment"
        let bytes = Data("Cafe\u{301}\r\n\t🧪\n".utf8)
        let file = try #require(NativePairedTextFile(data: bytes))
        let directory = fixture.base.resolvingSymlinksInPath().appendingPathComponent("attachments", isDirectory: true)
        let reader = try DatabaseService(
            path: fixture.base.appendingPathComponent("native.sqlite").path,
            createSchemaIfNeeded: false
        )
        try await fixture.register(botID, thread: threadID)
        await fixture.engine.inspectTurns { input in
            let stored = try #require(try await reader.loadMessage(id: requestID))
            #expect(stored.threadId == threadID && stored.role == "user" && stored.kind == "text")
            #expect(NativePairedPromptOwner.recordedKey(in: stored) != nil)
            #expect(input.botId == botID && input.threadId == threadID)
            #expect(input.prompt.utf8.elementsEqual(stored.content.utf8))
            let attachment = ChatAttachments.split(stored.content)
            #expect(attachment.display == text && attachment.images.isEmpty && attachment.files.count == 1)
            let url = URL(fileURLWithPath: try #require(attachment.files.first))
            #expect(url.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.path)
            #expect(url.pathExtension == "txt")
            #expect(UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil)
            #expect(try Data(contentsOf: url) == bytes)
        }

        let broker = fixture.chat(registered: [botID]).makeCompanionChat()
        let events = await broker.events()
        let receipt = try await broker.submit(
            .bot(id: botID, threadId: threadID), text: text, requestID: requestID, deviceID: "fixture-phone",
            authorization: NativeApprovalAuthorization(),
            textFile: .init(file: file, listener: NativeApprovalAuthorization())
        )
        #expect(receipt.threadId == threadID && receipt.messageId == requestID)
        var terminal: String?
        for await update in events {
            guard case .frame(.runtime(let event)) = update, event.threadId == threadID,
                  ["turn.completed", "turn.failed", "turn.aborted"].contains(event.type) else { continue }
            terminal = event.type
            break
        }
        #expect(terminal == "turn.completed")
        #expect(await fixture.engine.inputs.count == 1)
    }

    #if os(macOS)
    @Test("A standalone Mac sends only its saved attachment paths to the exact native thread")
    func macWindowAttachmentPromptStaysInItsOwnConversation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let store = NativeMacChatAttachmentStore(directory: fixture.base.appendingPathComponent("attachments", isDirectory: true))
        let data = Data("fixture contents".utf8)
        let batch = try await store.save([PendingChatAttachment(name: "fixture.txt", mime: "text/plain", data: data)])
        let prompt = ChatAttachments.composeMessage(text: "Read the file", attachments: batch.attachments)
        let generatedPath = try #require(ChatAttachments.split(prompt).files.first)

        await #expect(throws: NativeDesktopChatError.self) {
            _ = try await chat.sendFromMacWindow(
                botId: "bot-a", threadId: "thread-b", text: prompt, presetQuestions: NativeMacPresetQuestions()
            )
        }
        #expect(await fixture.engine.prompts.isEmpty)
        for await _ in try await chat.sendFromMacWindow(
            botId: "bot-a", threadId: "thread-a", text: prompt, presetQuestions: NativeMacPresetQuestions()
        ) {}

        #expect(await fixture.engine.prompts == [prompt])
        #expect(try await chat.hasStoredAttachmentPrompt(prompt, threadId: "thread-a"))
        #expect(try await !chat.hasStoredAttachmentPrompt(prompt, threadId: "thread-b"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: generatedPath)) == data)
    }

    private func localReply(chat: NativeDesktopChat) async throws -> NativeMacReplyRequest {
        var state = CompanionState()
        state.hydrate(try await chat.start().snapshot.fleet)
        for await frame in try await chat.send(botId: "bot-a", threadId: "thread-a", text: "Earlier point") {
            state.apply(frame)
        }
        let bot = try #require(state.bot("bot-a"))
        let source = try #require(state.messages["thread-a"]?.first)
        let index = NativeMessageReply.Index(bot: bot, state: state)
        let reply = try #require(index.target(for: source))
        return try #require(NativeMacReplyRequest(reply: reply, text: "Continue from here", requestID: UUID().uuidString))
    }

    @Test("The draft can cancel admission but cannot revoke a committed local reply")
    func committedLocalReplyBelongsToTheForegroundTurn() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        let request = try await localReply(chat: chat)
        let authorization = NativeMacQueueAuthorization()
        let origin = NativeTurnOrigin.macReply(request, authorization: authorization)
        #expect(origin.isMacWindow)
        #expect(origin.admissionAuthorization === authorization)
        let result = try await fixture.database.claimNativeMacReply(request, model: nil, authorization: authorization)
        guard case .stored = result else {
            Issue.record("The reply must be accepted")
            return
        }
        authorization.invalidate()
        #expect(origin.queueAuthorization == nil)
        #expect(try await chat.hasStoredNativeMacReply(request))
    }

    @Test("A local reply dispatches one framed quote but stores only the words and source")
    func nativeReplySeparatesPromptAndReceipt() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        let request = try await localReply(chat: chat)
        #expect(try await !chat.hasStoredNativeMacReply(request))
        var state = CompanionState()
        for await frame in try await chat.sendFromMacWindow(reply: request, presetQuestions: NativeMacPresetQuestions()) {
            state.apply(frame)
        }
        #expect(try await chat.hasStoredNativeMacReply(request))
        let receipt = try #require(try await fixture.database.loadMessage(id: request.messageID))
        #expect(receipt.content == request.text)
        let stored = try #require(NativeDesktopFleetSource.message(from: receipt))
        #expect(stored.replyToId == request.reply.sourceID)
        #expect(stored.text == request.text)
        #expect(state.messages["thread-a"]?.contains { $0.id == request.messageID } == true)
        #expect(request.prompt.contains("Earlier point"))
        #expect(request.prompt.contains(request.text))
        #expect(await fixture.engine.boundPresets == [false, true])

        for await _ in try await chat.sendFromMacWindow(reply: request, presetQuestions: NativeMacPresetQuestions()) {}
        #expect(await fixture.engine.prompts == ["Earlier point", request.prompt])
        #expect(try await fixture.database.loadRecentMessages(forThread: "thread-a").messages.count == 4)
    }

    @Test("A changed local conversation rejects a reply without a queue, provider call or notice")
    func nativeReplyRejectsChangedConversation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        let request = try await localReply(chat: chat)
        for await _ in try await chat.send(botId: "bot-a", threadId: "thread-a", text: "More recent point") {}
        let before = try await fixture.database.loadRecentMessages(forThread: "thread-a").messages.map(\.id)
        await #expect(throws: NativeDesktopChatError.self) {
            _ = try await chat.sendFromMacWindow(reply: request, presetQuestions: NativeMacPresetQuestions())
        }
        let after = try await fixture.database.loadRecentMessages(forThread: "thread-a").messages.map(\.id)
        #expect(before == after)
        #expect(try await !chat.hasStoredNativeMacReply(request))
        #expect(await fixture.engine.prompts == ["Earlier point", "More recent point"])
    }

    private func localRoomReply(
        fixture: Fixture
    ) async throws -> (chat: NativeDesktopChat, room: Room, state: CompanionState, request: NativeMacReplyRequest) {
        try await fixture.register("bot-a", thread: "thread-a")
        try await fixture.register("bot-b", thread: "thread-b")
        let chat = fixture.chat(registered: ["bot-a", "bot-b"])
        _ = try await chat.start()
        let room = try await chat.createRoom(MacNewRoomForm.submission(
            name: "Reply Fixture", roster: ["bot-a", "bot-b"], members: ["bot-a", "bot-b"],
            responderKind: "everyone", leadBotId: "", cwd: "", bulletin: ""
        ))
        let quoteText = "@everyone Earlier point"
        let initialRound = try await chat.send(roomId: room.id, threadId: room.threadId, text: quoteText)
        for await _ in initialRound.frames {}
        #expect(await fixture.engine.inputs.map(\.botId) == ["bot-a", "bot-b"])

        var state = CompanionState()
        state.hydrate(try await chat.start().snapshot.fleet)
        let currentRoom = try #require(state.room(forThread: room.threadId))
        let rows = state.transcript(forThread: room.threadId)
        let source = try #require(rows.first { $0.role == .user && $0.text == quoteText })
        let leaf = try #require(rows.first { $0.from?.botId == "bot-b" })
        let reply = try #require(NativeMessageReply.Index(room: currentRoom, state: state).target(for: source))
        #expect(reply.sourceID == source.id)
        #expect(reply.leafID == leaf.id)
        let request = try #require(NativeMacReplyRequest(
            reply: reply, text: "@bot-b Follow up", requestID: UUID().uuidString
        ))
        return (chat, currentRoom, state, request)
    }

    @Test("A local Room reply routes its authored mention and persists its quote and parent")
    func nativeRoomReplySeparatesPromptAndReceipt() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        let (chat, room, _, request) = try await localRoomReply(fixture: fixture)
        #expect(try await !chat.hasStoredNativeMacReply(request))

        let round = try #require(try await chat.sendFromMacWindow(roomReply: request, expectedRoom: room))
        var sent: Message?
        for await frame in round.frames {
            if case .message(let threadId, let message) = frame, message.id == request.messageID {
                #expect(threadId == room.threadId)
                sent = message
            }
        }
        let inputs = await fixture.engine.inputs
        #expect(inputs.map(\.botId) == ["bot-a", "bot-b", "bot-b"])
        let prompt = try #require(inputs.last?.prompt)
        #expect(prompt.contains(request.prompt))
        #expect(request.prompt.contains("> @everyone Earlier point"))
        #expect(try await chat.hasStoredNativeMacReply(request))

        let reopened = try DatabaseService(path: fixture.base.appendingPathComponent("native.sqlite").path)
        let record = try #require(try await reopened.loadMessage(id: request.messageID))
        #expect(record.content == request.text)
        let projected = try await NativeDesktopFleetSource(database: reopened).snapshot()
        let rows = try #require(projected.fleet.groups.first { $0.id == room.id }?.messages)
        let stored = try #require(rows.first { $0.id == request.messageID })
        #expect(stored.text == request.text)
        #expect(stored.replyToId == request.reply.sourceID)
        #expect(stored.clientNonce == request.requestID)
        #expect(stored.parentId == request.reply.leafID)
        #expect(sent == stored)
        #expect(rows.count == 5)
        #expect(try await reopened.hasStoredNativeMacReply(request))

        // A later speaker can be more than a page away from the original request.
        let bot = try #require(projected.fleet.bots.first)
        var longAnswer = Message(id: "long-answer", role: .bot, kind: .text, at: 5)
        longAnswer.text = String(repeating: "x", count: 128 * 1024)
        for history in [[longAnswer], [stored, longAnswer]] {
            let laterPrompt = NativeRoomRouting.prompt(
                room: room, speaker: bot, members: projected.fleet.bots, history: history, linkedReply: request
            )
            #expect(laterPrompt.components(separatedBy: request.prompt).count == 2)
            #expect(!laterPrompt.contains(String(repeating: "x", count: 100)))
        }

        let retry = try await chat.sendFromMacWindow(roomReply: request, expectedRoom: room)
        #expect(retry == nil)
        let changedText = try #require(NativeMacReplyRequest(
            reply: request.reply, text: "@bot-a Follow up", requestID: request.requestID
        ))
        await #expect(throws: (any Error).self) {
            _ = try await chat.sendFromMacWindow(roomReply: changedText, expectedRoom: room)
        }
        #expect(try await !chat.hasStoredNativeMacReply(changedText))
        #expect(await fixture.engine.inputs == inputs)
        #expect(try await reopened.loadRecentMessages(forThread: room.threadId).messages.count == rows.count)
    }

    enum RoomReplyChange: CaseIterable, Sendable {
        case audience, source, leaf
    }

    @Test("A stale local Room reply leaves no transcript row or provider call", arguments: RoomReplyChange.allCases)
    func nativeRoomReplyRejectsChangedConversation(change: RoomReplyChange) async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let (chat, room, state, request) = try await localRoomReply(fixture: fixture)
        switch change {
        case .audience:
            let remaining = try #require(state.bot("bot-a"))
            _ = try await chat.changeRoomMembers(
                room, members: [remaining], responder: room.defaultResponder, bulletin: room.bulletin
            )
        case .source:
            let source = try #require(try await fixture.database.loadMessage(id: request.reply.sourceID))
            _ = try await fixture.database.saveNativeRoomMessage(.init(
                id: source.id, threadId: source.threadId, role: source.role, content: "Changed source",
                createdAt: source.createdAt, metadataJSON: source.metadataJSON
            ), roomId: room.id)
        case .leaf:
            let newRound = try await chat.send(roomId: room.id, threadId: room.threadId, text: "Later point")
            for await _ in newRound.frames {}
        }
        let before = try await fixture.database.loadRecentMessages(forThread: room.threadId).messages
        let inputs = await fixture.engine.inputs
        await #expect(throws: (any Error).self) {
            _ = try await chat.sendFromMacWindow(roomReply: request, expectedRoom: room)
        }
        #expect(try await fixture.database.loadRecentMessages(forThread: room.threadId).messages == before)
        #expect(try await !chat.hasStoredNativeMacReply(request))
        #expect(await fixture.engine.inputs == inputs)
    }

    @Test("Only the active Mac window generation can stop its quoted reply")
    func nativeReplyStopUsesTheWindowGeneration() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        let request = try await localReply(chat: chat)
        await fixture.engine.holdReplies()
        let stream = try await chat.sendFromMacWindow(reply: request, presetQuestions: NativeMacPresetQuestions())
        var frames = stream.makeAsyncIterator()
        while let frame = await frames.next() {
            if case .runtime(let event) = frame, event.type == "content.delta" { break }
        }
        let activity = fixture.runtime.foregroundChat
        let destination = NativeCompanionChat.Destination.bot(id: "bot-a", threadId: "thread-a")
        let generation = try #require(activity.generation(for: destination))
        #expect(await !activity.interrupt(destination, generation: UUID()))
        await fixture.runtime.runtime.engineCoordinator.cancelTurn(threadId: "thread-a", userMessageId: request.messageID)
        #expect(await fixture.engine.cancelledThreads.isEmpty)
        let stopped = await activity.interrupt(destination, generation: generation)
        if !stopped { await fixture.engine.complete(threadId: "thread-a") }
        #expect(stopped)
        while await frames.next() != nil {}
        #expect(await fixture.engine.cancelledThreads == ["thread-a"])
        #expect(activity.generation(for: destination) == nil)
    }

    @Test("The Mac attachment check and dispatcher both refuse a stored archived conversation")
    func archivedMacConversationRefusesStagingAndDispatch() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let record = try #require(try await fixture.database.loadBot(id: "bot-a"))
        var bot = try JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8))
        bot.tasks = [BotTask(threadId: "thread-a", title: "Archived conversation", createdAt: 1, archivedAt: 2)]
        try await fixture.database.upsertBot(.init(
            id: record.id, name: record.name, threadId: record.threadId, createdAt: record.createdAt,
            rawJSON: String(decoding: try JSONEncoder().encode(bot), as: UTF8.self)
        ))

        let archived = NativeDesktopChatError.threadArchived(threadId: "thread-a")
        await #expect(throws: archived) {
            try await chat.requireWritableThread(botId: "bot-a", threadId: "thread-a")
        }
        await #expect(throws: archived) {
            _ = try await chat.sendFromMacWindow(
                botId: "bot-a", threadId: "thread-a", text: "Do not dispatch", presetQuestions: NativeMacPresetQuestions()
            )
        }
        #expect(await fixture.engine.prompts.isEmpty)
        #expect(try await fixture.database.loadRecentMessages(forThread: "thread-a").messages.isEmpty)
    }

    @Test("A foreground quota refusal tries the selected Codex model once and stores its exact route")
    func macBackupUsesOneFreshAttemptAndNeverCarriesIntoTheNextSend() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let driver = MacBackupFixtureEngine(turns: [
            [MacBackupFixtureEngine.quotaError],
            [.textDelta("Answer from Luna"), .completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1)]
        ])
        let choice = try await prepareMacBackup(in: fixture, driver: driver)
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()

        for await _ in try await chat.sendFromMacWindow(
            botId: "bot-a", threadId: "thread-a", text: "One foreground prompt",
            presetQuestions: NativeMacPresetQuestions(), backup: choice
        ) {}

        let attempts = await driver.inputs
        #expect(attempts.map(\.modelId) == ["gpt-6-sol", "gpt-6-luna"])
        #expect(attempts.map(\.prompt) == ["One foreground prompt", "One foreground prompt"])
        #expect(attempts.last?.threadId == "thread-a")
        #expect(attempts.last?.botId == "bot-a")
        #expect(attempts.last?.resumeSessionId == nil)
        #expect(attempts.last?.requiresConfirmedModel == true)
        #expect(attempts.last?.macBackup == nil)

        let rows = try await fixture.database.loadAllMessages(forThread: "thread-a")
        #expect(rows.filter { $0.role == "user" }.map(\.content) == ["One foreground prompt"])
        let reply = try #require(rows.first { $0.content == "Answer from Luna" })
        let selection = try #require(StoredTranscriptMessage(reply).metadata["modelSelection"] as? [String: String])
        #expect(reply.model == "gpt-6-luna")
        #expect(selection == ["instanceId": "codex", "model": "gpt-6-luna"])

        // The primary is still on a quota hold. An ordinary send cannot use the prior backup.
        for await _ in try await chat.sendFromMacWindow(
            botId: "bot-a", threadId: "thread-a", text: "Next ordinary prompt",
            presetQuestions: NativeMacPresetQuestions()
        ) {}
        #expect(await driver.inputs.count == 2)
        let nextRows = try await fixture.database.loadAllMessages(forThread: "thread-a")
        #expect(nextRows.filter { $0.role == "user" }.map(\.content) == ["One foreground prompt", "Next ordinary prompt"])
        #expect(nextRows.filter { $0.model == "gpt-6-luna" }.map(\.content) == ["Answer from Luna"])
    }

    @Test("A stale or unsupported saved backup is rejected before recording a prompt")
    func macBackupRechecksTheRawSavedChain() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let driver = MacBackupFixtureEngine(turns: [])
        let choice = try await prepareMacBackup(in: fixture, driver: driver)
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()

        for slots in [
            #"[{"instanceId":"codex","model":"gpt-5.4-mini"},{"instanceId":"codex","model":"gpt-6-luna"}]"#,
            #"[{"instanceId":"codex","model":"gpt-6-luna"},{"instanceId":"codex","model":"gpt-5.3-codex"}]"#,
            #"[{"instanceId":"codex","model":"gpt-6-luna","advisorModel":"gpt-5.3-codex"},{"instanceId":"codex","model":"gpt-5.4-mini"}]"#
        ] {
            try await saveMacBackupBot(in: fixture, slots: slots)
            await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
                _ = try await chat.sendFromMacWindow(
                    botId: "bot-a", threadId: "thread-a", text: "Stale backup",
                    presetQuestions: NativeMacPresetQuestions(), backup: choice
                )
            }
        }
        #expect(await driver.inputs.isEmpty)
        #expect(try await fixture.database.loadAllMessages(forThread: "thread-a").isEmpty)
    }

    @Test("A backup choice is scoped to its exact bot and native main thread")
    func macBackupRefusesAnotherBotOrRetainedThread() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let driver = MacBackupFixtureEngine(turns: [])
        let choice = try await prepareMacBackup(in: fixture, driver: driver)
        _ = try await prepareMacBackup(in: fixture, driver: driver, botId: "bot-b", threadId: "thread-b")
        let chat = fixture.chat(registered: ["bot-a", "bot-b"])
        _ = try await chat.start()
        let retained = try await chat.createThread(botId: "bot-a")

        for (botId, threadId) in [("bot-b", "thread-b"), ("bot-a", retained.threadId)] {
            await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
                _ = try await chat.sendFromMacWindow(
                    botId: botId, threadId: threadId, text: "Wrong conversation",
                    presetQuestions: NativeMacPresetQuestions(), backup: choice
                )
            }
            #expect(try await fixture.database.loadAllMessages(forThread: threadId).isEmpty)
        }
        #expect(await driver.inputs.isEmpty)
    }

    @Test("A foreground backup requires a quota refusal before any visible work")
    func macBackupDoesNotReplayOutputWorkOrOtherFailures() async throws {
        let scenarios: [[TurnEvent]] = [
            [.textDelta("Partial answer"), MacBackupFixtureEngine.quotaError],
            [.toolCall(id: "tool-1", name: "write_file", argumentsJSON: "{}"), MacBackupFixtureEngine.quotaError],
            [.error(code: "invalid_request", message: "Invalid request")],
            [.error(code: "spawn_error", message: "Disk quota exceeded")],
            [.error(code: "resource_exhausted", message: "Local file handles exhausted")],
            [.error(code: "overloaded", message: "Local worker is overloaded")],
            [.error(code: "auth_required", message: "Unauthorized request, check usage limits")],
            [.error(code: "codex_error", message: "A concurrent write failed")],
            [.completed(stopReason: "cancelled", inputTokens: nil, outputTokens: nil)]
        ]
        for primaryEvents in scenarios {
            let fixture = try await makeFixture()
            defer { fixture.cleanup() }
            let driver = MacBackupFixtureEngine(turns: [primaryEvents])
            let choice = try await prepareMacBackup(in: fixture, driver: driver)
            let chat = fixture.chat(registered: ["bot-a"])
            _ = try await chat.start()

            for await _ in try await chat.sendFromMacWindow(
                botId: "bot-a", threadId: "thread-a", text: "Do this once",
                presetQuestions: NativeMacPresetQuestions(), backup: choice
            ) {}
            #expect(await driver.inputs.map(\.modelId) == ["gpt-6-sol"])
        }
    }
    #endif

    @Test("Serialized turn input cannot carry backup consent or model confirmation")
    func macBackupAndConfirmationAreProcessLocal() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let choice = try await prepareMacBackup(in: fixture, driver: MacBackupFixtureEngine(turns: []))
        let input = TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "One prompt", modelId: "gpt-6-sol")
        #expect(NativeMacModelBackup.canAdvance(code: "codex_error", message: "You've hit your usage limit."))
        #expect(!choice.matches(TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "One prompt",
                                         modelId: "gpt-6-sol", configOptions: ["effort": "low"])))
        let trusted = input.choosingMacBackup(choice).requiringConfirmedModel()
        #expect(trusted.macBackup == choice)
        #expect(trusted.requiresConfirmedModel)

        let data = try JSONEncoder().encode(trusted)
        var wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(wire["macBackup"] == nil)
        #expect(wire["requiresConfirmedModel"] == nil)
        #expect(try JSONDecoder().decode(TurnInput.self, from: data) == input)

        wire["macBackup"] = ["model": choice.model, "primaryModel": choice.primaryModel,
                             "botID": choice.botID, "threadID": choice.threadID]
        wire["requiresConfirmedModel"] = true
        let injected = try JSONSerialization.data(withJSONObject: wire)
        #expect(try JSONDecoder().decode(TurnInput.self, from: injected) == input)
    }

    @Test("A turn the engine cannot start stays in the conversation with a plain explanation")
    func missingEngineIsExplainedInTheConversation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        await fixture.engine.failWith(.spawnFailed("Executable 'muse-code-acp' not found"))
        let chat = fixture.chat(registered: ["bot-a"])
        var state = CompanionState()
        state.hydrate(try await chat.start().snapshot.fleet)

        for await frame in try await chat.send(botId: "bot-a", threadId: "thread-a", text: "is this working?") {
            state.apply(frame)
        }

        let transcript = try #require(state.messages["thread-a"])
        #expect(transcript.map(\.text) == [
            "is this working?",
            "This bot could not start on this Mac.\u{00A0} It could not find what it needs to run.",
        ])
        let explanation = try #require(transcript.last?.text)
        for hidden in ["spawn", "ACP", "muse-code-acp", "harness", "coordinator", "engine", "turn"] {
            #expect(!explanation.localizedCaseInsensitiveContains(hidden))
        }
        let stored = try await chat.recentTranscript(threadId: "thread-a")
        #expect(stored.messages.map(\.text) == transcript.map(\.text))
        #expect(await fixture.engine.prompts == ["is this working?"])
    }

    @Test("A turn that cannot start explains that in the conversation")
    func unstartedTurnIsExplainedInTheConversation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])

        await #expect(throws: NativeDesktopChatError.runtimeNotNative(botId: "bot-a")) {
            _ = try await chat.send(botId: "bot-a", threadId: "thread-a", text: "is this working?")
        }

        let stored = try await chat.recentTranscript(threadId: "thread-a")
        #expect(stored.messages.map(\.text) == ["This bot cannot reply on this Mac yet."])
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("A message to a bot that was not moved is refused before any engine runs")
    func sendBeforeStartIsFenced() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")

        await #expect(throws: NativeDesktopChatError.runtimeNotNative(botId: "bot-a")) {
            _ = try await fixture.chat(registered: ["bot-a"]).send(botId: "bot-a", threadId: "thread-a", text: "hello")
        }
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("Clean install creates first native bot, sends a turn, and reopens with saved transcript")
    func cleanInstallCreateBotSendAndReopen() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("desktop-clean-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let dbPath = base.appendingPathComponent("companion.sqlite").path
        let workspacesRoot = base.appendingPathComponent("workspaces", isDirectory: true)

        let db1 = try DatabaseService(path: dbPath)
        let runtime1 = NativeMacCompanionRuntime(
            database: db1,
            workspacesRoot: workspacesRoot,
            credentials: DatabaseCliLoginCredentials(database: db1)
        )
        let chat1 = NativeDesktopChat(
            database: db1,
            runtime: runtime1,
            registration: { MacBotRegistrationReport() }
        )
        let initialStart = try await chat1.start()
        #expect(initialStart.snapshot.fleet.bots.isEmpty)

        // Warm the credential cache while the store is still empty.
        let creds = DatabaseCliLoginCredentials(database: db1)
        let missingCreds = try await creds.credentials(forBotId: "nonexistent")
        guard case .unavailable = missingCreds else {
            Issue.record("Expected unavailable credentials before any bot is stored")
            return
        }

        let engine1 = ChatFixtureEngine()
        let created = try await chat1.createBot(driver: engine1)
        #expect(created.name == "Bot 1")
        #expect(await runtime1.runtime.engineSwitch.owner(for: created.id) == .nativeSwift)

        let frames = try await chat1.send(botId: created.id, threadId: created.threadId, text: "first turn")
        var state1 = CompanionState()
        for await frame in frames {
            state1.apply(frame)
        }
        let settled = try await db1.loadRecentMessages(forThread: created.threadId, limit: 10).messages
        #expect(settled.map(\.content) == ["first turn", "hi from native"])

        // Reopen a fresh DatabaseService + runtime + NativeDesktopChat over the same SQLite file.
        let db2 = try DatabaseService(path: dbPath)
        let runtime2 = NativeMacCompanionRuntime(
            database: db2,
            workspacesRoot: workspacesRoot,
            credentials: DatabaseCliLoginCredentials(database: db2)
        )
        let engine2 = ChatFixtureEngine()
        let profile2 = MacBotExecutionProfile(
            id: created.id,
            threadId: created.threadId,
            engineId: engine2.engineId,
            modelId: created.modelSelection.model
        )
        try await runtime2.registerBot(profile2, driver: engine2)
        var report2 = MacBotRegistrationReport()
        report2.registered = [created.id]
        let chat2 = NativeDesktopChat(database: db2, runtime: runtime2, registration: { report2 })
        let reopened = try await chat2.start()

        #expect(reopened.nativeBots == [created.id])
        #expect(reopened.snapshot.fleet.bots.count == 1)
        #expect(reopened.snapshot.fleet.bots.first?.id == created.id)
        #expect(reopened.snapshot.fleet.bots.first?.messages?.map(\.text) == ["first turn", "hi from native"])
    }

    @Test("Default bot naming avoids collisions and unsupported engines leave SQLite untouched")
    func createBotNamingAndValidation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let chat = fixture.chat(registered: [])

        let first = try await chat.createBot(driver: fixture.engine)
        let second = try await chat.createBot(driver: fixture.engine)
        #expect(first.name == "Bot 1")
        #expect(second.name == "Bot 2")

        let countBeforeFailure = try await fixture.database.loadBots().count
        await #expect(throws: NativeDesktopCreateBotError.unsupportedEngine("unknown-engine")) {
            _ = try await chat.createBot(engineInstanceId: "unknown-engine", driver: fixture.engine)
        }
        let countAfterFailure = try await fixture.database.loadBots().count
        #expect(countAfterFailure == countBeforeFailure)
    }

    @Test("DatabaseCliLoginCredentials reloads on miss after direct store insert and invalidates on unregister")
    func credentialCacheReloadsOnNewBot() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("cred-cache-miss-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let database = try DatabaseService(path: ":memory:")
        let credentials = DatabaseCliLoginCredentials(database: database)
        let runtime = NativeMacCompanionRuntime(
            database: database,
            workspacesRoot: base.appendingPathComponent("workspaces", isDirectory: true),
            credentials: credentials
        )

        // Populate cache while table is empty.
        let beforeInsert = try await credentials.credentials(forBotId: "bot-new")
        guard case .unavailable = beforeInsert else {
            Issue.record("Expected unavailable credentials before inserting the bot")
            return
        }

        // Direct SQLite insert (importer / headless path) must resolve immediately on miss.
        let record = StoredBotRecord(
            id: "bot-new",
            name: "Bot 1",
            threadId: "thread-new",
            createdAt: 1,
            rawJSON: Self.botJSON(id: "bot-new", threadId: "thread-new")
        )
        try await database.upsertBot(record)

        let afterInsert = try await credentials.credentials(forBotId: "bot-new")
        guard case .available = afterInsert else {
            Issue.record("Expected credentials to reload on miss after direct store insert")
            return
        }

        // Deleting from SQLite + unregistering must invalidate positive cache hits immediately.
        try await runtime.macExecutionContext.register(MacBotExecutionProfile(
            id: "bot-new",
            threadId: "thread-new",
            engineId: "claude"
        ))
        let warmedHit = try await credentials.credentials(forBotId: "bot-new")
        guard case .available = warmedHit else {
            Issue.record("Expected registered bot credentials to be available")
            return
        }
        try await database.deleteBot(id: "bot-new")
        await runtime.macExecutionContext.unregister(botId: "bot-new")

        let afterDelete = try await credentials.credentials(forBotId: "bot-new")
        guard case .unavailable = afterDelete else {
            Issue.record("Expected unregister after deleteBot to invalidate cached credentials immediately")
            return
        }
    }

    @Test("A room made on the native engine is listed with its own conversation and answers in")
    func aRoomIsMadeListedAndAnsweredIn() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        try await fixture.register("bot-b", thread: "thread-b")
        try await fixture.register("bot-c", thread: "thread-c")
        let chat = fixture.chat(registered: ["bot-a", "bot-b"])
        _ = try await chat.start()

        let room = try await chat.createRoom(name: "Launch Crew", memberIds: ["bot-a", "bot-b"])
        #expect(room.name == "Launch Crew")
        #expect(room.memberIds == ["bot-a", "bot-b"])
        // The room answers on one of its members, and it has its own
        // conversation rather than one of the bots'.
        #expect(room.defaultResponder.botId == "bot-a")
        #expect(room.threadId != "thread-a")
        #expect(room.threadId != "thread-b")

        // The roster lists the room, with the transcript of its own thread.
        let source = NativeDesktopFleetSource(database: fixture.database)
        let snapshot = try await source.snapshot()
        let listed = try #require(snapshot.fleet.groups.first)
        #expect(listed.id == room.id)
        #expect(listed.threadId == room.threadId)
        #expect(listed.memberIds == ["bot-a", "bot-b"])
        #expect(listed.messages?.isEmpty != false)

        // A message in the room runs on the member that answers it, and it
        // lands in the room's conversation.
        for await _ in try await chat.send(
            botId: "bot-a", threadId: room.threadId, text: "room turn", roomId: room.id
        ) {}
        let input = try #require(await fixture.engine.inputs.first)
        #expect(input.threadId == room.threadId)
        #expect(input.prompt == "room turn")
        let transcript = try await source.recentTranscript(threadId: room.threadId)
        #expect(transcript.messages.map(\.text) == ["room turn", "hi from native"])
        // The bots' own conversations are untouched by the room's turn.
        let botThread = try await source.recentTranscript(threadId: "thread-a")
        #expect(botThread.messages.isEmpty)
        // And the room's conversation is not the responder's, so it does
        // not turn up in that bot's conversation list.
        let bots = try await source.snapshot().fleet.bots
        let responder = try #require(bots.first { $0.id == "bot-a" })
        #expect(responder.tasks?.contains { $0.threadId == room.threadId } != true)

        // A bot that is not a member cannot answer in the room, even
        // though it has an engine on this Mac.
        await #expect(throws: NativeDesktopChatError.roomNotOwned(roomId: room.id)) {
            _ = try await chat.send(
                botId: "bot-c", threadId: room.threadId, text: "not a member", roomId: room.id
            )
        }
        let afterRefusal = try await source.recentTranscript(threadId: room.threadId)
        #expect(afterRefusal.messages.map(\.text) == ["room turn", "hi from native"])
    }

    @Test("An owned secondary conversation survives reopening and sends to its own history")
    func secondaryConversationPersistsAndRunsInIsolation() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        try await fixture.database.insertMessage(MessageRecord(
            id: "main-message", threadId: "thread-a", role: "user", kind: "text",
            content: "main history", createdAt: 1, model: nil
        ))

        let created = try await chat.createThread(botId: "bot-a")
        #expect(created.threadId != "thread-a")
        #expect(created.title == "New Thread")
        #expect(try await chat.recentTranscript(threadId: created.threadId).messages.isEmpty)

        let reopened = try DatabaseService(path: fixture.base.appendingPathComponent("native.sqlite").path)
        let source = NativeDesktopFleetSource(database: reopened)
        let loadedBots = try await source.snapshot().fleet.bots
        let loaded = try #require(loadedBots.first { $0.id == "bot-a" })
        #expect(loaded.threadId == "thread-a")
        #expect(loaded.tasks == [created])
        #expect(loaded.messages?.map(\.text) == ["main history"])
        #expect(loadedBots.first { $0.id == "bot-b" }?.tasks == nil)
        #expect(await fixture.runtime.macExecutionContext.registeredProfile(forBotId: "bot-a")?.threadId == "thread-a")
        #expect(try await reopened.loadBots().first { $0.id == "bot-a" }?.threadId == "thread-a")

        for await _ in try await chat.send(botId: "bot-a", threadId: created.threadId, text: "secondary") {}
        let input = try #require(await fixture.engine.inputs.first)
        #expect(input.threadId == created.threadId)
        #expect(input.prompt == "secondary")
        #expect(input.workingDirectory?.hasSuffix("/bot-a") == true)
        #expect(input.environment["FIXTURE_TOKEN"] == "present")
        let secondary = try await source.recentTranscript(threadId: created.threadId)
        let main = try await source.recentTranscript(threadId: "thread-a")
        #expect(secondary.messages.map(\.text) == ["secondary", "hi from native"])
        #expect(main.messages.map(\.text) == ["main history"])

        _ = try await fixture.runtime.runtime.engineSwitch.switchBackToNodeHarness(botId: "bot-a")
        await #expect(throws: NativeDesktopChatError.runtimeNotNative(botId: "bot-a")) {
            _ = try await chat.send(botId: "bot-a", threadId: created.threadId, text: "after handback")
        }
        #expect(await fixture.engine.prompts == ["secondary"])
    }

    @Test("New Thread rejects empty, missing, foreign, and archived source conversations")
    func newThreadRejectsUnavailableSourceConversations() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let secondary = try await chat.createThread(botId: "bot-a")
        for threadId in ["thread-b", secondary.threadId] {
            try await fixture.database.insertMessage(.init(
                id: "history-" + threadId, threadId: threadId, role: "user", content: "Existing history"
            ))
        }
        // No transcript page for this secondary conversation has been loaded in the window.
        #expect(try await chat.hasNewConversationHistory(botId: "bot-a", threadId: secondary.threadId))
        #expect(try await !chat.hasNewConversationHistory(botId: "bot-a", threadId: "thread-a"))
        await #expect(throws: (any Error).self) {
            _ = try await chat.hasNewConversationHistory(botId: "bot-a", threadId: "thread-b")
        }
        let archived = try await chat.setThreadArchived(
            botId: "bot-a", threadId: secondary.threadId, expectedArchivedAt: nil, archived: true
        )
        let threadsBefore = try await fixture.database.loadThreads()
        let source = NativeDesktopFleetSource(database: fixture.database)

        for threadId in ["thread-a", "missing-thread", "thread-b", archived.threadId] {
            await #expect(throws: (any Error).self, "Source conversation \(threadId)") {
                _ = try await chat.createThread(botId: "bot-a", afterConversation: threadId)
            }
        }
        #expect(try await fixture.database.loadThreads() == threadsBefore)
        #expect(try await source.botSummary(id: "bot-a")?.tasks == [archived])
        #expect(try await source.botSummary(id: "bot-b")?.tasks == nil)
        #expect(await fixture.engine.inputs.isEmpty)
    }

    @Test("New Thread requires an idle native bot and leaves the old conversation intact")
    func newThreadRequiresIdleBotAndPreservesSourceConversation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let secondary = try await chat.createThread(botId: "bot-a")
        try await fixture.database.insertMessage(.init(
            id: "source-message", threadId: secondary.threadId, role: "user", content: "Source history"
        ))
        let source = NativeDesktopFleetSource(database: fixture.database)
        let threadsBefore = try await fixture.database.loadThreads()
        let tasksBefore = try #require(try await source.botSummary(id: "bot-a")?.tasks)
        let switcher = await fixture.runtime.runtime.engineSwitch
        try await switcher.beginTurn(botId: "bot-a", callerRuntime: .nativeSwift, turnId: "new-thread-fixture")
        await #expect(throws: (any Error).self) {
            _ = try await chat.createThread(botId: "bot-a", afterConversation: secondary.threadId)
        }
        #expect(try await fixture.database.loadThreads() == threadsBefore)
        #expect(try await source.botSummary(id: "bot-a")?.tasks == tasksBefore)
        await switcher.endTurn(botId: "bot-a", turnId: "new-thread-fixture")

        let created = try await chat.createThread(botId: "bot-a", afterConversation: secondary.threadId)
        #expect(!threadsBefore.contains { $0.id == created.threadId })
        #expect(created.title == "New Thread")
        #expect(try await source.recentTranscript(threadId: created.threadId).messages.isEmpty)
        #expect(try await source.recentTranscript(threadId: secondary.threadId).messages.map(\.text) == ["Source history"])
        let bot = try #require(try await source.botSummary(id: "bot-a"))
        #expect(bot.threadId == "thread-a")
        #expect(Set(bot.tasks ?? []) == Set(tasksBefore + [created]))
        #expect(await fixture.engine.inputs.isEmpty)
    }

    @Test("A racing send waits for the idle conversation transaction", arguments: [false, true])
    func newThreadReservationDefersNativeDispatch(refuseInsert: Bool) async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let switcher = await fixture.runtime.runtime.engineSwitch
        let gate = NativeMutationFixtureGate()
        let database = fixture.database
        try await database.insertMessage(.init(
            id: "history", threadId: "thread-a", role: "user", content: "Original"
        ))
        let claimed: NativeMacQueueRecord?
        if refuseInsert {
            _ = try await database.enqueueNativeMacSend(
                submissionID: UUID(), botId: "bot-a", threadId: "thread-a",
                text: "waiting message", prompt: "waiting message", attachmentCount: 0, digest: "fixture"
            )
            claimed = try #require(try await database.claimNativeMacSend(botId: "bot-a"))
        } else {
            claimed = nil
        }
        let queuedChat = fixture.runtime.makeDesktopChatService()
        let reservation = Task {
            try await switcher.createIdleDesktopConversation(botId: "bot-a") {
                await gate.wait()
                let thread = ThreadRecord(id: "new", title: "New", botId: "bot-a", createdAt: 2, updatedAt: 2)
                try await database.insertAfterIdleConversation(thread, sourceID: "thread-a")
            }
        }
        await gate.waitForEntry()
        let delivery = Task {
            if let claimed {
                for await _ in try await queuedChat.sendFromMacQueue(claimed, authorization: .init()) {}
            } else {
                for await _ in try await chat.send(botId: "bot-a", threadId: "thread-a", text: "waiting message") {}
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await switcher.waitingForDesktopConversation(botId: "bot-a") == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(await switcher.waitingForDesktopConversation(botId: "bot-a") == 1)
        #expect(await fixture.engine.inputs.isEmpty)
        await gate.release()
        if refuseInsert {
            await #expect(throws: NativeDesktopBotManagementError.botBusy) { try await reservation.value }
        } else {
            try await reservation.value
        }
        try await delivery.value
        #expect(await switcher.waitingForDesktopConversation(botId: "bot-a") == 0)
        #expect(await fixture.engine.prompts == ["waiting message"])
        if let claimed {
            #expect(try await database.loadMessage(id: claimed.entry.id)?.content == "waiting message")
            #expect(try await database.loadThread(id: "new") == nil)
        } else {
            #expect(try await database.loadThread(id: "new")?.botId == "bot-a")
        }
    }

    @Test("The Mac archives and restores a native conversation across SQLite reopen without activating it")
    func archiveAndRestoreNativeThread() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let created = try await chat.createThread(botId: "bot-a")
        try await fixture.database.insertMessage(.init(
            id: "secondary-message", threadId: created.threadId, role: "user", kind: "text",
            content: "keep this history", createdAt: 2, model: nil
        ))

        let archived = try await chat.setThreadArchived(
            botId: "bot-a", threadId: created.threadId, expectedArchivedAt: nil, archived: true
        )
        let stamp = try #require(archived.archivedAt)
        #expect(archived.supportsThreadArchive == nil)
        let reopened = try DatabaseService(path: fixture.base.appendingPathComponent("native.sqlite").path)
        let source = NativeDesktopFleetSource(database: reopened)
        let bot = try #require(try await source.botSummary(id: "bot-a"))
        #expect(bot.threadId == "thread-a")
        #expect(bot.tasks?.first { $0.threadId == created.threadId }?.archivedAt == stamp)
        #expect(try await source.recentTranscript(threadId: created.threadId).messages.map(\.text) == ["keep this history"])

        await #expect(throws: NativeDesktopThreadArchiveError.changed) {
            _ = try await chat.setThreadArchived(
                botId: "bot-a", threadId: created.threadId, expectedArchivedAt: nil, archived: false
            )
        }
        let restored = try await chat.setThreadArchived(
            botId: "bot-a", threadId: created.threadId, expectedArchivedAt: stamp, archived: false
        )
        #expect(restored.archivedAt == nil)
        let settled = try #require(try await source.botSummary(id: "bot-a"))
        let thread = try #require(settled.tasks?.first { $0.threadId == created.threadId })
        #expect(thread.archivedAt == nil)
        #expect(settled.threadId == "thread-a")
    }

    @Test("A saved bot archive rejects old send and queue targets until restore")
    func botArchiveStopsStaleDispatch() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let source = NativeDesktopFleetSource(database: fixture.database)
        let bot = try #require(try await source.botSummary(id: "bot-a"))
        try await chat.organizeBot(bot, patch: .archive)
        let archived = NativeDesktopChatError.threadArchived(threadId: bot.threadId)
        await #expect(throws: archived) {
            try await chat.requireWritableThread(botId: bot.id, threadId: bot.threadId)
        }
        await #expect(throws: archived) {
            _ = try await fixture.database.enqueueNativeMacSend(
                submissionID: UUID(), botId: bot.id, threadId: bot.threadId,
                text: "Stale", prompt: "Stale", attachmentCount: 0, digest: "fixture"
            )
        }
        let claim = try await fixture.database.claimCompanionPrompt(
            .init(id: "late", threadId: bot.threadId, role: "user", content: "Late"), botId: bot.id, roomId: nil
        )
        guard case .conversationUnavailable = claim else {
            Issue.record("An archived bot accepted a paired send")
            return
        }
        let hidden = try #require(try await source.botSummary(id: bot.id))
        try await chat.organizeBot(hidden, patch: .restore)
        try await chat.requireWritableThread(botId: bot.id, threadId: bot.threadId)
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("The Mac refuses to archive live or waiting work on its native runtime")
    func archiveRefusesActiveAndWaitingWork() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let switcher = await fixture.runtime.runtime.engineSwitch
        try await switcher.beginTurn(botId: "bot-a", callerRuntime: .nativeSwift, turnId: "live-archive-fixture")
        let source = NativeDesktopFleetSource(database: fixture.database)
        let bot = try #require(try await source.botSummary(id: "bot-a"))
        await #expect(throws: NativeDesktopThreadArchiveError.working) {
            try await chat.organizeBot(bot, patch: .archive)
        }
        try await chat.organizeBot(bot, patch: .pin(true))
        let updated = try #require(try await source.botSummary(id: "bot-a"))
        #expect(updated.pinned == true)
        #expect(updated.hidden != true)
        await #expect(throws: NativeDesktopThreadArchiveError.working) {
            _ = try await chat.setThreadArchived(botId: "bot-a", threadId: "thread-a", expectedArchivedAt: nil, archived: true)
        }
        await switcher.endTurn(botId: "bot-a", turnId: "live-archive-fixture")

        let wait = NativeEventWait(
            id: "archive-fixture-wait", botId: "bot-a", threadId: "thread-a", prompt: "continue",
            predicate: .botIdle, createdAt: 1, deadlineAt: 2, status: .held
        )
        try await fixture.database.saveNativeEventWait(wait)
        await #expect(throws: NativeDesktopThreadArchiveError.working) {
            _ = try await chat.setThreadArchived(botId: "bot-a", threadId: "thread-a", expectedArchivedAt: nil, archived: true)
        }
        try await fixture.database.deleteNativeEventWait(id: wait.id)
        let archived = try await chat.setThreadArchived(
            botId: "bot-a", threadId: "thread-a", expectedArchivedAt: nil, archived: true
        )
        let stamp = try #require(archived.archivedAt)
        try await fixture.database.saveNativeEventWait(wait)
        let restored = try await chat.setThreadArchived(
            botId: "bot-a", threadId: "thread-a", expectedArchivedAt: stamp, archived: false
        )
        #expect(restored.archivedAt == nil)
        #expect(try await fixture.database.loadNativeEventWaits() == [wait])
    }

    @Test func nativeProfilePatchesPreserveUnknownSettingsAndConversations() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        var raw = try #require(try JSONSerialization.jsonObject(with: Data(Self.botJSON(id: "bot-a", threadId: "thread-a").utf8)) as? [String: Any])
        raw["futureSetting"] = ["enabled": true, "mode": "fixture"]
        raw["avatarUrl"] = "/api/avatars/existing-fixture.png"
        try await fixture.database.upsertBot(StoredBotRecord(id: "bot-a", name: "bot-a", threadId: "thread-a",
            createdAt: 1, rawJSON: String(decoding: try JSONSerialization.data(withJSONObject: raw), as: UTF8.self)))
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let other = try await chat.createThread(botId: "bot-a")
        for thread in ["thread-a", other.threadId] {
            try await fixture.database.insertMessage(.init(id: "msg-" + thread, threadId: thread, role: "user", content: thread))
        }
        let renamed = try await chat.updateProfile(botId: "bot-a", patch: .init(name: "Ada", title: "Editor", notifications: true))
        #expect(renamed.name == "Ada" && renamed.title == "Editor" && renamed.notifications)
        #expect(renamed.id == "bot-a" && renamed.threadId == "thread-a")
        #expect(Set(renamed.tasks?.map(\.threadId) ?? []) == ["thread-a", other.threadId])
        #expect(renamed.messages == nil)
        let updated = try await chat.updateProfile(botId: "bot-a", patch: .init(description: "Checks drafts"))
        #expect(updated.name == "Ada" && updated.description == "Checks drafts")
        let television = try await chat.updateProfile(botId: "bot-a", patch: .init(avatarCrop: .tvface))
        #expect(television.avatarCrop == .tvface)
        #expect(television.name == "Ada")
        for crop in [AvatarCrop.circle, .rounded, .square] {
            await #expect(throws: NativeDesktopBotManagementError.unsupportedProfileFields) {
                _ = try await chat.updateProfile(botId: "bot-a", patch: .init(name: "Discarded", avatarCrop: crop))
            }
        }
        await #expect(throws: NativeDesktopBotManagementError.unsupportedProfileFields) {
            _ = try await chat.updateProfile(botId: "bot-a", patch: .init(
                name: "Discarded", avatarUrl: .set("/api/avatars/new-fixture.png"), avatarCrop: .mascot
            ))
        }
        let mascot = try await chat.updateProfile(botId: "bot-a", patch: .init(avatarCrop: .mascot))
        #expect(mascot.avatarCrop == .mascot)
        #expect(mascot.name == "Ada")
        await #expect(throws: NativeDesktopBotManagementError.unsupportedProfileFields) {
            _ = try await chat.updateProfile(botId: "bot-a", patch: .init(name: "Discarded", autoApprove: true))
        }
        // The model the bot runs on is editable here too, and the native
        // runtime reads it from the same record.
        let remodelled = try await chat.updateProfile(
            botId: "bot-a",
            patch: .init(modelSelection: ModelSelection(instanceId: "claude", model: "claude-opus-4-1"))
        )
        #expect(remodelled.modelSelection.instanceId == "claude")
        #expect(remodelled.modelSelection.model == "claude-opus-4-1")
        await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
            _ = try await chat.updateProfile(
                botId: "bot-a",
                patch: .init(modelSelection: ModelSelection(instanceId: "  ", model: ""))
            )
        }
        let reopened = try DatabaseService(path: fixture.base.appendingPathComponent("native.sqlite").path)
        let saved = try #require(try await reopened.loadBots().first { $0.id == "bot-a" })
        let object = try #require(try JSONSerialization.jsonObject(with: Data(saved.rawJSON.utf8)) as? [String: Any])
        #expect(saved.name == "Ada" && object["name"] as? String == "Ada")
        #expect((object["futureSetting"] as? [String: Any])?["mode"] as? String == "fixture")
        #expect(object["avatarUrl"] as? String == "/api/avatars/existing-fixture.png")
        #expect(object["avatarCrop"] as? String == "mascot")
        for thread in ["thread-a", other.threadId] {
            #expect(try await reopened.loadMessages(forThread: thread).map(\.content) == [thread])
        }
        // Stored profiles without a native driver remain editable.
        let imported = try await chat.updateProfile(botId: "bot-b", patch: .init(title: "Imported"))
        #expect(imported.title == "Imported")
    }

    @Test func nativeModelEditChangesTheNextTurnWithoutSwitchingDrivers() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        #expect(await chat.canEditModel(botId: "bot-a", instanceID: "claude"))
        #expect(await chat.canEditModel(botId: "bot-b", instanceID: "claude") == false)
        #expect(await chat.canEditModel(botId: "bot-a", instanceID: "codex") == false)
        let selection = ModelSelection(instanceId: "claude", model: "next-model")
        _ = try await chat.updateProfile(botId: "bot-a", patch: .init(name: "Saved", modelSelection: selection))
        for invalid in [
            ModelSelection(instanceId: "other", model: "next-model"),
            ModelSelection(instanceId: "claude", model: "-flag"),
            ModelSelection(instanceId: "claude", model: "next-model", contextCap: 123),
        ] {
            await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
                _ = try await chat.updateProfile(botId: "bot-a", patch: .init(name: "Rejected", modelSelection: invalid))
            }
        }
        await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
            _ = try await chat.updateProfile(botId: "bot-b", patch: .init(modelSelection: selection))
        }
        #expect(try await fixture.database.loadBot(id: "bot-a")?.name == "Saved")
        for await _ in try await chat.send(botId: "bot-a", threadId: "thread-a", text: "Which model?") {}
        let inputs = await fixture.engine.inputs
        #expect(inputs.count == 1)
        #expect(inputs.first?.modelId == "next-model")
    }

    @Test("Local backup settings require a matching registration and leave ordinary sends on the primary")
    func localBackupEditorRegistrationAndOrdinarySend() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let raw = Self.botJSON(id: "bot-a", threadId: "thread-a")
            .replacingOccurrences(of: #""instanceId":"claude","model":"sonnet""#,
                                  with: #""instanceId":"codex","model":"gpt-6-sol""#)
        try await fixture.database.upsertBot(StoredBotRecord(
            id: "bot-a", name: "bot-a", threadId: "thread-a", createdAt: 1, rawJSON: raw
        ))
        let bot = try JSONDecoder().decode(Bot.self, from: Data(raw.utf8))
        let edit = try #require(NativeCodexBackupEdit(
            bot: bot, primaryModel: "gpt-6.2-sol", models: ["gpt-6-luna"]
        ))
        let patch = BotProfilePatch(name: "With backup", modelSelection: edit.selection)
        let unregistered = fixture.chat(registered: [])
        await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
            _ = try await unregistered.updateProfile(botId: bot.id, patch: patch, backupEdit: edit)
        }
        let driver = ChatFixtureEngine(engineId: "codex")
        try await fixture.runtime.registerBot(
            MacBotExecutionProfile(id: bot.id, threadId: bot.threadId, engineId: "codex", modelId: "gpt-6-sol"),
            driver: driver
        )
        let chat = fixture.chat(registered: ["bot-a"])
        let started = try await chat.start()
        #expect(started.nativeBots == [bot.id])
        let saved = try await chat.updateProfile(botId: bot.id, patch: patch, backupEdit: edit)
        #expect(saved.modelSelection == edit.selection)
        var collision = saved.modelSelection
        collision.model = "gpt-6-luna"
        let conflicting = BotProfilePatch(modelSelection: collision)
        await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
            _ = try await chat.updateProfile(botId: bot.id, patch: conflicting)
        }
        await #expect(throws: NativeDesktopBotManagementError.invalidModelSelection) {
            _ = try await chat.updateProfile(botId: bot.id, patch: patch, backupEdit: edit)
        }
        for await _ in try await chat.send(botId: bot.id, threadId: bot.threadId, text: "Which model?") {}
        let attempts = await driver.inputs
        #expect(attempts.map(\.modelId) == ["gpt-6.2-sol"])
    }

    @Test func nativeModelEditPreservesStoredLimitsAndClearsFloatingSelection() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let raw = Self.botJSON(id: "bot-a", threadId: "thread-a").replacingOccurrences(
            of: #""model":"sonnet""#,
            with: #""model":"sonnet","latest":"sonnet","contextCap":2048,"futureOption":"untouched","fallbacks":[{"instanceId":"other","model":"old","futureKey":"preserve-me"}]"#
        )
        try await fixture.database.upsertBot(StoredBotRecord(
            id: "bot-a", name: "bot-a", threadId: "thread-a", createdAt: 1, rawJSON: raw
        ))
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let stored = try JSONDecoder().decode(Bot.self, from: Data(raw.utf8)).modelSelection
        let next = try #require(MacModelSettings.nativeSelection("  new-model  ", from: stored))
        let saved = try await chat.updateProfile(botId: "bot-a", patch: .init(modelSelection: next))
        #expect(saved.modelSelection.latest == nil)
        #expect(saved.modelSelection.contextCap == 2048)
        #expect(saved.modelSelection.model == "new-model")
        let record = try #require(try await fixture.database.loadBot(id: "bot-a"))
        #expect(record.rawJSON.contains("untouched"))
        #expect(record.rawJSON.contains("preserve-me"))
    }

    @Test func nativeModelEditsDoNotSelectAnotherProviderAccount() {
        for id in ["mcode", "muse", "unknown"] {
            let stored = ModelSelection(instanceId: id, model: "original")
            #expect(!MacModelSettings.canEditNativeModel(instanceID: id))
            #expect(MacModelSettings.nativeSelection("alternate", from: stored) == nil)
        }
    }

    @Test func nativeDeletionFencesInFlightWorkAndDeletesOnlyOwnedHistory() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        let chat = fixture.chat(registered: ["bot-a"])
        _ = try await chat.start()
        let other = try await chat.createThread(botId: "bot-a")
        for thread in ["thread-a", other.threadId, "thread-b"] {
            try await fixture.database.insertMessage(.init(id: "msg-" + thread, threadId: thread, role: "user", content: thread))
        }
        let switching = await fixture.runtime.runtime.engineSwitch
        try await switching.beginTurn(botId: "bot-a", callerRuntime: .nativeSwift, turnId: "admitted")
        await #expect(throws: NativeDesktopBotManagementError.botBusy) { try await chat.deleteBot(id: "bot-a") }
        #expect(try await fixture.database.containsBot(id: "bot-a"))
        await switching.endTurn(botId: "bot-a", turnId: "admitted")

        // A second caller cannot acquire ownership during a suspended removal.
        let gate = NativeMutationFixtureGate()
        let inspection = Task {
            try await switching.deleteDesktopBot(botId: "bot-a") { _ in
                await gate.wait()
                throw HostFixtureError.storeUnavailable
            }
        }
        await gate.waitForEntry()
        await #expect(throws: BotEngineSwitchError.transitionInProgress(botId: "bot-a")) {
            try await switching.beginTurn(botId: "bot-a", callerRuntime: .nativeSwift, turnId: "racing")
        }
        await gate.release()
        await #expect(throws: HostFixtureError.storeUnavailable) { try await inspection.value }
        try await chat.deleteBot(id: "bot-a")
        let reopened = try DatabaseService(path: fixture.base.appendingPathComponent("native.sqlite").path)
        #expect(try await !reopened.containsBot(id: "bot-a"))
        #expect(await fixture.runtime.macExecutionContext.registeredProfile(forBotId: "bot-a") == nil)
        #expect(await switching.owner(for: "bot-a") == .nodeHarness)
        for thread in ["thread-a", other.threadId] {
            #expect(try await reopened.loadThread(id: thread) == nil)
            #expect(try await reopened.loadMessages(forThread: thread).isEmpty)
        }
        #expect(try await reopened.loadMessages(forThread: "thread-b").map(\.content) == ["thread-b"])
        await #expect(throws: DatabaseError.notFound) {
            _ = try await chat.updateProfile(botId: "bot-a", patch: .init(name: "Stale"))
        }
        // An earlier startup snapshot must not recreate the deleted thread.
        await #expect(throws: DatabaseError.notFound) {
            try await switching.switchToNativeSwift(botId: "bot-a", historySnapshot: .init(botId: "bot-a",
                threads: [.init(id: "thread-a", title: "Old", botId: "bot-a")], messagesByThread: [:]), requiresStoredBot: true)
        }
        #expect(try await reopened.loadThread(id: "thread-a") == nil)
    }

    @Test func deleteRollbackPreservesWaitsAndCommittedDeletionRejectsStaleSnapshots() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        let runtime = fixture.runtime.runtime
        let chat = fixture.chat(registered: [])
        try await runtime.activate()
        let first = try await runtime.registerWait(botId: "bot-a", threadId: "thread-a",
                                                  prompt: "fixture A", predicate: .fileExists(relativePath: "a"))
        let other = try await runtime.registerWait(botId: "bot-b", threadId: "thread-b",
                                                  prompt: "fixture B", predicate: .fileExists(relativePath: "b"))
        let claimed = NativeEventWait(id: "spent-fixture", botId: "bot-a", predicate: .botIdle,
                                      createdAt: 1, deadlineAt: 500, status: .dispatching)
        try await fixture.database.saveNativeEventWait(claimed)
        #expect(try await fixture.database.claimNativeEventWaitDispatch(claimed))
        let stale = try await fixture.database.loadNativeEventWaits()

        // Fail the second part of the actual delete transaction after it has
        // removed its bot row.  A rollback must also leave the live wait usable.
        var raw: OpaquePointer?
        try #require(sqlite3_open_v2(fixture.base.appendingPathComponent("native.sqlite").path, &raw,
                                    SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(raw) }
        try #require(sqlite3_exec(raw, """
            CREATE TRIGGER fixture_refuse_thread_delete BEFORE DELETE ON threads
            BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END;
            """, nil, nil, nil) == SQLITE_OK)
        await #expect(throws: DatabaseError.self) { try await chat.deleteBot(id: "bot-a") }
        #expect(try await fixture.database.containsBot(id: "bot-a"))
        #expect(await runtime.waitRegistry.wait(id: first.id)?.status == .pending)
        #expect(try await fixture.database.loadNativeEventWaits() == stale)

        try #require(sqlite3_exec(raw, "DROP TRIGGER fixture_refuse_thread_delete", nil, nil, nil) == SQLITE_OK)
        try await chat.deleteBot(id: "bot-a")
        #expect(await runtime.waitRegistry.wait(id: first.id) == nil)
        await #expect(throws: NativeEventWaitError.invalidBotId) {
            try await runtime.waitRegistry.register(botId: "bot-a", predicate: .botIdle)
        }
        let persistence = DatabaseNativeEventWaitPersistence(database: fixture.database, requiringRegisteredBots: true)
        try await persistence.saveSnapshot(stale)
        #expect(try await fixture.database.loadNativeEventWaits() == [other])
        #expect(try await fixture.database.hasNativeEventWaitDispatchClaim(id: claimed.id))
        await runtime.shutdown()
    }

    #if os(macOS)
    @Test("The desktop room entry points update the window and survive reopening")
    func roomUpdatesDesktopStateAndReopens() async throws {
        let fixture = try await makeFixture(persistentStore: true)
        defer { fixture.cleanup() }
        try await fixture.register("bot-a", thread: "thread-a")
        try await fixture.register("bot-b", thread: "thread-b")
        let chat = fixture.chat(registered: ["bot-a", "bot-b"])
        var state = CompanionState()
        state.hydrate(try await chat.start().snapshot.fleet)

        let room = try await chat.createRoom(MacNewRoomForm.submission(
            name: "Fixture Room", roster: ["bot-b", "bot-a"], members: ["bot-a", "bot-b"],
            responderKind: "everyone", leadBotId: "", cwd: "", bulletin: ""
        ))
        #expect(room.supportsScopedMessagePins == true)
        state.apply(.room(room))

        let round = try await chat.send(roomId: room.id, threadId: room.threadId, text: "hello room")
        for await frame in round.frames {
            state.apply(frame)
        }

        let transcript = try #require(state.messages[room.threadId])
        #expect(state.rooms.first?.name == "Fixture Room")
        #expect(state.rooms.first?.isWorking == false)
        #expect(transcript.map(\.text) == ["hello room", "hi from native", "hi from native"])
        #expect(transcript.compactMap(\.from?.botId) == ["bot-b", "bot-a"])
        #expect(await fixture.engine.inputs.map(\.botId) == ["bot-b", "bot-a"])

        let reopened = try DatabaseService(path: fixture.base.appendingPathComponent("native.sqlite").path)
        let source = NativeDesktopFleetSource(database: reopened)
        try await chat.changeRoomOrganization(room, change: .rename("Renamed Room"))
        try await chat.changeRoomOrganization(room, change: .section("Launch"))
        let snapshot = try await source.snapshot().fleet
        #expect(snapshot.groups.first?.id == room.id)
        #expect(snapshot.groups.first?.name == "Renamed Room")
        #expect(snapshot.groups.first?.section == "Launch")
        #expect(snapshot.groups.first?.messages == transcript)
        #expect(snapshot.bots.allSatisfy { $0.messages?.isEmpty ?? true })
    }
    #endif

    // MARK: - Fixture

    private func prepareMacBackup(
        in fixture: Fixture, driver: MacBackupFixtureEngine, botId: String = "bot-a", threadId: String = "thread-a"
    ) async throws -> NativeMacModelBackup {
        let raw = try await saveMacBackupBot(in: fixture, botId: botId, threadId: threadId)
        try await fixture.runtime.registerBot(
            MacBotExecutionProfile(id: botId, threadId: threadId, engineId: "codex", modelId: "gpt-6-sol"),
            driver: driver
        )
        let bot = try JSONDecoder().decode(Bot.self, from: Data(raw.utf8))
        return try #require(NativeMacModelBackup.choices(for: bot, threadID: threadId).first)
    }

    @discardableResult
    private func saveMacBackupBot(
        in fixture: Fixture, botId: String = "bot-a", threadId: String = "thread-a",
        slots: String = #"[{"instanceId":"codex","model":"gpt-6-luna"},{"instanceId":"codex","model":"gpt-5.4-mini"}]"#
    ) async throws -> String {
        let raw = Self.botJSON(id: botId, threadId: threadId).replacingOccurrences(
            of: #"{"instanceId":"claude","model":"sonnet"}"#,
            with: """
            {"instanceId":"codex","model":"gpt-6-sol","fallbacks":\(slots)}
            """
        )
        try await fixture.database.upsertBot(StoredBotRecord(
            id: botId, name: botId, threadId: threadId, createdAt: 1, rawJSON: raw
        ))
        return raw
    }

    private struct Fixture {
        let base: URL
        let database: DatabaseService
        let runtime: NativeMacCompanionRuntime
        let engine: ChatFixtureEngine

        func owner(_ botId: String) async -> BotRuntimeOwner {
            await runtime.runtime.engineSwitch.owner(for: botId)
        }

        func register(_ botId: String, thread threadId: String) async throws {
            try await runtime.registerBot(
                MacBotExecutionProfile(id: botId, threadId: threadId, engineId: ChatFixtureEngine.id),
                driver: engine
            )
        }

        func chat(registered: [String]) -> NativeDesktopChat {
            let report: MacBotRegistrationReport = {
                var report = MacBotRegistrationReport()
                report.registered = registered
                return report
            }()
            return NativeDesktopChat(database: database, runtime: runtime, registration: { report })
        }

        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    private func makeFixture(persistentStore: Bool = false) async throws -> Fixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("desktop-chat-host-\(UUID().uuidString)", isDirectory: true)
        let database = try DatabaseService(
            path: persistentStore ? base.appendingPathComponent("native.sqlite").path : ":memory:"
        )
        for (botId, threadId) in [("bot-a", "thread-a"), ("bot-b", "thread-b")] {
            try await database.upsertBot(StoredBotRecord(
                id: botId, name: botId, threadId: threadId, createdAt: 1, rawJSON: Self.botJSON(id: botId, threadId: threadId)
            ))
            try await database.upsertThread(
                ThreadRecord(id: threadId, title: botId, botId: botId, createdAt: 1, updatedAt: 1)
            )
        }
        let runtime = NativeMacCompanionRuntime(
            database: database,
            workspacesRoot: base.appendingPathComponent("workspaces", isDirectory: true),
            credentials: ChatFixtureCredentials()
        )
        return Fixture(base: base, database: database, runtime: runtime, engine: ChatFixtureEngine())
    }

    private static func runtime(over database: DatabaseService) -> NativeMacCompanionRuntime {
        NativeMacCompanionRuntime(
            database: database,
            workspacesRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("desktop-chat-host-\(UUID().uuidString)", isDirectory: true)
        )
    }

    private static func botJSON(id: String, threadId: String) -> String {
        """
        {"id":"\(id)","threadId":"\(threadId)","name":"\(id)","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
        """
    }
}

private enum HostFixtureError: Error, Equatable {
    case storeUnavailable, missingActivity
}

private final class BuildCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private struct ChatFixtureCredentials: NativeServiceCredentialSource {
    func credentials(forBotId botId: String) async throws -> NativeServiceCredentialResult {
        .available(environment: ["FIXTURE_TOKEN": "present"])
    }
}

private actor MacBackupFixtureEngine: EngineDriver {
    static let quotaError = TurnEvent.error(code: "quota_exceeded", message: "Weekly usage limit reached")
    nonisolated let engineId = "codex"
    private(set) var inputs: [TurnInput] = []
    private var turns: [[TurnEvent]]

    init(turns: [[TurnEvent]]) {
        self.turns = turns
    }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        inputs.append(input)
        guard !turns.isEmpty else {
            throw EngineDriverError.protocolError(code: "unexpected_attempt", message: "Unexpected fixture attempt")
        }
        let events = turns.removeFirst()
        return AsyncStream { output in
            for event in events { output.yield(event) }
            output.finish()
        }
    }

    func cancelTurn(threadId: String) async {}
}

private actor ChatFixtureEngine: EngineDriver {
    static let id = EngineMatrixID.claude.rawValue
    nonisolated let engineId: String
    init(engineId: String = ChatFixtureEngine.id) { self.engineId = engineId }
    private(set) var inputs: [TurnInput] = []
    private(set) var boundPresets: [Bool] = []
    private(set) var cancelledThreads: [String] = []
    private var failure: EngineDriverError?
    private var pending: [String: AsyncStream<TurnEvent>.Continuation] = [:]
    private var holdsReplies = false
    var prompts: [String] { inputs.map(\.prompt) }

    func failWith(_ error: EngineDriverError) {
        failure = error
    }

    func holdReplies() { holdsReplies = true }

    private var turnInspector: (@Sendable (TurnInput) async throws -> Void)?

    func inspectTurns(_ inspect: @escaping @Sendable (TurnInput) async throws -> Void) {
        turnInspector = inspect
    }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        try await turnInspector?(input)
        inputs.append(input)
        let scope = NativeCodexPresetScope.current
        boundPresets.append(scope?.matches(input) == true && scope?.generation != nil && scope?.attempt != nil)
        if let failure { throw failure }
        if holdsReplies {
            let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
            pending[input.threadId] = continuation
            continuation.yield(.textDelta("hi from native"))
            return stream
        }
        return AsyncStream { continuation in
            continuation.yield(.textDelta("hi from native"))
            continuation.yield(.completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1))
            continuation.finish()
        }
    }

    func complete(threadId: String) {
        guard let continuation = pending.removeValue(forKey: threadId) else { return }
        continuation.yield(.completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1))
        continuation.finish()
    }

    func cancelTurn(threadId: String) async {
        guard let continuation = pending.removeValue(forKey: threadId) else { return }
        cancelledThreads.append(threadId)
        continuation.finish()
    }
}

private actor NativeMutationFixtureGate {
    private var suspended: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            suspended = continuation
            observer?.resume()
            observer = nil
        }
    }

    func waitForEntry() async {
        if suspended != nil { return }
        await withCheckedContinuation { observer = $0 }
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}
