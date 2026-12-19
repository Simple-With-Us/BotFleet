import Foundation

/// Reply references resolved against the current transcript and its visible rows.
public struct TranscriptReplyLinks: Sendable {
    public struct Link: Sendable, Equatable {
        public let sourceID: String
        public let excerpt: String
    }

    private struct Reply: Sendable {
        let id: String
        let parentID: String?
        let link: Link

        func matches(_ row: Message) -> Bool {
            guard row.id.utf8.elementsEqual(id.utf8), row.replyToId?.utf8.elementsEqual(link.sourceID.utf8) == true else {
                return false
            }
            if let parentID { return row.parentId?.utf8.elementsEqual(parentID.utf8) == true }
            return row.parentId == nil
        }
    }

    private let replies: [String: Reply]

    fileprivate init() { replies = [:] }

    /// In chronological transcripts, existing parent links distinguish imported forks.
    public init(visible: [Message], chronological: Bool) {
        let index = Index(visible)
        self.init(visible: index, stored: index, checkAncestry: chronological && index.hasParents)
    }

    public func link(for message: Message) -> Link? {
        guard Self.isText(message), let reply = replies[message.id], reply.matches(message) else { return nil }
        return reply.link
    }

    fileprivate init(visible: [Message], stored: [Message], hostedBot: Bool, activeLeaf: String?, hasMore: Bool) {
        let storedIndex = Index(stored)
        var activePath: [Int: Int]?
        if hostedBot {
            if let activeLeaf {
                guard let path = storedIndex.path(to: activeLeaf, hasMore: hasMore) else {
                    self.init()
                    return
                }
                if storedIndex.hasParents { activePath = path }
            } else if storedIndex.hasParents {
                // The transcript can temporarily show all branches while the bot's leaf is loading.
                self.init()
                return
            }
        }
        self.init(visible: Index(visible), stored: storedIndex, activePath: activePath,
                  checkAncestry: activePath == nil && storedIndex.hasParents, hasMore: hasMore)
    }

    private init(visible: Index, stored: Index, activePath: [Int: Int]? = nil,
                 checkAncestry: Bool, hasMore: Bool = false) {
        let ancestry = checkAncestry ? stored.ancestry(hasMore: hasMore) : nil
        var replies: [String: Reply] = [:]
        var excerpts: [Int: String] = [:]
        var unavailable: Set<Int> = []

        for (position, row) in visible.rows.enumerated() {
            guard Self.isText(row), let sourceID = row.replyToId,
                  visible.position(of: row.id) == position,
                  let visibleSource = visible.position(of: sourceID), visibleSource < position,
                  Self.isText(visible.rows[visibleSource]),
                  let storedReply = stored.position(of: row.id), let storedSource = stored.position(of: sourceID),
                  Self.isText(stored.rows[storedReply]), Self.isText(stored.rows[storedSource]),
                  !unavailable.contains(storedSource) else { continue }
            if let activePath {
                guard let source = activePath[storedSource], let reply = activePath[storedReply], source > reply else { continue }
            }
            if let ancestry {
                guard let source = ancestry[storedSource], let reply = ancestry[storedReply],
                      source.contains(reply.lowerBound) else { continue }
            }

            // A cached view can lag a refreshed row with the same ID. Never
            // expose a quote from a different version of the visible source.
            let source = visible.rows[visibleSource]
            let saved = stored.rows[storedSource]
            let excerpt: String
            if let cached = excerpts[storedSource] {
                excerpt = cached
            } else if source == saved, (source.text ?? "").utf8.elementsEqual((saved.text ?? "").utf8),
                      let text = Self.excerpt(from: source) {
                excerpt = text
                excerpts[storedSource] = text
            } else {
                unavailable.insert(storedSource)
                continue
            }
            let reply = Reply(id: row.id, parentID: row.parentId, link: Link(sourceID: source.id, excerpt: excerpt))
            if reply.matches(stored.rows[storedReply]) { replies[row.id] = reply }
        }
        self.replies = replies
    }

    private static func isSettled(_ row: Message) -> Bool {
        row.queued != true && row.queueId?.utf8.elementsEqual(row.id.utf8) != true
    }

    private static func isText(_ row: Message) -> Bool {
        row.kind == .text && isSettled(row) && row.command == nil && row.card == nil && row.tool == nil
    }

    private struct Index {
        let rows: [Message]
        private var byID: [String: Int] = [:]
        let hasParents: Bool

        init(_ rows: [Message]) {
            self.rows = rows
            hasParents = rows.contains { $0.parentId != nil && TranscriptReplyLinks.isSettled($0) }
            for (position, row) in rows.enumerated() where !row.id.isEmpty {
                // Canonically equivalent strings collide in Swift's dictionary and would alias a SwiftUI row.
                byID[row.id] = byID[row.id] == nil ? position : -1
            }
        }

        func position(of id: String) -> Int? {
            guard let position = byID[id], position >= 0, rows[position].id.utf8.elementsEqual(id.utf8) else { return nil }
            return position
        }

        func path(to leaf: String, hasMore: Bool) -> [Int: Int]? {
            var path: [Int: Int] = [:]
            var next = leaf
            while let position = position(of: next) {
                let row = rows[position]
                guard TranscriptReplyLinks.isSettled(row), path[position] == nil else { return nil }
                path[position] = path.count
                guard let parent = row.parentId else { return path }
                next = parent
            }
            // A paged branch may start partway through its history.
            return hasMore && !path.isEmpty && !next.isEmpty && byID[next] == nil ? path : nil
        }

        /// A DFS interval gives constant-time ancestry tests for all replies in the history.
        func ancestry(hasMore: Bool) -> [Range<Int>?] {
            var children = [[Int]](repeating: [], count: rows.count)
            var roots: [Int] = []
            for (offset, row) in rows.enumerated() {
                guard position(of: row.id) == offset, TranscriptReplyLinks.isSettled(row) else { continue }
                if let parent = row.parentId {
                    if let parentOffset = position(of: parent) {
                        children[parentOffset].append(offset)
                    } else if hasMore, !parent.isEmpty, byID[parent] == nil {
                        roots.append(offset)
                    }
                } else {
                    roots.append(offset)
                }
            }

            // Every row has at most one parent, so cycles and malformed paths are disconnected from these roots.
            var intervals = [Range<Int>?](repeating: nil, count: rows.count)
            var visit = 0
            for root in roots {
                var pending: [(row: Int, enteredAt: Int?)] = [(root, nil)]
                while let node = pending.popLast() {
                    if let start = node.enteredAt {
                        intervals[node.row] = start..<visit
                    } else {
                        pending.append((node.row, visit))
                        visit += 1
                        for child in children[node.row] { pending.append((child, nil)) }
                    }
                }
            }
            return intervals
        }
    }

    private static let bodyLimit = 32 * 1_024
    private static let excerptLimit = 96
    private static let opaqueMarkup = try! NSRegularExpression(
        pattern: #"^\s*(?:\{\s*(?:"|\})|\[\s*(?:\{|\[|"|\]))|<!--|<\?xml\b|(?:<|&lt;)\s*/?\s*(?:attached[-_]|pasted[-_]text|file[-_]comments|script\b|style\b|svg\b|iframe\b|object\b)|/api/(?:threads/[^/\s]+/)?attachments/|\bdata:[\w/+.\-]*(?:;[\w/+.=\-]+)*,|```|~~~|\[(?:UNTRUSTED WEBHOOK EVENT DATA|(?:AUTHENTICATED|DEFAULT|USER-CONFIGURED) WEBHOOK (?:TASK|INSTRUCTIONS)|IMESSAGE INBOUND|FROM IMESSAGE)\]"#,
        options: .caseInsensitive
    )
    private static let htmlTags = try! NSRegularExpression(pattern: #"</?[A-Za-z][A-Za-z0-9:-]*(?:[^<>"']|"[^"]*"|'[^']*')*>"#)
    private static let openTag = try! NSRegularExpression(pattern: #"(?:<|&lt;)\s*/?\s*[A-Za-z]"#, options: .caseInsensitive)
    private static let markdownLinks = try! NSRegularExpression(pattern: #"!?\[([^\]\r\n]*)\]\((?:[^()\r\n]|\([^()\r\n]*\))*\)"#)
    private static let markdownPrefixes = try! NSRegularExpression(pattern: #"^[\t ]*(?:#{1,6}|>|[-+*])[\t ]+|\*\*|__|~~|`"#,
                                                                   options: .anchorsMatchLines)

    private static func excerpt(from message: Message) -> String? {
        let recording = message.recording != nil || message.recordingReview != nil || message.audio?.isEmpty == false
        guard let text = message.text, !text.isEmpty else { return recording ? "Recording" : nil }
        // A complete, bounded body keeps truncation from exposing the prefix of a credential or attachment tag.
        guard text.utf8.prefix(bodyLimit + 1).count <= bodyLimit else { return recording ? "Recording" : "Long Message" }
        let redacted = Redact.redactSecretsInText(text)
        let attachments = redacted.contains("<attached-") ? ChatAttachments.split(redacted) : nil
        var plain = removingTail(of: attachments?.display ?? redacted, from: opaqueMarkup)
        plain = htmlTags.stringByReplacingMatches(in: plain, range: fullRange(of: plain), withTemplate: " ")
        plain = removingTail(of: plain, from: openTag)
        plain = markdownLinks.stringByReplacingMatches(in: plain, range: fullRange(of: plain), withTemplate: "$1")
        plain = markdownPrefixes.stringByReplacingMatches(in: plain, range: fullRange(of: plain), withTemplate: "")
        let flattened = plain.unicodeScalars.split { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar.properties.generalCategory == .control
                || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }.map(String.init).joined(separator: " ")
        guard !flattened.isEmpty else {
            if recording { return "Recording" }
            if let attachments, !attachments.files.isEmpty || !attachments.images.isEmpty { return "Attachment" }
            return nil
        }

        // Removing formatting can expose an assignment that the initial pass could not recognize.
        let cleaned = Redact.redactSecretsInText(flattened)
        let prefix = cleaned.prefix(excerptLimit)
        if prefix.endIndex == cleaned.endIndex && prefix.utf8.count <= excerptLimit * 4 { return String(prefix) }
        var excerpt = ""
        var bytesRemaining = excerptLimit * 4 - 3
        for character in prefix.prefix(excerptLimit - 1) {
            let bytes = String(character).utf8.count
            if bytes > bytesRemaining { break }
            bytesRemaining -= bytes
            excerpt.append(character)
        }
        return excerpt.isEmpty ? "Long Message" : excerpt.trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func fullRange(of text: String) -> NSRange {
        NSRange(text.startIndex..<text.endIndex, in: text)
    }

    private static func removingTail(of text: String, from pattern: NSRegularExpression) -> String {
        let match = pattern.rangeOfFirstMatch(in: text, range: fullRange(of: text))
        return match.location == NSNotFound ? text : (text as NSString).substring(to: match.location)
    }
}

public extension CompanionState {
    func replyLinks(forThread threadID: String, visible: [Message]) -> TranscriptReplyLinks {
        guard visible.contains(where: { $0.replyToId != nil }), let thread = messages.index(forKey: threadID),
              messages[thread].key.utf8.elementsEqual(threadID.utf8) else { return TranscriptReplyLinks() }
        let bot = bots.first { $0.threadId.utf8.elementsEqual(threadID.utf8) }
        let room = rooms.first { $0.threadId.utf8.elementsEqual(threadID.utf8) && $0.supportsScopedRoomReplies == true }
        if bot != nil && room != nil { return TranscriptReplyLinks() }
        return TranscriptReplyLinks(visible: visible, stored: messages[thread].value,
                                    hostedBot: conversationBranchesSupported && (bot != nil || room != nil),
                                    activeLeaf: bot?.activeLeafId ?? room?.activeLeafId, hasMore: hasMore[threadID] == true)
    }
}
