import {
  boundStalePromptSnapshots,
  parseRoutineRunRetentionDays,
  retainRoutineRuns,
  ROUTINE_RUN_TERMINAL_SAFETY_CAP,
  routineRunRetentionMaxAgeMs,
} from "../shared/routine-retention.ts";
import type { BotDispatchState } from "../shared/bot-profile.ts";
import { ROUTINE_ATTENTION_STATUSES } from "../shared/routine-outcomes.ts";
import { randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { z } from "zod";

import { writeFileAtomic } from "./atomic.ts";
import { DATA_DIR } from "./config.ts";
import type { RuntimeEvent } from "./contracts.ts";
import type { JsonValue } from "./schema.ts";
import { loadGuarded, logRefusedSave, type Interpreted } from "./store-guard.ts";
import type { RoutineRequestOperation } from "../shared/routine-request.ts";
import {
  allowsMultipleBotThreads,
  automationLaneTitle,
  parseConversationMode,
  type ConversationMode,
} from "../shared/conversation-mode.ts";
import { foldPrompts, gapEndsAt, withinGap } from "./trigger-gap.ts";
import { routineFailureCode, routineFailurePhase, type RoutineOutcomeCode, type RoutineFailurePhase } from "../shared/routine-outcomes.ts";
import { BOT_OFF_SKIPPED } from "../shared/bot-power.ts";
import { canonicalTimeZone, nextZonedOccurrence } from "../shared/time-zone.ts";
import { normalizeRunOn, type RoutineRunOn } from "../shared/run-on.ts";
import { sanitizeToolPolicy, type ToolPolicy } from "./tool-policy.ts";
import { redactSecretsInText } from "./redact.ts";
import {
  isRoutineMonitorSlug,
  legacyRoutineMonitorSlug,
  stableRoutineMonitorSlug,
} from "./routine-monitor-slug.ts";

export type RoutineSchedule =
  | { type: "once"; at: number }
  | { type: "daily"; time: string; weekdays: number[]; timeZone?: string };

/** `cloud` runs the agent itself inside the bot's Box VM. `bot` keeps
 * using the provider selected on this BotFleet setup and only borrows its
 * configured computer tools, if any. */
export type { RoutineRunOn } from "../shared/run-on.ts";

export type RoutineRunTrigger = "schedule" | "manual" | "webhook" | "resource" | "delegation" | "imessage";

/** Bucket numeric telemetry in hold reasons so load drift does not rewrite state. */
function holdReasonBucket(reason: string): string {
  return reason.replace(/\d+(?:\.\d+)?/g, "#");
}

/** Dedup key for hold-reason publishes.  Failure counts stay exact; telemetry buckets. */
function holdReasonDedupKey(reason: string): string {
  if (reason.includes(" times in a row")) return reason;
  return holdReasonBucket(reason);
}

/** One shared task per bot for incoming events, one for calendar work. */
export type AutomationLane = "trigger" | "schedule";

export function automationLane(source?: RoutineRunTrigger): AutomationLane {
  return source === "webhook" || source === "resource" ? "trigger" : "schedule";
}

export const AUTOMATION_LANE_TITLE: Record<AutomationLane, string> = {
  trigger: "Triggers",
  schedule: "Routines",
};

/** Which conversation a run belongs in — the identity of the thing that
 * fired it, not the kind of thing it is.
 *
 * A lane put every webhook in one "Webhooks" thread and every schedule in
 * one "Schedules" thread, which is better than a thread per firing but still
 * mixes unrelated work: an uptime alert and a Sentry incident are not the
 * same conversation.  Keying on the webhook, the resource trigger, or the
 * routine gives each one a thread that accumulates — "UptimeRobot Outage &
 * Issue Alerts" is one conversation with a history, the way a person reading
 * it expects.
 *
 * Manual runs share the routine's thread deliberately: "Run now" is the same
 * work as the schedule, done impatiently. */

/** Prompt stamp for a delivery that replaced earlier busy-deferred ones. */
export const BUSY_DEFER_NOTE =
  "[Earlier deliveries for this trigger while the bot was busy were superseded by this latest one.]";

export function busyDeferPrompt(prompt: string): string {
  const trimmed = prompt.trimEnd();
  if (trimmed.endsWith(BUSY_DEFER_NOTE)) return trimmed;
  return `${trimmed}\n\n${BUSY_DEFER_NOTE}`;
}

export function automationThreadKey(run: {
  routineId: string;
  webhookId?: string;
  triggerSource?: RoutineRunTrigger;
}): string {
  if (run.triggerSource === "webhook" && run.webhookId) return `webhook:${run.webhookId}`;
  return `routine:${run.routineId}`;
}

export type RoutineRunStatus =
  | "queued"
  | "running"
  | "waiting"
  | "completed"
  | "failed"
  | "cancelled"
  | "missed";

export const selectedRunCancellationSchema = z.strictObject({
  expectedRun: z.strictObject({
    id: z.string().regex(/^[\w-]{1,128}$/),
    botId: z.string().min(1).max(128),
    routineId: z.string().min(1).max(512),
    createdAt: z.number().finite(),
    scheduledFor: z.number().finite(),
    runOn: z.enum(["bot", "cloud"]),
    status: z.enum(["queued", "running", "waiting"]),
    threadId: z.string().min(1).max(512).optional(),
    startedAt: z.number().finite().optional(),
  }),
});
export type SelectedRunCancellation = z.infer<typeof selectedRunCancellationSchema>;

export function matchesSelectedRun(run: RoutineRun, { expectedRun }: SelectedRunCancellation): boolean {
  return run.id === expectedRun.id && run.botId === expectedRun.botId && run.routineId === expectedRun.routineId &&
    run.createdAt === expectedRun.createdAt && run.scheduledFor === expectedRun.scheduledFor &&
    run.runOn === expectedRun.runOn && run.status === expectedRun.status &&
    run.threadId === expectedRun.threadId && run.startedAt === expectedRun.startedAt;
}

export interface Routine {
  id: string;
  name: string;
  prompt: string;
  botId: string;
  runOn: RoutineRunOn;
  enabled: boolean;
  schedule: RoutineSchedule;
  /** Whether a daily schedule's client-facing timezone was stored with the
   * recurrence or supplied from the current harness for display only. */
  scheduleTimeZoneSource?: "stored" | "host";
  durationMinutes: number;
  /** When true, each wake runs on a fresh thread with no transcript replay;
   *  the owner automation thread receives one summary message. */
  oneShotWake?: boolean;
  /** The commands and files this routine's turns may touch
   *  (server/tool-policy.ts).  Absent: an ordinary routine turn. */
  toolPolicy?: ToolPolicy;
  /** Sentry Crons monitor this routine checks in to.  Set once and kept
   *  across renames so a new title cannot mint a second monitor. */
  sentryMonitorSlug?: string;
  nextRunAt: number | null;
  createdAt: number;
  updatedAt: number;
}

export interface RoutineRun {
  id: string;
  routineId: string;
  routineName: string;
  /** Snapshot of the work as dispatched, so an edited definition cannot
   * rewrite what a run actually did.  Kept in full on active runs and on the
   * newest settled runs; older settled runs keep a bounded copy of it (see
   * boundStalePromptSnapshots), because these snapshots were 94% of a 35 MB
   * routines.json. */
  prompt?: string;
  durationMinutes?: number;
  /** Snapshot of the routine's command allowlist as queued, kept beside the
   *  prompt snapshot so a run whose routine was deleted or edited meanwhile
   *  can never dispatch its prompt without the allowlist it was queued with. */
  toolPolicy?: ToolPolicy;
  botId: string;
  runOn: RoutineRunOn;
  scheduledFor: number;
  status: RoutineRunStatus;
  manual: boolean;
  /** Why this receipt exists. Kept optional so version-1 files migrate in place. */
  triggerSource?: RoutineRunTrigger;
  webhookId?: string;
  deliveryId?: string;
  threadId?: string;
  /** Automation home thread for a one-shot wake; `threadId` is the ephemeral
   *  workspace while the run is in flight. */
  ownerThreadId?: string;
  startedAt?: number;
  finishedAt?: number;
  output?: string;
  error?: string;
  cost?: number | null;
  denials?: string[];
  createdAt: number;
  seenAt?: number;
  coalescedInto?: string;
  outcomeCode?: RoutineOutcomeCode;
  failurePhase?: RoutineFailurePhase;
  /** Set when the failure that ended this run was a SETUP failure — the engine
   *  could not start (CLI absent, not executable, needs an interactive login).
   *  That is a fact about the ENGINE, not about this run's work, and it is what
   *  tells the doomed-dispatch breaker that the next tick will fail the same
   *  way.  Carried on the run so it survives from the `runtime.error` to the
   *  `turn.completed` that closes it. */
  setupFailed?: boolean;
  /** Why this run is sitting QUEUED instead of dispatching.  Set when
   *  `canStart` refuses (see `dispatchHoldReason`) and when a hot host
   *  defers a webhook.  Cleared on dispatch and on any skip that is not
   *  itself a hold. */
  holdReason?: string;
  /** When this webhook was first parked on a hot host; the max deferral age
   *  is measured from here, not from `createdAt`. */
  hotDeferredAt?: number;
  engineId?: string;
  driver?: string;
  model?: string;
  /** The Sentry Crons check-in this run opened, so its terminal status can
   *  close the same one.  Only set for a genuine "schedule" trigger on a
   *  recurring routine — see `checkInStart`/`checkInFinish`. */
  sentryCheckInId?: string;
  /** Monitor slug copied from the routine when the run was created, so the
   *  start and finish check-ins stay on one monitor if the routine is
   *  renamed while the run is in flight. */
  sentryMonitorSlug?: string;
  /** A terminal check-in close queued or in flight, persisted across restarts
   *  so a crashed or dropped delivery can be reconciled on server boot.
   *  Cleared once Sentry confirms receipt. */
  pendingClose?: RoutineRunPendingClose;
}

export interface RoutineRunPendingClose {
  status: "ok" | "error";
  attempts: number;
  checkInId: string;
}

interface SeenRunsResult { acknowledged: number; runs: RoutineRun[] }

export interface RoutineRequestReceipt {
  requestId: string;
  messageId: string;
  botId: string;
  threadId: string;
  action: RoutineRequestOperation["action"];
  fingerprintVersion: 1;
  /** SHA-256 of the strict normalized operation carried by the card. */
  fingerprint: string;
  resultId: string;
  appliedAt: number;
}

export interface RoutineRequestCommit {
  requestId: string;
  messageId: string;
  botId: string;
  threadId: string;
  action: RoutineRequestOperation["action"];
  fingerprintVersion: 1;
  fingerprint: string;
}

type RoutineRequestCommitFor<Action extends RoutineRequestOperation["action"]> =
  Omit<RoutineRequestCommit, "action"> & { action: Action };

export interface RoutineInput {
  name: string;
  prompt: string;
  botId: string;
  runOn?: RoutineRunOn;
  enabled?: boolean;
  schedule: RoutineSchedule;
  scheduleTimeZoneSource?: "stored" | "host";
  durationMinutes?: number;
  oneShotWake?: boolean;
  /** A command allowlist, or null to remove one (update only). */
  toolPolicy?: JsonValue | ToolPolicy | null;
}

interface RoutineFile {
  version: 1;
  routines: Routine[];
  runs: RoutineRun[];
  /** Durable commit receipts for cross-file confirmation recovery. */
  routineRequestReceipts?: RoutineRequestReceipt[];
  /** Legacy manual bot snoozes written by builds before Stop became
   * turn-scoped (docs/decisions/2026-11-23-stop-is-this-turn.md).  Read so an
   * old file still parses; never restored and never written. */
  botSnoozes?: Record<string, number | null>;
}

/** The least routines.json must be before the manager can read it: an object whose routines and runs,
 * when present, are lists of objects that have an id.  Receipts and snoozes keep their own lenient
 * handling below, as they always had; a stricter test here would set aside a file an older build wrote. */
const routineFileSchema = z.looseObject({ routines: z.array(z.unknown()).optional(), runs: z.array(z.unknown()).optional() });
const routineEntrySchema = z.looseObject({ id: z.string().min(1) });
/** The two fields the legacy monitor slug reads, parsed at the disk boundary.
 * routineEntrySchema only requires an id, so a hand-edited or half-written
 * routines.json can carry a routine with no name, or a run with no routineName
 * or routineId.  Those slug as "routine" and "0" instead of throwing inside the
 * constructor and failing the boot. */
export const legacySlugSourceSchema = z.object({
  routineId: z.string().catch(""),
  routineName: z.string().catch(""),
});
export type LegacySlugSource = z.infer<typeof legacySlugSourceSchema>;
/** The legacy slug a run opened, or undefined when the run no longer carries
 * a usable routineId and routineName.  Without them the formula falls back to
 * placeholders ("routine", "0") and would name a monitor no run ever opened,
 * such as botfleet-routine-0, so there is nothing safe to release. */
function legacyRunMonitorSlug(run: Pick<RoutineRun, "routineId" | "routineName">): string | undefined {
  const source: LegacySlugSource = legacySlugSourceSchema.parse(run);
  return source.routineId && source.routineName ? legacyRoutineMonitorSlug(source) : undefined;
}
/** A stored monitor slug read from disk; anything that is not a string is
 * treated as absent and re-derived from the legacy formula. */
const storedMonitorSlugSchema = z.string().catch("");
const isRoutineFile = (candidate: JsonValue): candidate is JsonValue & Partial<RoutineFile> =>
  routineFileSchema.safeParse(candidate).success;

function interpretRoutineFile(parsed: JsonValue): Interpreted<Partial<RoutineFile>> {
  if (!isRoutineFile(parsed)) return { ok: false, reason: "it does not hold a routines file" };
  const routines = (parsed.routines ?? []).filter((entry) => routineEntrySchema.safeParse(entry).success);
  const runs = (parsed.runs ?? []).filter((entry) => routineEntrySchema.safeParse(entry).success);
  const found = (parsed.routines?.length ?? 0) + (parsed.runs?.length ?? 0);
  const usable = routines.length + runs.length;
  if (found > 0 && usable === 0) return { ok: false, reason: `none of its ${found} entries is a usable routine or run` };
  // Everything else in the file is carried through untouched: when entries are left out, this value
  // is what store-guard writes back over routines.json, and it must lose only those entries.
  const whole: Partial<RoutineFile> = parsed;
  return { ok: true, value: { ...whole, routines, runs }, omitted: found - usable };
}

export type RoutineRequestOwner = Pick<RoutineRequestReceipt, "requestId" | "messageId" | "botId" | "threadId">;

function routineRequestOwnerKey(owner: RoutineRequestOwner): string {
  return JSON.stringify([owner.requestId, owner.messageId, owner.botId, owner.threadId]);
}

export interface RoutineManagerOptions {
  /** Preserve interrupted evidence and refuse startup recovery in a bridge. */
  passive?: boolean;
  file?: string;
  now?: () => number;
  /** Keyed frames only: every payload on this bus is `{ kind, … }`, which
   * is what lets the server number and replay them. */
  emit?: (payload: Record<string, unknown>) => void;
  botState: (botId: string) => BotDispatchState;
  /** Synchronous admission fence used during an update boundary. */
  admit?: () => boolean;
  /** Why a new webhook wake should wait, or null when the host can take it.
   *  The string is the hold reason ("Host is busy (load X per core, swap
   *  Y%)").  Absent never sheds, so tests and older wiring keep dispatching.
   *  Resource, schedule, and manual runs are not asked, a run that is
   *  already going is not asked, and a person's turn never reaches this. */
  hostHot?: () => string | null;
  /** How long a queued webhook may wait on `hostHot` before it dispatches
   *  anyway.  Measured from the tick that first parked it on the host, not
   *  from `createdAt`, so time already spent on a busy bot or a dead engine
   *  does not eat the window.  Absent uses `DEFAULT_WEBHOOK_HOT_DEFER_MS`
   *  (20 minutes).  Read on each tick so a live config refresh applies
   *  without rebuilding the scheduler. */
  webhookHotDeferMaxMs?: () => number;
  /** One-line operational log.  Absent writes with `console.log`. */
  log?: (line: string) => void;
  /** When a queued run can never succeed on the bot's engine for this prompt
   *  (capability gate `refuse`), settle it as skipped instead of holding forever. */
  incapableRun?: (run: RoutineRun) => { reason: string } | undefined;
  /** Per-run readiness gate.  False leaves the durable run queued; callers
   * invoke tick() again when the missing runtime prerequisite arrives. */
  canStart?: (botId: string, threadId: string | undefined, runOn: RoutineRunOn) => boolean;
  /** Why this bot's work is being held, for a run that stays QUEUED rather
   *  than being dispatched or failed.  Optional: without it a held run says
   *  only that its engine is unavailable, which is true and useless. */
  dispatchHoldReason?: (botId: string, threadId: string | undefined, runOn: RoutineRunOn) => string | undefined;
  /** Minutes this run's trigger must stay quiet after it activates.  Absent
   * or 0 runs every delivery as it lands. */
  minGapMinutes?: (run: RoutineRun) => number | undefined;
  /** Live workspace layout.  Absent keeps the historical lane behavior so
   * existing tests (and an older harness wiring) still mint Triggers /
   * Routines tasks. */
  conversationMode?: () => ConversationMode;
  /** The bot's one conversation.  Used in simple mode so automation does
   * not mint extra tasks. */
  defaultThread?: (botId: string) => string | undefined;
  createTask: (
    botId: string,
    title: string,
    activate?: boolean,
    automationKey?: string,
  ) => { threadId: string } | null;
  /** Switch the bot's live chat to this thread (webhook deliveries). */
  activateTask?: (botId: string, threadId: string) => void;
  /** True when this bot still has a task for `threadId`. Used so a later
   * scheduled run of the same routine can keep writing in the previous thread
   * instead of minting a new one every tick. */
  taskExists?: (botId: string, threadId: string) => boolean;
  /** Durable lookup by `automationThreadKey`, independent of run history. */
  taskForKey?: (botId: string, automationKey: string) => string | undefined;
  stampKey?: (botId: string, threadId: string, automationKey: string) => void;
  /** Size of a task used to decide forever-thread rollover.  Absent disables
   * rollover (tests that omit it keep the historical reuse-only behavior). */
  automationThreadSize?: (botId: string, threadId: string) => { turns: number; messages: number };
  /** True when the thread should be replaced under the same automationKey
   * before the next wake starts.  See `server/automation-rollover.ts`. */
  shouldRolloverAutomation?: (
    botId: string,
    threadId: string,
    size: { turns: number; messages: number },
  ) => boolean;
  /** Move `automationKey` onto a fresh task; return its threadId.  Called
   * only between turns (bot is not busy) at admission time. */
  rolloverAutomationTask?: (
    botId: string,
    automationKey: string,
    title: string,
    activate: boolean,
  ) => { threadId: string } | null;
  /** True when this run should use a fresh ephemeral workspace (see
   *  `server/ephemeral-dispatch.ts`). */
  oneShotWakeForRun?: (run: RoutineRun) => boolean;
  /** Post the one-shot summary onto the owner automation thread. */
  deliverEphemeralResult?: (input: {
    ownerThreadId: string;
    ephemeralThreadId: string;
    run: RoutineRun;
    ok: boolean;
    output?: string;
    error?: string;
  }) => void;
  startTurn: (
    botId: string,
    threadId: string,
    prompt: string,
    runOn: RoutineRunOn,
    triggerSource: RoutineRunTrigger,
    onDispatchError: (message: string) => void,
    turnOpts?: { ephemeralDispatch?: boolean; toolPolicy?: ToolPolicy; routineRunId?: string },
  ) => Promise<void>;
  interruptTurn?: (botId: string, threadId: string, runOn: RoutineRunOn) => Promise<void>;
  onRunFailed?: (run: RoutineRun) => void;
  /** Open a Sentry Crons check-in for a run that is genuinely on a
   *  recurring schedule (triggerSource === "schedule").  Returns an id to
   *  close later, or undefined when there is nothing to check in (Sentry
   *  off, or a one-off routine with no recurrence to watch). */
  checkInStart?: (run: RoutineRun, routine: Routine) => string | undefined;
  /** Close a check-in `checkInStart` opened.  Optional `onSettled` callback
   *  notifies when delivery was confirmed (or failed after all retries). */
  checkInFinish?: (
    run: RoutineRun,
    checkInId: string,
    ok: boolean,
    onSettled?: (delivered: boolean) => void,
  ) => void;
  /** Stop a Sentry monitor that is no longer this routine's live schedule.
   *  Called for a rename's previous slug, a paused or deleted daily routine,
   *  and a slug found on an old run that no current routine still owns. */
  releaseMonitor?: (slug: string) => void;
  /** Is this run's turn still in flight on the harness? Consulted by the
   * periodic sweep for runs stuck in running/waiting: the completion path
   * settles a run on `turn.completed`, but a harness path that settles the
   * bot without one (a stall, a provider reload, a crash) must not leave the
   * receipt `running` forever — that also holds a slot against the webhook
   * and resource-trigger pending caps until the app restarts. */
  turnLive?: (run: RoutineRun) => boolean;
  /** Effective host timezone exposed for legacy recurrences that predate an
   * explicit schedule zone.  Their stored and execution semantics stay local. */
  timeZone?: () => string;
}

const ALL_DAYS = [0, 1, 2, 3, 4, 5, 6];
const CATCH_UP_MS = 12 * 60 * 60_000;
/** A webhook shed for a hot host dispatches anyway after this long, so a
 *  Mac that stays hot cannot park the receipt for hours.  The harness
 *  overrides it with `jobs.webhookHotDeferMinutes` when that knob is set. */
export const DEFAULT_WEBHOOK_HOT_DEFER_MINUTES = 20;
export const DEFAULT_WEBHOOK_HOT_DEFER_MS = DEFAULT_WEBHOOK_HOT_DEFER_MINUTES * 60_000;
/** Terminal history window; override with `BOTFLEET_ROUTINE_RUN_RETENTION_DAYS` (days, default 7). */
const ROUTINE_RUN_RETENTION_DAYS = parseRoutineRunRetentionDays(process.env.BOTFLEET_ROUTINE_RUN_RETENTION_DAYS);
const ROUTINE_RUN_RETENTION_MS = routineRunRetentionMaxAgeMs(ROUTINE_RUN_RETENTION_DAYS);
/** What acknowledging the backlog is allowed to clear — see markAllSeen. */
const ATTENTION_STATUSES: ReadonlySet<RoutineRunStatus> = new Set(ROUTINE_ATTENTION_STATUSES);
/** Settled runs that keep their full prompt snapshot.  A webhook run's
 * snapshot carries its whole payload, so 2,000 of them made routines.json
 * 35 MB and turned every save() below into a multi-second main-thread stall
 * (the always-on harness stopped answering health checks under memory
 * pressure).  Older settled runs keep a bounded snapshot — see
 * boundStalePromptSnapshots for exactly what survives. */
const PROMPT_SNAPSHOT_LIMIT = 100;
/** How long a burst of save() calls (every run-state transition can fire
 * several) coalesces into one atomic write. Trailing-edge: the timer is set
 * once per burst, not reset per call, so sustained activity still flushes on
 * a bounded cadence instead of being starved. */
const SAVE_DEBOUNCE_MS = 250;
/** A run is marked running just before its turn is dispatched; give the
 * dispatch this long to mark the bot busy before the sweep may call it an
 * orphan. */
const ORPHAN_GRACE_MS = 30_000;
const ROUTINE_REQUEST_ACTIONS = new Set<RoutineRequestOperation["action"]>([
  "create",
  "update",
  "pause",
  "resume",
  "run_now",
  "delete",
]);

function isRoutineRequestAction(value: unknown): value is RoutineRequestOperation["action"] {
  return typeof value === "string" && ROUTINE_REQUEST_ACTIONS.has(value as RoutineRequestOperation["action"]);
}

function cleanDays(days: unknown): number[] {
  if (!Array.isArray(days)) return ALL_DAYS;
  const out = [...new Set(days.filter((d): d is number => Number.isInteger(d) && d >= 0 && d <= 6))].sort();
  return out.length ? out : ALL_DAYS;
}

function cleanSchedule(schedule: RoutineSchedule): RoutineSchedule {
  if (schedule?.type === "once") {
    const at = Number(schedule.at);
    if (!Number.isFinite(at)) throw new Error("Choose a valid date and time");
    return { type: "once", at };
  }
  if (schedule?.type === "daily") {
    const time = String(schedule.time ?? "");
    if (!/^([01]\d|2[0-3]):[0-5]\d$/.test(time)) throw new Error("Time must use HH:MM");
    const rawTimeZone = typeof schedule.timeZone === "string" ? schedule.timeZone.trim() : "";
    const timeZone = rawTimeZone ? canonicalTimeZone(rawTimeZone) : null;
    if (rawTimeZone && !timeZone) throw new Error("Choose a valid timezone");
    return { type: "daily", time, weekdays: cleanDays(schedule.weekdays), ...(timeZone ? { timeZone } : {}) };
  }
  throw new Error("Choose a supported schedule");
}

/** Next wall-clock occurrence in this computer's timezone, strictly after `after`. */
export function nextOccurrence(schedule: RoutineSchedule, after: number): number | null {
  if (schedule.type === "once") return schedule.at > after ? schedule.at : null;
  if (schedule.timeZone) return nextZonedOccurrence(schedule, after, schedule.timeZone);
  const [hour, minute] = schedule.time.split(":").map(Number);
  const weekdays = new Set(cleanDays(schedule.weekdays));
  for (let offset = 0; offset <= 8; offset++) {
    const d = new Date(after);
    d.setDate(d.getDate() + offset);
    d.setHours(hour, minute, 0, 0);
    if (d.getTime() > after && weekdays.has(d.getDay())) return d.getTime();
  }
  return null;
}

function sanitizeInput(input: RoutineInput): Omit<Routine, "id" | "createdAt" | "updatedAt" | "nextRunAt"> {
  const name = String(input.name ?? "").trim().slice(0, 80);
  const prompt = String(input.prompt ?? "").trim().slice(0, 20_000);
  const botId = String(input.botId ?? "").trim();
  if (!name) throw new Error("Give the routine a name");
  if (!prompt) throw new Error("Tell the Bot what to do");
  if (!botId) throw new Error("Choose a Bot");
  const runOn = normalizeRunOn(input.runOn);
  if (input.runOn != null && input.runOn !== "bot" && input.runOn !== "cloud" && input.runOn !== "maus") {
    throw new Error("Choose where this routine runs");
  }
  const schedule = input.schedule.type === "daily" && input.scheduleTimeZoneSource === "host"
    ? { type: "daily" as const, time: input.schedule.time, weekdays: input.schedule.weekdays }
    : input.schedule;
  const toolPolicy = sanitizeToolPolicy(input.toolPolicy);
  // Only a run on the bot's own engine can be held to an allowlist:  a cloud
  // or Maus run executes somewhere BotFleet does not answer the engine's asks.
  if (toolPolicy && runOn !== "bot") throw new Error("A routine with a command allowlist must run on the bot");
  return {
    name,
    prompt,
    botId,
    runOn,
    enabled: input.enabled !== false,
    schedule: cleanSchedule(schedule),
    durationMinutes: Math.min(240, Math.max(15, Math.round(Number(input.durationMinutes) || 30))),
    ...(input.oneShotWake === true ? { oneShotWake: true } : {}),
    // undefined when there is none:  update() deletes the key then
    toolPolicy,
  };
}

export class RoutineManager {
  private readonly file: string;
  private readonly now: () => number;
  private readonly options: RoutineManagerOptions;
  private routines: Routine[] = [];
  private runs: RoutineRun[] = [];
  private routineRequestReceipts: RoutineRequestReceipt[] = [];
  private timer: ReturnType<typeof setInterval> | null = null;
  private ticking = false;
  /** Coalesces bursts of save() calls (every run-state transition, every
   * markRunSeen) into one atomic write instead of one per call — a save at
   * today's size costs about 45 ms of blocked loop. Fires a fixed delay
   * after the first dirty call in a burst rather than resetting per call,
   * so sustained activity still flushes on a bounded cadence. */
  private saveTimer: ReturnType<typeof setTimeout> | null = null;
  private dirty = false;
  /** True when routines.json could not be read or moved aside, so saving would destroy the only
   * copy of it.  Logged and shown; the one case in which this manager stops saving. */
  private writesRefused = false;
  private readonly passive: boolean;
  /** When each trigger last STARTED, keyed by `automationThreadKey`.
   *
   * In memory only: a gap is a rate limit on waking a bot, and after a
   * restart the right thing is to run the next delivery rather than hold it
   * for a quiet period nobody remembers asking for. */
  private readonly lastStartedByKey = new Map<string, number>();
  /** A one-shot timer for the moment a gap closes, so a batch that arrived
   * during the quiet period does not sit until the next periodic tick. */
  private gapWake: ReturnType<typeof setTimeout> | null = null;
  private gapWakeAt = 0;
  /** Coarse hold-reason signatures already persisted and broadcast. */
  private readonly publishedHoldBuckets = new Map<string, string>();
  /** Deliveries dropped because the bot was off (BF-2462). In-memory
   * only: counting them must not rewrite routines.json. */
  private skippedDeliveryTotal = 0;
  private readonly skippedDeliveriesByTrigger = new Map<string, number>();

  /** BF-2462: a webhook/resource delivery for an Off bot will never
   * run, so do not persist a run (or its prompt copy) for it. Persisting
   * ~1,970 instant cancelled rows rewrote all of routines.json with fsync
   * per delivery and evicted real history. Return a transient receipt so
   * callers still get 202 + status/outcomeCode, bump a counter, and store
   * no prompt copy. */
  private skippedDelivery(input: {
    routineId: string;
    routineName: string;
    botId: string;
    runOn: RoutineRunOn;
    receivedAt: number;
    off: boolean;
    triggerSource: "webhook" | "resource";
    webhookId: string;
    deliveryId: string;
  }): RoutineRun {
    this.skippedDeliveryTotal += 1;
    const key = `${input.triggerSource}:${input.webhookId}`;
    this.skippedDeliveriesByTrigger.set(key, (this.skippedDeliveriesByTrigger.get(key) ?? 0) + 1);
    return {
      id: randomUUID(),
      routineId: input.routineId,
      routineName: input.routineName,
      prompt: "",
      botId: input.botId,
      runOn: input.runOn,
      scheduledFor: input.receivedAt,
      status: "cancelled",
      outcomeCode: input.off ? "bot_off" : "cancelled",
      failurePhase: "lifecycle",
      error: input.off ? BOT_OFF_SKIPPED : undefined,
      finishedAt: this.now(),
      manual: false,
      triggerSource: input.triggerSource,
      webhookId: input.webhookId,
      deliveryId: input.deliveryId,
      createdAt: this.now(),
    };
  }

  skippedDeliveryCount(triggerId?: string, triggerSource?: "webhook" | "resource"): number {
    if (!triggerId) return this.skippedDeliveryTotal;
    if (triggerSource) return this.skippedDeliveriesByTrigger.get(`${triggerSource}:${triggerId}`) ?? 0;
    return (
      (this.skippedDeliveriesByTrigger.get(`webhook:${triggerId}`) ?? 0) +
      (this.skippedDeliveriesByTrigger.get(`resource:${triggerId}`) ?? 0)
    );
  }

  constructor(options: RoutineManagerOptions) {
    this.passive = options.passive === true;
    this.options = options;
    this.file = options.file ?? join(DATA_DIR, "routines.json");
    this.now = options.now ?? Date.now;
    let runOnMigrated = false;
    let slugMigrated = false;
    // A routines.json that cannot be used is moved aside, never deleted, and reported (store-guard.ts).
    // It used to read as "no routines", and the next save replaced it.
    const loaded = loadGuarded(this.file, interpretRoutineFile, this.now(), { readOnly: this.passive });
    this.writesRefused = loaded.writesRefused;
    const disk = loaded.value ?? {};
    const rawRoutines = Array.isArray(disk.routines) ? disk.routines : [];
    const rawRuns = Array.isArray(disk.runs) ? disk.runs : [];
    this.routines = rawRoutines.map((routine) => {
      const runOn = normalizeRunOn(routine.runOn);
      if ((routine as { runOn?: unknown }).runOn !== runOn) runOnMigrated = true;
      const stored = storedMonitorSlugSchema.parse(routine.sentryMonitorSlug).trim().toLowerCase();
      const sentryMonitorSlug = isRoutineMonitorSlug(stored)
        ? stored
        : legacyRoutineMonitorSlug(legacySlugSourceSchema.parse({ routineId: routine.id, routineName: routine.name }));
      if (sentryMonitorSlug !== routine.sentryMonitorSlug) slugMigrated = true;
      return { ...routine, runOn, sentryMonitorSlug };
    });
    const frozenSlugs = new Map(this.routines.map((routine) => [routine.id, routine.sentryMonitorSlug]));
    this.runs = rawRuns.map((run) => {
      const runOn = normalizeRunOn(run.runOn);
      if ((run as { runOn?: unknown }).runOn !== runOn) runOnMigrated = true;
      // A run queued before the slug was frozen carries no slug of its own,
      // so its start would fall back to the name-based legacy slug.  After a
      // rename that is a monitor the boot pass below retires, and starting
      // on it would put the live crontab back on it.  It has not opened a
      // check-in yet, so give it the routine's frozen slug instead.
      const storedRunSlug = storedMonitorSlugSchema.parse(run.sentryMonitorSlug);
      const frozen = frozenSlugs.get(run.routineId);
      if (run.status === "queued" && !run.sentryCheckInId && !isRoutineMonitorSlug(storedRunSlug) && frozen) {
        slugMigrated = true;
        return { ...run, runOn, sentryMonitorSlug: frozen };
      }
      return { ...run, runOn };
    });
    this.routineRequestReceipts = Array.isArray(disk.routineRequestReceipts)
      ? disk.routineRequestReceipts.filter((receipt): receipt is RoutineRequestReceipt =>
          typeof receipt?.requestId === "string" &&
          typeof receipt?.messageId === "string" &&
          typeof receipt?.botId === "string" &&
          typeof receipt?.threadId === "string" &&
          isRoutineRequestAction(receipt?.action) &&
          receipt?.fingerprintVersion === 1 &&
          typeof receipt?.fingerprint === "string" && /^[a-f0-9]{64}$/.test(receipt.fingerprint) &&
          typeof receipt?.resultId === "string" &&
          Number.isFinite(receipt?.appliedAt)
        )
      : [];
    // Legacy botSnoozes from a pre-turn-scoped-Stop build are deliberately
    // NOT restored: Stop no longer latches the bot, so upgrading unlatches
    // every install by itself (docs/decisions/2026-11-23-stop-is-this-turn.md).
    if (this.passive) {
      this.writesRefused = true;
      return;
    }
    // Read the history as it sits on disk before any save: save() applies the
    // run retention window, and a migration save would otherwise drop the
    // old schedule runs that name the monitors this pass has to retire.
    this.releaseStaleMonitors();
    if (runOnMigrated || slugMigrated) this.save();
    // A local process cannot still own these turns after a full restart.
    const recovered: RoutineRun[] = [];
    for (const run of this.runs) {
      if (run.status === "running" || run.status === "waiting") {
        run.status = "failed";
        run.error = "BotFleet restarted while this routine was running";
        run.outcomeCode = "runtime_restart";
        run.failurePhase = "lifecycle";
        run.finishedAt = this.now();
        recovered.push({ ...run });
      }
    }
    if (recovered.length > 0) {
      this.save();
      // Boot recovery is rare and not a hot path — flush immediately rather
      // than debounce, since onRunFailed (Sentry, etc.) assumes the failure
      // it is being told about is already durable.
      this.flushNow();
      for (const run of recovered) if (!run.coalescedInto) this.options.onRunFailed?.(run);
      // The check-in was opened by the process that died; close it here too,
      // or Sentry only learns of the failure when the monitor times out.
      // `this.options` is assigned first thing in the constructor, and the
      // server applies its Sentry settings before building this manager.
      // Pass the canonical run in this.runs so pendingClose persists to disk.
      for (const rec of recovered) {
        const canonical = this.runs.find((r) => r.id === rec.id) ?? rec;
        if (canonical.sentryCheckInId) this.closeCheckIn(canonical, canonical.sentryCheckInId, false);
      }
    }
    // Reconcile unclosed check-ins that were in-flight or pending when the
    // server stopped or crashed (skipping runs just recovered above).
    const recoveredIds = new Set(recovered.map((r) => r.id));
    for (const run of this.runs) {
      if (run.pendingClose && !recoveredIds.has(run.id) && run.status !== "running" && run.status !== "waiting") {
        const checkInId = run.pendingClose.checkInId || run.sentryCheckInId;
        if (checkInId) {
          const isOk = run.pendingClose.status === "ok";
          this.options.checkInFinish?.(run, checkInId, isOk, (delivered) => {
            this.onCheckInSettled(run.id, delivered);
          });
        }
      }
    }
  }

  /** Retire monitors that would otherwise keep reporting a missed check-in
   *  for a slug nothing still runs.  An enabled routine's own slug is never
   *  released.  A historical slug is released only when some schedule run
   *  actually opened a check-in on it, so a name that never reached Sentry
   *  does not get a monitor created just to retire it. */
  private releaseStaleMonitors(): void {
    const release = this.options.releaseMonitor;
    if (!release) return;
    const live = new Set<string>();
    for (const routine of this.routines) {
      if (routine.enabled && routine.sentryMonitorSlug) live.add(routine.sentryMonitorSlug);
    }
    const seen = new Set<string>();
    const releaseOne = (slug: string | undefined): void => {
      if (!slug || !isRoutineMonitorSlug(slug) || live.has(slug) || seen.has(slug)) return;
      seen.add(slug);
      release(slug);
    };
    for (const routine of this.routines) {
      if (routine.enabled || routine.schedule.type !== "daily") continue;
      const opened = this.runs.some((run) => run.routineId === routine.id && Boolean(run.sentryCheckInId));
      if (opened) releaseOne(routine.sentryMonitorSlug);
    }
    const known = new Set(this.routines.map((routine) => routine.id));
    for (const run of this.runs) {
      if (!run.sentryCheckInId || run.manual) continue;
      if (run.triggerSource && run.triggerSource !== "schedule") continue;
      const historical = run.sentryMonitorSlug && isRoutineMonitorSlug(run.sentryMonitorSlug)
        ? run.sentryMonitorSlug
        : legacyRunMonitorSlug(run);
      if (known.has(run.routineId) && historical === this.routines.find((routine) => routine.id === run.routineId)?.sentryMonitorSlug) {
        continue;
      }
      releaseOne(historical);
    }
  }

  listRoutines(): Routine[] {
    const effectiveTimeZone = this.options.timeZone?.();
    return this.routines.map((routine) => this.clientRoutine(routine, effectiveTimeZone));
  }

  /** The explicit zone stored for a recurrence, without the client-facing
   * effective host zone added by listRoutines.  Callers that replace a
   * legacy schedule need this distinction so its host-local behavior stays
   * host-local. */
  storedRoutineTimeZone(id: string): string | undefined {
    const schedule = this.routines.find((routine) => routine.id === id)?.schedule;
    return schedule?.type === "daily" ? schedule.timeZone : undefined;
  }

  listRuns(from?: number, to?: number): RoutineRun[] {
    return this.runs
      .filter((r) => (from == null || r.scheduledFor >= from) && (to == null || r.scheduledFor <= to))
      .sort((a, b) => b.scheduledFor - a.scheduledFor)
      .map((r) => ({ ...r }));
  }

  activeRunForBot(botId: string): RoutineRun | null {
    const run = this.runs.find(
      (candidate) => !candidate.coalescedInto && candidate.botId === botId && ["running", "waiting"].includes(candidate.status),
    );
    return run ? { ...run } : null;
  }

  /** Put a run an update cancelled back in the queue.  Only a `cancelled`
   *  run: one that is running or waiting has already been restarted by
   *  something else (a release that resumed it first), and queueing it again
   *  would run the same automation twice. */
  requeueRun(runId: string): boolean {
    if (this.passive) return false;
    const run = this.runs.find((candidate) => candidate.id === runId);
    if (run && run.status === "cancelled") {
      run.status = "queued";
      run.outcomeCode = undefined;
      run.failurePhase = undefined;
      run.finishedAt = undefined;
      this.save();
      this.emitRun(run);
      return true;
    }
    return false;
  }

  async cancelAllRunsForBot(botId: string): Promise<RoutineRun[]> {
    if (this.passive) return [];
    const cancelled: RoutineRun[] = [];
    for (const run of this.runs) {
      if (!run.coalescedInto && run.botId === botId && ["queued", "running", "waiting"].includes(run.status)) {
        this.leaveQueued(run, "cancelled");
        run.outcomeCode = "cancelled";
        run.failurePhase = "lifecycle";
        run.finishedAt = this.now();
        this.emitRun(run);
        if (run.threadId) {
          await this.options.interruptTurn?.(run.botId, run.threadId, normalizeRunOn(run.runOn)).catch(() => {});
        }
        cancelled.push({ ...run });
      }
    }
    if (cancelled.length > 0) {
      this.save();
    }
    return cancelled;
  }

  routineRequestReceipt(requestId: string): RoutineRequestReceipt | null {
    const receipt = this.routineRequestReceipts.find((candidate) => candidate.requestId === requestId);
    return receipt ? { ...receipt } : null;
  }

  /** Small startup index used to locate only transcripts that may need
   * cross-file commit recovery. Most launches have no receipts and therefore
   * do not read or cache any transcript for this feature. */
  routineRequestReceiptOwners(): RoutineRequestOwner[] {
    return this.routineRequestReceipts.map(({ requestId, messageId, botId, threadId }) => ({
      requestId,
      messageId,
      botId,
      threadId,
    }));
  }

  /** Once the transcript card is durably settled, its scheduler receipt is
   * redundant. Unsettled receipts are intentionally never count-evicted: an
   * actionable card may survive indefinitely and must retain its exact-once
   * recovery record for the same lifetime. */
  forgetRoutineRequestReceipt(request: RoutineRequestCommit): boolean {
    if (this.passive) return false;
    const receipt = this.matchingRoutineRequestReceipt(request);
    if (!receipt) return false;
    const index = this.routineRequestReceipts.indexOf(receipt);
    this.commitMutation(() => {
      this.routineRequestReceipts.splice(index, 1);
    });
    return true;
  }

  forgetRoutineRequestReceiptsForThread(threadId: string): number {
    if (this.passive) return 0;
    const kept = this.routineRequestReceipts.filter((receipt) => receipt.threadId !== threadId);
    const removed = this.routineRequestReceipts.length - kept.length;
    if (removed === 0) return 0;
    this.commitMutation(() => {
      this.routineRequestReceipts = kept;
    });
    return removed;
  }

  /** Drop only receipts whose confirmation transcript no longer exists.
   * Reachable open cards retain exact-once recovery for their full lifetime. */
  reconcileRoutineRequestReceipts(reachable: readonly RoutineRequestOwner[]): number {
    if (this.passive) return 0;
    const keys = new Set(reachable.map(routineRequestOwnerKey));
    const kept = this.routineRequestReceipts.filter((receipt) => keys.has(routineRequestOwnerKey(receipt)));
    const removed = this.routineRequestReceipts.length - kept.length;
    if (removed === 0) return 0;
    this.commitMutation(() => {
      this.routineRequestReceipts = kept;
    });
    return removed;
  }

  isActiveThread(threadId: string): boolean {
    return this.runs.some(
      (run) => run.threadId === threadId && ["running", "waiting"].includes(run.status),
    );
  }

  create(input: RoutineInput, request?: RoutineRequestCommitFor<"create">): Routine {
    if (this.passive) throw new Error("Routine manager is passive during placement rollback");
    if (request) {
      const receipt = this.matchingRoutineRequestReceipt(request);
      if (receipt) {
        const committed = this.routines.find((routine) => routine.id === receipt.resultId);
        if (committed) return { ...committed, schedule: { ...committed.schedule } };
        throw new Error("This routine request was already applied");
      }
    }
    const clean = sanitizeInput(input);
    if (this.options.botState(clean.botId) === "missing") throw new Error("That Bot no longer exists");
    const at = this.now();
    const id = randomUUID();
    const routine: Routine = {
      id,
      ...clean,
      sentryMonitorSlug: stableRoutineMonitorSlug(id),
      nextRunAt: clean.enabled ? this.initialOccurrence(clean.schedule, at) : null,
      createdAt: at,
      updatedAt: at,
    };
    this.commitMutation(() => {
      this.routines.unshift(routine);
      if (request) this.rememberRoutineRequest(request, routine.id, at);
    });
    this.emitRoutine(routine);
    return { ...routine, schedule: { ...routine.schedule } };
  }

  update(
    id: string,
    patch: Partial<RoutineInput>,
    request?: RoutineRequestCommitFor<"update" | "pause" | "resume">,
  ): Routine | null {
    if (this.passive) return null;
    if (request) {
      const receipt = this.matchingRoutineRequestReceipt(request);
      if (receipt) {
        const committed = this.routines.find((routine) => routine.id === receipt.resultId);
        return committed ? { ...committed, schedule: { ...committed.schedule } } : null;
      }
    }
    const routine = this.routines.find((r) => r.id === id);
    if (!routine) return null;
    const now = this.now();
    const replacementSchedule = patch.schedule?.type === "daily" && patch.scheduleTimeZoneSource === "host"
      ? { type: "daily" as const, time: patch.schedule.time, weekdays: patch.schedule.weekdays }
      : patch.schedule;
    const nextSchedule = replacementSchedule?.type === "daily" &&
        routine.schedule.type === "daily" &&
        replacementSchedule.timeZone === undefined &&
        routine.schedule.timeZone !== undefined
      ? { ...replacementSchedule, timeZone: routine.schedule.timeZone }
      : replacementSchedule ?? routine.schedule;
    const clean = sanitizeInput({
      name: patch.name ?? routine.name,
      prompt: patch.prompt ?? routine.prompt,
      botId: patch.botId ?? routine.botId,
      runOn: patch.runOn ?? routine.runOn,
      enabled: patch.enabled ?? routine.enabled,
      // Older clients replace time/weekdays without sending the newer zone
      // field.  Omission preserves an explicit stored zone; it does not
      // convert the recurrence to the harness clock.  A legacy zone-less
      // routine remains zone-less because there is no zone to carry forward.
      schedule: nextSchedule,
      durationMinutes: patch.durationMinutes ?? routine.durationMinutes,
      oneShotWake: patch.oneShotWake ?? routine.oneShotWake,
      // Omitted keeps the stored allowlist;  an explicit null removes it.
      toolPolicy: patch.toolPolicy === undefined ? routine.toolPolicy : patch.toolPolicy,
    });
    if (this.options.botState(clean.botId) === "missing") throw new Error("That Bot no longer exists");
    const cancelledRuns: RoutineRun[] = [];
    const previousName = routine.name;
    const previousSlug = routine.sentryMonitorSlug;
    const wasDaily = routine.schedule.type === "daily";
    this.commitMutation(() => {
      Object.assign(routine, clean, {
        sentryMonitorSlug: previousSlug ?? stableRoutineMonitorSlug(routine.id),
        nextRunAt: clean.enabled ? this.initialOccurrence(clean.schedule, now) : null,
        // `updatedAt` doubles as the optimistic revision on durable routine
        // confirmation cards. Keep it monotonic even for two writes in one ms.
        updatedAt: Math.max(now, routine.updatedAt + 1),
      });
      if (patch.oneShotWake === false) delete routine.oneShotWake;
      if (!clean.toolPolicy) delete routine.toolPolicy;
      if (patch.enabled === false) {
        for (const run of this.runs) {
          if (run.routineId !== routine.id || run.status !== "queued") continue;
          this.leaveQueued(run, "cancelled");
          run.finishedAt = this.now();
          run.error = "The routine was paused before this run started";
          cancelledRuns.push(run);
        }
      }
      if (request) this.rememberRoutineRequest(request, routine.id, now);
    });
    for (const run of cancelledRuns) this.emitRun(run);
    this.emitRoutine(routine);
    if (clean.name !== previousName && previousSlug) {
      const oldLegacy = legacyRoutineMonitorSlug(legacySlugSourceSchema.parse({ routineId: routine.id, routineName: previousName }));
      // Release only a slug a schedule run actually opened.  A new routine's
      // id slug was never the name-based slug, so retiring that name would
      // create a monitor that Sentry has never seen.
      const used = this.runs.some((run) => {
        if (run.routineId !== routine.id || !run.sentryCheckInId || run.manual) return false;
        if (run.triggerSource && run.triggerSource !== "schedule") return false;
        const historical = run.sentryMonitorSlug && isRoutineMonitorSlug(run.sentryMonitorSlug)
          ? run.sentryMonitorSlug
          : legacyRunMonitorSlug(run);
        return historical === oldLegacy;
      });
      if (used && oldLegacy !== routine.sentryMonitorSlug) this.options.releaseMonitor?.(oldLegacy);
    }
    const stoppedDaily = wasDaily && patch.enabled === false;
    const leftDaily = wasDaily && routine.schedule.type !== "daily";
    if ((stoppedDaily || leftDaily) && routine.sentryMonitorSlug) {
      const opened = this.runs.some((run) => run.routineId === routine.id && Boolean(run.sentryCheckInId));
      if (opened) this.options.releaseMonitor?.(routine.sentryMonitorSlug);
    }
    return { ...routine, schedule: { ...routine.schedule } };
  }

  remove(id: string, request?: RoutineRequestCommitFor<"delete">): boolean {
    if (this.passive) return false;
    if (request) {
      const receipt = this.matchingRoutineRequestReceipt(request);
      if (receipt) {
        return true;
      }
    }
    const at = this.routines.findIndex((r) => r.id === id);
    if (at === -1) return false;
    const removed = this.routines[at]!;
    const cancelledRuns: RoutineRun[] = [];
    this.commitMutation(() => {
      this.routines.splice(at, 1);
      for (const run of this.runs) {
        if (run.routineId !== id || run.status !== "queued") continue;
        this.leaveQueued(run, "cancelled");
        run.finishedAt = this.now();
        cancelledRuns.push(run);
      }
      if (request) this.rememberRoutineRequest(request, id, this.now());
    });
    for (const run of cancelledRuns) this.emitRun(run);
    this.options.emit?.({ kind: "routine.deleted", routineId: id });
    if (removed.schedule.type === "daily" && removed.sentryMonitorSlug) {
      const opened = this.runs.some((run) => run.routineId === id && Boolean(run.sentryCheckInId));
      if (opened) this.options.releaseMonitor?.(removed.sentryMonitorSlug);
    }
    return true;
  }

  disableForBot(botId: string) {
    if (this.passive) return;
    let changed = false;
    for (const routine of this.routines) {
      if (routine.botId !== botId || !routine.enabled) continue;
      routine.enabled = false;
      routine.nextRunAt = null;
      routine.updatedAt = Math.max(this.now(), routine.updatedAt + 1);
      this.emitRoutine(routine);
      if (routine.schedule.type === "daily" && routine.sentryMonitorSlug) {
        const opened = this.runs.some((run) => run.routineId === routine.id && Boolean(run.sentryCheckInId));
        if (opened) this.options.releaseMonitor?.(routine.sentryMonitorSlug);
      }
      changed = true;
    }
    for (const run of this.runs) {
      if (run.botId !== botId || !["queued", "running", "waiting"].includes(run.status)) continue;
      this.leaveQueued(run, "cancelled");
      run.finishedAt = this.now();
      run.error = "The assigned Bot was deleted";
      this.emitRun(run);
      if (run.threadId) void this.options.interruptTurn?.(run.botId, run.threadId, normalizeRunOn(run.runOn)).catch(() => {});
      changed = true;
    }
    if (changed) this.save();
  }

  runNow(id: string, request?: RoutineRequestCommitFor<"run_now">): RoutineRun | null {
    if (this.passive) return null;
    if (request) {
      const receipt = this.matchingRoutineRequestReceipt(request);
      if (receipt) {
        const committed = this.runs.find((run) => run.id === receipt.resultId);
        return committed ? { ...committed } : null;
      }
    }
    const routine = this.routines.find((r) => r.id === id);
    if (!routine) return null;
    // Off outranks "Run now": a person pressing it is asking, but the bot is
    // off, so the run is recorded as skipped and nothing is dispatched.
    // Only Turn On lifts Off.
    const off = this.botIsOff(routine.botId);
    let run!: RoutineRun;
    this.commitMutation(() => {
      run = this.newRun(routine, this.now(), true);
      if (off) this.skipForOff(run, false);
      if (request) this.rememberRoutineRequest(request, run.id, this.now());
    });
    this.emitRun(run);
    if (!off) this.queueTick();
    return { ...run };
  }

  /**
   * When the bot is busy, fold a new webhook/resource delivery into the one
   * already-queued deferred slot for the same automation key (latest prompt
   * wins) instead of stacking runs that sit until stop/cancel.  Returns the
   * updated receipt, or null when there is nothing to coalesce into (caller
   * creates a fresh queued run).  Idle bots and gap-waiting multi-queues keep
   * the prior create-then-fold-at-admit path.
   */
  private coalesceIntoBusyDefer(input: {
    botId: string;
    key: string;
    prompt: string;
    deliveryId: string;
    name: string;
  }): RoutineRun | null {
    if (this.options.botState(input.botId) !== "busy") return null;
    const existing = this.runs.find(
      (run) =>
        run.status === "queued" &&
        !run.coalescedInto &&
        run.botId === input.botId &&
        automationThreadKey(run) === input.key,
    );
    if (!existing) return null;
    // Latest wins: UI-pass / check_run storms care about the newest event, not
    // a growing fold of superseded payloads.  Keep the earliest scheduledFor
    // so the calendar still shows when the backlog began.
    existing.prompt = busyDeferPrompt(input.prompt);
    existing.deliveryId = input.deliveryId;
    existing.routineName = input.name;
    this.save();
    this.emitRun(existing);
    return { ...existing };
  }

  canCoalesceWebhook(webhookId: string, botId: string): boolean {
    if (this.passive) return false;
    if (this.options.botState(botId) !== "busy") return false;
    if (this.botIsOff(botId)) return false;
    const key = automationThreadKey({
      routineId: webhookId,
      webhookId,
      triggerSource: "webhook",
    });
    return Boolean(
      this.runs.find(
        (run) =>
          run.status === "queued" &&
          !run.coalescedInto &&
          run.botId === botId &&
          automationThreadKey(run) === key,
      ),
    );
  }

  /** Queue an event-driven job without inventing a calendar schedule. Webhook
   * definitions live in their own store; the execution receipt deliberately
   * reuses this manager so busy-bot ordering, task creation and VM routing stay
   * identical for every unattended job. */
  enqueueWebhook(input: {
    webhookId: string;
    webhookName: string;
    prompt: string;
    botId: string;
    runOn: RoutineRunOn;
    deliveryId: string;
    receivedAt: number;
  }): RoutineRun {
    if (this.passive) throw new Error("Routine manager is passive during placement rollback");
    if (this.options.botState(input.botId) === "missing") {
      throw Object.assign(new Error("The assigned Bot no longer exists"), { status: 410 });
    }
    // Off is checked before the busy-coalesce below, not after: coalescing
    // folds the delivery into a receipt that runs when the current turn ends,
    // which would start new work on a bot that is switched Off.
    const off = this.botIsOff(input.botId);
    if (!off) {
      const deferred = this.coalesceIntoBusyDefer({
        botId: input.botId,
        key: automationThreadKey({
          routineId: input.webhookId,
          webhookId: input.webhookId,
          triggerSource: "webhook",
        }),
        prompt: input.prompt,
        deliveryId: input.deliveryId,
        name: input.webhookName,
      });
      if (deferred) return deferred;
    }
    if (off) {
      return this.skippedDelivery({
        routineId: input.webhookId,
        routineName: input.webhookName,
        botId: input.botId,
        runOn: input.runOn,
        receivedAt: input.receivedAt,
        off,
        triggerSource: "webhook",
        webhookId: input.webhookId,
        deliveryId: input.deliveryId,
      });
    }
    const run: RoutineRun = {
      id: randomUUID(),
      routineId: input.webhookId,
      routineName: input.webhookName,
      prompt: input.prompt,
      botId: input.botId,
      runOn: input.runOn,
      scheduledFor: input.receivedAt,
      status: "queued",
      manual: false,
      triggerSource: "webhook",
      webhookId: input.webhookId,
      deliveryId: input.deliveryId,
      createdAt: this.now(),
    };
    this.runs.push(run);
    this.save();
    this.emitRun(run);
    this.queueTick();
    return { ...run };
  }

  /** Host disk/RAM/CPU pressure. Same queue as webhooks so a busy Housekeeper
   * is not double-started; receipts stay on the automations calendar. */
  enqueueResource(input: {
    triggerId: string;
    triggerName: string;
    prompt: string;
    botId: string;
    runOn: RoutineRunOn;
    deliveryId: string;
    receivedAt: number;
  }): RoutineRun {
    if (this.passive) throw new Error("Routine manager is passive during placement rollback");
    if (this.options.botState(input.botId) === "missing") {
      throw Object.assign(new Error("The assigned Bot no longer exists"), { status: 410 });
    }
    // Off is checked before the busy-coalesce below, not after: coalescing
    // folds the delivery into a receipt that runs when the current turn ends,
    // which would start new work on a bot that is switched Off.
    const off = this.botIsOff(input.botId);
    if (!off) {
      const deferred = this.coalesceIntoBusyDefer({
        botId: input.botId,
        key: automationThreadKey({
          routineId: input.triggerId,
          webhookId: input.triggerId,
          triggerSource: "resource",
        }),
        prompt: input.prompt,
        deliveryId: input.deliveryId,
        name: input.triggerName,
      });
      if (deferred) return deferred;
    }
    if (off) {
      return this.skippedDelivery({
        routineId: input.triggerId,
        routineName: input.triggerName,
        botId: input.botId,
        runOn: input.runOn,
        receivedAt: input.receivedAt,
        off,
        triggerSource: "resource",
        webhookId: input.triggerId,
        deliveryId: input.deliveryId,
      });
    }
    const run: RoutineRun = {
      id: randomUUID(),
      routineId: input.triggerId,
      routineName: input.triggerName,
      prompt: input.prompt,
      botId: input.botId,
      runOn: input.runOn,
      scheduledFor: input.receivedAt,
      status: "queued",
      manual: false,
      triggerSource: "resource",
      webhookId: input.triggerId,
      deliveryId: input.deliveryId,
      createdAt: this.now(),
    };
    this.runs.push(run);
    this.save();
    this.emitRun(run);
    this.queueTick();
    return { ...run };
  }

  /** The status of one run, or undefined once it has been pruned. */
  runStatus(runId: string): RoutineRunStatus | undefined {
    return this.runs.find((run) => run.id === runId)?.status;
  }

  activeWebhookRunCount(webhookId: string): number {
    return this.runs.filter(
      (run) => run.webhookId === webhookId && ["queued", "running", "waiting"].includes(run.status),
    ).length;
  }

  cancelQueuedWebhook(webhookId: string, message: string): void {
    if (this.passive) return;
    let changed = false;
    for (const run of this.runs) {
      if (run.webhookId !== webhookId || run.status !== "queued") continue;
      this.leaveQueued(run, "cancelled");
      run.finishedAt = this.now();
      run.error = message.slice(0, 500);
      this.emitRun(run);
      changed = true;
    }
    if (changed) this.save();
  }

  /** A combined or ambiguous receipt never authorizes cancelling the whole batch. */
  private individualRun(id: string): RoutineRun | null {
    if (this.passive) return null;
    let selected: RoutineRun | undefined;
    for (const run of this.runs) {
      if (run.coalescedInto === id) return null;
      if (run.id !== id) continue;
      if (selected || run.coalescedInto !== undefined) return null;
      selected = run;
    }
    return selected ?? null;
  }

  selectedRun(id: string): RoutineRun | null {
    const run = this.individualRun(id);
    return run && ["queued", "running", "waiting"].includes(run.status) ? structuredClone(run) : null;
  }

  cancelSelectedQueuedRun(id: string): RoutineRun | null {
    const run = this.individualRun(id);
    if (!run || run.status !== "queued") return null;
    // Never interrupt the old thread ID a requeued run can still carry.
    return this.commitSelectedCancellation(run);
  }

  cancelSelectedActiveRun(id: string, botId: string, threadId: string): RoutineRun | null {
    const run = this.individualRun(id);
    if (!run || run.botId !== botId || run.threadId !== threadId ||
        (run.status !== "running" && run.status !== "waiting")) return null;
    return this.commitSelectedCancellation(run);
  }

  private commitSelectedCancellation(run: RoutineRun): RoutineRun {
    if (this.writesRefused) throw new Error("Routine history cannot be saved");
    const checkInId = run.sentryCheckInId;
    this.commitMutation(() => {
      this.setRunCancelled(run);
      if (checkInId) this.stageCheckInClose(run, checkInId, false);
    });
    this.emitRun(run);
    if (checkInId) this.sendCheckInClose(run, checkInId, false);
    this.queueTick();
    return structuredClone(run);
  }

  selectedCancellationReceipt(selection: SelectedRunCancellation): RoutineRun | null {
    const run = this.individualRun(selection.expectedRun.id);
    if (!run || run.status !== "cancelled" || run.finishedAt === undefined) return null;
    return matchesSelectedRun({ ...run, status: selection.expectedRun.status }, selection)
      ? structuredClone(run) : null;
  }

  async cancelRun(id: string): Promise<RoutineRun | null> {
    if (this.passive) return null;
    let run = this.runs.find((r) => r.id === id);
    if (run?.coalescedInto) run = this.runs.find((r) => r.id === run!.coalescedInto);
    if (!run || !["queued", "running", "waiting"].includes(run.status)) return null;
    this.markRunCancelled(run);
    if (run.threadId) await this.options.interruptTurn?.(run.botId, run.threadId, normalizeRunOn(run.runOn)).catch(() => {});
    this.queueTick();
    return { ...run };
  }

  /** Receipt the captured dispatch while its caller stops the actual provider. */
  cancelRunForScopedStop(id: string, botId: string, threadId: string): boolean {
    if (this.passive) return false;
    const run = this.runs.find((r) => r.id === id);
    if (!run || run.coalescedInto || run.botId !== botId || run.threadId !== threadId ||
        (run.status !== "running" && run.status !== "waiting")) return false;
    this.markRunCancelled(run);
    this.queueTick();
    return true;
  }

  private queueTick(): void {
    queueMicrotask(() => this.runTickInBackground());
  }

  private runTickInBackground(): void {
    void this.tick().catch((error: unknown) => {
      const message = error instanceof Error ? error.message : "unknown failure";
      console.warn(`routines: background tick failed: ${redactSecretsInText(message).replace(/[\r\n]/g, " ").slice(0, 400)}`);
    });
  }

  private setRunCancelled(run: RoutineRun): void {
    this.leaveQueued(run, "cancelled");
    run.outcomeCode = "cancelled";
    run.failurePhase = "lifecycle";
    run.finishedAt = this.now();
  }

  private markRunCancelled(run: RoutineRun): void {
    this.setRunCancelled(run);
    this.save();
    this.emitRun(run);
    // The later turn.completed cannot close the check-in: handleRuntimeEvent
    // only matches running/waiting runs, and this one is now cancelled.
    if (run.sentryCheckInId) this.closeCheckIn(run, run.sentryCheckInId, false);
  }

  markSeen(id: string): RoutineRun | null {
    if (this.passive) return null;
    const run = this.runs.find((r) => r.id === id);
    if (!run) return null;
    if (!run.seenAt) {
      run.seenAt = this.now();
      this.save();
      this.emitRun(run);
    }
    return { ...run };
  }

  /** Acknowledge the unseen-failure backlog, optionally for one trigger.
   *
   *  Clearing the badge one run at a time does not scale: a webhook that has
   *  been failing for a week leaves hundreds of old failures that no longer
   *  describe anything the person can act on, and the only way to silence
   *  them today is to click every one in the calendar.  Acknowledging is not
   *  deleting — every run keeps its status, error, and history, it just stops
   *  being unread.  A failure that happens after this call arrives with no
   *  `seenAt` of its own, so the next real error still raises the badge.
   *
   *  `triggerId` narrows the sweep to one webhook or resource trigger so a
   *  per-trigger badge clears only its own failures.  It matches the same
   *  `webhookId` field the client's `triggerAttentionKey` groups on, and
   *  `triggerSource` disambiguates: both kinds of run carry the trigger id in
   *  `webhookId`, so without the source a webhook and a resource trigger
   *  sharing an id would each clear the other's badge.  A scheduled routine
   *  has no `webhookId`, so a trigger sweep never touches one by accident. */
  markAllSeen(filter: { triggerId?: string; triggerSource?: RoutineRunTrigger } = {}): SeenRunsResult {
    if (this.passive) return { acknowledged: 0, runs: [] };
    const seenAt = this.now();
    const acknowledged: RoutineRun[] = [];
    for (const run of this.runs) {
      if (!ATTENTION_STATUSES.has(run.status) || run.seenAt) continue;
      if (filter.triggerId && run.webhookId !== filter.triggerId) continue;
      if (filter.triggerSource && run.triggerSource !== filter.triggerSource) continue;
      run.seenAt = seenAt;
      acknowledged.push({ ...run });
    }
    if (acknowledged.length > 0) {
      this.save();
      for (const run of acknowledged) this.emitRun(run);
    }
    return { acknowledged: acknowledged.length, runs: acknowledged };
  }

  start() {
    if (this.passive) return;
    if (this.timer) return;
    this.runTickInBackground();
    this.timer = setInterval(() => this.runTickInBackground(), 10_000);
    this.timer.unref?.();
  }

  stop() {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
    if (this.gapWake) clearTimeout(this.gapWake);
    this.gapWake = null;
    this.gapWakeAt = 0;
    // A pending debounced save must land before the process exits, or the
    // last run-state transition before shutdown is silently lost.
    this.flushNow();
  }

  /** Come back when a gap closes.
   *
   * The periodic tick would find the batch eventually, but "eventually" is a
   * whole interval late for work the person can watch arriving.  One timer is
   * kept — the earliest pending open — because every later gap is covered by
   * the tick that timer causes. */
  private scheduleGapWake(at: number): void {
    if (this.gapWake && this.gapWakeAt <= at) return;
    if (this.gapWake) clearTimeout(this.gapWake);
    this.gapWakeAt = at;
    const delay = Math.max(0, at - this.now());
    this.gapWake = setTimeout(() => {
      this.gapWake = null;
      this.gapWakeAt = 0;
      this.runTickInBackground();
    }, delay);
    this.gapWake.unref?.();
  }

  async tick(): Promise<void> {
    if (this.passive) return;
    if (this.options.admit?.() === false) return;
    if (this.ticking) return;
    this.ticking = true;
    try {
      const now = this.now();
      this.reconcileOrphanedRuns(now);
      this.enforceDurationDeadlines(now);
      let changed = false;
      for (const routine of this.routines) {
        if (!routine.enabled || routine.nextRunAt == null || routine.nextRunAt > now) continue;
        const scheduledFor = routine.nextRunAt;
        const late = now - scheduledFor;
        const off = this.botIsOff(routine.botId);
        if (off) {
          // The schedule still advances (below), so turning the bot back on
          // resumes at the next occurrence instead of replaying the backlog.
          // The run is recorded as skipped with its reason; it is not
          // `missed`, which would count as needing attention.  Sentry has no
          // skipped status, so the pause is reported explicitly: the check-in
          // opens and closes non-ok (never `ok` for work that never ran, per
          // BF-2476), because emitting nothing would let Sentry synthesize a
          // `missed` check-in at the deadline with no context.  The run
          // record itself, with outcomeCode `bot_off`, is the
          // deliberate-pause signal.
          const skipped = this.newRun(routine, scheduledFor, false);
          this.skipForOff(skipped);
          skipped.sentryCheckInId = this.options.checkInStart?.(skipped, routine);
          if (skipped.sentryCheckInId) this.closeCheckIn(skipped, skipped.sentryCheckInId, false);
        } else if (late > CATCH_UP_MS) {
          const missed = this.newRun(routine, scheduledFor, false);
          missed.status = "missed";
          missed.finishedAt = now;
          missed.error = "This computer was offline for more than 12 hours after the scheduled time";
          missed.outcomeCode = "missed_offline";
          missed.failurePhase = "schedule";
          // Same rule as a paused bot: say what happened.  Emitting nothing
          // leaves Sentry to synthesize `missed` with no record of the
          // offline catch-up this process actually took.
          missed.sentryCheckInId = this.options.checkInStart?.(missed, routine);
          this.emitRun(missed);
          if (missed.sentryCheckInId) this.closeCheckIn(missed, missed.sentryCheckInId, false);
        } else {
          const run = this.newRun(routine, scheduledFor, false);
          this.emitRun(run);
        }
        routine.nextRunAt =
          routine.schedule.type === "once" ? null : nextOccurrence(routine.schedule, Math.max(now, scheduledFor));
        if (routine.schedule.type === "once") routine.enabled = false;
        routine.updatedAt = Math.max(now, routine.updatedAt + 1);
        this.emitRoutine(routine);
        changed = true;
      }
      if (changed) this.save();

      // One reading for the whole tick.  Every queued webhook shares it, and
      // a person's turn never asks: this loop only admits routine receipts.
      // Read lazily so an idle harness never pays for the host probe.
      let hostHotReason: string | null | undefined;
      let hostHotRead = false;
      const readHostHot = (): string | null => {
        if (!hostHotRead) {
          hostHotReason = this.options.hostHot?.() ?? null;
          hostHotRead = true;
        }
        return hostHotReason ?? null;
      };
      for (const run of [...this.runs].reverse()) {
        if (run.status !== "queued") continue;
        // An Off bot's queued receipt is settled as skipped, never parked: it
        // would otherwise wait for a Turn On and then run hours-old work, and
        // meanwhile count as pending work that blocks an update.
        if (this.botIsOff(run.botId)) {
          this.skipForOff(run);
          this.save();
          continue;
        }
        // `holdReason` is a cached verdict from the last time canStart ran, and
        // the gates below can `continue` without ever re-deriving it. Clearing
        // on every skip keeps the field meaning "verified on the most recent
        // attempt" rather than "true at some point in the past"; the next tick
        // that reaches canStart sets it again if it still holds.
        const state = this.options.botState(run.botId);
        if (state === "busy") {
          this.clearHoldReason(run);
          run.hotDeferredAt = undefined;
          continue;
        }
        if (state === "missing") {
          this.failRun(run, "The assigned Bot no longer exists");
          continue;
        }
        // Defer, don't drop.  A hot host (swap at the jobs admission
        // ceiling, or load per core at the ACP init ceiling) skips a new
        // webhook wake and leaves the receipt queued with a hold reason, so
        // the automations receipt says why.  The 10s scheduler tick tries
        // again.  Past the max deferral age the wake dispatches anyway: a
        // Mac that stays hot must not park a webhook for hours.  In-flight
        // runs are not in this loop's queued set.  Resource, schedule, and
        // manual runs still start, and a person's turn is not in this loop.
        let hotDeferExpiredReason: string | undefined;
        if (run.triggerSource === "webhook") {
          const hotReason = readHostHot();
          if (hotReason) {
            // Measured from the tick that first parked this run on the host, not
            // from createdAt: a receipt that already waited on a busy bot or a
            // dead engine must still get its own full shed window.
            const hotSince = run.hotDeferredAt ?? this.now();
            run.hotDeferredAt = hotSince;
            const hotAgeMs = this.now() - hotSince;
            if (Number.isFinite(hotAgeMs) && hotAgeMs < this.webhookHotDeferMaxMs()) {
              // Replaces a stale engine reason.  The host is why this tick is
              // waiting, and the receipt should say that.
              this.setHoldReason(run, hotReason);
              continue;
            }
            hotDeferExpiredReason = hotReason;
          } else {
            run.hotDeferredAt = undefined;
          }
        }
        // A trigger with a minimum gap stays quiet after it runs.  The
        // deliveries that arrive meanwhile are not dropped: they stay queued
        // and the whole batch goes into one turn when the gap closes, which
        // is both cheaper and a better prompt ("these six checks failed"
        // rather than six copies of "a check failed").
        const key = automationThreadKey(run);
        const gapMinutes = this.options.minGapMinutes?.(run);
        if (gapMinutes) {
          const lastStartedAt = this.lastStartedByKey.get(key);
          if (withinGap(lastStartedAt, this.now(), gapMinutes)) {
            const opensAt = gapEndsAt(lastStartedAt, gapMinutes);
            if (opensAt !== null) this.scheduleGapWake(opensAt);
            // Same as the skip paths above: the gap is a quiet cooldown, not
            // a hold, so a stale reason must not render for the whole window.
            this.clearHoldReason(run);
            run.hotDeferredAt = undefined;
            continue;
          }
        }
        // A bot can only run one thread at a time.  Simple mode writes every
        // event into that bot's one conversation.  Otherwise each SOURCE —
        // this webhook, this routine — gets a thread that accumulates, so
        // "UptimeRobot Outage & Issue Alerts" is one conversation with a
        // history rather than a hundred one-message tasks.  A webhook still
        // becomes the live chat so the incoming event is visible.
        //
        // No conversationMode hook means the source-keyed behavior (what the
        // tests and an older harness wiring expect).  The live server always
        // passes the workspace setting, whose default is Simple, and always
        // supplies defaultThread (the bot's existing conversation).  A wake
        // must append there instead of minting a sibling after mergeThreads.
        const mode = parseConversationMode(this.options.conversationMode?.() ?? "projects");
        // The routine's own name, not the lane's: the person recognises
        // "Fleet PR Health Sweep", not "Schedules".
        const title = run.routineName?.trim() || automationLaneTitle(mode, run.triggerSource);
        // Identity is the source (webhook / routine), not "whatever chat is
        // open".  A keyed task wins so a re-fire cannot mint a sibling.
        // Run history is the fallback for tasks stamped before
        // automationKey existed.  Simple mode is one visible conversation:
        // a leftover Projects-mode extra that still holds the key (Keep
        // Extra Threads Hidden) must not steal the fire or become the
        // live chat.
        const designated = !allowsMultipleBotThreads(mode) ? this.options.defaultThread?.(run.botId) : undefined;
        const acceptReuse = (id: string | undefined): string | undefined => {
          if (!id) return undefined;
          if (designated && id !== designated) return undefined;
          return id;
        };
        let threadId: string | undefined = acceptReuse(this.options.taskForKey?.(run.botId, key));
        let foundByAutomationKey = Boolean(threadId);
        let stampResolvedThread = false;
        if (!threadId) {
          const previous = [...this.runs].reverse().find(
            (candidate) =>
              candidate.botId === run.botId &&
              candidate.id !== run.id &&
              Boolean(candidate.threadId) &&
              automationThreadKey(candidate) === key &&
              this.options.taskExists?.(run.botId, candidate.threadId!),
          );
          threadId = acceptReuse(previous?.threadId);
          stampResolvedThread = Boolean(threadId);
        }
        // Prefer the bot's existing conversation over minting.  Live wiring
        // always has defaultThread; tests that omit it still take createTask
        // below so per-source Projects threads keep their coverage.
        if (!threadId) {
          threadId = this.options.defaultThread?.(run.botId);
          if (threadId) stampResolvedThread = true;
        }
        if (!threadId && !allowsMultipleBotThreads(mode)) {
          this.failRun(run, "Could not find this bot's conversation");
          continue;
        }
        // Forever-thread rollover: when a task that already owns this
        // automationKey is past the size threshold, mint a fresh task under
        // the SAME key between turns.  Bot is not busy here (admission
        // already skipped busy seats).  History stays on the old task; only
        // the key moves.
        if (
          threadId &&
          this.options.rolloverAutomationTask &&
          this.options.shouldRolloverAutomation &&
          this.options.automationThreadSize
        ) {
          const size = this.options.automationThreadSize(run.botId, threadId);
          // Only roll a thread that already owns this key.  Stamping a key
          // onto a large interactive chat for the first time must not yank
          // the user into a fresh task mid-conversation; the next wake
          // (key lookup hits) will roll then.
          if (foundByAutomationKey && this.options.shouldRolloverAutomation(run.botId, threadId, size)) {
            const activate =
              run.triggerSource === "webhook" || run.triggerSource === "resource";
            const rolled = this.options.rolloverAutomationTask(run.botId, key, title, activate);
            if (rolled) {
              threadId = rolled.threadId;
              stampResolvedThread = false;
              foundByAutomationKey = true;
            }
          }
        }
        const incapable = this.options.incapableRun?.(run);
        if (incapable) {
          this.skipIncapable(run, incapable.reason);
          continue;
        }
        // Gate before creating, activating, or stamping a task.  A missing
        // runtime credential may take many scheduler ticks to arrive; those
        // retries must not mint duplicate empty tasks as a side effect.
        if (this.options.canStart?.(run.botId, threadId, run.runOn) === false) {
          // Held, not failed.  The engine that refused is the bot's own problem,
          // not this run's: a missing CLI will still be missing in fifteen
          // minutes, and failing the run would throw away work that is one good
          // tick from landing.  The reason goes on the run, and is saved and
          // emitted so the receipt can say why it is waiting — a run that sits
          // QUEUED with no explanation is indistinguishable from a stuck
          // scheduler, which is the whole reason this exists.
          //
          //  Evaluated HERE rather than from `botState` because that call has
          //  no thread and no destination, so judging a hold there put the
          //  local spend ceiling and the local credential gate in front of
          //  CLOUD runs.
          const reason = this.options.dispatchHoldReason?.(run.botId, threadId, run.runOn)
            ?? "Its engine is not available right now";
          // Persist and emit only on a CHANGE. The scheduler ticks every ten
          // seconds, so an unchanged hold was writing the whole state file and
          // pushing duplicate SSE and replay frames on every tick — 8,640 no-op
          // writes a day for one sustained hold, scaling with queue depth.
          // A client that already has this run is already showing this reason.
          this.setHoldReason(run, reason);
          continue;
        }
        if (stampResolvedThread && threadId) this.options.stampKey?.(run.botId, threadId, key);
        if (!threadId) {
          const task = this.options.createTask(
            run.botId,
            title,
            run.triggerSource === "webhook" || run.triggerSource === "resource",
            key,
          );
          if (!task) {
            this.failRun(run, "Could not create a task for this run");
            continue;
          }
          threadId = task.threadId;
        }
        if (!threadId) {
          this.failRun(run, "Could not create a task for this run");
          continue;
        }
        if (
          this.options.oneShotWakeForRun?.(run) &&
          (run.triggerSource === "webhook" || run.triggerSource === "resource" || run.triggerSource === "schedule")
        ) {
          const ownerThreadId = threadId;
          const ephemeralKey = `${key}:one-shot`;
          const existingEphemeral = this.options.taskForKey?.(run.botId, ephemeralKey);
          const ephemeral = existingEphemeral
            ? { threadId: existingEphemeral }
            : this.options.createTask?.(run.botId, `${title} (one-shot)`, false, ephemeralKey);
          if (!ephemeral) {
            this.failRun(run, "Could not create a one-shot workspace for this run");
            continue;
          }
          run.ownerThreadId = ownerThreadId;
          threadId = ephemeral.threadId;
        }
        const ownerThreadId =
          run.ownerThreadId ??
          threadId;
        if (
          allowsMultipleBotThreads(mode) &&
          (run.triggerSource === "webhook" || run.triggerSource === "resource")
        ) {
          this.options.activateTask?.(run.botId, ownerThreadId);
        }
        if (
          (run.triggerSource === "webhook" || run.triggerSource === "resource") &&
          !allowsMultipleBotThreads(mode)
        ) {
          this.options.activateTask?.(run.botId, ownerThreadId);
        }
        const hotSince = run.hotDeferredAt ?? run.createdAt;
        run.threadId = threadId;
        run.startedAt = this.now();
        run.status = "running";
        run.holdReason = undefined;
        run.hotDeferredAt = undefined;
        this.publishedHoldBuckets.delete(run.id);
        if (hotDeferExpiredReason) {
          const waitedMin = Math.max(0, Math.round((this.now() - hotSince) / 60_000));
          this.writeLog(
            `[routines] webhook "${run.routineName}" (${run.id}) waited ${waitedMin} min for a busy host and is dispatching anyway.  ${hotDeferExpiredReason}`,
          );
        }
        this.lastStartedByKey.set(key, run.startedAt);
        // A genuine recurring firing, not "Run now" or a webhook/resource
        // trigger riding the same dispatch path — those have no calendar
        // schedule for Sentry Crons to watch.  The routine lookup can miss
        // (deleted between scheduling and dispatch); a missing routine
        // means "The routine was deleted before it could start" fails this
        // run a few lines below, so there is nothing worth checking in.
        const scheduledTriggerSource = run.triggerSource ?? (run.manual ? "manual" : "schedule");
        if (scheduledTriggerSource === "schedule") {
          const routine = this.routines.find((r) => r.id === run.routineId);
          if (routine) run.sentryCheckInId = this.options.checkInStart?.(run, routine);
        }
        // Combined deliveries stay pending until this owning turn settles.
        // A dispatch is not evidence that any delivery completed successfully.
        //
        // Only runs held to the same allowlist fold together:  a delivery
        // queued after the owner narrowed a routine's allowlist must never
        // ride on an older, broader one.  The rest stay queued and dispatch
        // on a later tick under their own.
        const routinePolicy = this.routines.find((r) => r.id === run.routineId)?.toolPolicy;
        const policyKey = (candidate: RoutineRun) => {
          const policy = candidate.toolPolicy ?? routinePolicy;
          return policy ? JSON.stringify(policy) : "";
        };
        const ownPolicyKey = policyKey(run);
        const waiting = this.runs.filter(
          (candidate) =>
            candidate.status === "queued" &&
            candidate.id !== run.id &&
            candidate.botId === run.botId &&
            automationThreadKey(candidate) === key &&
            policyKey(candidate) === ownPolicyKey,
        );
        for (const folded of waiting) {
          folded.status = "running";
          folded.coalescedInto = run.id;
          // This child is about to run on the owner's turn, so a hold reason
          // left on it would be a lie by the time its receipt says
          // "completed" — and `copyCombinedOutcome` does not overwrite the
          // field. Cleared where the fold happens.
          folded.holdReason = undefined;
          folded.hotDeferredAt = undefined;
          this.publishedHoldBuckets.delete(folded.id);
          folded.threadId = threadId;
          folded.startedAt = run.startedAt;
          folded.finishedAt = undefined;
          folded.output = undefined;
          this.emitRun(folded);
        }
        this.save();
        this.emitRun(run);
        try {
          const own = run.prompt ?? this.routines.find((r) => r.id === run.routineId)?.prompt;
          if (!own) {
            this.failThread(threadId, "The routine was deleted before it could start");
            continue;
          }
          const prompt = waiting.length
            ? foldPrompts({
                run: { id: run.id, key, scheduledFor: run.scheduledFor, prompt: own },
                folded: waiting.map((candidate) => ({
                  id: candidate.id,
                  key,
                  scheduledFor: candidate.scheduledFor,
                  prompt: candidate.prompt,
                })),
              })
            : own;
          // The allowlist the run was queued with, else the routine's own.  A
          // webhook or resource run has no routine and never carries one.
          // Re-checked here:  routines.json is a file, and a hand-edited
          // allowlist must fail the run, never reach the driver half-formed.
          const toolPolicy = run.triggerSource === "webhook" || run.triggerSource === "resource"
            ? undefined
            : sanitizeToolPolicy(run.toolPolicy ?? routinePolicy);
          await this.options.startTurn(
            run.botId,
            threadId,
            prompt,
            normalizeRunOn(run.runOn),
            scheduledTriggerSource,
            (message) => this.failThread(threadId, message, "dispatch_failed"),
            { ephemeralDispatch: Boolean(run.ownerThreadId), toolPolicy, routineRunId: run.id },
          );
        } catch (error) {
          this.failThread(threadId, error instanceof Error ? error.message : String(error), "dispatch_failed");
        }
      }
    } finally {
      this.ticking = false;
    }
  }

  handleRuntimeEvent(event: RuntimeEvent, opts?: { fallingOver?: boolean }): RoutineRun | null {
    if (this.passive) return null;
    if (
      event.type !== "session.started" &&
      event.type !== "request.opened" &&
      event.type !== "request.resolved" &&
      event.type !== "runtime.error" &&
      event.type !== "turn.retrying" &&
      event.type !== "turn.completed" &&
      !(event.type === "item.completed" && event.itemType === "assistant_text")
    ) {
      return null;
    }
    const run = this.runs.find(
      (r) => !r.coalescedInto && r.threadId === event.threadId && (r.status === "running" || r.status === "waiting"),
    );
    if (!run) return null;
    run.engineId = event.providerInstanceId ?? event.provider;
    run.driver = event.provider;
    if (event.type === "session.started") {
      run.model = event.model ?? undefined;
    } else if (event.type === "request.opened") {
      run.status = "waiting";
    } else if (event.type === "request.resolved") {
      run.status = "running";
    } else if (event.type === "item.completed" && event.itemType === "assistant_text") {
      run.output = event.text.trim().slice(0, 2_000);
    } else if (event.type === "runtime.error") {
      run.error = event.message.slice(0, 500);
      // Remember setup-ness on the run rather than smuggling it through
      // `outcomeCode`.  It used to be written as `auth_required` and then read
      // back at the `turn.completed` arm as `run.outcomeCode === "auth_required"`
      // — which was both lossy (it stood for every setup failure) and
      // destroyed by the failure-code lookup that followed it.
      run.setupFailed = event.setup === true;
    } else if (event.type === "turn.retrying") {
      // the driver will relaunch this same run; a transient blip is not a
      // receipt-worthy failure, so keep the run running and stay quiet
      return null;
    } else if (event.type === "turn.completed") {
      if (opts?.fallingOver) {
        // A fallback dispatch is already launching for this turn: receipt
        // waits for the fallback's own completion, the same way a driver
        // retry keeps the run open.  The caller still gets the run so the
        // fallback can inherit what it needs from it.
        return { ...run };
      }
      run.cost = event.cost;
      run.denials = event.denials;
      const reason = event.stopReason ?? run.error;
      const code = routineFailureCode(reason, run.setupFailed === true, Boolean(event.denials?.length));
      if (code === "cancelled") {
        this.leaveQueued(run, "cancelled");
        run.outcomeCode = "cancelled";
        run.failurePhase = "lifecycle";
        run.finishedAt = this.now();
        // A cancelled scheduled run did not complete, so Sentry sees it the
        // same as an error — that is what lets an owner ask "did today's
        // Housekeeper run actually happen" and get a real answer.
        if (run.sentryCheckInId) this.closeCheckIn(run, run.sentryCheckInId, false);
      } else if (!event.ok) {
        this.failRun(run, reason ?? "The bot did not complete this run", code);
        if (run.ownerThreadId && run.threadId) {
          this.options.deliverEphemeralResult?.({
            ownerThreadId: run.ownerThreadId,
            ephemeralThreadId: run.threadId,
            run,
            ok: false,
            output: run.output,
            error: run.error,
          });
        }
        this.queueTick();
        return { ...run };
      } else {
        run.status = "completed";
        run.outcomeCode = "completed";
        run.failurePhase = undefined;
        run.setupFailed = false;
        run.finishedAt = this.now();
        run.error = undefined;
        if (run.sentryCheckInId) this.closeCheckIn(run, run.sentryCheckInId, true);
      }
      if (run.ownerThreadId && run.threadId && event.ok) {
        this.options.deliverEphemeralResult?.({
          ownerThreadId: run.ownerThreadId,
          ephemeralThreadId: run.threadId,
          run,
          ok: true,
          output: run.output,
          error: run.error,
        });
      }
    } else {
      return null;
    }
    this.save();
    this.emitRun(run);
    if (event.type === "turn.completed") this.queueTick();
    return { ...run };
  }

  failThread(threadId: string, message: string, code = routineFailureCode(message)) {
    if (this.passive) return;
    const run = this.runs.find(
      (r) => !r.coalescedInto && r.threadId === threadId && (r.status === "running" || r.status === "waiting"),
    );
    if (!run) return;
    this.failRun(run, message, code);
    this.deliverEphemeralFailure(run, message);
    this.queueTick();
  }

  private deliverEphemeralFailure(run: RoutineRun, message: string) {
    if (!run.ownerThreadId || !run.threadId) return;
    this.options.deliverEphemeralResult?.({
      ownerThreadId: run.ownerThreadId,
      ephemeralThreadId: run.threadId,
      run,
      ok: false,
      output: run.output,
      error: message,
    });
  }

  /** Fail runs whose turn is no longer in flight. `turnLive` is the harness's
   * view (the bot is busy on this run's thread); a run that only just started
   * gets a grace so the sweep never races the dispatch that marks the bot
   * busy. Returns the receipts it settled. */
  reconcileOrphanedRuns(now = this.now()): RoutineRun[] {
    if (this.passive) return [];
    const live = this.options.turnLive;
    if (!live) return [];
    const orphaned: RoutineRun[] = [];
    for (const run of this.runs) {
      if (run.coalescedInto) continue;
      if (run.status !== "running") continue;
      if (!run.threadId || run.startedAt === undefined) continue;
      if (now - run.startedAt < ORPHAN_GRACE_MS) continue;
      if (live(run)) continue;
      this.failRun(run, "The bot stopped before this run finished");
      orphaned.push({ ...run });
    }
    return orphaned;
  }

  /** Enforce the configured `durationMinutes` hard ceiling on routine runs
   *  so a wedged or runaway turn is interrupted and failed cleanly. A waiting
   *  run is covered only once its turn is no longer live: a waiting run with
   *  a live turn is parked on a person answering, not wedged, and a person
   *  may take longer than the duration limit to answer. */
  enforceDurationDeadlines(now = this.now()): RoutineRun[] {
    if (this.passive) return [];
    const expired: RoutineRun[] = [];
    for (const run of this.runs) {
      if (run.coalescedInto) continue;
      if (run.status !== "running" && run.status !== "waiting") continue;
      if (run.status === "waiting" && this.options.turnLive?.(run)) continue;
      if (run.startedAt === undefined || run.durationMinutes === undefined || !Number.isFinite(run.durationMinutes) || run.durationMinutes <= 0) continue;
      const limitMs = run.durationMinutes * 60_000;
      if (now - run.startedAt < limitMs) continue;
      const reason = `Routine exceeded its ${run.durationMinutes}-minute duration limit`;
      this.failRun(run, reason, "timeout");
      this.deliverEphemeralFailure(run, reason);
      if (run.threadId) {
        void this.options.interruptTurn?.(run.botId, run.threadId, normalizeRunOn(run.runOn)).catch((err) => {
          console.warn("interruptTurn failed:", err instanceof Error ? err.message : String(err));
        });
      }
      expired.push({ ...run });
    }
    if (expired.length > 0) this.queueTick();
    return expired;
  }

  /** Drop a stale hold reason and PUBLISH that, which is the whole point.
   *
   *  Clearing the field in memory leaves the persisted receipt and every
   *  attached client showing the obsolete reason for as long as the skip lasts
   *  — which is the symptom this exists to remove, just with a quieter
   *  mechanism.  A no-op when there was nothing to clear, so a run that was
   *  never held does not emit on every tick. */
  private clearHoldReason(run: RoutineRun): void {
    if (run.holdReason === undefined) return;
    run.holdReason = undefined;
    this.publishedHoldBuckets.delete(run.id);
    this.save();
    this.emitRun(run);
  }

  /** Publish a hold reason only when it changed.  The scheduler ticks every
   *  ten seconds, so an unchanged reason must not rewrite the state file. */
  private setHoldReason(run: RoutineRun, reason: string): void {
    const key = holdReasonDedupKey(reason);
    const seen = this.publishedHoldBuckets.get(run.id);
    if (seen === key) {
      if (run.holdReason !== reason) run.holdReason = reason;
      return;
    }
    this.publishedHoldBuckets.set(run.id, key);
    run.holdReason = reason;
    this.save();
    this.emitRun(run);
  }

  private webhookHotDeferMaxMs(): number {
    const value = this.options.webhookHotDeferMaxMs?.();
    if (value === undefined || !Number.isFinite(value) || value < 0) return DEFAULT_WEBHOOK_HOT_DEFER_MS;
    return value;
  }

  private writeLog(line: string): void {
    (this.options.log ?? console.log)(line);
  }

  /** Move a run out of `queued` and drop the reason it was being held.
   *
   *  The reason is only true while the run is waiting. Every terminal path —
   *  cancelled by a user, a sweep, a deleted bot or a schedule edit, or failed
   *  by `failRun` — has to clear it, or a persisted receipt ends up claiming
   *  "cancelled" and "waiting because its engine is dead" at the same time.
   *  Centralised because there are seven cancel sites and forgetting one is
   *  silent. */
  private leaveQueued(run: RoutineRun, status: "cancelled" | "failed"): void {
    run.status = status;
    run.holdReason = undefined;
    run.hotDeferredAt = undefined;
    this.publishedHoldBuckets.delete(run.id);
  }

  /** Settle a receipt for a bot that is switched Off: skipped, never retried.
   *
   *  `cancelled`, not `missed` or `failed`: both of those are in
   *  ROUTINE_ATTENTION_STATUSES, so an Off bot would light the attention badge
   *  for every Sentry webhook it politely ignored.  The run stays in history
   *  with the reason, which is the whole requirement — a trigger that fires
   *  while the bot is Off is recorded and dropped, not held for later.
   *  Caller saves. */
  private skipForOff(run: RoutineRun, emit = true): void {
    this.leaveQueued(run, "cancelled");
    run.error = BOT_OFF_SKIPPED;
    run.outcomeCode = "bot_off";
    run.failurePhase = "lifecycle";
    run.finishedAt = this.now();
    if (emit) this.emitRun(run);
  }

  /** Engine can never run this queued prompt — record and drop, do not hold. */
  private skipIncapable(run: RoutineRun, reason: string, emit = true): void {
    this.leaveQueued(run, "failed");
    run.error = reason.slice(0, 500);
    run.outcomeCode = "skipped_incapable";
    run.failurePhase = "dispatch";
    run.finishedAt = this.now();
    if (emit) this.emitRun(run);
    this.save();
  }

  /** Whether the bot this run targets is switched Off. */
  private botIsOff(botId: string): boolean {
    return this.options.botState(botId) === "off";
  }

  /** Settle every queued receipt a bot has, because it was just switched Off.
   *  Running and waiting receipts are left alone: a turn that has started
   *  finishes.  Returns the receipts it settled. */
  skipQueuedRunsForBot(botId: string): RoutineRun[] {
    if (this.passive) return [];
    const skipped: RoutineRun[] = [];
    for (const run of this.runs) {
      if (run.botId !== botId || run.status !== "queued") continue;
      this.skipForOff(run);
      skipped.push({ ...run });
    }
    if (skipped.length > 0) this.save();
    return skipped;
  }

  private failRun(run: RoutineRun, message: string, code = routineFailureCode(message)) {
    this.leaveQueued(run, "failed");
    run.error = message.slice(0, 500);
    run.outcomeCode = code;
    run.failurePhase = routineFailurePhase(code);
    run.finishedAt = this.now();
    // Covers every failure path that reaches here: turn.completed !ok, a
    // stalled/orphaned run the sweep gives up on, and a dispatch failure —
    // any run that never opened a check-in (nothing was running yet, or it
    // was not a "schedule" trigger) leaves sentryCheckInId unset and this
    // is a no-op.
    if (run.sentryCheckInId) this.closeCheckIn(run, run.sentryCheckInId, false);
    this.save();
    this.emitRun(run);
    this.options.onRunFailed?.({ ...run });
  }

  private stageCheckInClose(run: RoutineRun, checkInId: string, ok: boolean): void {
    run.pendingClose = {
      status: ok ? "ok" : "error",
      attempts: run.pendingClose?.attempts ?? 0,
      checkInId,
    };
  }

  private closeCheckIn(run: RoutineRun, checkInId: string, ok: boolean): void {
    const canonical = this.runs.find((r) => r.id === run.id) ?? run;
    this.stageCheckInClose(canonical, checkInId, ok);
    if (run !== canonical) {
      run.pendingClose = canonical.pendingClose;
    }
    this.save();
    this.flushNow();
    this.sendCheckInClose(canonical, checkInId, ok);
  }

  private sendCheckInClose(run: RoutineRun, checkInId: string, ok: boolean): void {
    this.options.checkInFinish?.(run, checkInId, ok, (delivered) => {
      this.onCheckInSettled(run.id, delivered);
    });
  }

  private onCheckInSettled(runId: string, delivered: boolean): void {
    const run = this.runs.find((r) => r.id === runId);
    if (!run?.pendingClose) return;
    if (delivered) {
      delete run.pendingClose;
      this.save();
    } else {
      run.pendingClose.attempts = (run.pendingClose.attempts ?? 0) + 1;
      this.save();
    }
  }

  private initialOccurrence(schedule: RoutineSchedule, now: number): number | null {
    // Return the original time, not max(at, now): tick() already decides
    // whether a stale "once" run fires or is recorded as "missed" based on
    // how far past the scheduled time it is. Clamping to now here hides the
    // original schedule from the run receipt (scheduledFor would read "now"
    // instead of the time the user chose) and prevents the 12-hour missed
    // threshold from ever triggering for a "once" routine created late.
    if (schedule.type === "once") return schedule.at;
    return nextOccurrence(schedule, now);
  }

  private newRun(routine: Routine, scheduledFor: number, manual: boolean): RoutineRun {
    const run: RoutineRun = {
      id: randomUUID(),
      routineId: routine.id,
      routineName: routine.name,
      prompt: routine.prompt,
      durationMinutes: routine.durationMinutes,
      toolPolicy: routine.toolPolicy,
      botId: routine.botId,
      runOn: normalizeRunOn(routine.runOn),
      scheduledFor,
      status: "queued",
      manual,
      triggerSource: manual ? "manual" : "schedule",
      sentryMonitorSlug: routine.sentryMonitorSlug,
      createdAt: this.now(),
    };
    this.runs.push(run);
    return run;
  }

  private emitRoutine(routine: Routine) {
    this.options.emit?.({ kind: "routine", routine: this.clientRoutine(routine, this.options.timeZone?.()) });
  }

  private clientRoutine(routine: Routine, effectiveTimeZone?: string): Routine {
    const rest = { ...routine };
    delete rest.sentryMonitorSlug;
    if (rest.schedule.type !== "daily") return { ...rest, schedule: { ...rest.schedule } };
    if (rest.schedule.timeZone) {
      return { ...rest, schedule: { ...rest.schedule }, scheduleTimeZoneSource: "stored" };
    }
    const schedule = effectiveTimeZone
      ? { ...rest.schedule, timeZone: effectiveTimeZone }
      : { ...rest.schedule };
    return { ...rest, schedule, scheduleTimeZoneSource: "host" };
  }

  private emitRun(run: RoutineRun) {
    this.options.emit?.({ kind: "routine.run", run: { ...run } });
    if (!run.coalescedInto) {
      for (const child of this.runs) {
        if (child.coalescedInto !== run.id) continue;
        this.copyCombinedOutcome(child, run);
        this.options.emit?.({ kind: "routine.run", run: { ...child } });
      }
    }
  }

  private copyCombinedOutcome(child: RoutineRun, owner: RoutineRun) {
    child.status = owner.status;
    child.finishedAt = owner.finishedAt;
    child.error = owner.error;
    child.outcomeCode = owner.outcomeCode;
    child.failurePhase = owner.failurePhase;
    child.engineId = owner.engineId;
    child.driver = owner.driver;
    child.model = owner.model;
    child.denials = owner.denials ? [...owner.denials] : undefined;
    child.output = owner.status === "completed" ? `Handled together with ${owner.routineName}` : undefined;
    // Only the owning turn is billable; never duplicate its usage charge.
    child.cost = undefined;
  }

  private matchingRoutineRequestReceipt(request: RoutineRequestCommit): RoutineRequestReceipt | null {
    const receipt = this.routineRequestReceipts.find((candidate) => candidate.requestId === request.requestId);
    if (!receipt) return null;
    if (
      receipt.action !== request.action ||
      receipt.messageId !== request.messageId ||
      receipt.botId !== request.botId ||
      receipt.threadId !== request.threadId ||
      receipt.fingerprintVersion !== request.fingerprintVersion ||
      receipt.fingerprint !== request.fingerprint
    ) {
      throw new Error("Routine request receipt does not match this confirmation card");
    }
    return receipt;
  }

  private rememberRoutineRequest(
    request: RoutineRequestCommit,
    resultId: string,
    appliedAt: number,
  ) {
    const existing = this.matchingRoutineRequestReceipt(request);
    if (existing) {
      if (existing.resultId !== resultId) throw new Error("Routine request receipt has another result");
      return;
    }
    this.routineRequestReceipts.unshift({ ...request, resultId, appliedAt });
  }

  /**
   * A confirmation receipt is only true once the scheduler mutation and its
   * receipt reached the same atomic file. Restore the complete in-memory
   * state if writing or renaming that file fails so a retry cannot mistake an
   * uncommitted action for a durable one.
   *
   * This flushes immediately rather than letting the general debounce apply:
   * confirmation receipts are low-frequency and the whole contract above
   * depends on a failed write throwing HERE, synchronously, so it can be
   * rolled back — a debounced save would report success and fail later, with
   * nothing left to catch it.
   */
  private commitMutation(mutate: () => void): void {
    if (this.passive) throw new Error("Routine manager is passive during placement rollback");
    const before = {
      routines: this.routines.map((routine) => ({ ...routine, schedule: { ...routine.schedule } })),
      runs: this.runs.map((run) => ({ ...run, denials: run.denials ? [...run.denials] : undefined })),
      receipts: this.routineRequestReceipts.map((receipt) => ({ ...receipt })),
      holdBuckets: new Map(this.publishedHoldBuckets),
    };
    try {
      mutate();
      this.save();
      this.flushNow();
    } catch (error) {
      this.routines = before.routines;
      this.runs = before.runs;
      this.routineRequestReceipts = before.receipts;
      this.publishedHoldBuckets.clear();
      for (const [id, bucket] of before.holdBuckets) this.publishedHoldBuckets.set(id, bucket);
      throw error;
    }
  }

  private save() {
    const byId = new Map(this.runs.map((run) => [run.id, run]));
    for (const run of this.runs) {
      const owner = run.coalescedInto ? byId.get(run.coalescedInto) : undefined;
      if (owner) this.copyCombinedOutcome(run, owner);
    }
    const receiptResultIds = this.routineRequestReceipts
      .filter((receipt) => receipt.action === "run_now")
      .map((receipt) => receipt.resultId);
    this.runs = retainRoutineRuns(this.runs, ROUTINE_RUN_TERMINAL_SAFETY_CAP, receiptResultIds, {
      maxAgeMs: ROUTINE_RUN_RETENTION_MS,
      nowMs: this.now(),
    });
    boundStalePromptSnapshots(this.runs, PROMPT_SNAPSHOT_LIMIT, receiptResultIds);
    this.scheduleFlush();
  }

  private scheduleFlush(): void {
    this.dirty = true;
    if (this.saveTimer) return;
    this.saveTimer = setTimeout(() => this.flushFromTimer(), SAVE_DEBOUNCE_MS);
    this.saveTimer.unref?.();
  }

  /** The debounce timer's flush.  A throw here would be an uncaught exception
   * in a timer callback, so a failed write is logged instead; `dirty` stays
   * set, and the next save() or the shutdown flush retries the whole file. */
  private flushFromTimer(): void {
    this.saveTimer = null;
    try {
      this.flushNow();
    } catch (error) {
      console.error("routines: debounced save failed; the next save or shutdown retries it", error);
    }
  }

  /** Synchronous, immediate write-through — bypasses the debounce for
   * tests that assert on-disk state right after a mutation (including a
   * fresh `new RoutineManager` against the same file, which reads whatever
   * is on disk right now) and for the shutdown path, so a pending
   * coalesced save is never lost when the process exits. A no-op when
   * nothing is dirty. */
  flushNow(): void {
    if (this.passive) return;
    if (this.saveTimer) {
      clearTimeout(this.saveTimer);
      this.saveTimer = null;
    }
    if (!this.dirty) return;
    if (this.writesRefused) {
      // `dirty` stays set on purpose.  It is cleared only after a write lands, so a refused write
      // leaves the pending state marked exactly as a failed write would — a later flush, once the
      // owner has fixed the file, still tries to persist it.  Clearing it here would report a save
      // that never happened as done, and the refusal is logged once per file either way.
      logRefusedSave(this.file);
      return;
    }
    mkdirSync(dirname(this.file), { recursive: true });
    writeFileAtomic(this.file, JSON.stringify({
      version: 1,
      routines: this.routines,
      runs: this.runs,
      routineRequestReceipts: this.routineRequestReceipts,
    } satisfies RoutineFile));
    // Cleared only after the write lands: a failed write throws (so
    // commitMutation can roll back) with the pending state still marked.
    this.dirty = false;
  }
}
