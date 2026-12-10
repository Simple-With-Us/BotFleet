// The rules the native Mac app's model settings follow:  how many fallbacks
// a bot may be given, how many tokens a ceiling may name, and why a choice
// cannot be saved.

import XCTest
@testable import CompanionCore

final class MacModelSettingsTests: XCTestCase {

    // MARK: - Fixtures

    private func instance(
        id: String = "claude",
        models: [String] = ["claude-opus-4-1", "claude-sonnet-4-5"]
    ) throws -> Instance {
        let object: [String: Any] = [
            "instanceId": id,
            "driverKind": "claude",
            "displayName": "Claude",
            "snapshot": ["state": "available"],
            "models": [
                "default": models.first ?? "",
                "options": models.map { ["id": $0, "label": $0] as [String: Any] },
            ],
            "capabilities": [String: Any](),
        ]
        return try JSONDecoder().decode(Instance.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func selection(
        instanceId: String = "claude",
        model: String = "claude-opus-4-1",
        effort: String? = nil,
        contextCap: Int? = nil,
        maxOutputTokens: Int? = nil,
        fallbacks: [ModelSelection]? = nil
    ) -> ModelSelection {
        ModelSelection(
            instanceId: instanceId,
            model: model,
            effort: effort,
            contextCap: contextCap,
            maxOutputTokens: maxOutputTokens,
            fallbacks: fallbacks
        )
    }

    // MARK: - What may be saved

    func testAChoiceTheHarnessOffersIsAccepted() throws {
        XCTAssertNil(MacModelSettings.problem(selection: selection(), roster: [try instance()]))
    }

    func testAnEffortTheHarnessKnowsIsAccepted() throws {
        XCTAssertNil(MacModelSettings.problem(
            selection: selection(effort: "high"),
            roster: [try instance()]
        ))
    }

    func testACeilingInsideTheBoundIsAccepted() throws {
        XCTAssertNil(MacModelSettings.problem(
            selection: selection(contextCap: 200_000, maxOutputTokens: 8_000),
            roster: [try instance()]
        ))
    }

    // MARK: - What is refused

    func testAChoiceWithNoEngineIsRefused() throws {
        XCTAssertEqual(
            MacModelSettings.problem(selection: selection(instanceId: ""), roster: [try instance()]),
            "Choose an engine for this bot."
        )
    }

    func testAChoiceWithNoModelIsRefused() throws {
        XCTAssertEqual(
            MacModelSettings.problem(selection: selection(model: ""), roster: [try instance()]),
            "Choose a model for this bot."
        )
    }

    func testAModelTheEngineDoesNotOfferIsRefused() throws {
        XCTAssertEqual(
            MacModelSettings.problem(selection: selection(model: "gpt-9"), roster: [try instance()]),
            "Claude does not offer gpt-9."
        )
    }

    func testAnEffortTheFleetDoesNotKnowIsRefused() throws {
        XCTAssertEqual(
            MacModelSettings.problem(selection: selection(effort: "enormous"), roster: [try instance()]),
            "enormous is not an effort level this fleet knows."
        )
    }

    func testACeilingOutsideTheBoundIsRefused() throws {
        XCTAssertEqual(
            MacModelSettings.problem(
                selection: selection(contextCap: MacModelSettings.maximumTokens + 1),
                roster: [try instance()]
            ),
            "The input ceiling must be between 1 and \(MacModelSettings.maximumTokens) tokens."
        )
        XCTAssertEqual(
            MacModelSettings.problem(
                selection: selection(maxOutputTokens: 0),
                roster: [try instance()]
            ),
            "The output ceiling must be between 1 and \(MacModelSettings.maximumTokens) tokens."
        )
    }

    func testMoreFallbacksThanTheCapAreRefused() throws {
        let fallbacks = (0..<(MacModelSettings.maximumFallbacks + 1)).map { _ in
            selection(model: "claude-sonnet-4-5")
        }
        XCTAssertEqual(
            MacModelSettings.problem(selection: selection(fallbacks: fallbacks), roster: [try instance()]),
            "A bot may have at most \(MacModelSettings.maximumFallbacks) fallback models."
        )
    }

    func testAFallbackWithFallbacksOfItsOwnIsRefused() throws {
        let nested = selection(fallbacks: [selection(model: "claude-sonnet-4-5")])
        XCTAssertEqual(
            MacModelSettings.problem(selection: selection(fallbacks: [nested]), roster: [try instance()]),
            "A fallback model cannot have fallbacks of its own."
        )
    }

    func testAChainThatPredatesTheCapKeepsWorking() throws {
        let fallbacks = (0..<4).map { _ in selection(model: "claude-sonnet-4-5") }
        XCTAssertNil(MacModelSettings.problem(
            selection: selection(fallbacks: fallbacks),
            roster: [try instance()],
            storedFallbacks: 4
        ))
    }
    // MARK: - Choosing a model

    func testChoosingEffortSetsAndClears() {
        let base = ModelSelection(instanceId: "claude", model: "claude-opus-4-1", effort: nil, latest: nil)
        let set = MacModelSettings.choosingEffort("high", from: base)
        XCTAssertEqual(set.effort, "high")
        XCTAssertEqual(set.model, base.model)
        XCTAssertNil(MacModelSettings.choosingEffort(nil, from: set).effort)
    }

    func testChoosingModelClearsTheClassFloatAndPrunesAnUnofferedEffort() throws {
        let inst = try instance()
        var start = ModelSelection(instanceId: "claude", model: "claude-opus-4-1", effort: "high", latest: "opus")
        start = MacModelSettings.choosingModel("claude-sonnet-4-5", in: inst, from: start)
        XCTAssertEqual(start.model, "claude-sonnet-4-5")
        XCTAssertNil(start.latest)
        // The fixture offers no effort levels, so the effort cannot stand.
        XCTAssertNil(start.effort)
    }

    func testChoosingLatestResolvesToTheNewestModelInTheClass() throws {
        let inst = try instance()
        let start = ModelSelection(instanceId: "claude", model: "claude-opus-4-1")
        let chosen = MacModelSettings.choosingLatest("sonnet", in: inst, from: start)
        XCTAssertEqual(chosen.latest, "sonnet")
        XCTAssertEqual(chosen.model, "claude-sonnet-4-5")
    }

    func testChoosingKeepsAnEffortTheNewModelOffers() throws {
        let object: [String: Any] = [
            "instanceId": "claude",
            "driverKind": "claude",
            "displayName": "Claude",
            "snapshot": ["state": "available"],
            "models": [
                "default": "claude-opus-4-1",
                "options": [
                    ["id": "claude-opus-4-1", "label": "claude-opus-4-1"] as [String: Any],
                    ["id": "claude-sonnet-4-5", "label": "claude-sonnet-4-5"] as [String: Any],
                ],
            ],
            "capabilities": ["effortLevels": ["low", "high"]],
        ]
        let inst = try JSONDecoder().decode(Instance.self, from: JSONSerialization.data(withJSONObject: object))
        let start = ModelSelection(instanceId: "claude", model: "claude-opus-4-1", effort: "high")
        let chosen = MacModelSettings.choosingModel("claude-sonnet-4-5", in: inst, from: start)
        XCTAssertEqual(chosen.effort, "high")
    }
}
