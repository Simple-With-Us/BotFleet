import Foundation

/// Errors emitted when registering interactive Mac bot execution profiles.
public enum MacExecutionContextError: LocalizedError, Equatable, Sendable {
    case invalidProfile(String)
    case externalExecutionContextActive

    public var errorDescription: String? {
        switch self {
        case .invalidProfile(let detail):
            return "Invalid Mac execution profile: \(detail)"
        case .externalExecutionContextActive:
            return "Cannot register interactive Mac bot profile while a custom NativeExecutionContextSource overrides MacExecutionContext."
        }
    }
}

/// Interactive Mac bot configuration resolved by `MacExecutionContext` (`BF-2689`).
public struct MacBotExecutionProfile: Codable, Equatable, Sendable {
    public let id: String
    public let threadId: String
    public let engineId: String
    public let modelId: String?

    public init(
        id: String,
        threadId: String,
        engineId: String,
        modelId: String? = nil
    ) {
        self.id = id
        self.threadId = threadId
        self.engineId = engineId
        self.modelId = modelId
    }
}

/// Production `NativeExecutionContextSource` for the interactive Mac app (`BF-2689`),
/// replacing `UnavailableMacExecutionContext`.
///
/// Fails closed with `.held(.credentialsUnavailable)` whenever no profile is registered
/// for the bot, credentials are unavailable or malformed, or no confined workspace resolves.
public actor MacExecutionContext: NativeExecutionContextSource {
    private let workspaceSource: any NativeEventWaitWorkspaceSource
    private let credentials: any NativeServiceCredentialSource
    private var profiles: [String: MacBotExecutionProfile] = [:]
    private var modelEdits: Set<String> = []
    private var generation: UInt64 = 0
    private var windowRegistrations: [String: UUID] = [:]
    private var stopped = false

    public init(
        workspaceSource: any NativeEventWaitWorkspaceSource,
        credentials: any NativeServiceCredentialSource = UnavailableNativeServiceCredentials()
    ) {
        self.workspaceSource = workspaceSource
        self.credentials = credentials
    }

    /// Registers or replaces the execution profile for a bot.
    public func register(_ profile: MacBotExecutionProfile) async throws {
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        guard !modelEdits.contains(profile.id) else { throw NativeDesktopBotManagementError.botBusy }
        guard Self.safeBotId(profile.id),
              !profile.threadId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !profile.engineId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MacExecutionContextError.invalidProfile("botId, threadId, and engineId must be valid.")
        }
        profiles[profile.id] = profile
        windowRegistrations[profile.id] = UUID()
        generation &+= 1
        if let cliCredentials = credentials as? DatabaseCliLoginCredentials {
            await cliCredentials.invalidateCache()
        }
    }

    /// Removes a bot's execution profile so future waits remain admission-held,
    /// and invalidates cached CLI credentials for deleted or rolled-back bots.
    public func unregister(botId: String) async {
        profiles.removeValue(forKey: botId)
        windowRegistrations.removeValue(forKey: botId)
        generation &+= 1
        await invalidateCredentialsCache()
    }

    /// Invalidates cached CLI credentials (for example right after persistence).
    public func invalidateCredentialsCache() async {
        windowRegistrations = profiles.mapValues { _ in UUID() }
        if let cliCredentials = credentials as? DatabaseCliLoginCredentials {
            await cliCredentials.invalidateCache()
        }
    }

    /// Returns the registered execution profile for `botId`, if present.
    public func registeredProfile(forBotId botId: String) -> MacBotExecutionProfile? {
        profiles[botId]
    }

    /// Only expose identities for the Room picker, without credentials or launch options.
    func registeredThreadIDs() -> [Data: Data] {
        guard !stopped else { return [:] }
        return Dictionary(uniqueKeysWithValues: profiles.values.map { (Data($0.id.utf8), Data($0.threadId.utf8)) })
    }

    /// Serialize a model write with other editors sharing this runtime.
    /// Existing turns finish with their original input.  Future turns use the
    /// new model only after the store accepts the entire patch.
    func changeModel(
        for botId: String, engineID: String, to model: String, persist: @Sendable () async throws -> Void
    ) async throws {
        guard !stopped, let previous = profiles[botId], previous.id.utf8.elementsEqual(botId.utf8),
              previous.engineId.utf8.elementsEqual(engineID.utf8) else {
            throw NativeDesktopBotManagementError.invalidModelSelection
        }
        guard modelEdits.insert(botId).inserted else { throw NativeDesktopBotManagementError.botBusy }
        defer { modelEdits.remove(botId) }
        try await persist()
        guard !stopped, profiles[botId] == previous else { throw NativeRuntimeServicesError.stopped }
        windowRegistrations[botId] = UUID()
        profiles[botId] = MacBotExecutionProfile(
            id: previous.id, threadId: previous.threadId, engineId: previous.engineId, modelId: model
        )
    }

    /// Terminally stops admission for this execution context.
    public func stop() {
        stopped = true
        generation &+= 1
    }

    public func resolve(wait: NativeEventWait) async throws -> NativeExecutionAdmission {
        guard let threadId = wait.threadId, let prompt = wait.prompt else {
            guard !stopped else { throw NativeRuntimeServicesError.stopped }
            return .held(.credentialsUnavailable)
        }
        return try await resolveTurn(botId: wait.botId, threadId: threadId, prompt: prompt)
    }

    /// Resolves a wait follow-up on the bot's registered thread.
    public func resolveTurn(botId: String, threadId: String, prompt: String) async throws -> NativeExecutionAdmission {
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        guard let profile = profiles[botId],
              profile.threadId == threadId,
              !prompt.isEmpty else {
            return .held(.credentialsUnavailable)
        }
        return try await prepareTurn(profile: profile, threadId: threadId, prompt: prompt)
    }

    /// Desktop chat has already loaded this thread from the native store.
    /// An owned secondary thread uses the bot's usual credentials and workspace.
    func resolveDesktopTurn(botId: String, thread: ThreadRecord, prompt: String) async throws -> NativeExecutionAdmission {
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        // A thread with no bot of its own is a room's, and the caller has
        // already checked that the bot is one of its members;  every other
        // thread belongs to exactly one bot.
        let threadIsTheRooms = thread.botId == nil
        guard let profile = profiles[botId],
              thread.botId == botId || threadIsTheRooms,
              !prompt.isEmpty else {
            return .held(.credentialsUnavailable)
        }
        let registration = windowRegistrations[botId]
        let admission = try await prepareTurn(profile: profile, threadId: thread.id, prompt: prompt)
        guard case .ready(var input) = admission, credentials is DatabaseCliLoginCredentials,
              profile.engineId == "codex", thread.botId?.utf8.elementsEqual(botId.utf8) == true,
              profile.threadId.utf8.elementsEqual(thread.id.utf8),
              let registration, windowRegistrations[botId] == registration else { return admission }
        input.macCodexRegistration = registration
        return .ready(input)
    }

    #if os(macOS)
    /// A room may narrow every member's ordinary workspace to the same existing
    /// directory.  It cannot grant access to a new folder on a bot's behalf.
    func validateRoomFolder(_ path: String, forBotId botId: String) async throws -> String {
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        guard let workspace = try await workspaceSource.workspaceRoot(forRegisteredBotId: botId) else {
            throw NativeDesktopRoomError.folderOutsideWorkspace
        }
        return try Self.roomFolder(path, inside: workspace)
    }

    private static func roomFolder(_ path: String, inside workspace: URL) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw NativeDesktopRoomError.folderOutsideWorkspace }
        let allowed = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard allowed != "/", folder == allowed || folder.hasPrefix(allowed + "/"),
              FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw NativeDesktopRoomError.folderOutsideWorkspace
        }
        return folder
    }

    /// The room service has resolved this speaker from the room's stored roster.
    /// Use a fresh provider session so room context never enters a private thread.
    func resolveRoomTurn(authority: NativeRoomLaunchAuthority, prompt: String, folder: String?) async throws -> TurnInput {
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        let botId = authority.responderBotId
        guard let profile = profiles[botId], profile.id.utf8.elementsEqual(botId.utf8) else {
            throw NativeDesktopChatError.botNotRegistered(botId: botId)
        }
        switch try await prepareTurn(profile: profile, threadId: authority.invocationId, prompt: prompt) {
        case .held(let reason): throw NativeDesktopChatError.held(reason)
        case .ready(let input):
            guard let folder else { return input }
            guard let root = input.workingDirectory else { throw NativeDesktopRoomError.folderOutsideWorkspace }
            let cwd = try Self.roomFolder(folder, inside: URL(fileURLWithPath: root))
            return TurnInput(threadId: input.threadId, botId: botId, prompt: prompt, modelId: input.modelId,
                             workingDirectory: cwd, environment: input.environment)
        }
    }
    #endif

    private func prepareTurn(
        profile: MacBotExecutionProfile,
        threadId: String,
        prompt: String
    ) async throws -> NativeExecutionAdmission {
        let revision = generation
        let result: NativeServiceCredentialResult
        do {
            result = try await credentials.credentials(forBotId: profile.id)
        } catch {
            if stopped { throw NativeRuntimeServicesError.stopped }
            return .held(.credentialsUnavailable)
        }
        if stopped { throw NativeRuntimeServicesError.stopped }
        guard revision == generation, profiles[profile.id] == profile else {
            return .held(.credentialsUnavailable)
        }
        guard case .available(let environment) = result else {
            return .held(.credentialsUnavailable)
        }
        guard environment.allSatisfy({ key, value in
            key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil && !value.contains("\0")
        }) else {
            return .held(.credentialsUnavailable)
        }
        let workspace: URL?
        do {
            workspace = try await workspaceSource.workspaceRoot(forRegisteredBotId: profile.id)
        } catch {
            if stopped { throw NativeRuntimeServicesError.stopped }
            return .held(.credentialsUnavailable)
        }
        if stopped { throw NativeRuntimeServicesError.stopped }
        guard revision == generation, profiles[profile.id] == profile, let workspace else {
            return .held(.credentialsUnavailable)
        }
        return .ready(
            TurnInput(
                threadId: threadId,
                botId: profile.id,
                prompt: prompt,
                modelId: profile.modelId,
                workingDirectory: workspace.path,
                environment: environment
            )
        )
    }

    private static func safeBotId(_ value: String) -> Bool {
        !value.isEmpty &&
            value.utf8.count <= 128 &&
            value.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }
}
