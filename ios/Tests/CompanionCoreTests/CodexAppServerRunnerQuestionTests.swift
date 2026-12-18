import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Mac Codex preset questions", .timeLimit(.minutes(1)))
struct CodexAppServerRunnerQuestionTests {
    @Test(arguments: ["phone", "revoke-link", "withdrawal"])
    func macWindowPresetHasOneLinkedOrLocalOutcome(path: String) async throws {
        let fixture = CodexPresetFixture()
        defer { fixture.finish() }
        let (chat, database) = try await makeMacChat(fixture)
        let broker = chat.makeCompanionChat()
        let access = NativeWindowApprovalAccess()
        access.setLinkedDevices(["linked"])
        let gate = try #require(access.authorization(for: "linked"))
        await broker.setWindowApprovalAccess(access)
        var pairedEvents = await broker.events().makeAsyncIterator()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let input = CodexPresetFixture.input
        let frames = try await chat.sendFromMacWindow(
            botId: input.botId, threadId: input.threadId, text: "Ask from the Mac", presetQuestions: mailbox
        )
        let drain = Task { for await _ in frames {} }
        defer { drain.cancel() }
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: #""window-question""#)
        let local = try await card(from: &cards)
        let remote = try #require(await windowCard(from: &pairedEvents, patch: false))
        let requestID = try #require(remote.card?.requestId)
        let choice = try #require(local.choices.first?.label)
        #expect(local.id.uuidString.lowercased() == requestID)
        #expect(await broker.approvalSnapshot().messages.isEmpty)
        let linked = await broker.approvalSnapshot(windowAuthorization: gate)
        #expect(linked.messages[Data(input.threadId.utf8)] == [remote])
        #expect(linked.windowThreadIDs == Set([Data(input.threadId.utf8)]))
        #expect(!(await broker.respondToQuestion(threadId: input.threadId, requestId: requestID,
                                               answer: choice, authorization: NativeApprovalAuthorization())))
        #expect(!(await broker.respondToQuestion(threadId: "mac-task", requestId: requestID,
                                               answer: choice, authorization: nil, windowAuthorization: gate)))
        if path == "withdrawal" {
            fixture.resolve(rawID: #""window-question""#)
            let withdrawn = try #require(await windowCard(from: &pairedEvents, patch: true))
            #expect(withdrawn.id == remote.id && withdrawn.card?.dismissed == true)
            try await expectCleared(&cards)
            #expect(!(await mailbox.answer(questionID: local.id, choice: choice)))
            #expect(!(await broker.respondToQuestion(threadId: input.threadId, requestId: requestID,
                                                   answer: choice, authorization: nil, windowAuthorization: gate)))
            fixture.complete()
            await drain.value
            return
        }
        if path == "revoke-link" {
            access.setLinkedDevices([])
            access.setLinkedDevices(["linked"])
            let replacement = try #require(access.authorization(for: "linked"))
            #expect(await broker.approvalSnapshot(windowAuthorization: replacement).messages.isEmpty)
            #expect(await broker.approvalSnapshot(windowAuthorization: replacement).windowThreadIDs.isEmpty)
            #expect(!(await broker.respondToQuestion(threadId: input.threadId, requestId: requestID,
                                                   answer: choice, authorization: nil, windowAuthorization: replacement)))
            #expect(await mailbox.answer(questionID: local.id, choice: choice))
        } else {
            #expect(await broker.respondToQuestion(threadId: input.threadId, requestId: requestID,
                                                  answer: choice, authorization: nil, windowAuthorization: gate))
        }
        let response = try await fixture.read(from: &stdin)
        #expect(response["id"] as? String == "window-question")
        #expect(answers(response)["opaque.provider.id"]?["answers"] == [choice])
        let settled = try #require(await windowCard(from: &pairedEvents, patch: true))
        #expect(settled.id == remote.id && settled.card?.answered == choice)
        if path == "phone" {
            #expect(await broker.approvalSnapshot(windowAuthorization: gate).windowThreadIDs.contains(Data(input.threadId.utf8)))
        }
        #expect(!(await mailbox.answer(questionID: local.id, choice: choice)))
        #expect(!(await broker.respondToQuestion(threadId: input.threadId, requestId: requestID,
                                               answer: choice, authorization: nil, windowAuthorization: gate)))
        #expect(try await database.loadMessage(id: remote.id) == nil)
        fixture.complete()
        await drain.value
    }

    @Test func macWindowPermissionUsesAnExactLinkedDecision() async throws {
        let fixture = CodexPresetFixture()
        defer { fixture.finish() }
        let (chat, _) = try await makeMacChat(fixture)
        let broker = chat.makeCompanionChat()
        let access = NativeWindowApprovalAccess()
        access.setLinkedDevices(["linked"])
        let gate = try #require(access.authorization(for: "linked"))
        await broker.setWindowApprovalAccess(access)
        var pairedEvents = await broker.events().makeAsyncIterator()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let input = CodexPresetFixture.input
        let frames = try await chat.sendFromMacWindow(
            botId: input.botId, threadId: input.threadId, text: "Run the fixture", presetQuestions: mailbox
        )
        let drain = Task { for await _ in frames {} }
        defer { drain.cancel() }
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.approval(scoped: true)
        let local = try await card(from: &cards)
        let remote = try #require(await windowCard(from: &pairedEvents, patch: false))
        let requestID = try #require(remote.card?.requestId)
        #expect(local.choices.map(\.label) == ["Allow Once", "Deny"])
        #expect(remote.card?.isPermission == true)
        #expect(!(await broker.respondToQuestion(threadId: input.threadId, requestId: requestID,
                                               answer: "Allow Once", authorization: nil, windowAuthorization: gate)))
        #expect(await broker.respondToApproval(threadId: input.threadId, requestId: requestID,
                                              allow: false, authorization: nil, windowAuthorization: gate))
        let response = try await fixture.read(from: &stdin)
        #expect(response["id"] as? Int == 44)
        #expect((response["result"] as? [String: String])?["decision"] == "decline")
        #expect(!(await mailbox.answer(questionID: local.id, choice: "Allow Once")))
        let settled = try #require(await windowCard(from: &pairedEvents, patch: true))
        #expect(settled.id == remote.id && settled.card?.answered == "Deny")
        fixture.complete()
        await drain.value
    }

    @Test(arguments: [false, true])
    func pairedPresetReceiptReflectsActualStdinDelivery(revokeBeforeWrite: Bool) async throws {
        let writeGate = PresetSuspensionFixture()
        let fixture = CodexPresetFixture(questionWriterGate: writeGate)
        let broker = NativeInteractiveApprovalBroker()
        let deviceGate = NativeApprovalAuthorization()
        let input = CodexPresetFixture.input
        let turn = try #require(await broker.openTurn(
            threadID: input.threadId, botID: input.botId, generation: UUID(),
            authorization: nil, deviceAuthorization: deviceGate
        ))
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        var writeStarted = writeGate.started.makeAsyncIterator()
        var writes = writeGate.writeResults.makeAsyncIterator()
        let runner = CodexAppServerRunner(launcher: fixture)
        let stream = try await turn.withProviderContext { try await runner.sendTurn(input: input) }
        let terminal = Task {
            var events: [TurnEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: #""paired-7""#)
        guard case .opened(let request) = await events.next(), case .question(let question) = request.kind else {
            Issue.record("Expected a paired preset")
            fixture.finish()
            return
        }
        let choice = try #require(question.choices.first?.label)
        let answer = Task {
            await broker.answerAndWaitForDelivery(
                threadID: input.threadId, requestID: request.id, generation: turn.generation,
                choice: choice, authorization: deviceGate
            )
        }
        _ = await writeStarted.next()
        let pending = await broker.pendingRequests()
        #expect(pending.isEmpty)
        #expect(!(await broker.answerAndWaitForDelivery(
            threadID: input.threadId, requestID: request.id, generation: turn.generation,
            choice: choice, authorization: deviceGate
        )))
        if revokeBeforeWrite { deviceGate.invalidate() }
        await writeGate.release()
        #expect(await writes.next() == !revokeBeforeWrite)
        #expect(await answer.value == !revokeBeforeWrite)
        #expect(await events.next() == .questionSettled(request, revokeBeforeWrite ? nil : choice))
        if !revokeBeforeWrite {
            let reply = try await fixture.read(from: &stdin)
            #expect(reply["id"] as? String == "paired-7")
            #expect(try #require(answers(reply)["opaque.provider.id"]?["answers"]?.first)
                .utf8.elementsEqual(choice.utf8))
            fixture.complete()
        }
        let observed = await terminal.value
        #expect(observed.contains(.questionPresented))
        if revokeBeforeWrite {
            #expect(observed.last == .error(
                code: "codex_error", message: "Codex stopped accepting the question response"
            ))
        } else {
            #expect(observed.last == .completed(stopReason: "completed", inputTokens: nil, outputTokens: nil))
        }
        await broker.closeTurn(turn)
    }

    @Test(arguments: [false, true])
    func directStoredMacConversationAnswersOnce(taskThread: Bool) async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (chat, database) = try await makeMacChat(fixture)
        let threadId = taskThread ? "mac-task" : CodexPresetFixture.input.threadId
        let frames = try await chat.send(
            botId: CodexPresetFixture.input.botId, threadId: threadId, text: "Stored prompt", presetQuestions: mailbox
        )
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: #""7""#)
        let card = try await card(from: &cards)
        #expect(card.title == "Choose a direction")
        #expect(card.choices.count == 2)
        #expect(try await database.loadMessages(forThread: threadId).map(\.content) == ["Stored prompt"])

        // While the question waits, the reader can refuse a distinct numeric ID and
        // handle a shell permission without sending a decision to the original ID.
        fixture.ask(rawID: #""7""#)
        fixture.ask(rawID: "7")
        let rejectedNumber = try await fixture.read(from: &stdin)
        #expect(rejectedNumber["id"] as? Int == 7)
        #expect(errorCode(rejectedNumber) == -32602)
        fixture.approval()
        let approval = try await fixture.read(from: &stdin)
        #expect(approval["id"] as? Int == 44)
        #expect((approval["result"] as? [String: String])?["decision"] == "decline")

        let option = try #require(card.choices.first?.label)
        #expect(option.utf8.elementsEqual("  Caf\u{E9}  ".utf8))
        #expect(await !mailbox.answer(questionID: UUID(), choice: option))
        #expect(await !mailbox.answer(questionID: card.id, choice: "Café"))
        #expect(await !mailbox.answer(questionID: card.id, choice: option.decomposedStringWithCanonicalMapping))
        #expect(await mailbox.answer(questionID: card.id, choice: option))
        #expect(await !mailbox.answer(questionID: card.id, choice: option))
        let reply = try await fixture.read(from: &stdin)
        #expect(reply["id"] as? String == "7")
        #expect(try #require(answers(reply)["opaque.provider.id"]?["answers"]?.first).utf8.elementsEqual(option.utf8))
        try await expectCleared(&cards)

        fixture.complete(turnID: "old-provider-turn")
        fixture.fail(turnID: "old-provider-turn")
        fixture.ask(rawID: #""new-question""#)
        let rejectedSecondQuestion = try await fixture.read(from: &stdin)
        #expect(rejectedSecondQuestion["id"] as? String == "new-question")
        #expect(errorCode(rejectedSecondQuestion) == -32602)
        fixture.complete()
        var windowEvents: [String] = []
        for await frame in frames {
            if case .runtime(let event) = frame { windowEvents.append(event.type) }
        }
        #expect(windowEvents == ["turn.completed"])
        #expect(await stdin.next() == nil)
    }

    @Test(arguments: [false, true])
    func openingRowsPrecedeLiveFramesWithEarlyOrDelayedQuestions(delayed: Bool) async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (chat, database) = try await makeMacChat(fixture)
        let threadId = CodexPresetFixture.input.threadId
        try await database.insertMessage(
            MessageRecord(id: "prior-reply", threadId: threadId, role: "assistant", kind: "text",
                          content: "Earlier assistant reply", createdAt: 1)
        )
        let frames = try await chat.send(
            botId: CodexPresetFixture.input.botId, threadId: threadId, text: "Prompt before a question", presetQuestions: mailbox
        )
        var cursor = frames.makeAsyncIterator()
        var state = CompanionState()
        try await fixture.handshake(in: &stdin, experimental: true)
        if !delayed { fixture.ask(rawID: "70") }

        for expected in ["Earlier assistant reply", "Prompt before a question"] {
            let frame = try #require(await cursor.next())
            guard case .message(let receivedThread, let message) = frame else {
                Issue.record("The first frames must be the stored transcript")
                return
            }
            #expect(receivedThread == threadId)
            #expect(message.text == expected)
            state.apply(frame)
        }
        #expect(state.messages[threadId]?.last?.role == .user)

        fixture.delta("Thinking", reasoning: true)
        fixture.delta("Reply")
        for _ in 0..<2 { state.apply(try #require(await cursor.next())) }
        #expect(state.reasoning[threadId] == "Thinking")
        #expect(state.streaming[threadId] == "Reply")

        if delayed { fixture.ask(rawID: "70") }
        let question = try await card(from: &cards)
        #expect(question.choices.count == 2)
        if delayed { await mailbox.close() }
        fixture.delta(" again", reasoning: true)
        fixture.delta(" continues")
        for _ in 0..<2 { state.apply(try #require(await cursor.next())) }
        #expect(state.reasoning[threadId] == "Thinking again")
        #expect(state.streaming[threadId] == "Reply continues")

        fixture.complete()
        while let frame = await cursor.next() { state.apply(frame) }
        #expect(state.reasoning[threadId] == nil)
        #expect(state.streaming[threadId] == nil)
        #expect(state.messages[threadId]?.map(\.text) == ["Earlier assistant reply", "Prompt before a question", "Reply continues"])
    }

    @Test func displayFieldsAllowTabsAndLineFeedsAndRejectOtherLineSeparators() throws {
        let normal = CodexPresetFixture.modelQuestion
        let originals = ["Choose a direction", "Which direction should I take?", "Use the first option"]
        func decode(_ json: String) throws -> CodexPresetInput? {
            let questions = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
            return CodexPresetInput(wireId: .integer(42), params: ["questions": questions])
        }

        let supported = originals.reduce(normal) { json, original in
            json.replacingOccurrences(of: original, with: #"First\tChoice\nDetails"#)
        }
        let question = try #require(try decode(supported)?.question)
        #expect(question.title == "First\tChoice\nDetails")
        #expect(question.prompt == "First\tChoice\nDetails")
        #expect(question.choices.first?.detail == "First\tChoice\nDetails")

        for original in originals {
            for separator in [#"\u0085"#, #"\u2028"#, #"\u2029"#] {
                let invalid = normal.replacingOccurrences(of: original, with: "First\(separator)Details")
                #expect(try decode(invalid) == nil, "\(original) contains \(separator)")
            }
        }
    }

    @Test func unprovenQuestionRequestsFailClosed() async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox)
        defer { fixture.finish() }
        let start = try await fixture.handshake(in: &stdin, experimental: true, finishTurn: false)
        fixture.ask(rawID: "20")
        #expect(errorCode(try await fixture.read(from: &stdin)) == -32602)
        try fixture.acknowledgeTurn(start)

        let normal = CodexPresetFixture.modelQuestion
        let unsupported = [
            "[]",
            String(normal.dropLast()) + "," + String(normal.dropFirst()),
            normal.replacingOccurrences(of: #""isSecret":false"#, with: #""isSecret":true"#),
            normal.replacingOccurrences(of: #""isOther":true"#, with: #""isOther":false"#),
            normal.replacingOccurrences(of: #""isSecret":false"#, with: #""isSecret":0"#),
            normal.replacingOccurrences(of: #"{"label":"Second","description":"Use the second option"}"#,
                                         with: #"{"label":"  Café  ","description":"Duplicate"}"#),
            normal.replacingOccurrences(of: "Choose a direction", with: String(repeating: "a", count: 513)),
            #"[{"id":"freeform","header":"Other","question":"Type something","isOther":true,"isSecret":false,"options":[]}]"#,
        ]
        for (index, questions) in unsupported.enumerated() {
            fixture.ask(rawID: String(30 + index), questions: questions)
            #expect(errorCode(try await fixture.read(from: &stdin)) == -32602)
        }

        fixture.ask(rawID: "40", threadID: CodexPresetFixture.providerThread.decomposedStringWithCanonicalMapping)
        #expect(errorCode(try await fixture.read(from: &stdin)) == -32602)
        fixture.ask(rawID: "41", turnID: CodexPresetFixture.providerTurn.decomposedStringWithCanonicalMapping)
        #expect(errorCode(try await fixture.read(from: &stdin)) == -32602)
        fixture.complete()
        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(!received.contains(.questionPresented))
        #expect(await cards.next() == nil)
        #expect(await engine.activeTurnCount() == 0)
    }

    @Test func verifiedResumeAcceptsQuestionsFromTheProviderThread() async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox, resume: true)
        defer { fixture.finish() }

        let turn = try await fixture.handshake(in: &stdin, experimental: true, resume: true)
        let params = try #require(turn["params"] as? [String: Any])
        let threadID = try #require(params["threadId"] as? String)
        #expect(threadID.utf8.elementsEqual(CodexPresetFixture.providerThread.utf8))
        fixture.ask(rawID: "30")
        _ = try await card(from: &cards)
        fixture.resolve(rawID: "30")
        try await expectCleared(&cards)
        fixture.complete()

        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(received.contains(.sessionStarted(sessionId: CodexPresetFixture.providerThread)))
        #expect(await engine.activeTurnCount() == 0)
    }

    @Test(arguments: [
        nil, "foreign-thread", CodexPresetFixture.providerThread.decomposedStringWithCanonicalMapping
    ] as [String?])
    func unconfirmedResumeStopsBeforeStartingATurn(returnedThreadID: String?) async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        let backup = PresetBackupFixture()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox, backup: backup, resume: true)
        defer { fixture.finish() }

        try await fixture.acknowledgeThread(
            in: &stdin, experimental: true, resume: true, returnedThreadID: returnedThreadID
        )
        let unexpectedRequest = await stdin.next()
        // Release a regressed runner waiting for a turn/start response so the assertions can run.
        if unexpectedRequest != nil { fixture.endStdout() }
        #expect(unexpectedRequest == nil)
        await expectUnconfirmedResume(events, engine: engine, backup: backup)
    }

    @Test func aSilentResumeCannotSendThePromptToABackup() async throws {
        let fixture = CodexPresetFixture()
        let backup = PresetBackupFixture()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(
            fixture, mailbox: NativeMacPresetQuestions(), backup: backup, resume: true, stallTimeout: 1
        )
        defer { fixture.finish() }
        _ = try await fixture.readThreadRequest(in: &stdin, experimental: true, resume: true)
        // The provider stays connected but never confirms the thread.
        await expectUnconfirmedResume(events, engine: engine, backup: backup, code: "stall_timeout")
        let unexpectedRequest = await stdin.next()
        #expect(unexpectedRequest == nil)
    }

    @Test func plainResumeStopKeepsItsCancellationReason() async throws {
        let fixture = CodexPresetFixture()
        let runner = CodexAppServerRunner(launcher: fixture)
        var stdin = fixture.stdin.makeAsyncIterator()
        let input = CodexPresetFixture.input
        let stream = try await runner.sendTurn(input: TurnInput(
            threadId: input.threadId, botId: input.botId, prompt: input.prompt,
            resumeSessionId: CodexPresetFixture.providerThread
        ))
        defer { fixture.finish() }
        _ = try await fixture.readThreadRequest(in: &stdin, experimental: false, resume: true)
        await runner.cancelTurn(threadId: input.threadId)
        var received: [TurnEvent] = []
        for await event in stream { received.append(event) }
        #expect(received == [.error(code: "cancelled", message: "Codex turn was cancelled")])
    }

    @Test func resumeTransportErrorsRemainTransientWithoutAuthorizingFailover() {
        let verdict = TurnRetryClassifier.classify(
            code: "connection_reset", message: "Connection lost", sawVisibleOutput: false, awaitingResume: true
        )
        #expect(verdict.isTransient)
        #expect(!verdict.isFailoverEligible)
    }

    @Test(arguments: ["", "  \n"])
    func anExplicitInvalidResumeCannotStartAFreshConversation(savedID: String) async throws {
        let fixture = CodexPresetFixture()
        let runner = CodexAppServerRunner(launcher: fixture)
        let input = CodexPresetFixture.input
        let stream = try await runner.sendTurn(input: TurnInput(
            threadId: input.threadId, botId: input.botId, prompt: input.prompt, resumeSessionId: savedID
        ))
        defer { fixture.finish() }
        var stdin = fixture.stdin.makeAsyncIterator()
        let initialize = try await fixture.read(from: &stdin)
        #expect(initialize["method"] as? String == "initialize")
        try fixture.respond(to: initialize, result: "{}")
        #expect(try await fixture.read(from: &stdin)["method"] as? String == "initialized")
        let unexpected = await stdin.next()
        #expect(unexpected == nil)
        fixture.finish()
        var received: [TurnEvent] = []
        for await event in stream { received.append(event) }
        #expect(received == [.error(code: "codex_resume_unconfirmed", message: "The saved conversation ID is empty.")])
    }

    @Test func anEarlyMatchingCompletionSurvivesItsStartResponse() async throws {
        let fixture = CodexPresetFixture()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(
            fixture, mailbox: NativeMacPresetQuestions(), resume: true, stallTimeout: 5
        )
        defer { fixture.finish() }
        let start = try await fixture.handshake(in: &stdin, experimental: true, finishTurn: false, resume: true)
        fixture.complete(turnID: "previous-turn")
        fixture.delta("early answer")
        fixture.complete()
        fixture.complete(turnID: CodexPresetFixture.providerTurn.decomposedStringWithCanonicalMapping)
        try fixture.acknowledgeTurn(start)
        fixture.endStdout()
        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(received.contains(.textDelta("early answer")))
        #expect(received.filter(\.isTerminal).count == 1)
        #expect(await engine.activeTurnCount() == 0)
        guard case .completed = received.last else {
            Issue.record("The provider completed the acknowledged turn before its start response")
            return
        }
    }

    @Test func aCompletionFromBeforeTheResumedTurnCannotFinishIt() async throws {
        let fixture = CodexPresetFixture()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(
            fixture, mailbox: NativeMacPresetQuestions(), resume: true, stallTimeout: 5
        )
        defer { fixture.finish() }
        try await fixture.acknowledgeThread(
            in: &stdin, experimental: true, resume: true, returnedThreadID: CodexPresetFixture.providerThread
        )
        fixture.complete(turnID: "previous-turn")
        let start = try await fixture.read(from: &stdin)
        #expect(start["method"] as? String == "turn/start")
        fixture.complete(turnID: "previous-turn")
        try fixture.acknowledgeTurn(start)
        fixture.complete(turnID: "previous-turn")
        fixture.delta("actual answer")
        fixture.complete()
        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(await engine.activeTurnCount() == 0)
        #expect(received.contains(.textDelta("actual answer")))
        #expect(received.filter(\.isTerminal).count == 1)
        guard case .completed = received.last else {
            Issue.record("The resumed turn must reach its own completion")
            return
        }
    }

    enum ResumeReplyBeforeEOF: CaseIterable, Sendable {
        case differentID
        case missingID
        case refusal
        case errorNotification
        case prematureApproval
        case noReply
    }

    @Test(arguments: ResumeReplyBeforeEOF.allCases)
    func resumeMustBeConfirmedEvenWhenProviderExits(reply: ResumeReplyBeforeEOF) async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        let backup = PresetBackupFixture()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox, backup: backup, resume: true)
        defer { fixture.finish() }

        let request = try await fixture.readThreadRequest(in: &stdin, experimental: true, resume: true)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            Issue.record("The resume handshake did not terminate")
            fixture.finish()
        }
        defer { timeout.cancel() }
        try fixture.respondBeforeEOF(to: request, reply: reply)
        if reply == .prematureApproval {
            let rejection = try await fixture.read(from: &stdin)
            #expect(rejection["id"] as? Int == 43)
            #expect(errorCode(rejection) == -32602)
            #expect(rejection["result"] == nil)
        }
        let unexpectedRequest = await stdin.next()
        #expect(unexpectedRequest == nil)
        let code = switch reply {
        case .refusal: "resume_failed"
        case .errorNotification: "codex_error"
        case .noReply: "eof_before_result"
        default: "codex_resume_unconfirmed"
        }
        await expectUnconfirmedResume(events, engine: engine, backup: backup, code: code)
    }

    private func expectUnconfirmedResume(
        _ events: AsyncStream<TurnEvent>, engine: EngineCoordinatorActor, backup: PresetBackupFixture,
        code: String = "codex_resume_unconfirmed"
    ) async {
        var errorCodes: [String] = []
        for await event in events {
            switch event {
            case .error(let code, _): errorCodes.append(code)
            case .sessionStarted, .completed: Issue.record("Unconfirmed resume emitted \(event)")
            default: break
            }
        }
        #expect(errorCodes == [code])
        #expect(await backup.sends == 0)
        #expect(await engine.activeTurnCount() == 0)
    }

    @Test(arguments: ["provider", "completed", "stop", "route", "stdout"])
    func clearingAQuestionRejectsCapturedCard(end: String) async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox)
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: "71")
        let question = try await card(from: &cards)

        switch end {
        case "provider":
            fixture.resolve(rawID: #""71""#)
            fixture.resolve(rawID: "71", threadID: "foreign-thread")
            fixture.resolve(rawID: "71", turnID: "foreign-turn")
            fixture.complete(turnID: "foreign-turn")
            fixture.fail(turnID: "foreign-turn")
            fixture.ask(rawID: "72", questions: "[]")
            let barrier = try await fixture.read(from: &stdin)
            #expect(barrier["id"] as? Int == 72)
            #expect(errorCode(barrier) == -32602)
            fixture.resolve(rawID: "71")
        case "completed": fixture.complete()
        case "stop": await engine.cancelTurn(threadId: CodexPresetFixture.input.threadId)
        case "route": await mailbox.close()
        default: fixture.endStdout()
        }

        try await expectCleared(&cards)
        let option = try #require(question.choices.first?.label)
        #expect(await !mailbox.answer(questionID: question.id, choice: option))
        if end == "provider" {
            fixture.complete(turnID: "old-provider-turn")
            fixture.fail(turnID: "old-provider-turn")
            fixture.ask(rawID: "73", questions: "[]")
            let barrier = try await fixture.read(from: &stdin)
            #expect(barrier["id"] as? Int == 73)
            #expect(errorCode(barrier) == -32602)
        }
        fixture.complete()
        for await _ in events {}
        #expect(await stdin.next() == nil)
    }

    @Test func timeoutClearsAndRepliesWithNoAnswerOnce() async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions(timeLimit: .seconds(1))
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox)
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: "70")
        let question = try await card(from: &cards)
        let reply = try await fixture.read(from: &stdin)
        #expect(reply["id"] as? Int == 70)
        #expect(reply["result"] != nil)
        #expect(answers(reply).isEmpty)
        try await expectCleared(&cards)
        #expect(await !mailbox.answer(questionID: question.id, choice: "Second"))
        fixture.complete()
        for await _ in events {}
        #expect(await stdin.next() == nil)
        #expect(await engine.activeTurnCount() == 0)
    }

    @Test func visibleQuestionPreventsFallback() async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        let backup = PresetBackupFixture()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox, backup: backup)
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: "70")
        _ = try await card(from: &cards)
        fixture.fail()
        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(received.filter { $0 == .questionPresented }.count == 1)
        #expect(received.filter { $0 == .questionResolved }.count == 1)
        #expect(await backup.sends == 0)
        #expect(await engine.activeTurnCount() == 0)
        try await expectCleared(&cards)
    }

    @Test(arguments: ["withdrawal", "stop", "route"])
    func revocationWhileStdinWaitsSuppressesTheWrite(end: String) async throws {
        let gate = PresetSuspensionFixture()
        let fixture = CodexPresetFixture(questionWriterGate: gate)
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        var writerStarted = gate.started.makeAsyncIterator()
        var writeResults = gate.writeResults.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox)
        defer {
            fixture.finish()
            Task { await gate.release() }
        }
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: "70")
        let question = try await card(from: &cards)
        #expect(await mailbox.answer(questionID: question.id, choice: "Second"))
        _ = try #require(await writerStarted.next())
        try await expectCleared(&cards)

        switch end {
        case "withdrawal":
            fixture.resolve(rawID: "70")
            fixture.ask(rawID: "71", questions: "[]")
            let barrier = try await fixture.read(from: &stdin)
            #expect(barrier["id"] as? Int == 71)
            #expect(errorCode(barrier) == -32602)
        case "stop":
            await engine.cancelTurn(threadId: CodexPresetFixture.input.threadId)
        default:
            await mailbox.close()
        }
        await gate.release()
        #expect(await writeResults.next() == false)
        if end != "stop" { fixture.complete() }

        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(received.filter { $0 == .questionResolved }.count <= 1)
        if end != "stop" {
            #expect(received.last?.isTerminal == true)
            #expect(!received.contains {
                if case .error = $0 { return true }
                return false
            })
        }
        #expect(await engine.activeTurnCount() == 0)
        #expect(await stdin.next() == nil)
    }

    @Test func aQuestionPresentedAfterTheWatchdogStopsStillPreventsFallback() async throws {
        let gate = PresetSuspensionFixture()
        let fixture = CodexPresetFixture()
        let primary = WatchdogPresetDriver(runner: CodexAppServerRunner(launcher: fixture), cancellationGate: gate)
        let backup = PresetBackupFixture()
        let mailbox = NativeMacPresetQuestions()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        var cancellationStarted = gate.started.makeAsyncIterator()
        let input = CodexPresetFixture.input
        let engine = EngineCoordinatorActor(
            drivers: [primary, backup],
            botFallbackChains: [input.botId: [primary.engineId, backup.engineId]],
            dispatcher: TurnDispatcherActor(stallTimeoutSeconds: 0.1, maxRetriesPerEngine: 0)
        )
        let scope = NativeCodexPresetScope(questions: mailbox, threadId: input.threadId, botId: input.botId)
        let events = try await NativeCodexPresetScope.$current.withValue(scope) {
            try await engine.sendTurn(input: input)
        }
        defer {
            fixture.finish()
            Task { await gate.release() }
        }

        try await fixture.handshake(in: &stdin, experimental: true)
        _ = try #require(await cancellationStarted.next())
        fixture.ask(rawID: "70")
        _ = try await card(from: &cards)
        await gate.release()

        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(!received.contains(.questionPresented))
        #expect(received.contains {
            if case .error(code: "stall_timeout", message: _) = $0 { return true }
            return false
        })
        #expect(await backup.sends == 0)
        #expect(await engine.activeTurnCount() == 0)
        try await expectCleared(&cards)
    }

    @Test func aWriteFailureEndsTheVisibleAttempt() async throws {
        let fixture = CodexPresetFixture(rejectQuestionAnswer: true)
        let mailbox = NativeMacPresetQuestions()
        let backup = PresetBackupFixture()
        var cards = mailbox.updates.makeAsyncIterator()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox, backup: backup)
        try await fixture.handshake(in: &stdin, experimental: true)
        fixture.ask(rawID: "70")
        let question = try await card(from: &cards)
        #expect(await mailbox.answer(questionID: question.id, choice: "Second"))
        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(received.contains {
            if case .error(code: "codex_error", message: _) = $0 { return true }
            return false
        })
        #expect(await backup.sends == 0)
        #expect(await engine.activeTurnCount() == 0)
        try await expectCleared(&cards)
        #expect(await stdin.next() == nil)
    }

    @Test(arguments: ["unscoped", "foreign-bot", "foreign-thread", "room"])
    func localCapabilityDoesNotEnterOtherRoutes(route: String) async throws {
        let fixture = CodexPresetFixture()
        let mailbox = NativeMacPresetQuestions()
        var stdin = fixture.stdin.makeAsyncIterator()
        let (engine, events) = try await dispatch(fixture, mailbox: mailbox, route: route)
        try await fixture.handshake(in: &stdin, experimental: false)
        fixture.ask(rawID: #""no-local-consumer""#)
        let rejected = try await fixture.read(from: &stdin)
        #expect(rejected["id"] as? String == "no-local-consumer")
        #expect(errorCode(rejected) == -32601)
        fixture.complete()
        var received: [TurnEvent] = []
        for await event in events { received.append(event) }
        #expect(!received.contains(.questionPresented))
        #expect(!received.contains {
            if case .permissionRequest = $0 { return true }
            return false
        })
        #expect(await engine.activeTurnCount() == 0)
    }

    @Test func aStoredThreadMustBelongToTheExactBot() async throws {
        let fixture = CodexPresetFixture()
        let (chat, _) = try await makeMacChat(fixture)
        let questions = NativeMacPresetQuestions()
        await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: "mac-task")) {
            _ = try await chat.send(botId: "foreign", threadId: "mac-task", text: "question", presetQuestions: questions)
        }
        await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: "mac-task\0invalid")) {
            _ = try await chat.send(
                botId: CodexPresetFixture.input.botId, threadId: "mac-task\0invalid", text: "question", presetQuestions: questions
            )
        }
    }

    private func dispatch(
        _ fixture: CodexPresetFixture, mailbox: NativeMacPresetQuestions,
        route: String = "mac", backup: PresetBackupFixture? = nil, resume: Bool = false,
        stallTimeout: Double = 900
    ) async throws -> (EngineCoordinatorActor, AsyncStream<TurnEvent>) {
        let runner = CodexAppServerRunner(launcher: fixture)
        var drivers: [any EngineDriver] = [runner]
        if let backup { drivers.append(backup) }
        let fixtureInput = CodexPresetFixture.input
        let input = TurnInput(threadId: fixtureInput.threadId, botId: fixtureInput.botId, prompt: fixtureInput.prompt,
                              resumeSessionId: resume ? CodexPresetFixture.providerThread : nil)
        let engine = EngineCoordinatorActor(
            drivers: drivers,
            botFallbackChains: [input.botId: drivers.map(\.engineId)],
            dispatcher: TurnDispatcherActor(stallTimeoutSeconds: stallTimeout, retryDelaySeconds: 0)
        )
        let scope = NativeCodexPresetScope(
            questions: mailbox,
            threadId: route == "foreign-thread" ? "foreign" : input.threadId,
            botId: route == "foreign-bot" ? "foreign" : input.botId
        )
        let events = try await NativeCodexPresetScope.$current.withValue(route == "unscoped" ? nil : scope) {
            if route == "room" { return try await engine.sendRoomTurn(input: input) }
            return try await engine.sendTurn(input: input)
        }
        return (engine, events)
    }

    private func makeMacChat(_ fixture: CodexPresetFixture) async throws -> (NativeDesktopChat, DatabaseService) {
        let database = try DatabaseService(path: ":memory:")
        let input = CodexPresetFixture.input
        let botJSON = """
            {"id":"\(input.botId)","threadId":"\(input.threadId)","name":"Fixture","title":"Assistant","description":"",
            "notifications":false,"color":"#3366ff","unread":false,
            "modelSelection":{"instanceId":"codex","model":"fixture"},"createdAt":1}
            """
        try await database.upsertBot(StoredBotRecord(
            id: input.botId, name: "Fixture", threadId: input.threadId, createdAt: 1, rawJSON: botJSON
        ))
        for thread in [input.threadId, "mac-task"] {
            try await database.upsertThread(ThreadRecord(id: thread, title: thread, botId: input.botId))
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-preset-\(UUID().uuidString)", isDirectory: true)
        let runtime = NativeMacCompanionRuntime(database: database, workspacesRoot: root, credentials: PresetFixtureCredentials())
        let runner = CodexAppServerRunner(launcher: fixture)
        try await runtime.registerBot(MacBotExecutionProfile(id: input.botId, threadId: input.threadId, engineId: runner.engineId),
                                      driver: runner)
        let chat = NativeDesktopChat(database: database, runtime: runtime) {
            var report = MacBotRegistrationReport()
            report.registered = [input.botId]
            return report
        }
        #expect(try await chat.start().nativeBots == [input.botId])
        return (chat, database)
    }

    private func card(from iterator: inout AsyncStream<NativeCodexPresetQuestion?>.Iterator) async throws -> NativeCodexPresetQuestion {
        let item = try #require(await iterator.next())
        return try #require(item)
    }

    private func windowCard(
        from iterator: inout AsyncStream<NativeCompanionChat.Event>.Iterator, patch: Bool
    ) async -> Message? {
        while let event = await iterator.next() {
            if case .windowInteraction(.message(_, let message), _) = event, !patch { return message }
            if case .windowInteraction(.messagePatch(_, let message), _) = event, patch { return message }
        }
        return nil
    }

    private func expectCleared(_ iterator: inout AsyncStream<NativeCodexPresetQuestion?>.Iterator) async throws {
        let update = try #require(await iterator.next())
        #expect(update == nil)
    }

    private func answers(_ reply: [String: Any]) -> [String: [String: [String]]] {
        (reply["result"] as? [String: Any])?["answers"] as? [String: [String: [String]]] ?? [:]
    }

    private func errorCode(_ reply: [String: Any]) -> Int? {
        (reply["error"] as? [String: Any])?["code"] as? Int
    }
}

private struct PresetFixtureCredentials: NativeServiceCredentialSource {
    func credentials(forBotId botId: String) async throws -> NativeServiceCredentialResult {
        .available(environment: [:])
    }
}

private actor PresetBackupFixture: EngineDriver {
    nonisolated let engineId = "backup-fixture"
    private(set) var sends = 0

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        sends += 1
        return AsyncStream { $0.finish() }
    }

    func cancelTurn(threadId: String) async {}
}

private actor PresetSuspensionFixture {
    private nonisolated let entered = AsyncStream<Void>.makeStream()
    private nonisolated let writes = AsyncStream<Bool>.makeStream()
    private var resume: CheckedContinuation<Void, Never>?
    private var released = false

    nonisolated var started: AsyncStream<Void> { entered.stream }
    nonisolated var writeResults: AsyncStream<Bool> { writes.stream }

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            resume = continuation
            entered.continuation.yield(())
        }
    }

    func release() {
        released = true
        resume?.resume()
        resume = nil
    }

    func recordedWrite(_ sent: Bool) { writes.continuation.yield(sent) }
}

private struct WatchdogPresetDriver: EngineDriver {
    let runner: CodexAppServerRunner
    let cancellationGate: PresetSuspensionFixture
    var engineId: String { runner.engineId }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        try await runner.sendTurn(input: input)
    }

    func cancelTurn(threadId: String) async {
        await cancellationGate.wait()
        await runner.cancelTurn(threadId: threadId)
    }
}

private struct CodexPresetFixture: EngineProcessLauncher {
    static let input = TurnInput(threadId: "mac-chat", botId: "mac-codex", prompt: "Choose a direction")
    static let providerThread = "provider-thread-é"
    static let providerTurn = "provider-turn-é"
    static let modelQuestion = #"[{"id":"opaque.provider.id","header":"Choose a direction","question":"Which direction should I take?","isOther":true,"isSecret":false,"options":[{"label":"  Café  ","description":"Use the first option"},{"label":"Second","description":"Use the second option"}]}]"#

    private let incoming = AsyncStream<String>.makeStream()
    private let outgoing = AsyncStream<String>.makeStream()
    var stdin: AsyncStream<String> { outgoing.stream }
    var rejectQuestionAnswer = false
    var questionWriterGate: PresetSuspensionFixture?

    func launch(spec: EngineSpawnSpec, threadId: String, engineId: String) async throws -> EngineProcessSession {
        EngineProcessSession(
            pid: 123, stdoutLines: incoming.stream, stderrChunks: AsyncStream { $0.finish() },
            writeStdinLine: { line in
                let answering = line.contains(#""answers":"#)
                if answering { await questionWriterGate?.wait() }
                do {
                    try NativeCodexQuestionWrite.checkIfScoped()
                    if answering, rejectQuestionAnswer { throw CocoaError(.fileWriteUnknown) }
                    _ = outgoing.continuation.yield(line)
                    if answering { await questionWriterGate?.recordedWrite(true) }
                } catch {
                    if answering { await questionWriterGate?.recordedWrite(false) }
                    throw error
                }
            },
            closeStdin: { finish() }, cancel: { finish() }, waitForExit: { .exited(code: 0) }
        )
    }

    @discardableResult
    func handshake(in stdin: inout AsyncStream<String>.Iterator, experimental: Bool,
                   finishTurn: Bool = true, resume: Bool = false) async throws -> [String: Any] {
        try await acknowledgeThread(
            in: &stdin, experimental: experimental, resume: resume, returnedThreadID: Self.providerThread
        )
        let turnStart = try await read(from: &stdin)
        #expect(turnStart["method"] as? String == "turn/start")
        if finishTurn { try acknowledgeTurn(turnStart) }
        return turnStart
    }

    func acknowledgeThread(in stdin: inout AsyncStream<String>.Iterator, experimental: Bool,
                           resume: Bool, returnedThreadID: String?) async throws {
        let threadRequest = try await readThreadRequest(in: &stdin, experimental: experimental, resume: resume)
        if let returnedThreadID {
            try respond(to: threadRequest, result: #"{"thread":{"id":"\#(returnedThreadID)"}}"#)
        } else {
            try respond(to: threadRequest, result: #"{}"#)
        }
    }

    func readThreadRequest(in stdin: inout AsyncStream<String>.Iterator, experimental: Bool,
                           resume: Bool) async throws -> [String: Any] {
        let initialize = try await read(from: &stdin)
        #expect(initialize["method"] as? String == "initialize")
        let params = try #require(initialize["params"] as? [String: Any])
        #expect((params["capabilities"] as? [String: Bool]) == (experimental ? ["experimentalApi": true] : nil))
        try respond(to: initialize, result: #"{}"#)
        #expect(try await read(from: &stdin)["method"] as? String == "initialized")
        let threadRequest = try await read(from: &stdin)
        #expect(threadRequest["method"] as? String == (resume ? "thread/resume" : "thread/start"))
        if resume {
            let params = try #require(threadRequest["params"] as? [String: Any])
            let requestedThreadID = try #require(params["threadId"] as? String)
            #expect(requestedThreadID.utf8.elementsEqual(Self.providerThread.utf8))
        }
        return threadRequest
    }

    func respondBeforeEOF(to request: [String: Any], reply: CodexAppServerRunnerQuestionTests.ResumeReplyBeforeEOF) throws {
        switch reply {
        case .differentID:
            try respond(to: request, result: #"{"thread":{"id":"foreign-thread"}}"#)
        case .missingID:
            try respond(to: request, result: #"{}"#)
        case .refusal:
            let id = try #require(request["id"] as? Int)
            incoming.continuation.yield(
                #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32600,"message":"no rollout found for thread id \#(Self.providerThread)"}}"#
            )
        case .errorNotification:
            incoming.continuation.yield(#"{"jsonrpc":"2.0","method":"error","params":{"message":"resume failed"}}"#)
            return
        case .prematureApproval:
            incoming.continuation.yield(#"{"jsonrpc":"2.0","method":"execCommandApproval","id":43,"params":{}}"#)
            return
        case .noReply:
            break
        }
        endStdout()
    }

    func acknowledgeTurn(_ request: [String: Any]) throws {
        try respond(to: request, result: #"{"turn":{"id":"\#(Self.providerTurn)"}}"#)
    }

    func read(from stdin: inout AsyncStream<String>.Iterator) async throws -> [String: Any] {
        let line = try #require(await stdin.next())
        return try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    func ask(rawID: String, threadID: String = Self.providerThread, turnID: String = Self.providerTurn,
             questions: String = Self.modelQuestion) {
        incoming.continuation.yield(
            #"{"jsonrpc":"2.0","id":\#(rawID),"method":"item/tool/requestUserInput","params":{"threadId":"\#(threadID)","turnId":"\#(turnID)","questions":\#(questions)}}"#
        )
    }

    func delta(_ text: String, reasoning: Bool = false) {
        let method = reasoning ? "item/reasoning/textDelta" : "item/agentMessage/delta"
        incoming.continuation.yield(
            #"{"jsonrpc":"2.0","method":"\#(method)","params":{"threadId":"\#(Self.providerThread)","delta":"\#(text)"}}"#
        )
    }

    func approval(scoped: Bool = false) {
        let scope = scoped ? #""threadId":"\#(Self.providerThread)","turnId":"\#(Self.providerTurn)","availableDecisions":["accept","decline"],"# : ""
        incoming.continuation.yield(
            #"{"jsonrpc":"2.0","id":44,"method":"item/commandExecution/requestApproval","params":{\#(scope)"itemId":"fixture","command":"fixture"}}"#
        )
    }

    func resolve(rawID: String, threadID: String = Self.providerThread, turnID: String = Self.providerTurn) {
        incoming.continuation.yield(
            #"{"jsonrpc":"2.0","method":"serverRequest/resolved","params":{"threadId":"\#(threadID)","turnId":"\#(turnID)","requestId":\#(rawID)}}"#
        )
    }

    func complete(turnID: String = Self.providerTurn) {
        incoming.continuation.yield(
            #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"\#(Self.providerThread)","turn":{"id":"\#(turnID)","status":"completed"}}}"#
        )
    }

    func fail(turnID: String = Self.providerTurn) {
        incoming.continuation.yield(
            #"{"jsonrpc":"2.0","method":"error","params":{"threadId":"\#(Self.providerThread)","turnId":"\#(turnID)","message":"rate limit"}}"#
        )
    }

    func endStdout() { incoming.continuation.finish() }

    func finish() {
        endStdout()
        outgoing.continuation.finish()
    }

    func respond(to request: [String: Any], result: String) throws {
        let id = try #require(request["id"] as? Int)
        incoming.continuation.yield(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#)
    }
}
