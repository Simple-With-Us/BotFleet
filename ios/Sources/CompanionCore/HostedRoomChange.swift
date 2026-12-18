import Foundation

/// A change to one setting of the hosted Room visible when the menu opened.
/// Send only its original value and the fields needed to identify that Room.
public enum HostedRoomChange: Sendable {
    case rename(String)
    case responder(GroupResponder)

    // ECMAScript String.trim includes the byte order mark and excludes U+0085.
    private static let nameBoundary = CharacterSet(
        charactersIn: "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D} \u{00A0}\u{1680}" +
            "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}" +
            "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"
    )

    public static func trimmedName(_ value: String) -> String {
        value.trimmingCharacters(in: nameBoundary)
    }

    private static func validID(_ value: String) -> Bool {
        value.utf8.count <= 128 && BotOrganize.isMessageId(value)
    }

    public static func canEdit(in room: Room) -> Bool {
        isAvailable(in: room) && !room.isWorking && room.roomEditsBlocked != true
    }

    public static func isAvailable(in room: Room) -> Bool {
        room.supportsScopedRoomEdits == true && !room.isBotToBot &&
            validID(room.id) && validID(room.threadId) &&
            room.createdAt.isFinite
    }

    public static func availableResponders(in room: Room, bots: [Bot]) -> [Bot] {
        let members = Set(room.memberIds.map { Data($0.utf8) })
        var matches: [Data: Int] = [:]
        for bot in bots {
            let id = Data(bot.id.utf8)
            if members.contains(id) {
                matches[id, default: 0] += 1
            }
        }
        return bots.filter { bot in
            matches[Data(bot.id.utf8)] == 1 && bot.hidden != true && !bot.isOff
        }
    }

    private func sameRoom(_ room: Room, _ original: Room) -> Bool {
        Self.isAvailable(in: room) && Self.isAvailable(in: original) &&
            room.id.utf8.elementsEqual(original.id.utf8) &&
            room.threadId.utf8.elementsEqual(original.threadId.utf8) &&
            room.createdAt == original.createdAt
    }

    private func sameMembers(_ room: Room, _ original: Room) -> Bool {
        room.memberIds.elementsEqual(original.memberIds) { $0.utf8.elementsEqual($1.utf8) }
    }

    private func sameResponder(_ a: GroupResponder, _ b: GroupResponder) -> Bool {
        guard a.kind == b.kind else { return false }
        switch (a.botId, b.botId) {
        case (nil, nil): return true
        case (let lhs?, let rhs?): return lhs.utf8.elementsEqual(rhs.utf8)
        default: return false
        }
    }

    /// Check the live event stream again before dispatch and after the reply.
    public func isCurrent(in room: Room, original: Room) -> Bool {
        guard sameRoom(room, original) else { return false }
        switch self {
        case .rename: return room.name.utf8.elementsEqual(original.name.utf8)
        case .responder:
            return sameMembers(room, original) && sameResponder(room.defaultResponder, original.defaultResponder)
        }
    }

    public func isConfirmed(by room: Room, original: Room) -> Bool {
        guard sameRoom(room, original) else { return false }
        switch self {
        case .rename(let name): return room.name.utf8.elementsEqual(name.utf8)
        case .responder(let choice):
            return sameMembers(room, original) && sameResponder(room.defaultResponder, choice)
        }
    }

    struct Payload: Encodable {
        let threadId: String
        let createdAt: Double
        var expectedName: String?
        var name: String?
        var expectedMemberIds: [String]?
        var expectedDefaultResponder: GroupResponder?
        var defaultResponder: GroupResponder?
    }

    func payload(for room: Room, bots: [Bot] = []) throws -> Payload {
        guard Self.canEdit(in: room) else {
            throw APIError.transport("This Room can’t be edited right now.")
        }
        var body = Payload(threadId: room.threadId, createdAt: room.createdAt)
        switch self {
        case .rename(let name):
            guard !name.isEmpty, name.utf16.count <= 100, !name.utf8.contains(0),
                  name.utf8.elementsEqual(Self.trimmedName(name).utf8) else {
                throw APIError.transport("Use a Room name of 1 to 100 characters.")
            }
            guard room.name.utf16.count <= 16_384, !room.name.utf8.contains(0) else {
                throw APIError.transport("The current Room name cannot be used for a scoped rename.")
            }
            body.expectedName = room.name
            body.name = name
        case .responder(let choice):
            guard room.memberIds.allSatisfy(Self.validID),
                  room.defaultResponder.botId.map(Self.validID) != false else {
                throw APIError.transport("Refresh the Room to check its members.")
            }
            switch (choice.kind, choice.botId) {
            case ("everyone", nil), ("mentions", nil): break
            case ("member", let id?) where Self.availableResponders(in: room, bots: bots).contains(where: {
                $0.id.utf8.elementsEqual(id.utf8)
            }): break
            default: throw APIError.transport("Choose an available member of this Room.")
            }
            body.expectedMemberIds = room.memberIds
            body.expectedDefaultResponder = room.defaultResponder
            body.defaultResponder = choice
        }
        return body
    }
}
