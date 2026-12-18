import Foundation

/// The sentence a person reads when a native Mac turn does not reply.
///
/// The engine's own wording stays out of the conversation: it names
/// programs, protocols, and paths.  This sentence does not.
public enum NativeTurnFailureCopy {
    /// Empty when the turn was stopped on purpose and the conversation
    /// should not grow an extra line.
    public static func sentence(code: String, detail: String) -> String {
        if code == "cancelled" { return "" }
        let blob = (code + "\n" + detail).lowercased()
        if code == "codex_resume_unconfirmed" || code == "resume_failed" {
            return "This bot could not confirm the previous conversation.\u{00A0} Check your sign-in and the last reply before continuing."
        }
        if code == "spawn_error" {
            if blob.contains("not found") {
                return "This bot could not start on this Mac.\u{00A0} It could not find what it needs to run."
            }
            return "This bot could not start on this Mac.\u{00A0} Try sending the message again."
        }
        if code == "auth_required"
            || blob.contains("not signed in")
            || blob.contains("not logged in")
            || blob.contains("unauthorized")
            || blob.contains("api key") {
            return "This bot needs to be signed in on this Mac before it can reply."
        }
        if code == "stall_timeout" {
            return "This bot went quiet before it replied."
        }
        if code == "unknown_model" {
            return "The model this bot uses is not available.\u{00A0} Choose another model and try again."
        }
        if code == "eof_before_result" {
            return "This bot stopped before it replied.\u{00A0} Try sending the message again."
        }
        if code == "all_routes_held" {
            return "This bot is busy right now.\u{00A0} Try again in a moment."
        }
        if code == "persistence_failed" {
            return "This bot could not save its reply on this Mac."
        }
        if code == "turn_already_active" {
            return "This conversation is already working on a reply."
        }
        if code == "no_engines" {
            return "This bot is not ready to reply on this Mac yet."
        }
        return "This bot could not reply.\u{00A0} Try sending the message again."
    }

    /// The status line for a send that threw.  Driver errors keep their
    /// own wording for logs inside the process; the window shows this
    /// sentence instead.
    public static func statusLine(for error: Error) -> String {
        if let chat = error as? NativeDesktopChatError, let text = chat.errorDescription, !text.isEmpty {
            return text
        }
        if let driver = error as? EngineDriverError {
            let text = sentence(code: failureCode(driver), detail: failureDetail(driver))
            if !text.isEmpty { return text }
        }
        return "This bot could not reply.\u{00A0} Try sending the message again."
    }

    private static func failureCode(_ error: EngineDriverError) -> String {
        switch error {
        case .turnAlreadyActive:
            return "turn_already_active"
        case .noEnginesConfigured:
            return "no_engines"
        case .spawnFailed, .stdinWriteFailed:
            return "spawn_error"
        case .protocolError(let code, _):
            return code
        case .stallTimedOut:
            return "stall_timeout"
        case .cancelled:
            return "cancelled"
        }
    }

    private static func failureDetail(_ error: EngineDriverError) -> String {
        switch error {
        case .spawnFailed(let message), .stdinWriteFailed(let message):
            return message
        case .protocolError(_, let message):
            return message
        case .turnAlreadyActive, .noEnginesConfigured, .stallTimedOut, .cancelled:
            return ""
        }
    }
}
