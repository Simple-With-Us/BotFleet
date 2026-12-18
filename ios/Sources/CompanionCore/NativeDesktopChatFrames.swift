import Foundation

/// How a native chat turn reads in the Mac app's window (`BF-2705`, slice 3).
///
/// The window folds `Frame`s into `CompanionState`, the same fold the Node
/// harness's event stream feeds.  This turns the native engine's
/// `TurnEvent`s into the frames that fold already understands, so the live
/// reply streams into the open thread exactly as a harness reply does:
/// answer text and reasoning arrive as `content.delta` runtime events, and
/// the turn's end clears the live bubble.  The settled messages themselves
/// are persisted by the coordinator's dispatcher and come from the native
/// store through the caller's `settled` hook, not from here.
public enum NativeDesktopChatFrames {
    /// The frames one turn event becomes on `threadId`.  Events the window
    /// has no fold for yet (session start, tool calls and results,
    /// permission requests, config updates) become no frames rather than a
    /// guess at their shape. Mac preset questions use their local send channel.
    public static func frames(for event: TurnEvent, threadId: String) -> [Frame] {
        switch event {
        case .textDelta(let text):
            guard !text.isEmpty else { return [] }
            return [.runtime(RuntimeEvent(
                type: "content.delta", threadId: threadId, delta: text, streamKind: "assistant_text"
            ))]
        case .reasoningDelta(let text):
            guard !text.isEmpty else { return [] }
            return [.runtime(RuntimeEvent(
                type: "content.delta", threadId: threadId, delta: text, streamKind: "reasoning_text"
            ))]
        case .completed:
            return [turnEnd("turn.completed", threadId: threadId)]
        case .error(let code, _):
            let end = turnEnd("turn.failed", threadId: threadId)
            let explanation: String
            switch code {
            case "cancelled", "interrupted", "spawn_error", "codex_resume_unconfirmed", "resume_failed":
                // A startup or resume failure is already explained in the conversation
                // by the dispatcher's persisted plain sentence
                // (`NativeTurnFailureCopy`), so the window adds no second
                // notice here: the ending stays bare.
                return [end]
            case "stall_timeout", "prompt_timeout", "timeout":
                explanation = "The engine timed out before it could finish this turn."
            default:
                explanation = "The engine could not finish this turn."
            }
            var notice = Message(
                id: "native-turn-notice-" + UUID().uuidString,
                role: .system, kind: .text, at: Date().timeIntervalSince1970 * 1000
            )
            notice.text = explanation
            // A patch inserts a window-only notice without making it the bot's active branch leaf.
            return [.messagePatch(threadId: threadId, message: notice), end]
        case .sessionStarted, .toolCall, .toolResult, .permissionRequest, .configUpdated, .questionPresented, .questionResolved:
            return []
        }
    }

    /// A turn's whole event stream as window frames, in order.
    ///
    /// With `includeInitialTranscript`, the store supplies the saved prompt
    /// once on the first nonterminal event, before any live reply frame.
    ///
    /// The stream is read to its end, not just to its first terminal event:
    /// `TurnDispatcherActor` writes the assistant reply to the native store
    /// after it has forwarded `.completed`, and returns right after that
    /// write, so the end of the stream is the signal that the reply is
    /// durable.  Reading on to it keeps `settled` from looking at the store
    /// before the reply is there.
    ///
    /// Once a terminal event has arrived, later deltas are dropped, so a late
    /// or duplicate delta never streams into a turn that has ended.  A later
    /// `.error` still wins over `.completed`: the dispatcher yields one when
    /// the completed reply could not be persisted, and that turn has failed.
    /// The ending frame (`turn.completed` or `turn.failed`) is held until the
    /// stream ends, and the frames `settled` returns go out before it: the
    /// settled reply lands in the transcript first, so the live bubble is
    /// never cleared while nothing has replaced it.  A stream that ends
    /// without either terminal event (the engine dropped it) ends with
    /// `turn.aborted`, so a partial reply never stays on screen as if it
    /// were still coming.
    ///
    /// `settled` runs on every ending, aborted included, because it reads
    /// only what the dispatcher durably wrote to the native store: on a
    /// dropped turn that is still the person's own prompt, which the
    /// dispatcher writes before the engine runs and which must not vanish
    /// from the window.
    ///
    /// Cancelling the returned stream cancels the turn's stream underneath
    /// it, which `NativeDesktopChatService` turns into cancelling the engine
    /// turn.  A window that cancels has stopped listening, so it clears its
    /// own live bubble rather than waiting for frames from here.
    public static func frames(
        from events: AsyncStream<TurnEvent>,
        threadId: String,
        includeInitialTranscript: Bool = false,
        settled: (@Sendable () async -> [Frame])? = nil
    ) -> AsyncStream<Frame> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let relay = Task {
                var needsInitialTranscript = includeInitialTranscript
                var ending: [Frame]?
                for await event in events {
                    switch event {
                    case .completed:
                        if ending == nil { ending = frames(for: event, threadId: threadId) }
                    case .error:
                        ending = frames(for: event, threadId: threadId)
                    default:
                        guard ending == nil else { continue }
                        if needsInitialTranscript, let settled {
                            needsInitialTranscript = false
                            for frame in await settled() { continuation.yield(frame) }
                        }
                        for frame in NativeDesktopChatFrames.frames(for: event, threadId: threadId) {
                            continuation.yield(frame)
                        }
                    }
                }
                if let settled {
                    for frame in await settled() {
                        continuation.yield(frame)
                    }
                }
                for frame in ending ?? [turnEnd("turn.aborted", threadId: threadId)] {
                    continuation.yield(frame)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }

    private static func turnEnd(_ type: String, threadId: String) -> Frame {
        .runtime(RuntimeEvent(type: type, threadId: threadId, delta: nil, streamKind: nil))
    }
}
