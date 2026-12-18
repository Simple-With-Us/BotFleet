import Combine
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

    public enum Verification: Equatable, Sendable {
        case pending, closed, unverified
    }

    public func verification(in messages: [Message]) -> Verification {
        let matches = messages.filter {
            $0.id.utf8.elementsEqual(messageID) || $0.card?.requestId?.utf8.elementsEqual(requestID) == true
        }
        guard matches.count == 1, let message = matches.first,
              message.id.utf8.elementsEqual(messageID), message.role == .bot, message.kind == .options,
              let card = message.card, !card.isPermission,
              card.requestId?.utf8.elementsEqual(requestID) == true else { return .unverified }
        return card.isPending ? .pending : .closed
    }

    public func isPending(in messages: [Message]) -> Bool {
        verification(in: messages) == .pending
    }

    public func conflicts(with other: Self) -> Bool {
        pairingID == other.pairingID && threadID == other.threadID
            && requestID == other.requestID && messageID != other.messageID
    }

    public struct Draft: Sendable {
        public enum Phase: Equatable, Sendable {
            case editing, sending, unverified, unconfirmed, delivered, closed
        }

        public var text = ""
        public private(set) var phase: Phase = .editing

        public init() {}

        public var canSubmit: Bool { phase == .editing || phase == .unverified || phase == .unconfirmed }

        @discardableResult
        public mutating func begin() -> Bool {
            guard canSubmit else { return false }
            phase = .sending
            return true
        }

        public mutating func finish(_ phase: Phase) {
            guard self.phase == .sending, phase != .sending else { return }
            self.phase = phase
            if phase == .delivered { text = "" }
        }
    }
}

/// Observed by question cards, independently of the rest of the session.
@MainActor
public final class PendingQuestionDraftStore<Scope: Hashable>: ObservableObject {
    public struct Key: Hashable {
        public let scope: Scope
        public let question: PendingQuestionAnswer

        public init(scope: Scope, question: PendingQuestionAnswer) {
            self.scope = scope
            self.question = question
        }
    }

    @Published private var entries: [Key: PendingQuestionAnswer.Draft] = [:]

    public init() {}

    public func draft(for key: Key) -> PendingQuestionAnswer.Draft { entries[key] ?? .init() }

    public func hasConflict(for key: Key) -> Bool {
        entries.contains { existingKey, draft in
            existingKey.scope == key.scope
                && existingKey.question.conflicts(with: key.question)
                && (draft.phase == .sending
                    || (!draft.text.isEmpty && draft.phase != .delivered && draft.phase != .closed))
        }
    }

    public func setText(_ text: String, for key: Key) {
        guard !hasConflict(for: key), draft(for: key).canSubmit else { return }
        entries[key, default: .init()].text = text
    }

    public func begin(for key: Key) -> Bool {
        guard !hasConflict(for: key) else { return false }
        return entries[key, default: .init()].begin()
    }

    public func finish(_ phase: PendingQuestionAnswer.Draft.Phase, for key: Key) {
        entries[key]?.finish(phase)
    }

    public func removeAll() { entries.removeAll() }

    public func forget(pairingID: String) {
        entries = entries.filter { !$0.key.question.pairingID.elementsEqual(pairingID.utf8) }
    }
}
