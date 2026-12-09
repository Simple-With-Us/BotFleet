import Foundation

/// How a message sent while a bot is already working is delivered.
///
/// Mirrors `shared/busy-send-default.ts`: per the Dec 8, 2026 owner ruling
/// (`BF-2444`), unset workspaces default to `.steer` (join a steer-capable
/// turn in-process, or interrupt and send immediately on other engines), while
/// `.queue` stays available per-workspace and per-send.
public enum BusySendMode: String, Equatable, Sendable, CaseIterable, Codable {
    case steer
    case queue
}

/// Shared busy-send resolution rules for the native Mac and iOS apps.
public enum BusySendPolicy {
    /// Default busy-send delivery mode when workspace config is unset.
    public static let defaultMode: BusySendMode = .steer

    /// Normalizes a server config string (`"steer"`, `"queue"`, or nil/unknown).
    public static func resolveMode(configured: String?) -> BusySendMode {
        guard let raw = configured?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return defaultMode
        }
        return raw == BusySendMode.queue.rawValue ? .queue : .steer
    }

    /// Resolves the `busyDelivery` wire override for a bot send, or `nil` when
    /// the bot is idle, workspace config has not loaded yet (so the server's
    /// own setting decides), or the message targets a non-active viewed thread
    /// (which queues on that thread rather than steering the bot's active turn).
    public static func resolveDelivery(
        explicit: BusySendMode?,
        configured: String?,
        isBusy: Bool,
        isViewingOtherThread: Bool,
        configLoaded: Bool = true
    ) -> BusySendMode? {
        if isViewingOtherThread {
            return explicit == .queue ? .queue : nil
        }
        if let explicit {
            return explicit
        }
        guard isBusy, configLoaded else { return nil }
        return resolveMode(configured: configured)
    }

    /// True when the client should interrupt the bot's active turn after the
    /// server returned `queued: true` for a steer send (meaning the engine could
    /// not steer mid-turn in-process and fell back to the server-side queue).
    public static func shouldInterruptAfterQueuedSend(
        resolvedDelivery: BusySendMode?,
        serverQueued: Bool,
        isViewingOtherThread: Bool
    ) -> Bool {
        guard !isViewingOtherThread else { return false }
        return resolvedDelivery == .steer && serverQueued
    }
}
