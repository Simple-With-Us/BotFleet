import Foundation

public enum LiveActivityAvatarPlacement: Equatable, Sendable {
    case selected
    case inactiveMac

    public static func resolve(origin: String, selected: String, mac: String?, server: String?) -> Self? {
        if same(origin, selected) { return .selected }
        guard let mac, let server, !same(mac, server), same(origin, mac), same(selected, server) else { return nil }
        return .inactiveMac
    }
}

/// Two stamps for the same authenticated saved profile: locally created
/// activities use its local stamp and pushed activities use its device ID.
public struct LiveActivityPairingAlias: Equatable, Sendable {
    private let localStamp: String
    private let remoteStamp: String

    public init?(savedConnectionID: String, authenticatedDeviceID: String) {
        guard ConversationImage.isRouteID(savedConnectionID), ConversationImage.isRouteID(authenticatedDeviceID)
              && savedConnectionID.utf8.count <= 250 && authenticatedDeviceID.utf8.count <= 256
        else { return nil }
        localStamp = LiveActivityApprovalTarget.localPairingID(savedConnectionID)
        remoteStamp = authenticatedDeviceID
    }

    public func matchesRemote(_ stamp: String?, activeLocalStamp: String) -> Bool {
        same(localStamp, activeLocalStamp) && stamp.map { same(remoteStamp, $0) } == true
    }

    public func connects(_ first: String, _ second: String, activeLocalStamp: String) -> Bool {
        (same(first, activeLocalStamp) && matchesRemote(second, activeLocalStamp: activeLocalStamp))
            || (same(second, activeLocalStamp) && matchesRemote(first, activeLocalStamp: activeLocalStamp))
    }
}

public struct LiveActivityApprovalCardIdentity: Sendable {
    private let botID: String
    private let threadID: String
    private let requestID: String
    private let messageID: String?
    private let isPermission: Bool

    public init(botID: String, threadID: String, requestID: String, messageID: String?, isPermission: Bool) {
        self.botID = botID
        self.threadID = threadID
        self.requestID = requestID
        self.messageID = messageID
        self.isPermission = isPermission
    }

    /// Old push payloads omit the row ID. Callers must verify the remote
    /// pairing before using the exact request ID to associate these cards.
    public func matches(_ other: Self, allowingMissingMessageID: Bool = false) -> Bool {
        guard same(botID, other.botID), same(threadID, other.threadID),
              !requestID.isEmpty, same(requestID, other.requestID), isPermission == other.isPermission else { return false }
        if allowingMissingMessageID, messageID == nil || other.messageID == nil { return true }
        return messageID.map { Data($0.utf8) } == other.messageID.map { Data($0.utf8) }
    }
}

public struct LiveActivityApprovalTarget: Sendable {
    public let pairingID: String
    public let botID: String
    public let threadID: String
    public let requestID: String
    public let messageID: String?
    public let choice: String
    public let isPermission: Bool
    public var isLocal: Bool { pairingID.hasPrefix("local:") }
    public var cardIdentity: LiveActivityApprovalCardIdentity {
        .init(botID: botID, threadID: threadID, requestID: requestID, messageID: messageID, isPermission: isPermission)
    }
    private let verdict: LiveActivityApprovalAnswer?

    public static func localPairingID(_ savedConnectionID: String) -> String {
        "local:" + savedConnectionID
    }

    public init?(pairingID: String, botID: String, threadID: String, requestID: String,
                 choice: String, isPermission: Bool, messageID: String? = nil) {
        self.init(
            pairingID: pairingID, botID: botID, threadID: threadID, requestID: requestID,
            choice: choice, isPermission: isPermission, messageID: messageID, verdict: nil
        )
    }

    init?(pairingID: String, botID: String, threadID: String, requestID: String, approve: Bool, messageID: String? = nil) {
        self.init(
            pairingID: pairingID, botID: botID, threadID: threadID, requestID: requestID,
            choice: approve ? "Approve" : "Deny", isPermission: true, messageID: messageID,
            verdict: approve ? .allow : .deny
        )
    }

    /// Only a notification with an explicit text capability can carry arbitrary
    /// text. Activity buttons remain restricted to the exact offered labels.
    public init?(question: NotificationTarget, reply: String) {
        guard question.acceptsTextReply, question.kind == "question",
              let request = question.requestId, let message = question.approvalMessageID,
              let pairing = question.approvalPairing,
              !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !reply.utf8.contains(0) else { return nil }
        let stamp: String
        switch pairing {
        case .local(let savedID): stamp = Self.localPairingID(savedID)
        case .remote(let deviceID):
            guard !deviceID.hasPrefix("local:") else { return nil }
            stamp = deviceID
        }
        self.init(
            pairingID: stamp, botID: question.botId, threadID: question.threadId, requestID: request,
            choice: reply, isPermission: false, messageID: message, verdict: .answer(reply)
        )
    }

    private init?(
        pairingID: String, botID: String, threadID: String, requestID: String, choice: String,
        isPermission: Bool, messageID: String?, verdict: LiveActivityApprovalAnswer?
    ) {
        guard !pairingID.isEmpty, pairingID != "local:", pairingID.utf8.count <= 256, !pairingID.utf8.contains(0),
              !requestID.isEmpty, requestID.utf8.count <= 512, !requestID.utf8.contains(0),
              same(requestID, requestID.trimmingCharacters(in: .whitespacesAndNewlines)),
              !choice.isEmpty, choice.utf8.count <= 4096,
              ConversationImage.isRouteID(botID), ConversationImage.isRouteID(threadID),
              messageID.map(ConversationImage.isRouteID) != false else { return nil }
        self.pairingID = pairingID
        self.botID = botID
        self.threadID = threadID
        self.requestID = requestID
        self.messageID = messageID
        self.choice = choice
        self.isPermission = isPermission
        self.verdict = verdict
    }

    public func matchesPairing(savedConnectionID: String, authenticatedDeviceID: String? = nil) -> Bool {
        if isLocal { return same(pairingID, Self.localPairingID(savedConnectionID)) }
        return authenticatedDeviceID.map { same(pairingID, $0) } == true
    }

    public static func backgroundPermissionAnswer(for choice: String) -> LiveActivityApprovalAnswer? {
        PermissionChoice(choice)?.answer
    }

    private enum PermissionChoice {
        case allowOnce, alwaysAllow, deny

        init?(_ choice: String) {
            // Keep the in-app refusal vocabulary, but never downgrade a
            // standing grant to an ordinary background approval.
            if choice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "always allow" {
                self = .alwaysAllow
                return
            }
            switch OptionCard.responseBehavior(for: choice, isPermission: true) {
            case "allow": self = .allowOnce
            case "deny": self = .deny
            default: return nil
            }
        }

        var answer: LiveActivityApprovalAnswer? {
            switch self {
            case .allowOnce: .allow
            case .alwaysAllow: nil
            case .deny: .deny
            }
        }
    }

    /// Artwork for a push-to-start card comes from the current roster of
    /// its authenticated device. Never take an asset path from the push.
    public func pushedAvatarBot(fleet: Fleet, messages: [Message]) -> Bot? {
        guard !isLocal, let card = currentCard(fleet: fleet, messages: messages),
              card.options.contains(where: { same($0, choice) }) else { return nil }
        let matches = fleet.bots.filter { same($0.id, botID) }
        return matches.count == 1 ? matches.first : nil
    }

    private func currentCard(fleet: Fleet, messages: [Message]) -> OptionCard? {
        let bots = fleet.bots.filter { bot in
            same(bot.threadId, threadID) || bot.tasks?.contains(where: { same($0.threadId, threadID) }) == true
        }
        let rooms = fleet.groups.filter { room in
            same(room.threadId, threadID) || room.tasks?.contains(where: { same($0.threadId, threadID) }) == true
        }
        guard bots.count + rooms.count == 1 else { return nil }
        let matches = messages.filter { row in
            row.card?.requestId.map { same($0, requestID) } == true
        }
        guard matches.count == 1, let message = matches.first, message.role == .bot, message.kind == .options,
              !message.id.isEmpty, messages.filter({ same($0.id, message.id) }).count == 1,
              messageID.map({ same($0, message.id) }) != false,
              let card = message.card, card.isPending, card.isPermission == isPermission else { return nil }

        if let bot = bots.first {
            guard same(bot.id, botID), message.from.map({ same($0.botId, botID) }) != false,
                  bot.tasks?.contains(where: { same($0.threadId, threadID) && $0.archivedAt != nil }) != true
            else { return nil }
            if !fleet.usesChronologicalTranscript {
                if same(bot.threadId, threadID) {
                    guard let leaf = bot.activeLeafId, !leaf.isEmpty,
                          Self.reaches(message: message.id, from: leaf, in: messages) else { return nil }
                } else {
                    guard bot.busy == true, bot.inflightThreadId.map({ same($0, threadID) }) == true else { return nil }
                }
            }
        } else if let room = rooms.first {
            guard room.memberIds.contains(where: { same($0, botID) }),
                  message.from.map({ same($0.botId, botID) }) == true,
                  room.tasks?.contains(where: { same($0.threadId, threadID) && $0.archivedAt != nil }) != true
            else { return nil }
        }

        return card
    }

    /// Validate against the paired host's current transcript and roster.
    public func answer(fleet: Fleet, messages: [Message]) -> LiveActivityApprovalAnswer? {
        guard let card = currentCard(fleet: fleet, messages: messages) else { return nil }
        if isPermission, (verdict ?? Self.backgroundPermissionAnswer(for: choice)) == .allow,
           NativeApprovalActivity.permissionPreview(card.subtitle).hasSuffix("…") {
            return nil
        }
        if let verdict {
            if case .answer(let reply) = verdict {
                guard messageID != nil, !card.isPermission, !fleet.usesChronologicalTranscript else { return nil }
                return .answer(reply)
            }
            // A notification's generic verdict needs one matching choice on the current card.
            // Recognize a standing grant without counting it as a one-time answer.
            let recognized = card.options.compactMap(PermissionChoice.init)
            guard recognized.count == card.options.count else { return nil }
            let offered = recognized.filter { $0.answer == verdict }
            return offered.count == 1 ? verdict : nil
        }
        // The widget sends the original button value.
        // A display alias cannot authorize an option that was not offered.
        let options = card.options.filter { same($0, choice) }
        guard options.count == 1, let original = options.first else { return nil }
        guard isPermission else { return .answer(original) }
        let recognized = card.options.compactMap(PermissionChoice.init)
        guard recognized.count == card.options.count, let selected = Self.backgroundPermissionAnswer(for: original),
              recognized.filter({ $0.answer == selected }).count == 1 else { return nil }
        return selected
    }

    fileprivate func key(pairedConnectionID: String) -> [Data] {
        [pairedConnectionID, botID, threadID, requestID].map { Data($0.utf8) }
    }

    private static func reaches(message: String, from leaf: String, in messages: [Message]) -> Bool {
        let byID = Dictionary(grouping: messages, by: { Data($0.id.utf8) })
        let target = Data(message.utf8)
        var current = Data(leaf.utf8)
        var visited = Set<Data>()
        while visited.insert(current).inserted, let rows = byID[current], rows.count == 1, let row = rows.first {
            if current == target { return true }
            guard let parent = row.parentId else { return false }
            current = Data(parent.utf8)
        }
        return false
    }
}

public enum LiveActivityApprovalAnswer: Equatable, Sendable {
    case allow, deny, answer(String)

    var behavior: String {
        switch self {
        case .allow: return "allow"
        case .deny: return "deny"
        case .answer: return "answer"
        }
    }

    var message: String? {
        if case .answer(let choice) = self { return choice }
        return nil
    }

    func confirmed(by receipt: LiveActivityApprovalReceipt) -> Bool {
        guard receipt.ok, receipt.alreadySettled != true else { return false }
        switch self {
        case .allow: return receipt.outcome == "allowed-once"
        case .deny: return receipt.outcome == "rejected"
        case .answer: return receipt.outcome == "answered"
        }
    }
}

struct LiveActivityApprovalReceipt: Decodable {
    let ok: Bool
    let outcome: String?
    let alreadySettled: Bool?
}

/// One active answer per card, independent of which button was tapped.
public struct LiveActivityApprovalAttempts {
    private var inFlight = Set<[Data]>()
    private struct Delivery {
        var request: [Data]
        var question: Data?
    }
    private var delivered: [Delivery] = []

    public init() {}

    public mutating func begin(_ target: LiveActivityApprovalTarget, pairedConnectionID: String) -> Bool {
        let key = target.key(pairedConnectionID: pairedConnectionID)
        // A provider can reuse a request ID after settlement. Only a distinct
        // authenticated question row permits reuse. Unanchored taps stay blocked.
        let question = target.isPermission ? nil : target.messageID.map { Data($0.utf8) }
        let duplicate = delivered.contains {
            $0.request == key && ($0.question == nil || question == nil || $0.question == question)
        }
        return !duplicate && inFlight.insert(key).inserted
    }

    public mutating func finish(_ target: LiveActivityApprovalTarget, pairedConnectionID: String, confirmed: Bool) {
        let key = target.key(pairedConnectionID: pairedConnectionID)
        guard inFlight.remove(key) != nil, confirmed else { return }
        let question = target.isPermission ? nil : target.messageID.map { Data($0.utf8) }
        delivered.append(Delivery(request: key, question: question))
        if delivered.count > 64 { delivered.removeFirst() }
    }
}

private func same(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.elementsEqual(rhs.utf8)
}
