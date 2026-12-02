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
        if code == "spawn_error" {
            if blob.contains("not found") {
                return "This bot could not start on this Mac.\u{00A0} Its engine program was not found."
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
            return "This bot went quiet before it replied, so the turn was stopped."
        }
        if code == "unknown_model" {
            return "This bot's selected model is not available.\u{00A0} Choose another model and try again."
        }
        if code == "eof_before_result" {
            return "This bot stopped before it replied.\u{00A0} Try sending the message again."
        }
        if code == "all_routes_held" {
            return "This bot's engine is busy right now.\u{00A0} Try again in a moment."
        }
        if code == "persistence_failed" {
            return "This bot could not save this turn on this Mac."
        }
        if code == "turn_already_active" {
            return "This conversation is already working on a reply."
        }
        if code == "no_engines" {
            return "This bot is not ready to reply on this Mac yet."
        }
        return "This bot could not reply.\u{00A0} Try sending the message again."
    }
}
