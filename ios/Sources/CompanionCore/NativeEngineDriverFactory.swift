import Foundation

/// Errors from building a native engine driver out of the 13-engine matrix (`BF-2689`).
public enum NativeEngineDriverFactoryError: LocalizedError, Equatable, Sendable {
    /// The engine has no native Swift driver yet (HTTPS API engines and ACP engines other than grok, mcode, muse and cursor).
    case noNativeDriver(engineId: String)
    /// The matrix row names no executable to launch.
    case missingExecutable(engineId: String)
    /// The engine has a native driver, but this host has no owned-process
    /// launcher to run it with (off macOS).  Distinct from `noNativeDriver`
    /// so callers can tell an unsupported engine from a missing platform
    /// launcher.
    case missingLauncher(engineId: String)

    public var errorDescription: String? {
        switch self {
        case .noNativeDriver(let engineId):
            return "Engine '\(engineId)' has no native Swift driver yet."
        case .missingExecutable(let engineId):
            return "Engine '\(engineId)' names no executable."
        case .missingLauncher(let engineId):
            return "Engine '\(engineId)' has a native driver, but this host has no process launcher for it."
        }
    }
}

/// Builds the real native `EngineDriver` for a matrix row, so the Mac composition can register
/// drivers by engine id instead of hand-constructing each runner (`BF-2689` Slice 2).
public enum NativeEngineDriverFactory {
    /// Engines that have a native driver today.
    public static let supportedEngines: [EngineMatrixID] = [
        .antigravity, .claude, .codex, .grokAcp, .mcode, .muse, .cursor,
    ]

    public static func supports(_ id: EngineMatrixID) -> Bool {
        supportedEngines.contains(id)
    }

    /// Creates the driver for `id`.  `launcher` must be the runtime's owned-process launcher
    /// so its processes are visible to `processFinished` waits.
    public static func makeDriver(
        for id: EngineMatrixID,
        launcher: any EngineProcessLauncher,
        executableOverride: String? = nil
    ) throws -> any EngineDriver {
        let descriptor = EngineMatrixRegistry.descriptor(for: id)
        guard supports(id) else {
            throw NativeEngineDriverFactoryError.noNativeDriver(engineId: id.rawValue)
        }
        guard let executable = executableOverride ?? descriptor.executable,
              !executable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeEngineDriverFactoryError.missingExecutable(engineId: id.rawValue)
        }
        switch id {
        case .antigravity:
            return AntigravityStreamRunner(engineId: id.rawValue, executable: executable, launcher: launcher)
        case .claude:
            return ClaudeStreamRunner(engineId: id.rawValue, executable: executable, launcher: launcher)
        case .codex:
            return CodexAppServerRunner(engineId: id.rawValue, executable: executable, launcher: launcher)
        case .grokAcp:
            return AcpProcessRunner(harnessKind: .grok, engineId: id.rawValue, executable: executable, launcher: launcher)
        case .mcode:
            return AcpProcessRunner(harnessKind: .mcode, engineId: id.rawValue, executable: executable, launcher: launcher)
        case .muse:
            // Muse answers under two surfaces:  its own ACP v1 server and
            // the community adapter.  The plan resolver picks the one this
            // host can offer the saved model on.
            //
            // The client gate is fail-closed and says so:  the native app has
            // no approval surface of its own, so a request the engine makes
            // is cancelled rather than silently allowed.  The launch plan
            // puts the session on the posture the server runs Muse with, so
            // the engine asks before it acts and the answer here is the
            // only one there is.
            return AcpProcessRunner(
                harnessKind: .muse,
                engineId: id.rawValue,
                executable: executable,
                launcher: launcher,
                permissionHandler: { _, _, _ in .cancel },
                launchPlanResolver: MuseAcpLaunchPlanResolver()
            )
        case .cursor:
            // Cursor Agent rides the runner's vanilla ACP path: auth is CLI-
            // managed login (`cursor-agent` owns the credential), and model
            // selection rides the session's advertised config options, so no
            // kind-specific branch is needed.
            return AcpProcessRunner(harnessKind: .cursor, engineId: id.rawValue, executable: executable, launcher: launcher)
        default:
            throw NativeEngineDriverFactoryError.noNativeDriver(engineId: id.rawValue)
        }
    }
}

extension NativeMacCompanionRuntime {
    /// Registers a bot on a matrix engine with its real native driver, on the runtime's own
    /// owned-process launcher.  Fails closed when the engine has no native driver or no launcher exists
    /// (off macOS).
    public func registerBot(
        _ profile: MacBotExecutionProfile,
        matrixEngine id: EngineMatrixID
    ) async throws {
        guard let launcher = ownedProcessLauncher else {
            throw NativeEngineDriverFactoryError.missingLauncher(engineId: id.rawValue)
        }
        let driver = try NativeEngineDriverFactory.makeDriver(for: id, launcher: launcher)
        let resolved = MacBotExecutionProfile(
            id: profile.id,
            threadId: profile.threadId,
            engineId: driver.engineId,
            modelId: profile.modelId ?? Self.fallbackModel(for: id)
        )
        try await registerBot(resolved, driver: driver)
    }

    /// The model a turn runs on when the bot saved none:  the matrix default
    /// for the engines whose CLI selection contract is verified, and none for
    /// Cursor (`BF-2709`).  Cursor Agent owns its own default, and its model
    /// list has not been verified against a live CLI, so a fabricated
    /// `composer-2.5` could fail every turn of a bot that never chose a
    /// model;  with no requested model the session keeps the CLI's own
    /// default, and a saved model still resolves through the advertised
    /// options fail-closed.
    private static func fallbackModel(for id: EngineMatrixID) -> String? {
        switch id {
        case .cursor: return nil
        default: return EngineMatrixRegistry.descriptor(for: id).defaultModel
        }
    }
}
