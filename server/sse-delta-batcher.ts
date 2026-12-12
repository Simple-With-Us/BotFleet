import { z } from "zod";

/** Coalesces high-frequency `runtime` `content.delta` SSE frames over a short
 *  window (default 50ms) so token-by-token streaming does not serialize and
 *  write a full JSON frame to every connected SSE client on every chunk.
 *  Non-delta frames flush any pending deltas for the same thread first so
 *  event ordering (`content.delta` -> `item.completed` -> `turn.completed`)
 *  remains strictly preserved. */

const contentDeltaPayloadSchema = z.object({
  kind: z.literal("runtime"),
  event: z.object({
    type: z.literal("content.delta"),
    threadId: z.string(),
    streamKind: z.string(),
    delta: z.string(),
    subagentId: z.string().optional(),
  }).passthrough(),
}).passthrough();

const threadIdCarrierSchema = z.object({
  threadId: z.string(),
}).passthrough();

const eventThreadIdCarrierSchema = z.object({
  event: threadIdCarrierSchema,
}).passthrough();

interface PendingDelta<T> {
  key: string;
  threadId: string;
  payload: T;
  event: z.infer<typeof contentDeltaPayloadSchema>["event"];
  chunks: string[];
}

export class SseDeltaBatcher<T> {
  private readonly pending = new Map<string, PendingDelta<T>>();
  private timer: ReturnType<typeof setTimeout> | null = null;
  private readonly windowMs: number;
  private readonly emit: (payload: T) => void;

  constructor(emit: (payload: T) => void, windowMs = 50) {
    this.emit = emit;
    this.windowMs = windowMs;
  }

  push(payload: T): void {
    if (this.windowMs > 0) {
      // Cheap discriminator pre-check: most frames are not content deltas, and
      // they must not pay for a schema parse (or its error allocations) on this
      // hot path.  Only a frame that already matches the runtime/delta
      // discriminators is validated by the full schema parse below.
      // SAFETY: SSE payloads are untyped wire frames at this boundary; only the
      // two discriminator fields are read here, and no delta field is trusted
      // until the schema parse succeeds.
      const probe = payload as { kind?: string; event?: { type?: string } | null | undefined };
      if (probe?.kind === "runtime" && probe.event?.type === "content.delta") {
        const parsed = contentDeltaPayloadSchema.safeParse(payload);
        if (parsed.success) {
          const event = parsed.data.event;
          const key = `${event.threadId}\0${event.streamKind}\0${event.subagentId ?? ""}`;
          // A delta for a different stream on the same thread is an ordering
          // boundary: flush what is pending for the thread first, so clients
          // never receive this thread's frames in a different order than the
          // frames arrived (A1, B1, A2 must not emit as A1A2, B1).
          for (const entry of this.pending.values()) {
            if (entry.threadId === event.threadId && entry.key !== key) {
              this.flushThread(event.threadId);
              break;
            }
          }
          const existing = this.pending.get(key);
          if (existing) {
            existing.chunks.push(event.delta);
          } else {
            this.pending.set(key, {
              key,
              threadId: event.threadId,
              payload,
              event,
              chunks: [event.delta],
            });
          }
          this.scheduleFlush();
          return;
        }
      }
    }

    // The thread id is decoded off the frame or its event envelope with the
    // carrier schemas instead of a second full payload parse: only a
    // string thread id on a well-formed carrier is accepted — a malformed
    // frame's non-string thread id is never treated as a trusted envelope
    // value.
    let threadId: string | undefined;
    const frameParse = threadIdCarrierSchema.safeParse(payload);
    if (frameParse.success) {
      threadId = frameParse.data.threadId;
    } else {
      const eventParse = eventThreadIdCarrierSchema.safeParse(payload);
      if (eventParse.success) {
        threadId = eventParse.data.event.threadId;
      }
    }
    if (threadId) {
      this.flushThread(threadId);
    } else if (this.pending.size > 0) {
      this.flushAll();
    }
    this.emit(payload);
  }

  flushThread(threadId: string): void {
    if (this.pending.size === 0) return;
    for (const [key, entry] of this.pending.entries()) {
      if (entry.threadId !== threadId) continue;
      this.pending.delete(key);
      this.emitEntry(entry);
    }
    if (this.pending.size === 0 && this.timer !== null) {
      clearTimeout(this.timer);
      this.timer = null;
    }
  }

  flushAll(): void {
    if (this.timer !== null) {
      clearTimeout(this.timer);
      this.timer = null;
    }
    if (this.pending.size === 0) return;
    const entries = [...this.pending.values()];
    this.pending.clear();
    for (const entry of entries) {
      this.emitEntry(entry);
    }
  }

  dispose(): void {
    this.flushAll();
  }

  private scheduleFlush(): void {
    if (this.timer !== null) return;
    this.timer = setTimeout(() => {
      this.timer = null;
      this.flushAll();
    }, this.windowMs);
    this.timer.unref?.();
  }

  private emitEntry(entry: PendingDelta<T>): void {
    const mergedDelta = entry.chunks.join("");
    // SAFETY: `entry.payload` is a wire SSE object matching `contentDeltaPayloadSchema`,
    // and we preserve all caller fields while replacing `event.delta` with the coalesced text.
    const nextPayload = {
      ...(entry.payload as object),
      event: {
        ...entry.event,
        delta: mergedDelta,
      },
    } as T;
    this.emit(nextPayload);
  }
}
