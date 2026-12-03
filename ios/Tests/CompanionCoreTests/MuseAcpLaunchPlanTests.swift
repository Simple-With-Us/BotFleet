import Foundation
import Testing
@testable import CompanionCore

@Suite("Muse ACP launch plan")
struct MuseAcpLaunchPlanTests {
    /// The config options Muse Code's own ACP v1 server advertised on this
    /// host (Muse Code 1.4.25), captured from a real `session/new` reply.
    ///
    /// The native surface advertises plain model ids, the community adapter
    /// advertises one provider-qualified value, and the two never agree on
    /// the list.  The fleet's bots save `muse-wonder-1.0-contributor`, which
    /// only the native surface offers.
    private func nativeSessionReply() -> [String: Any] {
        let modelIds = [
            "muse-wonder-1.0",
            "muse-wonder-1.0-contributor",
            "muse-wonder-full-1.0",
            "muse-wonder-full-1.0-contributor",
            "muse-ember-1.0",
            "muse-spark-1.3",
            "muse-spark-1.3-contributor",
            "muse-spark-1.2",
            "muse-spark-1.2-contributor",
        ]
        return [
            "sessionId": "01a23aa5-3e5e-7b01-a132-0b3084e8aa82",
            "configOptions": [
                [
                    "id": "mode",
                    "name": "Mode",
                    "category": "mode",
                    "type": "select",
                    "currentValue": "allowAll",
                    "options": [
                        ["value": "allowAll", "name": "Allow all"],
                        ["value": "promptUnmatched", "name": "Ask before unmatched actions"],
                        ["value": "onRequest", "name": "Ask on request"],
                        ["value": "denyUnmatched", "name": "Deny unmatched actions"],
                    ],
                ],
                [
                    "id": "model",
                    "name": "Model",
                    "category": "model",
                    "type": "select",
                    "currentValue": "muse-wonder-full-1.0",
                    "options": modelIds.map { ["value": $0, "name": $0] },
                ],
            ],
        ]
    }

    @Test("The native surface is preferred when Muse Code serves ACP itself")
    func nativeSurfaceWins() throws {
        let plan = try #require(MuseAcpLaunchResolver.resolve(
            museExecutable: "/usr/local/bin/muse",
            adapterExecutable: "/usr/local/bin/muse-code-acp",
            nativeSupported: true
        ))
        #expect(plan.backend == .native)
        #expect(plan.launch.executable == "/usr/local/bin/muse")
        #expect(plan.launch.arguments == ["acp"])
        #expect(plan.launch.environment["MUSE_EXPERIMENTAL_ACP"] == "on")
        // The surface opens in "allow all";  the app runs Muse on the
        // posture the server runs it with.
        #expect(plan.launch.sessionConfigOptions == ["mode": "onRequest"])
    }

    @Test("The adapter stays the fallback for a Muse build with no ACP subcommand")
    func adapterFallback() throws {
        let plan = try #require(MuseAcpLaunchResolver.resolve(
            museExecutable: "/usr/local/bin/muse",
            adapterExecutable: "/usr/local/bin/muse-code-acp",
            nativeSupported: false
        ))
        #expect(plan.backend == .adapter)
        #expect(plan.launch.executable == "/usr/local/bin/muse-code-acp")
        #expect(plan.launch.arguments.isEmpty)
        // The adapter opens in "on request" already, so it needs no switch.
        #expect(plan.launch.sessionConfigOptions.isEmpty)
    }

    @Test("No Muse surface on the host means no plan")
    func noSurface() {
        #expect(MuseAcpLaunchResolver.resolve(
            museExecutable: nil,
            adapterExecutable: nil,
            nativeSupported: false
        ) == nil)
        #expect(MuseAcpLaunchResolver.resolve(
            museExecutable: nil,
            adapterExecutable: "/usr/local/bin/muse-code-acp",
            nativeSupported: true
        )?.backend == .adapter)
    }

    @Test("The resolver probes the installed Muse binary and the adapter beside it")
    func resolverProbesTheHost() async throws {
        let probeLog = ProbeLog()
        let resolver = MuseAcpLaunchPlanResolver(
            isExecutable: { path in path == "/opt/muse/muse" || path == "/opt/muse/muse-code-acp" },
            nativeSupport: { executable, _ in
                probeLog.record(executable)
                return .supported
            }
        )
        let plan = try #require(await resolver.launchPlan(
            engineId: "muse",
            environment: ["PATH": "/opt/muse", "HOME": "/Users/jay"]
        ))
        #expect(plan.executable == "/opt/muse/muse")
        #expect(plan.arguments == ["acp"])
        #expect(probeLog.executables == ["/opt/muse/muse"])

        // Another engine keeps the matrix row's own executable.
        #expect(await resolver.launchPlan(
            engineId: "cursor",
            environment: ["PATH": "/opt/muse", "HOME": "/Users/jay"]
        ) == nil)
    }

    @Test("A probe that ran out of time asks again instead of pinning the adapter")
    func unknownProbeIsNotACachedAnswer() async throws {
        let probeLog = ProbeLog()
        let resolver = MuseAcpLaunchPlanResolver(
            isExecutable: { path in path == "/opt/muse/muse" || path == "/opt/muse/muse-code-acp" },
            nativeSupport: { executable, _ in
                probeLog.record(executable)
                return .unknown
            }
        )
        // No plan:  the turn runs the matrix row's own executable, and the
        // next turn probes again.
        #expect(await resolver.launchPlan(
            engineId: "muse",
            environment: ["PATH": "/opt/muse", "HOME": "/Users/jay"]
        ) == nil)
        #expect(await resolver.launchPlan(
            engineId: "muse",
            environment: ["PATH": "/opt/muse", "HOME": "/Users/jay"]
        ) == nil)
        #expect(probeLog.executables.count == 2)
    }

    @Test("A Muse build without the ACP subcommand keeps the adapter")
    func unsupportedProbeUsesTheAdapter() async throws {
        let resolver = MuseAcpLaunchPlanResolver(
            isExecutable: { path in path == "/opt/muse/muse" || path == "/opt/muse/muse-code-acp" },
            nativeSupport: { _, _ in .unsupported }
        )
        let plan = try #require(await resolver.launchPlan(
            engineId: "muse",
            environment: ["PATH": "/opt/muse", "HOME": "/Users/jay"]
        ))
        #expect(plan.executable == "/opt/muse/muse-code-acp")
        #expect(plan.arguments.isEmpty)
    }

    @Test("A saved contributor model resolves against the native surface's plain ids")
    func savedModelResolvesOnTheNativeSurface() throws {
        let reply = nativeSessionReply()
        #expect(try AcpProcessRunner.resolveMuseModelSelection(
            requestedModel: "muse-wonder-1.0-contributor",
            sessionReply: reply
        ) == .wireValue("muse-wonder-1.0-contributor"))
        #expect(try AcpProcessRunner.resolveMuseModelSelection(
            requestedModel: "muse-spark-1.2",
            sessionReply: reply
        ) == .wireValue("muse-spark-1.2"))
    }

    @Test("The adapter's single model still refuses a model it does not offer")
    func adapterStillRefusesAnUnadvertisedModel() throws {
        let adapterValue = "muse-model:%5B%22meta%22%2Cnull%2C%22muse-wonder-full-1.0%22%5D"
        let reply: [String: Any] = [
            "configOptions": [
                [
                    "id": "model",
                    "type": "select",
                    "currentValue": adapterValue,
                    "options": [["value": adapterValue, "name": "muse-wonder-full-1.0"]],
                ]
            ]
        ]
        #expect(throws: (any Error).self) {
            try AcpProcessRunner.resolveMuseModelSelection(
                requestedModel: "muse-wonder-1.0-contributor",
                sessionReply: reply
            )
        }
        #expect(try AcpProcessRunner.resolveMuseModelSelection(
            requestedModel: "muse-wonder-full-1.0",
            sessionReply: reply
        ) == .wireValue(adapterValue))
    }

    @Test("The posture the launch needs is read from the session's own options")
    func postureValues() {
        let reply = nativeSessionReply()
        #expect(AcpProcessRunner.advertisedConfigValues(configId: "mode", sessionReply: reply)?
            .contains("onRequest") == true)
        #expect(AcpProcessRunner.advertisedConfigValues(configId: "mode", sessionReply: reply)?
            .contains("allowAll") == true)
        #expect(AcpProcessRunner.advertisedConfigValues(configId: "sandbox", sessionReply: reply) == nil)
    }

    @Test("A launch plan replaces the matrix row's executable and arguments")
    func planOverridesTheMatrixRow() {
        let input = TurnInput(threadId: "muse-test", botId: "bot", prompt: "hello")
        let plan = EngineLaunchPlan(
            executable: "/usr/local/bin/muse",
            arguments: ["acp"],
            environment: ["MUSE_EXPERIMENTAL_ACP": "on"]
        )
        let spec = AcpProcessRunner.buildSpawnSpec(
            harnessKind: .muse,
            executable: "muse-code-acp",
            launchPlan: plan,
            input: input
        )
        #expect(spec.executable == "/usr/local/bin/muse")
        #expect(spec.arguments == ["acp"])
        #expect(spec.environment["MUSE_EXPERIMENTAL_ACP"] == "on")

        // Without a plan the row's own executable stands.
        let rowSpec = AcpProcessRunner.buildSpawnSpec(harnessKind: .muse, input: input)
        #expect(rowSpec.executable == "muse-code-acp")
        #expect(rowSpec.arguments.isEmpty)
    }
}

/// Records the executables a probe was asked about.
private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []

    func record(_ executable: String) {
        lock.lock()
        seen.append(executable)
        lock.unlock()
    }

    var executables: [String] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

@Suite("The Muse ACP probe's answers")
struct MuseAcpProbeAnswerTests {
    @Test("An exit code that cannot execute the binary is unknown, not a no")
    func executionFailureIsUnknown() {
        #expect(MuseAcpNativeSupport.support(forExitStatus: 0) == .supported)
        #expect(MuseAcpNativeSupport.support(forExitStatus: 1) == .unsupported)
        #expect(MuseAcpNativeSupport.support(forExitStatus: 2) == .unsupported)
        #expect(MuseAcpNativeSupport.support(forExitStatus: 126) == .unknown)
        #expect(MuseAcpNativeSupport.support(forExitStatus: 127) == .unknown)
    }

    @Test("The probe runs with the user's own directories on the path")
    func probePathIsAugmented() {
        // An app opened from the Finder inherits a short path, and the Muse
        // launcher needs what it needs to run.
        let augmented = MacCliSearchPath.augmented(path: "/usr/bin:/bin", home: "/Users/jay")
        #expect(augmented.hasPrefix("/usr/bin:/bin"))
        #expect(augmented.contains("/Users/jay/.local/bin"))
        #expect(augmented.contains("/opt/homebrew/bin"))
    }
}
