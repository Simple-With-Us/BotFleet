import Foundation

/// A readable message pin belongs to one exact view of a conversation.
/// A Room can still have a readable pin when its host does not support editing it.
public struct MacMessagePinAnchor: Hashable, Sendable {
    public static let contextLimit = 25
    public let target: MacComposerTarget
    public let messageID: String

    public init?(target: MacComposerTarget, room: Room) {
        guard case let .room(id) = target.destination, room.id.utf8.elementsEqual(id.utf8),
              room.threadId.utf8.elementsEqual(target.threadId.utf8) else { return nil }
        self.init(target: target, messageID: room.pinnedMessageId)
    }

    public init?(target: MacComposerTarget, nativeBot: Bot) {
        guard Self.isWritableNativeBotMain(target: target, bot: nativeBot) else { return nil }
        self.init(target: target, messageID: nativeBot.pinnedMessageId)
    }

    public static func isWritableNativeBotMain(target: MacComposerTarget, bot: Bot) -> Bool {
        guard case .nativeThisMac = target.address.host, case let .bot(id) = target.destination,
              ConversationImage.isRouteID(id), bot.id.utf8.elementsEqual(id.utf8),
              ConversationImage.isRouteID(target.threadId), bot.threadId.utf8.elementsEqual(target.threadId.utf8),
              bot.supportsScopedMessagePins == true, bot.hidden != true else { return false }
        return !MacThreadArchive.isArchived(threadId: target.threadId, of: bot)
    }

    private init?(target: MacComposerTarget, messageID: String?) {
        guard ConversationImage.isRouteID(target.threadId),
              let messageID, messageID.utf8.count <= 256, BotOrganize.isMessageId(messageID) else { return nil }
        self.target = target
        self.messageID = messageID
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.target == rhs.target && lhs.messageID.utf8.elementsEqual(rhs.messageID.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(target)
        hasher.combine(Data(messageID.utf8))
    }

    public func message(in rows: [Message]) -> Message? {
        let matches = rows.filter { $0.id.utf8.elementsEqual(messageID.utf8) }
        guard matches.count == 1, let row = matches.first,
              row.queued != true, BotOrganize.canPin(row) else { return nil }
        return row
    }

    public func context(in page: ThreadPage) -> [Message]? {
        let rows = page.messages.filter { $0.queued != true }
        guard page.messages.count <= Self.contextLimit,
              Set(rows.map { Data($0.id.utf8) }).count == rows.count,
              message(in: rows) != nil else { return nil }
        return rows
    }
}
