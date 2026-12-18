import Foundation

/// What the Return key does in the Mac composer: start a new line, or send.
///
/// The preference is per device, like the chat text size: it lives in
/// `UserDefaults` under one key and never reaches the server. The default
/// keeps the behavior the composer has always had — Return starts a new
/// line and ⌘Return sends — so a device that never chooses sends
/// nothing by accident.
public enum ComposerReturnKey: String, CaseIterable, Sendable, Codable {
    case insertsNewLine
    case sendsMessage

    /// The one key the setting is stored under. Renaming it is a breaking
    /// change.
    public static let defaultsKey = "botfleet.composer.returnKey"

    /// What a device that has never chosen gets: the composer's standing
    /// behavior.
    public static let defaultValue: ComposerReturnKey = .insertsNewLine

    /// The choice's name in Settings.
    public var displayTitle: String {
        switch self {
        case .insertsNewLine: return "Return Starts a New Line"
        case .sendsMessage: return "Return Sends the Message"
        }
    }

    /// Whether a Return press sends. Shift+Return always starts a new
    /// line, whichever behavior is chosen; the composer checks the other
    /// modifiers itself, so this only answers for Return and Shift+Return.
    public func sendsOnReturn(shiftHeld: Bool) -> Bool {
        self == .sendsMessage && !shiftHeld
    }

    public enum Action: Equatable, Sendable {
        case submit, consume, passToEditor
    }

    /// A repeated submit key must not edit a /new draft while a read or
    /// insertion owns it.  Explicit newline gestures still belong to the editor.
    public func action(shiftHeld: Bool, canSend: Bool, newConversation: Bool) -> Action {
        guard sendsOnReturn(shiftHeld: shiftHeld) else { return .passToEditor }
        if canSend { return .submit }
        return newConversation ? .consume : .passToEditor
    }
}
