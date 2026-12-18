import Foundation

/// Identifies one question within a pairing. Swift String equality normalizes
/// Unicode, while the paired host addresses these identifiers by their bytes.
public struct PendingQuestionAnswer: Hashable, Sendable {
    public let pairingID: Data
    public let threadID: Data
    public let messageID: Data
    public let requestID: Data

    public init?(pairingID: String, threadID: String, message: Message) {
        guard !pairingID.isEmpty, ConversationImage.isRouteID(threadID),
              !message.id.isEmpty, !message.id.utf8.contains(0),
              message.role == .bot, message.kind == .options,
              let card = message.card, card.isPending, !card.isPermission,
              let requestID = card.requestId, !requestID.isEmpty else { return nil }
        self.pairingID = Data(pairingID.utf8)
        self.threadID = Data(threadID.utf8)
        self.messageID = Data(message.id.utf8)
        self.requestID = Data(requestID.utf8)
    }

    public func isPending(in messages: [Message]) -> Bool {
        let matches = messages.filter {
            $0.id.utf8.elementsEqual(messageID) || $0.card?.requestId?.utf8.elementsEqual(requestID) == true
        }
        guard matches.count == 1, let message = matches.first else { return false }
        return Self(
            pairingID: String(decoding: pairingID, as: UTF8.self),
            threadID: String(decoding: threadID, as: UTF8.self),
            message: message
        ) == self
    }

    public struct Draft: Sendable {
        public enum Phase: Equatable, Sendable {
            case editing, sending, unconfirmed, delivered, closed
        }

        public var text = ""
        public private(set) var phase: Phase = .editing

        public init() {}

        public var canSubmit: Bool { phase == .editing || phase == .unconfirmed }

        /// A later manual attempt must reread the exact request if a write may
        /// already have been delivered.
        public mutating func begin() -> Bool? {
            guard canSubmit else { return nil }
            let needsRefresh = phase == .unconfirmed
            phase = .sending
            return needsRefresh
        }

        public mutating func finish(_ phase: Phase) {
            guard self.phase == .sending, phase != .sending else { return }
            self.phase = phase
            if phase == .delivered { text = "" }
        }
    }
}
