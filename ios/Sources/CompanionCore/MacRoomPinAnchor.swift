import Foundation

/// A readable Room pin belongs to one exact view of a conversation.
/// A host's ability to edit the pin is independent of this identity.
public struct MacRoomPinAnchor: Hashable, Sendable {
    public static let contextLimit = 25
    public let target: MacComposerTarget
    public let messageID: String

    public init?(target: MacComposerTarget, room: Room) {
        guard case let .room(id) = target.destination, room.id.utf8.elementsEqual(id.utf8),
              room.threadId.utf8.elementsEqual(target.threadId.utf8),
              ConversationImage.isRouteID(target.threadId),
              let pin = room.pinnedMessageId, pin.utf8.count <= 256, BotOrganize.isMessageId(pin) else { return nil }
        self.target = target
        messageID = pin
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
