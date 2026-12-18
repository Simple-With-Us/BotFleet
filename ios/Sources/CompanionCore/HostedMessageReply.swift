import Foundation

/// A plain-text quote belongs to one exact active hosted conversation.
/// Route generation is checked by the Mac and iPhone sessions at submission.
public struct HostedMessageReply: Identifiable, Hashable, Sendable {
    public let botID: String
    public let threadID: String
    public let sourceID: String
    public let leafID: String
    public var id: String { [botID, threadID, sourceID, leafID].joined(separator: ":") }
    private let sourceBytes: Data
    private let timestamp: Double
    private let role: Message.Role

    public init?(bot: Bot, message: Message, state: CompanionState) {
        guard let target = Index(bot: bot, state: state).target(for: message) else { return nil }
        self = target
    }

    private init(botID: String, threadID: String, leafID: String, row: Message, text: String) {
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
        guard UUID(uuidString: requestID) != nil, state.conversationBranchesSupported,
              bot.id.utf8.elementsEqual(botID.utf8), bot.threadId.utf8.elementsEqual(threadID.utf8),
              let thread = state.messages.index(forKey: threadID),
              state.messages[thread].key.utf8.elementsEqual(threadID.utf8) else { return false }
        let owners = state.bots.filter { $0.id == botID || $0.threadId == threadID }
        guard owners.count == 1, let owner = owners.first,
              owner.id.utf8.elementsEqual(botID.utf8), owner.threadId.utf8.elementsEqual(threadID.utf8)
        else { return false }

        let rows = state.messages[thread].value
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
        private let botID: String
        private let threadID: String
        private let leafID: String
        fileprivate var visible: [String: Message] = [:]

        public init(bot: Bot, state: CompanionState) {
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
            var byID: [String: Message] = [:]
            for row in state.messages[thread].value {
                guard ScopedConversationActions.isID(row.id), byID.updateValue(row, forKey: row.id) == nil else { return }
            }
            var path: [String: Message] = [:]
            var cursor: String? = leafID
            while let id = cursor {
                guard ScopedConversationActions.isID(id) else { return }
                guard let row = byID[id] else {
                    // A page may start above the visible quote. A missing leaf
                    // or an unexplained gap cannot identify a current branch.
                    guard !path.isEmpty, state.hasMore[threadID] == true else { return }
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
            return HostedMessageReply(botID: botID, threadID: threadID, leafID: leafID, row: row, text: text)
        }
    }
}
