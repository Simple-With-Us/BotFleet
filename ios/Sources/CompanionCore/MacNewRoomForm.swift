#if os(macOS)
import Foundation

/// What the sheet that makes a room sends, and the rules of its member list
/// (BF-2729).  The rules are the phone's (`ios/App/NewGroupSheet.swift`).
public enum MacNewRoomForm {
    /// The responder modes a room can start with, in the order the sheet
    /// lists them.
    public static let responderKinds = ["everyone", "member", "mentions"]

    public struct Submission: Equatable, Sendable {
        public let name: String
        public let memberIds: [String]
        public let cwd: String
        public let bulletin: String
        public let defaultResponder: GroupResponder?
    }

    public enum Error: Swift.Error, Equatable, Sendable, LocalizedError {
        /// The window is on the native engine, which makes bots only.
        case noHarness

        public var errorDescription: String? {
            switch self {
            case .noHarness:
                return "Rooms are made by the BotFleet Server, which this Mac is not running."
            }
        }
    }

    /// The one request the sheet sends, so a refusal leaves no room behind.
    /// Members keep the roster's order.  Everyone responds unless a mode says
    /// otherwise, and only a lead bot carries a bot.  A lead bot is always a
    /// member, the one picked or the first member when none is, because the
    /// harness refuses the lead-bot mode without one.
    public static func submission(
        name: String,
        roster: [String],
        members: Set<String>,
        responderKind: String,
        leadBotId: String,
        cwd: String,
        bulletin: String
    ) -> Submission {
        let ordered = roster.filter(members.contains)
        let responder: GroupResponder?
        switch responderKind {
        case "mentions":
            responder = GroupResponder(kind: "mentions")
        case "member":
            let lead = members.contains(leadBotId) ? leadBotId : ordered.first
            responder = lead.map { GroupResponder(kind: "member", botId: $0) }
        default:
            responder = nil
        }
        return Submission(
            name: name,
            memberIds: roster.filter(members.contains),
            cwd: cwd,
            bulletin: bulletin,
            defaultResponder: responder
        )
    }

    /// The lead bot once `botId` changed membership (`members` is the set
    /// after the change).  A bot that joins becomes the lead when there was
    /// none, and one that leaves hands the lead to the first member left.
    public static func leadBot(toggling botId: String, members: Set<String>, leadBotId: String, roster: [String]) -> String {
        if !members.contains(botId) {
            return leadBotId == botId ? (roster.first(where: members.contains) ?? "") : leadBotId
        }
        return leadBotId.isEmpty ? botId : leadBotId
    }

    /// Whether the sheet can send: a room has at least one member, and no
    /// request is already on its way.
    public static func canSubmit(memberCount: Int, sending: Bool) -> Bool {
        memberCount > 0 && !sending
    }
}
#endif
