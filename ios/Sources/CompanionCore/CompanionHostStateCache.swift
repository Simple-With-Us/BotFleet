/// Keeps the inactive pairing's settled history separate from the active one.
/// The phone can follow its Mac pairing or that Mac's paired server.
public struct CompanionHostStateCache: Sendable {
    private var parked: (pairingID: String, state: CompanionState)?

    public init() {}

    public mutating func activate(
        pairingID: String, parking current: CompanionState, for previousPairingID: String?
    ) -> CompanionState {
        guard pairingID != previousPairingID else { return current }
        let next = parked?.pairingID == pairingID ? parked?.state : nil
        parked = previousPairingID.map { previousPairingID in
            var settled = current
            // After time away, hydrate first. A replay that starts mid-reply
            // cannot rebuild partial output that belonged to the old stream.
            settled.cursor = nil
            settled.streaming.removeAll()
            settled.reasoning.removeAll()
            settled.reasoningWindows.removeAll()
            settled.screens.removeAll()
            settled.loadingThread.removeAll()
            return (previousPairingID, settled)
        }
        return next ?? CompanionState()
    }

    public mutating func forget(pairingID: String) {
        if parked?.pairingID == pairingID { parked = nil }
    }

    public mutating func updateParkedState(pairingID: String, _ update: (inout CompanionState) -> Void) {
        guard var stored = parked, stored.pairingID == pairingID else { return }
        update(&stored.state)
        parked = stored
    }
}
