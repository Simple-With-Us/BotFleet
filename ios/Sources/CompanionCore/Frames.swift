// The SSE frames the harness broadcasts, as one enum.
//
// Every frame is `{ "kind": …, "seq": n, … }` with a payload keyed by kind
// (see `broadcast` in server/index.ts). Decoding switches on `kind`, and —
// this is the important part — an unrecognised kind decodes to `.unknown`
// rather than throwing. The harness gains frame kinds over time, and a
// phone from last month must keep folding the ones it does understand
// instead of tearing down its stream over one it does not.
import Foundation

public struct NotificationFrame: Codable, Hashable, Sendable {
    /// approval · question · done · routine-failed
    public var kind: String
    public var botId: String
    public var botName: String
    public var threadId: String
    public var title: String
    public var body: String
    /// The pending request this notification answers.  Set only for
    /// approval/question kinds by a harness new enough to send it; an older
    /// harness omits it, and Approve/Deny falls back to resolving the
    /// thread's current pending card instead.
    public var requestId: String?
    /// The tool name, display/telemetry only — nothing depends on it.
    public var tool: String?
    public private(set) var messageId: String?
    public private(set) var textReply: Bool?

    public init(
        kind: String,
        botId: String,
        botName: String,
        threadId: String,
        title: String,
        body: String,
        requestId: String? = nil,
        tool: String? = nil,
        messageId: String? = nil,
        textReply: Bool? = nil
    ) {
        self.kind = kind
        self.botId = botId
        self.botName = botName
        self.threadId = threadId
        self.title = title
        self.body = body
        self.requestId = requestId
        self.tool = tool
        self.messageId = messageId
        self.textReply = textReply
    }

    private enum CodingKeys: String, CodingKey {
        case kind, botId, botName, threadId, title, body, requestId, tool, messageId, textReply
    }

    // The local banner derives its pairing from the authenticated stream.
    private enum WireOnlyKeys: String, CodingKey {
        case localPairingId, approvalPairingId, aps, isPermission
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let metadata = try decoder.container(keyedBy: WireOnlyKeys.self)
        let claimsPermission = metadata.contains(.isPermission)
            && (try? metadata.decode(Bool.self, forKey: .isPermission)) != false
        let canCarryTextReply = !metadata.contains(.localPairingId) && !metadata.contains(.approvalPairingId)
            && !metadata.contains(.aps) && !claimsPermission
        self.init(
            kind: try container.decode(String.self, forKey: .kind),
            botId: try container.decode(String.self, forKey: .botId),
            botName: try container.decode(String.self, forKey: .botName),
            threadId: try container.decode(String.self, forKey: .threadId),
            title: try container.decode(String.self, forKey: .title),
            body: try container.decode(String.self, forKey: .body),
            requestId: try? container.decode(String.self, forKey: .requestId),
            tool: try? container.decode(String.self, forKey: .tool),
            messageId: try? container.decode(String.self, forKey: .messageId),
            textReply: canCarryTextReply ? (try? container.decode(Bool.self, forKey: .textReply)) : nil
        )
    }

    /// A bot blocked on you, as opposed to one reporting in.
    public var isBlocking: Bool { kind == "approval" || kind == "question" }

    /// Foreground banners for the thread already on screen are noise.
    /// The card or bubble is in the transcript; a banner on top of it is not.
    public static func shouldPresentBanner(threadId: String, viewingThreadId: String?) -> Bool {
        viewingThreadId != threadId
    }
}

/// A canonical runtime event. The server has already folded these into
/// messages, so a client only needs them for token-by-token streaming.
public struct RuntimeEvent: Codable, Hashable, Sendable {
    public var type: String
    public var threadId: String
    /// content.delta only
    public var delta: String?
    public var streamKind: String?
    public var nativeBotProfile: NativeBotProfile? = nil

    public static let nativeBotProfileChanged = "nativeBotProfile.changed"
}

/// Saved display fields and optional pin state, independent of a conversation's live state.
public struct NativeBotProfile: Codable, Hashable, Sendable {
    public let id: String
    public let threadId: String
    public let name: String
    public let title: String
    public let description: String
    public let notifications: Bool
    public let avatarCrop: AvatarCrop?
    /// True carries an authoritative pin, including a nil value when cleared.
    /// Older profile events leave the current pin untouched.
    public let includesMessagePin: Bool?
    public let pinnedMessageId: String?

    /// Older profile events omit this entire snapshot.  A nil section inside
    /// a snapshot means the bot has been moved out of its section.
    public struct Organization: Codable, Hashable, Sendable {
        public let pinned: Bool
        public let hidden: Bool
        public let unread: Bool
        public let section: String?
        public let supportsScopedMessagePins: Bool
    }
    public let organization: Organization?

    static func isValidBotId(_ id: String) -> Bool {
        (1...200).contains(id.utf8.count) && id.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
    }

    init(bot: Bot, includesMessagePin: Bool = false, includesOrganization: Bool = false) {
        id = bot.id
        threadId = bot.threadId
        name = bot.name
        title = bot.title
        description = bot.description
        notifications = bot.notifications
        avatarCrop = bot.avatarCrop.flatMap { $0.isNativeProfileChoice ? $0 : nil }
        self.includesMessagePin = includesMessagePin ? true : nil
        pinnedMessageId = includesMessagePin ? bot.pinnedMessageId : nil
        organization = includesOrganization ? Organization(
            pinned: bot.pinned == true, hidden: bot.hidden == true,
            unread: bot.unread, section: bot.section,
            supportsScopedMessagePins: bot.supportsScopedMessagePins == true
        ) : nil
    }

    func applying(to bot: Bot) -> Bot {
        guard bot.id.utf8.elementsEqual(id.utf8), bot.threadId.utf8.elementsEqual(threadId.utf8) else { return bot }
        var result = bot
        result.name = name
        result.title = title
        result.description = description
        result.notifications = notifications
        if let avatarCrop, avatarCrop.isNativeProfileChoice { result.avatarCrop = avatarCrop }
        if includesMessagePin == true { result.pinnedMessageId = pinnedMessageId }
        if let organization {
            result.pinned = organization.pinned
            result.hidden = organization.hidden
            result.unread = organization.unread
            result.section = organization.section
            result.supportsScopedMessagePins = !organization.hidden && organization.supportsScopedMessagePins ? true : nil
        }
        return result
    }
}

public enum Frame: Sendable {
    /// First frame on every connection. `resumed` is the server saying
    /// whether it could replay the gap; false means hydrate.
    case hello(cursor: String, resumed: Bool)
    case message(threadId: String, message: Message)
    case messagePatch(threadId: String, message: Message)
    /// A branch switch: which leaf of the conversation is now visible.
    case thread(threadId: String, activeLeafId: String?)
    case bot(Bot)
    case botDeleted(botId: String)
    case room(Room)
    case roomDeleted(groupId: String)
    /// Something worth interrupting for.
    case notify(NotificationFrame)
    /// A live frame of a bot's computer (base64).  Only sent to clients that
    /// explicitly pass `screens=on` for this bot.
    case screen(botId: String, png: String, mime: String)
    /// The bot's cloud computer is being provisioned.
    case computer(botId: String, state: String)
    case config
    /// A describe finished behind a stale-while-revalidate answer; the harness
    /// pushes the fresh roster (`{ kind: "instances", instances, describedAt }`).
    case instances([Instance], describedAt: Double?)
    case runtime(RuntimeEvent)
    /// The paired Mac's update status changed — a check completed, an
    /// install started, its progress moved, or it finished.  Carries the same
    /// shape as `GET /api/update/status` so a client never has to follow this
    /// with a fetch just to see what changed.
    case updateStatus(MacUpdateStatus)
    /// Every background job of one conversation, debounced by the harness.  A
    /// full set rather than a diff, so a frame that was missed is put right by
    /// the next one: folding it replaces that conversation's jobs.
    case jobs(threadId: String, jobs: [JobSnapshot])
    case unknown(kind: String)
}

extension Frame: Decodable {
    private enum CodingKeys: String, CodingKey {
        case kind, cursor, resumed, threadId, message, activeLeafId
        case bot, botId, group, groupId, notification, png, mime, state, event, status, instances, describedAt, jobs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)

        switch kind {
        case "hello":
            self = .hello(
                cursor: try container.decode(String.self, forKey: .cursor),
                resumed: try container.decodeIfPresent(Bool.self, forKey: .resumed) ?? false
            )
        case "message":
            self = .message(
                threadId: try container.decode(String.self, forKey: .threadId),
                message: try container.decode(Message.self, forKey: .message)
            )
        case "message.patch":
            self = .messagePatch(
                threadId: try container.decode(String.self, forKey: .threadId),
                message: try container.decode(Message.self, forKey: .message)
            )
        case "thread":
            self = .thread(
                threadId: try container.decode(String.self, forKey: .threadId),
                activeLeafId: try container.decodeIfPresent(String.self, forKey: .activeLeafId)
            )
        case "bot":
            self = .bot(try container.decode(Bot.self, forKey: .bot))
        case "bot.deleted":
            self = .botDeleted(botId: try container.decode(String.self, forKey: .botId))
        case "group":
            self = .room(try container.decode(Room.self, forKey: .group))
        case "group.deleted":
            self = .roomDeleted(groupId: try container.decode(String.self, forKey: .groupId))
        case "notify":
            self = .notify(try container.decode(NotificationFrame.self, forKey: .notification))
        case "screen":
            self = .screen(
                botId: try container.decode(String.self, forKey: .botId),
                png: try container.decode(String.self, forKey: .png),
                mime: try container.decodeIfPresent(String.self, forKey: .mime) ?? "image/png"
            )
        case "computer":
            self = .computer(
                botId: try container.decode(String.self, forKey: .botId),
                state: try container.decodeIfPresent(String.self, forKey: .state) ?? ""
            )
        case "config":
            self = .config
        case "instances":
            self = .instances(
                try container.decode([Instance].self, forKey: .instances),
                describedAt: try container.decodeIfPresent(Double.self, forKey: .describedAt)
            )
        case "runtime":
            self = .runtime(try container.decode(RuntimeEvent.self, forKey: .event))
        case "update.status":
            // Confirmed shape: `{ kind: "update.status", status: <MacUpdateStatus> }`
            // — `server/index.ts`'s `emit: (status) => broadcast({ kind: "update.status", status })`.
            // The flat fallback costs nothing and keeps this decoding if a
            // future harness ever spreads the fields instead, the way
            // `screen` and `computer` are shaped.  Both attempts are
            // `try?` — a `Frame` this build cannot make sense of must fold
            // to `.unknown`, the same as any other kind it does not
            // recognise, rather than throwing out of this initializer.
            // `StreamFrame` decodes every frame with its own `try?` in
            // `eventStream(request:session:)`, so an uncaught throw here
            // would not merely drop this one frame — while the server-side
            // contract for this event was still being finalized, a
            // genuinely malformed payload threw all the way out, and the
            // stream reader read that as the connection itself failing,
            // showing "Lost the connection" for a socket that was fine.
            if let status = try? container.decode(MacUpdateStatus.self, forKey: .status) {
                self = .updateStatus(status)
            } else if let status = try? MacUpdateStatus(from: decoder) {
                self = .updateStatus(status)
            } else {
                self = .unknown(kind: kind)
            }
        case "jobs":
            // `{ kind: "jobs", threadId, jobs: [...] }`.  Both reads are `try?`
            // for the reason the update frame's are: a frame this build cannot
            // make sense of folds to `.unknown` rather than throwing out of the
            // initializer, which the stream reader would take for the
            // connection failing.  And a set with one unreadable job is not
            // folded at all, because a full set is a replacement and a partial
            // one would silently drop a running job from the pill.
            if let threadId = try? container.decode(String.self, forKey: .threadId),
               let jobs = try? container.decode([JobSnapshot].self, forKey: .jobs) {
                self = .jobs(threadId: threadId, jobs: jobs)
            } else {
                self = .unknown(kind: kind)
            }
        default:
            // routines, and whatever the harness adds next
            self = .unknown(kind: kind)
        }
    }
}

extension Frame {
    /// The thread this frame concerns, when it concerns one.
    public var threadId: String? {
        switch self {
        case let .message(threadId, _):
            return threadId
        case let .messagePatch(threadId, _):
            return threadId
        case let .thread(threadId, _):
            return threadId
        case let .notify(notification):
            return notification.threadId
        case let .runtime(event):
            return event.threadId
        default:
            return nil
        }
    }
}

/// A frame plus its position in the stream.
///
/// `seq` lives out here rather than inside the enum because an enum cannot
/// carry a stored property, and because the two answer different questions:
/// the frame says what happened, the sequence says where we are — which is
/// the only thing a reconnect needs.
public struct StreamFrame: Decodable, Sendable {
    public var frame: Frame
    public var seq: Int?

    private enum CodingKeys: String, CodingKey {
        case seq
    }

    public init(from decoder: Decoder) throws {
        self.frame = try Frame(from: decoder)
        self.seq = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Int.self, forKey: .seq)
    }

    public init(frame: Frame, seq: Int?) {
        self.frame = frame
        self.seq = seq
    }
}
