// Queued-message controls for the native Mac app.
//
// The phone (ios/App/ChatView.swift) and the old desktop app
// (src/components/Composer.tsx) both put three labeled actions on a queued
// line: Steer, Edit, Cancel. BF-1222 asked for labeled actions
// instead of a bare X, and the order is Steer, Edit, Cancel -- Edit sits in
// the middle so neither neighbour reads as its default.
//
// What lives here is the part that decides WHICH actions a queued line
// offers -- the rules, not the buttons -- so the rules can be unit-tested
// without an app or a harness.
//
// The harness owns a bot's send queue:
//   - POST /api/bots/:bid/messages answers a busy bot with 202 and the
//     queue id of the message it is holding.
//   - DELETE /api/bots/:bid/queue/:qid takes a queued message back.
//   - POST /api/bots/:bid/interrupt stops the running turn, and the queue
//     drains into the next turn.

import Foundation

/// The actions a queued line offers, in the order they are shown.
public enum MacQueuedSendAction: String, CaseIterable, Equatable, Sendable {
    /// Stop the running turn so the queue drains and this message runs.
    case steer
    /// Take the queued message back to the composer to edit it.
    case edit
    /// Drop the queued message.
    case cancel

    /// The button's label.
    public var title: String {
        switch self {
        case .steer: return "Steer"
        case .edit: return "Edit"
        case .cancel: return "Cancel"
        }
    }

    /// The label a screen reader reads, the same one the phone and the
    /// desktop app already use for these three actions.
    public var accessibilityLabel: String {
        switch self {
        case .steer: return "Steer Now"
        case .edit: return "Edit Queued Message"
        case .cancel: return "Cancel Queued Message"
        }
    }

    /// The hover text for the button.
    public var help: String {
        switch self {
        case .steer: return "Stop the current turn and send this message now"
        case .edit: return "Put this message back in the composer to edit"
        case .cancel: return "Remove this message from the send queue"
        }
    }
}

/// Everything the rules need to decide what one queued line offers.
public struct MacQueuedSendActionContext: Equatable, Sendable {
    /// The text the person queued.
    public var text: String
    /// The queue belongs to a bot. Only a bot's queue lives on the
    /// host, so a room's queued line can be steered but not taken back.
    public var isBot: Bool
    /// A harness is connected, so the host can be told about the queue.
    public var hasHarness: Bool

    public init(text: String, isBot: Bool, hasHarness: Bool) {
        self.text = text
        self.isBot = isBot
        self.hasHarness = hasHarness
    }

    /// The actions this queued line offers, in the order they are shown.
    public var availableActions: [MacQueuedSendAction] {
        MacQueuedSendAction.allCases.filter { isAvailable($0) }
    }

    /// Whether one action is offered on this queued line.
    public func isAvailable(_ action: MacQueuedSendAction) -> Bool {
        switch action {
        case .steer:
            // Steer stops the running turn, so it needs a harness to ask.
            return hasHarness
        case .edit, .cancel:
            // Both take the queued message back, and only a bot's queue
            // lives on the host.
            return hasHarness && isBot
        }
    }
}
