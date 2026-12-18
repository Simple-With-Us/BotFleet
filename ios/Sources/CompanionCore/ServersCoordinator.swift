import Foundation
import Combine

public protocol ServersHostStore: Sendable {
    func hosts() async throws -> [HostRecord]
    func settings() async throws -> PlacementSettings
    func upsert(_ host: HostRecord) async throws
    func replaceRemoteOrigin(of expected: HostRecord, with replacement: HostRecord, placement: PlacementSettings) async throws
    func replaceUntestedAddress(of host: HostRecord, with origin: HostOrigin) async throws -> HostRecord
    func updateThisMacOrigin(_ origin: HostOrigin) async throws
    func remove(id: String, controllerID: String?, leasedHostIDs: Set<String>) async throws
    func save(_ selection: PlacementSelection) async throws
    func recordApplied(_ selection: PlacementSelection) async throws
}
extension HostStore: ServersHostStore {}

public extension ServersHostStore {
    func replaceRemoteOrigin(of expected: HostRecord, with replacement: HostRecord, placement: PlacementSettings) async throws {
        throw SavedHostError.invalidRecord
    }

    func replaceUntestedAddress(of host: HostRecord, with origin: HostOrigin) async throws -> HostRecord {
        throw SavedHostError.addressEditUnavailable
    }
}

/// Keychain may wait for the system; keep its synchronous calls off the UI actor.
private actor ServersCredentials {
    let store: any HostTokenStore
    init(_ store: any HostTokenStore) { self.store = store }
    func read(_ host: HostRecord) throws -> HostGateCredential? { try store.read(for: host) }
    func enroll(_ token: RedactedSecret, host: HostRecord) throws { try store.enrollIfAbsent(token, for: host) }
    func remove(_ host: HostRecord) throws { try store.remove(recordID: host.credentialAccount) }
}

/// Test is enrollment only; this object never activates a mode or a runtime connection.
@MainActor
public final class ServersCoordinator: ObservableObject {
    public typealias Handshake = @Sendable (HostRecord, HostGateCredential?) async throws -> VerifiedServer
    @Published public private(set) var hosts: [HostRecord] = [.thisMac]
    @Published public private(set) var statuses: [String: String] = [:]
    @Published private var hostContacts: HostContactHistory
    @Published public private(set) var testing: Set<String> = []
    @Published public private(set) var isBusy = false
    @Published public private(set) var isLoaded = false
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var placement = PlacementSettings()
    @Published public var connectedRecordID: String? = HostRecord.localID
    public var controllerID: String?
    public var leasedHostIDs: Set<String> = []

    private let store: any ServersHostStore
    private let credentials: ServersCredentials
    private let handshake: Handshake
    private let placementClient: PlacementModeClient
    private var repairingRecordID: String?
    private var generations: [String: UUID] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var loading: Task<[HostRecord], Error>?
    /// Freshest controller epoch observed from each verified controller identity.
    /// `confirmPlacementApplied` refuses acks older than this; a replayed ack
    /// from a prior epoch must not record applied state.
    private var controllerEpochs: [String: Int] = [:]

    public init(store: any ServersHostStore, tokens: any HostTokenStore = KeychainHostTokenStore(),
                handshake: @escaping Handshake = { try await ServerHandshake().test(host: $0, credential: $1) },
                placementClient: PlacementModeClient = PlacementModeClient(),
                hostContacts: HostContactHistory = HostContactHistory()) {
        self.store = store; self.credentials = ServersCredentials(tokens); self.handshake = handshake
        self.placementClient = placementClient
        self.hostContacts = hostContacts
    }

    public func load() async {
        guard !isLoaded else { return }
        isBusy = true
        if loading == nil { loading = Task { try await store.hosts() } }
        guard let loading else { return }
        do {
            let loadedHosts = try await loading.value
            let loadedSettings = try await store.settings()
            guard !isLoaded else { return }
            hostContacts = hostContacts.retaining(
                Set(loadedHosts.filter { !$0.isLocal && $0.hostId != nil }.map(\.credentialAccount))
            )
            hosts = loadedHosts; placement = loadedSettings; isLoaded = true; errorMessage = nil
        } catch { errorMessage = SavedHostError.unreadableStore.localizedDescription }
        self.loading = nil; isBusy = false
    }

    /// The servers other than this Mac that are enrolled, once the saved
    /// list has been read. Nil until then: a list that was not read does not
    /// say that no server is enrolled, and what keeps or drops things per
    /// server must not read it as empty.
    public var enrolledServerIDs: Set<String>? {
        guard isLoaded else { return nil }
        return Set(hosts.filter { !$0.isLocal }.map(\.id))
    }

    @discardableResult
    public func add(name: String, origin: String) async -> Bool {
        guard canMutate else { return false }
        isBusy = true; defer { isBusy = false }
        do {
            let host = HostRecord(name: name.trimmingCharacters(in: .whitespacesAndNewlines), origin: try HostOrigin(origin))
            try await store.upsert(host)
            hosts.append(host); errorMessage = nil
            return true
        } catch { errorMessage = safeMessage(error); return false }
    }

    @discardableResult
    public func rename(_ host: HostRecord, name: String) async -> Bool {
        guard canMutate, !host.isLocal, hosts.contains(host) else { return false }
        invalidate(host.id)
        isBusy = true; defer { isBusy = false }
        do {
            var updated = host; updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            try await store.upsert(updated)
            replace(updated); errorMessage = nil; return true
        } catch { errorMessage = safeMessage(error); return false }
    }

    public func canEditAddress(for host: HostRecord) -> Bool {
        canMutate && isUntestedAddressEditable(host)
    }

    public func addressEditingReason(_ host: HostRecord) -> String? {
        guard !host.isLocal, hosts.contains(host), !testing.contains(host.id) else {
            return SavedHostError.addressEditUnavailable.localizedDescription
        }
        if connectedRecordID == host.id { return SavedHostError.activeServerAddress.localizedDescription }
        if let reason = removalReason(host) { return reason }
        if host.hostId == nil, !isUntestedAddressEditable(host) {
            return SavedHostError.addressEditUnavailable.localizedDescription
        }
        return nil
    }

    /// An enrolled server may move only after a fresh credential confirms
    /// the same pinned identity at the explicitly entered origin.
    @discardableResult
    public func repairAddress(_ host: HostRecord, origin: String, token: RedactedSecret? = nil) async -> Bool {
        guard canMutate else { return false }
        if let reason = addressEditingReason(host) { errorMessage = reason; return false }
        guard let pinned = host.hostId else {
            return await updateUntestedAddress(host, origin: origin)
        }
        repairingRecordID = host.id
        isBusy = true
        defer {
            repairingRecordID = nil
            isBusy = false
        }
        do {
            let origin = try HostOrigin(origin)
            if origin == host.origin { errorMessage = nil; return true }
            guard let token else {
                errorMessage = "Enter a fresh server gate token to verify this address."
                return false
            }
            guard try await store.hosts().contains(host) else { throw SavedHostError.invalidRecord }
            let originalPlacement = try await store.settings()
            try Task.checkCancellation()
            guard addressEditingReason(host) == nil else { throw SavedHostError.activeServerAddress }
            var replacement = host
            replacement.origin = origin
            replacement.credentialID = UUID().uuidString
            let credential = try HostGateCredential(origin: origin, token: token)
            let verified = try await handshake(replacement, credential)
            let reachedAt = Date()
            try Task.checkCancellation()
            guard verified.hostId == pinned else { throw SavedHostError.differentHost }
            guard addressEditingReason(host) == nil else { throw SavedHostError.activeServerAddress }
            try await credentials.enroll(token, host: replacement)
            do {
                try Task.checkCancellation()
                guard addressEditingReason(host) == nil else { throw SavedHostError.activeServerAddress }
                try await store.replaceRemoteOrigin(of: host, with: replacement, placement: originalPlacement)
            } catch {
                do { try await credentials.remove(replacement) }
                catch {
                    errorMessage = "The previous address is still saved.\u{00A0} The unused credential for the new address could not be cleared."
                    return false
                }
                throw error
            }
            #if canImport(Network)
            await ServerBridgePairingBackend.retireReplacedAddress(host)
            #endif
            invalidate(host.id)
            replace(replacement)
            hostContacts = hostContacts.forgetting(host.credentialAccount)
            recordAuthenticatedResponse(replacement, at: reachedAt)
            controllerEpochs[verified.controllerId] = max(controllerEpochs[verified.controllerId] ?? 0, verified.epoch)
            statuses[host.id] = ServerTestPresentation.reached(verified, name: host.name)
            do {
                try await credentials.remove(host)
                errorMessage = nil
            } catch {
                errorMessage = "The new address is saved.\u{00A0} The previous credential could not be cleared."
            }
            return true
        } catch {
            errorMessage = (error as? SavedHostError)?.localizedDescription
                ?? "The new address could not be verified and saved."
            return false
        }
    }

    @discardableResult
    public func updateUntestedAddress(_ host: HostRecord, origin: String) async -> Bool {
        guard canEditAddress(for: host) else {
            errorMessage = SavedHostError.addressEditUnavailable.localizedDescription
            return false
        }
        isBusy = true; defer { isBusy = false }
        do {
            let origin = try HostOrigin(origin)
            // An unpinned record can already hold a Control-imported credential.
            guard try await credentials.read(host) == nil else { throw SavedHostError.credentialExists }
            guard isUntestedAddressEditable(host) else { throw SavedHostError.addressEditUnavailable }
            let replacement = try await store.replaceUntestedAddress(of: host, with: origin)
            if let index = hosts.firstIndex(of: host) { hosts[index] = replacement }
            if replacement.id != host.id { invalidate(host.id) }
            errorMessage = nil
            return true
        } catch {
            errorMessage = (error as? SavedHostError)?.localizedDescription
                ?? "Could not save the Desktop Server URL.\u{00A0} Try again."
            return false
        }
    }

    private func isUntestedAddressEditable(_ host: HostRecord) -> Bool {
        !host.isLocal && host.hostId == nil && hosts.contains(host) && !testing.contains(host.id)
            && removalReason(host) == nil && placement.saved.serverID != host.id && placement.applied.serverID != host.id
    }

    @discardableResult
    public func updateThisMac(origin: String) async -> HostRecord? {
        guard canMutate else { return nil }
        invalidate(HostRecord.localID)
        isBusy = true; defer { isBusy = false }
        do {
            let origin = try HostOrigin(origin)
            try await store.updateThisMacOrigin(origin)
            let records = try await store.hosts()
            hosts = records; errorMessage = nil
            return records.first(where: \.isLocal)
        } catch { errorMessage = safeMessage(error); return nil }
    }

    /// Saves a placement selection without applying it.  Applied state is
    /// recorded only by `confirmPlacementApplied` after the controller answers.
    @discardableResult
    public func savePlacement(_ selection: PlacementSelection) async -> Bool {
        guard canMutate else { return false }
        isBusy = true; defer { isBusy = false }
        do {
            try await store.save(selection)
            placement = try await store.settings(); errorMessage = nil
            return true
        } catch { errorMessage = safeMessage(error); return false }
    }

    /// Records applied state only for the saved selection and only with the
    /// controller's acknowledgement naming that selection's expected
    /// controller: the saved server's pinned identity in Server First, this
    /// Mac's pinned identity otherwise.  Expected identities resolve from the
    /// store — the same source as the saved selection — never from in-memory
    /// hosts, which can lag a repin.  An ack older than the freshest epoch
    /// observed from that controller is a replay and is refused.  Anything
    /// else leaves applied alone.
    @discardableResult
    public func confirmPlacementApplied(_ selection: PlacementSelection, acknowledgedBy ack: ControllerAcknowledgement) async -> Bool {
        guard canMutate else { return false }
        isBusy = true; defer { isBusy = false }
        do {
            let current = try await store.settings()
            guard selection == current.saved else { throw SavedHostError.placementNotSaved }
            guard HostRecord.validHostId(ack.controllerId), ack.epoch >= 0 else { throw SavedHostError.placementUnacknowledged }
            let storedHosts = try await store.hosts()
            let expected: String?
            if selection.mode == .serverFirst {
                expected = storedHosts.first(where: { !$0.isLocal && $0.id == selection.serverID })?.hostId
            } else {
                expected = storedHosts.first(where: \.isLocal)?.hostId
            }
            guard let expected, ack.controllerId == expected else { throw SavedHostError.placementUnacknowledged }
            if let observed = controllerEpochs[ack.controllerId], ack.epoch < observed {
                throw SavedHostError.placementUnacknowledged
            }
            try await store.recordApplied(selection)
            placement = try await store.settings(); errorMessage = nil
            return true
        } catch { errorMessage = safeMessage(error); return false }
    }

    /// Puts the saved selection once, using the controller pair the caller
    /// already holds.  A 409 is retried once with only the pair that refusal
    /// returned.  Applied state is recorded only when the reply says the
    /// controller holds the record.  A second 409, a false acknowledgement, or
    /// a 400, 403, or 503 leaves applied state unchanged.  This does not start
    /// a worker or open a runtime connection.
    /// Validates a captured remote record before the window changes its route.
    public func isCurrentRemoteConnection(_ host: HostRecord) -> Bool {
        guard !host.isLocal, repairingRecordID != host.id else { return false }
        return hosts.contains {
            $0.id == host.id && $0.origin == host.origin && $0.hostId == host.hostId
                && $0.credentialID == host.credentialID
        }
    }

    public func lastReached(_ host: HostRecord) -> Date? {
        guard host.hostId != nil, isCurrentRemoteConnection(host) else { return nil }
        return hostContacts.lastReached(host.credentialAccount)
    }

    public func recordHostContact(_ host: HostRecord, minimumInterval: TimeInterval = 0) {
        guard host.hostId != nil, isCurrentRemoteConnection(host) else { return }
        recordAuthenticatedResponse(host, at: Date(), minimumInterval: minimumInterval)
    }

    private func recordAuthenticatedResponse(_ host: HostRecord, at date: Date, minimumInterval: TimeInterval = 0) {
        if let updated = hostContacts.recordingResponse(from: host.credentialAccount, at: date,
                                                        minimumInterval: minimumInterval) {
            hostContacts = updated
        }
    }

    /// Resolves an open or retry action against the latest verified record.
    public func remoteChatConnection(id: String) -> HostRecord? {
        guard connectedRecordID != id,
              let host = hosts.first(where: { $0.id == id }), host.hostId != nil,
              isCurrentRemoteConnection(host) else { return nil }
        return host
    }

    /// The gate credential enrolled for one host, for a client that talks to
    /// that host on its own origin. It is bound to that origin by
    /// `HostGateCredential` and is handed out for no other. A host this
    /// coordinator does not hold has none.
    public func credential(for host: HostRecord) async -> HostGateCredential? {
        guard !Task.isCancelled, isCurrentRemoteConnection(host) else { return nil }
        let credential = try? await credentials.read(host)
        guard !Task.isCancelled, isCurrentRemoteConnection(host) else { return nil }
        return credential
    }

    @discardableResult
    public func applySavedPlacement(on host: HostRecord, credential: HostGateCredential?, controller: ControllerAcknowledgement) async -> Bool {
        guard canMutate else { return false }
        isBusy = true
        do {
            let selection = try await store.settings().saved
            let serverId = try await placedServerId(selection)
            let body = try await submitPlacement(on: host, credential: credential, selection: selection, serverId: serverId, controller: controller)
            guard body.acknowledged else { throw SavedHostError.placementUnacknowledged }
            guard HostRecord.validHostId(body.controllerId), body.epoch >= 0 else { throw SavedHostError.invalidResponse }
            isBusy = false
            return await confirmPlacementApplied(selection, acknowledgedBy: ControllerAcknowledgement(controllerId: body.controllerId, epoch: body.epoch))
        } catch {
            isBusy = false
            errorMessage = safeMessage(error)
            return false
        }
    }

    /// The wire `serverId` is the pinned host id, never the saved-record id.
    /// This Mac Only names no server.  A server mode with no pin is not sent.
    private func placedServerId(_ selection: PlacementSelection) async throws -> String? {
        if selection.mode == .localOnly {
            guard selection.serverID == nil else { throw SavedHostError.invalidRecord }
            return nil
        }
        guard let recordID = selection.serverID else { throw SavedHostError.placementUnacknowledged }
        let known = try await store.hosts()
        guard let serverId = known.first(where: { !$0.isLocal && $0.id == recordID })?.hostId,
              HostRecord.validHostId(serverId) else { throw SavedHostError.placementUnacknowledged }
        return serverId
    }

    private func submitPlacement(on host: HostRecord, credential: HostGateCredential?, selection: PlacementSelection, serverId: String?, controller: ControllerAcknowledgement) async throws -> PlacementModeAcknowledgement {
        guard HostRecord.validHostId(controller.controllerId), controller.epoch >= 0 else { throw SavedHostError.placementUnacknowledged }
        let first = PlacementModeSubmission(mode: selection.mode, controllerId: controller.controllerId, epoch: controller.epoch, serverId: serverId, allowOverflowToThisMac: selection.allowOverflowToThisMac)
        do {
            return try await placementClient.write(first, host: host, credential: credential)
        } catch let error as PlacementModeTransportError {
            guard case .staleFence(let controllerId, let epoch) = error else { throw error }
            let retry = PlacementModeSubmission(mode: selection.mode, controllerId: controllerId, epoch: epoch, serverId: serverId, allowOverflowToThisMac: selection.allowOverflowToThisMac)
            return try await placementClient.write(retry, host: host, credential: credential)
        }
    }

    public func removalReason(_ host: HostRecord) -> String? {
        if host.isLocal { return SavedHostError.localAnchor.localizedDescription }
        if connectedRecordID == host.id { return "Disconnect from this server before removing it." }
        if controllerID == host.id || (host.hostId != nil && controllerID == host.hostId) { return "\(host.name) is the controller." }
        if leasedHostIDs.contains(host.id) || host.hostId.map(leasedHostIDs.contains) == true { return "Jobs on \(host.name) are still leased.\u{00A0} Finish them, stop them, or mark them lost first." }
        return nil
    }

    @discardableResult
    public func remove(_ host: HostRecord) async -> Bool {
        guard canMutate, hosts.contains(host) else { return false }
        if let reason = removalReason(host) { errorMessage = reason; return false }
        invalidate(host.id)
        isBusy = true; defer { isBusy = false }
        do {
            // Read first: an unreadable store or active selection must not delete a token.
            let settings = try await store.settings()
            guard settings.saved.serverID != host.id, settings.applied.serverID != host.id else { throw SavedHostError.hostInUse }
            guard try await store.hosts().contains(host) else { throw SavedHostError.invalidRecord }
            try await credentials.remove(host)
            hostContacts = hostContacts.forgetting(host.credentialAccount)
            do { try await store.remove(id: host.id, controllerID: controllerID, leasedHostIDs: leasedHostIDs) }
            catch {
                errorMessage = "The token was deleted, but the saved server remains.\u{00A0} Try Remove again."
                return false
            }
            hosts.removeAll { $0.id == host.id }; statuses[host.id] = nil; errorMessage = nil
            return true
        } catch { errorMessage = safeMessage(error); return false }
    }

    public func cancelTest(_ id: String) { guard !isBusy else { return }; invalidate(id) }

    public func test(_ host: HostRecord, token: RedactedSecret? = nil) {
        guard canMutate, hosts.contains(host) else { return }
        invalidate(host.id)
        let generation = UUID(); generations[host.id] = generation
        testing.insert(host.id); statuses[host.id] = "Testing…"
        tasks[host.id] = Task { [weak self] in
            guard let self else { return }
            await self.performTest(host, token: token, generation: generation)
        }
    }

    private var canMutate: Bool { isLoaded && !isBusy }
    private func invalidate(_ id: String) {
        generations[id] = UUID(); tasks.removeValue(forKey: id)?.cancel(); testing.remove(id); statuses[id] = nil
    }
    private func current(_ host: HostRecord, _ generation: UUID) -> Bool {
        !Task.isCancelled && generations[host.id] == generation && hosts.contains(host)
    }
    private func replace(_ host: HostRecord) { if let index = hosts.firstIndex(where: { $0.id == host.id }) { hosts[index] = host } }

    private func performTest(_ host: HostRecord, token: RedactedSecret?, generation: UUID) async {
        defer {
            if generations[host.id] == generation { testing.remove(host.id); tasks[host.id] = nil }
        }
        do {
            let credential: HostGateCredential?
            if host.isLocal { credential = nil }
            else if let token { credential = try HostGateCredential(origin: host.origin, token: token) }
            else if host.hostId == nil {
                statuses[host.id] = "Enter a fresh server token to verify and enroll this server."
                return
            } else { credential = try await credentials.read(host) }
            guard current(host, generation) else { return }
            guard host.isLocal || credential != nil else {
                statuses[host.id] = "Enter a server token to test this server."; return
            }
            let verified = try await handshake(host, credential)
            let reachedAt = Date()
            guard current(host, generation) else { return }
            controllerEpochs[verified.controllerId] = max(controllerEpochs[verified.controllerId] ?? 0, verified.epoch)
            guard !isBusy else {
                statuses[host.id] = "Settings changed during this test.\u{00A0} Test the server again."
                return
            }
            isBusy = true
            defer { isBusy = false }
            var pinned = host; pinned.hostId = verified.hostId
            guard host.hostId == nil || host.hostId == verified.hostId else { throw SavedHostError.differentHost }
            var enrolled = false
            if !host.isLocal, let token {
                // Atomic insert: never overwrite a credential that cannot be restored.
                try await credentials.enroll(token, host: pinned); enrolled = true
            }
            do {
                if host.hostId == nil { try await store.upsert(pinned) }
            } catch {
                if enrolled {
                    do { try await credentials.remove(pinned) }
                    catch {
                        statuses[host.id] = "Verification was not saved and its token could not be cleared.\u{00A0} Remove this server before enrolling it again."
                        return
                    }
                }
                throw error
            }
            replace(pinned)
            if credential != nil, !Task.isCancelled, generations[host.id] == generation {
                recordAuthenticatedResponse(pinned, at: reachedAt)
            }
            statuses[host.id] = ServerTestPresentation.reached(verified, name: host.name)
            errorMessage = nil
        } catch {
            guard current(host, generation) else { return }
            statuses[host.id] = safeMessage(error)
        }
    }

    private func safeMessage(_ error: Error) -> String {
        if let known = error as? SavedHostError {
            if known == .missingPlacementRoutes { return "Update the server: required placement routes are unavailable." }
            return known.localizedDescription
        }
        if let transport = error as? PlacementModeTransportError { return transport.localizedDescription }
        return "Could not reach this server.\u{00A0} Check its address and try again."
    }
}

public extension HostRecord {
    /// One exact route, with no advertised hosts or endpoint fallback.
    func companionConnection() throws -> Connection {
        try validate()
        let kind: CompanionEndpointKind = origin.url.scheme == "https" ? .hosted : .lan
        guard let endpoint = CompanionEndpoint(url: origin.url.absoluteString, kind: kind, priority: 0) else { throw SavedHostError.invalidOrigin }
        return Connection(id: id, name: name, host: endpoint.host, port: endpoint.port,
                          activeEndpoint: endpoint, endpoints: [endpoint], allowedRouteKinds: [kind],
                          allowedLocalRouteURLs: kind == .lan ? [endpoint.url] : [])
    }
}
