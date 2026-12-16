// What the Updates pill shows: only the chats doing something.
//
// Three kinds, in the order a person cares about them — a bot that has
// stopped and needs an answer, a bot mid-turn, and a bot that finished with
// something you have not read. A bot that is idle and read is not an update
// and never appears here; that is what the roster below is for.
import Foundation
import CompanionCore

struct ChatUpdate: Identifiable, Hashable {
    enum Kind: Int, Comparable {
        case needsYou = 0, working, toReview
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    struct PendingApproval: Hashable, Sendable {
        let threadID: String
        let messageID: String
        let requestID: String
        let card: OptionCard

        init?(threadID: String, message: Message) {
            guard message.role == .bot, message.kind == .options, !message.id.isEmpty,
                  let card = message.card, card.isPending,
                  let requestID = card.requestId, !requestID.isEmpty else { return nil }
            self.threadID = threadID
            messageID = message.id
            self.requestID = requestID
            self.card = card
        }

        func matches(_ current: Self) -> Bool {
            threadID.utf8.elementsEqual(current.threadID.utf8)
                && messageID.utf8.elementsEqual(current.messageID.utf8)
                && requestID.utf8.elementsEqual(current.requestID.utf8)
                && card == current.card
        }
    }

    let chat: Chat
    let kind: Kind
    /// One line under the name — the question, what it is doing, or what it said.
    let line: String
    /// The card to answer, when `kind == .needsYou`.
    let pendingApproval: PendingApproval?

    var id: String { chat.id }
    var card: OptionCard? { pendingApproval?.card }
    var threadID: String { pendingApproval?.threadID ?? chat.threadId }
}

extension CompanionState {
    var updates: [ChatUpdate] {
        var out: [ChatUpdate] = []
        var seen = Set<String>()

        // Newest approval first, one per chat: the pill headlines the most
        // recent thing that stopped, and the sheet lists the rest.
        for pending in pendingApprovals {
            guard let chat = chat(forThread: pending.threadId), !seen.contains(chat.id),
                  chat.threadId.utf8.elementsEqual(pending.threadId.utf8),
                  let approval = ChatUpdate.PendingApproval(threadID: pending.threadId, message: pending.message),
                  pendingApproval(matching: approval, in: chat) != nil,
                  seen.insert(chat.id).inserted else { continue }
            out.append(approvalUpdate(chat: chat, approval: approval))
        }

        for bot in bots where bot.hidden != true {
            let chat = Chat.bot(bot)
            guard !seen.contains(chat.id) else { continue }
            if bot.busy == true {
                seen.insert(chat.id)
                out.append(ChatUpdate(chat: chat, kind: .working, line: workingLine(chat: chat), pendingApproval: nil))
            } else if bot.unread {
                seen.insert(chat.id)
                out.append(ChatUpdate(chat: chat, kind: .toReview, line: lastLine(chat: chat), pendingApproval: nil))
            }
        }
        for room in rooms {
            let chat = Chat.room(room)
            guard !seen.contains(chat.id) else { continue }
            if room.busyBotId != nil {
                seen.insert(chat.id)
                out.append(ChatUpdate(chat: chat, kind: .working, line: workingLine(chat: chat), pendingApproval: nil))
            } else if room.unread {
                seen.insert(chat.id)
                out.append(ChatUpdate(chat: chat, kind: .toReview, line: lastLine(chat: chat), pendingApproval: nil))
            }
        }
        return out.sorted { $0.kind < $1.kind }
    }

    /// System activities carry their own conversation route. The existing
    /// Updates sheet still opens and answers on a chat's active thread.
    var liveActivityUpdates: [ChatUpdate] {
        var updates = self.updates.filter { $0.chat.isBot }
        var retained: [ChatUpdate] = []
        var botsWithRetained = Set<Data>()
        for bot in bots where bot.hidden != true {
            for task in bot.tasks ?? [] where task.archivedAt == nil && !task.threadId.utf8.elementsEqual(bot.threadId.utf8) {
                guard let last = task.lastMessage,
                      let approval = ChatUpdate.PendingApproval(threadID: task.threadId, message: last),
                      let verified = pendingApproval(matching: approval, in: .bot(bot)) else { continue }
                retained.append(approvalUpdate(chat: .bot(bot), approval: verified))
                botsWithRetained.insert(Data(bot.id.utf8))
            }
        }
        updates.removeAll { $0.kind != .needsYou && botsWithRetained.contains(Data($0.chat.id.utf8)) }
        return retained + updates
    }

    func pendingApproval(matching expected: ChatUpdate.PendingApproval, in chat: Chat) -> ChatUpdate.PendingApproval? {
        let threadID = expected.threadID
        let matchingBots = bots.filter { bot in
            bot.threadId.utf8.elementsEqual(threadID.utf8)
                || bot.tasks?.contains(where: { $0.threadId.utf8.elementsEqual(threadID.utf8) }) == true
        }
        let matchingRooms = rooms.filter { room in
            room.threadId.utf8.elementsEqual(threadID.utf8)
                || room.tasks?.contains(where: { $0.threadId.utf8.elementsEqual(threadID.utf8) }) == true
        }
        guard matchingBots.count + matchingRooms.count == 1 else { return nil }
        let transcript = transcript(forThread: threadID)
        let sameMessage = transcript.filter { $0.id.utf8.elementsEqual(expected.messageID.utf8) }
        let sameRequest = transcript.filter {
            $0.card?.requestId?.utf8.elementsEqual(expected.requestID.utf8) == true
        }
        guard sameMessage.count <= 1, sameRequest.count <= 1 else { return nil }

        let message: Message?
        switch chat {
        case .bot(let listed):
            guard let bot = matchingBots.first, bot.id.utf8.elementsEqual(listed.id.utf8),
                  bot.tasks?.contains(where: { $0.archivedAt != nil && $0.threadId.utf8.elementsEqual(threadID.utf8) }) != true
            else { return nil }
            if bot.threadId.utf8.elementsEqual(threadID.utf8) {
                guard !conversationBranchesSupported || bot.activeLeafId.map({ leaf in
                    transcript.contains { $0.id.utf8.elementsEqual(leaf.utf8) }
                }) != false else { return nil }
                message = visibleTranscript(forThread: threadID, activeLeafId: bot.activeLeafId).first {
                    $0.id.utf8.elementsEqual(expected.messageID.utf8)
                }
            } else {
                // Retained branching threads lack their own leaf on this
                // wire. Require the exact held runtime and a pending latest
                // task row; a loaded settled copy always wins over a preview.
                guard !conversationBranchesSupported ||
                        (bot.busy == true && bot.inflightThreadId?.utf8.elementsEqual(threadID.utf8) == true)
                else { return nil }
                let tasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }
                guard tasks.count == 1, let task = tasks.first, task.archivedAt == nil,
                      let latest = task.lastMessage, latest.id.utf8.elementsEqual(expected.messageID.utf8),
                      !transcript.contains(where: { $0.at > latest.at }) else { return nil }
                message = sameMessage.first ?? sameRequest.first ?? latest
            }
            if message?.from?.botId.utf8.elementsEqual(bot.id.utf8) == false { return nil }
        case .room(let listed):
            guard let room = matchingRooms.first, room.id.utf8.elementsEqual(listed.id.utf8),
                  room.threadId.utf8.elementsEqual(threadID.utf8) else { return nil }
            message = sameRequest.first
        }
        guard let message, let current = ChatUpdate.PendingApproval(threadID: threadID, message: message),
              expected.matches(current) else { return nil }
        return current
    }

    private func approvalUpdate(chat: Chat, approval: ChatUpdate.PendingApproval) -> ChatUpdate {
        let card = approval.card
        return ChatUpdate(chat: chat, kind: .needsYou, line: card.subtitle, pendingApproval: approval)
    }

    func chat(forThread threadId: String) -> Chat? {
        if let bot = bot(forThread: threadId) { return .bot(bot) }
        if let room = room(forThread: threadId) { return .room(room) }
        return nil
    }

    private func workingLine(chat: Chat) -> String {
        let threadIds: [String]
        switch chat {
        case let .bot(bot): threadIds = [bot.threadId] + (bot.tasks ?? []).map(\.threadId)
        case let .room(room): threadIds = [room.threadId]
        }
        
        for threadId in threadIds {
            if let live = streaming[threadId], !live.isEmpty {
                return String(live.suffix(120)).replacingOccurrences(of: "\n", with: " ")
            }
        }
        
        let last = newestLoadedMessage(for: chat)
        if let last = last, last.kind == .activity, let tool = last.tool {
            return tool.name
        }
        return "Working…"
    }

    private func lastLine(chat: Chat) -> String {
        guard let last = newestLoadedMessage(for: chat) else { return "" }
        switch last.kind {
        case .text, .unknown: return last.text ?? ""
        case .options: return last.card?.title ?? ""
        case .activity: return last.tool?.name ?? ""
        case .screen: return "Screenshot"
        }
    }
}
