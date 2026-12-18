import Foundation

/// Encodes push-to-start content for a current pending card from the native
/// paired-turn broker. The caller authenticates the recipient and confirms
/// that the broker still holds the exact request before dispatching.
public enum NativeApprovalActivity {
    private static let maximumPayloadBytes = 4_096
    private static let paletteNames: Set<String> = [
        "green", "blue", "red", "orange", "purple", "cyan", "pink", "yellow", "teal", "coral", "white", "black", "gray"
    ]
    private static let companionCredentialPattern =
        #"(?i)(?:(?:bf_tok_|bf_brd_|bf_gate_|omb_pair_)[A-Za-z0-9_-]+|omb_[A-Za-z0-9_-]{32,})"#

    static func payload(
        bot: Bot, threadID: String, message: Message, deviceID: String, now: Date
    ) -> [String: Any]? {
        validated(bot: bot, threadID: threadID, message: message, deviceID: deviceID, now: now)?.wire
    }

    /// Apply identical redaction, choice, identity and byte limits before either transport.
    static func relayBody(
        bot: Bot, threadID: String, message: Message, device: CompanionDeviceRecord, now: Date
    ) -> Data? {
        guard let grant = device.approvalRelay?.grant(for: device),
              let issuedAt = Int64(exactly: (now.timeIntervalSince1970 * 1000).rounded(.down)),
              let start = validated(bot: bot, threadID: threadID, message: message, deviceID: device.id, now: now)?.start
        else { return nil }
        let state = start.contentState
        return try? JSONSerialization.data(withJSONObject: [
            "macDeviceId": device.id, "grant": grant, "issuedAtMs": issuedAt,
            "botId": start.attributes.botId, "threadId": start.attributes.threadId,
            "requestId": state.requestId, "messageId": state.messageId,
            "name": start.attributes.name, "color": start.attributes.color,
            "line": state.line, "options": state.options, "isPermission": state.isPermission
        ])
    }

    private static func validated(
        bot: Bot, threadID: String, message: Message, deviceID: String, now: Date
    ) -> (start: Start, wire: [String: Any])? {
        let task = bot.tasks?.first { $0.threadId.utf8.elementsEqual(threadID.utf8) }
        guard validID(bot.id), validID(threadID), validID(deviceID),
              bot.threadId.utf8.elementsEqual(threadID.utf8) || task != nil,
              task?.archivedAt == nil, message.from.map({ $0.botId.utf8.elementsEqual(bot.id.utf8) }) != false,
              message.role == .bot, message.kind == .options, message.queued != true,
              let card = message.card, card.isPending, card.allowKey == nil, let requestID = card.requestId,
              let uuid = UUID(uuidString: requestID), uuid.uuidString.lowercased().utf8.elementsEqual(requestID.utf8),
              message.id.utf8.elementsEqual("native-approval-\(requestID)".utf8),
              validChoices(card),
              let timestamp = Int(exactly: now.timeIntervalSince1970.rounded(.down)), timestamp >= 0,
              message.at.isFinite, message.at >= 0
        else { return nil }

        let name = displayCopy(bot.name, maximumBytes: 96, fallback: "BotFleet")
        let headline = "\(name) Needs You"
        let prompt = card.isPermission ? permissionPreview(card.subtitle) : displayCopy(
            card.subtitle, maximumBytes: 384,
            fallback: "Open BotFleet to review this request."
        )
        let content = Envelope(aps: Start(
            timestamp: timestamp,
            attributes: Attributes(botId: bot.id, threadId: threadID, approvalPairingId: deviceID,
                                   name: name, color: activityColor(bot.color)),
            contentState: State(headline: headline, line: prompt, requestId: requestID,
                                options: card.options, isPermission: card.isPermission,
                                since: min(message.date, now).timeIntervalSinceReferenceDate, messageId: message.id),
            alert: Alert(title: headline, body: prompt)
        ))

        guard let data = try? JSONEncoder().encode(content),
              let dictionary = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              // Match the native APNs transport's final encoding and count its
              // actual bytes, including JSON escaping and repeated display text.
              let wire = try? JSONSerialization.data(withJSONObject: dictionary),
              wire.count <= maximumPayloadBytes else { return nil }
        return (content.aps, dictionary)
    }

    /// Keep a full operation on the interactive card. A shortened preview
    /// can still carry a refusal, but requires opening the card for consent.
    public static func permissionPreview(_ subtitle: String) -> String {
        let fallback = "Open BotFleet to review this request…"
        let line = displayCopy(subtitle, maximumBytes: 384, fallback: fallback)
        if line.hasSuffix("…") { return line }
        // Flattening control characters or repeated spaces can also change
        // the meaning of shell arguments even when the preview fits.
        return line.utf8.elementsEqual(redact(subtitle).utf8) ? line : fallback
    }

    private static func validID(_ value: String) -> Bool {
        value.utf8.count <= 256 && ConversationImage.isRouteID(value)
            && value.utf8.elementsEqual(redact(value).utf8)
    }

    private static func validChoices(_ card: OptionCard) -> Bool {
        if card.isPermission {
            return card.options == ["Allow Once", "Deny"]
        }
        let invalid = CharacterSet.controlCharacters.union(.newlines)
        return (1...8).contains(card.options.count) && Set(card.options).count == card.options.count
            && card.options.allSatisfy { option in
                (1...NativeInteractiveApprovalBroker.Question.maximumChoiceBytes).contains(option.utf8.count)
                    && !option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !option.unicodeScalars.contains(where: invalid.contains)
                    && option.utf8.elementsEqual(redact(option).utf8)
            }
    }

    private static func redact(_ value: String) -> String {
        Redact.redactSecretsInText(value).replacingOccurrences(
            of: companionCredentialPattern, with: "«redacted»", options: .regularExpression
        )
    }

    private static func displayCopy(_ value: String, maximumBytes: Int, fallback: String) -> String {
        let separators = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
        let singleLine = value.components(separatedBy: separators).filter { !$0.isEmpty }.joined(separator: " ")
        let redacted = redact(singleLine)
        if redacted.isEmpty { return fallback }
        // Truncate only after redaction and leave room for a partial scalar's
        // Unicode replacement character and the ellipsis.
        if redacted.utf8.count <= maximumBytes { return redacted }
        return String(decoding: redacted.utf8.prefix(maximumBytes - 5), as: UTF8.self) + "…"
    }

    private static func activityColor(_ value: String) -> String {
        if paletteNames.contains(value) { return value }
        return value.utf8.count == 7 && value.first == "#" && value.utf8.dropFirst().allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        } ? value : "gray"
    }

    private struct Envelope: Encodable {
        let aps: Start
    }

    private struct Start: Encodable {
        let timestamp: Int
        let event = "start"
        let attributesType = "BotActivityAttributes"
        let attributes: Attributes
        let contentState: State
        let alert: Alert

        enum CodingKeys: String, CodingKey {
            case timestamp, event, attributes, alert
            case attributesType = "attributes-type"
            case contentState = "content-state"
        }
    }

    private struct Attributes: Encodable {
        let botId: String
        let threadId: String
        let approvalPairingId: String
        let name: String
        let color: String
    }

    private struct State: Encodable {
        let face = "thinking"
        let kind = "needsYou"
        let headline: String
        let line: String
        let requestId: String
        let options: [String]
        let isPermission: Bool
        let since: Double
        let messageId: String
    }

    private struct Alert: Encodable {
        let title: String
        let body: String
    }
}
