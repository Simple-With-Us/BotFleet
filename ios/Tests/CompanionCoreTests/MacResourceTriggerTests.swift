#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

// MARK: - The rules

/// The Mac window's resource trigger editor.
///
/// The rules live in the core so `swift test` can hold them to the harness's
/// answers:  the name and the prompt are cut where the harness cuts them,
/// the bot is required, the metric and the comparison are ones the harness
/// knows, the threshold is a number the harness would accept, and one
/// cooldown stays inside the range the harness keeps it in.  The last cases
/// hold the editor's form to the bytes the client actually sends, and the
/// client's own answers to the harness's JSON.
final class MacResourceTriggerEditorTests: XCTestCase {
    // MARK: - The refusals

    func testTheFormRefusesEachMissingPiece() {
        var model = MacResourceTriggerEditorModel.blank()
        XCTAssertEqual(model.problem, "Give the trigger a name")

        model = validModel()
        XCTAssertNil(model.problem)

        model.name = "   "
        XCTAssertEqual(model.problem, "Give the trigger a name")

        model = validModel()
        model.prompt = "\n"
        XCTAssertEqual(model.problem, "Tell the bot what to do.")

        model = validModel()
        model.botId = ""
        XCTAssertEqual(model.problem, "Choose a Bot")

        model = validModel()
        model.metric = "cpu_temperature"
        XCTAssertEqual(model.problem, "Choose a metric")

        model = validModel()
        model.cmp = "under"
        XCTAssertEqual(model.problem, "Choose when the trigger fires")

        model = validModel()
        model.thresholdText = "low"
        XCTAssertEqual(model.problem, "Threshold must be a number")

        model = validModel()
        model.cooldownMinutesText = "soon"
        XCTAssertEqual(model.problem, "Cooldown must be a number of minutes")

        model = validModel()
        model.runOn = "phone"
        XCTAssertEqual(model.problem, "Choose where this trigger runs")
    }

    func testTheNameAndThePromptAreCutWhereTheHarnessCutsThem() {
        var model = validModel()
        model.name = String(repeating: "a", count: 120)
        XCTAssertEqual(model.problem, "Name must be 80 characters or fewer")

        model = validModel()
        model.prompt = String(repeating: "b", count: 20_050)
        XCTAssertEqual(model.problem, "Prompt must be 20,000 characters or fewer")

        //  The harness cuts the two itself;  the editor sends the cut value,
        //  so a request never carries more than the harness keeps.
        model.name = "  Disk space is low  "
        model.prompt = String(repeating: "b", count: 20_050)
        let input = model.input()
        XCTAssertEqual(input.name, "Disk space is low")
        XCTAssertEqual(input.prompt.count, 20_000)
    }

    func testTheCooldownStaysInsideTheHarnessRange() {
        var model = validModel()
        model.cooldownMinutesText = "1"
        XCTAssertEqual(model.problem, "Allow between 5 and 1,440 minutes")

        model = validModel()
        model.cooldownMinutesText = "2000"
        XCTAssertEqual(model.problem, "Allow between 5 and 1,440 minutes")

        //  The harness rounds and clamps it;  the editor sends the value
        //  already inside the range, so a save never has to be corrected.
        model = validModel()
        model.cooldownMinutesText = "1"
        XCTAssertEqual(model.input().cooldownMinutes, 5)

        model = validModel()
        model.cooldownMinutesText = "2000"
        XCTAssertEqual(model.input().cooldownMinutes, 1_440)

        model = validModel()
        model.cooldownMinutesText = "45"
        XCTAssertEqual(model.input().cooldownMinutes, 45)
    }

    func testACooldownTooLargeToBeAMinuteIsRefusedRatherThanTrapped() {
        //  A number past the harness's range is out of range, not a crash:
        //  the window refuses it instead of reading it as a minute count.
        var model = validModel()
        model.cooldownMinutesText = "1e300"
        XCTAssertNil(model.cooldownMinutesValue)
        XCTAssertEqual(model.problem, "Allow between 5 and 1,440 minutes")
    }

    func testTheThresholdMustBeANumberTheHarnessAccepts() {
        var model = validModel()
        model.thresholdText = ""
        XCTAssertNil(model.thresholdValue)
        XCTAssertEqual(model.problem, "Threshold must be a number")

        //  The harness reads a finite number, and so does the editor.
        model.thresholdText = "nan"
        XCTAssertNil(model.thresholdValue)

        model.thresholdText = "inf"
        XCTAssertNil(model.thresholdValue)

        model.thresholdText = "80"
        XCTAssertEqual(model.thresholdValue, 80)

        model.thresholdText = " 12.5 "
        XCTAssertEqual(model.thresholdValue, 12.5)
        XCTAssertNil(model.problem)
    }

    // MARK: - The form

    func testANewTriggerUsesTheHarnessDefaults() {
        let model = MacResourceTriggerEditorModel.blank()
        XCTAssertEqual(model.metric, "disk_free_gb")
        XCTAssertEqual(model.cmp, "below")
        XCTAssertEqual(model.thresholdText, "80")
        XCTAssertEqual(model.cooldownMinutesText, "45")
        XCTAssertEqual(model.runOn, "bot")
    }

    func testTheEditorReadsTheHarnessTriggerBack() {
        let trigger = makeTrigger()
        let model = MacResourceTriggerEditorModel.editing(trigger)

        XCTAssertEqual(model.name, "Disk space is low")
        XCTAssertEqual(model.prompt, "Free up disk space.")
        XCTAssertEqual(model.botId, "bot-1")
        XCTAssertEqual(model.runOn, "bot")
        XCTAssertEqual(model.metric, "disk_free_gb")
        XCTAssertEqual(model.cmp, "below")
        XCTAssertEqual(model.thresholdText, "80")
        XCTAssertEqual(model.cooldownMinutesText, "45")
        XCTAssertNil(model.problem)
    }

    func testTheNameTheWindowOffersFollowsTheBot() {
        var model = MacResourceTriggerEditorModel.blank()
        XCTAssertEqual(model.suggestedName(botName: "Housekeeper"), "Housekeeper Resource Watch")
        XCTAssertEqual(model.suggestedName(botName: "  "), "Resource Watch")
    }

    func testTheSuggestedNameFillsANameNobodyWrote() {
        let model = MacResourceTriggerEditorModel.blank()
        XCTAssertEqual(model.withSuggestedName(botName: "Housekeeper").name, "Housekeeper Resource Watch")
        XCTAssertEqual(
            MacResourceTriggerEditorModel(name: "   ").withSuggestedName(botName: "Housekeeper").name,
            "Housekeeper Resource Watch"
        )
    }

    func testTheSuggestedNameNeverReplacesANameThePersonTyped() {
        let model = MacResourceTriggerEditorModel(name: "Disk Rescue")
        XCTAssertEqual(model.withSuggestedName(botName: "Housekeeper").name, "Disk Rescue")
    }

    func testTheSuggestedNameFollowsTheBotUntilThePersonTypesOne() {
        let filled = MacResourceTriggerEditorModel.blank().withSuggestedName(botName: "Housekeeper")
        XCTAssertEqual(filled.name, "Housekeeper Resource Watch")
        let moved = filled.withSuggestedName(botName: "Builder")
        XCTAssertEqual(moved.name, "Builder Resource Watch")
    }

    func testANameThePersonTypedOverTheSuggestionStaysWhenTheBotChanges() {
        var typed = MacResourceTriggerEditorModel.blank().withSuggestedName(botName: "Housekeeper")
        typed.name = "Disk Rescue"
        XCTAssertEqual(typed.withSuggestedName(botName: "Builder").name, "Disk Rescue")
    }

    func testANameFromTheHarnessIsNeverReplaced() {
        let editing = MacResourceTriggerEditorModel.editing(
            MacResourceTrigger(
                id: "t-1", name: "Nightly Watch", prompt: "check", botId: "b-1", runOn: "bot",
                enabled: true, metric: "disk_free_gb", cmp: "below", threshold: 80,
                cooldownMinutes: 45, sustainSamples: 3, lastFiredAt: nil, lastSample: nil,
                lastValue: nil, fireCount: 0, createdAt: 1, updatedAt: 1
            )
        )
        XCTAssertEqual(editing.withSuggestedName(botName: "Builder").name, "Nightly Watch")
    }

    func testClearingTheNameBackToNothingFillsItAgain() {
        var cleared = MacResourceTriggerEditorModel.blank().withSuggestedName(botName: "Housekeeper")
        cleared.name = "   "
        XCTAssertEqual(cleared.withSuggestedName(botName: "Builder").name, "Builder Resource Watch")
    }

    // MARK: - The request

    func testTheRequestBodyIsWhatTheClientSends() {
        var model = validModel()
        model.metric = "ram_used_pct"
        model.cmp = "above"
        model.thresholdText = "92.5"
        model.cooldownMinutesText = "90"
        model.runOn = "cloud"

        let body = model.input().body()
        XCTAssertEqual(body["name"] as? String, "Disk space is low")
        XCTAssertEqual(body["prompt"] as? String, "Free up disk space.")
        XCTAssertEqual(body["botId"] as? String, "bot-1")
        XCTAssertEqual(body["runOn"] as? String, "cloud")
        XCTAssertEqual(body["metric"] as? String, "ram_used_pct")
        XCTAssertEqual(body["cmp"] as? String, "above")
        XCTAssertEqual(body["threshold"] as? Double, 92.5)
        XCTAssertEqual(body["cooldownMinutes"] as? Int, 90)
        XCTAssertNil(
            body["enabled"],
            "the editor does not change whether a trigger is live"
        )
        XCTAssertNil(
            body["sustainSamples"],
            "the harness keeps its own default for the samples a trigger needs"
        )
    }

    func testTheBodyCarriesOnlyTheFieldsTheHarnessReads() {
        let body = validModel().input().body()
        XCTAssertEqual(
            body.keys.sorted(),
            ["botId", "cmp", "cooldownMinutes", "metric", "name", "prompt", "runOn", "threshold"]
        )
    }

    // MARK: - The metrics

    func testTheMetricsAreTheHarnessOnes() {
        XCTAssertEqual(
            MacResourceMetric.all,
            ["disk_free_gb", "disk_used_pct", "ram_used_pct", "swap_used_pct", "swap_used_gb", "load_1m"]
        )
        XCTAssertTrue(MacResourceMetric.isKnown("load_1m"))
        XCTAssertFalse(MacResourceMetric.isKnown("cpu_temperature"))
        XCTAssertEqual(MacResourceMetric.label("disk_free_gb"), "Disk Free (GB)")
    }

    func testTheSummaryNamesTheMetricAndTheLine() {
        let trigger = makeTrigger()
        XCTAssertEqual(trigger.conditionText, "Disk Free (GB) Drops To Or Below 80")
        XCTAssertEqual(MacResourceTrigger.numberText(80), "80")
        XCTAssertEqual(MacResourceTrigger.numberText(80.5), "80.5")
    }

    func testTheLastRunIsReadInTheWindowWords() {
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        var trigger = makeTrigger()
        XCTAssertEqual(trigger.lastRunText(now: now), "Never")

        trigger.lastFiredAt = (now.timeIntervalSince1970 * 1_000) - 30_000
        XCTAssertEqual(trigger.lastRunText(now: now), "Just Now")

        trigger.lastFiredAt = (now.timeIntervalSince1970 * 1_000) - 180_000
        XCTAssertEqual(trigger.lastRunText(now: now), "3m Ago")

        trigger.lastFiredAt = (now.timeIntervalSince1970 * 1_000) - 7_200_000
        XCTAssertEqual(trigger.lastRunText(now: now), "2h Ago")
    }

    // MARK: - The fixtures

    private func validModel() -> MacResourceTriggerEditorModel {
        var model = MacResourceTriggerEditorModel.blank()
        model.name = "Disk space is low"
        model.prompt = "Free up disk space."
        model.botId = "bot-1"
        return model
    }

    private func makeTrigger() -> MacResourceTrigger {
        MacResourceTrigger(
            id: "trigger-1",
            name: "Disk space is low",
            prompt: "Free up disk space.",
            botId: "bot-1",
            runOn: "bot",
            enabled: true,
            metric: "disk_free_gb",
            cmp: "below",
            threshold: 80,
            cooldownMinutes: 45,
            sustainSamples: 3,
            lastFiredAt: nil,
            lastSample: nil,
            lastValue: nil,
            fireCount: 0,
            createdAt: 1,
            updatedAt: 1
        )
    }
}

// MARK: - The wire

/// The harness's own answers, read as the window reads them.
final class MacResourceTriggerWireTests: XCTestCase {
    /// One trigger as the harness keeps it, key for key.
    private static let triggerJSON = """
    {
      "id": "3f1a0e2c-0d1e-4a7b-9c3d-2b6a5f4e1d20",
      "name": "Disk space is low",
      "prompt": "Free up disk space and tell me what you removed.",
      "botId": "bot-1",
      "runOn": "bot",
      "enabled": true,
      "metric": "disk_free_gb",
      "cmp": "below",
      "threshold": 80,
      "cooldownMinutes": 45,
      "sustainSamples": 3,
      "lastFiredAt": 1767225600000,
      "lastSample": {
        "at": 1767225600000,
        "diskFreeGb": 42.5,
        "diskUsedPct": 81.2,
        "ramUsedPct": 63.4,
        "swapUsedPct": null,
        "swapUsedGb": null,
        "swapTotalGb": 9.8,
        "load1m": 1.25
      },
      "lastValue": 42.5,
      "fireCount": 3,
      "createdAt": 1767000000000,
      "updatedAt": 1767225600000
    }
    """

    func testATriggerReadsTheHarnessAnswer() throws {
        let trigger = try JSONDecoder().decode(
            MacResourceTrigger.self,
            from: Data(Self.triggerJSON.utf8)
        )

        XCTAssertEqual(trigger.id, "3f1a0e2c-0d1e-4a7b-9c3d-2b6a5f4e1d20")
        XCTAssertEqual(trigger.name, "Disk space is low")
        XCTAssertEqual(trigger.prompt, "Free up disk space and tell me what you removed.")
        XCTAssertEqual(trigger.botId, "bot-1")
        XCTAssertEqual(trigger.runOn, "bot")
        XCTAssertTrue(trigger.enabled)
        XCTAssertEqual(trigger.metric, "disk_free_gb")
        XCTAssertEqual(trigger.cmp, "below")
        XCTAssertEqual(trigger.threshold, 80)
        XCTAssertEqual(trigger.cooldownMinutes, 45)
        XCTAssertEqual(trigger.sustainSamples, 3)
        XCTAssertEqual(trigger.lastFiredAt, 1_767_225_600_000)
        XCTAssertEqual(trigger.lastValue, 42.5)
        XCTAssertEqual(trigger.fireCount, 3)
        XCTAssertEqual(trigger.createdAt, 1_767_000_000_000)
        XCTAssertEqual(trigger.updatedAt, 1_767_225_600_000)

        let sample = try XCTUnwrap(trigger.lastSample)
        XCTAssertEqual(sample.at, 1_767_225_600_000)
        XCTAssertEqual(sample.diskFreeGb, 42.5)
        XCTAssertEqual(sample.diskUsedPct, 81.2)
        XCTAssertEqual(sample.ramUsedPct, 63.4)
        XCTAssertNil(sample.swapUsedPct)
        XCTAssertNil(sample.swapUsedGb)
        XCTAssertEqual(sample.swapTotalGb, 9.8)
        XCTAssertEqual(sample.load1m, 1.25)
    }

    func testATriggerWithoutTheSampleCountReadsAsOne() throws {
        //  The harness's own stored schema defaults a trigger stored before
        //  the field existed to one, and so does this reader.
        let json = """
        {"id":"t-1","name":"n","prompt":"p","botId":"b","runOn":"bot","enabled":true,
         "metric":"load_1m","cmp":"above","threshold":12,"cooldownMinutes":45,
         "fireCount":0,"createdAt":1,"updatedAt":1}
        """
        let trigger = try JSONDecoder().decode(MacResourceTrigger.self, from: Data(json.utf8))
        XCTAssertEqual(trigger.sustainSamples, 1)
        XCTAssertNil(trigger.lastSample)
        XCTAssertNil(trigger.lastValue)
        XCTAssertNil(trigger.lastFiredAt)
    }

    func testTheListReadsTheHarnessAnswer() throws {
        let json = "{\"triggers\":[\(Self.triggerJSON)]}"
        struct List: Decodable { let triggers: [MacResourceTrigger] }
        let list = try JSONDecoder().decode(List.self, from: Data(json.utf8))
        XCTAssertEqual(list.triggers.count, 1)
        XCTAssertEqual(list.triggers.first?.name, "Disk space is low")
    }
}

// MARK: - Client

private final class MacResourceTriggerStub: URLProtocol {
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

final class MacResourceTriggerClientTests: XCTestCase {
    private var session: URLSession!
    private var client: CompanionClient!

    override func setUp() {
        super.setUp()
        MacResourceTriggerStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MacResourceTriggerStub.self]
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

    func testTheListAsksTheComputerForItsTriggers() async throws {
        MacResourceTriggerStub.reset(
            responseBody: Data(#"{"triggers":[{"id":"t-1","name":"Disk space is low","prompt":"Free up disk space.","botId":"bot-1","runOn":"bot","enabled":true,"metric":"disk_free_gb","cmp":"below","threshold":80,"cooldownMinutes":45,"sustainSamples":3,"fireCount":0,"createdAt":1,"updatedAt":1}]}"#.utf8)
        )

        let triggers = try await client.resourceTriggers()

        let request = try XCTUnwrap(MacResourceTriggerStub.captured().first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/api/resource-triggers")
        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(triggers.first?.name, "Disk space is low")
        XCTAssertEqual(triggers.first?.threshold, 80)
    }

    func testAMadeTriggerCarriesOnlyTheFieldsTheHarnessReads() async throws {
        MacResourceTriggerStub.reset(
            responseBody: Data(#"{"trigger":{"id":"t-1","name":"n","prompt":"p","botId":"b","runOn":"bot","enabled":true,"metric":"load_1m","cmp":"above","threshold":12,"cooldownMinutes":45,"sustainSamples":3,"fireCount":0,"createdAt":1,"updatedAt":1}}"#.utf8)
        )

        let input = MacResourceTriggerInput(
            name: "Disk space is low",
            prompt: "Free up disk space.",
            botId: "bot-1",
            runOn: "bot",
            metric: "load_1m",
            cmp: "above",
            threshold: 12,
            cooldownMinutes: 45
        )
        _ = try await client.createResourceTrigger(input)

        let request = try XCTUnwrap(MacResourceTriggerStub.captured().first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/resource-triggers")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(
            body.keys.sorted(),
            ["botId", "cmp", "cooldownMinutes", "metric", "name", "prompt", "runOn", "threshold"]
        )
        XCTAssertEqual(body["threshold"] as? Double, 12)
    }

    func testAPausedTriggerCarriesOnlyItsEnabledFlag() async throws {
        MacResourceTriggerStub.reset(
            responseBody: Data(#"{"trigger":{"id":"t-1","name":"n","prompt":"p","botId":"b","runOn":"bot","enabled":false,"metric":"load_1m","cmp":"above","threshold":12,"cooldownMinutes":45,"sustainSamples":3,"fireCount":0,"createdAt":1,"updatedAt":1}}"#.utf8)
        )

        let saved = try await client.setResourceTriggerEnabled(id: "t-1", enabled: false)

        let request = try XCTUnwrap(MacResourceTriggerStub.captured().first)
        XCTAssertEqual(request.method, "PATCH")
        XCTAssertEqual(request.path, "/api/resource-triggers/t-1")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body.keys.sorted(), ["enabled"])
        XCTAssertEqual(body["enabled"] as? Bool, false)
        XCTAssertFalse(saved.enabled)
    }

    func testARemovedTriggerIsDeletedAtItsOwnPath() async throws {
        MacResourceTriggerStub.reset(responseBody: Data(#"{"ok":true}"#.utf8))

        try await client.deleteResourceTrigger(id: "t-1")

        let request = try XCTUnwrap(MacResourceTriggerStub.captured().first)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/resource-triggers/t-1")
    }

    func testAMissingTriggerCarriesTheHarnessSentence() async throws {
        MacResourceTriggerStub.reset(
            statusCode: 404,
            responseBody: Data(#"{"error":"no such resource trigger"}"#.utf8)
        )

        do {
            _ = try await client.setResourceTriggerEnabled(id: "t-1", enabled: false)
            XCTFail("a 404 must throw")
        } catch let error as APIError {
            XCTAssertEqual(error.errorDescription, "no such resource trigger")
        }
    }
}
#endif
