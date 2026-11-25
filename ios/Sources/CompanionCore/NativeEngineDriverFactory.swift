import Foundation

/// Errors from building a native engine driver out of the 13-engine matrix (`BF-2689`).
public enum NativeEngineDriverFactoryError: LocalizedError, Equatable, Sendable {
    /// The engine has no native Swift driver yet (HTTPS API engines and ACP engines other than grok, mcode and muse).
    case noNativeDriver(engineId: String)
    /// The matrix row names no executable to launch.
    case missingExecutable(engineId: String)
    /// No platform process launcher is available (for example off macOS without an override).
    case processLauncherUnavailable(engineId: String)

    public var errorDescription: String? {
        switch self {
        case .noNativeDriver(let engineId):
            return "Engine '\(engineId)' has no native Swift driver yet."
        case .missingExecutable(let engineId):
            return "Engine '\(engineId)' names no executable."
        case .processLauncherUnavailable(let engineId):
            return "No process launcher is available on this platform for engine '\(engineId)'."
        }
    }
}

/// Builds the real native `EngineDriver` for a matrix row, so the Mac composition can register
/// drivers by engine id instead of hand-constructing each runner (`BF-2689` Slice 2).
public enum NativeEngineDriverFactory {
    /// Engines that have a native driver today.
    public static let supportedEngines: [EngineMatrixID] = [
        .antigravity, .claude, .codex, .grokAcp, .mcode, .muse,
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
        guard supports(id) else {
            throw NativeEngineDriverFactoryError.noNativeDriver(engineId: id.rawValue)
        }
        let descriptor = EngineMatrixRegistry.descriptor(for: id)
        guard let rawExecutable = executableOverride ?? descriptor.executable else {
            throw NativeEngineDriverFactoryError.missingExecutable(engineId: id.rawValue)
        }
        let executable = rawExecutable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !executable.isEmpty else {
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
            return AcpProcessRunner(harnessKind: .muse, engineId: id.rawValue, executable: executable, launcher: launcher)
        default:
            throw NativeEngineDriverFactoryError.noNativeDriver(engineId: id.rawValue)
        }
    }
}

extension NativeMacCompanionRuntime {
    /// Registers a bot on a matrix engine with its real native driver, on `launcherOverride` or the runtime's
    /// own owned-process launcher.  Preserves `profile.modelId` (`nil` lets each driver apply its verified
    /// session/default model selection instead of forcing a matrix placeholder id).  Fails closed with
    /// `.noNativeDriver` for unsupported engines and `.processLauncherUnavailable` when no launcher exists.
    public func registerBot(
        _ profile: MacBotExecutionProfile,
        matrixEngine id: EngineMatrixID,
        launcherOverride: (any EngineProcessLauncher)? = nil
    ) async throws {
        guard NativeEngineDriverFactory.supports(id) else {
            throw NativeEngineDriverFactoryError.noNativeDriver(engineId: id.rawValue)
        }
        guard let launcher = launcherOverride ?? ownedProcessLauncher else {
            throw NativeEngineDriverFactoryError.processLauncherUnavailable(engineId: id.rawValue)
        }
        let driver = try NativeEngineDriverFactory.makeDriver(for: id, launcher: launcher)
        let resolved = MacBotExecutionProfile(
            id: profile.id,
            threadId: profile.threadId,
            engineId: driver.engineId,
            modelId: profile.modelId
        )
        try await registerBot(resolved, driver: driver)
    }
}
