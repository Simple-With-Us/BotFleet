#if os(macOS)
import Foundation

/// Mirrors human and chained-reply routing in server/store.ts.  Explicit
/// targets follow mention order; the everyone policy follows room roster order.
enum NativeRoomRouting {
    static func responders(to text: String, members: [Bot], policy: GroupResponder) -> [Bot] {
        let available = members.filter { $0.hidden != true && !$0.isOff }
        if text.range(of: #"(?:^|\s)@everyone(?![a-z0-9_])"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return available
        }
        let candidates = available.filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.name.utf16.count > $1.name.utf16.count }
        let lower = text.lowercased()
        var found: [Bot] = []
        for index in lower.indices where lower[index] == "@" {
            guard index == lower.startIndex || lower[lower.index(before: index)].isWhitespace else { continue }
            let rest = lower[lower.index(after: index)...]
            let match = candidates.first { bot in
                let name = bot.name.lowercased()
                guard rest.hasPrefix(name) else { return false }
                guard let next = rest.dropFirst(name.count).first else { return true }
                return !(next.isASCII && (next.isLetter || next.isNumber))
            }
            if let match, !found.contains(where: { $0.id == match.id }) { found.append(match) }
        }
        if !found.isEmpty { return found }
        if policy.kind == "everyone" { return available }
        // Older native Rooms persisted a selected member as "agent".
        if policy.kind == "member" || policy.kind == "agent" {
            return available.filter { $0.id == policy.botId }
        }
        return []
    }

    /// Keep the newest line (including a long human prompt) intact.  Older
    /// lines share the harness's 128 KiB room replay budget.
    static func prompt(
        room: Room, speaker: Bot, members: [Bot], history: [Message], linkedReply: NativeMacReplyRequest? = nil
    ) -> String {
        // Keep the accepted request even after a long round pushed its row
        // out of the recent page.  Its exact receipt was checked by the caller.
        let request = linkedReply.map { "User: " + $0.prompt }
        let lines = history.compactMap { message -> String? in
            guard message.id != linkedReply?.messageID, message.kind == .text,
                  let text = message.text, !text.isEmpty else { return nil }
            let name = message.role == .user ? "User" : message.from?.name ?? "System"
            return "\(name): \(text)"
        }
        var kept: [String] = []
        var bytes = request.map { $0.utf8.count + 1 } ?? 0
        for line in lines.reversed() {
            bytes += line.utf8.count + 1
            if (request != nil || !kept.isEmpty) && bytes > 128 * 1024 {
                kept.append("[Earlier conversation omitted for length]")
                break
            }
            kept.append(line)
        }
        return [
            "You are \(speaker.name) in the BotFleet room “\(room.name)”.",
            speaker.title, speaker.description,
            "Room members: " + members.map { "@\($0.name)" }.joined(separator: ", "),
            room.bulletin.isEmpty ? "" : "Room bulletin:\n" + room.bulletin,
            kept.reversed().joined(separator: "\n"),
            request ?? "",
            "Reply as \(speaker.name)."
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}
#endif
