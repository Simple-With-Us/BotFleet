import Foundation
import Testing
@testable import CompanionCore

/// The launch posture the native Mac client puts a Muse session in.
///
/// The surface's own default is "allow all", so the posture is mandatory:
/// a surface that will not take it must not run the turn under its own
/// default.  The round-trip answer is the check, so an advertisement that
/// cannot be read is not a refusal either:  the surface's own answer
/// decides.
@Suite("Muse launch posture")
struct NativeMuseLaunchPostureTests {
    /// A launch plan that asks for the posture the server runs Muse with.
    private func posturePlan() -> EngineLaunchPlan {
        EngineLaunchPlan(
            executable: "/opt/muse/muse",
            arguments: ["acp"],
            environment: ["MUSE_EXPERIMENTAL_ACP": "on"],
            sessionConfigOptions: ["mode": "onRequest"]
        )
    }

    /// A resolver that always answers with the same plan.
    private struct FixedPlanResolver: EngineLaunchPlanResolving {
        let plan: EngineLaunchPlan
        func launchPlan(engineId: String, environment: [String: String]) async -> EngineLaunchPlan? {
            plan
        }
    }

    private func fixture(
        id: String,
        modeOptions: String,
        replyResultJSON: String? = nil
    ) -> EngineReplayFixture {
        let input = TurnInput(threadId: "thread-\(id)", botId: "bot-muse", prompt: "hello")
        let plan = posturePlan()
        return EngineReplayFixture(
            id: id,
            family: .muse,
            title: "Muse launch posture \(id)",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(
                harnessKind: .muse,
                launchPlan: plan,
                input: input
            ),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"agentCapabilities":{}}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"\#(id)","configOptions":[{"id":"mode","type":"select","currentValue":"allowAll","options":\#(modeOptions)}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: replyResultJSON
                        ?? #"{"configOptions":[{"id":"mode","type":"select","currentValue":"onRequest"}]}"#
                ),
                .onClientRequest(method: "session/prompt", replyResultJSON: #"{"stopReason":"end_turn"}"#),
            ],
            expectedEvents: []
        )
    }

    @Test("The posture is applied and the surface confirms it")
    func postureIsAppliedAndConfirmed() async throws {
        let fixture = fixture(
            id: "muse-posture-applied",
            modeOptions: #"[{"value":"allowAll","name":"Allow all"},{"value":"onRequest","name":"Ask on request"}]"#
        )
        let launcher = ScriptedProcessLauncher(fixture: fixture)
        let runner = AcpProcessRunner(
            harnessKind: .muse,
            launcher: launcher,
            launchPlanResolver: FixedPlanResolver(plan: posturePlan())
        )
        let stream = try await runner.sendTurn(input: fixture.input)
        var events: [TurnEvent] = []
        for await event in stream { events.append(event) }

        #expect(events.contains(.configUpdated(key: "mode", value: "onRequest")))
        #expect(events.contains(.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)))

        let requests = try jsonRpcRequests(await launcher.getCapturedStdinLines())
        let posture = requests.first(where: { $0.method == "session/set_config_option" })
        #expect(posture?.params["configId"] as? String == "mode")
        #expect(posture?.params["value"] as? String == "onRequest")
    }

    @Test("A surface that will not take the posture refuses the turn")
    func surfaceThatCannotTakeThePostureRefusesTheTurn() async throws {
        let fixture = fixture(
            id: "muse-posture-refused",
            modeOptions: #"[{"value":"allowAll","name":"Allow all"}]"#,
            replyResultJSON: #"{"configOptions":[{"id":"mode","type":"select","currentValue":"allowAll"}]}"#
        )
        let launcher = ScriptedProcessLauncher(fixture: fixture)
        let runner = AcpProcessRunner(
            harnessKind: .muse,
            launcher: launcher,
            launchPlanResolver: FixedPlanResolver(plan: posturePlan())
        )
        let stream = try await runner.sendTurn(input: fixture.input)
        var events: [TurnEvent] = []
        for await event in stream { events.append(event) }

        // The turn is refused rather than run under the surface's own
        // "allow all" default.
        #expect(events.contains { event in
            if case .error(let code, _) = event { return code == "config_mismatch" }
            return false
        })
        #expect(!events.contains(.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)))
    }
}

/// One JSON-RPC request the client wrote to the engine.
private struct PostedRequest {
    let method: String
    let params: [String: Any]
}

/// The requests the client wrote, read back from the recorded stdin lines.
private func jsonRpcRequests(_ lines: [String]) throws -> [PostedRequest] {
    var requests: [PostedRequest] = []
    for line in lines {
        guard let data = line.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String else { continue }
        requests.append(PostedRequest(method: method, params: object["params"] as? [String: Any] ?? [:]))
    }
    return requests
}
