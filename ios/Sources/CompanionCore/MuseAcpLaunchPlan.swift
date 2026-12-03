import Foundation

/// Which Muse ACP surface a native turn launches.
public enum MuseAcpBackend: String, Equatable, Sendable {
    /// Muse Code's own experimental ACP v1 server (`muse acp`).
    case native
    /// The community `@bex-co/muse-code-acp` MSP-to-ACP adapter.
    case adapter
}

/// The Muse ACP surface this host runs.
public struct MuseAcpLaunchPlan: Equatable, Sendable {
    public let backend: MuseAcpBackend
    public let launch: EngineLaunchPlan

    public init(backend: MuseAcpBackend, launch: EngineLaunchPlan) {
        self.backend = backend
        self.launch = launch
    }
}

/// Chooses the Muse ACP surface a turn launches.
///
/// Muse Code 1.4.x ships its own experimental ACP v1 server (`muse acp`);
/// older builds expose MSP through `muse serve` and need the community
/// `@bex-co/muse-code-acp` adapter.  The two surfaces do not advertise the
/// same models:  the adapter advertises only the account's startup model,
/// while `muse acp` advertises the whole catalog, including the contributor
/// models the fleet's bots save.  A bot whose saved model the launched
/// surface cannot offer has its turn refused before the prompt is sent, so
/// the native client launches the surface that can offer it.
public enum MuseAcpLaunchResolver {
    /// The surface this host runs.
    ///
    /// Native comes first:  it is Muse's own surface, it advertises every
    /// model the account can serve, and it needs no npm package beside the
    /// CLI whose login the app already owns.  The adapter stays the fallback
    /// for Muse builds with no `acp` subcommand.
    public static func resolve(
        museExecutable: String?,
        adapterExecutable: String?,
        nativeSupported: Bool
    ) -> MuseAcpLaunchPlan? {
        if nativeSupported, let museExecutable {
            return MuseAcpLaunchPlan(
                backend: .native,
                launch: EngineLaunchPlan(
                    executable: museExecutable,
                    arguments: ["acp"],
                    environment: ["MUSE_EXPERIMENTAL_ACP": "on"],
                    // Muse's own surface opens in "allow all";  the adapter
                    // opens in "on request".  The native client has no
                    // approval surface of its own, so it puts the session on
                    // the posture the server runs Muse with rather than
                    // letting the surface's own default widen it.
                    sessionConfigOptions: ["mode": "onRequest"]
                )
            )
        }
        if let adapterExecutable {
            return MuseAcpLaunchPlan(
                backend: .adapter,
                launch: EngineLaunchPlan(executable: adapterExecutable, arguments: [])
            )
        }
        return nil
    }
}

/// Finds the Muse ACP surface on this host.
///
/// The probe asks the installed Muse Code whether it serves ACP itself
/// (`muse acp --help`), the same question the fleet's own launcher asks
/// before it picks a surface.  The answer is cached per Muse binary, so the
/// probe runs once per app run rather than once per turn.
public struct MuseAcpLaunchPlanResolver: EngineLaunchPlanResolving {
    private let isExecutable: @Sendable (String) -> Bool
    private let nativeSupport: @Sendable (String, [String: String]) async -> MuseAcpNativeSupport

    public init(
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        nativeSupport: @escaping @Sendable (String, [String: String]) async -> MuseAcpNativeSupport = { executable, environment in
            await MuseAcpNativeSupportProbe.probe(executable: executable, environment: environment)
        }
    ) {
        self.isExecutable = isExecutable
        self.nativeSupport = nativeSupport
    }

    public func launchPlan(engineId: String, environment: [String: String]) async -> EngineLaunchPlan? {
        guard engineId == EngineMatrixID.muse.rawValue else { return nil }
        let muse = MacCliSearchPath.resolve(
            executable: "muse",
            path: environment["PATH"],
            home: environment["HOME"],
            isExecutable: isExecutable
        )
        let adapter = MacCliSearchPath.resolve(
            executable: "muse-code-acp",
            path: environment["PATH"],
            home: environment["HOME"],
            isExecutable: isExecutable
        )
        let support = await nativeSupport(muse ?? "", environment)
        switch support {
        case .unknown:
            // The probe did not answer, so this turn runs the matrix row's
            // own executable and the next turn asks again.  A probe that ran
            // out of time says nothing about the Muse build.
            return nil
        case .supported:
            return MuseAcpLaunchResolver.resolve(
                museExecutable: muse,
                adapterExecutable: adapter,
                nativeSupported: true
            )?.launch
        case .unsupported:
            return MuseAcpLaunchResolver.resolve(
                museExecutable: muse,
                adapterExecutable: adapter,
                nativeSupported: false
            )?.launch
        }
    }
}

/// What the `muse acp --help` probe found.
public enum MuseAcpNativeSupport: Equatable, Sendable {
    /// The installed Muse Code serves ACP itself.
    case supported
    /// The installed Muse Code has no ACP subcommand.
    case unsupported
    /// The probe did not finish in time, so the answer is not known.
    case unknown

    /// The answer the probe's exit code carries.
    ///
    /// Zero is the build serving ACP itself, and a non-zero code that is
    /// not an execution failure is a build without the subcommand.  A
    /// process that could not be executed at all (126, 127) says nothing
    /// about the build, so it is "unknown" and asked again rather than a
    /// "no" that would hold for the life of the app.
    public static func support(forExitStatus status: Int32) -> MuseAcpNativeSupport {
        switch status {
        case 0: return .supported
        case 126, 127: return .unknown
        default: return .unsupported
        }
    }
}

/// Whether the installed Muse Code serves ACP itself.
///
/// Only macOS can ask:  the probe runs the Muse binary, and iOS has no
/// process launcher, so the iOS client keeps the adapter.
public enum MuseAcpNativeSupportProbe {
    public static func probe(executable: String, environment: [String: String]) async -> MuseAcpNativeSupport {
        #if os(macOS)
        return await MuseAcpNativeSupportCache.shared.answer(executable: executable, environment: environment)
        #else
        return .unsupported
        #endif
    }
}

#if os(macOS)
/// The cached answer of the `muse acp --help` probe.
///
/// Only a definitive answer is kept.  A probe that ran out of time says
/// nothing about the Muse build, so it is asked again on the next turn
/// instead of pinning the host to the adapter for the life of the app.
actor MuseAcpNativeSupportCache {
    static let shared = MuseAcpNativeSupportCache()

    private var answers: [String: MuseAcpNativeSupport] = [:]

    func answer(executable: String, environment: [String: String]) async -> MuseAcpNativeSupport {
        guard !executable.isEmpty else { return .unsupported }
        let key = executable + "|" + (environment["HOME"] ?? "")
        if let cached = answers[key] { return cached }
        let outcome = await Self.run(executable: executable, environment: environment)
        if outcome != .unknown { answers[key] = outcome }
        return outcome
    }

    /// `muse acp --help` answers on a build that serves ACP itself.
    ///
    /// The probe is bounded:  a Muse that hangs on the subcommand is killed
    /// rather than left running, and the answer it gave is "unknown" rather
    /// than "no", because a slow probe on a loaded machine says nothing
    /// about the build.
    ///
    /// The probe runs with the same path the engine launch resolves the Muse
    /// binary with:  an app opened from the Finder inherits a short `PATH`,
    /// and the Muse launcher needs what it needs to run.  A probe that could
    /// not execute at all says nothing about the build either, so it is
    /// "unknown" and asked again, never "no".
    private static func run(executable: String, environment: [String: String]) async -> MuseAcpNativeSupport {
        await withCheckedContinuation { (continuation: CheckedContinuation<MuseAcpNativeSupport, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["acp", "--help"]
            var childEnvironment = environment
            childEnvironment["PATH"] = MacCliSearchPath.augmented(
                path: environment["PATH"],
                home: environment["HOME"]
            )
            childEnvironment["MUSE_EXPERIMENTAL_ACP"] = "on"
            process.environment = childEnvironment
            process.standardInput = FileHandle.nullDevice
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            let settlement = MuseAcpProbeSettlement(continuation: continuation)
            process.terminationHandler = { _ in
                output.fileHandleForReading.readabilityHandler = nil
                _ = output.fileHandleForReading.readDataToEndOfFile()
                settlement.finish(status: process.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                settlement.finish(status: nil)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                settlement.markTimedOut()
                if process.isRunning { process.terminate() }
                settlement.finish(status: nil)
            }
        }
    }
}

/// Resumes the probe's continuation once, with the probe's answer.
private final class MuseAcpProbeSettlement: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<MuseAcpNativeSupport, Never>?
    private var timedOut = false

    init(continuation: CheckedContinuation<MuseAcpNativeSupport, Never>) {
        self.continuation = continuation
    }

    /// The probe ran out of time, so the answer is unknown however the
    /// process ends.
    func markTimedOut() {
        lock.lock()
        timedOut = true
        lock.unlock()
    }

    func finish(status: Int32?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        let wasTimedOut = timedOut
        lock.unlock()
        guard let pending else { return }
        if wasTimedOut {
            pending.resume(returning: .unknown)
            return
        }
        guard let status else {
            pending.resume(returning: .unknown)
            return
        }
        pending.resume(returning: MuseAcpNativeSupport.support(forExitStatus: status))
    }
}
#endif
