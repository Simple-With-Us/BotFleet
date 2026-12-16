import Foundation
import Testing
@testable import CompanionCore

@Suite("Paired Native Chat Interactions", .timeLimit(.minutes(1)))
struct NativeCompanionChatInteractionTests {
    private let botID = "fixture-bot"
    private let threadID = "thread-\u{00E9}"
    private let siblingID = "thread-e\u{0301}"

    @Test func persistedReplayBelongsToTheOriginalPairing() async throws {
        let (original, driver, database) = try await fixture()
        let destination = NativeCompanionChat.Destination(botId: botID, threadId: threadID)
        let requestID = "fixture-replay"
        let text = "Send once"
        var frames = await original.events().makeAsyncIterator()
        let accepted = try await original.submit(destination, text: text, requestID: requestID, deviceID: "original")
        #expect(accepted.messageId == requestID)
        let echoed = try #require(await nextPrompt(&frames))
        #expect(echoed.id == requestID)
        #expect(echoed.text == text)
        let originalGeneration = try #require(await original.generation(for: destination))
        #expect(await original.interrupt(destination, generation: originalGeneration))

        // A fresh actor has no record of the first admission except the durable prompt.
        let restarted = makeChat(database, driver: driver)
        await #expect(throws: NativeCompanionChat.Failure.conflict) {
            _ = try await restarted.submit(destination, text: text, requestID: requestID, deviceID: "replacement")
        }
        let retry = try await restarted.submit(destination, text: text, requestID: requestID, deviceID: "original")
        #expect(retry == accepted)
        #expect(await restarted.generation(for: destination) == nil)
        #expect(try await database.loadRecentMessages(forThread: threadID).messages.map(\.id) == [requestID])

        let independent = try await restarted.submit(
            destination, text: text, requestID: "replacement-send", deviceID: "replacement"
        )
        #expect(independent.messageId == "replacement-send")
        let rows = try await database.loadRecentMessages(forThread: threadID).messages
        #expect(Set(rows.map(\.id)) == [requestID, independent.messageId])
    }

    @Test func anUnownedLegacyPromptCannotSupplyAReplayReceipt() async throws {
        let (chat, _, database) = try await fixture()
        let legacy = MessageRecord(id: "legacy-request", threadId: threadID, role: "user", content: "Stored prompt")
        try await database.insertMessage(legacy)
        await #expect(throws: NativeCompanionChat.Failure.conflict) {
            _ = try await chat.submit(
                .init(botId: botID, threadId: threadID), text: legacy.content, requestID: legacy.id,
                deviceID: "fixture"
            )
        }
        #expect(try await database.loadMessage(id: legacy.id) == legacy)
    }

    @Test func onlyTheExactLiveRequestCanDeliverAndSettle() async throws {
        let (chat, driver, database) = try await fixture()
        var events = await chat.events().makeAsyncIterator()
        let device = NativeApprovalAuthorization()
        let revoked = NativeApprovalAuthorization()
        revoked.invalidate()
        let requestID = "fixture-permission"
        await #expect(throws: NativeCompanionChat.Failure.invalidRequestID) {
            _ = try await chat.submit(
                .init(botId: botID, threadId: threadID), text: "Permission", requestID: "native-approval-forged",
                deviceID: "original", authorization: device
            )
        }
        let receipt = try await chat.submit(
            .init(botId: botID, threadId: threadID), text: "Permission", requestID: requestID,
            deviceID: "original", authorization: device
        )
        #expect(receipt.messageId == requestID)
        let opened = try #require(await nextCard(&events, patch: false))
        let card = try #require(opened.card)
        let request = try #require(card.requestId)
        #expect(card.isPending && card.isPermission)
        #expect(card.options == ["Allow Once", "Deny"])
        #expect(await chat.approvalSnapshot().messages[Data(threadID.utf8)] == [opened])
        #expect(await chat.approvalSnapshot().messages[Data(siblingID.utf8)] == nil)
        #expect(!(await chat.respondToApproval(threadId: siblingID, requestId: request, allow: true, authorization: device)))
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Allow Once", authorization: device)))
        #expect(!(await chat.respondToApproval(threadId: threadID, requestId: request, allow: true, authorization: revoked)))
        #expect(await chat.respondToApproval(threadId: threadID, requestId: request, allow: false, authorization: device))
        #expect(await driver.deliveries == ["deny"])
        #expect(!(await chat.respondToApproval(threadId: threadID, requestId: request, allow: true, authorization: device)))
        let settled = try #require(await nextCard(&events, patch: true))
        #expect(settled.id == opened.id)
        #expect(settled.card?.answered == "Deny")
        #expect(await chat.approvalSnapshot().messages[Data(threadID.utf8)] == [settled])
        #expect(try await database.loadMessage(id: settled.id) == nil)
    }

    @Test func revocationAndStopDismissOnlyTheCapturedTurn() async throws {
        let (chat, driver, _) = try await fixture()
        var events = await chat.events().makeAsyncIterator()
        let oldDevice = NativeApprovalAuthorization()
        let newDevice = NativeApprovalAuthorization()
        let destination = NativeCompanionChat.Destination(botId: botID, threadId: threadID)
        _ = try await chat.submit(destination, text: "Question", requestID: "first", deviceID: "original", authorization: oldDevice)
        let initialGeneration = try #require(await chat.generation(for: destination))
        let first = try #require(await nextCard(&events, patch: false))
        let request = try #require(first.card?.requestId)
        #expect(first.card?.isPermission == false)
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "summary", authorization: newDevice)))
        await chat.closeInteractions(deviceID: "different-device")
        #expect(await chat.approvalSnapshot().messages[Data(threadID.utf8)] == [first])

        oldDevice.invalidate()
        await chat.closeInteractions(deviceID: "original")
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Summary", authorization: newDevice)))
        let expired = try #require(await nextCard(&events, patch: true))
        #expect(expired.id == first.id && expired.card?.dismissed == true)
        if await chat.generation(for: destination) != nil { await waitForIdle(&events, destination: destination) }

        _ = try await chat.submit(destination, text: "Question", requestID: "second", deviceID: "replacement", authorization: newDevice)
        let second = try #require(await nextCard(&events, patch: false))
        let secondRequest = try #require(second.card?.requestId)
        #expect(first.id != second.id)
        #expect(!(await chat.interrupt(destination, generation: initialGeneration)))
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Summary", authorization: newDevice)))
        #expect(await chat.approvalSnapshot().messages[Data(threadID.utf8)] == [second])
        let replacementGeneration = try #require(await chat.generation(for: destination))
        #expect(await chat.interrupt(destination, generation: replacementGeneration))
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: secondRequest, answer: "Summary", authorization: newDevice)))
        let stopped = try #require(await nextCard(&events, patch: true))
        #expect(stopped.id == second.id && stopped.card?.dismissed == true)
        #expect(await driver.stoppedIDs == ["second"])
        #expect(await driver.deliveries.isEmpty)
    }

    @Test func failedProviderDeliveryDoesNotRecordAnAnswer() async throws {
        let (chat, driver, _) = try await fixture(deliver: false)
        var events = await chat.events().makeAsyncIterator()
        let device = NativeApprovalAuthorization()
        _ = try await chat.submit(.init(botId: botID, threadId: threadID), text: "Question", requestID: "failed", deviceID: "fixture")
        let opened = try #require(await nextCard(&events, patch: false))
        let request = try #require(opened.card?.requestId)
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Summary", authorization: device)))
        let settled = try #require(await nextCard(&events, patch: true))
        #expect(settled.id == opened.id)
        #expect(settled.card?.dismissed == true && settled.card?.answered == nil)
        #expect(await driver.deliveries.isEmpty)
    }

    private func fixture(deliver: Bool = true) async throws -> (NativeCompanionChat, PairedInteractionDriver, DatabaseService) {
        let database = try DatabaseService(path: ":memory:")
        try await database.upsertBot(.init(id: botID, name: "Fixture", createdAt: 1, rawJSON: "{}"))
        for id in [threadID, siblingID] {
            try await database.upsertThread(.init(id: id, title: "Conversation", botId: botID))
        }
        let driver = PairedInteractionDriver(database: database, deliver: deliver)
        return (makeChat(database, driver: driver), driver, database)
    }

    private func makeChat(_ database: DatabaseService, driver: PairedInteractionDriver) -> NativeCompanionChat {
        NativeCompanionChat(database: database, stop: { _, messageID in
            await driver.stop(messageID)
        }, send: { _, threadID, text, messageID in
            try await driver.start(threadID: threadID, text: text, messageID: messageID)
        })
    }

    private func nextPrompt(_ events: inout AsyncStream<NativeCompanionChat.Event>.AsyncIterator) async -> Message? {
        while let event = await events.next() {
            if case .frame(.message(_, let message)) = event, message.role == .user { return message }
        }
        return nil
    }

    private func nextCard(
        _ events: inout AsyncStream<NativeCompanionChat.Event>.AsyncIterator, patch: Bool
    ) async -> Message? {
        while let event = await events.next() {
            if case .interaction(.message(_, let card)) = event, !patch { return card }
            if case .interaction(.messagePatch(_, let card)) = event, patch { return card }
        }
        return nil
    }

    private func waitForIdle(
        _ events: inout AsyncStream<NativeCompanionChat.Event>.AsyncIterator,
        destination: NativeCompanionChat.Destination
    ) async {
        while let event = await events.next() {
            if case .busy(let thread, false) = event, thread == destination { return }
        }
    }
}

private actor PairedInteractionDriver {
    private let database: DatabaseService
    private let deliver: Bool
    private(set) var deliveries: [String] = []
    private(set) var stoppedIDs: [String] = []

    init(database: DatabaseService, deliver: Bool) {
        self.database = database
        self.deliver = deliver
    }

    func start(threadID: String, text: String, messageID: String) async throws -> AsyncStream<Frame> {
        try await database.insertMessage(.init(id: messageID, threadId: threadID, role: "user", content: text))
        let (stream, frames) = AsyncStream<Frame>.makeStream()
        Task {
            await ask(text: text)
            frames.yield(.runtime(.init(type: "turn.completed", threadId: threadID)))
            frames.finish()
        }
        return stream
    }

    func stop(_ messageID: String) { stoppedIDs.append(messageID) }

    private func ask(text: String) async {
        guard let turn = NativeInteractiveApprovalBroker.providerTurn else { return }
        if text == "Permission" {
            guard let reply = await turn.requestForDelivery(tool: "Fixture Tool", description: "Approve a fixture?") else { return }
            let delivered = deliver && reply.canDeliver
            if delivered { deliveries.append(reply.value == .allowOnce ? "allow" : "deny") }
            reply.recordDelivery(delivered)
        } else if let question = NativeInteractiveApprovalBroker.Question(
            title: "Choose Format", prompt: "What shape?", choices: [.init(label: "Summary", detail: "A short reply")]
        ), let reply = await turn.askForDelivery(question) {
            let delivered = deliver && reply.canDeliver
            if delivered { deliveries.append(reply.value) }
            reply.recordDelivery(delivered)
        }
    }
}
