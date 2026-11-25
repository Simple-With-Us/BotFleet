import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Engine Driver Factory (BF-2689 Slice 2)")
struct NativeEngineDriverFactoryTests {
    private struct NeverLauncher: EngineProcessLauncher {
        func launch(spec: EngineSpawnSpec, threadId: String, engineId: String) async throws -> EngineProcessSession {
            throw EngineDriverError.spawnFailed("not launched in factory tests")
        }
    }

    @Test("Every supported matrix engine builds a driver carrying its own engine id")
    func supportedEnginesBuildDrivers() throws {
        for id in NativeEngineDriverFactory.supportedEngines {
            let driver = try NativeEngineDriverFactory.makeDriver(for: id, launcher: NeverLauncher())
            #expect(driver.engineId == id.rawValue)
        }
    }

    @Test("Engines without a native driver are refused, not silently substituted")
    func unsupportedEnginesRefused() {
        for id in EngineMatrixID.allCases where !NativeEngineDriverFactory.supports(id) {
            #expect(throws: NativeEngineDriverFactoryError.noNativeDriver(engineId: id.rawValue)) {
                _ = try NativeEngineDriverFactory.makeDriver(for: id, launcher: NeverLauncher())
            }
        }
        #expect(!NativeEngineDriverFactory.supports(.grokApi))
        #expect(!NativeEngineDriverFactory.supports(.cursor))
    }

    @Test("An empty or whitespace-only executable override is refused")
    func emptyOrWhitespaceExecutableRefused() throws {
        for blank in ["", "   ", "\t\n "] {
            #expect(throws: NativeEngineDriverFactoryError.missingExecutable(engineId: "claude")) {
                _ = try NativeEngineDriverFactory.makeDriver(for: .claude, launcher: NeverLauncher(), executableOverride: blank)
            }
        }
        let trimmed = try NativeEngineDriverFactory.makeDriver(
            for: .claude,
            launcher: NeverLauncher(),
            executableOverride: "  /usr/local/bin/claude \n"
        )
        #expect(trimmed.engineId == "claude")
    }

    @Test("Matrix registration preserves nil modelId and separates missing launcher from unsupported engine")
    func matrixRegistrationPreservesModelAndDistinguishesLauncherError() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("driver-factory-runtime-\(UUID().uuidString)", isDirectory: true)
        let workspacesRoot = base.appendingPathComponent("workspaces", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let database = try DatabaseService(path: ":memory:")
        let runtime = NativeMacCompanionRuntime(database: database, workspacesRoot: workspacesRoot)

        await #expect(throws: NativeEngineDriverFactoryError.noNativeDriver(engineId: "grok-api")) {
            try await runtime.registerBot(
                MacBotExecutionProfile(id: "bot-api", threadId: "t-api", engineId: "grok-api"),
                matrixEngine: .grokApi
            )
        }

        #if !os(macOS)
        await #expect(throws: NativeEngineDriverFactoryError.processLauncherUnavailable(engineId: "mcode")) {
            try await runtime.registerBot(
                MacBotExecutionProfile(id: "bot-missing-launcher", threadId: "t-missing", engineId: "mcode"),
                matrixEngine: .mcode
            )
        }
        #endif

        // Nil modelId stays nil so mcode/muse keep their advertised session default instead of inheriting a stale matrix placeholder.
        try await runtime.registerBot(
            MacBotExecutionProfile(id: "bot-mcode", threadId: "t-mcode", engineId: "mcode", modelId: nil),
            matrixEngine: .mcode,
            launcherOverride: NeverLauncher()
        )
        let registeredNil = await runtime.macExecutionContext.registeredProfile(forBotId: "bot-mcode")
        #expect(registeredNil?.engineId == "mcode")
        #expect(registeredNil?.modelId == nil)

        try await runtime.registerBot(
            MacBotExecutionProfile(id: "bot-claude", threadId: "t-claude", engineId: "ignored-id", modelId: "claude-opus-4-6"),
            matrixEngine: .claude,
            launcherOverride: NeverLauncher()
        )
        let registeredExplicit = await runtime.macExecutionContext.registeredProfile(forBotId: "bot-claude")
        #expect(registeredExplicit?.engineId == "claude")
        #expect(registeredExplicit?.modelId == "claude-opus-4-6")

        await runtime.runtime.shutdown()
    }
}
