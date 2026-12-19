import CryptoKit
import Foundation

/// A plain-text quote belongs to one exact active hosted conversation.
/// Route generation is checked by the Mac and iPhone sessions at submission.
public struct HostedMessageReply: Identifiable, Hashable, Sendable {
    struct RoomAudience: Hashable, Sendable {
        let id: String
        let memberIDs: [String]
        let responder: GroupResponder
        let createdAt: Double

        init?(_ room: Room) {
            guard !room.isBotToBot, room.supportsScopedRoomReplies == true, room.createdAt.isFinite,
                  ScopedConversationActions.isID(room.id), ScopedConversationActions.isID(room.threadId),
                  (1...256).contains(room.memberIds.count), room.memberIds.allSatisfy(ScopedConversationActions.isID),
                  Set(room.memberIds).count == room.memberIds.count else { return nil }
            switch room.defaultResponder.kind {
            case "member":
                guard let id = room.defaultResponder.botId, ScopedConversationActions.isID(id),
                      room.memberIds.contains(id) else { return nil }
            case "everyone", "mentions": guard room.defaultResponder.botId == nil else { return nil }
            default: return nil
            }
            id = room.id
            memberIDs = room.memberIds
            responder = room.defaultResponder
            createdAt = room.createdAt
        }

        func matches(_ room: Room, threadID: String, state: CompanionState) -> Bool {
            let owners = state.rooms.filter {
                $0.id == id || $0.threadId == threadID || $0.tasks?.contains(where: { $0.threadId == threadID }) == true
            }
            guard state.conversationBranchesSupported, owners.count == 1, let live = owners.first,
                  state.bot(forThread: threadID) == nil,
                  room.threadId.utf8.elementsEqual(threadID.utf8), live.threadId.utf8.elementsEqual(threadID.utf8),
                  RoomAudience(room) == self, RoomAudience(live) == self else { return false }
            return true
        }
    }

    let audience: RoomAudience?
    public var roomID: String? { audience?.id }
    var sourceSHA256: String { SHA256.hash(data: sourceBytes).map { String(format: "%02x", $0) }.joined() }
    public let botID: String
    public let threadID: String
    public let sourceID: String
    public let leafID: String
    public var id: String { [roomID.map { "room:" + $0 } ?? botID, threadID, sourceID, leafID].joined(separator: ":") }
    private let sourceBytes: Data
    private let timestamp: Double
    private let role: Message.Role

    public init?(bot: Bot, message: Message, state: CompanionState) {
        guard let target = Index(bot: bot, state: state).target(for: message) else { return nil }
        self = target
    }

    private init(botID: String, threadID: String, leafID: String, row: Message, text: String, audience: RoomAudience?) {
        self.audience = audience
        self.botID = botID
        self.threadID = threadID
        self.leafID = leafID
        sourceID = row.id
        sourceBytes = Data(text.utf8)
        timestamp = row.at
        role = row.role
    }

    /// Build the excerpt when the sheet opens, outside the transcript row loop.
    public var preview: String {
        let text = String(decoding: sourceBytes, as: UTF8.self)
        // Text(verbatim:) displays plain text, so never interpret links or
        // strip markup after the final redaction. Redact before truncating.
        let redacted = Redact.redactSecretsInText(text)
        let plain = redacted.replacingOccurrences(of: #"\*\*|__|~~|\x60"#, with: "", options: .regularExpression)
        let flattened = plain.unicodeScalars.split { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar.properties.generalCategory == .control
                || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }.map(String.init).joined(separator: " ")
        let cleaned = Redact.redactSecretsInText(flattened)
        var prefix = ""
        for character in cleaned.prefix(120) {
            guard prefix.utf8.count + character.utf8.count <= 480 else { break }
            prefix.append(character)
        }
        return prefix.isEmpty ? "Message" : prefix + (prefix.utf8.count < cleaned.utf8.count ? "…" : "")
    }

    public func isCurrent(room: Room, state: CompanionState) -> Bool {
        let index = Index(room: room, state: state)
        guard let source = index.visible[sourceID] else { return false }
        return index.target(for: source) == self
    }

    public func requireSendable(room: Room, state: CompanionState, canWrite: Bool) throws {
        if state.roomTaskChangesBlocked(room) || room.roomEditsBlocked == true {
            throw APIError.status(code: 429, message: nil)
        }
        guard canWrite, isCurrent(room: room, state: state) else {
            throw APIError.status(code: 409, message: nil)
        }
    }

    public func isCurrent(bot: Bot, state: CompanionState) -> Bool {
        let index = Index(bot: bot, state: state)
        guard let source = index.visible[sourceID] else { return false }
        return index.target(for: source) == self
    }

    /// Called only after checking the host, task and any persisted receipt.
    /// A busy thread can settle without changing its leaf. Every manual retry
    /// runs the selection checks again before issuing a request.
    public func requireSendable(bot: Bot, state: CompanionState, canWrite: Bool) throws {
        guard state.isConversationActionIdle(for: bot) else {
            throw APIError.status(code: 429, message: nil)
        }
        guard canWrite, isCurrent(bot: bot, state: state) else {
            throw APIError.status(code: 409, message: nil)
        }
    }

    static func needsNewSelection(after code: Int) -> Bool {
        (400...499).contains(code) && ![408, 425, 429].contains(code)
    }

    /// A persisted reply can confirm a lost receipt after the active leaf advances.
    /// The caller must first verify that the original host still owns this state.
    public func wasAccepted(bot: Bot, state: CompanionState, requestID: String, text: String) -> Bool {
        guard audience == nil, UUID(uuidString: requestID) != nil, state.conversationBranchesSupported,
              bot.id.utf8.elementsEqual(botID.utf8), bot.threadId.utf8.elementsEqual(threadID.utf8),
              let thread = state.messages.index(forKey: threadID),
              state.messages[thread].key.utf8.elementsEqual(threadID.utf8) else { return false }
        let owners = state.bots.filter { $0.id == botID || $0.threadId == threadID }
        guard owners.count == 1, let owner = owners.first,
              owner.id.utf8.elementsEqual(botID.utf8), owner.threadId.utf8.elementsEqual(threadID.utf8)
        else { return false }

        return matchesReceipt(in: state.messages[thread].value, requestID: requestID, text: text)
    }

    public func wasAccepted(room: Room, state: CompanionState, requestID: String, text: String) -> Bool {
        guard UUID(uuidString: requestID) != nil, let audience, audience.matches(room, threadID: threadID, state: state),
              let thread = state.messages.index(forKey: threadID),
              state.messages[thread].key.utf8.elementsEqual(threadID.utf8) else { return false }
        return matchesReceipt(in: state.messages[thread].value, requestID: requestID, text: text)
    }

    private func matchesReceipt(in rows: [Message], requestID: String, text: String) -> Bool {
        let sources = rows.filter { $0.id.utf8.elementsEqual(sourceID.utf8) }
        guard sources.count == 1, let source = sources.first,
              source.at == timestamp, source.role == role, source.kind == .text,
              source.queued != true, source.queueId != source.id,
              source.text?.utf8.elementsEqual(sourceBytes) == true else { return false }

        let receipts = rows.filter { $0.clientNonce?.utf8.elementsEqual(requestID.utf8) == true }
        guard receipts.count == 1, let receipt = receipts.first,
              ScopedConversationActions.isID(receipt.id), receipt.id != sourceID, receipt.id != leafID,
              rows.lazy.filter({ $0.id.utf8.elementsEqual(receipt.id.utf8) }).prefix(2).count == 1,
              receipt.at.isFinite, receipt.role == .user, receipt.kind == .text,
              receipt.parentId?.utf8.elementsEqual(leafID.utf8) == true,
              receipt.replyToId?.utf8.elementsEqual(sourceID.utf8) == true,
              receipt.text?.utf8.elementsEqual(text.utf8) == true,
              receipt.queued != true, receipt.queueId == nil, receipt.steered != true,
              receipt.command == nil, receipt.card == nil, receipt.tool == nil,
              receipt.automationSource == nil, !ScopedConversationActions.hasAttachmentPayload(receipt)
        else { return false }
        return true
    }

    /// Build once per transcript. Only a selected row needs a display excerpt.
    public struct Index: Sendable {
        private let audience: RoomAudience?
        private let botID: String
        private let threadID: String
        private let leafID: String
        fileprivate var visible: [String: Message] = [:]

        public init(bot: Bot, state: CompanionState) {
            audience = nil
            botID = bot.id
            threadID = bot.threadId
            leafID = bot.activeLeafId ?? ""
            let matches = state.bots.filter { $0.id == bot.id || $0.threadId == bot.threadId }
            guard state.conversationBranchesSupported, matches.count == 1, let live = matches.first,
                  [botID, threadID, leafID].allSatisfy(ScopedConversationActions.isID),
                  live.id.utf8.elementsEqual(botID.utf8), live.threadId.utf8.elementsEqual(threadID.utf8),
                  live.activeLeafId?.utf8.elementsEqual(leafID.utf8) == true,
                  live.supportsScopedReplies == true, bot.supportsScopedReplies == true,
                  state.isConversationActionIdle(for: live), bot.busy != true, !live.isOff, !bot.isOff,
                  live.hidden != true, bot.hidden != true,
                  let thread = state.messages.index(forKey: threadID),
                  state.messages[thread].key.utf8.elementsEqual(threadID.utf8) else { return }
            populate(rows: state.messages[thread].value, hasMore: state.hasMore[threadID] == true)
        }

        public init(room: Room, state: CompanionState) {
            botID = ""
            threadID = room.threadId
            leafID = room.activeLeafId ?? ""
            audience = RoomAudience(room)
            guard let audience, audience.matches(room, threadID: threadID, state: state),
                  let live = state.room(forThread: threadID),
                  live.activeLeafId?.utf8.elementsEqual(leafID.utf8) == true,
                  !state.roomTaskChangesBlocked(live), !room.isWorking, room.busyBotId == nil, live.busyBotId == nil,
                  live.roomEditsBlocked == false, room.roomEditsBlocked == false,
                  ScopedConversationActions.isID(leafID),
                  let thread = state.messages.index(forKey: threadID),
                  state.messages[thread].key.utf8.elementsEqual(threadID.utf8) else { return }
            populate(rows: state.messages[thread].value, hasMore: state.hasMore[threadID] == true)
        }

        private mutating func populate(rows: [Message], hasMore: Bool) {
            var byID: [String: Message] = [:]
            for row in rows {
                guard ScopedConversationActions.isID(row.id), byID.updateValue(row, forKey: row.id) == nil else { return }
            }
            var path: [String: Message] = [:]
            var cursor: String? = leafID
            while let id = cursor {
                guard ScopedConversationActions.isID(id) else { return }
                guard let row = byID[id] else {
                    // A page may start above the visible quote. A missing leaf
                    // or an unexplained gap cannot identify a current branch.
                    guard !path.isEmpty, hasMore else { return }
                    break
                }
                guard row.queued != true, row.queueId != row.id,
                      path.updateValue(row, forKey: id) == nil else { return }
                cursor = row.parentId
            }
            visible = path
        }

        public func target(for message: Message) -> HostedMessageReply? {
            guard let row = visible[message.id], row.id.utf8.elementsEqual(message.id.utf8),
                  row == message, row.at.isFinite, row.kind == .text, row.role == .bot || row.role == .user,
                  row.command == nil, row.card == nil, row.tool == nil, row.automationSource == nil,
                  let text = row.text, text.utf8.prefix(65_537).count <= 65_536,
                  let displayed = message.text, text.utf8.elementsEqual(displayed.utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !ScopedConversationActions.hasAttachmentPayload(row) else { return nil }
            return HostedMessageReply(botID: botID, threadID: threadID, leafID: leafID, row: row, text: text, audience: audience)
        }
    }
}
