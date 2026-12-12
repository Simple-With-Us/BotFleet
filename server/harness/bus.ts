// Fan-in event bus — port of upstream's ProviderService fan-in +
// EventNdjsonLogger tee, minus Effect. Every adapter's event stream merges
// into one bus; each event is stamped with its providerInstanceId, teed to
// a per-thread canonical NDJSON log (the debugging trick both upstream and
// agentcal lean on), and delivered to subscribers (the SSE endpoint and
// the server-side message folder).
import { appendFile } from "node:fs/promises";
import { join } from "node:path";

import { EVENTS_DIR } from "../config.ts";
import { captureInput, textSignature, type ItemIoCapture } from "../../shared/item-io.ts";
import { redactSecretsForLog } from "../redact.ts";
import { appendBoundedAsync, EVENTS_LOG_MAX_BYTES, type AppendWriter } from "../transcript-retention.ts";
import { newId, type ProviderInstance, type RuntimeEvent, type RuntimeEventListener } from "../contracts.ts";
import { BoundedAppendQueue, type AppendQueueStats } from "./append-queue.ts";

const INCOMPLETE_LOG_MESSAGE =
  "Canonical event history is incomplete: BotFleet could not write one or more events to disk. Live updates will continue.";

/** How many settled turns the duplicate-terminal detector remembers.  A
 * bound, not a lifetime: the check exists to catch a driver bug within the
 * same conversation, not to keep a ledger. */
const SETTLED_TURN_MEMORY = 512;

/** How many tool calls the bus remembers the announced arguments of, so the
 * settled `item.completed` of a call whose arguments did not change is not
 * filed a second time.  A bound, not a lifetime: an entry normally lives from a
 * call's `item.started` to its `item.completed`, and a call that never
 * completes (an interrupted turn) is evicted by newer ones. */
const ANNOUNCED_ARGUMENTS_MEMORY = 512;

/** Where a step's full input and output go.  The bus only ever calls this; the
 * store behind it is `server/item-io-store.ts`.  Structural so a test can hand
 * in a recorder. */
export interface ItemIoSink {
  record(threadId: string, write: { itemId: string; turnId?: string; at?: string; io: ItemIoCapture }): void;
}

/** What the tee queue hands back when an entry settles.  The event is what
 * names the thread a gap belongs to; the flag says whether this entry was the
 * one carrying a pending "history is incomplete" marker, so the marker is
 * retired only when it actually reached disk. */
interface TeeEntry {
  event: RuntimeEvent;
  carriesWarning: boolean;
}

/** A driver's announcement of its own slash commands, stamped with the
 *  instance that sent it. */
export type EngineCommandsEvent = Extract<RuntimeEvent, { type: "engine.commands" }>;
export type EngineCommandsListener = (event: EngineCommandsEvent) => void;

export class EventBus {
  private listeners = new Set<RuntimeEventListener>();
  /** Who hears `engine.commands`.  Those events are bookkeeping about an
   *  engine, not part of any conversation, so they take this path instead of
   *  `publish`: no event-log line, no stream frame, no transcript fold. */
  private engineCommandListeners = new Set<EngineCommandsListener>();
  private unsubscribes = new Map<string, () => void>();
  private pendingLogWarnings = new Map<string, RuntimeEvent>();
  /** Threads whose pending marker is already inside a queued entry.  Without
   * it, every event published before that entry drains would carry the marker
   * again and the log would collect duplicates of it. */
  private warningsInFlight = new Set<string>();
  /** `threadId:turnId` of every turn that has already produced a terminal
   * event.  Insertion-ordered, so the oldest entry is the one evicted. */
  private settledTurns = new Set<string>();
  /** `threadId:itemId` -> fingerprint of the `arguments` string a tool step's
   * `item.started` already filed in the side store.  Insertion-ordered. */
  private announcedArguments = new Map<string, string>();
  private readonly appendLog: AppendWriter;
  private readonly writes: BoundedAppendQueue<TeeEntry>;

  private readonly itemIo: ItemIoSink | undefined;

  constructor(appendLog: AppendWriter = appendFile, options: { maxQueuedBytes?: number; itemIo?: ItemIoSink } = {}) {
    this.appendLog = appendLog;
    this.itemIo = options.itemIo;
    this.writes = new BoundedAppendQueue<TeeEntry>(
      (file, data) => appendBoundedAsync(file, data, EVENTS_LOG_MAX_BYTES, { mode: 0o600 }, this.appendLog),
      {
        maxQueuedBytes: options.maxQueuedBytes,
        onWritten: (entry) => {
          if (!entry.carriesWarning) return;
          this.warningsInFlight.delete(entry.event.threadId);
          this.pendingLogWarnings.delete(entry.event.threadId);
        },
        onWriteError: (entry, error) => {
          if (entry.carriesWarning) this.warningsInFlight.delete(entry.event.threadId);
          this.noteLogGap(entry.event, error);
        },
        // A dropped entry never reached disk either, so the log has the same
        // hole a failed write leaves and says so the same way.  The count and
        // the reason are the queue's own summary line; this is the marker that
        // lands IN the log a reader is holding.
        onDropped: (entry) => {
          if (entry.carriesWarning) this.warningsInFlight.delete(entry.event.threadId);
          this.noteLogGap(entry.event, undefined);
        },
      },
    );
  }

  attach(instances: ProviderInstance[]) {
    for (const instance of instances) {
      this.detach(instance.instanceId);
      const unsub = instance.adapter.onEvent((event) => {
        // hard invariant borrowed from correlateRuntimeEventWithInstance:
        // an adapter may only emit events for its own driver kind
        if (event.provider !== instance.driverKind) {
          console.error(`bus: dropped cross-driver event from ${instance.instanceId}`);
          return;
        }
        if (event.type === "engine.commands") {
          for (const listener of this.engineCommandListeners) {
            try {
              listener({ ...event, providerInstanceId: instance.instanceId });
            } catch (e) {
              console.error("bus: engine.commands listener threw", e);
            }
          }
          return;
        }
        // Second hard invariant: exactly one terminal event per turn.  Every
        // consumer of turn.completed — the watchdog, the Sentry span closer,
        // the routine receipt, the repeat detector, the room waiter, the
        // usage fold, the queue drains — assumes it fires once, and a driver
        // that emits it twice settles a turn twice with no error anywhere.
        // This is a DETECTOR, not a gate: it drops the duplicate and says
        // so, so a driver bug shows up as a log line instead of a double
        // receipt.  It buys coverage for consumers nobody has written yet.
        if (this.isDuplicateTerminal(event)) {
          console.error(
            `bus: dropped a second turn.completed for ${event.threadId}:${event.turnId} from ${instance.instanceId} — a driver emitted two terminal events for one turn (harness bug)`,
          );
          return;
        }
        this.publish({ ...event, providerInstanceId: instance.instanceId });
      });
      this.unsubscribes.set(instance.instanceId, unsub);
    }
  }

  /** Hear every instance's announcement of its slash commands. */
  onEngineCommands(listener: EngineCommandsListener): () => void {
    this.engineCommandListeners.add(listener);
    return () => this.engineCommandListeners.delete(listener);
  }

  detach(instanceId: string) {
    const unsub = this.unsubscribes.get(instanceId);
    if (unsub) {
      unsub();
      this.unsubscribes.delete(instanceId);
    }
  }

  /** True when this turn has already settled.  A terminal event with no
   * turnId cannot be correlated, so it is always let through — the check
   * never guesses. */
  private isDuplicateTerminal(event: RuntimeEvent): boolean {
    if (event.type !== "turn.completed" || !event.turnId) return false;
    const key = `${event.threadId}:${event.turnId}`;
    if (this.settledTurns.has(key)) return true;
    this.settledTurns.add(key);
    if (this.settledTurns.size > SETTLED_TURN_MEMORY) {
      const oldest = this.settledTurns.values().next();
      if (!oldest.done) this.settledTurns.delete(oldest.value);
    }
    return false;
  }

  /** The event without its `io` capture, after the capture has gone to the
   * side store.  `io` is capture-only (contracts.ts `RuntimeEventBase.io`):
   * whole tool results are exactly what the event log's per-string cap and the
   * wire were built to keep off their paths, so it is stripped here whether or
   * not a store is attached.
   *
   * A tool step on an HTTP engine already carries its full JSON `arguments` on
   * the event itself, so the input is derived from those when the driver did
   * not attach a capture — the settled arguments on `item.completed` replace
   * the first fragment `item.started` may have held. */
  private routeIo(event: RuntimeEvent): RuntimeEvent {
    let io = event.io;
    let clean = event;
    if (io !== undefined) {
      const { io: _io, ...rest } = event;
      clean = rest as RuntimeEvent;
    }
    if (!this.itemIo || !event.itemId) return clean;
    if (
      io?.input === undefined &&
      (clean.type === "item.started" || (clean.type === "item.completed" && clean.itemType === "tool")) &&
      typeof clean.arguments === "string"
    ) {
      // The chat-completions loop puts the same settled string on a step's
      // `item.started` and its `item.completed`; filing it twice would write two
      // copies of up to 32 KB and run the redaction twice.  Only a CHANGED
      // string (a streamed first fragment, settled when the step completes) is
      // worth a second record.
      const key = `${event.threadId}:${event.itemId}`;
      const signature = textSignature(clean.arguments);
      const unchanged = this.announcedArguments.get(key) === signature;
      if (clean.type === "item.completed") {
        this.announcedArguments.delete(key);
      } else {
        this.announcedArguments.delete(key);
        this.announcedArguments.set(key, signature);
        while (this.announcedArguments.size > ANNOUNCED_ARGUMENTS_MEMORY) {
          this.announcedArguments.delete(this.announcedArguments.keys().next().value!);
        }
      }
      if (!unchanged) {
        const derived = captureInput(clean.arguments).io;
        if (derived) io = { ...io, ...derived };
      }
    }
    if (io !== undefined && (io.input || io.output || io.text)) {
      try {
        this.itemIo.record(event.threadId, { itemId: event.itemId, turnId: event.turnId, at: event.createdAt, io });
      } catch (e) {
        // the store is a convenience; it must never cost an event its delivery
        console.error("bus: item I/O sink threw", e);
      }
    }
    return clean;
  }

  publish(incoming: RuntimeEvent) {
    const event = this.routeIo(incoming);
    // Two destinations, and only one of them is ever redacted.  Live
    // subscribers — the SSE fan-out, the inspector, the server-side message
    // folder — have always received the event object itself, whole; the
    // redacted copy exists because the canonical log is a file people paste
    // into bug reports.  That asymmetry is what makes the log entry safe to
    // CUT as well as scrub: eliding the tail of a multi-megabyte tool result
    // costs a reader the end of one record and costs a subscriber nothing,
    // and it is the difference between bounded work per event and eight
    // global regexes over however many megabytes a tool just read.
    // Skip disk-teeing `content.delta` chunks: they account for ~75% of raw log
    // bytes, are superseded by the settled `item.completed` record, and are
    // already filtered out on every log reader (`thread-events.ts`). Live
    // subscribers still receive every delta unmodified below.
    if (event.type !== "content.delta") {
      const pendingWarning = this.pendingLogWarnings.get(event.threadId);
      const carriesWarning = pendingWarning !== undefined && !this.warningsInFlight.has(event.threadId);
      const persistedEvents = carriesWarning ? [pendingWarning, event] : [event];
      const line = persistedEvents.map((entry) => JSON.stringify(redactSecretsForLog(entry))).join("\n") + "\n";
      if (carriesWarning) this.warningsInFlight.add(event.threadId);
      // Queued, never written here.  The bus publishes on the harness's only
      // thread; an `appendFileSync` of a 5 MB record used to hold every other
      // bot's turn, the SSE fan-out and `/api/health` behind it.  The queue is
      // bounded and drops its oldest entries rather than growing or blocking,
      // and the marker below is how a reader learns a record went missing.
      // Rotation at EVENTS_LOG_MAX_BYTES still happens inside the write, and
      // the injected writer is still the one that touches disk, so a test that
      // fails the write fails it exactly where it used to.
      this.writes.enqueue(join(EVENTS_DIR, `${event.threadId}.ndjson`), line, { event, carriesWarning });
    }
    this.deliver(event);
  }

  /** Everything queued has reached disk, or failed trying.  Shutdown awaits
   * this so a SIGTERM does not take the tail of every live thread's log with
   * it — the write is off the publish path now, not optional. */
  async flush(): Promise<void> {
    await this.writes.flush();
  }

  /** Queue depth and the cumulative drop count, for tests and for anyone
   * wiring the tee into a health endpoint later. */
  teeStats(): AppendQueueStats {
    return this.writes.stats();
  }

  /** Record that the canonical log for this thread has a hole in it — a write
   * that failed, or an entry dropped under pressure — and say so exactly once
   * per outage.
   *
   * Never feed the warning back through publish(): that would re-enter the
   * same failing write and recurse.  It is delivered live once, and persisted
   * ahead of the first event that reaches disk after recovery, so the log
   * itself carries the gap rather than quietly closing over it. */
  private noteLogGap(event: RuntimeEvent, error: unknown): void {
    if (this.pendingLogWarnings.has(event.threadId)) return;
    const warning: RuntimeEvent = {
      eventId: newId(),
      provider: event.provider,
      providerInstanceId: event.providerInstanceId,
      threadId: event.threadId,
      createdAt: new Date().toISOString(),
      turnId: event.turnId,
      type: "runtime.error",
      message: INCOMPLETE_LOG_MESSAGE,
      raw: { source: "botfleet.event-log", payload: { kind: error === undefined ? "dropped" : "write-failed" } },
    };
    this.pendingLogWarnings.set(event.threadId, warning);
    // A drop is already counted in the queue's own summary line; only a write
    // failure carries an error worth printing here.
    if (error !== undefined) console.error("bus: canonical event log write failed", error);
    this.deliver(warning);
  }

  private deliver(event: RuntimeEvent) {
    for (const listener of [...this.listeners]) {
      try {
        listener(event);
      } catch (e) {
        console.error("bus: listener threw", e);
      }
    }
  }

  subscribe(listener: RuntimeEventListener): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  detachAll() {
    for (const unsub of this.unsubscribes.values()) unsub();
    this.unsubscribes.clear();
  }
}
