// Notification categories and action routing.
//
// `UNNotificationCategory`/`UNNotificationAction` are UserNotifications
// types, not UIKit, so they live here rather than in the app target: the
// category the app registers at launch and the routing a tapped action goes
// through are the same two facts, and keeping both in one place — tested
// with `swift test`, no simulator needed — is what stops registration and
// routing from quietly drifting apart.
import Foundation
import UserNotifications

/// A permission card can offer Approve and Deny. A free-text question can
/// offer Reply. Every category includes Open.
public enum NotificationCategoryIdentifier {
    public static let approval = "BOTFLEET_APPROVAL"
    public static let question = "BOTFLEET_QUESTION"
    public static let update = "BOTFLEET_UPDATE"

    /// Preset questions and other kind-only alerts can always be opened.
    public static func forKind(_ kind: String) -> String {
        kind == "approval" ? approval : update
    }

    /// Keep actionable categories for banners that can identify the exact request.
    static func forTarget(_ target: NotificationTarget?) -> String {
        if target?.approvalTarget(approve: true) != nil { return approval }
        if target?.acceptsTextReply == true { return question }
        return update
    }
}

public extension NotificationFrame {
    func localBanner(localPairingID: String) -> (userInfo: [AnyHashable: Any], category: String) {
        var userInfo: [AnyHashable: Any] = ["threadId": threadId, "botId": botId, "kind": kind]
        if let requestId { userInfo["requestId"] = requestId }
        if let tool { userInfo["tool"] = tool }
        if kind == "approval" {
            userInfo["localPairingId"] = localPairingID
        } else if kind == "question", textReply == true, let messageId {
            userInfo["messageId"] = messageId
            userInfo["textReply"] = true
            userInfo["localPairingId"] = localPairingID
        }
        let target = NotificationTarget.fromRemoteUserInfo(userInfo, acceptsLocalPairing: true)
        if kind == "question", target?.acceptsTextReply != true {
            userInfo["messageId"] = nil
            userInfo["textReply"] = nil
            userInfo["localPairingId"] = nil
        }
        return (userInfo, NotificationCategoryIdentifier.forTarget(target))
    }
}

/// Action identifiers registered on those categories.  Shared by
/// registration and routing so the two lists cannot fall out of step.
public enum NotificationActionIdentifier {
    public static let approve = "BOTFLEET_APPROVE"
    public static let deny = "BOTFLEET_DENY"
    public static let open = "BOTFLEET_OPEN"
    /// Free-text reply on the question notification.  The body of a
    /// `UNTextInputNotificationAction` arrives separately from `userInfo`,
    /// so its routing takes the typed string in addition to the target.
    public static let reply = "BOTFLEET_REPLY"
}

/// Builds the categories this app registers with `UNUserNotificationCenter`.
/// A pure factory — no `UNUserNotificationCenter` involved — so the action
/// set is testable without a simulator.
public enum NotificationCategories {
    public static func all() -> Set<UNNotificationCategory> {
        // Approving is a consequential action taken straight from the lock
        // screen without opening the app, so require the device be unlocked
        // first; denying is the safe direction and does not need that gate.
        let approve = UNNotificationAction(
            identifier: NotificationActionIdentifier.approve,
            title: "Approve",
            options: [.authenticationRequired]
        )
        let deny = UNNotificationAction(
            identifier: NotificationActionIdentifier.deny,
            title: "Deny",
            options: [.destructive]
        )
        let open = UNNotificationAction(
            identifier: NotificationActionIdentifier.open,
            title: "Open",
            options: [.foreground]
        )
        let approval = UNNotificationCategory(
            identifier: NotificationCategoryIdentifier.approval,
            actions: [approve, deny, open],
            intentIdentifiers: [],
            options: []
        )
        // A question is answerable with free text, which iOS supplies via a
        // UNTextInputNotificationAction.  That action's body arrives in the
        // response, not `userInfo`, so the routing case below takes it
        // separately.  Open is kept so a long question still has a way out
        // when the user wants to read thread context first.
        let reply = UNTextInputNotificationAction(
            identifier: NotificationActionIdentifier.reply,
            title: "Reply",
            options: [.authenticationRequired],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Type your answer"
        )
        let question = UNNotificationCategory(
            identifier: NotificationCategoryIdentifier.question,
            actions: [reply, open],
            intentIdentifiers: [],
            options: []
        )
        let update = UNNotificationCategory(
            identifier: NotificationCategoryIdentifier.update,
            actions: [open],
            intentIdentifiers: [],
            options: []
        )
        return [approval, question, update]
    }
}

/// What a notification response should do next, decided purely from the
/// action identifier and the frame's `userInfo` — no `UNUserNotificationCenter`
/// involved, so this is trivial and honest to unit test.
public enum NotificationActionRoute: Equatable, Sendable {
    /// Send the approval answer for this target — no navigation.
    case approve(NotificationTarget)
    /// Send the deny answer for this target — no navigation.
    case deny(NotificationTarget)
    /// Bring the app to this target's thread — a tap, or the explicit
    /// Open action.
    case open(NotificationTarget)
    /// Send the typed `message` as the answer to this target.  The body of
    /// a `UNTextInputNotificationAction` is not part of `userInfo`, so it
    /// rides on the route value itself.
    case reply(NotificationTarget, message: String)
    /// The user dismissed the notification without acting.
    case dismiss
    /// An action arrived without the ids it needs — a malformed or stale
    /// payload — or an identifier this app does not register.
    case ignore
}

public extension NotificationTarget {
    /// A local Open-only follow-up carries the original request identity.
    var followUpUserInfo: [String: String] {
        var info = ["botId": botId, "threadId": threadId]
        info["requestId"] = requestId
        info["kind"] = kind
        info["messageId"] = approvalMessageID
        switch approvalPairing {
        case .local(let savedID): info["localPairingId"] = savedID
        case .remote(let deviceID): info["approvalPairingId"] = deviceID
        case nil: break
        }
        return info
    }

    /// A legacy banner with no authenticated pairing or exact request can
    /// still be opened explicitly. It cannot authorize a background verdict.
    func approvalTarget(approve: Bool) -> LiveActivityApprovalTarget? {
        guard kind == "approval", let requestId, let approvalPairing else { return nil }
        let pairingID: String
        switch approvalPairing {
        case .local(let savedID): pairingID = LiveActivityApprovalTarget.localPairingID(savedID)
        case .remote(let deviceID):
            guard !deviceID.hasPrefix("local:") else { return nil }
            pairingID = deviceID
        }
        return LiveActivityApprovalTarget(
            pairingID: pairingID, botID: botId, threadID: threadId, requestID: requestId, approve: approve,
            messageID: approvalMessageID
        )
    }

    /// Resolve only an unambiguous pending card in the conversation that
    /// actually opened. A stale task switch can leave a different chat open.
    func pendingCardMessageID(
        in state: CompanionState, resolvedThreadID: String, activeLeafID: String?
    ) -> String? {
        guard resolvedThreadID == threadId, let requestId,
              kind == "approval" || kind == "question" else { return nil }
        let matches = state.visibleTranscript(forThread: resolvedThreadID, activeLeafId: activeLeafID).filter {
            $0.kind == .options && $0.card?.requestId == requestId
        }
        guard matches.count == 1, let match = matches.first,
              match.card?.isPending == true,
              match.card?.isPermission == (kind == "approval") else { return nil }
        return match.id
    }

    /// Route a `UNNotificationResponse`, already unpacked into its two
    /// primitive fields, to what should happen next.  Local and remote
    /// notifications carry the same top-level `threadId`/`botId` keys (see
    /// `fromRemoteUserInfo`), so this one function covers both delivery
    /// paths and both categories.
    ///
    /// `textInputBody` is the user-typed reply when the action is a
    /// `UNTextInputNotificationAction`; non-text-input callers pass nil
    /// and any non-nil value on a non-reply action is ignored.
    static func actionRoute(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        textInputBody: String? = nil,
        acceptsLocalPairing: Bool = false
    ) -> NotificationActionRoute {
        let target = fromRemoteUserInfo(userInfo, acceptsLocalPairing: acceptsLocalPairing)
        switch actionIdentifier {
        case NotificationActionIdentifier.approve:
            return target.map(NotificationActionRoute.approve) ?? .ignore
        case NotificationActionIdentifier.deny:
            return target.map(NotificationActionRoute.deny) ?? .ignore
        case NotificationActionIdentifier.reply:
            guard let target, target.acceptsTextReply else { return .ignore }
            guard let textInputBody,
                  !textInputBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return .dismiss }
            return .reply(target, message: textInputBody)
        case NotificationActionIdentifier.open, UNNotificationDefaultActionIdentifier:
            return target.map(NotificationActionRoute.open) ?? .ignore
        case UNNotificationDismissActionIdentifier:
            return .dismiss
        default:
            return .ignore
        }
    }
}

// MARK: - Resolving which request Approve/Deny actually answers

/// The minimum slice of a pending card an approval decision needs — kept
/// separate from `OptionCard`/`Message` so `ApprovalResolver` never has to
/// know how a card is stored, only what it means.
public struct PendingApproval: Equatable, Sendable {
    public let threadId: String
    public let requestId: String
    public let isPermission: Bool

    public init(threadId: String, requestId: String, isPermission: Bool) {
        self.threadId = threadId
        self.requestId = requestId
        self.isPermission = isPermission
    }
}

/// What a notification's Approve/Deny action should actually do.
public enum ApprovalResolution: Equatable, Sendable {
    /// Answer this exact request.  `isPermission` decides allow/deny
    /// behavior versus a free-text answer.
    case answer(requestId: String, isPermission: Bool)
    /// No single pending request can be identified with confidence —
    /// bring the app to the thread instead of guessing which one the user
    /// meant.
    case openApp
}

/// Decides which pending request an Approve/Deny notification action
/// answers.  Pure and total on purpose: PR #383's review found that the
/// code this replaced picked a card by "newest pending on this thread" —
/// which is silently the WRONG card the moment two requests are open on
/// one thread, or absent entirely on a cold-launched process.  A Deny on a
/// question, misrouted to a permission card, is sent as a permission deny
/// with no message; the mirror case sends `behavior: "answer"` for a
/// permission card, which the harness's proxy fails closed with no audit
/// row.  Neither is safe to guess past — `swift test` pins the rule here
/// instead.
public enum ApprovalResolver {
    public static func resolve(
        threadId: String,
        requestId: String?,
        kind: String?,
        pending: [PendingApproval]
    ) -> ApprovalResolution {
        if let requestId {
            // A card matching both the thread AND the exact request id
            // knows its own `isPermission` for certain.  A cold launch, or
            // an id that only exists on a different thread, must never
            // borrow an unrelated card's answer shape — `kind` is
            // authoritative there: the harness builds it as
            // `permission ? "approval" : "question"`.
            let isPermission = pending.first { $0.threadId == threadId && $0.requestId == requestId }?.isPermission
                ?? (kind == "approval")
            return .answer(requestId: requestId, isPermission: isPermission)
        }
        // An older harness names no request at all.  Guessing "the newest
        // pending card on this thread" is exactly the bug above — safe
        // only when there is exactly one candidate to guess.
        let onThread = pending.filter { $0.threadId == threadId }
        guard onThread.count == 1, let only = onThread.first else { return .openApp }
        return .answer(requestId: only.requestId, isPermission: only.isPermission)
    }
}
