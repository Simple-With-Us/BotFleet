#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

// MARK: - The rules

/// The Mac window's webhook editor.
///
/// The rules live in the core so `swift test` can hold them to the harness's
/// answers:  the name and the handling rule are cut where the harness cuts
/// them, the bot is required, the run location is one the harness knows, the
/// event types are the harness's own list, and the quiet period stays inside
/// the range the harness keeps it in.  The last cases hold the editor's form
/// to the bytes the client actually sends, and the client's own answers to
/// the harness's JSON.
final class MacWebhookEditorTests: XCTestCase {
    // MARK: - The refusals

    func testTheFormRefusesEachMissingPiece() {
        var model = MacWebhookEditorModel()
        XCTAssertEqual(model.problem, "Give the webhook a name")

        model = validModel()
        XCTAssertNil(model.problem)

        model.name = "   "
        XCTAssertEqual(model.problem, "Give the webhook a name")

        model = validModel()
        model.botId = ""
        XCTAssertEqual(model.problem, "Choose a Bot")

        model = validModel()
        model.runOn = "phone"
        XCTAssertEqual(model.problem, "Choose where this webhook runs")

        model = validModel()
        model.minGapMinutesText = "soon"
        XCTAssertEqual(model.problem, "Wait between activations must be a number of minutes")

        model = validModel()
        model.minGapMinutesText = ""
        XCTAssertEqual(model.problem, "Wait between activations must be a number of minutes")
    }

    func testTheHandlingRuleIsOptionalTheWayTheHarnessHasIt() {
        //  The harness asks for a name and a bot, and nothing else.  A
        //  request may carry its own task instead of a handling rule.
        var model = validModel()
        model.prompt = ""
        XCTAssertNil(model.problem)
        XCTAssertEqual(model.input().prompt, "")
    }

    func testTheNameAndTheHandlingRuleAreCutWhereTheHarnessCutsThem() {
        var model = validModel()
        model.name = String(repeating: "a", count: 120)
        XCTAssertEqual(model.problem, "Name must be 80 characters or fewer")

        model = validModel()
        model.prompt = String(repeating: "b", count: 20_050)
        XCTAssertNil(model.problem, "the harness cuts the handling rule itself")

        //  The harness cuts the two itself;  the editor sends the cut value,
        //  so a request never carries more than the harness keeps.
        model.name = "  Release watch  "
        model.prompt = String(repeating: "b", count: 20_050)
        let input = model.input()
        XCTAssertEqual(input.name, "Release watch")
        XCTAssertEqual(input.prompt.count, 20_000)
    }

    func testTheQuietPeriodStaysInsideTheHarnessRange() {
        var model = validModel()
        model.minGapMinutesText = "2000"
        XCTAssertNil(model.problem)

        //  The harness rounds and clamps it;  the editor sends the value
        //  already inside the range, so a save never has to be corrected.
        model = validModel()
        model.minGapMinutesText = "2000"
        XCTAssertEqual(model.input().minGapMinutes, 1_440)

        model = validModel()
        model.minGapMinutesText = "-5"
        XCTAssertEqual(model.input().minGapMinutes, 0)

        model = validModel()
        model.minGapMinutesText = "12.6"
        XCTAssertEqual(model.input().minGapMinutes, 13)

        model = validModel()
        model.minGapMinutesText = "30"
        XCTAssertEqual(model.input().minGapMinutes, 30)
    }

    func testAQuietPeriodTooLargeToBeAMinuteIsRefusedRatherThanTrapped() {
        //  A number past the harness's range is out of range, not a crash:
        //  the window refuses it instead of reading it as a minute count.
        var model = validModel()
        model.minGapMinutesText = "1e300"
        XCTAssertNil(model.minGapMinutesValue)
        XCTAssertEqual(model.problem, "Wait between activations must be a number of minutes")
    }

    func testTheEventTypesAreTheHarnessOnes() {
        var model = validModel()
        model.eventTypesText = " push , workflow_run ,, push ,"
        XCTAssertEqual(model.eventTypes, ["push", "workflow_run"])

        //  The harness keeps each one at its own length.
        model.eventTypesText = String(repeating: "e", count: 250)
        XCTAssertEqual(model.eventTypes.first?.count, 200)

        //  An empty list means every event, which is what the harness reads
        //  an empty list as.
        model.eventTypesText = "  "
        XCTAssertEqual(model.eventTypes, [])
    }

    func testTooManyEventTypesAreRefused() {
        //  The harness's own schema refuses a twenty-first event type, so
        //  the window refuses it before the request is made.
        var model = validModel()
        model.eventTypesText = (1...21).map { "event\($0)" }.joined(separator: ", ")
        XCTAssertEqual(model.problem, "Use up to 20 event types")

        //  And the list it sends never carries more than the harness takes.
        XCTAssertEqual(model.input().eventTypes.count, 20)

        //  The harness keeps each name once, so a name typed twenty-one
        //  times is one event type, and the form is accepted.
        model.eventTypesText = Array(repeating: "push", count: 21).joined(separator: ", ")
        XCTAssertNil(model.problem)
        XCTAssertEqual(model.input().eventTypes, ["push"])
    }

    // MARK: - The form

    func testTheEditorReadsTheHarnessWebhookBack() {
        let webhook = makeWebhook()
        let model = MacWebhookEditorModel.editing(webhook)

        XCTAssertEqual(model.name, "Release Watch")
        XCTAssertEqual(model.prompt, "Summarize the release.")
        XCTAssertEqual(model.botId, "bot-1")
        XCTAssertEqual(model.runOn, "bot")
        XCTAssertEqual(model.eventTypesText, "push, workflow_run")
        XCTAssertEqual(model.minGapMinutesText, "30")
        XCTAssertNil(model.problem)
    }

    func testAWebhookWithNoEventTypesAndNoQuietPeriodReadsAsTheHarnessesOwn() {
        var webhook = makeWebhook()
        webhook.eventTypes = nil
        webhook.minGapMinutes = nil
        let model = MacWebhookEditorModel.editing(webhook)
        XCTAssertEqual(model.eventTypesText, "")
        XCTAssertEqual(model.minGapMinutesText, "0")
    }

    func testTheNameTheWindowOffersFollowsTheHandlingRuleThenTheBot() {
        var model = MacWebhookEditorModel()
        model.prompt = "Summarize the release. Then open a task for anything that broke."
        XCTAssertEqual(model.suggestedName(botName: "Housekeeper"), "Summarize the release")

        model.prompt = ""
        XCTAssertEqual(model.suggestedName(botName: "Housekeeper"), "Housekeeper Webhook")
        XCTAssertEqual(model.suggestedName(botName: "  "), "Webhook")
    }

    // MARK: - The request

    func testTheRequestBodyIsWhatTheClientSends() {
        var model = validModel()
        model.prompt = "  Summarize the release.  "
        model.runOn = "cloud"
        model.eventTypesText = "push, workflow_run"
        model.minGapMinutesText = "30"

        let body = model.input().body()
        XCTAssertEqual(body["name"] as? String, "Release Watch")
        XCTAssertEqual(body["prompt"] as? String, "Summarize the release.")
        XCTAssertEqual(body["botId"] as? String, "bot-1")
        XCTAssertEqual(body["runOn"] as? String, "cloud")
        XCTAssertEqual(body["eventTypes"] as? [String], ["push", "workflow_run"])
        XCTAssertEqual(body["minGapMinutes"] as? Int, 30)
        XCTAssertNil(
            body["enabled"],
            "the editor does not change whether a webhook is live"
        )
        XCTAssertNil(
            body["verificationPending"],
            "the list's own button owns the verification wait"
        )
    }

    func testTheBodyCarriesOnlyTheFieldsTheHarnessReads() {
        let body = validModel().input().body()
        XCTAssertEqual(
            body.keys.sorted(),
            ["botId", "eventTypes", "minGapMinutes", "name", "prompt", "runOn"]
        )
    }

    // MARK: - The fixtures

    private func validModel() -> MacWebhookEditorModel {
        var model = MacWebhookEditorModel()
        model.name = "Release Watch"
        model.prompt = "Summarize the release."
        model.botId = "bot-1"
        return model
    }

    private func makeWebhook() -> MacWebhook {
        MacWebhook(
            id: "webhook-1",
            endpointId: "e-1",
            name: "Release Watch",
            prompt: "Summarize the release.",
            botId: "bot-1",
            runOn: "bot",
            enabled: true,
            createdAt: 1_767_000_000_000,
            updatedAt: 1_767_225_600_000,
            lastReceivedAt: 1_767_225_600_000,
            lastRunId: "run-1",
            deliveryCount: 4,
            verificationPending: false,
            verifiedAt: 1_767_225_600_000,
            eventTypes: ["push", "workflow_run"],
            minGapMinutes: 30
        )
    }
}

// MARK: - The rules the list owns

/// The rules the webhook list holds, rather than the editor.
final class MacWebhookRuleTests: XCTestCase {
    func testAWebhookWaitingForARequestCannotBeTurnedOn() {
        var webhook = makeWebhook()
        webhook.enabled = false
        webhook.verificationPending = true
        XCTAssertFalse(webhook.canBeEnabled)

        //  The harness captures the first authenticated request, so the
        //  wait ends when a request arrives.
        webhook.verificationPending = false
        webhook.verifiedAt = 1_767_225_600_000
        XCTAssertTrue(webhook.canBeEnabled)
    }

    func testTheWaitingSentenceIsTheDesktopsOwn() {
        XCTAssertEqual(
            MacWebhook.waitingForARequest,
            "Send a request before turning this webhook on"
        )
    }

    func testTheStatusWordsAreTheDesktopsOwn() {
        var webhook = makeWebhook()
        webhook.enabled = true
        XCTAssertEqual(webhook.statusText, "Active")

        webhook.enabled = false
        XCTAssertEqual(webhook.statusText, "Paused")

        webhook.verificationPending = true
        XCTAssertEqual(webhook.statusText, "Waiting For Test")

        webhook.verificationPending = false
        webhook.verifiedAt = 1_767_225_600_000
        XCTAssertEqual(webhook.statusText, "Ready To Enable")
    }

    func testTheLastDeliveryIsReadInTheWindowWords() {
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        var webhook = makeWebhook()
        webhook.lastReceivedAt = nil
        XCTAssertEqual(webhook.lastReceivedText(now: now), "Never")

        webhook.lastReceivedAt = (now.timeIntervalSince1970 * 1_000) - 30_000
        XCTAssertEqual(webhook.lastReceivedText(now: now), "Just Now")

        webhook.lastReceivedAt = (now.timeIntervalSince1970 * 1_000) - 180_000
        XCTAssertEqual(webhook.lastReceivedText(now: now), "3m Ago")

        webhook.lastReceivedAt = (now.timeIntervalSince1970 * 1_000) - 7_200_000
        XCTAssertEqual(webhook.lastReceivedText(now: now), "2h Ago")
    }

    func testTheDeliveryOutcomeIsReadInTheWindowWords() {
        let attempt = MacWebhookAttempt(
            id: "a-1", webhookId: "webhook-1", receivedAt: 1, outcome: "accepted"
        )
        XCTAssertEqual(attempt.outcomeText, "Accepted")
        XCTAssertEqual(attempt.eventText, "Webhook Event")

        let captured = MacWebhookAttempt(
            id: "a-2", webhookId: "webhook-1", receivedAt: 1, outcome: "captured", eventName: "push"
        )
        XCTAssertEqual(captured.outcomeText, "Test Received")
        XCTAssertEqual(captured.eventText, "push")

        let rejected = MacWebhookAttempt(
            id: "a-3", webhookId: "webhook-1", receivedAt: 1, outcome: "rejected"
        )
        XCTAssertEqual(rejected.outcomeText, "Rejected")
        XCTAssertEqual(rejected.eventText, "Rejected Request")
    }

    func testOnlyALiveWebhookCanBeSentATestRequest() {
        var webhook = makeWebhook()
        XCTAssertTrue(webhook.canSendTest)

        //  The harness refuses a test request for a webhook that is not
        //  on, so a paused row has nothing to test.
        webhook.enabled = false
        XCTAssertFalse(webhook.canSendTest)

        //  A webhook waiting for its first request is off as well.
        webhook.verificationPending = true
        XCTAssertFalse(webhook.canSendTest)
    }

    func testTheCapturedRequestReadsInTheWindowWords() {
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        let sample = MacWebhookVerificationSample(
            receivedAt: (now.timeIntervalSince1970 * 1_000) - 180_000,
            eventName: "push",
            contentType: "application/json",
            preview: "\"ref\":\"main\""
        )
        XCTAssertEqual(sample.eventText, "push")
        XCTAssertEqual(sample.receivedText(now: now), "3m Ago")

        //  A request the harness could not name an event for still reads.
        let unnamed = MacWebhookVerificationSample(receivedAt: 0)
        XCTAssertEqual(unnamed.eventText, "Webhook Event")
    }

    private func makeWebhook() -> MacWebhook {
        MacWebhook(
            id: "webhook-1",
            endpointId: "e-1",
            name: "Release Watch",
            prompt: "Summarize the release.",
            botId: "bot-1",
            runOn: "bot",
            enabled: true,
            createdAt: 1_767_000_000_000,
            updatedAt: 1_767_225_600_000,
            deliveryCount: 4
        )
    }
}

// MARK: - The wire

/// The harness's own answers, read as the window reads them.
final class MacWebhookWireTests: XCTestCase {
    /// One webhook as the harness keeps it, key for key.
    private static let webhookJSON = """
    {
      "id": "3f1a0e2c-0d1e-4a7b-9c3d-2b6a5f4e1d20",
      "endpointId": "e-9",
      "name": "Release Watch",
      "prompt": "Summarize the release and open a task for anything that broke.",
      "botId": "bot-1",
      "runOn": "bot",
      "enabled": true,
      "createdAt": 1767000000000,
      "updatedAt": 1767225600000,
      "lastReceivedAt": 1767225600000,
      "lastRunId": "run-1",
      "deliveryCount": 4,
      "verificationPending": false,
      "verifiedAt": 1767225600000,
      "verificationSample": {
        "receivedAt": 1767225600000,
        "eventName": "push",
        "contentType": "application/json",
        "preview": "{\\"ref\\":\\"main\\"}"
      },
      "eventTypes": ["push", "workflow_run"],
      "actions": ["opened"],
      "requiredLabels": ["bug"],
      "conclusions": ["success"],
      "defaultBranchOnly": true,
      "minSentryLevel": "error",
      "excludeSentryProjects": ["fleet-infra"],
      "pagerdutyUrgency": "high",
      "mergedPullRequestsOnly": false,
      "ignoredCount": 2,
      "lastIgnoredAt": 1767225500000,
      "minGapMinutes": 30,
      "oneShotWake": true
    }
    """

    func testAWebhookReadsTheHarnessAnswer() throws {
        let webhook = try JSONDecoder().decode(
            MacWebhook.self,
            from: Data(Self.webhookJSON.utf8)
        )

        XCTAssertEqual(webhook.id, "3f1a0e2c-0d1e-4a7b-9c3d-2b6a5f4e1d20")
        XCTAssertEqual(webhook.endpointId, "e-9")
        XCTAssertEqual(webhook.name, "Release Watch")
        XCTAssertEqual(webhook.prompt, "Summarize the release and open a task for anything that broke.")
        XCTAssertEqual(webhook.botId, "bot-1")
        XCTAssertEqual(webhook.runOn, "bot")
        XCTAssertTrue(webhook.enabled)
        XCTAssertEqual(webhook.createdAt, 1_767_000_000_000)
        XCTAssertEqual(webhook.updatedAt, 1_767_225_600_000)
        XCTAssertEqual(webhook.lastReceivedAt, 1_767_225_600_000)
        XCTAssertEqual(webhook.lastRunId, "run-1")
        XCTAssertEqual(webhook.deliveryCount, 4)
        XCTAssertEqual(webhook.verificationPending, false)
        XCTAssertEqual(webhook.verifiedAt, 1_767_225_600_000)
        XCTAssertEqual(webhook.eventTypes, ["push", "workflow_run"])
        XCTAssertEqual(webhook.actions, ["opened"])
        XCTAssertEqual(webhook.requiredLabels, ["bug"])
        XCTAssertEqual(webhook.conclusions, ["success"])
        XCTAssertEqual(webhook.defaultBranchOnly, true)
        XCTAssertEqual(webhook.minSentryLevel, "error")
        XCTAssertEqual(webhook.excludeSentryProjects, ["fleet-infra"])
        XCTAssertEqual(webhook.pagerdutyUrgency, "high")
        XCTAssertEqual(webhook.mergedPullRequestsOnly, false)
        XCTAssertEqual(webhook.ignoredCount, 2)
        XCTAssertEqual(webhook.lastIgnoredAt, 1_767_225_500_000)
        XCTAssertEqual(webhook.minGapMinutes, 30)
        XCTAssertEqual(webhook.oneShotWake, true)

        let sample = try XCTUnwrap(webhook.verificationSample)
        XCTAssertEqual(sample.receivedAt, 1_767_225_600_000)
        XCTAssertEqual(sample.eventName, "push")
        XCTAssertEqual(sample.contentType, "application/json")
        XCTAssertEqual(sample.preview, "{\"ref\":\"main\"}")
    }

    func testTheListReadsTheHarnessAnswer() throws {
        let json = """
        {"webhooks":[\(Self.webhookJSON)],
         "attempts":[{"id":"a-1","webhookId":"3f1a0e2c-0d1e-4a7b-9c3d-2b6a5f4e1d20",
           "receivedAt":1767225600000,"outcome":"accepted","statusCode":202,
           "eventName":"push","preview":"{\\"ref\\":\\"main\\"}","deliveryId":"d-1","runId":"run-1"}],
         "ingress":{"available":true,"baseUrl":"https://hooks.example.com"}}
        """
        let list = try JSONDecoder().decode(MacWebhookList.self, from: Data(json.utf8))

        XCTAssertEqual(list.webhooks.count, 1)
        XCTAssertEqual(list.webhooks.first?.name, "Release Watch")
        XCTAssertEqual(list.attempts.count, 1)
        XCTAssertEqual(list.attempts.first?.outcome, "accepted")
        XCTAssertEqual(list.attempts.first?.eventName, "push")
        XCTAssertEqual(list.attempts.first?.runId, "run-1")

        let ingress = try XCTUnwrap(list.ingress)
        XCTAssertTrue(ingress.available)
        XCTAssertEqual(ingress.baseUrl, "https://hooks.example.com")
        XCTAssertNil(ingress.error)
    }

    func testAListWithoutDeliveriesOrAReceiverStillReads() throws {
        let json = "{\"webhooks\":[]}"
        let list = try JSONDecoder().decode(MacWebhookList.self, from: Data(json.utf8))
        XCTAssertEqual(list.webhooks.count, 0)
        XCTAssertEqual(list.attempts.count, 0)
        XCTAssertNil(list.ingress)
    }

    func testAReceiverThatIsNotReadyCarriesItsReason() throws {
        let json = """
        {"webhooks":[],"attempts":[],
         "ingress":{"available":false,"baseUrl":"http://127.0.0.1:8810","error":"port in use"}}
        """
        let list = try JSONDecoder().decode(MacWebhookList.self, from: Data(json.utf8))
        let ingress = try XCTUnwrap(list.ingress)
        XCTAssertFalse(ingress.available)
        XCTAssertEqual(ingress.error, "port in use")
    }
}

// MARK: - Client

private final class MacWebhookStub: URLProtocol {
    struct Capture {
        let method: String?
        let path: String
        let body: Data?
    }

    static let lock = NSLock()
    static var captures: [Capture] = []
    static var statusCode = 200
    static var responseBody = Data("{}".utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.captures.append(Capture(
            method: request.httpMethod,
            path: request.url?.path ?? "",
            body: Self.readBody(from: request)
        ))
        let statusCode = Self.statusCode
        let responseBody = Self.responseBody
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset(statusCode: Int = 200, responseBody: Data = Data("{}".utf8)) {
        lock.lock()
        captures = []
        self.statusCode = statusCode
        self.responseBody = responseBody
        lock.unlock()
    }

    static func captured() -> [Capture] {
        lock.lock()
        defer { lock.unlock() }
        return captures
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class MacWebhookClientTests: XCTestCase {
    private var session: URLSession!
    private var client: CompanionClient!

    override func setUp() {
        super.setUp()
        MacWebhookStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MacWebhookStub.self]
        session = URLSession(configuration: configuration)
        client = CompanionClient(
            connection: Connection(name: "Mac", host: "127.0.0.1", port: 8810),
            token: "paired-token",
            session: session
        )
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        client = nil
        super.tearDown()
    }

    func testTheListAsksTheComputerForItsWebhooks() async throws {
        MacWebhookStub.reset(
            responseBody: Data(#"{"webhooks":[{"id":"w-1","endpointId":"e-1","name":"Release Watch","prompt":"Summarize the release.","botId":"bot-1","runOn":"bot","enabled":true,"createdAt":1,"updatedAt":1,"deliveryCount":0}],"attempts":[],"ingress":{"available":true,"baseUrl":"http://127.0.0.1:8810"}}"#.utf8)
        )

        let list = try await client.webhooks()

        let request = try XCTUnwrap(MacWebhookStub.captured().first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/api/webhooks")
        XCTAssertEqual(list.webhooks.count, 1)
        XCTAssertEqual(list.webhooks.first?.name, "Release Watch")
        XCTAssertEqual(list.webhooks.first?.endpointId, "e-1")
        XCTAssertEqual(list.ingress?.baseUrl, "http://127.0.0.1:8810")
    }

    func testAChangedWebhookCarriesOnlyTheFieldsTheFormEdits() async throws {
        MacWebhookStub.reset(
            responseBody: Data(#"{"webhook":{"id":"w-1","endpointId":"e-1","name":"Release Watch","prompt":"Summarize the release.","botId":"bot-1","runOn":"bot","enabled":true,"createdAt":1,"updatedAt":1,"deliveryCount":0}}"#.utf8)
        )

        let input = MacWebhookInput(
            name: "Release Watch",
            prompt: "Summarize the release.",
            botId: "bot-1",
            runOn: "bot",
            eventTypes: ["push"],
            minGapMinutes: 30
        )
        let saved = try await client.updateWebhook(id: "w-1", input: input)

        let request = try XCTUnwrap(MacWebhookStub.captured().first)
        XCTAssertEqual(request.method, "PATCH")
        XCTAssertEqual(request.path, "/api/webhooks/w-1")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(
            body.keys.sorted(),
            ["botId", "eventTypes", "minGapMinutes", "name", "prompt", "runOn"]
        )
        XCTAssertEqual(body["eventTypes"] as? [String], ["push"])
        XCTAssertEqual(body["minGapMinutes"] as? Int, 30)
        XCTAssertEqual(saved.name, "Release Watch")
    }

    func testAPausedWebhookCarriesOnlyItsEnabledFlag() async throws {
        MacWebhookStub.reset(
            responseBody: Data(#"{"webhook":{"id":"w-1","endpointId":"e-1","name":"Release Watch","prompt":"","botId":"bot-1","runOn":"bot","enabled":false,"createdAt":1,"updatedAt":1,"deliveryCount":0}}"#.utf8)
        )

        let saved = try await client.setWebhookEnabled(id: "w-1", enabled: false)

        let request = try XCTUnwrap(MacWebhookStub.captured().first)
        XCTAssertEqual(request.method, "PATCH")
        XCTAssertEqual(request.path, "/api/webhooks/w-1")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body.keys.sorted(), ["enabled", "verificationPending"])
        XCTAssertEqual(body["enabled"] as? Bool, false)
        XCTAssertEqual(body["verificationPending"] as? Bool, false)
        XCTAssertFalse(saved.enabled)
    }

    func testARemovedWebhookIsDeletedAtItsOwnPath() async throws {
        MacWebhookStub.reset(responseBody: Data(#"{"ok":true}"#.utf8))

        try await client.deleteWebhook(id: "w-1")

        let request = try XCTUnwrap(MacWebhookStub.captured().first)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/webhooks/w-1")
    }

    func testATestRequestIsSentToItsOwnPath() async throws {
        MacWebhookStub.reset(
            responseBody: Data(#"{"deliveryId":"test-1","duplicate":false,"runId":"run-1"}"#.utf8)
        )

        let result = try await client.testWebhook(id: "w-1")

        let request = try XCTUnwrap(MacWebhookStub.captured().first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/webhooks/w-1/test")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body["event"] as? String, "botfleet.test")
        XCTAssertEqual(body["message"] as? String, "Test webhook delivery")
        XCTAssertEqual(result.runId, "run-1")
        XCTAssertEqual(result.deliveryId, "test-1")
        XCTAssertEqual(result.summaryText, "The request was accepted.")
    }

    /// The window must not create a webhook or replace the private URL
    /// that reaches it:  each of those answers carries a signing secret
    /// that exists only in that one answer.  Nothing may grow a call for
    /// either until a decision says where such a secret may live.
    func testTheClientHasNoCreateAndNoRotateCall() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/CompanionCore/MacWebhooks.swift"),
            encoding: .utf8
        )

        //  The only request the client posts is the test request, and it
        //  goes to a webhook that already exists.
        let posts = source
            .components(separatedBy: "computerRoute(")
            .dropFirst()
            .filter { $0.hasPrefix("\"POST\"") }
        XCTAssertEqual(posts.count, 1, "creating a webhook would post to the collection")
        let post = try XCTUnwrap(posts.first)
        XCTAssertTrue(post.contains("/test"), "the only post is a test request")
        XCTAssertFalse(source.contains("/rotate"))

        let sessionSource = try String(
            contentsOf: packageRoot.appendingPathComponent("MacApp/MacSession.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(sessionSource.contains("createWebhook"))
        XCTAssertFalse(sessionSource.contains("rotateWebhook"))
    }

    func testAMissingWebhookCarriesTheHarnessSentence() async throws {
        MacWebhookStub.reset(
            statusCode: 404,
            responseBody: Data(#"{"error":"no such webhook"}"#.utf8)
        )

        do {
            _ = try await client.setWebhookEnabled(id: "w-1", enabled: false)
            XCTFail("a 404 must throw")
        } catch let error as APIError {
            XCTAssertEqual(error.errorDescription, "no such webhook")
        }
    }
}
#endif
