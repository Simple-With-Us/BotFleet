// Bot + thread persistence. bots.json holds bot records (including the
// thread→instance binding and per-instance resume cursors — upstream's
// ProviderSessionDirectory, recipe step 6: persist the binding from day
// one). messages-<threadId>.json holds the folded transcript.
import { existsSync, readFileSync, mkdirSync, rmSync, statSync, unlinkSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import { z } from "zod";

import { isDelegationMessage } from "../shared/delegation-message.ts";
import { botIsOff, parseFleetPowerSnapshot, type FleetPowerSnapshot } from "../shared/bot-power.ts";
import { writeFileAtomic } from "./atomic.ts";
import { canonicalTrustedPath, landsInCredentialDir } from "./bot-cwd.ts";
import { peerAllowKey, type PeerAction } from "./peer-approval-key.ts";
import { DATA_DIR, LEGACY_HOME_DATA_DIRS } from "./config.ts";
import { rosterIsOnHold } from "./data-faults.ts";
import * as mdb from "./message-db.ts";
import type { JsonValue } from "./schema.ts";
import { interpretRecordList, loadGuarded, logRefusedSave } from "./store-guard.ts";
import { workspaceDir } from "./workspace.ts";
import {
  consumeContextRebuild as spendContextRebuildEntry,
  cursorWriteIsCurrent,
  requestContextRebuild as issueContextRebuildEntry,
} from "./turn-context.ts";
import { newId, type CloudBackend, type ModelSelection, type ThreadId, type TurnBillingMode } from "./contracts.ts";
import type { StoredMcpServer } from "./mcp-registry.ts";
import { pickBotName } from "./names.ts";
import { redactSecretsInText } from "./redact.ts";
import { botAvatarProfile, type BotAvatarCrop, type BotAvatarRecolorable } from "../shared/bot-avatar.ts";
import { isSnoozeExpired, SNOOZE_UNTIL_ACTIVITY } from "../shared/thread-snooze.ts";
import { applyArchive, isThreadArchived } from "../shared/thread-archive.ts";
import { withoutNestedFallbacks } from "../shared/model-limits.ts";
import type { BotVoices } from "../shared/bot-voice.ts";
import type { SignInRequestCardData } from "../shared/sign-in-request.ts";
import type { ConnectorToolGrant } from "../shared/connector-tools.ts";
import type { RoutineRequestCardData } from "../shared/routine-request.ts";
import type { ContextBudgetKind, ContextPolicy } from "../shared/bot-profile.ts";
import { interruptedHelper, type HelperTranscript } from "../shared/helpers.ts";
import type { ToolKind } from "../shared/tool-activity.ts";
import type { ContextInjectionRef } from "../shared/context-injection.ts";
import type { FileComment } from "../shared/file-comment.ts";
import {
  simpleMergeConflicts,
  simpleMergeRefusal,
  taskWorkspaceContextsMatch,
  taskWorkspaceMergeSkipReason,
  type TaskWorkspaceContext,
} from "../shared/task-workspace-context.ts";
import {
  applyOwnerDirective,
  classifyModel,
  lineageNotice,
  OWNER_DIRECTED_DEFAULT_PRIMARY,
  OWNER_DIRECTED_LATEST,
  reconcileChain,
  resumeKeepsStartedModel,
  type LineageChange,
  type LineageContext,
} from "../shared/model-lineage.ts";
import { mergeTaskStats, type TurnStatsSample } from "./turn-stats.ts";
import { customModelSkip } from "./model-lineage.ts";
import { isRetiredModelId, rewriteModelSelection, rewriteRetiredModelId } from "./retired-model-ids.ts";
import { automationRolloverSeedText } from "./automation-rollover.ts";
import type { ToolPolicy } from "./tool-policy.ts";

export type BotColor =
  | "green"
  | "blue"
  | "red"
  | "orange"
  | "purple"
  | "cyan"
  | "pink"
  | "yellow"
  | "teal"
  | "coral"
  | "white"
  | "black";

/**
 * The face a bot rests on, as one of the engine's state names. Kept as a plain
 * string rather than a union: bots saved under the app's earlier ten-face
 * vocabulary still carry those names, and the client resolves both on read.
 */
export type BotExpression = string;

/** @deprecated Prefer BotColor. */
export type MausColor = BotColor;
/** @deprecated Prefer BotExpression. */
export type MausExpression = BotExpression;

export interface OptionCardData {
  title: string;
  subtitle: string;
  options: string[];
  answered?: string;
  dismissed?: boolean;
  /** Present when this card is a live provider ask (approval/question). */
  requestId?: string;
  /** permission cards: the tool being requested, so the card can show what
   * is actually being asked and offer "always allow this tool". */
  tool?: string;
  /** why this stopped despite auto mode (destructive-looking command) */
  held?: string;
  /** the narrow grant "always allow" remembers, e.g. "Bash:git" */
  allowKey?: string;
  /** When true, always-allow on this card needs an extra write-tool warning. */
  allowKeyWarnWrite?: boolean;
  /** Local actions never share remembered grants with cloud/tool approvals. */
  approvalScope?: "local-computer" | "disposable-computer";
  /** A durable chat-created routine proposal. The scheduler only applies it
   * after this card is explicitly confirmed by the user. */
  routineRequest?: RoutineRequestCardData;
}

export interface ConnectorCardData {
  /** Composio toolkit slug. It is validated server-side before every action. */
  slug: string;
  label: string;
  description: string;
  status: "required" | "authorizing" | "connected" | "failed";
  /** Cards created by one agent request resume together after all connect. */
  resumeKey: string;
  error?: string;
  dismissed?: boolean;
  resumed?: boolean;
}

export interface SecretRequestCardData {
  /** Fixed allowlisted credential id; never an arbitrary config path. */
  target: import("../shared/credential-request.ts").CredentialTargetId;
  label: string;
  description: string;
  placeholder: string;
  helpUrl: string;
  requestKey: string;
  provided?: boolean;
  dismissed?: boolean;
  resumed?: boolean;
  error?: string;
}

export interface Message {
  id: string;
  /** `system` is auto-delivered instructions (routine, webhook, resource).
   * Never a person typing — the model still sees it as the turn prompt. */
  role: "bot" | "user" | "system";
  /** For a `system` message: what actually fired it (mirrors
   * RoutineRunTrigger from ./routines.ts, inlined here so store.ts does not
   * depend on the routines module).  Lets the UI show an accurate subtitle
   * ("Run Now", "Resource Alert", "Webhook") instead of guessing from text,
   * and instead of collapsing every non-webhook/imessage system message
   * into a generic "Routine" label regardless of what actually triggered
   * it. */
  automationSource?: "schedule" | "manual" | "webhook" | "resource" | "delegation" | "imessage" | "job" | "zulip";
  /** On a routine's prompt message:  the routine's command allowlist
   *  (server/tool-policy.ts), so a re-dispatch of this message is held to it. */
  toolPolicy?: ToolPolicy;
  kind: "text" | "options" | "activity" | "screen" | "connector" | "secret" | "sign-in";
  text?: string;
  /** The model that actually generated this reply; absent on legacy rows. */
  modelSelection?: { instanceId: string; model: string };
  /** Persisted audio clips for this exact reply, in playback order.  They
   * belong to `audioVoice`, or to the owner's shared voice on rows written
   * before audioVoice existed (server/tts/message-audio.ts). */
  audio?: Array<{ path: string; mime: string }>;
  /** The voice `audio` was synthesized with. */
  audioVoice?: string;
  /** Clips for a device voice that differs from the owner's shared voice,
   * keyed by voice id, so a Mac and an iPhone with different hosted voices
   * do not overwrite (and re-bill) each other's clips. */
  audioByVoice?: Record<string, Array<{ path: string; mime: string }>>;
  /** The text this reply's voice reads, and its stored clips were made from. */
  voiceText?: string;
  /** What voiceText is: "written" (the reply as written, the "off" mode) or
   * "summary" (the distiller path, the default).  Absent on rows from before
   * karaoke, whose voiceText is reused as a summary (shared/spoken-script.ts). */
  voiceTextKind?: "written" | "summary";
  /** Original incoming microphone recording and recognizer output never change. */
  recording?: { path: string; mime: "audio/wav"; transcript: string; engine: "apple-on-device" };
  /** Corrections are annotations, not edits to the audio or original transcript. */
  recordingReview?: { correction?: string; comment?: string; updatedAt: number };
  /** Comments the person left on a file this message referenced: where in
   *  the file the selection sits, the exact quoted text, and what the person
   *  wrote about it.  Stored beside the message rather than inside its text,
   *  so the bubble stays the person's words and the prompt can fold the
   *  quotes in as data (shared/file-comment.ts). */
  fileComments?: FileComment[];
  /** Reserved for a later configured translator; never implies a translation ran. */
  translation?: { language: string; text: string; provider: string };
  card?: OptionCardData;
  connector?: ConnectorCardData;
  secret?: SecretRequestCardData;
  /** A website sign-in the person completes on the computer.  Never a password. */
  signIn?: SignInRequestCardData;
  /** activity messages: tool name + outcome. `spoken` is the same chip as
   * a phrase a voice can read ("reading a file") — computed once here so
   * call mode never has to re-derive it from the raw tool name, and absent
   * for chips not worth interrupting the ear for. */
  /** `setup` marks an error the user fixes by installing or configuring
   * something — the UI offers setup instead of a retry that cannot work. */
  tool?: {
    name: string;
    ok?: boolean;
    spoken?: string;
    setup?: boolean;
    /** what the step acted on — the path, command, pattern or URL the
     * engine already reported.  Clipped and home-shortened at the driver
     * boundary (`shared/tool-activity.ts`), never the whole payload: the
     * renderer holds every message of every thread, so a transcript row
     * carries a headline, not the evidence. */
    target?: string;
    /** coarse class of work, for the row's icon and verb */
    kind?: ToolKind;
    /** one line of what came back, or why it failed */
    detail?: string;
    /** wall time from start to completion, milliseconds */
    durationMs?: number;
    /** the keys that find this step's full input and output in the harness's
     * side store (`GET /api/threads/:id/items/:itemId/io`).  Absent on rows
     * recorded before that store existed; the row then says so. */
    itemId?: string;
    turnId?: string;
    /** The helper (native subagent) step this one ran inside: the parent
     * row's `itemId`.  The chat nests the row under that parent instead of
     * interleaving parallel helpers' steps with the bot's own. */
    parentItemId?: string;
  };
  /** The helper card for the row that started an engine-native helper
   * (jobs P3).  Absent on an ordinary step. */
  helper?: HelperTranscript;
  /** What the harness put in front of the model for THIS turn that the person
   * did not type — memory, selected skills, a quoted reply, a replayed
   * conversation (shared/context-injection.ts).  One short record each: a
   * source, a redacted one-line preview and a size.  The full text lives in the
   * side store and is fetched when a row opens.  Set on the user message that
   * started the turn, so the chat can show the rows right under it. */
  contextInjections?: ContextInjectionRef[];
  /** user messages sent INTO a running turn (capabilities.queueing): the
   * model saw it mid-turn, so the transcript marks it — a reader should
   * know the reply above it may already account for this line */
  steered?: boolean;
  /** screen messages: a frame of the bot's computer (base64 image) */
  png?: string;
  mime?: string;
  /** Marks a row that belongs to a slash command rather than to the
   * conversation.  `id` ties together the rows of one invocation: the
   * `invocation` (what was typed), the `reply` (what BotFleet answered) and the
   * `output` (what the engine's own command printed).  A marked row is drawn as
   * a command chip or card, and is never replayed to a model: it is left out of
   * the transcript a turn is built from.  Clients that predate the marker show
   * a plain bubble. */
  command?: {
    id: string;
    name: string;
    source: "botfleet" | "engine";
    role: "invocation" | "reply" | "output";
    surface: "desktop" | "ios" | "imessage" | "linq";
    ok?: boolean;
  };
  at: number;
  /** the message this one follows; null = thread root. Edited messages
   * share a parentId with the version they replace — that's a fork. */
  parentId?: string | null;
  /** Optional flat reply reference. Unlike parentId this never changes the
   * conversation branch; it only quotes one earlier text message inline. */
  replyToId?: string;
  /** group threads: which member said this (sender attribution). */
  from?: { botId: string; name: string; color: string };
  /** emoji reactions; by = "user" or a member botId. */
  reactions?: Array<{ emoji: string; by: string }>;
  /** comm chips: "Messaged @X" in the caller's chat, linking to the
   * bot⇄bot channel where the exchange is mirrored. */
  comm?: { groupId: string; withBotId: string; withName: string; withColor: string };
  /** user messages sent while the bot was mid-turn, waiting in the
   * steer-queue to auto-send on settle. Cleared when the drain consumes
   * them; a true stranded by a restart is inert because the client only
   * shows the affordance while the bot is busy. */
  queued?: boolean;
  /** steer-queue entry this drained user line came from. The client pending
   * chip matches on this id, not on equal text. Absent on ordinary sends. */
  queueId?: string;
  /** The originating client's correlation for this accepted user submission. */
  clientNonce?: string;
  /** A "Job Finished" row (background jobs P1): an `activity` message whose
   * `tool` chip still reads sensibly to a client that predates this field,
   * plus what the chat needs to draw the row.  Never output: that is read
   * over `/api/jobs/:id/output`. */
  job?: import("../shared/jobs.ts").JobRowData;
}

export type GroupDefaultResponder =
  | { kind: "member"; botId: string }
  | { kind: "everyone" }
  | { kind: "mentions" };

/** One independent conversation inside a user-created channel. Channel
 * membership and instructions stay on GroupRecord; transcript-bound state
 * lives here so switching tasks never moves a pin or working directory into
 * another provider context. */
export interface GroupTaskRecord {
  threadId: ThreadId;
  title: string;
  createdAt: number;
  /** Carried over when an archived conversation moves into a channel, so a
   * move never puts a thread back in the active list on its own.  A channel
   * has no way to unarchive yet;  the stamp waits for the thread to come back
   * to a bot, or for the channel half of this feature. */
  archivedAt?: number;
  pinnedCwd?: string | null;
  pinnedMessageId?: string;
  /** Explicit App binding preserved when a private task moves into a room. */
  workspaceContext?: TaskWorkspaceContext;
}

type TaskFallback = "recently-written" | "task-order";

/** Deletion reopens a visible conversation. Internal merges preserve their
 * established ordering while they fold multiple tasks into a destination. */
function replacementTask<T extends Pick<GroupTaskRecord, "threadId" | "archivedAt">>(
  remaining: readonly T[], fallback: TaskFallback,
): T | undefined {
  if (fallback === "task-order") return remaining[0];
  const visible = remaining.filter((task) => !isThreadArchived(task.archivedAt));
  const recent = mdb.mostRecentlyWrittenThread(visible.map((task) => task.threadId));
  return visible.find((task) => task.threadId === recent) ?? visible[0] ?? remaining[0];
}

/** A room: a shared thread where several bots + the user talk. Plain
 * messages follow `defaultResponder`; explicit @mentions always override it.
 * The bulletin is the room's shared instructions — every member's turn gets
 * it as part of its system prompt. */
export interface GroupRecord {
  id: string;
  /** The active task's thread. Direct-message channels remain single-threaded. */
  threadId: ThreadId;
  /** User-created channels have independent tasks, newest first. */
  tasks?: GroupTaskRecord[];
  name: string;
  avatarUrl?: string | null;
  avatarCrop?: "circle" | "rounded" | "square" | "mascot" | null;
  memberIds: string[];
  defaultResponder: GroupDefaultResponder;
  bulletin: string;
  unread: boolean;
  createdAt: number;
  /** true for auto-created bot⇄bot channels (ask_bot exchanges live here;
   * the user can open the channel and chip in) */
  dm?: boolean;
  /** transient: the member currently running a turn (never persisted) */
  busyBotId?: string | null;
  /** the room's shared desk: where member turns run their shell tools,
   * overriding each member's own folder. The room pins its own copy on its
   * first turn (pinnedCwd). Absent = each member's own default. */
  cwd?: string;
  /** Auxiliary / additional workspace folders for multi-repo channels. */
  extraCwds?: string[];
  /** Compatibility mirror of the active task's pinned folder. */
  pinnedCwd?: string | null;
  /** Compatibility mirror of the active task's pinned message. */
  pinnedMessageId?: string;
  /** sidebar section heading this room is filed under; shares the bots'
   * namespace so one heading can hold a project's room and its people */
  section?: string;
  /** New user-created rooms start with setup pending. Null timestamps are
   * intentional: records from before room setup has existed omit both keys
   * and remain immediately usable. */
  setupCompletedAt?: number | null;
  setupSkippedAt?: number | null;
}

/** One task = one conversation with its own context.
 *
 * A bot used to be a single endless thread, which meant every job
 * contaminated the next and the only way to get a clean slate was to
 * clone the bot. A task is that clean slate: its own thread, its own
 * transcript, and — the part that actually matters — its own provider
 * session. Sharing resume cursors between tasks would resume the other
 * task's session and quietly undo the whole thing. */
export interface TaskRecord {
  threadId: ThreadId;
  title: string;
  createdAt: number;
  /** provider-native continuation per instance, for THIS task only */
  resumeCursors: Record<string, unknown>;
  /** which instance dispatched the most recent turn. A cursor alone can't
   * say whether an engine's session is current — another engine may have
   * taken turns since — so this is what decides an inline replay. Absent
   * on tasks from before the field existed. */
  lastInstanceId?: string;
  /** what this task has spent: banked once per turn from turn.completed */
  usage?: TaskUsage;
  /** Timing aggregate banked with `usage` at each settled turn. */
  stats?: TaskStats;
  /** Per-instance breakdown of `usage`, banked from the selection that
   *  ACTUALLY ran each turn (post-fallback), so cost attribution follows
   *  the engine that ran, not the configured one.  Absent on records from
   *  before the field existed; those attribute whole-task, by the
   *  configured selection. */
  usageByInstance?: Record<string, InstanceUsage>;
  /** the folder this task's turns run in.  New tasks snapshot a bot-specific
   * `cwd` when present; otherwise dispatch can still apply its workspace
   * fallback.  Pinned, not read live: Claude keeps sessions per project
   * directory and Codex threads carry their cwd, so a folder that moved
   * under a live session would break resume.  `null` = explicitly pinned to
   * the default (home); absent = not pinned yet. */
  cwd?: string | null;
  /** Creation-time App and local checkout snapshot, independent of bot defaults. */
  workspaceContext?: TaskWorkspaceContext;
  /** Optional engine for this conversation.  Absent means the bot's own
   * modelSelection.  Used in Projects mode so a thread is not a named bot. */
  modelSelection?: ModelSelection;
  /** The model selection that actually ran on the most recent turn (post-fallback). */
  activeModelSelection?: ModelSelection;
  /** Stable identity for a webhook, resource trigger, or routine so a
   * re-fire appends here instead of minting another task.  Shape is
   * `webhook:<id>` or `routine:<id>` from `automationThreadKey`. */
  automationKey?: string;
  /** Extra automation keys folded in by `mergeBotTasks` when the task that
   * originally owned them was merged into this one.  A merged source's key
   * (and its own aliases) move here rather than being dropped, so the next
   * firing still finds this task through `taskByAutomationKey` instead of
   * falling through to the run-history fallback (which fails once the
   * source task is gone) and minting a duplicate. */
  automationKeyAliases?: string[];
  /** This thread is asleep: 0 sleeps until the thread does anything again,
   * a timestamp sleeps until that moment, and absent means awake.  Narrower
   * than the bot-wide snooze in `server/routines.ts` — the bot keeps working
   * its other threads.  See `shared/thread-snooze.ts`. */
  snoozedUntil?: number;
  /** This thread is archived: a timestamp is when it was put away, and
   * absent means it is not archived.  Archiving hides ONE conversation from
   * the active list and never stops it — the transcript, the provider
   * session and the automation keys all stay, so a routine or a webhook
   * that fires into it still appends to it.  It is reversible, and nothing
   * unarchives a thread on its own.  See `shared/thread-archive.ts`. */
  archivedAt?: number;
}

export interface TaskUsage {
  input: number;
  output: number;
  /** The part of `input` the provider served from its prompt cache — context
   * the model re-read rather than fresh text. Every turn resends the whole
   * conversation plus the system prompt and tool schemas, so on a chatty
   * thread this is most of `input`. Absent on records from older builds. */
  cachedInput?: number;
  /** null until any turn reports a cost — most engines never do. Records
   * written by builds before cost existed lack the field; read as null. */
  costUsd: number | null;
  turns: number;
  /** The input tokens of the most recent settled turn that reported any, which
   * is how full the model's context window was after it (cache reads count:
   * they fill the window).  Unlike `input`, it is not a running total.  Absent
   * until a turn reports input. */
  lastInput?: number;
  /** The context window the engine reported with that turn (`usage_update.size`).
   * Absent when the engine did not send one.  Not a catalog guess. */
  contextWindow?: number;
}

/** Running timing aggregate for one task, banked at each settled turn from
 *  the harness's own wall clock (no driver reports timing).  Aggregates only —
 *  never a per-turn array — so it stays a few bytes however long the thread
 *  runs.  Durations are milliseconds.  Absent on tasks from before it
 *  existed; those show nothing until their next turn. */
export interface TaskStats {
  /** Settled turns this aggregate covers (may be fewer than `usage.turns`). */
  turns: number;
  /** Tool steps run across those turns. */
  steps: number;
  /** Wall time neither in a tool nor waiting on a person. */
  modelMs: number;
  /** Wall time with a tool in flight (parallel tools overlap, not sum). */
  toolMs: number;
  /** Sum and count of time-to-first-token samples; turns that streamed
   *  nothing contribute no sample. */
  ttftMsSum?: number;
  ttftSamples?: number;
  /** Output tokens and model time of the turns that reported an output
   *  figure — the pair tok/s is derived from, so a turn without output
   *  tokens never drags the rate toward zero. */
  tpsTokens?: number;
  tpsMs?: number;
}

/** Per-instance usage bucket: the running tally plus the registry engine
 *  (driver kind) resolved when the turn banked — so attribution survives
 *  the connection being deleted — and a per-model breakdown so pricing
 *  and session rows can follow the model that actually ran. */
export type InstanceUsage = TaskUsage & {
  engineId?: string;
  byModel?: Record<string, TaskUsage>;
};

/** Room buckets add the most-recent-turn timestamp for period windows. */
export type RoomUsage = InstanceUsage & { lastAt: number };

/** Merge one settled turn into a running usage tally.  Shared by the
 *  per-task ledger, its per-instance breakdown, and the per-bot room
 *  ledger so all three clean and accumulate identically. */
function mergeTaskUsage(
  prev: TaskUsage | undefined,
  turn: { input?: number; output?: number; cachedInput?: number; costUsd: number | null; billingMode?: TurnBillingMode },
): TaskUsage {
  const base: TaskUsage = { input: 0, output: 0, costUsd: null, turns: 0, ...prev };
  const cost = turn.billingMode !== "estimated" && typeof turn.costUsd === "number" && Number.isFinite(turn.costUsd)
    ? turn.costUsd
    : null;
  const prevCost = typeof base.costUsd === "number" ? base.costUsd : null;
  // providers occasionally report NaN or a negative on a partial turn —
  // never let that poison a running tally
  const clean = (n: number | undefined) => (typeof n === "number" && Number.isFinite(n) ? Math.max(0, Math.trunc(n)) : 0);
  // the cached share exists on a record only once a driver has reported
  // it — a driver that never does leaves the record shaped as before
  const cachedKnown = typeof base.cachedInput === "number" || typeof turn.cachedInput === "number";
  const prevInput = clean(base.input);
  const turnInput = clean(turn.input);
  const nextCachedInput = Math.min(clean(base.cachedInput), prevInput)
    + Math.min(clean(turn.cachedInput), turnInput);
  return {
    input: prevInput + turnInput,
    output: base.output + clean(turn.output),
    ...(cachedKnown ? { cachedInput: nextCachedInput } : {}),
    costUsd: cost === null ? prevCost : (prevCost ?? 0) + cost,
    turns: base.turns + 1,
  };
}

/** A custom connection can be deleted and recreated under the same slug
 *  with a DIFFERENT driver.  Banking the new turns into the same bucket
 *  would re-attribute the old usage to the new engine, so an engine change
 *  on an already-banked instance forks the bucket onto a suffixed key.
 *  The same holds for a pre-upgrade bucket with turns but no engineId:
 *  stamping it with whatever engine banks next would re-attribute history
 *  that may belong to a different (possibly deleted) driver, so it forks
 *  too — the legacy bucket keeps its honest "unknown engine" shape. */
function forkKey(
  byInstance: Record<string, InstanceUsage>,
  instanceId: string,
  meta?: { engineId?: string; model?: string },
): string {
  const prev = byInstance[instanceId];
  if (meta?.engineId) {
    if (prev?.engineId && prev.engineId !== meta.engineId) {
      return `${instanceId}~${meta.engineId}`;
    }
    if (!prev?.engineId && (prev?.turns ?? 0) > 0) {
      return `${instanceId}~${meta.engineId}`;
    }
  }
  return instanceId;
}

/** Merge one settled turn into a per-instance bucket, preserving any
 *  engineId/byModel the bucket already carries. */
function mergeInstanceUsage(
  prev: InstanceUsage | undefined,
  turn: { input?: number; output?: number; cachedInput?: number; costUsd: number | null; billingMode?: TurnBillingMode },
  meta?: { engineId?: string; model?: string },
): InstanceUsage {
  const out: InstanceUsage = mergeTaskUsage(prev, turn);
  const engineId = meta?.engineId ?? prev?.engineId;
  if (engineId) out.engineId = engineId;
  if (meta?.model) {
    out.byModel = { ...(prev?.byModel ?? {}) };
    out.byModel[meta.model] = mergeTaskUsage(prev?.byModel?.[meta.model], turn);
  } else if (prev?.byModel) {
    out.byModel = prev.byModel;
  }
  return out;
}

/** Sum two banked per-model usage rows into one.  Totals add; cost stays
 *  null only while both sides are unpriced — null, or absent on a row
 *  written before the field existed (a row that never priced does not
 *  zero one that did); the last-turn markers (lastInput, contextWindow)
 *  keep the surviving row's values, falling back to the folded row's. */
function sumBankedModelUsage(into: TaskUsage, from: TaskUsage): TaskUsage {
  const intoCost = into.costUsd ?? null;
  const fromCost = from.costUsd ?? null;
  const out: TaskUsage = {
    input: into.input + from.input,
    output: into.output + from.output,
    costUsd: intoCost === null && fromCost === null ? null : (intoCost ?? 0) + (fromCost ?? 0),
    turns: into.turns + from.turns,
  };
  if (into.cachedInput !== undefined || from.cachedInput !== undefined) {
    out.cachedInput = (into.cachedInput ?? 0) + (from.cachedInput ?? 0);
  }
  if (into.lastInput !== undefined || from.lastInput !== undefined) {
    out.lastInput = into.lastInput ?? from.lastInput;
  }
  if (into.contextWindow !== undefined || from.contextWindow !== undefined) {
    out.contextWindow = into.contextWindow ?? from.contextWindow;
  }
  return out;
}

/** Fold every retired id's banked row in a per-model breakdown onto its
 *  live successor (retired-model-ids.ts), merging with the successor's
 *  own row when one exists.  A row the caller's guard claims — an
 *  instance's own custom catalog row that reuses the retired spelling —
 *  is left alone, mirroring the selection rewrite's custom skip.
 *  Returns whether anything moved. */
function foldRetiredModelUsage(
  byModel: Record<string, TaskUsage> | undefined,
  skip?: (model: string) => boolean,
): boolean {
  if (!byModel) return false;
  let changed = false;
  for (const model of Object.keys(byModel)) {
    if (!isRetiredModelId(model)) continue;
    if (skip?.(model)) continue;
    const row = byModel[model]!;
    delete byModel[model];
    const successor = rewriteRetiredModelId(model);
    const existing = byModel[successor];
    byModel[successor] = existing ? sumBankedModelUsage(existing, row) : row;
    changed = true;
  }
  return changed;
}

/** Everything the BOT authored is scrubbed of content-shaped secrets before
 * it is stored: its reply text, a tool title (an ACP engine's title can be
 * the whole command line), a permission card's summary. What the user typed
 * is theirs and stays as typed. Stored, not just displayed: the transcript
 * is replayed into every rebuild, and a leaked key would otherwise be
 * permanent. */
function redactBotAuthored<T extends Omit<Message, "id" | "at"> & { at?: number }>(message: T): T {
  if (message.role !== "bot") return message;
  const out = { ...message };
  if (typeof out.text === "string") out.text = redactSecretsInText(out.text);
  if (out.tool?.name) out.tool = { ...out.tool, name: redactSecretsInText(out.tool.name) };
  if (out.card) {
    const card = { ...out.card } as OptionCardData & { summary?: string };
    card.title = redactSecretsInText(card.title);
    if (typeof card.subtitle === "string") card.subtitle = redactSecretsInText(card.subtitle);
    if (typeof card.summary === "string") card.summary = redactSecretsInText(card.summary);
    if (typeof card.held === "string") card.held = redactSecretsInText(card.held);
    // Routine definitions are executable bot-authored text stored behind the
    // visible summary. Scrub the durable payload too so nesting it on a card
    // cannot bypass the transcript's secret-redaction boundary.
    if (card.routineRequest) {
      const operation = card.routineRequest.operation;
      card.routineRequest = {
        ...card.routineRequest,
        operation: operation.action === "create"
          ? {
              ...operation,
              routine: {
                ...operation.routine,
                name: redactSecretsInText(operation.routine.name),
                instructions: redactSecretsInText(operation.routine.instructions),
              },
            }
          : operation.action === "update"
            ? {
                ...operation,
                changes: {
                  ...operation.changes,
                  ...(typeof operation.changes.name === "string"
                    ? { name: redactSecretsInText(operation.changes.name) }
                    : {}),
                  ...(typeof operation.changes.instructions === "string"
                    ? { instructions: redactSecretsInText(operation.changes.instructions) }
                    : {}),
                },
              }
            : { ...operation },
      };
    }
    out.card = card;
  }
  if (out.connector) {
    out.connector = {
      ...out.connector,
      label: redactSecretsInText(out.connector.label),
      description: redactSecretsInText(out.connector.description),
      error: out.connector.error ? redactSecretsInText(out.connector.error) : undefined,
    };
  }
  if (out.secret) {
    out.secret = {
      ...out.secret,
      label: redactSecretsInText(out.secret.label),
      description: redactSecretsInText(out.secret.description),
      error: out.secret.error ? redactSecretsInText(out.secret.error) : undefined,
    };
  }
  if (out.signIn) {
    out.signIn = {
      ...out.signIn,
      reason: redactSecretsInText(out.signIn.reason),
      error: out.signIn.error ? redactSecretsInText(out.signIn.error) : undefined,
    };
  }
  return out;
}

/** What changed, emitted by the store itself right after each write. The
 * server maps these onto its SSE frames in ONE place, so no mutation path
 * can persist without the app hearing about it — the two-write-paths bug
 * (persist without emit → UI drifts; emit without persist → a restart
 * loses what the user just watched) is closed by construction. Bot and
 * group changes carry only the id: the wire shape (cursor stripping) is
 * the caller's business. */
export type BotActivity = "working" | "waiting-on-you" | "idle" | "no-signal" | "dead";
/** The states in which the bot cannot take a new message. */
export const ACTIVITY_BUSY: ReadonlySet<BotActivity> = new Set(["working", "waiting-on-you", "no-signal"]);

export type StoreChange =
  | { type: "message"; threadId: string; message: Message }
  | { type: "messages"; threadId: string; messages: Message[] }
  | { type: "message.patch"; threadId: string; message: Message; roomRequestChanged?: boolean }
  | { type: "thread"; threadId: string; activeLeafId: string }
  | { type: "thread.deleted"; threadId: string }
  | { type: "bot"; botId: string }
  | { type: "bot.deleted"; botId: string }
  | { type: "group"; groupId: string }
  | { type: "group.deleted"; groupId: string };

/** What a task is called before its first message names it. */
export const UNTITLED_TASK = "New task";

/** A task's name, taken from the first thing you asked it to do. */
export function titleFromMessage(text: string): string {
  const line = text.trim().split("\n")[0]!.trim();
  return line.length > 48 ? `${line.slice(0, 47)}…` : line || UNTITLED_TASK;
}

export interface BotRecord {
  /** Shared-room turns this bot spoke, banked per engine instance (room
   *  threads are not bot tasks, so they cannot live on the task ledger).
   *  `lastAt` is the most recent turn in the bucket, for period windows. */
  roomUsageByInstance?: Record<string, RoomUsage>;
  id: string;
  /** the ACTIVE task's thread — everything that runs a turn reads this */
  threadId: ThreadId;
  /** every task this bot has, newest first */
  tasks?: TaskRecord[];
  name: string;
  title: string;
  description: string;
  notifications: boolean;
  color: BotColor;
  mascotExpression?: BotExpression | null;
  /** App-owned attachment served as this bot's custom profile image. */
  avatarUrl?: string;
  /** Mascot, or the crop applied to avatarUrl. */
  avatarCrop?: BotAvatarCrop;
  /** none | shell | full — how much of the avatar the Color row may recolour. */
  recolorable?: BotAvatarRecolorable;
  unread: boolean;
  modelSelection: ModelSelection;
  /** The model selection that actually ran on the most recent turn (post-fallback). */
  activeModelSelection?: ModelSelection;
  /** provider-native continuation per instance (e.g. claude session id) */
  resumeCursors: Record<string, unknown>;
  /** which computer the bot acts on: its cloud box, this Mac (local CUA),
   * or none. Unset = auto (box when it exists, else local when available). */
  computers?: Array<"cloud" | "vm" | "local">;
  /** Which cloud computer backs `computer: "cloud"`; absent means Box. */
  cloudBackend?: CloudBackend;
  /** Auto mode may prepare/start this bot's managed VPS container. Off by
   * default because starting remote infrastructure is an external action. */
  autoStartVps?: boolean;
  /** where NEW tasks run their shell tools; each task pins its own copy
   * on its first turn (TaskRecord.cwd). Absent = the home folder. */
  cwd?: string;
  /** When true, each turn with a Git project folder runs in an isolated
   * worktree.  When false, opts out even if the workspace feature flag is on. */
  gitWorktreeLeases?: boolean;
  /** Auto mode: the bot approves its own tool permissions and keeps
   * working instead of stopping to ask. Questions it asks YOU still come
   * through, and a short list of destructive commands still stops it. */
  autoApprove?: boolean;
  /** Permission bypass mode: automatically approve all tools, commands,
   * and routines without halting for approval cards or unattended blocks. */
  bypassPermissions?: boolean;
  /** Bypass, including the requests that control the person's real desktop.
   * Off by default, so bypass alone keeps stopping at that edge.  Means
   * nothing without `bypassPermissions`. */
  bypassLocalComputer?: boolean;
  /** Optional model review of otherwise undecided, attended approval cards.
   * Unknown persisted values are treated as off by the review boundary. */
  autoReview?: "off" | "shadow" | "enforce";
  /** Tools this bot may always use without asking, even outside auto mode
   * (set by "Always allow" on an approval card). */
  alwaysAllow?: string[];
  /** Optional subset of the workspace's shared `mcpServers` this bot may
   * mount; absent = all enabled. */
  mcpServers?: string[];
  /** MCP servers that belong to this bot alone, by name.  A name here
   * mounts for this bot and for no other, and a name here wins over a
   * shared server of the same name.
   *
   * The shape is the registry's own, so the writer and the reader agree
   * on one definition of a server:  a command with its args and env, or
   * a url with its headers, and the switch that says whether it is on. */
  ownMcpServers?: Record<string, StoredMcpServer>;
  /** Ceiling on model→tool rounds for HTTP toolLoop engines (MiniMax / Grok
   * HTTP / openai-compat). Unset = DEFAULT_MAX_TOOL_ROUNDS (shared/bot-profile.ts),
   * which DEFAULT_TURN_LOOP_BUDGET.maxRounds is derived from.
   * Integer 1..200; invalid values are treated as absent at dispatch. */
  maxToolRounds?: number;
  /** Cap on replayed history turns in a budgeted prompt (ACP engines):
   * older turns are dropped and summarized even when the byte budget would
   * fit them.  Unset keeps every turn the byte budget fits.
   * Integer 0..MAX_HISTORY_TURNS; invalid values are treated as absent. */
  maxHistoryTurns?: number;
  /** When true, dropped history turns are summarized by the bot's model
   * (cached and rolled forward), falling back to the extractive note on
   * error.  Absent or false is the extractive default. */
  historySummaryModel?: boolean;
  /** Context compaction method (BF-2444): "hybrid" (default, keeps recent
   * complete exchanges verbatim and summarizes older turns), "summarize",
   * or "cutoff". */
  contextPolicy?: ContextPolicy;
  /** How the per-bot context budget is measured: "off" (unbounded),
   * "exchanges" (complete prompt/reply exchanges), or "tokens". */
  contextBudgetKind?: ContextBudgetKind;
  /** Numeric limit for `contextBudgetKind` (exchange count or token cap). */
  contextBudgetValue?: number;
  /** Reversible manual or rolling compaction watermark + summary for the
   * active thread; clearing it restores full retained history replay without
   * mutating stored messages. */
  contextSummary?: {
    threadId: string;
    /** The summary note.  Absent under the cutoff policy, which persists
     * coverage without a note:  replay drops the covered prefix and
     * presents the omission marker instead of a summary. */
    text?: string;
    coveredMessages: number;
    /** Provenance of the covered prefix:  the covered messages' ids and
     * a fingerprint of their (id, text) pairs, recorded when the
     * compaction ran.  The dispatch applies the watermark only when the
     * active replay prefix still matches both — a branch switch, an
     * edit to a covered message, or a replay exclusion that removes a
     * covered message invalidates it, and the note is not applied
     * either.  Absent on summaries persisted before provenance was
     * recorded; those are not applied. */
    coveredMessageIds?: string[];
    coveredPrefixHash?: string;
    method: ContextPolicy;
    updatedAt: number;
    manual: boolean;
  };
  /** Staged manual compaction requested while the bot is busy; applied at
   * the next safe turn settle boundary. */
  pendingManualCompaction?: boolean;
  /** The conversation a staged manual compaction was requested on,
   * recorded with the request:  the bot may be showing a different
   * conversation when the staged request settles, and the compaction
   * applies to the conversation it was pressed on. */
  pendingManualCompactionThreadId?: string;
  /** Speak this bot's replies aloud as they settle, without being asked.
   * Off by default: a hosted voice costs money per character, so speaking
   * is something you turn on, never something that happens to you. */
  speakReplies?: boolean;
  /** Selected playback endpoints. Legacy true means Mac only. */
  speechDevices?: Array<"mac" | "iphone">;
  /** This bot's own voice id, so a room of bots doesn't sound like one
   * person. Falls back to the app-wide voice in config. */
  voice?: string;
  /** Per-device overrides of `voice` (shared/bot-voice.ts): an Apple
   * Personal Voice only exists on the device that made it, so the Mac and
   * the iPhone each pick their own.  A device without one uses `voice`. */
  voices?: BotVoices;
  /** Whether to post-process bot answers with DeepSeek V4.1 Flash for TTS.
   * "on_demand" (default/opt-in) runs only on manual speak; "always" runs on every turn. */
  voiceSummaryMode?: "off" | "on_demand" | "always";
  /** true after an edit/branch-switch rewound the visible conversation:
   * provider sessions still hold the abandoned branch, so the next turn
   * must start fresh (drop cursors) and replay the surviving path. */
  rewound?: boolean;
  /** The threads whose engine sessions must rebuild once before
   * resuming, each named with the revision of the request that marked
   * it: a request lands when a compaction takes effect on the thread
   * (directly or when a staged request settles) and when one is
   * reverted — a live session still holds the pre-compaction history,
   * or lacks the history a revert restored, so the next turn on the
   * thread starts fresh and replays under the new state, exactly as
   * after a rewind.  The dispatch that performs the rebuild spends
   * exactly the revision it captured, so a compact or a revert that
   * lands after the dispatch began — or one naming another thread —
   * leaves the rebuild it owes untouched, and a repeated request
   * supersedes rather than erases.  Requesting the rebuild is also
   * what invalidates the thread's stored cursors (Store
   * .requestContextRebuild), so no engine — the one that rebuilds, a
   * retry of it, or a sibling — can resume a session built under the
   * old state, while cursors a rebuilt session saves afterwards stand.
   * See requestContextRebuild / consumeContextRebuild in
   * turn-context.ts. */
  contextRebuilds?: Record<string, number>;
  /** Issues contextRebuilds revisions; only ever increases, so a spend
   * can tell the request it captured from a newer one. */
  contextRebuildSeq?: number;
  pinned?: boolean;
  hidden?: boolean;
  /** The bot's On/Off switch (shared/bot-power.ts).  Absent or false = on.
   *  While true, no NEW turn starts for this bot from any source — chat from
   *  every channel, routines, webhooks, resource triggers, room fan-out,
   *  peer delegation, resumes — but the chat stays visible and a turn that was
   *  already running finishes.  Unlike `hidden` (an archive) it keeps the bot
   *  in the roster, and unlike a routine-manager "stop" no message clears it:
   *  only an explicit Turn On does.  Persisted with the roster. */
  off?: boolean;
  /** Optional labeled divider used to organize this bot in the sidebar. */
  section?: string;
  /** the one message pinned to the top of this bot's active thread; a pin
   * that no longer resolves (branch switched away, deleted) renders nothing */
  pinnedMessageId?: string;
  /** The coordinator for this bot's sidebar section. The store enforces
   * at most one Chief per section (including the unsectioned area). */
  chiefOfStaff?: boolean;
  /** Pause for human approval before this bot talks to a peer (ask_bot,
   * delegate_bot). Off by default: a chief-of-staff-style bot is most
   * useful when it can coordinate without nagging. */
  approvePeerComms?: boolean;
  /** Whether this bot may use the workspace's connected apps (Composio).
   * Unset/true = allowed (the user configured the key deliberately);
   * false = this bot never receives the connection. Imported team members
   * start false — a shared persona must not reach the user's Gmail on
   * turn one. */
  composio?: boolean;
  /** Per-bot Composio tool grants. Unset = legacy all-tools (every
   * connected service, every tool) — added after bots already existed, so
   * an untouched bot must keep working exactly as before. An explicit
   * record — including the empty one — restricts to exactly what it names;
   * enforced in the /api/internal/connectors/mcp relay (connector-verdict.ts),
   * never here. See shared/connector-tools.ts for the grant shape. */
  connectorTools?: Record<string, ConnectorToolGrant>;
  /** Additional repo paths for context. */
  extraCwds?: string[];
  /** Custom user-provided instructions and persistent memory notes. */
  userNotes?: string;
  /** Public, package-authored playbooks installed for this bot. They carry
   * process guidance only—never executable code, credentials, or grants. */
  playbooks?: InstalledPlaybook[];
  /** Listing provenance and connector intent retained for package details
   * and future re-export. It never means the apps are authorized. */
  installedPackage?: InstalledPackageMetadata;
  /** Derived from `activity` — kept so the 200+ readers across the app and
   * tests keep working unchanged. Write through setActivity(), never here. */
  busy?: boolean;
  activityStartedAt?: number;
  /** What the bot is doing right now, as the harness sees it. `busy` alone
   * could not tell working from waiting-on-you from a stalled engine.
   * Transient like busy: reset to idle on load. */
  activity?: BotActivity;
  /** The thread holding the bot's open approval or question while activity
   * is waiting-on-you. Lets readers attribute the wait to the room that
   * owns the thread instead of fanning one global state out to every room.
   * Transient like activity: cleared whenever activity leaves
   * waiting-on-you, stripped on save, reset on load. */
  waitingThreadId?: string | null;
  /** Durable crash marker: the thread a turn was dispatched on. Cleared
   * when that turn settles. Unlike activity/busy, this survives restart. */
  inflightThreadId?: string;
  createdAt: number;
}

export interface InstalledPlaybook {
  key: string;
  name: string;
  summary: string;
  triggers: string[];
  instructions: string;
}

export interface InstalledPackageMetadata {
  id: string;
  name: string;
  release: string;
  requiredApps: Array<{ slug: string; label: string; reason: string; optional?: boolean }>;
}

const BOTS_FILE = join(DATA_DIR, "bots.json");
/** Which one-time model-lineage migrations this data dir has had. */
const MODEL_LINEAGE_MARKER = "model-lineage.json";
const GROUPS_FILE = join(DATA_DIR, "groups.json");
/** The recorded Power All Down snapshot (shared/bot-power.ts).  Its own
 * file, not a field on a bot: it is a decision about the whole fleet, and
 * it must survive a server restart between the down and the up. */
const FLEET_POWER_FILE = join(DATA_DIR, "fleet-power.json");
/** Read the persisted snapshot, tolerantly: a missing or corrupt file is
 * simply "no snapshot recorded" — never a boot failure, and never a reason
 * to refuse roster saves the way a corrupt bots.json is. */
function loadFleetPowerSnapshot(): FleetPowerSnapshot | null {
  try {
    return parseFleetPowerSnapshot(JSON.parse(readFileSync(FLEET_POWER_FILE, "utf8")));
  } catch {
    return null;
  }
}

/** What a Power All Down did: the snapshot it recorded and the bots it
 *  turned off.  A named contract, not an inline shape, so the result keeps
 *  its evidence at every call site. */
export interface FleetPowerDownResult {
  snapshot: FleetPowerSnapshot;
  turnedOff: BotRecord[];
}

/** What a Power All Up did: the snapshot it consumed, the bots it restored,
 *  and the recorded ids whose bots no longer exist. */
export interface FleetPowerUpResult {
  snapshot: FleetPowerSnapshot;
  restored: BotRecord[];
  skippedIds: string[];
}
/** The least a bots.json entry must be before the Store's own migrations can run on it.  Anything
 * else in the entry is left to those migrations, as it always was: a stricter test here would set
 * aside a roster an older build wrote. */
const botEntrySchema = z.looseObject({ id: z.string().min(1) });
/** The same for rooms.  Every non-channel room reads `memberIds` before anything else. */
const groupEntrySchema = z.looseObject({ id: z.string().min(1), memberIds: z.array(z.string()) });
const isBotEntry = (candidate: JsonValue): candidate is JsonValue & BotRecord => botEntrySchema.safeParse(candidate).success;
const isGroupEntry = (candidate: JsonValue): candidate is JsonValue & GroupRecord =>
  groupEntrySchema.safeParse(candidate).success;
/** How long a burst of saveBots() calls coalesces into one atomic write. */
const BOTS_SAVE_DEBOUNCE_MS = 250;
const messagesFile = (threadId: string) => join(DATA_DIR, `messages-${threadId}.json`);

const COLORS: BotColor[] = [
  "green",
  "blue",
  "red",
  "orange",
  "purple",
  "cyan",
  "pink",
  "yellow",
  "teal",
  "coral",
  "white",
  "black",
];

/** Sections are persisted as display labels, so exact trimmed labels are
 * their identity. Missing/blank means the unsectioned (General) team. */
export const sectionKey = (section?: string | null): string => section?.trim() || "";

/** Resolve @mentions in a message against a bot roster: `@` must start a
 * word, the name must end on a word boundary (so "@New Bottle" never matches
 * "New Bot"), names match case-insensitively, longest name wins (so
 * "@New Bot 2" never half-matches "New Bot"), hidden bots skipped, results
 * deduped. Callers pre-filter the sender out of `peers`. */
export function mentionedBots<T extends { name: string; hidden?: boolean; off?: boolean }>(text: string, peers: T[]): T[] {
  const candidates = peers
    .filter((p) => !p.hidden && !p.off && p.name.trim())
    .sort((a, b) => b.name.length - a.name.length);
  const lower = text.toLowerCase();
  const found: T[] = [];
  let at = -1;
  while ((at = lower.indexOf("@", at + 1)) !== -1) {
    if (at > 0 && !/\s/.test(text[at - 1])) continue; // user@host, not a tag
    const rest = lower.slice(at + 1);
    const hit = candidates.find((p) => {
      const name = p.name.toLowerCase();
      if (!rest.startsWith(name)) return false;
      const after = rest[name.length]; // must not run into a longer word
      return after === undefined || !/[a-z0-9]/i.test(after);
    });
    if (hit && !found.includes(hit)) found.push(hit);
  }
  return found;
}

/** Keep live bot ids.  Deleted-bot ghosts that were already on the roster are
 * dropped so a phone save of name/bulletin/folder is not blocked by an id the
 * Members toggles cannot show.  A newly added unknown id is still an error. */
export function resolveRoomMemberIds(
  value: unknown,
  existingIds: readonly string[] | undefined,
  botExists: (id: string) => boolean,
): { ok: true; memberIds: string[] } | { ok: false; error: string } {
  if (!Array.isArray(value)) return { ok: false, error: "memberIds must be a list of bot IDs" };
  const existing = new Set(existingIds ?? []);
  for (const id of value) {
    if (typeof id !== "string" || !id.trim()) {
      return { ok: false, error: `unknown channel member: ${String(id)}` };
    }
    if (botExists(id) || existing.has(id)) continue;
    return { ok: false, error: `unknown channel member: ${id}` };
  }
  const memberIds = [...new Set(value.filter((id): id is string => typeof id === "string" && botExists(id)))];
  if (!memberIds.length) return { ok: false, error: "a channel needs at least one bot" };
  return { ok: true, memberIds };
}

/** Normalize persisted or API-provided routing. Old rooms did not have this
 * field; giving them their first member as lead fixes the old silent-send
 * behavior without making every prompt fan out to every model. */
export function normalizeGroupDefaultResponder(
  value: unknown,
  memberIds: string[],
  dm = false,
): GroupDefaultResponder {
  if (dm) return { kind: "mentions" };
  if (value && typeof value === "object") {
    const candidate = value as { kind?: unknown; botId?: unknown };
    if (candidate.kind === "everyone") return { kind: "everyone" };
    if (candidate.kind === "mentions") return { kind: "mentions" };
    if (
      candidate.kind === "member" &&
      typeof candidate.botId === "string" &&
      memberIds.includes(candidate.botId)
    ) {
      return { kind: "member", botId: candidate.botId };
    }
  }
  if (memberIds.length === 0) return { kind: "mentions" };
  return { kind: "member", botId: memberIds[0] };
}

/** Resolve the bots invoked by a human room message. Explicit targets win;
 * otherwise the room policy chooses one member, everyone, or nobody. */
export function roomResponders<T extends { id: string; name: string; hidden?: boolean; off?: boolean }>(
  text: string,
  members: T[],
  defaultResponder: GroupDefaultResponder,
): T[] {
  // An Off member cannot speak, so it is skipped exactly like an archived one.
  const available = members.filter((member) => !member.hidden && !member.off);
  if (/(?:^|\s)@everyone\b/i.test(text)) return available;
  const mentioned = mentionedBots(text, available);
  if (mentioned.length) return mentioned;
  if (defaultResponder.kind === "everyone") return available;
  if (defaultResponder.kind === "member") {
    const lead = available.find((member) => member.id === defaultResponder.botId);
    return lead ? [lead] : [];
  }
  return [];
}

const onboardingCard = (): OptionCardData => ({
  title: "What do you mostly want help with?",
  subtitle: "Pick whatever's closest; we can always expand from there.",
  options: ["Work & projects", "Writing & research", "Life admin", "A bit of everything"],
});

/** Messages form a tree (forks appear when a message is edited); the
 * visible conversation is the path from the root to activeLeafId. */
interface ThreadState {
  messages: Message[];
  activeLeafId: string | null;
}

/** How many threads' full message arrays `Store` keeps warm in memory at
 * once. `GET /api/bots` used to hydrate every bot and group's thread
 * through this cache with no eviction — one request against a large
 * database pulled every thread into the heap for the life of the process
 * (HS12/HS21). A thread's existence lives on its bot/group record, never
 * here, so evicting a thread's cached messages loses nothing durable:
 * the next read just re-hydrates from sqlite. */
const DEFAULT_THREAD_CACHE_LIMIT = 64;

/** …and how many messages, in total, those warm threads may retain. The
 * count alone is NOT a memory bound: it bounds how many threads are warm,
 * never how big one is. A long bot thread carries inline base64 screen
 * captures, so 64 fully-hydrated threads measured 74 GB RSS over one
 * working day — which on a 16 GB Mac drove swap until the disk was full
 * (BF-2424). Bounding retained messages bounds the heap, whatever route
 * or call site did the hydrating. */
const DEFAULT_THREAD_CACHE_MAX_MESSAGES = 20_000;

/** A bounded LRU over per-thread message caches. `get` touches (moves the
 * entry to the most-recently-used end); `set` evicts the least-recently-
 * used entries past `limit` OR until the retained message count is back
 * under `maxMessages`. Backed by a plain Map: insertion order is Map's own
 * iteration order, so "delete then re-set" is enough to move a key to the
 * MRU end, and `.keys().next()` is always the LRU key. */
class ThreadCache {
  private map = new Map<string, ThreadState>();
  private limit: number;
  private maxMessages: number;
  private retained = 0;

  constructor(limit: number, maxMessages: number = DEFAULT_THREAD_CACHE_MAX_MESSAGES) {
    this.limit = limit;
    this.maxMessages = maxMessages;
  }

  peek(threadId: string): ThreadState | undefined {
    return this.map.get(threadId);
  }

  get(threadId: string): ThreadState | undefined {
    const state = this.map.get(threadId);
    if (state) {
      this.map.delete(threadId);
      this.map.set(threadId, state);
    }
    return state;
  }

  set(threadId: string, state: ThreadState): void {
    const previous = this.map.get(threadId);
    if (previous) this.retained -= previous.messages.length;
    this.map.delete(threadId);
    this.map.set(threadId, state);
    this.retained += state.messages.length;
    this.evict();
  }

  /** Drop the least-recently-used threads until BOTH bounds hold. A single
   * thread larger than the whole budget still gets cached — evicting it
   * inside `set` would return `undefined` to a caller expecting the state
   * it just wrote — but it is the first thing the next `set` evicts. */
  private evict(): void {
    while (this.map.size > 1 && (this.map.size > this.limit || this.retained > this.maxMessages)) {
      const oldest = this.map.keys().next().value;
      if (oldest === undefined) break;
      const victim = this.map.get(oldest);
      if (victim) this.retained -= victim.messages.length;
      this.map.delete(oldest);
    }
  }

  recordAppend(threadId: string, count = 1): void {
    if (!this.map.has(threadId)) return;
    this.retained += count;
    while (this.map.size > 1 && (this.map.size > this.limit || this.retained > this.maxMessages)) {
      const oldest = this.map.keys().next().value;
      if (oldest === undefined || oldest === threadId) break;
      const victim = this.map.get(oldest);
      if (victim) this.retained -= victim.messages.length;
      this.map.delete(oldest);
    }
  }

  delete(threadId: string): void {
    const existing = this.map.get(threadId);
    if (existing) this.retained -= existing.messages.length;
    this.map.delete(threadId);
  }

  clear(): void {
    this.map.clear();
    this.retained = 0;
  }

  /** Membership only — deliberately does not touch LRU order, so a test
   * can inspect the cache without perturbing the eviction it's testing. */
  has(threadId: string): boolean {
    return this.map.has(threadId);
  }
}

/**
 * True when `dir` names a directory that exists right now. A pin is only
 * repaired against a folder that is actually there, so a repair never moves
 * a task onto a path that is missing too.
 *
 * Asked of the path AS WRITTEN, so it follows links: a link that points
 * somewhere else is not evidence about the destination. The links on the
 * way are inspected separately (`canonicalTrustedPath`), and nothing is
 * moved unless every one of them is root-owned and live.
 */
function isExistingDirectory(dir: string): boolean {
  try {
    return statSync(dir).isDirectory();
  } catch {
    return false;
  }
}

/**
 * True when `dir` is CONFIRMED ABSENT - the stat failed with ENOENT, so the
 * folder is not there at all.
 *
 * A stat that fails for any other reason is not an absence: EACCES and EPERM
 * mean the folder is there and cannot be entered, ENOTDIR means the path
 * exists and is not a folder, and EIO or an unavailable mount means the
 * volume is not answering. None of those may be re-pointed, because the pin
 * is not broken - the operator's folder is there and the run needs to say so
 * instead of silently moving the work somewhere else.
 */
function isMissingDirectory(dir: string): boolean {
  try {
    statSync(dir).isDirectory();
    return false;
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === "ENOENT";
  }
}

/**
 * The data roots this host is KNOWN to have used: the live one, plus the
 * former ones the deployment names in the persisted migration mapping
 * (`data/legacy-data-roots.json`) or in `OMB_LEGACY_DATA_DIRS`.
 *
 * A former root is a former root only when the mapping says so. A path that
 * merely LOOKS like a data root - a project folder called `workspaces`, a
 * Mac data root on a Linux host - is not one, and is never treated as one.
 */
export function knownDataRoots(liveRoot: string = DATA_DIR): string[] {
  const roots = new Set<string>();
  const add = (candidate: string) => {
    const trimmed = candidate.trim();
    if (trimmed) roots.add(resolve(trimmed));
  };
  add(liveRoot);
  // The app's own former home data dirs: `migrateLegacyHomeDir` renames one
  // of these into DATA_DIR at boot, so a pin recorded before that rename
  // names one of them as its root, and the repair has to recognize it.
  for (const name of LEGACY_HOME_DATA_DIRS) add(join(homedir(), name));
  // Split on newlines (and ";" , the Windows path-list separator) only: a
  // ":" would cut a Windows root at its drive colon, so neither a bare colon
  // nor the platform delimiter is a safe split for a list of paths.
  for (const entry of (process.env.OMB_LEGACY_DATA_DIRS ?? "").split(/\r?\n|;/)) add(entry);
  try {
    // The mapping is untrusted input: it names the paths this host will
    // treat as its own, so it is parsed with a schema and only a parsed
    // string array is consumed.
    const raw: unknown = JSON.parse(readFileSync(join(DATA_DIR, "legacy-data-roots.json"), "utf8"));
    // Each entry is validated on its own: one bad entry in the list must
    // not throw away the good roots beside it, or a valid former root stops
    // being recognized and its pin is never repaired.
    for (const entry of Array.isArray(raw) ? raw : []) {
      const parsed = z.string().safeParse(entry);
      if (parsed.success) add(parsed.data);
    }
  } catch {
    // No mapping written: nothing is a former root, and nothing is repaired.
  }
  return [...roots];
}

/**
 * True when `dir` is a BotFleet-managed workspace folder for `botId` under a
 * data root THIS host recognizes.
 *
 * Three things have to line up, and all three are checked:
 *
 * 1. The shape. The app creates one workspace per bot under its data
 *    directory as `workspaces/<botId>`.
 * 2. The bot. The bot id inside the path says WHICH bot the folder belonged
 *    to, so a re-pin can only ever put a task back with its own bot, and
 *    only ever onto the live workspace of that same bot.
 * 3. The host. The root has to end with the same trailing segments as the
 *    live data root, so a workspace from a FORMER deployment of this app (the
 *    data root moved once) is recognized, while a folder from another host -
 *    a Mac workspace path on this Linux host - is not.
 *
 * A folder that fails any of the three is somebody's own folder: a project,
 * a group folder, a hand-picked working directory, or another machine's. It
 * is never re-pointed. A folder the operator chose is theirs to fix, not
 * ours to guess at.
 */
export function isManagedBotWorkspace(dir: string, botId: string, dataRoots: readonly string[]): boolean {
  // A pin the app recorded is an absolute path. A relative path is ambiguous:
  // resolving it against whatever folder this process happens to run from
  // could make it LOOK managed when it is not, so it is never provenance.
  if (!isAbsolute(dir)) return false;
  const normalized = resolve(dir);
  const separator = normalized.includes("\\") && !normalized.includes("/") ? "\\" : "/";
  const suffix = `${separator}workspaces${separator}${botId}`;
  if (!normalized.endsWith(suffix)) return false;
  const root = normalized.slice(0, normalized.length - suffix.length).replace(/[\\/]+$/, "");
  if (root === "") return false;
  // EXACT match against a root this host is known to have used. A suffix
  // match is not provenance: it would accept a project folder that happens
  // to end in `workspaces/<botId>`, and a foreign host's data root.
  if (dataRoots.some((known) => resolve(known) === root)) return true;
  // A volume that folds case answers to either spelling of the same path,
  // so the words are compared folded. The fold is only used when the
  // volume really folds case, and only when the match is unambiguous: on a
  // case-sensitive volume two different roots may differ by case alone,
  // and guessing between them is not provenance.
  if (!volumeFoldsCase(root)) return false;
  const folded = dataRoots.filter((known) => samePathWords(known, root));
  return folded.length === 1;
}

/** The path's words, case-folded. */
function pathWords(path: string): string[] {
  return resolve(path)
    .split(/[\\/]+/)
    .filter(Boolean)
    .map((word) => word.toLowerCase());
}

/** True when the two paths are the same path written with either case. */
function samePathWords(a: string, b: string): boolean {
  const left = pathWords(a);
  const right = pathWords(b);
  if (left.length !== right.length) return false;
  return left.every((word, i) => word === right[i]);
}

/** The nearest ancestor of the path that is a folder, or null. */
function nearestExistingDir(path: string): string | null {
  let current = resolve(path);
  for (;;) {
    try {
      if (statSync(current).isDirectory()) return current;
    } catch {
      /* keep walking up */
    }
    const parent = dirname(current);
    if (parent === current) return null;
    current = parent;
  }
}

/** True when the volume answers to either spelling of the path: the last
 *  word of its nearest existing ancestor, flipped in case, names the same
 *  folder. A case-sensitive volume says no, and then the spelling matters
 *  again. */
function volumeFoldsCase(path: string): boolean {
  const existing = nearestExistingDir(path);
  if (!existing) return false;
  const parent = dirname(existing);
  const last = basename(existing);
  const flipped = last === last.toLowerCase() ? last.toUpperCase() : last.toLowerCase();
  if (flipped === last) return false;
  try {
    // Identity is the inode and the device, not the name: a SIBLING that
    // answers to the other spelling is a different folder, and treating it
    // as the same one would make a case-folded match look proven.
    const named = statSync(existing);
    const other = statSync(join(parent, flipped));
    return other.isDirectory() && named.ino === other.ino && named.dev === other.dev;
  } catch {
    return false;
  }
}

/**
 * The folder a broken pin may be moved to, or null when the move is not
 * PROVEN safe.
 *
 * Every side of the move is judged on the path's CANONICAL form - where the
 * path really is - and every link on the way is inspected first:
 *
 *  - a DANGLING link is not a folder that moved. Something replaced part of
 *    the path, and the link does not say where it points, so the pin is
 *    held and the run is told which folder is missing;
 *  - a link that root does not own can be rewritten by anybody with access
 *    to the folder, so it says nothing about the destination and the move
 *    is refused;
 *  - a path that lands in a credential folder - keys, tokens, logins - is
 *    never moved into or out of, however it is spelled.
 *
 * The destination must BE the canonical workspace of this same bot, created
 * by ensureWorkspace, and the pinned folder must be this bot's workspace
 * under a data root this host has used (see `isManagedBotWorkspace`).
 *
 * When any of that is unproven, the pin stays and the run says the folder
 * is missing: under-moving keeps the operator's folder theirs, and
 * over-moving is a guess.
 */
export function safeRepairTarget(pinnedCwd: string, fallbackCwd: string, botId: string): string | null {
  if (!pinnedCwd || !fallbackCwd) return null;
  if (pinnedCwd === fallbackCwd) return null;
  // The cheap and common answers first: the pinned folder must be
  // CONFIRMED absent and the destination must be there. Both are asked of
  // the path as written; the links are inspected next, before anything
  // moves.
  if (!isMissingDirectory(pinnedCwd)) return null;
  if (!isExistingDirectory(fallbackCwd)) return null;

  const pinned = canonicalTrustedPath(pinnedCwd);
  if (pinned.hazard !== "none") return null;
  if (!isMissingDirectory(pinned.canonical)) return null;

  const target = canonicalTrustedPath(fallbackCwd);
  if (target.hazard !== "none") return null;
  const workspace = canonicalTrustedPath(workspaceDir(botId));
  if (workspace.hazard !== "none") return null;
  // The destination must BE the canonical workspace of this bot, compared
  // on canonical paths: never an arbitrary folder that happens to exist,
  // and never a link that points somewhere else.
  if (target.canonical !== workspace.canonical) return null;
  // The destination must also BE the workspace, as written: a link that
  // points at the canonical workspace passes the comparison above, and a
  // root-owned link would then move the work onto the link instead of the
  // folder the app created.
  if (resolve(fallbackCwd) !== resolve(workspaceDir(botId))) return null;
  if (!isExistingDirectory(target.canonical)) return null;

  // Neither side may land in a folder that holds keys or logins.
  if (landsInCredentialDir(pinned.canonical)) return null;
  if (landsInCredentialDir(target.canonical)) return null;

  // The pinned path must be PROVEN to be this bot's workspace under a data
  // root this host has used. The lexical form is the one the migration
  // mapping names; the canonical form covers a root reached through a
  // trusted link.
  const known = knownDataRoots();
  const pinnedIsManaged =
    isManagedBotWorkspace(pinnedCwd, botId, known) || isManagedBotWorkspace(pinned.canonical, botId, known);
  if (!pinnedIsManaged) return null;
  return fallbackCwd;
}

export class Store {
  bots: BotRecord[] = [];
  groups: GroupRecord[] = [];
  private threads: ThreadCache;
  private defaultSelection: () => ModelSelection;
  private listeners = new Set<(change: StoreChange) => void>();
  /** true when no bots.json existed at load — the one time the roster is seeded.  Never true while
   * a set-aside bots.json is waiting beside it: that is a roster to restore, not a fresh install. */
  private firstRun = false;
  /** true when the roster may be incomplete — bots.json could not be read, was set aside, lost
   * entries, or has a set-aside copy waiting from an earlier run.  An empty or short in-memory
   * roster is then not evidence that "every room member was deleted", and must not drive any
   * migration or prune that treats it as the truth.  Read from disk on every boot. */
  private botsLoadFailed = false;
  /** true when saving would destroy the only copy of something: the file could not be read, or
   * could not be moved aside.  The only case in which a store stops saving; logged and shown. */
  private botsWritesRefused = false;
  private groupsWritesRefused = false;
  /** The recorded Power All Down snapshot, loaded from FLEET_POWER_FILE at
   * boot so a Power All Up after a server restart restores the same set. */
  private fleetPower: FleetPowerSnapshot | null = null;
  /** Coalesces bursts of saveBots() calls — a single startTurn used to fire
   * at least three full-roster fsynced rewrites — into one atomic write.
   * Fires a fixed delay after the first dirty call in a burst rather than
   * resetting per call, so sustained activity still flushes on a bounded
   * cadence instead of being starved. */
  private saveBotsTimer: ReturnType<typeof setTimeout> | null = null;
  private botsDirty = false;
  /** Thread ids sleeping on the until-activity sentinel.  `appendMessage`
   * is the hot path every turn runs through, so it asks this rather than
   * walking the roster for a snooze that is almost never there. */
  private readonly threadsAwaitingActivity = new Set<string>();

  /** `opts.threadCacheLimit` only exists so tests can force evictions
   * without creating dozens of real threads; production always takes the
   * default. `opts.threadCacheMaxMessages` is the same idea for the size
   * bound: the thread-COUNT limit alone lets 64 huge threads sit resident
   * (BF-2424), so tests that need to prove the size bound holds can shrink
   * it instead of writing tens of thousands of messages. */
  constructor(
    defaultSelection: () => ModelSelection,
    opts: { threadCacheLimit?: number; threadCacheMaxMessages?: number } = {},
  ) {
    this.defaultSelection = defaultSelection;
    this.threads = new ThreadCache(
      opts.threadCacheLimit ?? DEFAULT_THREAD_CACHE_LIMIT,
      opts.threadCacheMaxMessages ?? DEFAULT_THREAD_CACHE_MAX_MESSAGES,
    );
    mkdirSync(DATA_DIR, { recursive: true });
    // Only a missing bots.json is a first run.  A file that exists but cannot be used is moved aside
    // (never deleted) and reported; see store-guard.ts.  Wrong-typed JSON used to throw out of this
    // constructor, so the server would not even start.
    const botsLoad = loadGuarded<BotRecord[]>(BOTS_FILE, (parsed) =>
      interpretRecordList(parsed, isBotEntry, { one: "bot", many: "bots" }),
    );
    this.bots = botsLoad.value ?? [];
    this.botsWritesRefused = botsLoad.writesRefused;
    // Asked after the load, so a file it just set aside counts, and so does one set aside by an
    // earlier run: bots.json is then simply missing, which on its own would read as a fresh install.
    const rosterOnHold = rosterIsOnHold(DATA_DIR);
    this.firstRun = botsLoad.status === "missing" && !rosterOnHold;
    this.botsLoadFailed = rosterOnHold || botsLoad.status === "unreadable" || botsLoad.writesRefused;
    const groupsLoad = loadGuarded<GroupRecord[]>(GROUPS_FILE, (parsed) =>
      interpretRecordList(parsed, isGroupEntry, { one: "room", many: "rooms" }),
    );
    this.groups = groupsLoad.value ?? [];
    this.groupsWritesRefused = groupsLoad.writesRefused;
    this.fleetPower = loadFleetPowerSnapshot();
    // busy never survives a restart — no turn does either. Rooms saved
    // before default responders existed adopt their first member as lead.
    let botsMigrated = false;
    const chiefSectionsSeen = new Set<string>();
    let groupsMigrated = false;
    for (const b of this.bots) {
      // transient state never survives a restart — and if a previous
      // process died mid-turn, bots.json still says busy/working; persist
      // the reset so the next load does not read it again
      if (b.busy || (b.activity !== undefined && b.activity !== "idle")) botsMigrated = true;
      b.busy = false;
      b.activity = "idle";
      if (b.waitingThreadId !== undefined && b.waitingThreadId !== null) {
        b.waitingThreadId = null;
        botsMigrated = true;
      }
      if (b.cloudBackend !== undefined && b.cloudBackend !== "box" && b.cloudBackend !== "vps") {
        delete b.cloudBackend;
        botsMigrated = true;
      }
      if (b.autoStartVps !== undefined && b.autoStartVps !== true && b.autoStartVps !== false) {
        delete b.autoStartVps;
        botsMigrated = true;
      }
      const avatar = botAvatarProfile(b);
      if (b.avatarUrl !== undefined && avatar.avatarUrl !== b.avatarUrl) {
        delete b.avatarUrl;
        botsMigrated = true;
      }
      if (b.avatarCrop !== undefined && avatar.avatarCrop !== b.avatarCrop) {
        delete b.avatarCrop;
        botsMigrated = true;
      }
      // Fallbacks are one flat list on the primary.  A fallback's own
      // fallbacks (only ever written through the API by hand) never ran, so
      // they are dropped once here, with a line naming what went, and the
      // write path refuses new ones (shared/model-limits.ts).
      const flatten = (selection: ModelSelection | undefined, where: string): ModelSelection | undefined => {
        if (!selection) return selection;
        const flat = withoutNestedFallbacks(selection);
        if (flat.dropped === 0) return selection;
        botsMigrated = true;
        console.log(
          `store: ${b.name} (${b.id}) ${where} dropped ${flat.dropped} nested fallback ${flat.dropped === 1 ? "entry" : "entries"} that never ran`,
        );
        return flat.selection;
      };
      b.modelSelection = flatten(b.modelSelection, "modelSelection")!;
      if (b.activeModelSelection) b.activeModelSelection = flatten(b.activeModelSelection, "activeModelSelection");
      for (const task of b.tasks ?? []) {
        if (task.modelSelection) task.modelSelection = flatten(task.modelSelection, `task ${task.threadId} modelSelection`);
        if (task.activeModelSelection) {
          task.activeModelSelection = flatten(task.activeModelSelection, `task ${task.threadId} activeModelSelection`);
        }
      }
      // A snooze IS durable — unlike busy, it is a decision the person made,
      // and a relaunch must not wake every thread they put to sleep.  Only
      // the until-activity index is rebuilt here; expired deadlines heal on
      // read and are swept by `wakeExpiredThreadSnoozes`.
      for (const task of b.tasks ?? []) {
        if (task.snoozedUntil === SNOOZE_UNTIL_ACTIVITY) this.threadsAwaitingActivity.add(task.threadId);
      }
    }
    for (const b of this.bots) {
      if (!b.chiefOfStaff) continue;
      const key = sectionKey(b.section);
      if (!chiefSectionsSeen.has(key)) {
        chiefSectionsSeen.add(key);
        if (b.hidden) {
          b.hidden = false;
          botsMigrated = true;
        }
        continue;
      }
      b.chiefOfStaff = false;
      botsMigrated = true;
    }
    // Peer grants originally used mutable display names (ask_bot:@Helper).
    // Convert only when exactly one bot has that name; ambiguous legacy
    // entries remain inert rather than granting access to the wrong bot.
    for (const b of this.bots) {
      if (!b.alwaysAllow?.length) continue;
      let changed = false;
      const migrated = b.alwaysAllow.map((key) => {
        const match = key.match(/^(ask_bot|delegate_bot):@(.+)$/);
        if (!match) return key;
        const candidates = this.bots.filter((candidate) => candidate.name === match[2]);
        if (candidates.length !== 1) return key;
        changed = true;
        return peerAllowKey(match[1] as PeerAction, candidates[0]!.id);
      });
      if (changed) {
        b.alwaysAllow = [...new Set(migrated)];
        botsMigrated = true;
      }
    }
    for (const g of this.groups) {
      g.busyBotId = null;
      if (!g.dm && !this.botsLoadFailed) {
        const liveMembers = g.memberIds.filter((id) => this.bot(id));
        if (liveMembers.length !== g.memberIds.length) {
          g.memberIds = liveMembers;
          groupsMigrated = true;
        }
      }
      const normalized = normalizeGroupDefaultResponder(g.defaultResponder, g.memberIds, Boolean(g.dm));
      if (JSON.stringify(normalized) !== JSON.stringify(g.defaultResponder)) groupsMigrated = true;
      g.defaultResponder = normalized;
      // Bot-to-bot channels intentionally remain one canonical thread.
      if (g.dm) {
        if (g.tasks !== undefined) {
          delete g.tasks;
          groupsMigrated = true;
        }
        continue;
      }
      if (!g.tasks?.length) {
        g.tasks = [
          {
            threadId: g.threadId,
            title: this.firstUserLine(g.threadId) ?? UNTITLED_TASK,
            createdAt: g.createdAt,
            ...(g.pinnedCwd !== undefined ? { pinnedCwd: g.pinnedCwd } : {}),
            ...(g.pinnedMessageId ? { pinnedMessageId: g.pinnedMessageId } : {}),
          },
        ];
        groupsMigrated = true;
      }
      // Repair a malformed/stale active pointer conservatively. Every task
      // transcript is retained; the newest known task becomes active.
      let active = g.tasks.find((task) => task.threadId === g.threadId);
      if (!active) {
        active = g.tasks[0]!;
        g.threadId = active.threadId;
        groupsMigrated = true;
      }
      g.pinnedCwd = active.pinnedCwd;
      g.pinnedMessageId = active.pinnedMessageId;
    }
    if (botsMigrated) this.saveBots();
    if (groupsMigrated) this.saveGroups();
    // bots saved before tasks existed have one endless thread; adopt it as
    // their first task so nothing is lost and nothing special-cases it
    for (const b of this.bots) {
      if (b.tasks?.length) continue;
      b.tasks = [
        {
          threadId: b.threadId,
          title: this.firstUserLine(b.threadId) ?? UNTITLED_TASK,
          createdAt: b.createdAt,
          resumeCursors: b.resumeCursors ?? {},
        },
      ];
    }
    // Search reads SQLite directly, so migrate every known legacy transcript
    // at startup rather than waiting until the user happens to open it. Only
    // pending JSON files are touched; already-migrated threads stay lazy.
    const knownThreads = new Set([
      ...this.bots.flatMap((b) => [b.threadId, ...(b.tasks ?? []).map((task) => task.threadId)]),
      ...this.groups.flatMap((group) => [group.threadId, ...(group.tasks ?? []).map((task) => task.threadId)]),
    ]);
    for (const threadId of knownThreads) {
      const legacyFile = messagesFile(threadId);
      // Only a thread with no rows can need importing; readThread on an
      // already-migrated thread hydrated the whole transcript for nothing.
      if (existsSync(legacyFile) && mdb.countMessages(threadId) === 0) mdb.readThread(threadId, legacyFile);
    }
  }

  private saveBots() {
    this.botsDirty = true;
    if (this.saveBotsTimer) return;
    this.saveBotsTimer = setTimeout(() => this.flushBotsFromTimer(), BOTS_SAVE_DEBOUNCE_MS);
    this.saveBotsTimer.unref?.();
  }

  /** The debounce timer's flush.  A throw here would be an uncaught exception
   * in a timer callback, so a failed write is logged instead; `botsDirty`
   * stays set, and the next saveBots() or the shutdown flush retries it. */
  private flushBotsFromTimer(): void {
    this.saveBotsTimer = null;
    try {
      this.flushBotsNow();
    } catch (error) {
      console.error("store: debounced bots.json save failed; the next save or shutdown retries it", error);
    }
  }

  /** Synchronous, immediate write-through — used by patchBot() for the
   * inflightThreadId crash marker (unlike busy/activity, it survives a
   * restart and must be durable before a turn dispatches), by tests
   * asserting on-disk state right after a mutation (including a fresh
   * `new Store` against the same files, which reads whatever is on disk
   * right now), and by the shutdown path so a pending coalesced save is
   * never lost when the process exits. A no-op when nothing is dirty.
   * `botsDirty` is cleared only after the write succeeds, so a failed write
   * throws with the pending change still marked for the next try. */
  flushBotsNow(): void {
    if (this.saveBotsTimer) {
      clearTimeout(this.saveBotsTimer);
      this.saveBotsTimer = null;
    }
    if (!this.botsDirty) return;
    if (this.botsWritesRefused) {
      // `botsDirty` stays set on purpose: it is cleared only after a write lands, so a refused
      // write leaves the pending change marked and a later flush still tries to persist it.
      logRefusedSave(BOTS_FILE);
      return;
    }
    // busy/activity never survive a restart (reset on load above) and
    // change on every turn transition, so they are excluded here rather
    // than debounced — nothing to coalesce for state nobody reads back.
    writeFileAtomic(BOTS_FILE, JSON.stringify(this.bots.map(({ busy, activity, waitingThreadId: _waitingThreadId, ...bot }) => bot), null, 2));
    this.botsDirty = false;
  }

  private saveGroups() {
    if (this.groupsWritesRefused) {
      logRefusedSave(GROUPS_FILE);
      return;
    }
    writeFileAtomic(GROUPS_FILE, JSON.stringify(this.groups.map(({ busyBotId, ...g }) => g), null, 2));
  }

  // ── groups ────────────────────────────────────────────────────────────
  /** Subscribe to every write. Listeners run after the write and after
   * save; a throwing listener never breaks the write. */
  onChange(listener: (change: StoreChange) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private emit(change: StoreChange) {
    for (const listener of [...this.listeners]) {
      try {
        listener(change);
      } catch (error) {
        console.error("store: change listener threw", error);
      }
    }
  }

  group(id: string): GroupRecord | undefined {
    return this.groups.find((g) => g.id === id);
  }

  groupByThread(threadId: string): GroupRecord | undefined {
    return this.groups.find(
      (group) => group.threadId === threadId || group.tasks?.some((task) => task.threadId === threadId),
    );
  }

  createGroup(
    name: string,
    memberIds: string[],
    dm = false,
    section?: string,
    setup?: {
      bulletin?: string;
      defaultResponder?: GroupDefaultResponder;
      completed?: boolean;
    },
  ): GroupRecord {
    const threadId = newId();
    const createdAt = Date.now();
    const group: GroupRecord = {
      id: newId(),
      threadId,
      ...(dm
        ? {}
        : { tasks: [{ threadId, title: UNTITLED_TASK, createdAt }] }),
      name,
      memberIds,
      defaultResponder: dm
        ? { kind: "mentions" }
        : normalizeGroupDefaultResponder(setup?.defaultResponder, memberIds, false),
      bulletin: setup?.bulletin ?? "",
      unread: false,
      createdAt,
      dm: dm || undefined,
      busyBotId: null,
      section,
      ...(dm
        ? {}
        : {
            setupCompletedAt: setup?.completed ? createdAt : null,
            setupSkippedAt: null,
          }),
    };
    this.groups.unshift(group);
    this.saveGroups();
    this.emit({ type: "group", groupId: group.id });
    return group;
  }

  /** The bot⇄bot channel for a pair, if it exists (order-insensitive). */
  dmGroup(a: string, b: string): GroupRecord | undefined {
    return this.groups.find(
      (g) => g.dm && g.memberIds.length === 2 && g.memberIds.includes(a) && g.memberIds.includes(b),
    );
  }

  patchGroup(id: string, patch: Partial<Pick<GroupRecord, "name" | "avatarUrl" | "avatarCrop" | "memberIds" | "defaultResponder" | "bulletin" | "unread" | "busyBotId" | "cwd" | "extraCwds" | "pinnedMessageId" | "section" | "setupCompletedAt" | "setupSkippedAt">>): GroupRecord | null {
    const group = this.group(id);
    if (!group) return null;
    Object.assign(group, patch);
    if (!group.dm && Object.prototype.hasOwnProperty.call(patch, "pinnedMessageId")) {
      const active = this.activeGroupTask(group.id);
      if (active) active.pinnedMessageId = patch.pinnedMessageId;
    }
    group.defaultResponder = normalizeGroupDefaultResponder(
      group.defaultResponder,
      group.memberIds,
      Boolean(group.dm),
    );
    this.saveGroups();
    this.emit({ type: "group", groupId: group.id });
    return group;
  }

  /** Change a pin only while the same conversation and displayed pin still own the action. */
  setGroupMessagePin(
    groupId: string, threadId: string, next: string | null, expected: string | null,
  ): { ok: true } | { ok: false; status: number; error: string } {
    const group = this.group(groupId);
    if (!group) return { ok: false, status: 404, error: "no such room" };
    const task = this.activeGroupTask(groupId);
    if (group.threadId !== threadId || (!group.dm && task?.threadId !== threadId)) {
      return { ok: false, status: 409, error: "this room switched conversations — choose the message again" };
    }
    const previous = group.pinnedMessageId;
    if ((previous ?? null) !== expected || (task && (task.pinnedMessageId ?? null) !== expected)) {
      return { ok: false, status: 409, error: "this conversation’s pin changed — choose the message again" };
    }
    const selected = next ?? expected;
    if (!this.activePath(threadId).some((message) =>
      message.id === selected && message.kind === "text" && Boolean(message.text?.trim()),
    )) return { ok: false, status: 404, error: "no such message in this conversation" };
    if (this.groupsWritesRefused) {
      logRefusedSave(GROUPS_FILE);
      return { ok: false, status: 503, error: "room pins cannot be saved right now" };
    }
    group.pinnedMessageId = next ?? undefined;
    if (task) task.pinnedMessageId = next ?? undefined;
    try {
      this.saveGroups();
    } catch (error) {
      group.pinnedMessageId = previous;
      if (task) task.pinnedMessageId = previous;
      throw error;
    }
    this.emit({ type: "group", groupId });
    return { ok: true };
  }

  /** A thread's durable record: DB rows plus any legacy JSON leftovers. */
  private deleteThreadRecord(threadId: string) {
    this.threads.delete(threadId);
    mdb.deleteThread(threadId);
    for (const file of [messagesFile(threadId), `${messagesFile(threadId)}.imported`]) {
      try {
        unlinkSync(file);
      } catch {
        // the legacy file may not exist; the DB rows are already gone
      }
    }
    this.emit({ type: "thread.deleted", threadId });
  }

  deleteGroup(id: string): boolean {
    const group = this.group(id);
    if (!group) return false;
    // Deleting a room also deletes its threads' message rows, and that is not undoable.  A save
    // that was refused leaves this removal only in memory, so the room would come back on the next
    // boot pointing at transcripts that are already gone.  Nothing is deleted until the roster is
    // known to be writable.
    if (this.groupsWritesRefused) {
      logRefusedSave(GROUPS_FILE);
      return false;
    }
    this.groups = this.groups.filter((g) => g.id !== id);
    this.saveGroups();
    for (const threadId of new Set([group.threadId, ...(group.tasks ?? []).map((task) => task.threadId)])) {
      this.deleteThreadRecord(threadId);
    }
    this.emit({ type: "group.deleted", groupId: id });
    return true;
  }

  // ── channel tasks ────────────────────────────────────────────────────
  groupTasks(groupId: string): GroupTaskRecord[] {
    const group = this.group(groupId);
    return group?.dm ? [] : (group?.tasks ?? []);
  }

  activeGroupTask(groupId: string): GroupTaskRecord | undefined {
    const group = this.group(groupId);
    return group?.tasks?.find((task) => task.threadId === group.threadId);
  }

  groupTaskByThread(groupId: string, threadId: string): GroupTaskRecord | undefined {
    const group = this.group(groupId);
    if (!group || group.dm) return undefined;
    return group.tasks?.find((task) => task.threadId === threadId);
  }

  createGroupTask(groupId: string, title?: string): GroupTaskRecord | null {
    const group = this.group(groupId);
    if (!group || group.dm) return null;
    const task: GroupTaskRecord = {
      threadId: newId(),
      title: title?.trim() || UNTITLED_TASK,
      createdAt: Date.now(),
    };
    group.tasks = [task, ...(group.tasks ?? [])];
    group.threadId = task.threadId;
    group.pinnedCwd = undefined;
    group.pinnedMessageId = undefined;
    this.saveGroups();
    this.emit({ type: "group", groupId });
    return task;
  }

  switchGroupTask(groupId: string, threadId: string): GroupRecord | null {
    const group = this.group(groupId);
    const task = group?.tasks?.find((candidate) => candidate.threadId === threadId);
    if (!group || group.dm || !task) return null;
    group.threadId = task.threadId;
    group.pinnedCwd = task.pinnedCwd;
    group.pinnedMessageId = task.pinnedMessageId;
    this.saveGroups();
    this.emit({ type: "group", groupId });
    return group;
  }

  renameGroupTask(groupId: string, threadId: string, title: string): GroupTaskRecord | null {
    const task = this.groupTaskByThread(groupId, threadId);
    if (!task) return null;
    task.title = title.trim().slice(0, 80) || UNTITLED_TASK;
    this.saveGroups();
    this.emit({ type: "group", groupId });
    return task;
  }

  titleGroupTaskFromFirstMessage(groupId: string, text: string, threadId?: string) {
    const task = threadId ? this.groupTaskByThread(groupId, threadId) : this.activeGroupTask(groupId);
    if (!task || task.title !== UNTITLED_TASK) return;
    task.title = titleFromMessage(text);
    this.saveGroups();
    this.emit({ type: "group", groupId });
  }

  /** Move one conversation to another channel.
   *
   * The thread keeps its id, so every message, branch and active leaf comes
   * with it untouched — only which channel lists it changes.  A channel is
   * never left without a conversation: moving the one it is currently
   * showing hands it the next most recent, and a channel down to its last
   * task keeps it, because an empty channel has nothing to open. */
  moveGroupTask(fromGroupId: string, threadId: string, toGroupId: string): GroupRecord[] | null {
    if (fromGroupId === toGroupId) return null;
    const from = this.group(fromGroupId);
    const to = this.group(toGroupId);
    if (!from || !to || from.dm || to.dm) return null;
    if (!from.tasks || from.tasks.length < 2) return null;
    const task = from.tasks.find((entry) => entry.threadId === threadId);
    if (!task) return null;
    if (task.workspaceContext && task.workspaceContext.appRef.id !== toGroupId) {
      throw Object.assign(new Error("this conversation belongs to another App — move it to its original App group"), { status: 409 });
    }

    from.tasks = from.tasks.filter((entry) => entry.threadId !== threadId);
    if (from.threadId === threadId) {
      const next = from.tasks[0]!;
      from.threadId = next.threadId;
      from.pinnedCwd = next.pinnedCwd;
      from.pinnedMessageId = next.pinnedMessageId;
    }
    to.tasks = [task, ...(to.tasks ?? [])];

    this.saveGroups();
    this.emit({ type: "group", groupId: from.id });
    this.emit({ type: "group", groupId: to.id });
    return [from, to];
  }

  /** Move a channel's conversation to a bot, where it becomes one of that
   * bot's own threads.
   *
   * The thread id survives, so the transcript comes across whole — what
   * changes is who answers next.  The conversation arrives without resume
   * cursors because those belong to the channel's turns, not this bot's:
   * the next turn starts a fresh provider session over the same history. */
  /** Move one of a bot's conversations to another bot.
   *
   * The thread id survives, so the transcript comes with it; the resume
   * cursors do not, because they name a provider session belonging to the
   * bot it came from.  A bot keeps its last conversation, for the same
   * reason a channel does: there would be nothing left to open. */
  moveTaskToBot(fromBotId: string, threadId: string, toBotId: string): BotRecord[] | null {
    if (fromBotId === toBotId) return null;
    const from = this.bot(fromBotId);
    const to = this.bot(toBotId);
    if (!from || !to || !from.tasks || from.tasks.length < 2) return null;
    const task = from.tasks.find((entry) => entry.threadId === threadId);
    if (!task) return null;

    from.tasks = from.tasks.filter((entry) => entry.threadId !== threadId);
    if (from.threadId === threadId) {
      const next = from.tasks[0]!;
      from.threadId = next.threadId;
      from.resumeCursors = {};
    }
    to.tasks = [{ ...task, resumeCursors: {}, lastInstanceId: undefined }, ...(to.tasks ?? [])];

    this.saveBots();
    this.emit({ type: "bot", botId: from.id });
    this.emit({ type: "bot", botId: to.id });
    return [from, to];
  }

  /** Fold one of a bot's conversations into another.  The destination
   * thread keeps its id and resume cursors; the source task is deleted.
   * A divider plus the source messages are appended so the transcript
   * stays one conversation the model can keep reading. */
  mergeBotTasks(botId: string, fromThreadId: string, intoThreadId: string): BotRecord | null {
    if (fromThreadId === intoThreadId) return null;
    const bot = this.bot(botId);
    if (!bot || !bot.tasks || bot.tasks.length < 2) return null;
    const from = bot.tasks.find((entry) => entry.threadId === fromThreadId);
    const into = bot.tasks.find((entry) => entry.threadId === intoThreadId);
    if (!from || !into) return null;
    if (!taskWorkspaceContextsMatch(from.workspaceContext, into.workspaceContext)) {
      throw Object.assign(new Error("these conversations have different App bindings — keep them separate"), { status: 409 });
    }

    const incoming = this.messagesFor(fromThreadId);
    if (incoming.length > 0) {
      const label = from.title?.trim() || "Merged thread";
      // The divider and the copied messages land as one write and one
      // frame.  A conversation that holds thousands of messages would
      // otherwise mean thousands of commits and thousands of redraws on
      // every client watching it.
      this.appendMessages(intoThreadId, [
        { role: "user", kind: "text", text: `Merged “${label}” into this thread.` },
        ...incoming.map((message) => {
          const { id: _id, parentId: _parent, clientNonce: _clientNonce, ...rest } = message;
          return rest;
        }),
      ]);
    }

    // The source task's automation key (and any it already collected from
    // an earlier merge) must survive its deletion below, or the next
    // webhook/routine firing misses `taskByAutomationKey`, then misses the
    // run-history fallback too (the source thread is gone), and mints a
    // fresh duplicate task — exactly what keyed tasks exist to prevent.
    const mergedKeys = [from.automationKey, ...(from.automationKeyAliases ?? [])].filter(
      (key): key is string => Boolean(key),
    );
    if (mergedKeys.length > 0) {
      const aliases = new Set(into.automationKeyAliases ?? []);
      for (const key of mergedKeys) {
        if (key === into.automationKey) continue;
        aliases.add(key);
      }
      into.automationKeyAliases = aliases.size > 0 ? [...aliases] : undefined;
    }

    return this.deleteTask(botId, fromThreadId, "task-order");
  }

  /** Fold one of a room's conversations into another.  Direct-message
   * channels stay single-threaded and cannot merge. */
  mergeGroupTasks(groupId: string, fromThreadId: string, intoThreadId: string): GroupRecord | null {
    if (fromThreadId === intoThreadId) return null;
    const group = this.group(groupId);
    if (!group || group.dm || !group.tasks || group.tasks.length < 2) return null;
    const from = group.tasks.find((entry) => entry.threadId === fromThreadId);
    const into = group.tasks.find((entry) => entry.threadId === intoThreadId);
    if (!from || !into) return null;
    if (!taskWorkspaceContextsMatch(from.workspaceContext, into.workspaceContext)) {
      throw Object.assign(new Error("these conversations have different App bindings — keep them separate"), { status: 409 });
    }

    const incoming = this.messagesFor(fromThreadId);
    if (incoming.length > 0) {
      const label = from.title?.trim() || "Merged thread";
      // The divider and the copied messages land as one write and one
      // frame.  A conversation that holds thousands of messages would
      // otherwise mean thousands of commits and thousands of redraws on
      // every client watching it.
      this.appendMessages(intoThreadId, [
        { role: "user", kind: "text", text: `Merged “${label}” into this thread.` },
        ...incoming.map((message) => {
          const { id: _id, parentId: _parent, clientNonce: _clientNonce, ...rest } = message;
          return rest;
        }),
      ]);
    }

    return this.deleteGroupTask(groupId, fromThreadId, "task-order");
  }

  /** Fold every extra bot and room conversation into the active thread.
   * Used when switching the workspace to Simple with merge opted in.
   *
   * A conversation that cannot merge blocks the whole switch.  Simple would
   * hide it, and folding only the rest would look like every conversation
   * had been combined.  Nothing is moved, and the error names what stayed
   * separate so the settings card can say so before the person commits. */
  mergeAllExtraThreads(): { bots: number; groups: number; threads: number } {
    const blocked = simpleMergeConflicts([...this.bots, ...this.groups]);
    if (blocked.length > 0) {
      throw Object.assign(new Error(simpleMergeRefusal(blocked)), { status: 409 });
    }
    let bots = 0;
    let groups = 0;
    let threads = 0;
    for (const bot of this.bots) {
      const into = bot.threadId;
      const extras = [...(bot.tasks ?? [])]
        .filter((task) => task.threadId !== into)
        .sort((a, b) => a.createdAt - b.createdAt);
      if (extras.length === 0) continue;
      bots += 1;
      for (const extra of extras) {
        if (this.mergeBotTasks(bot.id, extra.threadId, into)) threads += 1;
      }
    }
    for (const group of this.groups) {
      if (group.dm) continue;
      const into = group.threadId;
      const extras = [...(group.tasks ?? [])]
        .filter((task) => task.threadId !== into)
        .sort((a, b) => a.createdAt - b.createdAt);
      if (extras.length === 0) continue;
      groups += 1;
      for (const extra of extras) {
        if (this.mergeGroupTasks(group.id, extra.threadId, into)) threads += 1;
      }
    }
    return { bots, groups, threads };
  }

  /** Fold every other conversation of ONE bot into the chosen destination.
   *
   * Scoped to a single bot, and unlike the workspace-wide
   * `mergeAllExtraThreads`, a source that cannot merge does not abort the
   * rest: a thread bound to a different App is left alone and reported, so
   * a person sees exactly what stayed behind instead of a refusal that
   * merged nothing.  The workspace switch refuses outright, because Simple
   * would hide a conversation the merge had to leave separate.
   *
   * Sources fold oldest first, so the destination's own transcript stays at
   * the front and the merged text reads in chronological order. */
  mergeAllBotTasks(botId: string, intoThreadId: string): {
    bot: BotRecord | null;
    merged: string[];
    skipped: Array<{ threadId: string; title: string; reason: string }>;
  } | null {
    const bot = this.bot(botId);
    if (!bot || !bot.tasks || bot.tasks.length < 2) return null;
    const into = bot.tasks.find((entry) => entry.threadId === intoThreadId);
    if (!into) return null;

    const merged: string[] = [];
    const skipped: Array<{ threadId: string; title: string; reason: string }> = [];
    // Each source's start is read ONCE, before the sort: a comparator that
    // reads it hydrates the whole transcript — base64 captures included —
    // again and again, and a long conversation is the case that hurts most.
    const sources = bot.tasks
      .filter((task) => task.threadId !== intoThreadId)
      .map((task) => ({ task, start: this.threadStart(task) }))
      .sort((a, b) => a.start - b.start || a.task.createdAt - b.task.createdAt)
      .map((entry) => entry.task);

    // The bot's live conversation must not move while the fold runs:
    // `deleteTask` hands the active thread to whatever is left first, so
    // without this the bot would briefly point at another conversation and
    // every frame the client receives mid-merge would name the wrong one.
    bot.threadId = intoThreadId;

    for (const source of sources) {
      if (!taskWorkspaceContextsMatch(source.workspaceContext, into.workspaceContext)) {
        skipped.push({
          threadId: source.threadId,
          title: source.title || UNTITLED_TASK,
          reason: taskWorkspaceMergeSkipReason(source.workspaceContext, into.workspaceContext),
        });
        continue;
      }
      if (this.mergeBotTasks(botId, source.threadId, intoThreadId)) merged.push(source.threadId);
      // The merge deletes the source, and a deletion can hand the active
      // thread to another conversation; the destination is the one that
      // has to stay live.
      bot.threadId = intoThreadId;
    }

    // Deleting a task can move the bot's active thread, so the destination
    // is set explicitly: the merged conversation is the one to read next.
    const fresh = this.bot(botId);
    if (fresh && fresh.tasks?.some((task) => task.threadId === intoThreadId)) {
      const destination = fresh.tasks.find((task) => task.threadId === intoThreadId)!;
      fresh.threadId = intoThreadId;
      fresh.resumeCursors = { ...destination.resumeCursors };
      this.saveBots();
      this.emit({ type: "bot", botId: fresh.id });
    }
    return { bot: fresh ?? null, merged, skipped };
  }

  /** When a conversation started, for ordering a merge.  The first message is
   * the honest start; the task's own creation time stands in for a thread
   * that has not spoken yet, and breaks a tie between two that did.
   *
   * The timestamp is read at the SQL boundary, not through the transcript:
   * a long conversation would otherwise be pulled into memory — with every
   * base64 capture in it — just to learn when it began. */
  private threadStart(task: TaskRecord): number {
    const first = mdb.firstMessageAt(task.threadId, messagesFile(task.threadId));
    return first ?? task.createdAt;
  }

  /** Move one of a bot's conversations into a channel, where the channel's
   * members answer it from then on. */
  moveTaskToGroup(fromBotId: string, threadId: string, groupId: string): {
    bot: BotRecord;
    group: GroupRecord;
  } | null {
    const bot = this.bot(fromBotId);
    const group = this.group(groupId);
    if (!bot || !group || group.dm || !bot.tasks || bot.tasks.length < 2) return null;
    const task = bot.tasks.find((entry) => entry.threadId === threadId);
    if (!task) return null;
    if (task.workspaceContext && task.workspaceContext.appRef.id !== groupId) {
      throw Object.assign(new Error("this conversation belongs to another App — move it to its original App group"), { status: 409 });
    }

    bot.tasks = bot.tasks.filter((entry) => entry.threadId !== threadId);
    if (bot.threadId === threadId) {
      const next = bot.tasks[0]!;
      bot.threadId = next.threadId;
      bot.resumeCursors = {};
    }
    const moved: GroupTaskRecord = {
      threadId: task.threadId,
      title: task.title,
      createdAt: task.createdAt,
    };
    // A move is not a person unarchiving a thread:  the stamp travels with it.
    if (task.archivedAt !== undefined) moved.archivedAt = task.archivedAt;
    if (task.cwd !== undefined) moved.pinnedCwd = task.cwd;
    if (task.workspaceContext) moved.workspaceContext = structuredClone(task.workspaceContext);
    group.tasks = [moved, ...(group.tasks ?? [])];

    this.saveBots();
    this.saveGroups();
    this.emit({ type: "bot", botId: bot.id });
    this.emit({ type: "group", groupId: group.id });
    return { bot, group };
  }

  moveGroupTaskToBot(groupId: string, threadId: string, botId: string): {
    group: GroupRecord;
    bot: BotRecord;
  } | null {
    const group = this.group(groupId);
    const bot = this.bot(botId);
    if (!group || !bot || group.dm) return null;
    if (!group.tasks || group.tasks.length < 2) return null;
    const task = group.tasks.find((entry) => entry.threadId === threadId);
    if (!task) return null;

    group.tasks = group.tasks.filter((entry) => entry.threadId !== threadId);
    if (group.threadId === threadId) {
      const next = group.tasks[0]!;
      group.threadId = next.threadId;
      group.pinnedCwd = next.pinnedCwd;
      group.pinnedMessageId = next.pinnedMessageId;
    }
    const moved: TaskRecord = {
      threadId: task.threadId,
      title: task.title,
      createdAt: task.createdAt,
      resumeCursors: {},
    };
    // The same rule on the way back:  a conversation that was put away stays
    // put away until a person asks for it.
    if (task.archivedAt !== undefined) moved.archivedAt = task.archivedAt;
    if (task.pinnedCwd !== undefined) moved.cwd = task.pinnedCwd;
    if (task.workspaceContext) moved.workspaceContext = structuredClone(task.workspaceContext);
    bot.tasks = [moved, ...(bot.tasks ?? [])];

    this.saveGroups();
    this.saveBots();
    this.emit({ type: "group", groupId: group.id });
    this.emit({ type: "bot", botId: bot.id });
    return { group, bot };
  }

  deleteGroupTask(groupId: string, threadId: string, fallback: TaskFallback = "recently-written"): GroupRecord | null {
    const group = this.group(groupId);
    if (!group || group.dm || !group.tasks || group.tasks.length < 2) return null;
    if (!group.tasks.some((task) => task.threadId === threadId)) return null;
    const remaining = group.tasks.filter((task) => task.threadId !== threadId);
    if (!remaining.length) return null;
    const next = group.threadId === threadId ? replacementTask(remaining, fallback) : undefined;
    group.tasks = remaining;
    this.deleteThreadRecord(threadId);
    if (next) {
      group.threadId = next.threadId;
      group.pinnedCwd = next.pinnedCwd;
      group.pinnedMessageId = next.pinnedMessageId;
    }
    this.saveGroups();
    this.emit({ type: "group", groupId });
    return group;
  }

  /** Toggle an emoji reaction on a message ("user" or a member botId). */
  toggleReaction(threadId: string, messageId: string, emoji: string, by: string): Message | null {
    const existing = this.messagesFor(threadId).find((m) => m.id === messageId);
    if (!existing) return null;
    const reactions = existing.reactions ?? [];
    const at = reactions.findIndex((r) => r.emoji === emoji && r.by === by);
    const next = at >= 0 ? reactions.filter((_, i) => i !== at) : [...reactions, { emoji, by }];
    return this.patchMessage(threadId, messageId, { reactions: next.length ? next : undefined });
  }

  private thread(threadId: string): ThreadState {
    const t = this.threads.get(threadId);
    if (t) return t;
    // SQLite is the source of truth; a thread with no rows imports its
    // legacy messages-<threadId>.json once, inside readThread
    return this.cacheThread(threadId, mdb.readThread(threadId, messagesFile(threadId)));
  }

  /** Finish hydrating a full set of thread rows into the cache: chain any
   * legacy (pre-branching) rows' parentId in array order, default the
   * active leaf to the newest message, and store it (evicting the LRU
   * entry if the cache is now over its bound). Shared by a full load and
   * by messagesTail() when its bounded read turns out to be the whole
   * thread anyway. */
  private cacheThread(threadId: string, rows: mdb.ThreadRows): ThreadState {
    const { messages, activeLeafId: storedLeaf } = rows;
    let activeLeafId = storedLeaf;
    // legacy rows carry no parentId — chain them in array order
    let prev: string | null = null;
    for (const m of messages) {
      if (m.parentId === undefined) m.parentId = prev;
      prev = m.id;
    }
    if (!activeLeafId) activeLeafId = messages.at(-1)?.id ?? null;
    const t = { messages, activeLeafId };
    this.threads.set(threadId, t);
    return t;
  }

  messagesFor(threadId: string): Message[] {
    return this.thread(threadId).messages;
  }

  hasPendingRoomRequest(threadId: string): boolean {
    const warm = this.threads.peek(threadId);
    if (warm) return warm.messages.some(mdb.isPendingRoomRequest);
    return mdb.hasPendingRoomRequest(threadId, messagesFile(threadId));
  }

  /** Lightweight thread summary (`lastMessage`, `messageCount`, `startedAt`)
   * without hydrating or caching cold transcripts in `ThreadCache`. */
  threadSummary(threadId: string): mdb.ThreadSummary {
    const warm = this.threads.peek(threadId);
    if (warm) {
      return {
        lastMessage: mdb.clipTaskLastMessage(warm.messages.at(-1)),
        messageCount: warm.messages.length,
        startedAt: warm.messages[0]?.at,
      };
    }
    return mdb.readThreadSummary(threadId, messagesFile(threadId));
  }

  /** The full transcript for a read-only response, WITHOUT pinning the thread
   *  in the LRU. `messagesFor` caches every thread it hydrates, and
   *  GET /api/bots without `?messages=` calls it for every bot AND every
   *  group in one request — so a single unpaginated poll pulled the whole
   *  database into the heap and kept it there. The LRU bounds the thread
   *  COUNT, not a thread's size: 64 fully-hydrated threads with inline
   *  base64 captures measured 74 GB RSS over one working day, which on this
   *  16 GB Mac drove swap until the disk was full (BF-2424).
   *
   *  An already-warm thread serves straight from memory; a cold one is read,
   *  returned, and left to the GC — the response is byte-identical either
   *  way. Mutating callers keep using `messagesFor`, which must stay cached. */
  messagesForTransient(threadId: string): Message[] {
    const warm = this.threads.get(threadId);
    if (warm) return warm.messages;
    const { messages } = mdb.readThread(threadId, messagesFile(threadId));
    // legacy rows carry no parentId — chain them in array order, the same
    // fixup cacheThread() applies, so the response matches a cached read
    let prev: string | null = null;
    for (const m of messages) {
      if (m.parentId === undefined) m.parentId = prev;
      prev = m.id;
    }
    return messages;
  }

  /** A bounded page of a thread's newest messages, for callers that only
   * need a display page — the GET /api/bots hydrate and a fresh
   * scrollback view. Reads just `limit` rows at the SQL boundary instead
   * of the whole transcript (HS12/HS21), unless the thread is already
   * cached from other work (then it's a plain in-memory slice, no extra
   * SQL) or the bounded read comes back as the complete thread anyway
   * (short thread, or a one-time legacy import) — that gets cached like
   * any other full load so a later messagesFor() doesn't re-read it.
   * Legacy rows that predate per-message parentId are only chained
   * correctly on a full load, so a bounded page missing that context
   * falls back to one rather than returning messages with a broken
   * parent chain. */
  messagesTail(threadId: string, limit: number): { messages: Message[]; hasMore: boolean; activeLeafId: string | null } {
    let state = this.threads.get(threadId);
    if (!state) {
      const tail = mdb.readThreadTail(threadId, messagesFile(threadId), limit);
      const legacyRows = tail.hasMore !== undefined && tail.messages.some((m) => m.parentId === undefined);
      if (tail.hasMore !== true || legacyRows) {
        state = this.cacheThread(threadId, legacyRows ? mdb.readThread(threadId, messagesFile(threadId)) : tail);
      } else {
        return {
          messages: tail.messages,
          hasMore: tail.hasMore,
          activeLeafId: tail.activeLeafId ?? tail.messages.at(-1)?.id ?? null,
        };
      }
    }
    const { messages, activeLeafId } = state;
    const start = Math.max(0, messages.length - limit);
    return { messages: messages.slice(start), hasMore: start > 0, activeLeafId };
  }

  /** Batch-read the newest `limit` messages for many threads at once (e.g.
   * `GET /api/bots?messages=N`), avoiding N individual queries and avoiding
   * hydrating cold transcripts into the LRU cache. Falls back to `messagesTail`
   * for threads that have not been migrated from legacy JSON yet or carry rows
   * predating per-message `parentId`. */
  messagesTails(
    threadIds: readonly string[],
    limit: number,
  ): Map<string, { messages: Message[]; hasMore: boolean; activeLeafId: string | null }> {
    const out = new Map<string, { messages: Message[]; hasMore: boolean; activeLeafId: string | null }>();
    const coldIds: string[] = [];
    for (const threadId of new Set(threadIds)) {
      const state = this.threads.get(threadId);
      if (state) {
        const start = Math.max(0, state.messages.length - limit);
        out.set(threadId, {
          messages: state.messages.slice(start),
          hasMore: start > 0,
          activeLeafId: state.activeLeafId,
        });
      } else {
        coldIds.push(threadId);
      }
    }
    if (coldIds.length === 0) return out;

    const batched = mdb.readThreadsTail(coldIds, limit + 1);
    const leaves = mdb.readActiveLeaves(coldIds);
    for (const threadId of coldIds) {
      const rows = batched.get(threadId) ?? [];
      if (rows.length === 0) {
        // Could be an empty thread or an unimported legacy JSON file — let
        // messagesTail run the one-time legacy import when needed.
        out.set(threadId, this.messagesTail(threadId, limit));
        continue;
      }
      const hasMore = rows.length > limit;
      const page = hasMore ? rows.slice(rows.length - limit) : rows;
      const legacyRows = page.some((m) => m.parentId === undefined);
      if (!hasMore || legacyRows) {
        const state = this.cacheThread(
          threadId,
          legacyRows
            ? mdb.readThread(threadId, messagesFile(threadId))
            : { messages: page, activeLeafId: leaves.get(threadId) ?? null },
        );
        const start = Math.max(0, state.messages.length - limit);
        out.set(threadId, {
          messages: state.messages.slice(start),
          hasMore: start > 0,
          activeLeafId: state.activeLeafId,
        });
      } else {
        out.set(threadId, {
          messages: page,
          hasMore: true,
          activeLeafId: leaves.get(threadId) ?? page.at(-1)?.id ?? null,
        });
      }
    }
    return out;
  }

  /** Read a thread's `activeLeafId` without hydrating a cold DB-backed thread. */
  activeLeafTransient(threadId: string): string | null {
    const warm = this.threads.get(threadId);
    if (warm) return warm.activeLeafId;
    if (mdb.hasThreadRows(threadId)) return mdb.readActiveLeaf(threadId) ?? mdb.readNewestMessageId(threadId);
    return this.thread(threadId).activeLeafId;
  }

  /** Test-only: whether a thread's messages are currently warm in the LRU,
   * so a test can prove a bounded read stayed bounded (or that eviction
   * actually happened) without depending on internal call counts. Reads
   * membership only — does not touch LRU order. */
  threadIsCachedForTests(threadId: string): boolean {
    return this.threads.has(threadId);
  }

  activeLeaf(threadId: string): string | null {
    return this.thread(threadId).activeLeafId;
  }

  /** The visible conversation: root → activeLeafId. */
  activePath(threadId: string): Message[] {
    const t = this.thread(threadId);
    const byId = new Map(t.messages.map((m) => [m.id, m]));
    const path: Message[] = [];
    let cur = t.activeLeafId ? byId.get(t.activeLeafId) : undefined;
    while (cur) {
      path.push(cur);
      cur = cur.parentId ? byId.get(cur.parentId) : undefined;
    }
    return path.reverse();
  }

  /** The window of the active path a side question reads:  the text rows at
   *  or before the anchor, and the anchor itself.  Walking back from the
   *  leaf keeps the work to the window instead of the whole conversation,
   *  and the rows it returns are the rows the whole path would have given.
   *  An anchor that is no longer on the path yields nothing, which is how a
   *  side conversation that lost its anchor ends. */
  activePathWindow(threadId: string, textRows: number, anchorId?: string): Message[] {
    const t = this.thread(threadId);
    const byId = new Map(t.messages.map((m) => [m.id, m]));
    const window: Message[] = [];
    let cur = t.activeLeafId ? byId.get(t.activeLeafId) : undefined;
    let atAnchor = anchorId === undefined;
    let kept = 0;
    while (cur) {
      if (anchorId !== undefined && cur.id === anchorId) {
        atAnchor = true;
        window.push(cur);
        // The anchor counts as one of the rows the window keeps when it is a
        // row a side question reads, so the window holds the same rows the
        // whole path would have given.
        if (this.isSideQuestionRow(cur)) kept += 1;
      } else if (atAnchor) {
        // Only the rows a side question reads count against the window:  a
        // system line and a blank one take no space, so they cannot push
        // older words out of it.
        if (this.isSideQuestionRow(cur)) {
          if (kept >= textRows) break;
          kept += 1;
          window.push(cur);
        }
      }
      cur = cur.parentId ? byId.get(cur.parentId) : undefined;
    }
    window.reverse();
    return window;
  }

  /** A row a side question reads:  a person's words or a bot's own.  A
   *  system line (an auto-delivered instruction) and a blank row are not
   *  words, and the side question leaves them out. */
  private isSideQuestionRow(message: Message): boolean {
    return message.kind === "text" && message.role !== "system" && Boolean(message.text?.trim());
  }

  /** IDs on the active branch without loading uncached threads into `ThreadCache`. */
  activePathIds(threadId: string): Set<string> {
    if (this.threads.has(threadId)) {
      return new Set(this.activePath(threadId).map((m) => m.id));
    }
    return mdb.activePathIds(threadId);
  }

  appendMessage(threadId: string, message: Omit<Message, "id" | "at"> & { at?: number }): Message {
    const t = this.thread(threadId);
    const full: Message = { id: newId(), at: Date.now(), parentId: t.activeLeafId, ...redactBotAuthored(message) };
    mdb.appendMessage(threadId, full);
    t.messages.push(full);
    this.threads.recordAppend(threadId);
    t.activeLeafId = full.id;
    if (full.kind === "screen") {
      for (const pruned of this.pruneScreenFrames(t)) {
        mdb.updateMessage(threadId, pruned);
        this.emit({ type: "message.patch", threadId, message: pruned });
      }
    }
    this.emit({ type: "message", threadId, message: full });
    // A message landing here IS the "new activity" an until-activity snooze
    // waits for — whoever caused it, a person, a routine or the bot itself.
    // Every path that adds to a transcript funnels through here, so this one
    // hook is the whole alarm.  A timed snooze is left to its clock.
    if (this.threadsAwaitingActivity.has(threadId)) this.wakeThreadOnActivity(threadId);
    // The first-run quiz is not a live ask. Talking past it hides it so the
    // transcript is just the greeting plus what they said. Cards with a
    // requestId are permission/question prompts and stay until answered.
    // role "system" covers auto-delivered routine/webhook/resource
    // instructions (stored that way so iOS/desktop never paint a blue user
    // bubble for them) — a thread that opens with one of those should not
    // leave the onboarding card stuck forever either.
    if ((full.role === "user" || full.role === "system") && full.kind === "text") this.dismissOnboardingCard(threadId);
    return full;
  }

  /** Append a WHOLE transcript to a thread in one write and one frame.
   *
   * Folding a long conversation into another copies every message it holds.
   * One transaction per message meant thousands of commits, and one frame
   * per message meant a client redrawing the conversation thousands of
   * times; both are the wrong shape for a bulk copy.  The rows land
   * together, the branch head moves to the last one, and the client gets
   * the batch in a single piece. */
  appendMessages(
    threadId: string,
    messages: Array<Omit<Message, "id" | "at" | "parentId"> & { id?: string; at?: number; parentId?: string }>,
  ): Message[] {
    const t = this.thread(threadId);
    const full: Message[] = [];
    let parentId = t.activeLeafId;
    for (const message of messages) {
      const { id, at, parentId: wanted, ...rest } = message;
      const entry: Message = {
        id: id ?? newId(),
        at: at ?? Date.now(),
        parentId: wanted ?? parentId,
        ...redactBotAuthored(rest),
      };
      parentId = entry.id;
      full.push(entry);
    }
    if (full.length === 0) return full;
    mdb.appendMessages(threadId, full);
    t.messages.push(...full);
    this.threads.recordAppend(threadId, full.length);
    t.activeLeafId = full[full.length - 1]!.id;
    // The first-run quiz is not a live ask, and talking past it hides it.
    // A bulk copy carries the same user or system text a single message
    // would, so it talks past it too — otherwise a merged conversation that
    // starts with the greeting leaves the quiz on screen forever.
    if (full.some((message) => (message.role === "user" || message.role === "system") && message.kind === "text")) {
      this.dismissOnboardingCard(threadId);
    }
    if (full.some((message) => message.kind === "screen")) {
      for (const pruned of this.pruneScreenFrames(t)) {
        mdb.updateMessage(threadId, pruned);
        this.emit({ type: "message.patch", threadId, message: pruned });
      }
    }
    this.emit({ type: "messages", threadId, messages: full });
    // A bulk copy is activity on the thread, same as a message that arrived
    // on its own, so an until-activity snooze waits on it too.
    if (this.threadsAwaitingActivity.has(threadId)) this.wakeThreadOnActivity(threadId);
    return full;
  }

  /** Hide the first-run quiz on this thread, if it is still open. */
  dismissOnboardingCard(threadId: string): Message | null {
    const t = this.thread(threadId);
    const card = t.messages.find(
      (message) => message.kind === "options" && message.card && !message.card.requestId && !message.card.dismissed,
    );
    if (!card?.card) return null;
    return this.patchMessage(threadId, card.id, { card: { ...card.card, dismissed: true } });
  }

  /** Screen frames are ~100-500KB of base64 each; keeping every frame of a
   * long computer session bloats the transcript for nothing the client
   * would ever show. The newest few keep their pixels; older ones stay in
   * the transcript as placeholders. Mirrors the client's own frame cap.
   * Returns the messages whose pixels were dropped so the caller can
   * persist exactly those. */
  private pruneScreenFrames(t: { messages: Message[] }, keep = 4): Message[] {
    const pruned: Message[] = [];
    let seen = 0;
    for (let i = t.messages.length - 1; i >= 0 && seen < t.messages.length; i--) {
      const m = t.messages[i];
      if (m.kind !== "screen" || !m.png) continue;
      seen += 1;
      if (seen > keep) {
        m.png = undefined;
        pruned.push(m);
      }
    }
    return pruned;
  }

  /** Fork the conversation: a new message that replaces `sourceId`
   * (same parent, new text) and becomes the active leaf.  Preserves the
   * source's role, automationSource, and sender. A branched delegation is
   * rerun directly, not mirrored into its former bot-to-bot channel, so it
   * must not claim a peer-thread link to an exchange that never happened. */
  branchMessage(threadId: string, sourceId: string, text: string, key?: mdb.ConversationActionKey): Message | null {
    const t = this.thread(threadId);
    const source = t.messages.find((m) => m.id === sourceId);
    // A recorded utterance keeps its original bytes and recognition result.
    // Review it separately instead of branching away from the evidence.
    if (!source || source.recording) return null;
    const full: Message = {
      id: newId(),
      at: Date.now(),
      role: source.role === "system" ? "system" : "user",
      kind: "text",
      text,
      parentId: source.parentId ?? null,
      replyToId: source.replyToId,
      automationSource: source.automationSource,
      // an edit or retry of a routine's prompt is still that routine's turn
      toolPolicy: source.toolPolicy,
      from: source.from ? { ...source.from } : undefined,
      comm: source.comm && source.automationSource !== "delegation" &&
        !isDelegationMessage({ role: source.role, text: source.text, automationSource: source.automationSource })
        ? { ...source.comm } : undefined,
    };
    mdb.appendMessage(threadId, full, key);
    t.messages.push(full);
    this.threads.recordAppend(threadId);
    t.activeLeafId = full.id;
    this.emit({ type: "message", threadId, message: full });
    return full;
  }

  /** Point the visible conversation at the branch containing `messageId`,
   * descending to that branch's most recently active leaf. */
  setActiveLeaf(threadId: string, messageId: string, key?: mdb.ConversationActionKey): string | null {
    const t = this.thread(threadId);
    let found = false;
    const newestChild = new Map<string, Message>();
    for (const row of t.messages) {
      if (row.id === messageId) found = true;
      if (row.parentId == null) continue;
      const previous = newestChild.get(row.parentId);
      // Match the old descent: a later row wins ties in insertion order.
      if (!previous || row.at >= previous.at) newestChild.set(row.parentId, row);
    }
    if (!found) return null;
    let cur = messageId;
    const visited = new Set<string>();
    while (!visited.has(cur)) {
      visited.add(cur);
      const child = newestChild.get(cur);
      if (!child) {
        if (key) mdb.switchConversationBranch(threadId, cur, key);
        else mdb.setActiveLeaf(threadId, cur);
        t.activeLeafId = cur;
        this.emit({ type: "thread", threadId, activeLeafId: cur });
        return cur;
      }
      cur = child.id;
    }
    return null;
  }

  /** A restart drops the in-memory helper tracker.  Any card still marked
   * running is settled failed, so the header stops counting it and the
   * duration stops ticking. */
  settleInterruptedHelpers(now = Date.now()): number {
    let settled = 0;
    for (const row of mdb.runningHelperRows()) {
      if (!row.message.helper) continue;
      const helper = interruptedHelper(row.message.helper, now);
      if (!helper) continue;
      // A warm thread patches in place; a cold one patches its single row
      // by id so boot never hydrates a large thread to settle one card.
      if (this.threads.has(row.threadId)) {
        if (this.patchMessage(row.threadId, row.message.id, { helper })) settled += 1;
        continue;
      }
      const updated: Message = { ...row.message, helper };
      mdb.updateMessage(row.threadId, updated);
      this.emit({ type: "message.patch", threadId: row.threadId, message: updated });
      settled += 1;
    }
    return settled;
  }

  /** Whether one message exists, without hydrating its thread when cold —
   * the held-work restore at boot only needs this lookup by id. A cold
   * thread with no rows yet may still hold the message in its legacy JSON
   * file, so only that case falls back to the hydrating read (which imports
   * the file once); a thread with rows keeps the bounded by-id lookup. */
  hasMessage(threadId: string, messageId: string): boolean {
    const warm = this.threads.get(threadId);
    if (warm) return warm.messages.some((m) => m.id === messageId);
    if (!mdb.hasThreadRows(threadId)) {
      return this.thread(threadId).messages.some((m) => m.id === messageId);
    }
    return mdb.readMessageById(threadId, messageId) !== null;
  }

  /** Read one message by id without hydrating a cold DB-backed thread.
   * Falls back to the hydrating read only for threads that have not yet been
   * imported from their legacy JSON file. */
  messageById(threadId: string, messageId: string): Message | null {
    const warm = this.threads.get(threadId);
    if (warm) return warm.messages.find((m) => m.id === messageId) ?? null;
    if (!mdb.hasThreadRows(threadId)) {
      return this.thread(threadId).messages.find((m) => m.id === messageId) ?? null;
    }
    return mdb.readMessageById(threadId, messageId);
  }

  patchMessage(threadId: string, messageId: string, patch: Partial<Message>): Message | null {
    const t = this.thread(threadId);
    const idx = t.messages.findIndex((m) => m.id === messageId);
    const previous = t.messages[idx];
    if (!previous) return null;
    const message = { ...previous, ...patch, card: patch.card ?? previous.card };
    t.messages[idx] = message;
    mdb.updateMessage(threadId, message);
    const change: StoreChange = { type: "message.patch", threadId, message };
    if (message.kind !== "options" && mdb.isPendingRoomRequest(previous)) change.roomRequestChanged = true;
    this.emit(change);
    return message;
  }

  bot(id: string) {
    return this.bots.find((b) => b.id === id) ?? null;
  }

  botByThread(threadId: string) {
    return this.bots.find((b) => b.threadId === threadId || b.tasks?.some((t) => t.threadId === threadId)) ?? null;
  }

  createBot(
    profile: Partial<
      Pick<BotRecord, "name" | "title" | "description" | "color" | "mascotExpression" | "modelSelection" | "section">
    > = {},
    opts: {
      /** false = no greeting/onboarding seed. Imported bots must not open
       * with a first-person greeting the user never asked for. */
      seedMessages?: boolean;
    } = {},
  ): BotRecord {
    const name = profile.name?.trim() || pickBotName(this.bots.map((b) => b.name));
    const section = sectionKey(profile.section);
    const bot: BotRecord = {
      id: newId(),
      threadId: newId(),
      name,
      title: profile.title ?? "",
      description: profile.description ?? "",
      notifications: true,
      color: profile.color ?? COLORS[this.bots.length % COLORS.length],
      ...(profile.mascotExpression ? { mascotExpression: profile.mascotExpression } : {}),
      unread: false,
      modelSelection: profile.modelSelection ?? this.defaultSelection(),
      resumeCursors: {},
      createdAt: Date.now(),
    };
    if (section) bot.section = section;
    bot.tasks = [{ threadId: bot.threadId, title: UNTITLED_TASK, createdAt: bot.createdAt, resumeCursors: {} }];
    this.bots.unshift(bot);
    this.saveBots();
    // Announce the owner before its onboarding transcript. SSE clients need
    // the bot/thread mapping before they can place either message.
    this.emit({ type: "bot", botId: bot.id });
    if (opts.seedMessages !== false) {
      this.appendMessage(bot.threadId, {
        role: "bot",
        kind: "text",
        text: `Hey — I'm ${name}. Nice to meet you.`,
      });
      this.appendMessage(bot.threadId, { role: "bot", kind: "options", card: onboardingCard() });
    }
    return bot;
  }

  deleteBot(id: string): boolean {
    const bot = this.bot(id);
    if (!bot) return false;
    // A bot's threads, transcripts and workspace all go with it, and none of that comes back.  The
    // roster edit is debounced, so a delete cannot be made durable first without reordering the
    // write path; what it can do is stop while the roster is known to be unwritable, so a refused
    // save never ends in a workspace that is gone for good and a bot that returns on the next boot
    // still pointing at it.
    if (this.botsWritesRefused || this.groupsWritesRefused) {
      if (this.botsWritesRefused) logRefusedSave(BOTS_FILE);
      if (this.groupsWritesRefused) logRefusedSave(GROUPS_FILE);
      return false;
    }
    this.bots = this.bots.filter((b) => b.id !== id);
    // Rooms keep their own roster.  Strip the deleted id so memberIds and
    // defaultResponder never point at a ghost.  A remaining member becomes
    // the lead; an empty roster falls back to mentions.
    for (const group of [...this.groups]) {
      if (!group.memberIds.includes(id)) continue;
      const memberIds = group.memberIds.filter((memberId) => memberId !== id);
      this.patchGroup(group.id, {
        memberIds,
        defaultResponder: normalizeGroupDefaultResponder(
          group.defaultResponder,
          memberIds,
          Boolean(group.dm),
        ),
      });
    }
    // every task's transcript goes with the bot, not just the open one
    for (const threadId of new Set([bot.threadId, ...(bot.tasks ?? []).map((t) => t.threadId)])) {
      this.deleteThreadRecord(threadId);
    }
    // the bot's workspace (files + memory) goes with it — same rule as its
    // transcripts: deleting a bot deletes what it knew
    try {
      rmSync(workspaceDir(id), { recursive: true, force: true });
    } catch (error) {
      console.error(`store: could not remove workspace for deleted bot ${id}`, error);
    }
    this.saveBots();
    this.emit({ type: "bot.deleted", botId: id });
    return true;
  }

  /** The recorded Power All Down snapshot, or null when none is recorded
   * (never powered down, or already restored).  A copy, so a caller cannot
   * mutate the store's record. */
  fleetPowerSnapshot(): FleetPowerSnapshot | null {
    return this.fleetPower ? { ...this.fleetPower, botIds: [...this.fleetPower.botIds] } : null;
  }

  /** Power All Down: record the exact set of bots that are on right now,
   * then turn them off.  The snapshot file is written FIRST and atomically —
   * if the process dies mid-operation, the worst case is a snapshot naming
   * bots that are still on (a later Power All Up restores them to on, which
   * they already are), never bots off with no record of why.  The roster
   * write is flushed synchronously for the same reason: a restart must not
   * resurrect a fleet the owner powered down.  Bots already off are not in
   * the snapshot and are not touched. */
  powerDownFleet(takenAt: string): FleetPowerDownResult {
    const poweredOn = this.bots.filter((b) => !botIsOff(b));
    const snapshot: FleetPowerSnapshot = { version: 1, takenAt, botIds: poweredOn.map((b) => b.id) };
    writeFileAtomic(FLEET_POWER_FILE, JSON.stringify(snapshot, null, 2));
    this.fleetPower = snapshot;
    for (const bot of poweredOn) bot.off = true;
    if (poweredOn.length) {
      this.saveBots();
      this.flushBotsNow();
      for (const bot of poweredOn) this.emit({ type: "bot", botId: bot.id });
    }
    return { snapshot: this.fleetPowerSnapshot()!, turnedOff: poweredOn };
  }

  /** Power All Up: turn back on exactly the bots the recorded Power All
   * Down turned off, then consume the snapshot.  Only ever turns bots ON —
   * a bot turned on by hand while the fleet was down stays on, a bot that
   * was off before the power-down stays off, and a bot deleted in between
   * is reported in skippedIds rather than resurrected.  Null when no
   * snapshot is recorded. */
  powerUpFleet(): FleetPowerUpResult | null {
    const snapshot = this.fleetPower;
    if (!snapshot) return null;
    const restored: BotRecord[] = [];
    const skippedIds: string[] = [];
    for (const id of snapshot.botIds) {
      const bot = this.bot(id);
      if (!bot) {
        skippedIds.push(id);
        continue;
      }
      if (bot.off === true) {
        bot.off = false;
        restored.push(bot);
      }
    }
    this.fleetPower = null;
    rmSync(FLEET_POWER_FILE, { force: true });
    if (restored.length) {
      this.saveBots();
      this.flushBotsNow();
      for (const bot of restored) this.emit({ type: "bot", botId: bot.id });
    }
    return { snapshot: { ...snapshot, botIds: [...snapshot.botIds] }, restored, skippedIds };
  }

  patchBot(id: string, patch: Partial<BotRecord>): BotRecord | null {
    const bot = this.bot(id);
    if (!bot) return null;
    // Only a real engine/model switch invalidates inheriting tasks' last-turn
    // selection.  Effort- or fallback-only edits (e.g. startTurn stripping an
    // unsupported effort) keep the same primary model and must not clear it.
    const modelSwitched =
      patch.modelSelection !== undefined &&
      (patch.modelSelection?.instanceId !== bot.modelSelection?.instanceId ||
        patch.modelSelection?.model !== bot.modelSelection?.model);
    if (modelSwitched) {
      if (bot.tasks) {
        for (const task of bot.tasks) {
          if (!task.modelSelection) {
            delete task.activeModelSelection;
          }
        }
      }
    }
    Object.assign(bot, patch);
    this.saveBots();
    if ("inflightThreadId" in patch) {
      // Durable crash marker (see the field's own doc comment): unlike
      // busy/activity it survives a restart, and boot recovery depends on it
      // being on disk before a turn actually dispatches — a debounced write
      // could lose it to a crash in the gap. Flush immediately rather than
      // let it coalesce with the general roster debounce.
      this.flushBotsNow();
    }
    this.emit({ type: "bot", botId: id });
    return bot;
  }

  /** The one way runtime state changes. Sets `activity` and derives `busy`
   * from it, so a reader that only knows busy sees the same truth. Neither
   * field is persisted (both reset to idle on load — see the constructor),
   * so an activity blink never touches disk. */
  setActivity(botId: string, activity: BotActivity): BotRecord | null {
    const bot = this.bot(botId);
    if (!bot) return null;
    const busy = ACTIVITY_BUSY.has(activity);
    if (bot.activity === activity && Boolean(bot.busy) === busy) return bot;
    bot.activity = activity;
    bot.busy = busy;
    // A wait belongs to the thread that opened it. Any other transition
    // drops the attribution, so a stale thread can never pin a badge to
    // the wrong room after the wait is gone.
    if (activity !== "waiting-on-you") bot.waitingThreadId = null;
    bot.activityStartedAt = Date.now();
    this.emit({ type: "bot", botId });
    return bot;
  }

  /** Mark a bot waiting on a human for the approval or question on one
   * thread. The thread is what ties the wait to its room; without it the
   * global activity fans out to every room the bot belongs to. */
  setWaiting(botId: string, threadId: string): BotRecord | null {
    const bot = this.bot(botId);
    if (!bot) return null;
    const busy = ACTIVITY_BUSY.has("waiting-on-you");
    bot.activity = "waiting-on-you";
    bot.busy = busy;
    bot.waitingThreadId = threadId;
    bot.activityStartedAt = Date.now();
    this.emit({ type: "bot", botId });
    return bot;
  }

  /** Elect one Chief of Staff in its section (or clear one section) as one persisted change.
   * The changed records are returned so the server can update every open
   * window, including the bot that just handed the role over. */
  setChiefOfStaff(id: string | null, section?: string | null): BotRecord[] | null {
    const selected = id ? this.bot(id) : null;
    if (id && !selected) return null;
    const targetSection = sectionKey(selected?.section ?? section);
    const changed: BotRecord[] = [];
    for (const bot of this.bots) {
      if (sectionKey(bot.section) !== targetSection) continue;
      const next = bot.id === id;
      if (Boolean(bot.chiefOfStaff) === next && !(next && bot.hidden)) continue;
      if (next) {
        bot.chiefOfStaff = true;
        // A section's main contact must stay reachable in the sidebar.
        bot.hidden = false;
      } else {
        bot.chiefOfStaff = false;
      }
      changed.push(bot);
    }
    if (changed.length) this.saveBots();
    for (const bot of changed) this.emit({ type: "bot", botId: bot.id });
    return changed;
  }

  /** Drop a saved resume cursor, but only while it still equals `cursor` —
   *  a newer session saved since must not be discarded. */
  /** Drop a cursor only if it is still the one saved (a stale invalidation,
   *  after a newer cursor was stored, is a no-op). */
  clearResumeCursor(botId: string, instanceId: string, cursor: unknown, threadId?: string) {
    this.dropResumeCursor(botId, instanceId, threadId, (saved) => saved === cursor);
  }

  setResumeCursor(botId: string, instanceId: string, cursor: unknown, threadId?: string, originRebuildSeq?: number) {
    // An undefined/null cursor deletes the continuation unconditionally.
    if (cursor === undefined || cursor === null) {
      this.dropResumeCursor(botId, instanceId, threadId);
      return;
    }
    const bot = this.bot(botId);
    if (!bot) return;
    // A write that names the rebuild sequence its session originated
    // under is refused once a newer rebuild has been requested: the
    // session was built under the superseded history state, and its
    // start event arriving after the invalidation (a delayed
    // session.started) must not resurrect the cursor the rebuild
    // request already dropped — a retry would resume the very session
    // the rebuild replaced.  Writes that name no origin keep the
    // unconditional behavior they have always had.
    if (originRebuildSeq !== undefined && !cursorWriteIsCurrent(bot, originRebuildSeq)) return;
    // the cursor belongs to the task that produced it, not to the bot
    const task = threadId ? this.taskByThread(botId, threadId) : this.activeTask(botId);
    if (task) task.resumeCursors[instanceId] = cursor;
    // The legacy mirror follows the task visible in chat, never a detached
    // routine task working in the background.
    if (!threadId || bot.threadId === threadId) bot.resumeCursors[instanceId] = cursor;
    this.saveBots();
    this.emit({ type: "bot", botId });
  }

  /** Shared delete for `clearResumeCursor` and `setResumeCursor(undefined)`:
   *  removes the task's cursor and, when that task is the one visible in
   *  chat, the bot's legacy mirror.  `matches` limits it to a named cursor. */
  private dropResumeCursor(botId: string, instanceId: string, threadId?: string, matches?: (saved: unknown) => boolean) {
    const bot = this.bot(botId);
    if (!bot) return;
    const task = threadId ? this.taskByThread(botId, threadId) : this.activeTask(botId);
    const ok = (saved: unknown) => saved !== undefined && (!matches || matches(saved));
    let changed = false;
    if (task && ok(task.resumeCursors[instanceId])) {
      delete task.resumeCursors[instanceId];
      changed = true;
    }
    if ((!threadId || bot.threadId === threadId) && ok(bot.resumeCursors[instanceId])) {
      delete bot.resumeCursors[instanceId];
      changed = true;
    }
    if (!changed) return;
    this.saveBots();
    // Cursor invalidation must survive a restart in the roster debounce
    // window — the next turn would otherwise resume the rejected thread.
    this.flushBotsNow();
    this.emit({ type: "bot", botId });
  }

  /** Record that a compaction took effect on `threadId` (or a summary on
   *  it was reverted): the thread's engine sessions must rebuild before
   *  they may resume, and every cursor the thread's task already holds is
   *  invalidated — all instances, the task's own map and, when the thread
   *  is the one visible in chat, the bot's legacy mirror.  Invalidating
   *  here, at request time rather than when the rebuild is spent, is what
   *  closes the stale-resume window: a rebuild whose session never
   *  reports a replacement cursor leaves nothing behind to resume, on
   *  the rebuilding engine or on any sibling.  Cursors saved after this
   *  call belong to sessions built under the new state and are never
   *  touched by it.  Returns the rebuild revision the request issued. */
  requestContextRebuild(botId: string, threadId: string): number | undefined {
    const bot = this.bot(botId);
    if (!bot) return undefined;
    const revision = issueContextRebuildEntry(bot, threadId);
    const task = this.taskByThread(botId, threadId);
    if (task) task.resumeCursors = {};
    if (bot.threadId === threadId) bot.resumeCursors = {};
    this.saveBots();
    // The invalidation must survive a restart in the roster debounce
    // window — the next turn would otherwise resume the rejected history.
    this.flushBotsNow();
    this.emit({ type: "bot", botId });
    return revision;
  }

  /** Spend the rebuild revision a dispatch captured for `threadId`.
   *  Only the matching revision spends: a compact or a clear that landed
   *  after the dispatch began issued a newer revision, and that rebuild
   *  is still owed.  No cursors are touched here — the rebuilt session's
   *  own cursor, saved when it started, is the one the next turn must
   *  resume, and clearing maps at spend time was what let a retry fall
   *  back to whatever the task still held. */
  consumeContextRebuild(botId: string, threadId: string, revision: number): boolean {
    const bot = this.bot(botId);
    if (!bot) return false;
    if (!spendContextRebuildEntry(bot, threadId, revision)) return false;
    this.saveBots();
    this.emit({ type: "bot", botId });
    return true;
  }

  /** Record which instance just took a turn on this task. Called at
   * dispatch, not at cursor time — transcript-replay engines never
   * produce a cursor, and they still count as having run last. */
  markTaskDispatched(botId: string, threadId: string, instanceId: string) {
    const task = this.taskByThread(botId, threadId);
    if (!task || task.lastInstanceId === instanceId) return;
    task.lastInstanceId = instanceId;
    this.saveBots();
  }

  /** Bank one settled turn onto its task. Called once per turn.completed;
   * the running per-driver token indicator is deliberately not used here
   * because its meaning differs by driver.  When the caller passes the
   * instanceId that ACTUALLY ran the turn (post-fallback), the turn is
   * also banked into the task's per-instance breakdown, so cost
   * attribution follows the engine that ran, not the configured one. */
  addTaskUsage(
    botId: string,
    threadId: string,
    turn: {
      input?: number;
      output?: number;
      cachedInput?: number;
      /** The window the engine reported on this turn, when it reported one. */
      contextWindow?: number;
      costUsd: number | null;
      billingMode?: TurnBillingMode;
      /** This turn's timing, banked in the same write so the task reaches
       *  every window once, not twice. */
      stats?: TurnStatsSample;
    },
    instanceId?: string,
    meta?: { engineId?: string; model?: string },
  ): TaskUsage | null {
    const task = this.taskByThread(botId, threadId);
    if (!task) return null;
    const previousLastInput = task.usage?.lastInput;
    const previousContextWindow = task.usage?.contextWindow;
    task.usage = mergeTaskUsage(task.usage, turn);
    // Context fullness is the LAST turn's input, not a running sum.  A turn
    // that reports no input says nothing about it, so the earlier figure stands.
    if (turn.input !== undefined && Number.isFinite(turn.input) && turn.input >= 0) task.usage.lastInput = Math.trunc(turn.input);
    else if (previousLastInput !== undefined) task.usage.lastInput = previousLastInput;
    if (turn.contextWindow !== undefined && Number.isFinite(turn.contextWindow) && turn.contextWindow > 0) {
      task.usage.contextWindow = Math.trunc(turn.contextWindow);
    } else if (previousContextWindow !== undefined) task.usage.contextWindow = previousContextWindow;
    if (turn.stats) task.stats = mergeTaskStats(task.stats, turn.stats);
    if (instanceId) {
      const byInstance = (task.usageByInstance ??= {});
      const key = forkKey(byInstance, instanceId, meta);
      byInstance[key] = mergeInstanceUsage(byInstance[key], turn, meta);
    }
    this.saveBots();
    this.emit({ type: "bot", botId });
    return task.usage;
  }

  /** Bank one settled SHARED-ROOM turn onto the speaking bot, keyed by the
   * instance that ran it.  Room threads are not bot tasks, so they cannot
   * go through addTaskUsage — without this the room's spend reached
   * telemetry only and the Usage tab never saw it.  `lastAt` lets period
   * windows (the 30-day projection) decide whether the bucket counts. */
  addRoomUsage(
    botId: string,
    instanceId: string,
    turn: { input?: number; output?: number; cachedInput?: number; costUsd: number | null; billingMode?: TurnBillingMode },
    meta?: { engineId?: string; model?: string },
  ): void {
    const bot = this.bot(botId);
    if (!bot) return;
    const byInstance = (bot.roomUsageByInstance ??= {});
    const key = forkKey(byInstance, instanceId, meta);
    byInstance[key] = { ...mergeInstanceUsage(byInstance[key], turn, meta), lastAt: Date.now() };
    this.saveBots();
    this.emit({ type: "bot", botId });
  }

  /** The folder a task's turn runs in. Pins on first call from the bot's
   * current folder — unless the task already has a session (a thread from
   * before folders existed), which pins to the default so the folder can't
   * move under it. Returns the pinned value: a path, or null for default. */
  pinTaskCwd(botId: string, threadId: string, fallbackCwd?: string, opts: { none?: boolean } = {}): string | null {
    const bot = this.bot(botId);
    const task = bot ? this.taskByThread(botId, threadId) : undefined;
    if (!bot || !task) return null;
    if (task.workspaceContext) {
      if (opts.none) throw new Error("a local App task cannot discard its working folder");
      if (task.cwd !== task.workspaceContext.cwd) throw new Error("inconsistent App task working folder");
      return task.workspaceContext.cwd;
    }
    if (opts.none) {
      if (task.cwd !== null) {
        task.cwd = null;
        this.saveBots();
        this.emit({ type: "bot", botId });
      }
      return null;
    }
    if (task.cwd === undefined) {
      task.cwd = Object.keys(task.resumeCursors).length === 0 ? (bot.cwd ?? fallbackCwd ?? null) : null;
      this.saveBots();
      this.emit({ type: "bot", botId });
    }
    // A pin can outlive the folder it names. The app's data root moved once
    // (the deployment under `apps/runtime/`), and every task pinned before
    // the move kept the old path. The folder is gone, so every turn in that
    // task spawned into a directory that does not exist — and Node reports
    // that as ENOENT, the same code a missing CLI reports. The turn then
    // said the CLI was not installed when it was installed and working, and
    // the operator was sent to install software instead of to the folder
    // that moved. So a pin whose folder is gone is re-pinned to the live
    // workspace, and the task runs again.
    //
    // Only an AUTHORITATIVELY identified BotFleet workspace of THIS bot is
    // re-pinned (see `isManagedBotWorkspace`): the bot id in the path says
    // which bot it belonged to, and the target is that bot's live workspace
    // on this host. A folder the operator chose - a project, a group folder,
    // a hand-picked working directory - is never re-pointed, and a folder
    // belonging to another bot is never re-pointed either, so a task can
    // never end up running in another bot's workspace.
    //
    // An App task's own project folder is never moved: that folder is the
    // user's, and a missing one there is said out loud rather than papered
    // over (the spawn layer names the folder it could not enter).
    // A task with a saved provider session keeps its pin. Moving the working
    // folder under a live session would either break the resume or silently
    // rebind the session to a different provider identity, and neither is
    // this seat's call. So the pin stays and the run is told which folder is
    // missing; recovering those chats needs the controlled design on BF-2912
    // (keep the provider identity, or classify the inability out loud).
    const hasSavedSession = Object.keys(task.resumeCursors ?? {}).length > 0;
    const pinnedCwd = task.cwd;
    // The move happens only when it is PROVEN safe: the pinned folder is
    // really gone (not a dangling link), it was this bot's workspace under
    // a root this host used, and the destination really is this bot's live
    // workspace - compared on canonical paths, so no link can redirect the
    // work into a credential folder. See `safeRepairTarget`.
    const repairTarget =
      pinnedCwd && fallbackCwd && !hasSavedSession ? safeRepairTarget(pinnedCwd, fallbackCwd, bot.id) : null;
    if (repairTarget) {
      console.warn(
        `[store] task ${task.threadId} of bot ${bot.id} was pinned to ${pinnedCwd}, which no longer exists; re-pinning it to its own live workspace ${repairTarget}.`,
      );
      task.cwd = repairTarget;
      this.saveBots();
      this.emit({ type: "bot", botId });
    }
    return task.cwd;
  }

  /** The folder a room's member turns run in. Pins on the first turn that
   * dispatches, from the room's `cwd` at that moment. Pinned, not read
   * live, for the same reason tasks pin (see pinTaskCwd): engines key
   * their sessions and files to the folder a thread starts in, and a room
   * lives on ONE thread forever — so changing the room's folder applies to
   * future rooms, never under a room that already started working
   * somewhere. Returns the pinned value: a path, or null = each member's
   * own default. */
  pinGroupCwd(groupId: string, threadId?: string): string | null {
    const group = this.group(groupId);
    if (!group) return null;
    const task = threadId ? this.groupTaskByThread(groupId, threadId) : this.activeGroupTask(groupId);
    // Direct-message channels retain the original single-thread contract.
    if (!task) {
      if (!group.dm) return null;
      if (group.pinnedCwd === undefined) {
        group.pinnedCwd = group.cwd ?? null;
        this.saveGroups();
        this.emit({ type: "group", groupId: group.id });
      }
      return group.pinnedCwd;
    }
    if (task.workspaceContext) {
      if (task.pinnedCwd !== task.workspaceContext.cwd) throw new Error("inconsistent App task working folder");
      return task.workspaceContext.cwd;
    }
    if (task.pinnedCwd === undefined) {
      task.pinnedCwd = group.cwd ?? null;
      if (group.threadId === task.threadId) group.pinnedCwd = task.pinnedCwd;
      this.saveGroups();
      this.emit({ type: "group", groupId: group.id });
    }
    return task.pinnedCwd;
  }

  // ── tasks ─────────────────────────────────────────────────────────────
  /** The first thing the human asked in a thread — a task's natural name. */
  private firstUserLine(threadId: string): string | null {
    const text = mdb.firstUserText(threadId, messagesFile(threadId));
    return text ? titleFromMessage(text) : null;
  }

  tasks(botId: string): TaskRecord[] {
    return this.bot(botId)?.tasks ?? [];
  }

  activeTask(botId: string): TaskRecord | undefined {
    const bot = this.bot(botId);
    return bot?.tasks?.find((t) => t.threadId === bot.threadId);
  }

  taskByThread(botId: string, threadId: string): TaskRecord | undefined {
    return this.bot(botId)?.tasks?.find((t) => t.threadId === threadId);
  }

  /** True if the thread is one of the bot's own tasks, or belongs to a group the bot is a member of. */
  threadBelongsToBot(botId: string, threadId: string): boolean {
    if (this.taskByThread(botId, threadId)) return true;
    const group = this.groupByThread(threadId);
    return group ? group.memberIds.includes(botId) : false;
  }

  taskByAutomationKey(botId: string, automationKey: string): TaskRecord | undefined {
    if (!automationKey) return undefined;
    return this.bot(botId)?.tasks?.find(
      (t) => t.automationKey === automationKey || t.automationKeyAliases?.includes(automationKey),
    );
  }

  stampAutomationKey(botId: string, threadId: string, automationKey: string): TaskRecord | null {
    const task = this.taskByThread(botId, threadId);
    if (!task || !automationKey) return null;
    if (task.automationKey === automationKey) return task;
    // Simple mode shares one conversation across sources.  The first key
    // wins so a later routine cannot steal the lookup for an earlier one.
    if (task.automationKey) return task;
    task.automationKey = automationKey;
    this.saveBots();
    this.emit({ type: "bot", botId });
    return task;
  }


  /** Durable message count for a thread without forcing a full transcript
   * load when the thread is not already cached. */
  messageCountFor(threadId: string): number {
    const cached = this.threads.get(threadId);
    if (cached) return cached.messages.length;
    return mdb.countMessages(threadId);
  }

  /** Drop `automationKey` (and matching aliases) from every task on this
   * bot so a rollover can stamp the key onto a fresh task without
   * `taskByAutomationKey` still resolving the bloated predecessor. */
  clearAutomationKey(botId: string, automationKey: string): void {
    if (!automationKey) return;
    const bot = this.bot(botId);
    if (!bot?.tasks) return;
    let changed = false;
    for (const task of bot.tasks) {
      if (task.automationKey === automationKey) {
        delete task.automationKey;
        changed = true;
      }
      if (task.automationKeyAliases?.includes(automationKey)) {
        const next = task.automationKeyAliases.filter((key) => key !== automationKey);
        task.automationKeyAliases = next.length > 0 ? next : undefined;
        changed = true;
      }
    }
    if (!changed) return;
    this.saveBots();
    this.emit({ type: "bot", botId });
  }

  /** Mint a fresh task that takes `automationKey` from any prior owner on
   * this bot.  The old task keeps its transcript; the new one starts with
   * a thin system pointer.  Used when a forever automation thread has
   * grown past the rollover threshold (see `server/automation-rollover.ts`).
   * Does not delete history. */
  rolloverAutomationTask(
    botId: string,
    automationKey: string,
    opts?: { title?: string; activate?: boolean; previousThreadId?: string },
  ): TaskRecord | null {
    const bot = this.bot(botId);
    if (!bot || !automationKey) return null;
    const previous =
      (opts?.previousThreadId ? this.taskByThread(botId, opts.previousThreadId) : undefined) ??
      this.taskByAutomationKey(botId, automationKey);
    const previousThreadId = previous?.threadId ?? opts?.previousThreadId;
    const turns = previous?.usage?.turns ?? 0;
    const messages = previousThreadId ? this.messageCountFor(previousThreadId) : 0;
    const title = opts?.title?.trim() || previous?.title || "Automation";
    // BF-2556: the replacement takes the live title, so a predecessor that
    // still carries it would leave the task list holding two threads with
    // the exact same name.  Retire the old one under a dated archived name,
    // disambiguated when a same-day predecessor already took that name.
    // createTask below persists the rename with the new task.
    if (previous && previous.title === title) {
      const baseArchivedTitle = `${title} (archived ${new Date().toISOString().slice(0, 10)})`;
      const takenTitles = new Set((bot.tasks ?? []).filter((task) => task !== previous).map((task) => task.title));
      let archivedTitle = baseArchivedTitle;
      for (let n = 2; takenTitles.has(archivedTitle); n += 1) {
        archivedTitle = `${baseArchivedTitle} (${n})`;
      }
      previous.title = archivedTitle;
    }
    this.clearAutomationKey(botId, automationKey);
    const activate = opts?.activate ?? true;
    // createTask reunites on a matching key — we already cleared it.
    const neu = this.createTask(botId, title, activate, automationKey, previous?.workspaceContext);
    if (!neu) return null;
    if (previousThreadId) {
      this.appendMessage(neu.threadId, {
        role: "system",
        kind: "text",
        text: automationRolloverSeedText({
          previousThreadId,
          previousTitle: previous?.title,
          turns,
          messages,
        }),
      });
    }
    return neu;
  }

  /** A fresh context on the same bot: new thread, new session, same
   * persona/tools/computer. Becomes the active task.  A matching
   * `automationKey` returns the existing task instead of minting another. */
  createTask(
    botId: string,
    title?: string,
    activate = true,
    automationKey?: string,
    workspaceContext?: TaskWorkspaceContext,
  ): TaskRecord | null {
    const bot = this.bot(botId);
    if (!bot) return null;
    if (automationKey) {
      const existing = this.taskByAutomationKey(botId, automationKey);
      if (existing) {
        if (activate && bot.threadId !== existing.threadId) this.switchTask(botId, existing.threadId);
        return existing;
      }
    }
    const task: TaskRecord = {
      threadId: newId(),
      title: title?.trim() || UNTITLED_TASK,
      createdAt: Date.now(),
      resumeCursors: {},
      ...(automationKey ? { automationKey } : {}),
    };
    if (workspaceContext) {
      task.cwd = workspaceContext.cwd;
      task.workspaceContext = structuredClone(workspaceContext);
    } else if (bot.cwd !== undefined) task.cwd = bot.cwd;
    bot.tasks = [task, ...(bot.tasks ?? [])];
    if (activate) {
      bot.threadId = task.threadId;
      bot.resumeCursors = {}; // legacy mirror follows the active task
    }
    this.saveBots();
    this.emit({ type: "bot", botId });
    return task;
  }

  switchTask(botId: string, threadId: string): BotRecord | null {
    const bot = this.bot(botId);
    const task = bot?.tasks?.find((t) => t.threadId === threadId);
    if (!bot || !task) return null;
    bot.threadId = task.threadId;
    bot.resumeCursors = { ...task.resumeCursors };
    this.saveBots();
    this.emit({ type: "bot", botId });
    return bot;
  }

  renameTask(botId: string, threadId: string, title: string): TaskRecord | null {
    return this.patchTask(botId, threadId, { title });
  }

  /** Rename, set a per-thread model, put the thread to sleep, or put it
   * away.
   *
   * `modelSelection: null` clears the override so the bot's engine is used
   * again; `snoozedUntil: null` wakes the thread now.  An omitted field
   * always means "leave it alone", which is why waking travels as an
   * explicit null rather than as an absent key.
   *
   * `archived: true` puts the thread away and `archived: false` brings it
   * back.  An omitted `archived` leaves the thread exactly where it was,
   * and archiving never stops the thread — it only hides it. */
  patchTask(
    botId: string,
    threadId: string,
    patch: {
      title?: string;
      modelSelection?: ModelSelection | null;
      activeModelSelection?: ModelSelection | null;
      snoozedUntil?: number | null;
      archived?: boolean;
    },
  ): TaskRecord | null {
    const task = this.bot(botId)?.tasks?.find((t) => t.threadId === threadId);
    if (!task) return null;
    if (patch.title !== undefined) {
      task.title = patch.title.trim().slice(0, 80) || UNTITLED_TASK;
    }
    if (patch.modelSelection !== undefined) {
      if (patch.modelSelection === null) delete task.modelSelection;
      else task.modelSelection = patch.modelSelection;
    }
    if (patch.activeModelSelection !== undefined) {
      if (patch.activeModelSelection === null) delete task.activeModelSelection;
      else task.activeModelSelection = patch.activeModelSelection;
    }
    if (patch.snoozedUntil !== undefined) {
      if (patch.snoozedUntil === null) delete task.snoozedUntil;
      else task.snoozedUntil = patch.snoozedUntil;
      if (task.snoozedUntil === SNOOZE_UNTIL_ACTIVITY) this.threadsAwaitingActivity.add(threadId);
      else this.threadsAwaitingActivity.delete(threadId);
    }
    if (patch.archived !== undefined) {
      // Archiving is a decision, not a runtime flag: the stamp is what the
      // thread carries until a person takes it back.  Nothing here stops the
      // thread — it only hides it from the active list.
      const archivedAt = applyArchive(task, patch.archived);
      if (archivedAt === undefined) delete task.archivedAt;
      else task.archivedAt = archivedAt;
    }
    this.saveBots();
    this.emit({ type: "bot", botId });
    return task;
  }

  /** Move saved model selections forward (shared/model-lineage.ts).
   *
   * Rewrites each bot's primary and fallbacks, its activeModelSelection, and
   * every task's modelSelection and activeModelSelection: retired ids onto
   * the newest member of their successor class, "Latest <Class>" entries
   * onto the newest member the instance offers, and pinned older members
   * forward when the price band allows.  Saved SELECTIONS move, and the
   * per-model usage stats fold too: a row banked under a retired id
   * (retired-model-ids.ts) merges onto its live successor in the same
   * pass, so a model the product retired never presents as in use —
   * MiniMax-M3's banked lifetime row kept reading as current use months
   * after the last M3 turn ran (owner ruling, 2026-11-21).  Message
   * rows keep the slug that actually ran, and a superseded-but-not-
   * retired id keeps its stats row: only the retired map folds.  A row
   * an instance's own custom catalog still offers under the retired
   * spelling is the operator's own model and keeps its row, exactly as
   * its selection does.
   *
   * `ownerDirective` also applies the one-time owner-directed flags (every
   * Sonnet and every Luna becomes Latest), gated on a marker file so a
   * later explicit pin is never re-floated.  An entry whose engine is not
   * loaded (no context, or a shadow with no catalog) cannot be told from a
   * custom id, so it is left as it is and listed in the marker as pending;
   * later boot passes apply the directive to those entries alone, once
   * their engine is back.  Idempotent: a second pass with the same catalogs
   * changes nothing.  Each bot whose chain moved gets one notice in its
   * active thread, and every move is logged. */
  reconcileModelLineage(opts: {
    contextFor: (instanceId: string) => LineageContext | undefined;
    nameFor: (instanceId: string, model: string) => string;
    botIds?: readonly string[];
    ownerDirective?: boolean;
    defaultPrimaryDirective?: boolean;
    /** Leave working bots alone; their next turn reconciles them. */
    skipBusy?: boolean;
  }): Array<{ botId: string; notice: string | null }> {
    const driverKindFor = (instanceId: string) => opts.contextFor(instanceId)?.driverKind;
    const markerFile = join(DATA_DIR, MODEL_LINEAGE_MARKER);
    const directiveId = OWNER_DIRECTED_LATEST.id;
    const defaultPrimaryId = OWNER_DIRECTED_DEFAULT_PRIMARY.id;
    let applied: string[] = [];
    let pendingById: Record<string, string[]> = {};
    // Only the boot pass asks for the one-time move, so the per-dispatch and
    // per-refresh passes never touch the marker file.  A roster that failed
    // to parse is not a roster to migrate.
    const wantDirective = Boolean(opts.ownerDirective) && !this.botsLoadFailed;
    const wantDefaultPrimary = Boolean(opts.defaultPrimaryDirective) && !this.botsLoadFailed;
    if (wantDirective || wantDefaultPrimary) {
      try {
        const parsed = JSON.parse(readFileSync(markerFile, "utf8")) as { applied?: unknown; pending?: unknown };
        if (Array.isArray(parsed.applied)) applied = parsed.applied.filter((id): id is string => typeof id === "string");
        if (parsed.pending && typeof parsed.pending === "object" && !Array.isArray(parsed.pending)) {
          for (const [id, keys] of Object.entries(parsed.pending)) {
            if (Array.isArray(keys)) pendingById[id] = keys.filter((key): key is string => typeof key === "string");
          }
        }
      } catch (error) {
        // ENOENT is the first boot before any marker exists; anything else
        // reads as "directive never applied" and would re-run the migration.
        // SAFETY: a failed `readFileSync` throws an errno exception carrying `code`.
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
          console.error("model-lineage: could not read the migration marker; treating the directive as unapplied", error);
        }
        applied = [];
        pendingById = {};
      }
    }
    // The first pass applies the directive to every entry; later passes only
    // to the entries an earlier pass had to leave for later.
    const firstDirectivePass = wantDirective && !applied.includes(directiveId);
    const pendingBefore = new Set(wantDirective && !firstDirectivePass ? pendingById[directiveId] ?? [] : []);
    const runDirective = firstDirectivePass || pendingBefore.size > 0;
    const museCtx = wantDefaultPrimary ? opts.contextFor(OWNER_DIRECTED_DEFAULT_PRIMARY.instanceId) : undefined;
    const runDefaultPrimary =
      wantDefaultPrimary &&
      !applied.includes(defaultPrimaryId) &&
      Boolean(museCtx && !museCtx.catalogPending);
    let defaultPrimaryApplied = false;
    const pendingAfter = new Set<string>();
    // Keyed by where the entry sits, never by its model: a regular pass can
    // move a pinned id forward (superseded, retired) before the next boot
    // gets to apply the directive, and the entry must still be found.
    const pendingKey = (botId: string, scope: string, slot: string, entry: ModelSelection) =>
      JSON.stringify([botId, scope, slot, entry.instanceId]);
    const visited = new Set<string>();
    const wanted = opts.botIds ? new Set(opts.botIds) : null;
    const results: Array<{ botId: string; notice: string | null }> = [];
    let dirty = false;
    const log = (bot: BotRecord, where: string, changes: readonly LineageChange[]) => {
      for (const change of changes) {
        const target = change.to ? `${change.to}${change.latest ? ` [latest ${change.latest}]` : ""}` : "(dropped)";
        console.log(
          `model-lineage: ${bot.name} (${bot.id}) ${where} ${change.slot} ${change.from} -> ${target} (${change.reason})`,
        );
      }
    };
    // A native Codex session resumes by thread id alone and takes its model
    // only at thread/start, so a rewritten model must not resume the old one.
    const dropStaleCursors = (
      cursors: Record<string, unknown> | undefined,
      changes: readonly LineageChange[],
      primaryInstanceId: string,
    ) => {
      if (!cursors) return;
      for (const change of changes) {
        if (change.from === change.to || !resumeKeepsStartedModel(driverKindFor(change.instanceId))) continue;
        // A cursor is kept per engine instance.  A fallback on the primary's
        // own instance shares the primary's cursor, which resumes the thread
        // the primary started whatever the fallback asks for, so only the
        // primary's move makes it stale.
        if (change.slot !== "primary" && change.instanceId === primaryInstanceId) continue;
        delete cursors[change.instanceId];
      }
    };
    /** `directive` names the saved selection (bot and scope) when the
     *  owner-directed flags may apply to it. */
    const skipRetired = customModelSkip(opts.contextFor, { skipUnloaded: true });
    const pass = (selection: ModelSelection, directive?: { botId: string; scope: string }) => {
      const retiredRewritten = rewriteModelSelection(selection, skipRetired).selection;
      let flagged: { selection: ModelSelection; flagged: LineageChange[] } = { selection: retiredRewritten, flagged: [] };
      if (directive && runDirective) {
        flagged = applyOwnerDirective(retiredRewritten, driverKindFor, opts.contextFor, (entry, slot) => {
          const key = pendingKey(directive.botId, directive.scope, slot, entry as ModelSelection);
          if (!firstDirectivePass && !pendingBefore.has(key)) return false;
          const context = opts.contextFor(entry.instanceId);
          if (context && !context.catalogPending) return true;
          // A shadow still names its driver: an id outside every directed
          // class would not be flagged whatever the catalog says.
          if (context) {
            const hit = classifyModel(context.driverKind, entry.model);
            if (!hit || !OWNER_DIRECTED_LATEST.classKeys.includes(hit.classKey)) return true;
          }
          pendingAfter.add(key);
          return false;
        });
      }
      const reconciled = reconcileChain(flagged.selection, opts.contextFor);
      return { selection: reconciled.selection, flagged: flagged.flagged, changes: reconciled.changes };
    };
    for (const bot of this.bots) {
      if (wanted && !wanted.has(bot.id)) continue;
      if (opts.skipBusy && bot.busy) continue;
      visited.add(bot.id);
      const before = JSON.stringify([bot.modelSelection, bot.activeModelSelection, bot.tasks, bot.roomUsageByInstance]);
      const notices: string[] = [];
      // Per-model usage stats fold retired ids onto their live successor
      // in the same pass (see the doc comment above): rows banked before
      // a retirement merge forward instead of presenting the retired
      // model as in use.  The fold honors the selection path's guard: a
      // row an instance's own custom catalog still offers under the
      // retired spelling is the operator's own model and keeps its row,
      // exactly as its selection does.
      for (const task of bot.tasks ?? []) {
        for (const [bucketKey, bucket] of Object.entries(task.usageByInstance ?? {})) {
          // A forked bucket key is `instanceId~engineId`; the lineage
          // context is keyed by the instance id alone.
          const instanceId = bucketKey.split("~")[0]!;
          foldRetiredModelUsage(bucket.byModel, (model) => skipRetired({ instanceId, model }));
        }
      }
      for (const [bucketKey, bucket] of Object.entries(bot.roomUsageByInstance ?? {})) {
        const instanceId = bucketKey.split("~")[0]!;
        foldRetiredModelUsage(bucket.byModel, (model) => skipRetired({ instanceId, model }));
      }
      if (bot.modelSelection?.instanceId) {
        const saved = bot.modelSelection;
        const next = pass(saved, { botId: bot.id, scope: "bot" });
        log(bot, "bot", [...next.flagged, ...next.changes]);
        const notice = lineageNotice(saved, next.selection, next.changes, driverKindFor, opts.nameFor);
        if (notice) notices.push(notice);
        bot.modelSelection = next.selection;
        dropStaleCursors(bot.resumeCursors, next.changes, saved.instanceId);
        // Tasks without a selection of their own run on the bot's.
        for (const task of bot.tasks ?? []) {
          if (!task.modelSelection?.instanceId) dropStaleCursors(task.resumeCursors, next.changes, saved.instanceId);
        }
      }
      if (runDefaultPrimary && museCtx) {
        const targetInstance = OWNER_DIRECTED_DEFAULT_PRIMARY.instanceId;
        const targetModel = OWNER_DIRECTED_DEFAULT_PRIMARY.model;
        const prevPrimary = bot.modelSelection;
        const prevEffort = prevPrimary?.effort;
        const allowedEfforts = museCtx.effortLevels?.(targetModel);
        const keepEffort = prevEffort && (!allowedEfforts || allowedEfforts.includes(prevEffort)) ? prevEffort : undefined;
        const fallbacks = (prevPrimary?.fallbacks ?? []).filter(
          (fb) => !(fb.instanceId === targetInstance && fb.model === targetModel),
        );
        const updatedPrimary: ModelSelection = {
          instanceId: targetInstance,
          model: targetModel,
        };
        if (keepEffort) updatedPrimary.effort = keepEffort;
        if (fallbacks.length) updatedPrimary.fallbacks = fallbacks;
        if (
          prevPrimary?.instanceId !== updatedPrimary.instanceId ||
          prevPrimary?.model !== updatedPrimary.model ||
          prevPrimary?.latest !== undefined ||
          prevPrimary?.effort !== updatedPrimary.effort ||
          JSON.stringify(prevPrimary?.fallbacks ?? []) !== JSON.stringify(updatedPrimary.fallbacks ?? [])
        ) {
          console.log(
            `model-lineage: ${bot.name} (${bot.id}) bot primary ${prevPrimary?.instanceId}/${prevPrimary?.model} -> ${targetInstance}/${targetModel} (owner default primary)`,
          );
          if (prevPrimary?.instanceId && prevPrimary.instanceId !== targetInstance && resumeKeepsStartedModel(driverKindFor(prevPrimary.instanceId))) {
            delete bot.resumeCursors?.[prevPrimary.instanceId];
            for (const task of bot.tasks ?? []) {
              if (!task.modelSelection?.instanceId) delete task.resumeCursors?.[prevPrimary.instanceId];
            }
          }
          bot.modelSelection = updatedPrimary;
          if (!bot.busy) bot.activeModelSelection = updatedPrimary;
          notices.push(
            `Model update: primary → ${opts.nameFor(targetInstance, targetModel)}`,
          );
        }
        defaultPrimaryApplied = true;
      }
      if (bot.activeModelSelection?.instanceId) {
        bot.activeModelSelection = pass(bot.activeModelSelection).selection;
      }
      for (const task of bot.tasks ?? []) {
        if (task.modelSelection?.instanceId) {
          const saved = task.modelSelection;
          const next = pass(saved, { botId: bot.id, scope: `task ${task.threadId}` });
          log(bot, `task ${task.threadId}`, [...next.flagged, ...next.changes]);
          const notice = lineageNotice(saved, next.selection, next.changes, driverKindFor, opts.nameFor);
          if (notice) notices.push(`${notice} (task “${task.title}”)`);
          task.modelSelection = next.selection;
          dropStaleCursors(task.resumeCursors, next.changes, saved.instanceId);
          if (task.threadId === bot.threadId) dropStaleCursors(bot.resumeCursors, next.changes, saved.instanceId);
        }
        if (task.activeModelSelection?.instanceId) {
          task.activeModelSelection = pass(task.activeModelSelection).selection;
        }
      }
      if (JSON.stringify([bot.modelSelection, bot.activeModelSelection, bot.tasks, bot.roomUsageByInstance]) === before) continue;
      dirty = true;
      const notice = notices.length ? notices.join(" · ") : null;
      if (notice) {
        this.appendMessage(bot.threadId, {
          role: "bot",
          kind: "activity",
          // A notice, not a step: `ok` settles it so the row never spins.
          tool: { name: notice, ok: true, kind: "notice" },
        });
      }
      this.emit({ type: "bot", botId: bot.id });
      results.push({ botId: bot.id, notice });
    }
    if (dirty) {
      this.saveBots();
      this.flushBotsNow();
    }
    if (runDirective || defaultPrimaryApplied) {
      // A bot this pass skipped keeps whatever it still had pending; a bot
      // that no longer exists has nothing left to migrate.
      for (const key of pendingBefore) {
        let botId: unknown;
        try {
          [botId] = JSON.parse(key) as unknown[];
        } catch (error) {
          console.error("model-lineage: dropping a malformed pending migration key", error);
          continue;
        }
        if (typeof botId === "string" && !visited.has(botId) && this.bots.some((bot) => bot.id === botId)) {
          pendingAfter.add(key);
        }
      }
      const pendingChanged =
        pendingAfter.size !== pendingBefore.size || [...pendingAfter].some((key) => !pendingBefore.has(key));
      const recordDefaultPrimary = defaultPrimaryApplied && !applied.includes(defaultPrimaryId);
      if (firstDirectivePass || pendingChanged || recordDefaultPrimary) {
        const pending = { ...pendingById };
        if (pendingAfter.size) pending[directiveId] = [...pendingAfter];
        else delete pending[directiveId];
        const nextApplied = [...applied];
        if (firstDirectivePass && !nextApplied.includes(directiveId)) nextApplied.push(directiveId);
        if (recordDefaultPrimary && !nextApplied.includes(defaultPrimaryId)) nextApplied.push(defaultPrimaryId);
        const marker = {
          applied: nextApplied,
          ...(Object.keys(pending).length ? { pending } : {}),
        };
        try {
          writeFileAtomic(markerFile, `${JSON.stringify(marker, null, 2)}\n`);
        } catch (error) {
          console.error("model-lineage: could not record the owner-directed migration", error);
        }
      }
    }
    return results;
  }

  /** End an until-activity snooze because the thread just did something.
   *
   * Self-healing: a thread that has since been deleted or merged away leaves
   * the index, so a stale id costs one lookup once and never again. */
  private wakeThreadOnActivity(threadId: string): void {
    this.threadsAwaitingActivity.delete(threadId);
    const bot = this.bots.find((b) => b.tasks?.some((t) => t.threadId === threadId));
    const task = bot?.tasks?.find((t) => t.threadId === threadId);
    if (!bot || !task || task.snoozedUntil !== SNOOZE_UNTIL_ACTIVITY) return;
    delete task.snoozedUntil;
    this.saveBots();
    this.emit({ type: "bot", botId: bot.id });
  }

  /** Drop every snooze whose deadline has passed, so a woken thread returns
   * to plain update order without waiting for someone to touch its bot.
   *
   * Clients heal expired deadlines on read as well — the harness clock is
   * the authority and a device's may be skewed — but a desktop or phone left
   * open needs the change to ARRIVE, which is what the emit here is for.
   * Returns the bots that changed so a caller can log or assert on it. */
  wakeExpiredThreadSnoozes(now = Date.now()): string[] {
    const woken: string[] = [];
    for (const bot of this.bots) {
      let changed = false;
      for (const task of bot.tasks ?? []) {
        if (!isSnoozeExpired(task.snoozedUntil, now)) continue;
        delete task.snoozedUntil;
        changed = true;
      }
      if (changed) woken.push(bot.id);
    }
    if (!woken.length) return woken;
    this.saveBots();
    for (const botId of woken) this.emit({ type: "bot", botId });
    return woken;
  }

  /** Name a task after its first message, once. */
  titleTaskFromFirstMessage(botId: string, text: string, threadId?: string) {
    const task = threadId ? this.taskByThread(botId, threadId) : this.activeTask(botId);
    if (!task || task.title !== UNTITLED_TASK) return;
    task.title = titleFromMessage(text);
    this.saveBots();
    this.emit({ type: "bot", botId });
  }

  /** Delete a task and its transcript while keeping at least one task.
   * Merges keep their established fallback order. */
  deleteTask(
    botId: string,
    threadId: string,
    fallback: TaskFallback = "recently-written",
  ): BotRecord | null {
    const bot = this.bot(botId);
    if (!bot || !bot.tasks || bot.tasks.length < 2) return null;
    if (!bot.tasks.some((t) => t.threadId === threadId)) return null;

    const remaining = bot.tasks.filter((t) => t.threadId !== threadId);
    if (!remaining.length) return null;
    const next = bot.threadId === threadId ? replacementTask(remaining, fallback) : undefined;
    bot.tasks = remaining;
    this.deleteThreadRecord(threadId);
    if (next) {
      bot.threadId = next.threadId;
      bot.resumeCursors = { ...next.resumeCursors };
    }
    this.saveBots();
    this.emit({ type: "bot", botId });
    return bot;
  }

  /** First-run seed: one bot so the app never opens empty — it gets a
   * random friendly name like every other bot. */
  seedIfEmpty() {
    if (this.bots.length || !this.firstRun) return;
    const bot = this.createBot({
      name: "Director",
      title: "Chief of Staff",
      description: "Chief of staff for the BotFleet roster. Route work, manage other bots, and coordinate fleet-wide tasks.",
      color: "blue",
      mascotExpression: "focused"
    });
    bot.autoApprove = false;
    const inbox = bot.tasks?.[0];
    if (inbox) inbox.title = "Inbox";
    this.saveBots();
  }
}
