/// A fleet search result is meaningful only on the pairing that returned it.
public struct SearchTranscript: Sendable {
    public enum Owner: Sendable {
        case bot(Bot)
        case room(Room)
    }

    public let hit: SearchHit
    private let pairingID: String

    public init(hit: SearchHit, pairingID: String) {
        self.hit = hit
        self.pairingID = pairingID
    }

    public func owner(in state: CompanionState, pairingID currentPairingID: String?) -> Owner? {
        guard currentPairingID?.utf8.elementsEqual(pairingID.utf8) == true,
              NativeCompanionServer.isValidIdentifier(hit.threadId),
              hit.threadId.utf8.count <= CompanionFieldLimits.searchThreadId,
              !hit.messageId.isEmpty, !hit.messageId.utf8.contains(0),
              hit.messageId.utf8.count <= CompanionFieldLimits.messageId else { return nil }
        let bots = state.bots.filter {
            $0.threadId.utf8.elementsEqual(hit.threadId.utf8)
                || $0.tasks?.contains { $0.threadId.utf8.elementsEqual(hit.threadId.utf8) } == true
        }
        let rooms = state.rooms.filter {
            $0.threadId.utf8.elementsEqual(hit.threadId.utf8)
                || $0.tasks?.contains { $0.threadId.utf8.elementsEqual(hit.threadId.utf8) } == true
        }
        if let id = hit.botId, hit.groupId == nil, bots.count == 1, rooms.isEmpty, let bot = bots.first,
           bot.id.utf8.elementsEqual(id.utf8) { return .bot(bot) }
        if let id = hit.groupId, hit.botId == nil, rooms.count == 1, bots.isEmpty, let room = rooms.first,
           room.id.utf8.elementsEqual(id.utf8) { return .room(room) }
        return nil
    }

    public func containsAnchor(in messages: [Message]) -> Bool {
        messages.contains { $0.id.utf8.elementsEqual(hit.messageId.utf8) }
    }

    /// The live transcript scrolls using Swift String equality.
    /// Byte-distinct IDs that compare equal need the byte-scoped preview.
    public func hasUnambiguousScrollAnchor(in messages: [Message]) -> Bool {
        let matches = messages.filter { $0.id == hit.messageId }
        return matches.count == 1 && containsAnchor(in: matches)
    }

    /// An existing transcript can scroll in place without moving a draft or
    /// merging an isolated search window into its pagination.
    public func canScrollInPlace(in state: CompanionState, owner: Owner) -> Bool {
        guard hit.onActivePath else { return false }
        switch owner {
        case .bot(let bot):
            guard bot.threadId.utf8.elementsEqual(hit.threadId.utf8),
                  state.viewingThreadId(forBotId: bot.id) == nil else { return false }
        case .room(let room):
            guard room.threadId.utf8.elementsEqual(hit.threadId.utf8) else { return false }
        }
        return hasUnambiguousScrollAnchor(in: state.transcript(forThread: hit.threadId))
            && hasUnambiguousScrollAnchor(in: state.visibleTranscript(forThread: hit.threadId))
    }
}
