// Server-backed store. The React app holds no transports of its own:
// it dispatches typed commands over HTTP and folds the one SSE event
// stream from the harness server into local state. The reducer stays
// pure; everything async lives in the wrapped dispatch + SSE fold.
import { UPDATE_STATUS_EVENT } from "@/lib/update-control";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useReducer,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { z } from "zod";
import type { SignInRequestCardData } from "../../shared/sign-in-request.ts";
import type { ContextBudgetKind, ContextPolicy } from "../../shared/bot-profile.ts";
import type { CloudBackend, EffortLevel } from "../../server/contracts.ts";
import type { AccessTokenState } from "../../server/recall-access.ts";
import type { ComputerReach } from "../../server/computer-capability.ts";
import type { BotColor, BotMotion } from "@/lib/mascot";
import type { BotAvatarCrop, BotAvatarRecolorable } from "../../shared/bot-avatar";
import type { ConnectorToolGrant } from "../../shared/connector-tools";
import type { McpServerEntry } from "../../shared/mcp-servers";
import type { RoutineRequestCardData } from "../../shared/routine-request";
import type { Attachment } from "@/lib/composer-attachments";
import { publishRuntimeEvent, publishRuntimeGap } from "@/lib/runtime-feed";
import type { HelperTranscript } from "../../shared/helpers";
import type { ToolKind } from "../../shared/tool-activity";
import type { ReviewHook } from "../../shared/auto-review";
import type { BusySendDefault } from "../../shared/busy-send-default.ts";
import type { ContextInjectionRef } from "../../shared/context-injection";
import { taskWorkspaceContextsMatch, type TaskAppRef, type TaskWorkspaceContext } from "../../shared/task-workspace-context";
import { MergeAllBotTasksResponseSchema } from "../../shared/merge-threads";
import { eligibleTaskApps } from "@/lib/task-app-context";
import {
  DEFAULT_ROOM_TERMINOLOGY,
  resolveRoomLabels,
  type RoomLabels,
  type RoomTerminology,
} from "../../shared/terminology";
import {
  allowsMultipleBotThreads,
  parseConversationMode,
  type ConversationMode,
} from "../../shared/conversation-mode";
import type { Routine, RoutineInput, RoutineRun } from "@/lib/routines";
import type { ResourceTrigger } from "@/lib/resource-triggers";
import type { WebhookAttempt, WebhookIngressStatus, WebhookTrigger } from "@/lib/webhooks";
import { currentCall } from "@/lib/call";
import { showNotification, type NotificationTarget } from "@/lib/notify";
import { speaker } from "@/lib/tts";
import type { Pronunciation } from "../../shared/pronunciations";
import { voiceScriptKind } from "../../shared/voice-summary";
import { applyBotPatch, createBotPatchQueue, type BotUpdatePatch } from "./bot-patch-queue";
import { voiceForDevice, type BotVoices } from "../../shared/bot-voice";
import { skillRecorderEnabled } from "@/lib/feature-flags";
import { attachedDocuments, createDocumentFeedbackSession, FileCommentRefused, type DocumentFeedbackSubmission } from "@/lib/document-feedback";
import { archiveBlocked, createThreadArchiveClient } from "@/lib/thread-archive";
import { isThreadArchived } from "../../shared/thread-archive";
import type { FileComment } from "../../shared/file-comment";

export type { BotColor, MausColor } from "@/lib/mascot";

export interface OptionCardData {
  title: string;
  subtitle: string;
  options: string[];
  answered?: string;
  dismissed?: boolean;
  /** Present when this card is a live provider ask (approval/question). */
  requestId?: string;
  /** permission asks: the tool being requested (drives the approval box) */
  tool?: string;
  /** why auto mode stopped to ask anyway */
  held?: string;
  /** the narrow grant "always allow" remembers, e.g. "Bash:git" */
  allowKey?: string;
  /** Extra confirmation before always-allow on a write-shaped MCP tool. */
  allowKeyWarnWrite?: boolean;
  approvalScope?: "local-computer" | "disposable-computer";
  /** Persisted proposal used by the server when the user confirms it. */
  routineRequest?: RoutineRequestCardData;
}

export interface ConnectorCardData {
  slug: string;
  label: string;
  description: string;
  status: "required" | "authorizing" | "connected" | "failed";
  resumeKey: string;
  error?: string;
  dismissed?: boolean;
  resumed?: boolean;
}

export interface SecretRequestCardData {
  target: import("../../shared/credential-request").CredentialTargetId;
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
  /** `system` is auto-delivered instructions (routine / webhook / resource). */
  role: "bot" | "user" | "system";
  /** For a `system` message: what actually fired it — mirrors the server's
   * RoutineRunTrigger, inlined so this module does not depend on it.  Lets
   * the UI show an accurate subtitle instead of a generic "Routine" label
   * for every non-webhook/imessage system message. */
  automationSource?: "schedule" | "manual" | "webhook" | "resource" | "delegation" | "imessage" | "job" | "zulip";
  kind: "text" | "options" | "activity" | "screen" | "connector" | "secret" | "sign-in";
  /** A "Job Finished" row: a background job of the bot's ended. */
  job?: import("../../shared/jobs").JobRowData;
  text?: string;
  fileComments?: FileComment[];
  /** The model that actually generated this reply; absent on legacy rows. */
  modelSelection?: { instanceId: string; model: string };
  audio?: Array<{ path: string; mime: string }>;
  voiceText?: string;
  voiceTextKind?: "written" | "summary";
  recording?: { path: string; mime: "audio/wav"; transcript: string; engine: "apple-on-device" };
  recordingReview?: { correction?: string; comment?: string; updatedAt: number };
  translation?: { language: string; text: string; provider: string };
  card?: OptionCardData;
  connector?: ConnectorCardData;
  secret?: SecretRequestCardData;
  signIn?: SignInRequestCardData;
  /** activity messages: tool name + outcome. `spoken` is the server's
   * narration of the same chip ("reading a file"), used by call mode. */
  /** `setup` marks an error fixed by installing something, not by retrying. */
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
  /** user messages sent into a running turn — the model saw it mid-turn */
  steered?: boolean;
  /** screen messages: a frame of the bot's computer (base64) */
  png?: string;
  mime?: string;
  /** A paginated page answers `hasImage` instead of the pixels: a thousand
   * base64 desktop captures is the one thing that must never arrive with a
   * transcript.  The frame is fetched from the per-message image route when
   * something actually shows it. */
  hasImage?: boolean;
  at: number;
  /** the message this one follows; null = thread root. Edited messages
   * share a parentId with the version they replace — that's a fork. */
  parentId?: string | null;
  /** Flat reply reference for an inline quote; unrelated to branch ancestry. */
  replyToId?: string;
  /** rooms: which member said this (sender attribution). */
  from?: { botId: string; name: string; color: BotColor };
  /** emoji reactions; by = "user" or a member botId. */
  reactions?: Array<{ emoji: string; by: string }>;
  /** comm chips: "Messaged @X" linking to the bot⇄bot channel. */
  comm?: { groupId: string; withBotId: string; withName: string; withColor: BotColor };
  /** sent while the bot was mid-turn; auto-sends when the turn settles.
   * Rendered only while the bot is busy, so a flag stranded by a server
   * restart never shows a promise nothing will keep. */
  queued?: boolean;
  /** steer-queue entry this drained user line came from. Pending chips
   * match on this id, not on equal text. Absent on ordinary sends. */
  queueId?: string;
  /** A slash command the person ran, rather than a line of the conversation. */
  command?: {
    id: string;
    name: string;
    source: "botfleet" | "engine";
    role: "invocation" | "reply" | "output";
  };
}

export type GroupDefaultResponder =
  | { kind: "member"; botId: string }
  | { kind: "everyone" }
  | { kind: "mentions" };

/** A room: several bots + you in one shared thread. */
export interface Group {
  id: string;
  threadId: string;
  supportsFileComments?: true;
  name: string;
  avatarUrl?: string | null;
  avatarCrop?: BotAvatarCrop | null;
  memberIds: string[];
  defaultResponder: GroupDefaultResponder;
  bulletin: string;
  unread: boolean;
  createdAt: number;
  /** auto-created bot⇄bot channel (ask_bot exchanges mirror here) */
  dm?: boolean;
  busyBotId?: string | null;
  /** the room's shared desk — where member turns run their shell tools,
   * overriding each member's own folder; absent = each member's own */
  cwd?: string;
  /** Additional associated workspace folders/repositories */
  extraCwds?: string[];
  /** folder the room's turns actually run in, pinned on the first turn;
   * null = each member's own default; absent = not pinned yet */
  pinnedCwd?: string | null;
  /** the one message pinned to the top of this room's transcript */
  pinnedMessageId?: string | null;
  supportsScopedMessagePins?: boolean;
  /** sidebar section heading this room is filed under (shared with bots) */
  section?: string;
  /** New user-created rooms remain in setup until Save or Skip. */
  setupCompletedAt?: number | null;
  setupSkippedAt?: number | null;
  /** Separate conversations in this channel. DMs deliberately stay on one
   * thread and omit this collection. */
  tasks?: GroupTask[];
  messages: Message[];
  /** The hydrate said the server holds messages older than the first one it
   * sent.  Read once into `hasMore` and not kept on the room, so there is
   * one place a pill can ask. */
  hasMore?: boolean;
}

/** One of a channel's independent conversations. The channel's threadId
 * points at the active one; folder and pin state belong to the task. */
export interface GroupTask {
  threadId: string;
  title: string;
  createdAt: number;
  /** Last message in this task's thread; falls back to createdAt. */
  lastActivity?: number;
  pinnedCwd?: string | null;
  pinnedMessageId?: string;
  workspaceContext?: TaskWorkspaceContext;
}

export interface ModelSelection {
  instanceId: string;
  /** Always the real slug that runs, also for a "Latest <Class>" entry. */
  model: string;
  effort?: EffortLevel;
  /** Working-context cap in tokens; absent is the model's full window.  `null`
   *  is how a write clears a saved cap (an absent key keeps it for older
   *  clients), and the harness never sends it back. */
  contextCap?: number | null;
  /** Output limit in tokens; absent leaves the model's own limit.  `null`
   *  clears a saved limit, like `contextCap`. */
  maxOutputTokens?: number | null;
  /** The model class this entry floats on ("sonnet" = Latest Sonnet); see
   *  shared/model-lineage.ts.  The picker sends `null` when a person picks
   *  a pinned model, so the harness does not carry an older float forward. */
  latest?: string | null;
  fallbacks?: ModelSelection[];
}

/** One of a bot's separate contexts: its own thread, transcript and
 * provider session. The bot's threadId points at the active one. */
export interface Task {
  threadId: string;
  title: string;
  createdAt: number;
  /** Last message in this task's thread; falls back to createdAt. */
  lastActivity?: number;
  /** How many messages this task's thread holds.  Absent on frames from
   * before the harness counted them. */
  messageCount?: number;
  /** When the conversation first spoke.  Absent on frames from before the
   * harness stamped it.  A merge folds transcripts in the order they
   * began, which is not always the order the tasks were created. */
  startedAt?: number;
  /** what this task has spent, banked once per settled turn */
  usage?: TaskUsage;
  /** Timing aggregate banked with `usage`; absent on tasks from before it
   *  existed.  Durations are milliseconds. */
  stats?: TaskStats;
  /** Per-instance breakdown of `usage`, banked from the selection that
   *  actually ran each turn (post-fallback).  `engineId` is the registry
   *  engine resolved at bank time, so attribution survives deleting the
   *  connection;  `byModel` splits the bucket per model that ran.
   *  Absent on older records. */
  usageByInstance?: Record<string, TaskUsage & { engineId?: string; byModel?: Record<string, TaskUsage> }>;
  /** Folder selected at creation or pinned on the first turn; null =
   * legacy home-folder session; absent = not pinned yet */
  cwd?: string | null;
  workspaceContext?: TaskWorkspaceContext;
  /** Optional engine for this conversation.  Absent means the bot's own
   * modelSelection.  Used in Projects mode so a thread is not a named bot. */
  modelSelection?: ModelSelection;
  /** Active engine actually in use (including fallback rollover). */
  activeModelSelection?: ModelSelection;
  /** Stable webhook/routine identity so a re-fire appends here. */
  automationKey?: string;
  /** This thread is asleep: 0 until it does anything again, a timestamp
   * until that moment, absent means awake.  The harness drops deadlines it
   * has already passed, so an arriving snapshot is authoritative — but a
   * window left open across one is not, which is why the sidebar checks the
   * clock too.  See `shared/thread-snooze.ts`. */
  snoozedUntil?: number;
  /** Present while this conversation is in the archive. */
  archivedAt?: number;
  /** Advertised by hosts that implement the archive-only task PATCH. */
  supportsThreadArchive?: true;
}

/** Mirror of the server's `TaskStats`: running timing totals for a task,
 *  in milliseconds, banked once per settled turn.  Aggregates only. */
export interface TaskStats {
  turns: number;
  steps: number;
  modelMs: number;
  toolMs: number;
  ttftMsSum?: number;
  ttftSamples?: number;
  tpsTokens?: number;
  tpsMs?: number;
}

export interface TaskUsage {
  input: number;
  output: number;
  /** cached share of `input` (context the model re-read); absent on records
   * from builds before it was tracked */
  cachedInput?: number;
  /** null until any turn reported a cost — most engines never do; records
   * from builds before cost existed lack the field entirely */
  costUsd: number | null;
  turns: number;
  /** Input tokens of the latest settled turn that reported any.  How full
   * the window was, not a running total.  Absent until a turn reports it. */
  lastInput?: number;
  /** Context window the engine reported with that turn, when it sent one. */
  contextWindow?: number;
}

export interface Bot {
  id: string;
  threadId: string;
  supportsFileComments?: true;
  /** Server-stamped create time. Used as the roster fallback when a bot
   * has no messages and no task activity yet. */
  createdAt?: number;
  /** every context this bot has, newest first */
  tasks?: Task[];
  /** Shared-room turns this bot spoke, banked per engine instance (room
   *  threads are not bot tasks).  `lastAt` is the bucket's most recent
   *  turn, for period windows. */
  roomUsageByInstance?: Record<string, TaskUsage & { lastAt: number; engineId?: string; byModel?: Record<string, TaskUsage> }>;
  name: string;
  title: string;
  description: string;
  notifications: boolean;
  color: BotColor;
  mascotExpression?: string | null;
  /** App-owned image attachment used for this bot's profile. */
  avatarUrl?: string | null;
  /** Mascot, or the crop applied to avatarUrl. */
  avatarCrop?: BotAvatarCrop;
  /** none | shell | full — how much of the avatar the Color row may recolour. */
  recolorable?: BotAvatarRecolorable;
  unread: boolean;
  busy?: boolean;
  activityStartedAt?: number;
  /** what the bot is doing, as the harness sees it; busy is derived from it */
  activity?: "working" | "waiting-on-you" | "idle" | "no-signal" | "dead";
  /** The turn currently dispatched, if any (server wireBot spread). */
  inflightThreadId?: string | null;
  /** The thread holding the open approval or question while waiting
   * (server wireBot spread). Attributed to its room by the attention index. */
  waitingThreadId?: string | null;
  modelSelection: ModelSelection;
  /** Active engine actually in use (including fallback rollover). */
  activeModelSelection?: ModelSelection;
  /** Where this bot's computer runs; unset = auto (cloud box if one exists, else local). */
  computers?: Array<"cloud" | "vm" | "local" | "off">;
  /** Which cloud computer backs `computer: "cloud"`; absent means Box. */
  cloudBackend?: CloudBackend;
  /** The backend this bot really uses once the workspace default fills in for
   * an unpinned one.  Read-only on the wire: the phone uses it to decide
   * whether a live desktop exists; the settings UI keeps reading the raw
   * `cloudBackend` so "inherited" and "pinned" stay distinguishable. */
  effectiveCloudBackend?: CloudBackend;
  /** Allow Auto to prepare/start the managed VPS container. Off by default. */
  autoStartVps?: boolean;
  /** where new tasks run their shell tools; absent = the private bot workspace */
  cwd?: string;
  /** auto mode: the bot approves its own tool permissions */
  autoApprove?: boolean;
  /** permission bypass mode: automatically approve all tools, commands, and routines without halting */
  bypassPermissions?: boolean;
  /** bypass mode extended to the requests that control this Mac; means nothing without bypassPermissions */
  bypassLocalComputer?: boolean;
  /** optional model review for otherwise undecided, attended approvals */
  autoReview?: "off" | "shadow" | "enforce";
  /** tools this bot may always use without asking */
  alwaysAllow?: string[];
  /** Ceiling on HTTP toolLoop rounds (MiniMax / Grok HTTP / openai-compat).
   *  Unset or null uses DEFAULT_MAX_TOOL_ROUNDS (shared/bot-profile.ts) — the
   *  same number the turn's prompt names and the loop stops at. */
  maxToolRounds?: number | null;
  /** Cap on replayed history turns before older turns are dropped and
   *  summarized (ACP engines).  Unset or null keeps every turn the byte
   *  budget fits. */
  maxHistoryTurns?: number | null;
  /** Let the bot's model write the dropped-history summary (cached and
   *  rolled forward), falling back to the extractive note on error. */
  historySummaryModel?: boolean;
  contextPolicy?: ContextPolicy | null;
  contextBudgetKind?: ContextBudgetKind | null;
  contextBudgetValue?: number | null;
  contextSummary?: {
    threadId: string;
    /** Absent under the cutoff policy, which persists coverage without a note. */
    text?: string;
    coveredMessages: number;
    /** Provenance of the covered prefix (ids + fingerprint); the server
     * applies the watermark only while the replay prefix still matches. */
    coveredMessageIds?: string[];
    coveredPrefixHash?: string;
    method: ContextPolicy;
    updatedAt: number;
    manual: boolean;
  } | null;
  pendingManualCompaction?: boolean;
  /** the conversation a staged manual compaction was requested on */
  pendingManualCompactionThreadId?: string;
  /** speak this bot's replies aloud as they settle */
  speakReplies?: boolean;
  speechDevices?: Array<"mac" | "iphone">;
  /** this bot's own voice id (falls back to the app-wide one) */
  voice?: string;
  /** Per-device overrides of `voice`.  The wire sends null when neither
   * device has one.  Resolve with voiceForDevice (shared/bot-voice.ts). */
  voices?: BotVoices | null;
  /** Whether to post-process bot answers with DeepSeek V4.1 Flash for TTS.
   * "on_demand" runs only on manual speak; "always" runs on every turn; "off" uses raw answer. */
  voiceSummaryMode?: "off" | "on_demand" | "always";
  pinned?: boolean;
  hidden?: boolean;
  /** The bot's On/Off switch (shared/bot-power.ts).  True = Off: nothing new
   *  starts for it from any source, but its chat stays visible and a turn
   *  already running finishes.  Absent or false = on. */
  off?: boolean;
  /** Sidebar section this bot renders under; absent = unsectioned. */
  section?: string;
  /** the one message pinned to the top of this bot's active thread */
  pinnedMessageId?: string;
  /** This sidebar section's primary coordinator. */
  chiefOfStaff?: boolean;
  /** When this bot wants to talk to another bot (ask_bot/delegate_bot),
   * pause and ask the user first. Off by default. */
  approvePeerComms?: boolean;
  /** Whether this bot may use the workspace's connected apps. Unset means
   * allowed for existing bots; imported bots start with this disabled. */
  composio?: boolean;
  /** Per-bot Composio tool grants. Unset = every connected service, every
   * tool (legacy). An explicit record — including the empty one — allows
   * only what it names. A PATCH may send `null` to clear back to legacy,
   * mirroring avatarUrl. */
  connectorTools?: Record<string, ConnectorToolGrant> | null;
  /** The workspace's shared MCP servers this bot may mount.  Unset — or
   * null — means every enabled shared server;  a list narrows it to those
   * names.  Null is the clear the panel sends, the way a cleared
   * connectorTools grant is. */
  mcpServers?: string[] | null;
  /** The MCP servers that belong to this bot alone, by name.  A name here
   * wins over a shared server of the same name. */
  ownMcpServers?: Record<string, McpServerEntry>;
  messages: Message[];
  /** The hydrate said the server holds messages older than the first one it
   * sent.  Read once into `hasMore` and not kept on the conversation, so
   * there is one place a pill can ask. */
  hasMore?: boolean;
  /** leaf of the visible conversation branch (see visibleMessages) */
  activeLeafId?: string | null;
}

/** The visible conversation: walk parentId links from the active leaf back
 * to the root. Falls back to the flat list for pre-branching payloads. */
export function visibleMessages(bot: Pick<Bot, "activeLeafId" | "messages">): Message[] {
  const leafId = bot.activeLeafId;
  if (!leafId) return bot.messages;
  const byId = new Map(bot.messages.map((m) => [m.id, m]));
  if (!byId.has(leafId)) return bot.messages;
  const path: Message[] = [];
  let cur = byId.get(leafId);
  while (cur) {
    path.push(cur);
    cur = cur.parentId ? byId.get(cur.parentId) : undefined;
  }
  return path.reverse();
}

/** Roster timestamp across every task, not just the currently selected
 * thread. An unread update on a background task must not keep showing
 * yesterday from the open conversation. */
export function latestChatActivity(
  tasks: Array<{ lastActivity?: number; createdAt: number }> | undefined,
  loadedLastAt: number | undefined,
  createdAt: number,
): number {
  const fromTasks = (tasks ?? []).map((task) => task.lastActivity ?? task.createdAt);
  return Math.max(loadedLastAt ?? 0, createdAt, ...fromTasks);
}

/** Pinned first, then newest activity. Unread is a badge, not a sort key. */
export function compareBotsByRecentActivity(a: Bot, b: Bot): number {
  const pin = Number(b.pinned ?? false) - Number(a.pinned ?? false);
  if (pin !== 0) return pin;
  return (
    latestChatActivity(b.tasks, visibleMessages(b).at(-1)?.at, b.createdAt ?? 0) -
    latestChatActivity(a.tasks, visibleMessages(a).at(-1)?.at, a.createdAt ?? 0)
  );
}

export function compareGroupsByRecentActivity(a: Group, b: Group): number {
  return (
    latestChatActivity(b.tasks, b.messages.at(-1)?.at, b.createdAt) -
    latestChatActivity(a.tasks, a.messages.at(-1)?.at, a.createdAt)
  );
}

/** All versions of a turn-starting message (itself + the forks that
 * replaced it), oldest first. Length 1 = never edited. A turn starter is a
 * person's "user" message OR an auto-delivered routine/webhook/resource
 * instruction stored as "system" — Regenerate forks either role (see
 * store.branchMessage), so both need their siblings to stay reachable
 * through the version controls. */
export function messageVersions(bot: Bot, message: Message): Message[] {
  if ((message.role !== "user" && message.role !== "system") || message.kind !== "text") return [message];
  return bot.messages
    .filter(
      (m) => m.role === message.role && m.kind === "text" && (m.parentId ?? null) === (message.parentId ?? null),
    )
    .sort((a, b) => a.at - b.at);
}

/** GET /api/config — configured flags only; secrets are never echoed. */
export interface ConfigStatus {
  /** The server's host platform (`process.platform`).  Absent from older
   * servers. */
  host?: { platform: string };
  xai?: { configured: boolean };
  /** The two `install.apiKeyOnly` engines: an endpoint and a key, no CLI to
   * install and no interactive sign-in.  `url` is configuration, not a
   * credential, so it comes back in full; `pending` is the packaged-app
   * state where the encrypted store holds the key but its replay has not
   * reached the harness yet. */
  openaiCompat?: { configured: boolean; url: string; pending: boolean };
  minimax?: { configured: boolean; url: string; pending: boolean };
  deepseek?: { configured: boolean };
  composio: {
    configured: boolean;
    mode?: "managed" | "self-hosted" | "unavailable";
    /** Why the managed connected-apps service is or is not in use. */
    managedSetup?: { status: "unconfigured" | "ready" | "failed"; message?: string };
  };
  box: { configured: boolean };
  vps: { configured: boolean; sshAlias: string };
  rooms: { turnTimeoutMinutes: number };
  /** What a bot that has never been configured is given. */
  botDefaults?: {
    computers: Array<"cloud" | "vm" | "local">;
    cloudBackend: "box" | "vps";
    /** null = every destination is allowed (the shipped default).  Legacy
     * input — the redesigned Computer settings UI reads
     * `computerProviders` instead and writes back through here so the
     * server's allowlist gate keeps working through the cut-over. */
    allowedComputers: Array<"cloud" | "vm" | "local"> | null;
    /** Per-provider allowlist written by the redesigned Computer
     * settings UI.  The toggles drive this shape; the legacy
     * `allowedComputers` above is back-filled from it for the cut-over
     * release. */
    computerProviders?: {
      asciiBox: boolean;
      selfHostedVps: boolean;
      localVm: boolean;
      localMac: boolean;
    };
    /** Shared-vs-per-bot VPS mode.  `null` is only legal when
     * `selfHostedVps` is false. */
    vpsMode?: "shared" | "per-bot" | null;
  };
  ingress?: { publicUrl?: string; enabled?: boolean; webhookPublicUrl?: string; webhookEnabled?: boolean };
  localVm: {
    mode: "shared" | "per-bot";
    maxInstances: number;
    shareCliCredentials?: boolean;
    shareGpgPrivateKeys?: boolean;
    allowHostTerminal?: boolean;
    allowMacSsh?: boolean;
    macSshAlias?: string;
  };
  opencodeGo?: { configured: boolean };
  /** Voice (MiniMax). `configured` = a key is saved; `ready` = a key AND
   * a voice, which is what it takes to actually speak. The key itself is
   * never echoed back. */
  /** `voice` is the workspace default voice (every bot without its own
   * speaks with it).  `pronunciations` is the list in force, the seeded
   * defaults included; absent only from a harness older than the list. */
  tts?: {
    configured: boolean;
    ready: boolean;
    /** Absent or true means voice is on. */
    enabled?: boolean;
    voice: string;
    /** Whether a cloned voice may be the workspace default voice. */
    useClonedVoice?: boolean;
    provider?: "minimax" | "system" | "xai" | "azure";
    optimizedSummary?: boolean;
    audioRetentionDays?: number;
    pronunciations?: Pronunciation[];
  };
  /** Call-mode STT preference + global vocabulary, mirrored from AppConfig.
   * `provider` is undefined when the picker has no explicit preference and
   * chooses the platform default. `keyterms` is the global voice vocabulary
   * the user has set up; per-bot terms are layered on top in call-stt.ts. */
  callStt?: {
    provider?: "apple" | "assemblyai" | "xai" | "meta" | "azure" | "groq";
    ladder?: Array<"meta" | "xai" | "assemblyai" | "azure" | "groq">;
    keyterms?: string[];
    cloud?: import("../../shared/voice-providers.ts").CloudSttCapabilities;
  };
  /** Speech-to-speech call preference, mirrored from AppConfig.  `provider`
   * is undefined when the picker has no explicit preference and Auto picks
   * whichever provider has a key; `frontEngine` defaults to true, so an
   * absent value reads as on, matching prepareStsSession.  `engineTimeoutMs`
   * is the deadline on one `bot_engine` call; absent means the default. */
  sts?: { provider?: "xai" | "gemini"; frontEngine?: boolean; engineTimeoutMs?: number };
  /** Shared write-only credential for on-demand GPT Image avatars. */
  imageGen?: { configured: boolean };
  /** who's using the app — collected in onboarding, shown in the sidebar */
  profile?: { name: string; email: string };
  autoUpdate?: {
    enabled: boolean;
    lastCheckMs?: number | null;
    /** Resolved by the harness: a tick inside the 6h window reports
     * `due: false` so the Settings panel does not have to redo the math. */
    due?: boolean;
    lastAppFingerprint?: string | null;
  };
  terminology?: RoomTerminology;
  /** The finished words, resolved by the harness so every client
   * agrees. Absent only when talking to an older harness. */
  roomLabels?: RoomLabels;
  /** Simple (Grok-style bots + group threads) or Projects (categories of
   * threads).  Absent means simple. */
  conversationMode?: ConversationMode;
  /** Default delivery while a bot turn is busy.  Absent means steer-first. */
  busySendDefault?: BusySendDefault;
  /** Shared Qdrant Bot RAG vector database status. `url` and `collection`
   * are empty until the operator sets them — BotFleet ships no endpoint. */
  qdrant?: {
    enabled: boolean;
    url: string;
    configured: boolean;
    hasApiKey: boolean;
    collection: string;
    /** Cloudflare Access service token.  The id comes back so the panel can
     * show which token is in place; the secret half never does. */
    accessClientId: string;
    hasAccessClientSecret: boolean;
    hasAccessServiceToken: boolean;
    /** Which half of the pair is missing, when one of them is. */
    accessTokenState?: AccessTokenState;
  };
  /** Usage-monitor telemetry. `ingestUrl` is empty when unconfigured; the
   * token is never echoed back, only `hasToken`. */
  usage?: {
    ingestUrl: string;
    configured: boolean;
    hasToken: boolean;
    hasReadToken?: boolean;
    /** Whether a locally-observed subscription cap diverts auto-fallback. */
    localQuotaRouting?: boolean;
    projects: Array<{ slug: string; match: string[] }>;
    enginePlans?: Record<string, { planName?: string; costPerMonth?: number | null }>;
  };
  /** Auto-review's fleet settings.  `fallbackReviewer` is the stored choice
   * of the engine that reviews a bot's approvals when its own engine cannot:
   * null for Automatic, "none" for off, or an instance id.
   * `automaticReviewer` is the engine Automatic picks right now (the card
   * works it out live from the engine list by the same rule), and
   * `maxReviewsPerTurn` is the per-turn reviewer-call cap. */
  autoReview?: { fallbackReviewer: string | null; automaticReviewer?: string | null; maxReviewsPerTurn?: number };
  /** Opt-in flags. Absent means off. */
  features?: { skillRecorder: boolean; showToolCalls?: boolean; summarizeToolCalls?: boolean };
  /** Sentry diagnostics.  `configured` mirrors `hasDsn` — a key is on file,
   * whether or not `enabled` is currently true.  The DSN itself never
   * appears here; it travels only over `GET /api/observability`. */
  observability?: {
    configured: boolean;
    enabled: boolean;
    /** Stored switch before DSN availability is folded into `enabled`. */
    requestedEnabled?: boolean;
    hasDsn: boolean;
    host: string | null;
    // "infisical" mirrors server/observability.ts's ObservabilityStatusView:
    // the SDK itself only ever sees env/config/none, but a store-held DSN
    // reports this instead so the card names the vault, not "Settings".
    source: "env" | "config" | "none" | "infisical";
    environment: string;
    tracesSampleRate: number;
    aiTracesSampleRate?: number;
    httpTracesSampleRate?: number;
    uiTracesSampleRate?: number;
    logsEnabled: boolean;
  };
  /** Infisical secret-store status.  Booleans and counts only — the project
   * id, site URL and the vault's own names live on the loopback
   * `GET /api/infisical/status` route (see `fetchSecrets` below), which no
   * window subscribes to. */
  infisical?: {
    configured: boolean;
    enabled: boolean;
    /** Persisted operator toggle, independent of whether credentials are configured. */
    enabledSetting?: boolean;
    writeThrough: boolean;
    authMethod?: "service-token" | "machine-identity";
    environment: string;
    hasClientSecret: boolean;
    hasToken?: boolean;
    hasWriteToken?: boolean;
    managedCount: number;
    lastSyncAt: string | null;
    stale: boolean;
    hasError: boolean;
    pendingProviderReload: boolean;
  };
  /** Linq partner-API transport configuration.  The token never crosses the
   *  /api/config wire — `configured` is the only signal of token presence;
   *  `botNumber` and the per-bot transport map are operator-curated values
   *  saved through `PUT /api/config`. */
  imessageLinq?: {
    configured: boolean;
    botNumber: string;
    perBot: Record<string, "off" | "mac-relay" | "linq">;
    ignoredSenders: string[];
    allowedSenders: string[];
    allowVoiceByDefault: boolean;
    webhookReady: boolean;
  };
}

export type { RoomTerminology };

/** The words to call a room, for any component that renders one.
 *
 * The harness resolves these and sends them as `roomLabels`; resolving
 * locally is the fallback for an older harness that only sends the key. */
export function getRoomTerminology(config?: ConfigStatus | null): {
  key: RoomTerminology;
  singular: string;
  plural: string;
} {
  const key = config?.terminology ?? DEFAULT_ROOM_TERMINOLOGY;
  const labels = config?.roomLabels ?? resolveRoomLabels(key);
  return { key, singular: labels.singular, plural: labels.plural };
}

export function getConversationMode(config?: ConfigStatus | null): ConversationMode {
  return parseConversationMode(config?.conversationMode);
}

export type ConfigStatusFrame = Pick<
  ConfigStatus,
  "xai" | "deepseek" | "composio" | "box" | "vps" | "rooms" | "botDefaults" | "host" | "ingress" | "localVm" | "opencodeGo" | "tts" | "callStt" | "sts" | "imageGen" | "profile" | "autoUpdate" | "terminology" | "roomLabels" | "conversationMode" | "qdrant" | "usage" | "features" | "observability" | "infisical" | "imessageLinq" | "autoReview"
>;

export function configStatusFromFrame(frame: ConfigStatusFrame): ConfigStatus {
  return {
    xai: frame.xai,
    deepseek: frame.deepseek,
    composio: frame.composio,
    box: frame.box,
    vps: frame.vps,
    rooms: frame.rooms,
    // Every inheriting bot's resolved cloud backend depends on this
    // surviving each SSE `config` frame — drop it here and
    // resolveCloudBackend() silently falls back to "box" fleet-wide.
    botDefaults: frame.botDefaults,
    host: frame.host,
    ingress: frame.ingress,
    localVm: frame.localVm,
    opencodeGo: frame.opencodeGo,
    tts: frame.tts,
    callStt: frame.callStt,
    sts: frame.sts,
    imageGen: frame.imageGen,
    profile: frame.profile,
    autoUpdate: frame.autoUpdate,
    terminology: frame.terminology,
    roomLabels: frame.roomLabels,
    conversationMode: frame.conversationMode,
    qdrant: frame.qdrant,
    usage: frame.usage,
    features: frame.features,
    observability: frame.observability,
    infisical: frame.infisical,
    // Without this every SSE `config` frame wipes Linq status and resets
    // LinqSettings back to its empty defaults.
    imessageLinq: frame.imessageLinq,
    // Without this every SSE `config` frame forgets the fallback reviewer,
    // and the Bot Profile tells the owner auto-review is unavailable again.
    autoReview: frame.autoReview,
  };
}

/** How an engine gets installed — declared by its driver, mirrors
 * EngineInstall in server/contracts.ts. Absent for engines that need no
 * local binary. `command` omits platforms that have no one-liner. */
export interface EngineInstall {
  command?: Partial<Record<"darwin" | "win32" | "linux", string>>;
  docsUrl?: string;
  signInCommand?: string;
  needsNode?: boolean;
  /** No CLI, no interactive login — authenticates with a bare API key. */
  apiKeyOnly?: boolean;
}

/** One row of GET /api/instances — the model picker's data. */
export interface InstanceInfo {
  instanceId: string;
  driverKind: string;
  displayName: string;
  localModelWaitAvailable?: boolean;
  replyWaitMinutes?: number;
  enabled?: boolean;
  snapshot: {
    state: "available" | "unavailable";
    reason?: string;
    /** The probe gave no answer (timeout) — show "Checking", not a setup
     *  problem.  See server/contracts.ts ProviderSnapshot.transient. */
    transient?: boolean;
    /** Optional integration not set up (the ASCII.dev Box engine with no Box token): kept
     *  out of engine lists until it is. */
    hidden?: boolean;
    /** Undefined when the auth probe could not tell. */
    authenticated?: boolean;
    /** OpenCode only: why the last model catalog probe failed. */
    modelProbeProblem?: string;
    version?: string | null;
    /** a reported cost on a subscription is notional; the UI says so */
    billing?: "metered" | "subscription";
    quota?: {
      capped: boolean;
      resetsAt?: number | null;
      error?: string;
      windowsLabel?: string;
      models?: Record<string, {
        capped: boolean;
        remainingPercent?: number | null;
        secondaryRemainingPercent?: number | null;
        resetsAt?: number | null;
        error?: string;
        windowsLabel?: string;
      }>;
      /** MiniMax's own balance/quota summary, computed per instance — see
       *  server/contracts.ts's ProviderSnapshot.quota.minimax. */
      minimax?: {
        source: "account-balance" | "token-plan" | "unavailable";
        capExists: boolean;
        status: "ok" | "near_cap" | "capped" | "unknown";
        balanceUsd: number | null;
        remainingPercent: number | null;
        secondaryRemainingPercent: number | null;
        resetsAt: number | null;
        weeklyResetsAt: number | null;
        error: string | null;
      };
    };
  };
  models: {
    default: string;
    /** Set when the provider itself just listed this catalog, so a saved id
     *  missing from it can honestly be called "Not in catalog". */
    live?: boolean;
    options: Array<{
      id: string;
      label: string;
      custom?: boolean;
      loaded?: boolean;
      /** Short tag rendered next to the label in the model picker (e.g. a
       * price/speed tradeoff the user should see before picking).  Drivers
       * set it on static catalog rows; the picker renders it as a chip with
       * `badgeTitle` (full sentence) on hover.  Keep the chip under ~10 chars
       * so it does not push the label to a second line on narrow chat heads. */
      badge?: string;
      /** Hover explanation for `badge`.  Without this the chip renders
       * without a tooltip and a screen-reader hint. */
      badgeTitle?: string;
      effortLevels?: readonly EffortLevel[];
      defaultEffort?: EffortLevel;
      supportsEffort?: boolean;
      contextCaps?: readonly number[];
      supportsMaxOutput?: boolean;
      /** Absent inherits the instance-wide image capability. */
      images?: boolean;
      contextWindow?: number;
    }>;
  };
  capabilities?: {
    computerMcp?: boolean;
    agentsMcp?: boolean;
    composioMcp?: boolean;
    /** This engine mounts the person's own MCP servers. */
    customMcp?: boolean;
    images?: boolean;
    effortLevels?: readonly EffortLevel[];
    /** the engine keeps a live session and takes a message mid-turn */
    queueing?: boolean;
    localComputerMcp?: boolean;
    /** This engine can answer a bounded review prompt without changing the
     * bot's active conversation. */
    approvalReview?: boolean;
    /** Where auto-review can see this engine's tool calls (shared/auto-review.ts).
     * Absent means the engine has not reported it yet, never "none". */
    reviewHook?: ReviewHook;
    /** A full-auto instance can run a held turn in its asking mode. */
    asksWhenHeld?: boolean;
    /** What a bot's Bypass Permissions switch does on this engine
     * (shared/bypass-coverage.ts).  Absent from an older server, which reads
     * as "asks": the switch works as described. */
    bypassCoverage?: "asks" | "native" | "none";
    /** The harness runs this engine's tool loop, so Maximum Tool Rounds applies. */
    toolLoop?: boolean;
    /** ACP prompt budget: the per-bot history cap/summary settings apply. */
    historySummary?: boolean;
  };
  /** Which computer destinations this engine can be given at all, derived
   *  server-side in `server/computer-capability.ts` and shipped whole.  The
   *  picker LOOKS THIS UP; it does not restate the rule, because the last
   *  hand-mirrored copy drifted and offered destinations the turn refused.
   *  Optional only so a row from an older server stays fail-closed. */
  computerReach?: ComputerReach;
  /** `custom` engines sit below the rail divider — no subscription catalog. */
  access?: "subscription" | "custom";
  install?: EngineInstall;
  /** Configured CLI path override — set ONLY when the user overrode it;
   * absent means the driver default is in effect. */
  cli?: string;
  /** Driver's default binary name (e.g. "claude"). */
  cliDefault?: string;
  /** Other command names that run this engine (e.g. Clutch's "clutch" beside
   * the default "dsh").  The picker searches them alongside the default. */
  cliAliases?: string[];
  /** Absolute paths of every default binary found on PATH, PATH order. */
  cliCandidates?: string[];
  /** YOLO full access bypass permissions */
  fullAuto?: boolean;
  /** Custom engine icon URL or data URL */
  iconUrl?: string;
  /** User-created custom engine instance */
  isCustom?: boolean;
}

export type AppSettingsSection =
  | "general"
  | "connections"
  | "remote"
  | "engines"
  | "models"
  | "companion"
  | "computers"
  | "usage"
  | "observability"
  | "secrets"
  | "resources";

export interface AppState {
  bots: Bot[];
  groups: Group[];
  /** Background jobs per thread, as the harness's last `jobs` frame (or the
   *  hydrate's `GET /api/jobs`) gave them: running first, then finished. */
  jobsByThread: Record<string, import("../../shared/jobs").JobSnapshot[]>;
  instances: InstanceInfo[];
  /** When the server produced `instances` (its `describedAt`), so an older
   *  answer arriving late — a slow GET, the hydrate racing the `instances`
   *  push, a PATCH response — never replaces a newer one. */
  instancesDescribedAt: number;
  config: ConfigStatus | null;
  /** The Composio apps actually usable, or null until the inventory
   *  has been read.  The per-bot Connected Apps card reads this, so it can
   *  tell "Composio is set up" from "there is an app to use". */
  connectedApps: ConnectedAppsInventory | null;
  /** selected chat — a bot id OR a group id */
  selectedId: string;
  /** Counts the times the person picked something to look at: every `select`,
   *  including one that lands on the chat already open, and a `botAdded` that
   *  moves the selection to the new bot.  `selectedId` alone cannot tell a click
   *  on the open chat from no click, and the store also rewrites it by itself (a
   *  hydrate that lost the selection, a delete that falls back).  UI that must
   *  yield to a deliberate pick, such as the Fleet Matrix overview, watches this
   *  instead; background updates never move it. */
  selectionNonce: number;
  /** Explicitly selected thread for the active bot (e.g., from App Matrix). Null follows bot.threadId. */
  viewedThreadId: string | null;
  /** Local task-creation dialog; never changes the bot's running thread. */
  taskCreationBotId: string | null;
  activeView: "chat" | "team-map" | "routines" | "skill-recorder";
  selectedRoutineId?: string | null;
  routines: Routine[];
  routineRuns: RoutineRun[];
  webhooks: WebhookTrigger[];
  webhookAttempts: WebhookAttempt[];
  webhookIngress: WebhookIngressStatus | null;
  resourceTriggers: ResourceTrigger[];
  settingsOpen: boolean;
  pluginsOpen: boolean;
  /** The Plugins manager view (drop-in extensions).  Distinct from
   *  `pluginsOpen`, which is the Composio connectors surface. */
  pluginsManagerOpen: boolean;
  computerOpen: boolean;
  /** the per-thread event inspector (runtime stream + native protocol tee) */
  inspectorOpen: boolean;
  appSettingsOpen: boolean;
  appSettingsSection: AppSettingsSection;
  /** latest live frame of a bot's computer, per botId */
  screens: Record<string, { png: string; mime: string }>;
  /** bots whose cloud computer is being provisioned */
  provisioning: Record<string, boolean>;
  /** who is driving each bot's computer: held = the person has the wheel
   * (the bot's hands are refused server-side); helpReason = the bot's open
   * plea for the person to take over */
  computerControl: Record<string, { held: boolean; helpReason: string | null }>;
  /** a search hit to scroll to once its thread is on screen; nonce lets the
   * same message be focused twice in a row */
  focusMessage: { threadId: string; messageId: string; nonce: number; consumed: boolean } | null;
  connected: boolean;
  hydration: {
    status: "idle" | "loading" | "ready" | "failed";
    error: string | null;
    retryAt: number | null;
  };
  error: string | null;
  mascotMotion: {
    botId: string;
    nonce: number;
    kind: Exclude<BotMotion, "none">;
  } | null;
  /** 1:1 queue-fallback lines waiting for drain; keyed by threadId.
   * Each entry is identified by the server queueId, not by text. */
  pendingQueued: Record<string, Array<{ queueId: string; text: string; rawText?: string; at: number; reply?: Message; attachments: Attachment[] }>>;
  /** queueIds whose drain frame beat the POST continuation. One-shot and
   * bounded to a short event window so other clients cannot grow it forever. */
  consumedQueueIds: Record<string, true>;
  /** Bumps on optimistic bot edits so a stale REST hydrate cannot clobber them. */
  botEpoch: Record<string, number>;
  groupEpoch: Record<string, number>;
  /** Whether the server still holds messages older than the oldest one this
   * client loaded, keyed by threadId.  The desktop used to hydrate every
   * message of every bot's active thread at once; it now takes a tail and
   * pulls earlier pages when the reader asks, which is what the iOS
   * companion has always done. */
  hasMore: Record<string, boolean>;
  /** Threads with a scrollback page in flight — the pill says "Loading…"
   * instead of firing a second request per click. */
  loadingEarlier: Record<string, boolean>;
  /** Transcripts of threads opened for reading while they are not their
   * bot's active (execution) thread, keyed by threadId.  Browsing a
   * retained thread while the bot works reads from here; the active
   * thread's transcript stays on the bot itself, so viewing never
   * disturbs the turn in flight.  Fed by the per-thread messages route
   * and by the same SSE message frames, applied by threadId. */
  threadTranscripts: Record<string, Message[]>;
  /** Viewed threads whose first transcript page is still in flight. */
  loadingThread: Record<string, boolean>;
  /** Viewed threads whose transcript page failed to load, keyed by
   * threadId.  A recorded failure stops the view effect from
   * redispatching `viewThread` in a tight retry loop; opening the
   * thread again clears it so the reader can retry on purpose. */
  threadTranscriptErrors: Record<string, string>;
}

/** Messages hydrated per thread on a cold start.
 *
 * Enough that most conversations arrive whole and nobody sees a pill, small
 * enough that a fleet of bots with thousand-message computer-use threads
 * does not put all of it on the heap at once.  Earlier pages arrive on
 * demand at PAGE_SIZE each. */
export const INITIAL_PAGE = 200;
export const PAGE_SIZE = 200;
export const FIRST_LOAD_TIMEOUT_MS = 30_000;

const MAX_CONSUMED_QUEUE_IDS = 64;

/** A resumed stream covers its event gap, but it cannot repair a REST
 * snapshot that previously failed. */
export function shouldHydrateAfterHello(resumed: boolean, previousHydrationFailed: boolean): boolean {
  return !resumed || previousHydrationFailed;
}

export async function runHydrationRequests(
  requests: Array<{ label: string; request: Promise<unknown> }>,
): Promise<void> {
  const settled = await Promise.allSettled(requests.map(({ request }) => request));
  const failed = settled.flatMap((result, index) =>
    result.status === "rejected" ? [requests[index]!.label] : [],
  );
  if (failed.length) throw new Error(`Could not refresh ${failed.join(", ")}.`);
}

function rememberConsumedQueueId(consumed: Record<string, true>, queueId: string): Record<string, true> {
  const next = { ...consumed, [queueId]: true as const };
  const overflow = Object.keys(next).length - MAX_CONSUMED_QUEUE_IDS;
  if (overflow > 0) {
    for (const id of Object.keys(next).slice(0, overflow)) delete next[id];
  }
  return next;
}

export type BotAnnouncement = Omit<Bot, "messages"> & { messages?: Message[] };

export type Action =
  /** Every job the harness knows, from `GET /api/jobs` at hydrate. */
  | { type: "jobsHydrated"; jobs: import("../../shared/jobs").JobSnapshot[] }
  /** One thread's full set, from a `jobs` frame. */
  | { type: "jobsFrame"; threadId: string; jobs: import("../../shared/jobs").JobSnapshot[] }
  | {
      type: "hydrate";
      bots: Bot[];
      groups: Group[];
      computerControl: Record<string, { held: boolean; helpReason: string | null }>;
      overlays?: Record<string, BotUpdatePatch>;
      botEpochAtFetch?: Record<string, number>;
      groupEpochAtFetch?: Record<string, number>;
    }
  /** The Composio account inventory, read from `GET /api/connectors/connected`. */
  | { type: "connectedApps"; inventory: ConnectedAppsInventory }
  | { type: "loadEarlier"; threadId: string }
  | { type: "earlierLoading"; threadId: string }
  | { type: "earlierLoaded"; threadId: string; messages: Message[]; hasMore: boolean }
  /** Open a thread for reading without making it the execution target.
   * `threadId: null` (or the bot's active thread) returns to the active
   * thread.  The wrapper fetches the transcript on a cache miss; the
   * busy guard on switching is untouched. */
  | { type: "viewThread"; botId: string; threadId: string | null }
  | { type: "threadTranscriptLoaded"; botId: string; threadId: string; messages: Message[]; hasMore: boolean }
  | { type: "threadTranscriptFailed"; botId: string; threadId: string; error?: string }
  | { type: "retainedThreadLoadsCancelled" }
  | { type: "showRoutines"; routineId?: string }
  | { type: "showTeamMap" }
  | { type: "showSkillRecorder" }
  | { type: "routinesHydrated"; routines: Routine[]; runs: RoutineRun[] }
  | { type: "routinePatched"; routine: Routine }
  | { type: "routineDeleted"; routineId: string }
  | { type: "routineRunPatched"; run: RoutineRun }
  | { type: "webhooksHydrated"; webhooks: WebhookTrigger[]; attempts: WebhookAttempt[]; ingress: WebhookIngressStatus }
  | { type: "webhookPatched"; webhook: WebhookTrigger }
  | { type: "webhookAttempted"; attempt: WebhookAttempt }
  | { type: "webhookDeleted"; webhookId: string }
  | { type: "resourceTriggersHydrated"; triggers: ResourceTrigger[] }
  | { type: "resourceTriggerPatched"; trigger: ResourceTrigger }
  | { type: "resourceTriggerDeleted"; triggerId: string }
  | { type: "createRoutine"; input: RoutineInput }
  | { type: "updateRoutine"; routineId: string; patch: Partial<RoutineInput> }
  | { type: "deleteRoutine"; routineId: string }
  | { type: "runRoutine"; routineId: string }
  | { type: "cancelRoutineRun"; runId: string }
  | { type: "markRoutineRunSeen"; runId: string }
  | { type: "acknowledgeAllAttention" }
  | { type: "acknowledgeTriggerAttention"; triggerId: string; triggerSource: "webhook" | "resource" }
  | { type: "groupPatched"; group: Partial<Group> & { id: string } }
  | { type: "groupDeleted"; groupId: string }
  | { type: "createGroup"; memberIds: string[]; name?: string; section?: string }
  | {
      type: "sendGroup";
      groupId: string;
      text: string;
      replyToId?: string;
      /** The server refused the send or could not be reached.  Called with the
       * reason, after the error banner is set, so a caller that cleared its
       * input can put it back. */
      onError?: (message: string) => void;
    }
  | {
      type: "patchGroup";
      groupId: string;
      patch: Partial<Pick<Group, "name" | "avatarUrl" | "avatarCrop" | "bulletin" | "memberIds" | "defaultResponder" | "section" | "cwd" | "extraCwds">>;
    }
  | { type: "setGroupMessagePin"; groupId: string; threadId: string; pinnedMessageId: string | null; expectedPinnedMessageId: string | null }
  | { type: "deleteGroup"; groupId: string }
  | { type: "newGroupTask"; groupId: string }
  | { type: "switchGroupTask"; groupId: string; threadId: string }
  | { type: "renameGroupTask"; groupId: string; threadId: string; title: string }
  | { type: "moveGroupTask"; groupId: string; threadId: string; toGroupId: string }
  | { type: "moveGroupTaskToBot"; groupId: string; threadId: string; botId: string }
  | { type: "moveTaskToBot"; botId: string; threadId: string; toBotId: string }
  | { type: "moveTaskToGroup"; botId: string; threadId: string; toGroupId: string }
  | { type: "mergeTasks"; botId: string; threadId: string; intoThreadId: string }
  | {
      type: "mergeAllBotTasks";
      botId: string;
      intoThreadId: string;
      /** What the server did, so a caller can say what was folded in and what
       * was left behind.  `error` is set instead when the merge failed. */
      onSettled?: (
        result: {
          merged: string[];
          skipped: Array<{ threadId: string; title: string; reason: string }>;
        } | null,
        error: string | null,
      ) => void;
    }
  | { type: "deleteGroupTask"; groupId: string; threadId: string }
  | { type: "toggleReaction"; threadId: string; messageId: string; emoji: string }
  | { type: "interruptGroup"; groupId: string }
  | { type: "instances"; instances: InstanceInfo[]; describedAt?: number }
  /** The stream could not resume, so the harness may be a new process whose
   *  `describedAt` clock owes nothing to the last one's: forget the mark (not
   *  the list) so the next answer is not judged against it. */
  | { type: "instancesOrderReset" }
  | { type: "configStatus"; config: ConfigStatus }
  | { type: "select"; id: string; viewedThreadId?: string | null }
  | {
      type: "send";
      botId: string;
      text: string;
      /** Composer text before `composeMessage`; kept on queued entries so edit
       * restore does not double-expand attachment markers. */
      rawText?: string;
      replyToId?: string;
      /** The full reply Message, kept on the queue entry so an edit can
       * restore it.  The server only sees replyToId; the client needs the
       * Message to put the quote back through restoreFailedSend. */
      reply?: Message;
      /** The attachments the composer held, kept on the queue entry so an
       * edit can put them back: the composed `text` carries <attached-image …>
       * placeholders, and restoring only the text would leave those
       * placeholders stranded on a chip that no longer exists. */
      attachments?: Attachment[];
      /** The server refused the send or could not be reached.  Called with the
       * reason, after the error banner is set, so a caller that cleared its
       * input can put it back. */
      onError?: (message: string) => void;
      /** Per-send override while the bot is busy.  Omitted uses the workspace default. */
      busyDelivery?: BusySendDefault;
    }
  | { type: "pendingQueued"; threadId: string; queueId: string; text: string; rawText?: string; at?: number; reply?: Message; attachments?: Attachment[] }
  | { type: "consumePendingQueued"; threadId: string; queueId: string }
  | { type: "cancelQueued"; botId: string; queueId: string; onSettled?: () => void }
  | { type: "editMessage"; botId: string; messageId: string; text: string }
  | { type: "switchBranch"; botId: string; messageId: string }
  | { type: "threadActive"; threadId: string; activeLeafId: string }
  | { type: "answerCard"; botId: string; messageId: string; answer: string }
  | { type: "dismissCard"; botId: string; messageId: string }
  // permission cards answer by THREAD, so a request raised inside a room
  // can be answered the same way as one in a 1:1 chat
  | {
      type: "decideRequest";
      threadId: string;
      requestId: string;
      behavior: "allow" | "deny" | "answer";
      message?: string;
      /** remember this exact grant (the server's allowKey) for the bot */
      alwaysAllow?: { botId: string; key: string };
      /** Local UI recovery hook for voice flows. Never sent to the server. */
      onError?: (message: string) => void;
    }
  | {
      type: "approveAllRequests";
      threadId: string;
      onError?: (message: string) => void;
    }
  | { type: "requestNewTask"; botId: string }
  | { type: "cancelNewTask" }
  | { type: "newTask"; botId: string; appRef?: TaskAppRef }
  | { type: "switchTask"; botId: string; threadId: string }
  // `messages` is optional: the pre-send switch asks for `?messages=0`
  // and must not be typed as a full transcript replace.
  | { type: "taskSwitched"; bot: Pick<Bot, "id" | "threadId"> & Partial<Omit<Bot, "id" | "threadId">> }
  | { type: "renameTask"; botId: string; threadId: string; title: string }
  /** Put one thread to sleep, or wake it.  `null` is the wake — an omitted
   * field means "leave it alone" on the harness route, and `0` is the real
   * until-activity sentinel rather than an empty value. */
  | { type: "snoozeTask"; botId: string; threadId: string; snoozedUntil: number | null }
  | { type: "archiveTask"; botId: string; threadId: string; archived: boolean }
  | { type: "taskArchiveConfirmed"; botId: string; threadId: string; archivedAt?: number; previousArchivedAt?: number }
  | { type: "deleteTask"; botId: string; threadId: string }
  | { type: "newBot" }
  | { type: "botAdded"; bot: Bot }
  | { type: "deleteBot"; botId: string }
  | { type: "duplicateBot"; botId: string }
  | { type: "markUnread"; botId: string }
  | { type: "botPatched"; bot: BotAnnouncement }
  | { type: "messageAdded"; threadId: string; message: Message }
  | { type: "messagesAdded"; threadId: string; messages: Message[] }
  | { type: "mergeApplied"; botId: string; threadId: string; tasks: Task[] }
  | { type: "messagePatched"; threadId: string; message: Message }
  | { type: "screenFrame"; botId: string; png: string; mime: string }
  | { type: "provisioning"; botId: string; on: boolean }
  | { type: "computerControl"; botId: string; held: boolean; helpReason: string | null }
  | { type: "setModel"; botId: string; selection: ModelSelection }
  | { type: "interrupt"; botId: string }
  | { type: "interruptTurn"; botId: string; threadId: string; expectedQueueIds?: readonly string[] }
  | { type: "connected"; value: boolean }
  | { type: "hydrationStarted" }
  | { type: "hydrationReady" }
  | { type: "hydrationFailed"; message: string; retryAt: number | null }
  | { type: "error"; message: string | null }
  | { type: "toggleSettings"; open?: boolean }
  | { type: "togglePlugins"; open?: boolean }
  | { type: "togglePluginsManager"; open?: boolean }
  | { type: "toggleComputer"; open?: boolean }
  | { type: "toggleInspector"; open?: boolean }
  | { type: "focusMessage"; threadId: string; messageId: string }
  | { type: "focusMessageConsumed"; nonce: number }
  | { type: "toggleAppSettings"; open?: boolean; section?: AppSettingsSection }
  | {
      type: "updateBot";
      botId: string;
      patch: BotUpdatePatch;
    };

export function openNotificationTarget(
  dispatch: (action: Action) => void,
  target: NotificationTarget,
  state: Pick<AppState, "bots" | "groups">,
) {
  // A room's approval/question notification carries the asker bot with the
  // GROUP's thread id; asking the bot to switch to that thread would 404.
  // Open the room itself. A thread that is neither a room nor one of the
  // bot's own lands on a plain bot select instead of an error banner.
  const group = state.groups.find(
    (candidate) =>
      candidate.threadId === target.threadId ||
      (candidate.tasks ?? []).some((task) => task.threadId === target.threadId),
  );
  if (group) {
    dispatch({ type: "select", id: group.id });
    if (group.threadId !== target.threadId) {
      dispatch({ type: "switchGroupTask", groupId: group.id, threadId: target.threadId });
    }
    return;
  }
  dispatch({ type: "select", id: target.botId });
  const bot = state.bots.find((candidate) => candidate.id === target.botId);
  if (!bot) return;
  const known =
    bot.threadId === target.threadId ||
    (bot.tasks ?? []).some((task) => task.threadId === target.threadId);
  if (known) dispatch({ type: "switchTask", botId: target.botId, threadId: target.threadId });
}

function updateBot(state: AppState, botId: string, fn: (b: Bot) => Bot): AppState {
  return { ...state, bots: state.bots.map((b) => (b.id === botId ? fn(b) : b)) };
}

function archivedSendTarget(state: AppState, botId: string): boolean {
  const bot = state.bots.find((candidate) => candidate.id === botId);
  const threadId = state.selectedId === botId ? state.viewedThreadId ?? bot?.threadId : bot?.threadId;
  return isThreadArchived(bot?.tasks?.find((task) => task.threadId === threadId)?.archivedAt);
}

export function canStopBotTurn(state: AppState, botId: string, threadId: string): boolean {
  if (!threadId || state.activeView !== "chat" || state.selectedId !== botId) return false;
  const bot = state.bots.find((candidate) => candidate.id === botId);
  if (!bot?.busy || (state.viewedThreadId ?? bot.threadId) !== threadId ||
      (bot.inflightThreadId ?? bot.threadId) !== threadId) return false;
  const task = bot.tasks?.find((candidate) => candidate.threadId === threadId);
  return (threadId === bot.threadId || task !== undefined) &&
    !isThreadArchived(task?.archivedAt) && !state.groups.some((room) => room.busyBotId === botId);
}

function bumpEpoch(map: Record<string, number>, id: string): Record<string, number> {
  return { ...map, [id]: (map[id] ?? 0) + 1 };
}

/** REST hydrate must not wipe in-flight profile patches. Overlay is the same
 * map SSE `bot` frames already apply; epoch keeps a local bot that changed
 * after the snapshot request started, even once the queue has drained. */
export function mergeHydrateBots(
  localBots: Bot[],
  serverBots: Bot[],
  overlays: Record<string, BotUpdatePatch>,
  localEpoch: Record<string, number>,
  epochAtFetch: Record<string, number>,
): Bot[] {
  const localById = new Map(localBots.map((bot) => [bot.id, bot]));
  return serverBots.map((serverBot) => {
    const overlay = overlays[serverBot.id] ?? {};
    const local = localById.get(serverBot.id);
    const started = epochAtFetch[serverBot.id] ?? 0;
    const now = localEpoch[serverBot.id] ?? 0;
    if (local && now > started) return applyBotPatch(local, overlay);
    return applyBotPatch(serverBot, overlay);
  });
}

export function mergeHydrateGroups(
  localGroups: Group[],
  serverGroups: Group[],
  localEpoch: Record<string, number>,
  epochAtFetch: Record<string, number>,
): Group[] {
  const localById = new Map(localGroups.map((group) => [group.id, group]));
  return serverGroups.map((serverGroup) => {
    const local = localById.get(serverGroup.id);
    const started = epochAtFetch[serverGroup.id] ?? 0;
    const now = localEpoch[serverGroup.id] ?? 0;
    if (local && now > started) return local;
    return serverGroup;
  });
}

function withMascotMotion(
  state: AppState,
  botId: string,
  kind: Exclude<BotMotion, "none">,
): AppState {
  return {
    ...state,
    mascotMotion: {
      botId,
      nonce: (state.mascotMotion?.nonce ?? 0) + 1,
      kind,
    },
  };
}

function patchCard(state: AppState, botId: string, messageId: string, patch: Partial<OptionCardData>): AppState {
  return updateBot(state, botId, (b) => ({
    ...b,
    messages: b.messages.map((m) =>
      m.id === messageId && m.card ? { ...m, card: { ...m.card, ...patch } } : m,
    ),
  }));
}

/** First-run quiz still sitting on this bot's thread. */
function openOnboardingCard(bot: Bot): Message | undefined {
  return bot.messages.find(
    (message) => message.kind === "options" && message.card && !message.card.requestId && !message.card.dismissed,
  );
}

function dismissOnboardingCard(state: AppState, botId: string): AppState {
  const bot = state.bots.find((candidate) => candidate.id === botId);
  const quiz = bot ? openOnboardingCard(bot) : undefined;
  return quiz ? patchCard(state, botId, quiz.id, { dismissed: true }) : state;
}

/** Sticky top-bar 502 from the attached-UI shim.  Clear it once the harness answers. */
export function isHarnessUnreachableError(message: string | null | undefined): boolean {
  return typeof message === "string" && /harness on port \d+ is not reachable/i.test(message);
}

/** Scrollback flags straight off a hydrate payload.  The server answers
 * `hasMore` per conversation whenever the request asked for a page; a full
 * response omits it, which reads as "nothing older to fetch". */
function hydratedHasMore(
  bots: Array<{ threadId: string; hasMore?: boolean }>,
  groups: Array<{ threadId: string; hasMore?: boolean }>,
): AppState["hasMore"] {
  const flags: AppState["hasMore"] = {};
  for (const conversation of [...bots, ...groups]) {
    if (conversation?.threadId) flags[conversation.threadId] = conversation.hasMore === true;
  }
  return flags;
}

/** Put an older page in front of what is already loaded, dropping anything
 * the client already holds.  A page can overlap the tail after an edit
 * rewrote ids, and a duplicated message would render twice and break the
 * parentId walk. */
export function prependEarlier(current: Message[], earlier: Message[]): Message[] {
  const known = new Set(current.map((message) => message.id));
  const fresh = earlier.filter((message) => !known.has(message.id));
  return fresh.length ? [...fresh, ...current] : current;
}

/** A copy of a string-keyed record without one key. */
function dropKey<T>(record: Record<string, T>, key: string) {
  const rest = { ...record };
  delete rest[key];
  return rest;
}

/** Apply a live frame to a browsed (non-active) thread's cached
 * transcript.  Returns the state unchanged when the thread was never
 * opened — an unopened thread costs no memory, and its page is fetched
 * whole when the reader first opens it. */
function appendToCachedTranscript(state: AppState, threadId: string, incoming: Message[]): AppState {
  const cached = state.threadTranscripts[threadId];
  if (!cached) return state;
  const known = new Set(cached.map((message) => message.id));
  const fresh = incoming.filter((message) => !known.has(message.id));
  if (!fresh.length) return state;
  return {
    ...state,
    threadTranscripts: { ...state.threadTranscripts, [threadId]: [...cached, ...fresh] },
  };
}

function patchCachedTranscript(state: AppState, threadId: string, message: Message): AppState {
  const cached = state.threadTranscripts[threadId];
  if (!cached?.some((candidate) => candidate.id === message.id)) return state;
  return {
    ...state,
    threadTranscripts: {
      ...state.threadTranscripts,
      [threadId]: cached.map((candidate) => (candidate.id === message.id ? message : candidate)),
    },
  };
}

/** Transcript to apply from a bot frame, or undefined to keep the current one.
 * A switch frame with messages always wins. A later snapshot for the same
 * thread replaces only when it shares no ids with the transcript on screen.
 * An empty snapshot is authoritative (the thread really is empty), and a
 * non-empty snapshot replaces an empty client transcript. Either length used
 * to return undefined, which left the previous conversation under the new
 * header after a `?messages=0` ack, or left the chat blank. */
function transcriptFromBotFrame(
  beforeMessages: Message[],
  incoming: Message[] | undefined,
  switchedThread: boolean,
): Message[] | undefined {
  if (!incoming) return undefined;
  if (switchedThread) return incoming;
  const currentIds = new Set(beforeMessages.map((message) => message.id));
  return incoming.every((message) => !currentIds.has(message.id)) ? incoming : undefined;
}

function ownsRetainedThread(state: AppState, botId: string, threadId: string): boolean {
  const bot = state.bots.find((candidate) => candidate.id === botId);
  return Boolean(bot && bot.threadId !== threadId && bot.tasks?.some((task) => task.threadId === threadId));
}

export function reducer(state: AppState, action: Action): AppState {
  switch (action.type) {
    case "hydrate": {
      const known = (id: string) => action.bots.some((b) => b.id === id) || action.groups.some((g) => g.id === id);
      const selectedId =
        state.selectedId && known(state.selectedId) ? state.selectedId : (action.bots[0]?.id ?? "");
      // A pin belongs to the selection.  Falling through to another bot must
      // not keep showing the previous thread.
      const viewedThreadId = selectedId === state.selectedId ? state.viewedThreadId : null;
      return {
        ...state,
        bots: mergeHydrateBots(
          state.bots,
          action.bots,
          action.overlays ?? {},
          state.botEpoch,
          action.botEpochAtFetch ?? {},
        ),
        groups: mergeHydrateGroups(
          state.groups,
          action.groups,
          state.groupEpoch,
          action.groupEpochAtFetch ?? {},
        ),
        computerControl: action.computerControl,
        selectedId,
        viewedThreadId,
        error: isHarnessUnreachableError(state.error) ? null : state.error,
        // a fresh hydrate replaces the whole picture, scrollback included:
        // carrying the old flags over would leave a pill promising a page
        // for a thread the server just sent in full
        hasMore: hydratedHasMore(action.bots, action.groups),
        loadingEarlier: {},
        // A hydrate replaces every active transcript from the server;
        // cached browsed pages may have missed frames while away, so
        // they are refetched on next view instead of trusted.
        threadTranscripts: {},
        loadingThread: {},
        threadTranscriptErrors: {},
      };
    }
    // an effect-only action: the wrapper fetches, and `earlierLoaded` lands
    // the page.  Listed so the reducer stays exhaustive.
    case "loadEarlier":
      return state;
    case "earlierLoading":
      return { ...state, loadingEarlier: { ...state.loadingEarlier, [action.threadId]: true } };
    case "earlierLoaded": {
      const loadingEarlier = { ...state.loadingEarlier };
      delete loadingEarlier[action.threadId];
      const hasMore = { ...state.hasMore, [action.threadId]: action.hasMore };
      if (!action.messages.length) return { ...state, loadingEarlier, hasMore };
      const cached = state.threadTranscripts[action.threadId];
      return {
        ...state,
        loadingEarlier,
        hasMore,
        threadTranscripts: cached
          ? { ...state.threadTranscripts, [action.threadId]: prependEarlier(cached, action.messages) }
          : state.threadTranscripts,
        bots: state.bots.map((bot) =>
          bot.threadId === action.threadId
            ? { ...bot, messages: prependEarlier(bot.messages, action.messages) }
            : bot,
        ),
        groups: state.groups.map((group) =>
          group.threadId === action.threadId
            ? { ...group, messages: prependEarlier(group.messages, action.messages) }
            : group,
        ),
      };
    }
    case "viewThread": {
      const bot = state.bots.find((candidate) => candidate.id === action.botId);
      if (!bot) return state;
      // Viewing is passive: it moves only the pin, never bot.threadId,
      // so the running turn keeps its execution target.  A null (or the
      // active thread itself) simply drops the pin.
      if (!action.threadId || action.threadId === bot.threadId) {
        return state.viewedThreadId === null ? state : { ...state, viewedThreadId: null };
      }
      if (!(bot.tasks ?? []).some((task) => task.threadId === action.threadId)) return state;
      const needsFetch = !state.threadTranscripts[action.threadId];
      // Reopening a thread that failed before is an explicit retry: drop
      // its recorded failure so the page below fetches again on purpose.
      const threadTranscriptErrors = { ...state.threadTranscriptErrors };
      delete threadTranscriptErrors[action.threadId];
      return {
        ...state,
        viewedThreadId: action.threadId,
        loadingThread: needsFetch
          ? { ...state.loadingThread, [action.threadId]: true }
          : state.loadingThread,
        threadTranscriptErrors,
      };
    }
    case "threadTranscriptLoaded": {
      const loadingThread = { ...state.loadingThread };
      delete loadingThread[action.threadId];
      if (!ownsRetainedThread(state, action.botId, action.threadId)) return { ...state, loadingThread };
      // Frames that landed in the cache while the page was in flight are
      // newer than anything the page holds; keep them after the page.
      const existing = state.threadTranscripts[action.threadId];
      let messages = action.messages;
      if (existing?.length) {
        const known = new Set(messages.map((message) => message.id));
        const extras = existing.filter((message) => !known.has(message.id));
        if (extras.length) messages = [...messages, ...extras];
      }
      return {
        ...state,
        loadingThread,
        hasMore: { ...state.hasMore, [action.threadId]: action.hasMore },
        threadTranscripts: { ...state.threadTranscripts, [action.threadId]: messages },
      };
    }
    case "threadTranscriptFailed": {
      if (!state.loadingThread[action.threadId]) return state;
      const loadingThread = { ...state.loadingThread };
      delete loadingThread[action.threadId];
      if (!ownsRetainedThread(state, action.botId, action.threadId)) return { ...state, loadingThread };
      return {
        ...state,
        loadingThread,
        threadTranscriptErrors: {
          ...state.threadTranscriptErrors,
          [action.threadId]: action.error ?? "Could not load this thread.",
        },
      };
    }
    case "retainedThreadLoadsCancelled":
      return { ...state, loadingThread: {} };
    case "showRoutines":
      return {
        ...state,
        activeView: "routines",
        selectedRoutineId: action.routineId ?? null,
        settingsOpen: false,
        computerOpen: false,
        inspectorOpen: false,
        appSettingsOpen: false,
        pluginsOpen: false,
      };
    case "showTeamMap":
      return {
        ...state,
        activeView: "team-map",
        settingsOpen: false,
        computerOpen: false,
        inspectorOpen: false,
        appSettingsOpen: false,
        pluginsOpen: false,
      };
    case "showSkillRecorder":
      if (!skillRecorderEnabled(state.config)) return state;
      return {
        ...state,
        activeView: "skill-recorder",
        settingsOpen: false,
        computerOpen: false,
        inspectorOpen: false,
        appSettingsOpen: false,
        pluginsOpen: false,
      };
    case "routinesHydrated":
      return { ...state, routines: action.routines, routineRuns: action.runs };
    case "routinePatched": {
      const exists = state.routines.some((routine) => routine.id === action.routine.id);
      return {
        ...state,
        routines: exists
          ? state.routines.map((routine) => (routine.id === action.routine.id ? action.routine : routine))
          : [action.routine, ...state.routines],
      };
    }
    case "routineDeleted":
      return { ...state, routines: state.routines.filter((routine) => routine.id !== action.routineId) };
    case "routineRunPatched": {
      const exists = state.routineRuns.some((run) => run.id === action.run.id);
      const runs = exists
        ? state.routineRuns.map((run) => (run.id === action.run.id ? action.run : run))
        : [action.run, ...state.routineRuns];
      return { ...state, routineRuns: runs.sort((a, b) => b.scheduledFor - a.scheduledFor) };
    }
    case "webhooksHydrated":
      return { ...state, webhooks: action.webhooks, webhookAttempts: action.attempts, webhookIngress: action.ingress };
    case "webhookPatched": {
      const exists = state.webhooks.some((webhook) => webhook.id === action.webhook.id);
      return {
        ...state,
        webhooks: exists
          ? state.webhooks.map((webhook) => (webhook.id === action.webhook.id ? action.webhook : webhook))
          : [action.webhook, ...state.webhooks],
      };
    }
    case "webhookDeleted":
      return {
        ...state,
        webhooks: state.webhooks.filter((webhook) => webhook.id !== action.webhookId),
        webhookAttempts: state.webhookAttempts.filter((attempt) => attempt.webhookId !== action.webhookId),
      };
    case "resourceTriggersHydrated":
      return { ...state, resourceTriggers: action.triggers };
    case "jobsHydrated": {
      const jobsByThread: AppState["jobsByThread"] = {};
      for (const job of action.jobs) (jobsByThread[job.threadId] ??= []).push(job);
      return { ...state, jobsByThread };
    }
    case "jobsFrame":
      return { ...state, jobsByThread: { ...state.jobsByThread, [action.threadId]: action.jobs } };
    case "resourceTriggerPatched": {
      const exists = state.resourceTriggers.some((trigger) => trigger.id === action.trigger.id);
      return {
        ...state,
        resourceTriggers: exists
          ? state.resourceTriggers.map((trigger) => (trigger.id === action.trigger.id ? action.trigger : trigger))
          : [action.trigger, ...state.resourceTriggers],
      };
    }
    case "resourceTriggerDeleted":
      return { ...state, resourceTriggers: state.resourceTriggers.filter((trigger) => trigger.id !== action.triggerId) };
    case "webhookAttempted": {
      const attempts = state.webhookAttempts.some((attempt) => attempt.id === action.attempt.id)
        ? state.webhookAttempts.map((attempt) => attempt.id === action.attempt.id ? action.attempt : attempt)
        : [...state.webhookAttempts, action.attempt];
      return { ...state, webhookAttempts: attempts.slice(-2_000) };
    }
    case "groupPatched": {
      const exists = state.groups.some((g) => g.id === action.group.id);
      const groups = exists
        ? state.groups.map((g) => {
            if (g.id !== action.group.id) return g;
            const switched = action.group.threadId !== undefined && action.group.threadId !== g.threadId;
            return {
              ...g,
              ...action.group,
              pinnedMessageId: action.group.pinnedMessageId === undefined && !switched
                ? g.pinnedMessageId : action.group.pinnedMessageId,
              messages: action.group.messages ?? (switched ? [] : g.messages),
            };
          })
        : [{ ...(action.group as Group), messages: action.group.messages ?? [] }, ...state.groups];
      return { ...state, groups };
    }
    case "groupDeleted": {
      const groups = state.groups.filter((g) => g.id !== action.groupId);
      const selectedId = state.selectedId === action.groupId ? (state.bots[0]?.id ?? "") : state.selectedId;
      const viewedThreadId = selectedId === state.selectedId ? state.viewedThreadId : null;
      return { ...state, groups, selectedId, viewedThreadId };
    }
    case "instances": {
      // Every response carries the server's describedAt; drop one older than
      // what is already shown.  A payload without one (an older server) is
      // applied as before.
      const at = typeof action.describedAt === "number" ? action.describedAt : undefined;
      if (at !== undefined && at < state.instancesDescribedAt) return state;
      return { ...state, instances: action.instances, instancesDescribedAt: at ?? state.instancesDescribedAt };
    }
    case "instancesOrderReset":
      return state.instancesDescribedAt === 0 ? state : { ...state, instancesDescribedAt: 0 };
    case "configStatus":
      return {
        ...state,
        config: action.config,
        taskCreationBotId: allowsMultipleBotThreads(getConversationMode(action.config))
          ? state.taskCreationBotId : null,
        activeView:
          state.activeView === "skill-recorder" && !skillRecorderEnabled(action.config)
            ? "chat"
            : state.activeView,
      };
    case "connectedApps":
      return { ...state, connectedApps: action.inventory };
    case "select": {
      if (state.groups.some((g) => g.id === action.id)) {
        const wasUnread = state.groups.find((g) => g.id === action.id)?.unread;
        return {
          ...state,
          activeView: "chat",
          selectedId: action.id,
          selectionNonce: state.selectionNonce + 1,
          // A group is not the bot the pin belongs to.  Leaving it set would
          // show the next bot the previous thread.
          viewedThreadId: null,
          groups: state.groups.map((g) => (g.id === action.id ? { ...g, unread: false } : g)),
          groupEpoch: wasUnread ? bumpEpoch(state.groupEpoch, action.id) : state.groupEpoch,
        };
      }
      const wasUnread = state.bots.find((b) => b.id === action.id)?.unread;
      const next = updateBot(
        withMascotMotion({ ...state, activeView: "chat", selectedId: action.id, selectionNonce: state.selectionNonce + 1, viewedThreadId: action.viewedThreadId ?? null }, action.id, "switch"),
        action.id,
        (b) => ({ ...b, unread: false }),
      );
      return wasUnread ? { ...next, botEpoch: bumpEpoch(next.botEpoch, action.id) } : next;
    }
    // optimistic card settle; the server's message.patch confirms it later
    case "answerCard": {
      const bot = state.bots.find((candidate) => candidate.id === action.botId);
      const card = bot?.messages.find((message) => message.id === action.messageId)?.card;
      return withMascotMotion(
        patchCard(state, action.botId, action.messageId, {
          answered: action.answer,
          // talking past the first-run quiz hides it; live asks stay until resolved
          ...(card?.requestId ? {} : { dismissed: true }),
        }),
        action.botId,
        "working",
      );
    }
    case "dismissCard":
      return patchCard(state, action.botId, action.messageId, { dismissed: true });
    case "decideRequest":
    case "approveAllRequests":
      return state; // the server's request.resolved patch settles the card
    case "botAdded": {
      // An HTTP create/import response and a second fold of the same bot can
      // both dispatch. Selecting a *different* bot must not inherit the
      // previous chat's pin; re-folding the bot already on screen is not a
      // selection change and must leave that pin alone.
      const viewedThreadId = action.bot.id === state.selectedId ? state.viewedThreadId : null;
      return withMascotMotion({
        ...state,
        bots: [action.bot, ...state.bots.filter((bot) => bot.id !== action.bot.id)],
        activeView: "chat",
        selectedId: action.bot.id,
        // Same rule as the pin above: the new bot counts as a pick, a second
        // fold of the bot already on screen does not.
        selectionNonce: action.bot.id === state.selectedId ? state.selectionNonce : state.selectionNonce + 1,
        viewedThreadId,
      }, action.bot.id, "arrive");
    }
    case "deleteBot": {
      const bots = state.bots.filter((b) => b.id !== action.botId);
      const selectedId =
        state.selectedId === action.botId ? (bots.find((b) => !b.hidden)?.id ?? bots[0]?.id ?? "") : state.selectedId;
      // A thread pin onto the deleted bot's thread would dangle — and even
      // without a deletion, the pin belongs to the old selection.
      const viewedThreadId = state.selectedId === action.botId ? null : state.viewedThreadId;
      return { ...state, bots, selectedId, viewedThreadId };
    }
    case "markUnread": {
      const next = updateBot(withMascotMotion(state, action.botId, "surprise"), action.botId, (b) => ({ ...b, unread: true }));
      return { ...next, botEpoch: bumpEpoch(next.botEpoch, action.botId) };
    }
    case "botPatched": {
      const before = state.bots.find((b) => b.id === action.bot.id);
      // Bot frames are complete except for their transcript. An unknown one
      // was created by another client (the phone, another app window, or a
      // team import), so add it now; the following message frames will fill
      // its greeting without waiting for a full-page hydration.
      if (!before) {
        return {
          ...state,
          bots: [{ ...action.bot, messages: action.bot.messages ?? [] }, ...state.bots],
        };
      }
      const kind =
        action.bot.unread && !before?.unread
          ? "surprise"
          : action.bot.busy === true && !before?.busy
            ? "working"
            : action.bot.busy === false && before?.busy
              ? "celebrate"
              : null;
      const animated = kind ? withMascotMotion(state, action.bot.id, kind) : state;
      const next = action.bot.chiefOfStaff
        ? {
            ...animated,
            bots: animated.bots.map((b) =>
              b.id === action.bot.id || (b.section?.trim() || "") !== (action.bot.section?.trim() || "")
                ? b
                : { ...b, chiefOfStaff: false },
            ),
          }
        : animated;
      const switchedThread =
        typeof action.bot.threadId === "string" && action.bot.threadId !== before.threadId;
      const incomingMessages = Array.isArray(action.bot.messages) ? action.bot.messages : undefined;
      // Ordinary bot patches omit messages and must preserve the current
      // transcript. A task switch's full bot event carries the new transcript.
      // The pre-send ack (`?messages=0`) advances threadId and keeps the
      // previous transcript until that snapshot arrives on the same thread id,
      // including when the snapshot is empty. It replaces when it shares no
      // ids with what is on screen. A same-thread snapshot that overlaps
      // current ids does not.
      const replacement = transcriptFromBotFrame(before.messages, incomingMessages, switchedThread);
      const patched = updateBot(next, action.bot.id, (b) => ({
        ...b,
        ...action.bot,
        messages: replacement ?? b.messages,
      }));
      // A thread that just became active stops receiving frames into the
      // cache — new messages land on the bot — so a browsed page cached
      // earlier is stale from here on, as is a recorded load failure.
      // (Same invalidation as taskSwitched above.)
      // switchedThread already implies threadId is a string (see above).
      if (
        !switchedThread
        || (patched.threadTranscripts[action.bot.threadId] === undefined
          && patched.threadTranscriptErrors[action.bot.threadId] === undefined)
      ) {
        return patched;
      }
      return {
        ...patched,
        threadTranscripts: dropKey(patched.threadTranscripts, action.bot.threadId),
        threadTranscriptErrors: dropKey(patched.threadTranscriptErrors, action.bot.threadId),
      };
    }
    case "messageAdded": {
      const bot = state.bots.find((b) => b.threadId === action.threadId);
      if (!bot) {
        // room thread — plain linear append, no branching/mascot machinery
        const group = state.groups.find((g) => g.threadId === action.threadId);
        // A browsed non-active thread keeps receiving frames into its
        // cache; the active thread's transcript is not touched.
        if (!group) return appendToCachedTranscript(state, action.threadId, [action.message]);
        if (group.messages.some((m) => m.id === action.message.id)) return state;
        return {
          ...state,
          groups: state.groups.map((g) =>
            g.id === group.id ? { ...g, messages: [...g.messages, action.message] } : g,
          ),
        };
      }
      // every server-side append chains onto (and becomes) the active leaf
      const next = updateBot(state, bot.id, (b) => {
        // An edit's fork (or any message) can reach the client twice — once
        // as the POST response, once as the canonical SSE frame — in either
        // order, and a reconnect can redeliver an already-known message
        // too. Reverting the active leaf back to a repeat would hide a
        // newer reply that already won that race and became the active
        // leaf; a duplicate must be a no-op (upstream OpenMausBot #1387).
        if (b.messages.some((m) => m.id === action.message.id)) {
          return b;
        }
        let messages = [...b.messages, action.message];
        // base64 screen frames are big; a long computer-use session would
        // grow memory without bound. Keep the newest few frames' pixels and
        // strip the rest (the message row survives as a placeholder).
        if (action.message.kind === "screen") {
          const withPng = messages.filter((m) => m.kind === "screen" && m.png);
          const excess = withPng.length - MAX_KEPT_SCREEN_FRAMES;
          if (excess > 0) {
            const dropIds = new Set(withPng.slice(0, excess).map((m) => m.id));
            messages = messages.map((m) => (dropIds.has(m.id) ? { ...m, png: undefined } : m));
          }
        }
        return { ...b, messages, activeLeafId: action.message.id };
      });
      const motion =
        action.message.kind === "options"
          ? "thinking"
          : action.message.kind === "activity"
            ? action.message.tool?.ok === false
              ? "failure"
              : action.message.tool?.ok === true
                ? "success"
                : "working"
            : action.message.role === "bot" && action.message.kind === "text"
              ? "blink"
              : null;
      const animated = motion ? withMascotMotion(next, bot.id, motion) : next;
      return animated;
    }
    case "messagesAdded": {
      // A bulk copy — a merge folding one conversation into another — writes
      // a whole transcript at once, so it arrives in one piece instead of
      // thousands of single-message frames.
      //
      // The frame belongs to a CONVERSATION, and the bot that shows it is
      // the one whose active thread it is.  A merge can land in a
      // background conversation — a single pair folded while another one is
      // open — and that frame is not the conversation on screen, so it is
      // not painted into it: the reader would see one conversation's words
      // under another conversation's title.  The conversation that was
      // merged into gets its own page when the bot moves to it.
      const bot = state.bots.find((b) => b.threadId === action.threadId);
      if (!bot) {
        const group = state.groups.find((g) => g.threadId === action.threadId);
        if (!group) return appendToCachedTranscript(state, action.threadId, action.messages);
        const known = new Set(group.messages.map((m) => m.id));
        const fresh = action.messages.filter((m) => !known.has(m.id));
        if (fresh.length === 0) return state;
        return {
          ...state,
          groups: state.groups.map((g) =>
            g.id === group.id ? { ...g, messages: [...g.messages, ...fresh] } : g,
          ),
        };
      }
      const known = new Set(bot.messages.map((m) => m.id));
      const fresh = action.messages.filter((m) => !known.has(m.id));
      if (fresh.length === 0) return state;
      return updateBot(state, bot.id, (b) => {
        let messages = [...b.messages, ...fresh];
        // base64 screen frames are big; a long computer-use session would
        // grow memory without bound. Keep the newest few frames' pixels and
        // strip the rest (the message row survives as a placeholder).
        const withPng = messages.filter((m) => m.kind === "screen" && m.png);
        const excess = withPng.length - MAX_KEPT_SCREEN_FRAMES;
        if (excess > 0) {
          const dropIds = new Set(withPng.slice(0, excess).map((m) => m.id));
          messages = messages.map((m) => (dropIds.has(m.id) ? { ...m, png: undefined } : m));
        }
        return { ...b, messages, activeLeafId: messages.at(-1)?.id ?? b.activeLeafId };
      });
    }
    case "messagePatched": {
      const bot = state.bots.find((b) => b.threadId === action.threadId);
      if (!bot) {
        const group = state.groups.find((g) => g.threadId === action.threadId);
        if (!group) return patchCachedTranscript(state, action.threadId, action.message);
        return {
          ...state,
          groups: state.groups.map((g) =>
            g.id === group.id
              ? { ...g, messages: g.messages.map((m) => (m.id === action.message.id ? action.message : m)) }
              : g,
          ),
        };
      }
      const motion =
        action.message.kind === "activity"
          ? action.message.tool?.ok === false
            ? "failure"
            : action.message.tool?.ok === true
              ? "success"
              : "working"
          : null;
      const next = motion ? withMascotMotion(state, bot.id, motion) : state;
      return updateBot(next, bot.id, (b) => ({
        ...b,
        messages: b.messages.map((m) => (m.id === action.message.id ? action.message : m)),
      }));
    }
    case "screenFrame":
      return {
        ...withMascotMotion(state, action.botId, "success"),
        screens: { ...state.screens, [action.botId]: { png: action.png, mime: action.mime } },
        provisioning: { ...state.provisioning, [action.botId]: false },
      };
    case "provisioning":
      return {
        ...(action.on ? withMascotMotion(state, action.botId, "launch") : state),
        provisioning: { ...state.provisioning, [action.botId]: action.on },
      };
    case "computerControl":
      return {
        ...state,
        computerControl: {
          ...state.computerControl,
          [action.botId]: { held: action.held, helpReason: action.helpReason },
        },
      };
    case "setModel": {
      const next = updateBot(state, action.botId, (b) => ({ ...b, modelSelection: action.selection }));
      return { ...next, botEpoch: bumpEpoch(next.botEpoch, action.botId) };
    }
    case "connected":
      return {
        ...state,
        connected: action.value,
        // A 502 from the UI shim sticks in `error` even after the always-on
        // harness answers again.  SSE open (or a later hydrate) is proof
        // the banner is stale.
        error: action.value && isHarnessUnreachableError(state.error) ? null : state.error,
      };
    case "hydrationStarted":
      return { ...state, hydration: { status: "loading", error: null, retryAt: null } };
    case "hydrationReady":
      return { ...state, hydration: { status: "ready", error: null, retryAt: null } };
    case "hydrationFailed":
      return {
        ...state,
        hydration: { status: "failed", error: action.message, retryAt: action.retryAt },
      };
    case "error":
      return {
        ...(action.message && state.selectedId
          ? withMascotMotion(state, state.selectedId, "alert")
          : state),
        error: action.message,
      };
    // bot settings, the computer panel, and app settings share the right slot
    case "toggleSettings": {
      const open = action.open ?? !state.settingsOpen;
      return {
        ...state,
        settingsOpen: open,
        computerOpen: open ? false : state.computerOpen,
        inspectorOpen: open ? false : state.inspectorOpen,
        appSettingsOpen: open ? false : state.appSettingsOpen,
        pluginsManagerOpen: open ? false : state.pluginsManagerOpen,
      };
    }
    case "togglePlugins":
      return { ...state, pluginsOpen: action.open ?? !state.pluginsOpen };
    case "togglePluginsManager": {
      const open = action.open ?? !state.pluginsManagerOpen;
      return {
        ...state,
        pluginsManagerOpen: open,
        pluginsOpen: open ? false : state.pluginsOpen,
        settingsOpen: open ? false : state.settingsOpen,
        appSettingsOpen: open ? false : state.appSettingsOpen,
        computerOpen: open ? false : state.computerOpen,
        inspectorOpen: open ? false : state.inspectorOpen,
      };
    }
    case "focusMessage":
      return {
        ...state,
        focusMessage: {
          threadId: action.threadId,
          messageId: action.messageId,
          nonce: (state.focusMessage?.nonce ?? 0) + 1,
          consumed: false,
        },
      };
    case "focusMessageConsumed":
      if (!state.focusMessage || state.focusMessage.nonce !== action.nonce) return state;
      return { ...state, focusMessage: { ...state.focusMessage, consumed: true } };
    case "toggleComputer": {
      const open = action.open ?? !state.computerOpen;
      return {
        ...state,
        computerOpen: open,
        settingsOpen: open ? false : state.settingsOpen,
        inspectorOpen: open ? false : state.inspectorOpen,
        appSettingsOpen: open ? false : state.appSettingsOpen,
        pluginsManagerOpen: open ? false : state.pluginsManagerOpen,
      };
    }
    case "toggleInspector": {
      const open = action.open ?? !state.inspectorOpen;
      return {
        ...state,
        inspectorOpen: open,
        settingsOpen: open ? false : state.settingsOpen,
        computerOpen: open ? false : state.computerOpen,
        appSettingsOpen: open ? false : state.appSettingsOpen,
        pluginsManagerOpen: open ? false : state.pluginsManagerOpen,
      };
    }
    case "toggleAppSettings": {
      const open = action.open ?? !state.appSettingsOpen;
      return {
        ...state,
        appSettingsOpen: open,
        appSettingsSection: action.section ?? state.appSettingsSection,
        settingsOpen: open ? false : state.settingsOpen,
        computerOpen: open ? false : state.computerOpen,
        inspectorOpen: open ? false : state.inspectorOpen,
        pluginsOpen: open ? false : state.pluginsOpen,
        pluginsManagerOpen: open ? false : state.pluginsManagerOpen,
      };
    }
    case "updateBot": {
      const mascotChanged =
        Object.prototype.hasOwnProperty.call(action.patch, "color") ||
        Object.prototype.hasOwnProperty.call(action.patch, "mascotExpression");
      const animated = mascotChanged
        ? withMascotMotion(state, action.botId, "customize")
        : state;
      const target = animated.bots.find((bot) => bot.id === action.botId);
      const chiefSection = (action.patch.section ?? target?.section)?.trim() || "";
      const next = action.patch.chiefOfStaff
        ? {
            ...animated,
            bots: animated.bots.map((b) =>
              b.id === action.botId || (b.section?.trim() || "") !== chiefSection
                ? b
                : { ...b, chiefOfStaff: false },
            ),
          }
        : animated;
      const patched = updateBot(next, action.botId, (b) => applyBotPatch(b, action.patch));
      return { ...patched, botEpoch: bumpEpoch(patched.botEpoch, action.botId) };
    }
    case "threadActive": {
      const bot = state.bots.find((b) => b.threadId === action.threadId);
      if (!bot) return state;
      return updateBot(state, bot.id, (b) => ({
        ...b,
        activeLeafId: action.activeLeafId,
      }));
    }
    // optimistic leaf move; the server's thread frame confirms it later
    case "switchBranch": {
      const bot = state.bots.find((b) => b.id === action.botId);
      if (!bot) return state;
      let cur = action.messageId;
      for (;;) {
        const children = bot.messages.filter((m) => m.parentId === cur);
        if (!children.length) break;
        cur = children.reduce((a, b) => (b.at >= a.at ? b : a)).id;
      }
      return updateBot(state, action.botId, (b) => ({ ...b, activeLeafId: cur }));
    }
    // optimistic room edits; the server's group frame confirms them later
    case "patchGroup":
      return {
        ...state,
        groups: state.groups.map((g) => (g.id === action.groupId ? { ...g, ...action.patch } : g)),
        groupEpoch: bumpEpoch(state.groupEpoch, action.groupId),
      };
    case "toggleReaction": {
      const toggle = (m: Message): Message => {
        if (m.id !== action.messageId) return m;
        const reactions = m.reactions ?? [];
        const at = reactions.findIndex((r) => r.emoji === action.emoji && r.by === "user");
        const next = at >= 0 ? reactions.filter((_, i) => i !== at) : [...reactions, { emoji: action.emoji, by: "user" }];
        return { ...m, reactions: next.length ? next : undefined };
      };
      return {
        ...state,
        bots: state.bots.map((b) =>
          b.threadId === action.threadId ? { ...b, messages: b.messages.map(toggle) } : b,
        ),
        groups: state.groups.map((g) =>
          g.threadId === action.threadId ? { ...g, messages: g.messages.map(toggle) } : g,
        ),
      };
    }
    // handled entirely by the async wrapper
    case "pendingQueued": {
      if (state.consumedQueueIds[action.queueId]) {
        const consumedQueueIds = { ...state.consumedQueueIds };
        delete consumedQueueIds[action.queueId];
        return { ...state, consumedQueueIds };
      }
      const prev = state.pendingQueued[action.threadId] ?? [];
      if (prev.some((entry) => entry.queueId === action.queueId)) return state;
      return {
        ...state,
        pendingQueued: {
          ...state.pendingQueued,
          [action.threadId]: [
            ...prev,
            {
              queueId: action.queueId,
              text: action.text,
              rawText: action.rawText,
              reply: action.reply,
              attachments: action.attachments ?? [],
              // Stamp once at remember-time; ChatView must not remint Date.now().
              at: action.at ?? Date.now(),
            },
          ],
        },
      };
    }
    case "consumePendingQueued": {
      const prev = state.pendingQueued[action.threadId] ?? [];
      const at = prev.findIndex((entry) => entry.queueId === action.queueId);
      if (at < 0) {
        return {
          ...state,
          consumedQueueIds: rememberConsumedQueueId(state.consumedQueueIds, action.queueId),
        };
      }
      const rest = prev.filter((_, i) => i !== at);
      const pendingQueued = { ...state.pendingQueued };
      if (rest.length) pendingQueued[action.threadId] = rest;
      else delete pendingQueued[action.threadId];
      return { ...state, pendingQueued };
    }
    case "cancelQueued": {
      const bot = state.bots.find((candidate) => candidate.id === action.botId);
      if (!bot) return state;
      const prev = state.pendingQueued[bot.threadId] ?? [];
      const rest = prev.filter((entry) => entry.queueId !== action.queueId);
      if (rest.length === prev.length) return state;
      const pendingQueued = { ...state.pendingQueued };
      if (rest.length) pendingQueued[bot.threadId] = rest;
      else delete pendingQueued[bot.threadId];
      return { ...state, pendingQueued };
    }
    case "send":
      return withMascotMotion(dismissOnboardingCard(state, action.botId), action.botId, "working");
    case "editMessage":
      return withMascotMotion(state, action.botId, "working");
    case "requestNewTask": {
      if (!allowsMultipleBotThreads(getConversationMode(state.config))) return state;
      const bot = state.bots.find((entry) => entry.id === action.botId);
      if (!bot || bot.busy || eligibleTaskApps(bot.id, state.groups).length === 0) return state;
      return { ...state, taskCreationBotId: bot.id };
    }
    case "cancelNewTask":
    case "newTask":
      return { ...state, taskCreationBotId: null };
    case "switchTask":
    case "archiveTask":
    case "deleteTask":
    case "newGroupTask":
    case "switchGroupTask":
    case "deleteGroupTask":
    case "setGroupMessagePin":
      return state;
    case "renameTask":
      return updateBot(state, action.botId, (bot) => ({
        ...bot,
        tasks: (bot.tasks ?? []).map((task) =>
          task.threadId === action.threadId ? { ...task, title: action.title } : task,
        ),
      }));
    // Paint the snooze at once.  The harness answers with the same state and
    // an SSE frame overwrites this, but a row that only dims a round trip
    // later reads as a menu that did nothing.
    case "snoozeTask":
      return updateBot(state, action.botId, (bot) => ({
        ...bot,
        tasks: (bot.tasks ?? []).map((task) => {
          if (task.threadId !== action.threadId) return task;
          const { snoozedUntil: _asleep, ...awake } = task;
          return action.snoozedUntil === null ? awake : { ...task, snoozedUntil: action.snoozedUntil };
        }),
      }));
    case "taskArchiveConfirmed": {
      const task = state.bots.find((bot) => bot.id === action.botId)?.tasks?.find((entry) => entry.threadId === action.threadId);
      if (task?.supportsThreadArchive !== true || task.archivedAt === action.archivedAt || task.archivedAt !== action.previousArchivedAt) return state;
      const next = updateBot(state, action.botId, (bot) => ({
        ...bot,
        tasks: (bot.tasks ?? []).map((entry) => {
          if (entry.threadId !== action.threadId) return entry;
          const { archivedAt: _archivedAt, ...restored } = entry;
          return action.archivedAt === undefined ? restored : { ...restored, archivedAt: action.archivedAt };
        }),
      }));
      return { ...next, botEpoch: bumpEpoch(next.botEpoch, action.botId) };
    }
    case "renameGroupTask":
      return {
        ...state,
        groups: state.groups.map((group) =>
          group.id === action.groupId
            ? {
                ...group,
                tasks: (group.tasks ?? []).map((task) =>
                  task.threadId === action.threadId ? { ...task, title: action.title } : task,
                ),
              }
            : group,
        ),
      };
    case "moveGroupTask": {
      const moving = (state.groups.find((group) => group.id === action.groupId)?.tasks ?? []).find(
        (task) => task.threadId === action.threadId,
      );
      // A channel keeps its last conversation, and the server enforces that
      // too; refusing here keeps the sidebar honest if the drop is illegal.
      const source = state.groups.find((group) => group.id === action.groupId);
      if (!moving || !source || (source.tasks ?? []).length < 2) return state;
      if (moving.workspaceContext && moving.workspaceContext.appRef.id !== action.toGroupId) return state;
      return {
        ...state,
        groups: state.groups.map((group) => {
          if (group.id === action.groupId) {
            const remaining = (group.tasks ?? []).filter(
              (task) => task.threadId !== action.threadId,
            );
            return {
              ...group,
              tasks: remaining,
              // The channel was showing the one that left, so show the next.
              threadId: group.threadId === action.threadId ? remaining[0]!.threadId : group.threadId,
            };
          }
          if (group.id === action.toGroupId) {
            return { ...group, tasks: [moving, ...(group.tasks ?? [])] };
          }
          return group;
        }),
      };
    }
    case "moveGroupTaskToBot": {
      const source = state.groups.find((group) => group.id === action.groupId);
      const moving = (source?.tasks ?? []).find((task) => task.threadId === action.threadId);
      if (!moving || !source || (source.tasks ?? []).length < 2) return state;
      return {
        ...state,
        groups: state.groups.map((group) => {
          if (group.id !== action.groupId) return group;
          const remaining = (group.tasks ?? []).filter((task) => task.threadId !== action.threadId);
          return {
            ...group,
            tasks: remaining,
            threadId: group.threadId === action.threadId ? remaining[0]!.threadId : group.threadId,
          };
        }),
        bots: state.bots.map((bot) =>
          bot.id === action.botId
            ? {
                ...bot,
                tasks: [
                  { threadId: moving.threadId, title: moving.title, createdAt: moving.createdAt, cwd: moving.pinnedCwd, workspaceContext: moving.workspaceContext },
                  ...(bot.tasks ?? []),
                ],
              }
            : bot,
        ),
      };
    }
    case "mergeTasks": {
      const source = state.bots.find((bot) => bot.id === action.botId);
      if (!source || action.threadId === action.intoThreadId || (source.tasks ?? []).length < 2) return state;
      const from = source.tasks?.find((task) => task.threadId === action.threadId);
      const into = source.tasks?.find((task) => task.threadId === action.intoThreadId);
      if (!taskWorkspaceContextsMatch(from?.workspaceContext, into?.workspaceContext)) return state;
      const remaining = (source.tasks ?? []).filter((task) => task.threadId !== action.threadId);
      if (remaining.length === (source.tasks ?? []).length) return state;
      if (!remaining.some((task) => task.threadId === action.intoThreadId)) return state;
      return {
        ...state,
        bots: state.bots.map((bot) =>
          bot.id === action.botId
            ? {
                ...bot,
                tasks: remaining,
                threadId: bot.threadId === action.threadId ? action.intoThreadId : bot.threadId,
              }
            : bot,
        ),
      };
    }
    case "mergeAllBotTasks": {
      const source = state.bots.find((bot) => bot.id === action.botId);
      if (!source) return state;
      const into = (source.tasks ?? []).find((task) => task.threadId === action.intoThreadId);
      if (!into) return state;
      // A conversation bound to a different App cannot merge, so it stays:
      // the server skips it and names it, and the roster agrees with that
      // instead of briefly hiding a conversation that is still there.
      const remaining = (source.tasks ?? []).filter(
        (task) => task.threadId === action.intoThreadId
          || !taskWorkspaceContextsMatch(task.workspaceContext, into.workspaceContext),
      );
      if (remaining.length === (source.tasks ?? []).length) return state;
      // The bot keeps one conversation after the merge, and it is the one the
      // person chose, so the roster and the open chat agree immediately.
      return {
        ...state,
        bots: state.bots.map((bot) => {
          if (bot.id !== action.botId) return bot;
          const next: Bot = { ...bot, tasks: remaining, threadId: action.intoThreadId };
          // The transcript on screen belongs to the conversation the bot was
          // showing.  A merge moves the bot to another conversation, so the
          // old transcript is dropped here rather than left on screen under
          // the new conversation's name; the merged one arrives on its own
          // frame.
          if (bot.threadId !== action.intoThreadId) {
            next.messages = [];
            next.activeLeafId = undefined;
          }
          return next;
        }),
      };
    }
    case "mergeApplied": {
      // The server's own answer about what is left: the conversations that
      // stayed behind, and the one that is now live.
      //
      // Two kinds of truth meet here.  The server's record carries the
      // counters it reads from the live transcript — how many messages a
      // conversation holds, when it last spoke, when it began — and those
      // are the fresh ones after a merge.  The client's record carries what
      // only the client knows: what a conversation cost, whether it is
      // asleep, which folder it runs in.  So the server's counters win and
      // the client's own fields are kept.
      return {
        ...state,
        bots: state.bots.map((bot) => {
          if (bot.id !== action.botId) return bot;
          const held = new Map((bot.tasks ?? []).map((task) => [task.threadId, task]));
          const tasks = action.tasks.map((task) => {
            const previous = held.get(task.threadId);
            if (!previous) return task;
            return {
              ...previous,
              title: task.title,
              messageCount: task.messageCount ?? previous.messageCount,
              lastActivity: task.lastActivity ?? previous.lastActivity,
              startedAt: task.startedAt ?? previous.startedAt,
            };
          });
          return { ...bot, tasks, threadId: action.threadId };
        }),
      };
    }
    case "moveTaskToBot": {
      const source = state.bots.find((bot) => bot.id === action.botId);
      const moving = (source?.tasks ?? []).find((task) => task.threadId === action.threadId);
      if (!moving || !source || (source.tasks ?? []).length < 2) return state;
      return {
        ...state,
        bots: state.bots.map((bot) => {
          if (bot.id === action.botId) {
            const remaining = (bot.tasks ?? []).filter((task) => task.threadId !== action.threadId);
            return {
              ...bot,
              tasks: remaining,
              threadId: bot.threadId === action.threadId ? remaining[0]!.threadId : bot.threadId,
            };
          }
          if (bot.id === action.toBotId) return { ...bot, tasks: [moving, ...(bot.tasks ?? [])] };
          return bot;
        }),
      };
    }
    case "moveTaskToGroup": {
      const source = state.bots.find((bot) => bot.id === action.botId);
      const moving = (source?.tasks ?? []).find((task) => task.threadId === action.threadId);
      if (!moving || !source || (source.tasks ?? []).length < 2) return state;
      if (moving.workspaceContext && moving.workspaceContext.appRef.id !== action.toGroupId) return state;
      return {
        ...state,
        bots: state.bots.map((bot) => {
          if (bot.id !== action.botId) return bot;
          const remaining = (bot.tasks ?? []).filter((task) => task.threadId !== action.threadId);
          return {
            ...bot,
            tasks: remaining,
            threadId: bot.threadId === action.threadId ? remaining[0]!.threadId : bot.threadId,
          };
        }),
        groups: state.groups.map((group) =>
          group.id === action.toGroupId
            ? {
                ...group,
                tasks: [
                  { threadId: moving.threadId, title: moving.title, createdAt: moving.createdAt, pinnedCwd: moving.cwd, workspaceContext: moving.workspaceContext },
                  ...(group.tasks ?? []),
                ],
              }
            : group,
        ),
      };
    }
    case "taskSwitched": {
      const before = state.bots.find((candidate) => candidate.id === action.bot.id);
      const next = updateBot(state, action.bot.id, (bot) => ({
        ...bot,
        ...action.bot,
        // Omitted messages mean "this ack did not carry a transcript"
        // (`?messages=0` on the pre-send switch). Wiping here would show
        // an empty thread until a later frame; keep what we have.
        messages: action.bot.messages ?? bot.messages,
      }));
      // The thread the bot just left stays readable from the cache, so
      // browsing back to it does not need a round trip.  Only a full
      // switch (one that carried its transcript) proves the old
      // transcript on screen really belongs to the old thread.
      const stashed =
        before && action.bot.messages && action.bot.threadId !== before.threadId && before.messages.length
          ? { ...next, threadTranscripts: { ...state.threadTranscripts, [before.threadId]: before.messages } }
          : next;
      // The thread that just became active stops receiving frames into
      // the cache — new messages land on the bot — so a browsed page
      // cached earlier is stale from here on, as is a recorded load
      // failure.  Drop both so the next view refetches the thread as it
      // is now instead of showing messages that predate the active
      // period (or refusing to load at all).
      const activated =
        before && action.bot.threadId !== before.threadId
        && (stashed.threadTranscripts[action.bot.threadId] !== undefined
          || stashed.threadTranscriptErrors[action.bot.threadId] !== undefined)
          ? {
              ...stashed,
              threadTranscripts: dropKey(stashed.threadTranscripts, action.bot.threadId),
              threadTranscriptErrors: dropKey(stashed.threadTranscriptErrors, action.bot.threadId),
            }
          : stashed;
      // A full switch answer is also how a delete lands: a thread the
      // bot no longer lists has no readable future, so its cached page
      // goes with it instead of outliving the conversation.
      if (before && action.bot.tasks) {
        const kept = new Set(action.bot.tasks.map((task) => task.threadId));
        const dropped = (before.tasks ?? []).filter(
          (task) => !kept.has(task.threadId) && activated.threadTranscripts[task.threadId],
        );
        if (dropped.length) {
          const threadTranscripts = { ...activated.threadTranscripts };
          for (const task of dropped) delete threadTranscripts[task.threadId];
          return state.selectedId === action.bot.id
            ? { ...activated, threadTranscripts, viewedThreadId: null }
            : { ...activated, threadTranscripts };
        }
      }
      // The pin points at a thread; the active thread just changed, so the
      // pin is stale.  Clearing it is a no-op when it already agreed.
      return state.selectedId === action.bot.id ? { ...activated, viewedThreadId: null } : activated;
    }
    case "newBot":
    case "duplicateBot":
    case "interrupt":
    case "interruptTurn":
    case "createGroup":
    case "sendGroup":
    case "deleteGroup":
    case "interruptGroup":
    case "createRoutine":
    case "updateRoutine":
    case "deleteRoutine":
    case "runRoutine":
    case "cancelRoutineRun":
    case "markRoutineRunSeen":
      return state;
    case "acknowledgeAllAttention":
      return state;
    case "acknowledgeTriggerAttention":
      return state;
  }
}

/** Newest screen frames whose pixels stay in memory per thread. */
const MAX_KEPT_SCREEN_FRAMES = 8;

export const initialState: AppState = {
  bots: [],
  groups: [],
  jobsByThread: {},
  instances: [],
  instancesDescribedAt: 0,
  config: null,
  connectedApps: null,
  selectedId: "",
  selectionNonce: 0,
  viewedThreadId: null,
  taskCreationBotId: null,
  activeView: "chat",
  selectedRoutineId: null,
  routines: [],
  routineRuns: [],
  webhooks: [],
  webhookAttempts: [],
  webhookIngress: null,
  resourceTriggers: [],
  settingsOpen: false,
  pluginsOpen: false,
  pluginsManagerOpen: false,
  computerOpen: false,
  inspectorOpen: false,
  appSettingsOpen: false,
  appSettingsSection: "general",
  screens: {},
  provisioning: {},
  computerControl: {},
  focusMessage: null,
  connected: false,
  hydration: { status: "idle", error: null, retryAt: null },
  error: null,
  mascotMotion: null,
  pendingQueued: {},
  consumedQueueIds: {},
  botEpoch: {},
  groupEpoch: {},
  hasMore: {},
  loadingEarlier: {},
  threadTranscripts: {},
  loadingThread: {},
  threadTranscriptErrors: {},
};

// ── API response contracts ─────────────────────────────────────────────
// These responses cross the HTTP boundary through the deliberately generic
// API helper, so each write path narrows its raw body before using it.
//
// The pre-send task switch only needs proof of which thread is now active.
// The wire bot is much larger (profile, tasks, `lastMessage`, and — unless
// `?messages=0` — the whole transcript). Parsing that with `.passthrough()`
// kept unknown keys and then spread them into application state. This schema
// keeps `id` and `threadId` only; every other property is dropped before
// dispatch. `.strict()` on the envelope still rejects a body that is not
// `{ bot }`. A full `.strict()` bot would reject the real `wireBot` payload
// (or force this path to model and store fields it does not use).
const taskSwitchAckBotSchema = z.object({
  id: z.string(),
  threadId: z.string(),
});

export const TaskSwitchResponseSchema = z.object({
  bot: taskSwitchAckBotSchema,
}).strict();

// Idempotent replay is `{ ...firstBody, replayed: true }` (server `replyOnce`),
// not a body of only `{ ok, replayed }`. Each success arm therefore allows
// that flag. `ignored: "self_echo"` is a 200 from the loop breaker and is
// still a successful post.
const replayedFlag = z.literal(true).optional();
export const MessagePostResponseSchema = z.union([
  z.object({
    ok: z.literal(true),
    queued: z.literal(true),
    queueId: z.string(),
    threadId: z.string(),
    replayed: replayedFlag,
  }).strict(),
  z.object({
    ok: z.literal(true),
    steered: z.literal(true),
    replayed: replayedFlag,
  }).strict(),
  z.object({
    ok: z.literal(true),
    ignored: z.literal("self_echo"),
    replayed: replayedFlag,
  }).strict(),
  z.object({
    ok: z.literal(true),
    replayed: replayedFlag,
  }).strict(),
]);

/** Where a composer send goes when the conversation on screen is not the
 *  bot's active task.  Viewing is passive, and the task switch an ordinary
 *  send relies on is busy-gated on the server, so while the bot works the
 *  message travels on the per-context route:  the server queues it on the
 *  conversation on screen and the active task keeps its turn.  An idle bot
 *  still switches first, so the conversation the owner just wrote to becomes
 *  the active one, as it always did. */
export type SendRoute = "active" | "per-context" | "switch-then-send";
export function sendRouteFor(
  bot: { threadId: string; busy?: boolean } | undefined,
  pinnedThreadId: string | null,
): SendRoute {
  if (!bot || !pinnedThreadId || pinnedThreadId === bot.threadId) return "active";
  return bot.busy ? "per-context" : "switch-then-send";
}

/** What a message must be for the store and the renderer to trust it.
 *
 * A transcript carries far more than the renderer reads, so the rest passes
 * through; what is checked is the identity, the role and the kind, because
 * a row of the wrong form is what breaks a conversation view. */
export const transcriptMessageSchema = z
  .object({
    id: z.string(),
    role: z.enum(["bot", "user", "system"]),
    kind: z.enum(["text", "options", "activity", "screen", "connector", "secret", "sign-in"]),
    at: z.number(),
    parentId: z.string().nullable().optional(),
  })
  .catchall(z.unknown());
export type TranscriptMessage = z.infer<typeof transcriptMessageSchema>;

/** One conversation's page of messages, and whether older ones are waiting. */
export const threadMessagesPageSchema = z.object({
  messages: z.array(transcriptMessageSchema).optional(),
  hasMore: z.boolean().optional(),
});
export type ThreadMessagesPage = z.infer<typeof threadMessagesPageSchema>;

/** The fleet list, read only far enough to pick one bot out of it.
 *
 * Every bot and every group ride along with their full transcripts, so one
 * record that does not fit must not cancel the whole list: the entries are
 * read as opaque rows and the one bot is validated on its own. */
export const botListSchema = z.object({
  bots: z.array(z.object({ id: z.string() }).catchall(z.unknown())).optional(),
});
export type BotList = z.infer<typeof botListSchema>;

/** The bot a failed merge has to put back, narrowed to what it needs. */
export const botRestoreSchema = z
  .object({
    id: z.string(),
    threadId: z.string(),
    messages: z.array(transcriptMessageSchema).optional(),
    tasks: z
      .array(
        z
          .object({
            threadId: z.string(),
            title: z.string(),
            createdAt: z.number(),
          })
          .catchall(z.unknown()),
      )
      .optional(),
  })
  .catchall(z.unknown());
export type BotRestore = z.infer<typeof botRestoreSchema>;

// ── API client ─────────────────────────────────────────────────────────
/** Thrown by `api()` on a non-2xx response.  Carries the parsed JSON body
 * alongside `.message`, so a caller that needs more than the error string —
 * apply-defaults' `needsAcknowledgement` list is the first one — does not
 * have to re-fetch or duplicate this function's request/parse logic. */
export class ApiError extends Error {
  readonly body: any;
  /** The HTTP status, so callers can tell a 404 from a 500 without matching
   * the message: the message prefers body.error when the server sent one, so
   * the status code is often not in it at all. */
  readonly status: number;
  constructor(message: string, body: any, status: number) {
    super(message);
    this.name = "ApiError";
    this.body = body;
    this.status = status;
  }
}

/** One service in the inventory, as `GET /api/connectors/connected` returns
 *  it:  the accounts it holds, if any. */
export const ConnectedAppsServiceSchema = z
  .object({
    connected: z.boolean().optional(),
    pending: z.boolean().optional(),
    status: z.string().optional(),
    accounts: z
      .array(
        z
          .object({
            id: z.string().optional(),
            status: z.string().optional(),
          })
          .passthrough()
          .optional()
          .catch(undefined),
      )
      .optional()
      .catch(undefined),
  })
  .passthrough();

export type ConnectorServiceInventory = z.infer<typeof ConnectedAppsServiceSchema>;

/** Raised when an account is connected or disconnected, so the per-bot card
 *  reads the connected-apps inventory again.
 *
 *  The panel that connects an account and the store that shows the count are
 *  two different places, and the count is read by the store.  An event is how
 *  one tells the other without either owning the other. */
export const CONNECTED_APPS_CHANGED = "botfleet:connected-apps-changed";

/** The connected-apps response, as `GET /api/connectors/connected` returns
 *  it:  the services it holds and whether the inventory could be read.
 *
 *  The route is server output, so it is parsed before anything reads it.  A
 *  malformed payload must not be counted as a number of connected apps, and
 *  an unreadable inventory is not a count of zero.
 *
 *  The unknown keys are kept on purpose.  The payload belongs to Composio
 *  and to the server that shapes it, and either may add a field this client
 *  does not read yet;  a new field is not a malformed response, so it is
 *  passed through rather than refused.  Every field this client reads is
 *  still validated. */
export const ConnectedAppsResponseSchema = z
  .object({
    configured: z.boolean().optional(),
    services: z.record(z.string(), ConnectedAppsServiceSchema.optional().catch(undefined)),
    authoritative: z.boolean().optional(),
    credentialStore: z.enum(["ok", "pending", "unavailable"]).optional(),
    readiness: z.unknown().optional(),
  })
  .passthrough();

export type ConnectedAppsResponse = z.infer<typeof ConnectedAppsResponseSchema>;

/** The Composio account inventory, as `GET /api/connectors/connected`
 *  reports it.
 *
 *  A Composio credential on file is not a connected account:  a workspace
 *  with a key and nothing connected has no app for a bot to use, and the
 *  per-bot card used to claim otherwise.  `apps` is what is actually usable,
 *  and `authoritative` says whether the inventory could be read at all, so an
 *  unreachable service is never counted as zero. */
export interface ConnectedAppsInventory {
  /** A Composio service is set up for this workspace. */
  configured: boolean;
  /** Apps a bot can actually use:  an active account, or a toolkit that
   *  needs no sign-in of its own. */
  apps: number;
  /** False when the inventory could not be read, so the count is unknown. */
  authoritative: boolean;
}

/** How many apps are usable across every service in the inventory.
 *
 *  A usable app is an account Composio reports as active, or a service with
 *  no accounts of its own that reports itself connected (a toolkit that
 *  needs no sign-in).  A pending, expired or failed OAuth record is not
 *  usable, and counting it would put a number in front of the user that the
 *  app cannot be used through. */
export function countConnectedApps(
  services: Record<string, ConnectorServiceInventory | undefined> | null | undefined,
): number {
  let total = 0;
  for (const service of Object.values(services ?? {})) {
    const accounts = service?.accounts;
    // A service whose accounts cannot be read is not counted either way:  the
    // count would be a guess, and this count is shown to a person.
    if (!Array.isArray(accounts)) continue;
    // The status is Composio's own, and the server reads it the same way.
    const active = accounts.filter((account) => /^active$/i.test(account?.status ?? "")).length;
    if (active > 0) {
      total += active;
      continue;
    }
    // A service with no accounts of its own is a toolkit that needs no
    // sign-in, and it is usable on its own when it reports itself connected.
    if (accounts.length === 0 && service?.connected === true) total += 1;
  }
  return total;
}

/** Read the connected-apps inventory.
 *
 *  A workspace that cannot be read is not a workspace with no connected
 *  apps, so an unreadable inventory comes back un-authoritative rather than
 *  empty. */
export async function fetchConnectedAppsInventory(): Promise<ConnectedAppsInventory> {
  try {
    const response = ConnectedAppsResponseSchema.parse(await api("/api/connectors/connected"));
    const services = response.services ?? {};
    const configured = response.configured === true;
    const authoritative = response.authoritative ?? (response.credentialStore !== "unavailable");
    if (!authoritative) return { configured, apps: 0, authoritative: false };
    return { configured, apps: countConnectedApps(services), authoritative: true };
  } catch {
    return { configured: false, apps: 0, authoritative: false };
  }
}

function validFetchRequest(path: string, init: RequestInit): boolean {
  try {
    // Fetch rejects invalid URLs and request options with TypeError too.
    // Validate only after a rejection, without issuing another request.
    const url = new URL(path, globalThis.document?.baseURI ?? globalThis.location?.href);
    void new Request(url, init);
    return true;
  } catch {
    return false;
  }
}

export async function api(path: string, init?: RequestInit): Promise<any> {
  const method = (init?.method ?? "GET").toUpperCase();
  const retryable = method === "GET" || method === "HEAD";
  const signal = init?.signal;
  const options = { headers: { "content-type": "application/json" }, ...init };
  let lastError: Error | null = null;
  for (let attempt = 0; attempt < (retryable ? 2 : 1); attempt++) {
    signal?.throwIfAborted();
    if (attempt > 0) {
      await new Promise<void>((resolve) => {
        const finish = () => {
          clearTimeout(timer);
          signal?.removeEventListener("abort", finish);
          resolve();
        };
        const timer = setTimeout(finish, 200);
        signal?.addEventListener("abort", finish, { once: true });
      });
      signal?.throwIfAborted();
    }
    const canRetry = retryable && attempt === 0;
    let res: Response;
    try {
      res = await fetch(path, options);
    } catch (error) {
      signal?.throwIfAborted();
      if (!canRetry || !(error instanceof TypeError) || !validFetchRequest(path, options)) throw error;
      continue;
    }

    signal?.throwIfAborted();
    const stream = res.body;
    const readable = !!stream && !stream.locked && !res.bodyUsed;
    let body;
    try {
      body = await res.json();
    } catch (error) {
      signal?.throwIfAborted();
      // Fetch reports a broken response body as a TypeError.
      // Keep the HTTP status authoritative when the server sent an error.
      if (res.ok && readable && error instanceof TypeError) {
        if (canRetry) continue;
        throw error;
      }
      body = {};
    }
    signal?.throwIfAborted();
    if (res.ok) return body;
    lastError = new ApiError(body.error ?? `${res.status} ${res.statusText}`, body, res.status);
    if (res.status !== 502) break;
  }
  throw lastError ?? new Error("request failed");
}

/** Limit the whole load, including the body and any HTTP retry. */
function beginFirstLoad(timeoutMessage: string) {
  const controller = new AbortController();
  const { signal } = controller;
  const timer = setTimeout(() => controller.abort(new Error(timeoutMessage)), FIRST_LOAD_TIMEOUT_MS);
  return {
    signal,
    async request(path: string) {
      signal.throwIfAborted();
      let abort = () => {};
      const cancelled = new Promise<never>((_, reject) => {
        abort = () => reject(signal.reason);
        signal.addEventListener("abort", abort, { once: true });
      });
      try {
        // Close the commit path even if a transport does not settle on abort.
        return await Promise.race([api(path, { signal }), cancelled]);
      } finally {
        signal.removeEventListener("abort", abort);
      }
    },
    finish() { clearTimeout(timer); },
    cancel() {
      clearTimeout(timer);
      controller.abort();
    },
  };
}

/** One row per mapped credential, as `GET /api/infisical/status` returns it
 * (`server/index.ts`'s `secretFieldRows()`).  `value` is the plaintext only
 * for the handful of fields that are identifiers rather than secrets — every
 * `secret: true` row carries `null` here, in every state. */
export interface SecretFieldRow {
  id: string;
  label: string;
  section: string;
  secret: boolean;
  infisicalName: string;
  inVault: boolean;
  source: "infisical" | "env" | "file" | "none";
  /** A file outside BotFleet that holds this value when nothing BotFleet
   * manages does — `~/.mmx/config.json` for the MiniMax key.  Server-probed;
   * null whenever a managed source already has the value. */
  elsewhere?: string | null;
  hasValue: boolean;
  hasLocalCopy: boolean;
  managed: boolean;
  value: string | null;
}

/** Loopback-only: project id, site URL and the vault's own names — the
 * fields `GET /api/config`'s `infisical` block deliberately omits — live
 * only in this response. */
export interface InfisicalStatusPayload {
  infisical: {
    configured: boolean;
    enabled: boolean;
    /** Persisted operator toggle, independent of whether credentials are configured. */
    enabledSetting?: boolean;
    writeThrough: boolean;
    authMethod: "service-token" | "machine-identity";
    source: "env" | "config" | "none";
    siteUrl: string | null;
    projectId: string | null;
    environment: string;
    secretPath: string;
    hasClientId: boolean;
    hasClientSecret: boolean;
    hasToken: boolean;
    hasWriteToken: boolean;
    refreshMinutes: number;
    lastSyncAt: string | null;
    lastAttemptAt: string | null;
    lastSyncMs: number | null;
    lastError: string | null;
    stale: boolean;
    pendingProviderReload: boolean;
    vaultCount: number;
    vaultNames: string[];
    appliedCount: number;
    appliedFields: string[];
    unusedVaultNames: string[];
    readSources?: Array<{
      name: string;
      projectId: string;
      environment: string;
      secretPath: string;
      tokenFile?: string;
      tokenEnv?: string;
      writeTokenFile?: string;
      writeTokenEnv?: string;
      hasReadToken: boolean;
      hasWriteToken: boolean;
      ok: boolean;
      error: string | null;
    }>;
  };
  fields: SecretFieldRow[];
}

export function fetchSecrets(): Promise<InfisicalStatusPayload> {
  return api("/api/infisical/status");
}

/** Where every mapped credential came from, as of the last fetch — the
 * per-field badge next to a Composio key, a Usage Monitor token, or a Bot RAG
 * connection reads this instead of each polling `/api/infisical/status` on
 * its own. Empty until the first fetch resolves, which reads as "unknown"
 * everywhere a caller checks the map rather than throwing. */
/** One provenance row per mapped credential, keyed by `SecretFieldSpec.id`.
 * `elsewhere` travels with it: a field whose only value lives in a file the
 * driver reads on its own (`~/.mmx/config.json`) has to be nameable wherever
 * a badge is rendered, or a row says "Not set" beside an engine whose turns
 * visibly work. */
export interface SecretSourceRow {
  source: SecretFieldRow["source"];
  managed: boolean;
  infisicalName: string;
  elsewhere: string | null;
}

export function useSecretSources(): Map<string, SecretSourceRow> {
  const [rows, setRows] = useState<SecretFieldRow[]>([]);

  useEffect(() => {
    let cancelled = false;
    fetchSecrets()
      .then((data) => {
        if (!cancelled && Array.isArray(data?.fields)) setRows(data.fields);
      })
      .catch(() => {
        // A window without loopback access (or a very old harness) simply
        // sees no badges — the same fail-quiet the rest of this file uses
        // for every best-effort background fetch.
      });
    return () => {
      cancelled = true;
    };
  }, []);

  return useMemo(
    () =>
      new Map(
        rows.map((row) => [
          row.id,
          {
            source: row.source,
            managed: row.managed,
            infisicalName: row.infisicalName,
            elsewhere: row.elsewhere ?? null,
          },
        ]),
      ),
    [rows],
  );
}

/** Per-frame stream state lives in its OWN context: token frames update only
 * the components that read this hook (the chat's streaming tail), while every
 * useStore consumer — sidebar, mascots, pickers, the settled transcript —
 * keeps its render tree untouched during a stream. */
interface StreamState {
  /** in-flight assistant text per threadId */
  streaming: Record<string, string>;
  /** in-flight extended thinking per threadId (ephemeral) */
  reasoning: Record<string, string>;
}
const EMPTY_STREAM: StreamState = { streaming: {}, reasoning: {} };
const StreamContext = createContext<StreamState>(EMPTY_STREAM);

export function useStreaming() {
  return useContext(StreamContext);
}

function fileCommentTarget(state: AppState, submission: DocumentFeedbackSubmission) {
  const { target: { kind, id, threadId }, comment } = submission;
  const bot = kind === "bot" ? state.bots.find((candidate) => candidate.id === id) : undefined;
  const owner = kind === "bot" ? bot : state.groups.find((candidate) => candidate.id === id);
  const shownThreadId = kind === "bot" ? state.viewedThreadId ?? owner?.threadId : owner?.threadId;
  if (!owner || state.selectedId !== id || shownThreadId !== threadId) {
    throw new FileCommentRefused("Open the conversation this document came from before sending feedback.");
  }
  if (state.hydration.status !== "ready") throw new FileCommentRefused("Wait for this conversation to reconnect before sending feedback.");
  if (owner.supportsFileComments !== true) throw new FileCommentRefused("This BotFleet host does not support document feedback.");
  const active = threadId === owner.threadId;
  const task = bot?.tasks?.find((candidate) => candidate.threadId === threadId);
  if ((!active && !task) || isThreadArchived(task?.archivedAt)) {
    throw new FileCommentRefused("This conversation is unavailable for feedback.");
  }
  const messages = active ? visibleMessages(owner) : state.threadTranscripts[threadId] ?? [];
  const document = attachedDocuments(messages).find((candidate) => candidate.path === comment.path);
  if (!document || document.name !== comment.name) throw new FileCommentRefused("This document is no longer attached to the conversation.");
  return active;
}

type DocumentFeedbackTransport = ReturnType<typeof createDocumentFeedbackSession> & {
  submit: (submission: DocumentFeedbackSubmission) => Promise<void>;
};

export const StoreContext = createContext<{
  state: AppState;
  dispatch: React.Dispatch<Action>;
  documentFeedback?: DocumentFeedbackTransport;
  /** Commit any debounced profile edits before an operation reads the bot. */
  flushBotPatches: (botId: string) => Promise<void>;
  /** Commit debounced profile edits and report the bot the server
   * actually holds afterwards — after reconciliation, when a save was
   * rejected — for operations that must not run under settings that did
   * not persist.  Optional so test fixtures that stub the context keep
   * compiling; the provider always supplies it. */
  confirmBotPatches?: (botId: string) => Promise<BotAnnouncement | null>;
  /** Re-fetch engine availability — after an install, without a restart.
   * `fresh: true` bypasses the server's describe() memo (see the impl). */
  refreshInstances: (opts?: { fresh?: boolean }) => Promise<void>;
} | null>(null);

export function StoreProvider({ children }: { children: ReactNode }) {
  const [state, rawDispatch] = useReducer(reducer, initialState);
  const stateRef = useRef(state);
  stateRef.current = state;
  const documentFeedback = useMemo((): DocumentFeedbackTransport => {
    const session = createDocumentFeedbackSession();
    return {
      ...session,
      async submit(submission) {
        const { target: { kind, id, threadId }, comment, requestId } = submission;
        const signal = session.signal(submission.signal);
        signal.throwIfAborted();
        const active = fileCommentTarget(stateRef.current, submission);
        const base = `/api/${kind === "bot" ? "bots" : "groups"}/${encodeURIComponent(id)}`;
        const route = active ? `${base}/messages` : `${base}/threads/${encodeURIComponent(threadId)}/messages`;
        const text = `File comment on ${comment.name}`;
        const payload = {
          text,
          fileComments: [comment],
          idempotencyKey: requestId,
          ...(active && { threadId }),
          ...(active && kind === "bot" && { busyDelivery: "queue" }),
        };
        let body: unknown;
        try {
          body = await api(route, { method: "POST", body: JSON.stringify(payload), signal, mode: "same-origin", redirect: "error" });
        } catch (error) {
          if (error instanceof ApiError && error.status >= 400 && error.status < 500) throw new FileCommentRefused(error.message);
          throw error;
        }
        signal.throwIfAborted();
        const parsed = MessagePostResponseSchema.safeParse(body);
        if (!parsed.success || "ignored" in parsed.data || ("queued" in parsed.data && parsed.data.threadId !== threadId)) {
          throw new Error("The host did not confirm the document feedback.");
        }
        if ("queued" in parsed.data) {
          rawDispatch({ type: "pendingQueued", threadId, queueId: parsed.data.queueId, text });
        }
      },
    };
  }, []);
  const threadArchive = useMemo(() => createThreadArchiveClient(), []);
  // per-frame stream-delta batching (see the "runtime" SSE case); stream
  // state is intentionally OUTSIDE the reducer so token frames re-render
  // only StreamContext consumers
  const [stream, setStream] = useState<StreamState>(EMPTY_STREAM);
  const deltaBuffer = useRef(new Map<string, { text: string; reasoning: string }>());
  /** Browsed-thread transcript fetches in flight, by threadId.  The
   * reducer's loadingThread flag cannot guard this on its own: the
   * wrapper runs before the render that would publish the flag. */
  const threadFetchInFlight = useRef(new Map<string, { botId: string; load: ReturnType<typeof beginFirstLoad> }>());
  const cancelRetainedThreadLoads = useCallback((resetLoading = false) => {
    const pending = threadFetchInFlight.current;
    if (!pending.size) return;
    for (const { load } of pending.values()) load.cancel();
    pending.clear();
    if (resetLoading) rawDispatch({ type: "retainedThreadLoadsCancelled" });
  }, []);
  const deltaFlush = useRef<number | null>(null);
  const clearStream = (threadId: string) => {
    // Drop the thread's un-flushed deltas too: the settled message that
    // triggered this clear already contains them. Without this, the pending
    // rAF re-creates a "ghost" stream bubble holding the tail fragment —
    // it renders below any card/chip that settled next (so a permission
    // card looks glued to the top), keeps the caret blinking while the bot
    // is actually waiting, and the next block's deltas append onto the
    // duplicated tail instead of starting a fresh bubble.
    deltaBuffer.current.delete(threadId);
    setStream((prev) => {
      if (!(threadId in prev.streaming) && !(threadId in prev.reasoning)) return prev;
      const { [threadId]: _s, ...streaming } = prev.streaming;
      const { [threadId]: _r, ...reasoning } = prev.reasoning;
      return { streaming, reasoning };
    });
  };
  const flushDeltas = () => {
    if (deltaFlush.current !== null) {
      cancelAnimationFrame(deltaFlush.current);
      deltaFlush.current = null;
    }
    const buf = deltaBuffer.current;
    if (buf.size === 0) return;
    const entries = [...buf];
    buf.clear();
    setStream((prev) => {
      const streaming = { ...prev.streaming };
      const reasoning = { ...prev.reasoning };
      for (const [threadId, d] of entries) {
        if (d.text) streaming[threadId] = (streaming[threadId] ?? "") + d.text;
        if (d.reasoning) reasoning[threadId] = (reasoning[threadId] ?? "") + d.reasoning;
      }
      return { streaming, reasoning };
    });
  };

  const botPatchQueue = useMemo(
    () =>
      createBotPatchQueue({
        send: async (botId, patch, signal) => {
          const result: { bot: BotAnnouncement } = await api(`/api/bots/${botId}`, {
            method: "PATCH",
            body: JSON.stringify(patch),
            signal,
          });
          return result.bot;
        },
        reconcile: async (botId, signal) => {
          // `?messages=0` — this only needs the bot row to roll the optimistic
          // patch back, never the transcript. Unpaged, the server answered with
          // every bot's and group's full history, so one rejected PATCH
          // serialized megabytes of transcript per conflict (BF-2424).
          const result: { bots: BotAnnouncement[] } = await api("/api/bots?messages=0", { signal });
          const found = result.bots.find((candidate) => candidate.id === botId) ?? null;
          if (!found) return null;
          // messages=0 answers with `messages: []`, and the reducer treats an
          // incoming transcript sharing no ids with the screen as a full
          // snapshot — vacuously true for an empty array, so handing that back
          // would blank the conversation on every rejected save. This re-read
          // is for the bot ROW; carry the transcript already on screen.
          const current = stateRef.current.bots.find((candidate) => candidate.id === botId);
          return { ...found, messages: current?.messages ?? found.messages };
        },
        onAuthoritative: (bot, optimisticOverlay) => {
          rawDispatch({ type: "botPatched", bot: applyBotPatch(bot, optimisticOverlay) });
        },
        onError: (error) => {
          rawDispatch({ type: "error", message: error.message });
                  },
      }),
    [],
  );

  useEffect(() => {
    // StrictMode's dev probe runs this cleanup once against the same memoized
    // queue; revive undoes it so profile saves survive development mounts.
    botPatchQueue.revive();
    return () => botPatchQueue.dispose();
  }, [botPatchQueue]);

  // The Composio account inventory, read once at start, again whenever the
  // workspace's Composio credential changes, and again when the window comes
  // back to the front.  Connecting or disconnecting an account changes
  // neither the credential nor the config, so a card that says what is
  // connected would otherwise keep saying it about the accounts that were
  // connected when the page loaded.
  useEffect(() => {
    let alive = true;
    let reading: Promise<void> | null = null;
    // A trigger that arrives while a read is running is not dropped:  the
    // answer in flight may predate the change that triggered it.
    let pending = false;
    const read = () => {
      // One read at a time.  Two triggers in quick succession would send two
      // identical requests, and the second answer could land on top of the
      // first one, so a read that is already running is left to finish.
      if (reading) {
        pending = true;
        return;
      }
      reading = fetchConnectedAppsInventory()
        .then((inventory) => {
          if (!alive) return;
          // The card only re-renders when the inventory actually changed, so
          // a read that finds the same thing says nothing.
          const current = stateRef.current.connectedApps;
          if (
            current
            && current.configured === inventory.configured
            && current.apps === inventory.apps
            && current.authoritative === inventory.authoritative
          ) return;
          rawDispatch({ type: "connectedApps", inventory });
        })
        .catch(() => {
          // The read already reports an unreadable inventory as such;  a
          // rejection here must not escape as an unhandled rejection.
        })
        .finally(() => {
          reading = null;
          // A follow-up read only makes sense while the effect is alive.
          // After the teardown the answer would be discarded, so the extra
          // request would only spend the endpoint's budget.
          if (!alive) return;
          if (pending) {
            pending = false;
            read();
          }
        });
    };
    read();
    // One browser trigger, not two:  the window coming back to the front is
    // the moment the user has been somewhere else, which is where a
    // connection was made or broken.
    window.addEventListener("focus", read);
    window.addEventListener(CONNECTED_APPS_CHANGED, read);
    return () => {
      alive = false;
      window.removeEventListener("focus", read);
      window.removeEventListener(CONNECTED_APPS_CHANGED, read);
    };
  }, [state.config?.composio?.configured]);

  const groupPatchGen = useRef<Record<string, number>>({});

  const dispatch = useMemo(() => {
    const showError = (e: unknown) => {
      rawDispatch({ type: "error", message: e instanceof Error ? e.message : String(e) });
          };
    // fire-and-forget card persistence; the route is optional server-side
    const persistCard = (botId: string, messageId: string, patch: Partial<OptionCardData>) => {
      fetch(`/api/bots/${botId}/cards/${messageId}`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(patch),
      }).catch(() => {});
    };

    const wrapped: React.Dispatch<Action> = (action) => {
      if (
        (action.type === "send" || action.type === "editMessage" || action.type === "switchBranch")
        && archivedSendTarget(stateRef.current, action.botId)
      ) {
        const error = "Restore this conversation before making changes.";
        rawDispatch({ type: "error", message: error });
        if (action.type === "send") action.onError?.(error);
        return;
      }
      const botBeforeUpdate =
        action.type === "updateBot" || action.type === "setModel" || action.type === "markUnread"
          ? stateRef.current.bots.find((candidate) => candidate.id === action.botId)
          : action.type === "select"
            ? stateRef.current.bots.find((candidate) => candidate.id === action.id)
            : undefined;
      const groupBeforePatch =
        action.type === "patchGroup"
          ? stateRef.current.groups.find((candidate) => candidate.id === action.groupId)
          : action.type === "select"
            ? stateRef.current.groups.find((candidate) => candidate.id === action.id)
            : undefined;
      const quizBeforeSend = (() => {
        if (action.type !== "send") return undefined;
        const bot = stateRef.current.bots.find((candidate) => candidate.id === action.botId);
        return bot ? openOnboardingCard(bot) : undefined;
      })();
      if (action.type === "deleteBot") botPatchQueue.cancel(action.botId);
      // Rejected task moves and merges must not hide the original conversation.
      // Apply their local projection only after the server accepts the change.
      const confirmTaskMutation = action.type === "moveGroupTask"
        || action.type === "moveGroupTaskToBot" || action.type === "mergeTasks"
        || action.type === "mergeAllBotTasks"
        || action.type === "moveTaskToBot" || action.type === "moveTaskToGroup";
      if (action.type !== "cancelQueued" && !confirmTaskMutation) rawDispatch(action);
      switch (action.type) {
        case "createRoutine":
          api("/api/routines", { method: "POST", body: JSON.stringify(action.input) }).catch(showError);
          break;
        case "updateRoutine":
          api(`/api/routines/${action.routineId}`, {
            method: "PATCH",
            body: JSON.stringify(action.patch),
          }).catch(showError);
          break;
        case "deleteRoutine":
          api(`/api/routines/${action.routineId}`, { method: "DELETE" }).catch(showError);
          break;
        case "runRoutine":
          api(`/api/routines/${action.routineId}/run`, { method: "POST" }).catch(showError);
          break;
        case "cancelRoutineRun":
          api(`/api/routine-runs/${action.runId}/cancel`, { method: "POST" }).catch(showError);
          break;
        case "markRoutineRunSeen":
          api(`/api/routine-runs/${action.runId}/seen`, { method: "POST" }).catch(showError);
          break;
        case "acknowledgeAllAttention":
          // Apply the acknowledged runs from the response as well as from the
          // server's own run frames: an upsert by id either way, and the badge
          // clears immediately instead of waiting on the event stream.
          void api("/api/routine-runs/seen", { method: "POST" })
            .then((body) => {
              for (const run of (body?.runs ?? []) as RoutineRun[]) rawDispatch({ type: "routineRunPatched", run });
            })
            .catch(showError);
          break;
        case "acknowledgeTriggerAttention":
          // Scoped to one webhook or resource trigger, so clearing that badge
          // never sweeps another trigger's backlog.  Applied from the response
          // for the same reason as above: the badge clears immediately.
          void api("/api/routine-runs/seen", { method: "POST", body: JSON.stringify({ triggerId: action.triggerId, triggerSource: action.triggerSource }) })
            .then((body) => {
              for (const run of (body?.runs ?? []) as RoutineRun[]) rawDispatch({ type: "routineRunPatched", run });
            })
            .catch(showError);
          break;
        case "cancelQueued":
          void api(`/api/bots/${action.botId}/queue/${action.queueId}`, { method: "DELETE" })
            .then(() => rawDispatch(action))
            // The caller restores a draft from the entry it is removing, and
            // that has to wait for the server: until the DELETE lands the
            // queued message is still live, so a draft put back now can be
            // sent twice.  Either way the entry's owner hears how it ended.
            // onSettled runs on success only, not from finally: a refusal
            // leaves the queued message live, and putting the draft back
            // beside it is exactly the duplicate this ordering avoids.
            .then(() => action.onSettled?.())
            .catch((error) => {
              if (error instanceof ApiError && error.status === 404) {
                // A 404 can mean the entry is already gone or that this harness
                // is too old to expose DELETE /queue/ (body carries "no route").
                // iOS keeps the chip in the latter case; mirror that here so a
                // local drop does not hide a message that is still going to send.
                if (String(error.body?.error ?? "").includes("no route")) {
                  showError(error);
                  return;
                }
                rawDispatch(action);
                action.onSettled?.();
                return;
              }
              showError(error);
            });
          break;
        case "send": {
          // persist through the existing card route so an older server that
          // does not auto-dismiss still hides the quiz on this client
          if (quizBeforeSend) persistCard(action.botId, quizBeforeSend.id, { dismissed: true });
          // Stamp before the POST so a slow 202 still shows send-time, not
          // response-receipt time (Codex P2 on #587).
          const sentAt = Date.now();
          const current = stateRef.current;
          const liveBot = current.bots.find((b) => b.id === action.botId);
          // The pin is the thread on screen.  The message route accepts only
          // the bot's active task, so a disagreeing pin has to become active
          // before the POST.  Otherwise the text lands on the other thread.
          const pinnedThreadId =
            current.selectedId === action.botId && current.viewedThreadId
              ? current.viewedThreadId
              : null;
          // Both send routes answer with the same shapes:  a queued message
          // comes back with its queue id, and anything else is an accepted
          // post whose frames arrive on the stream.
          const acceptPost = (body: unknown) => {
            const parsed = MessagePostResponseSchema.safeParse(body);
            if (!parsed.success) {
              throw new Error("Invalid message post response.");
            }
            if ("queued" in parsed.data && parsed.data.queued) {
              rawDispatch({
                type: "pendingQueued",
                threadId: parsed.data.threadId,
                queueId: parsed.data.queueId,
                text: action.text,
                rawText: action.rawText,
                reply: action.reply,
                attachments: action.attachments ?? [],
                at: sentAt,
              });
            }
          };
          const failPost = (error: unknown) => {
            showError(error);
            action.onError?.(error instanceof Error ? error.message : String(error));
          };
          // `threadId` is sent only after this client has just switched the
          // server task, when the id is known to be current. On the ordinary
          // path the snapshot in `liveBot.threadId` can already be stale — a
          // routine, another client, or an automation may have switched — and
          // the server then 409s instead of delivering. Omitting it lets the
          // server use the active thread.
          const postAndAccept = async (url: string, body: string) => {
            acceptPost(await api(url, { method: "POST", body }));
          };
          const postMessage = (threadId?: string) => {
            const body: {
              text: string;
              replyToId?: string;
              threadId?: string;
              busyDelivery?: BusySendDefault;
            } = {
              text: action.text,
              replyToId: action.replyToId,
            };
            if (threadId) body.threadId = threadId;
            if (action.busyDelivery) body.busyDelivery = action.busyDelivery;
            return postAndAccept(`/api/bots/${action.botId}/messages`, JSON.stringify(body));
          };
          const route = sendRouteFor(liveBot, pinnedThreadId);
          if (route === "per-context") {
            // The per-context route queues the message on the conversation on
            // screen and leaves the bot's active task alone.
            void postAndAccept(
              `/api/bots/${action.botId}/threads/${pinnedThreadId}/messages`,
              JSON.stringify({ text: action.text, replyToId: action.replyToId }),
            ).catch(failPost);
            break;
          }
          if (route === "switch-then-send") {
            // `messages=0` skips the transcript. This path only checks the
            // active thread id; the bot frame carries the new messages.
            void (async () => {
              const body = await api(`/api/bots/${action.botId}/tasks/${pinnedThreadId}?messages=0`, { method: "POST" });
              const parsed = TaskSwitchResponseSchema.safeParse(body);
              if (
                !parsed.success
                || parsed.data.bot.id !== action.botId
                || parsed.data.bot.threadId !== pinnedThreadId
              ) {
                throw new Error("Could not open the thread on screen before sending.");
              }
              rawDispatch({
                type: "taskSwitched",
                bot: { id: parsed.data.bot.id, threadId: parsed.data.bot.threadId },
              });
              await postMessage(pinnedThreadId);
            })().catch(failPost);
            break;
          }
          void postMessage().catch(failPost);
          break;
        }
        case "editMessage":
          api(`/api/bots/${action.botId}/messages/${action.messageId}/edit`, {
            method: "POST",
            body: JSON.stringify({ text: action.text }),
          }).catch(showError);
          break;
        case "switchBranch":
          api(`/api/bots/${action.botId}/active-branch`, {
            method: "POST",
            body: JSON.stringify({ messageId: action.messageId }),
          }).catch(showError);
          break;
        case "decideRequest": {
          const respond = () =>
            api(`/api/threads/${action.threadId}/respond`, {
              method: "POST",
              body: JSON.stringify({
                requestId: action.requestId,
                behavior: action.behavior,
                message: action.message,
              }),
            }).catch((error) => {
              showError(error);
              action.onError?.(error instanceof Error ? error.message : String(error));
            });
          if (action.alwaysAllow) {
            // The card-bound endpoint validates its pending request and
            // disposable-computer scope. A generic bot PATCH has neither
            // provenance and must continue rejecting ambiguous coarse keys.
            // save the grant BEFORE releasing the bot: it may ask again
            // within milliseconds, and a grant that hasn't landed yet
            // would make "always allow" ask a second time. A failed save
            // still lets this one through — losing a preference must not
            // strand the turn — but it says so.
            void api(`/api/bots/${action.alwaysAllow.botId}/always-allow`, {
              method: "POST",
              body: JSON.stringify({ allowKey: action.alwaysAllow.key, threadId: action.threadId, requestId: action.requestId }),
            })
              .catch(showError)
              .finally(respond);
            break;
          }
          void respond();
          break;
        }
        case "approveAllRequests": {
          api(`/api/threads/${action.threadId}/approve-all`, {
            method: "POST",
          }).catch((error) => {
            showError(error);
            action.onError?.(error instanceof Error ? error.message : String(error));
          });
          break;
        }
        case "answerCard": {
          const bot = stateRef.current.bots.find((b) => b.id === action.botId);
          const card = bot?.messages.find((m) => m.id === action.messageId)?.card;
          if (card?.requestId) {
            const behavior =
              action.answer === "Allow" ? "allow" : action.answer === "Deny" ? "deny" : "answer";
            api(`/api/bots/${action.botId}/respond`, {
              method: "POST",
              body: JSON.stringify({
                requestId: card.requestId,
                behavior,
                message: behavior === "answer" ? action.answer : undefined,
              }),
            }).catch(showError);
          } else {
            persistCard(action.botId, action.messageId, { answered: action.answer, dismissed: true });
            api(`/api/bots/${action.botId}/messages`, {
              method: "POST",
              body: JSON.stringify({ text: action.answer }),
            }).catch(showError);
          }
          break;
        }
        case "dismissCard": {
          const bot = stateRef.current.bots.find((b) => b.id === action.botId);
          const card = bot?.messages.find((m) => m.id === action.messageId)?.card;
          if (card?.requestId) {
            api(`/api/bots/${action.botId}/respond`, {
              method: "POST",
              body: JSON.stringify({ requestId: card.requestId, behavior: "deny", message: "Dismissed by user." }),
            }).catch(() => {});
          } else {
            persistCard(action.botId, action.messageId, { dismissed: true });
          }
          break;
        }
        case "newBot":
          api("/api/bots", { method: "POST" })
            .then(({ bot }) => rawDispatch({ type: "botAdded", bot }))
            .catch(showError);
          break;
        case "duplicateBot": {
          const source = stateRef.current.bots.find((b) => b.id === action.botId);
          if (!source) break;
          const duplicateProfile = {
            name: `${source.name} copy`,
            title: source.title,
            description: source.description,
            notifications: source.notifications,
            modelSelection: source.modelSelection,
            computers: source.computers,
            cloudBackend: source.cloudBackend,
            autoStartVps: source.autoStartVps,
            avatarUrl: source.avatarUrl,
            avatarCrop: source.avatarCrop,
          };
          api("/api/bots", { method: "POST" })
            .then(({ bot }) =>
              api(`/api/bots/${bot.id}`, {
                method: "PATCH",
                // JSON.stringify omits undefined optional fields while preserving
                // an explicit null avatar clear, so duplication mirrors the source.
                body: JSON.stringify(duplicateProfile),
              }).then(({ bot: patched }) =>
                rawDispatch({ type: "botAdded", bot: { ...bot, ...patched, messages: bot.messages } }),
              ),
            )
            .catch(showError);
          break;
        }
        case "deleteBot":
          api(`/api/bots/${action.botId}`, { method: "DELETE" }).catch(showError);
          break;
        case "markUnread":
          if (botBeforeUpdate) {
            botPatchQueue.enqueue(action.botId, { unread: true }, botBeforeUpdate);
          }
          break;
        case "select": {
          if (botBeforeUpdate?.unread) {
            botPatchQueue.enqueue(action.id, { unread: false }, botBeforeUpdate);
          } else if (groupBeforePatch?.unread) {
            api(`/api/groups/${action.id}`, { method: "PATCH", body: JSON.stringify({ unread: false }) }).catch(
              (error) => {
                rawDispatch({ type: "groupPatched", group: { id: action.id, unread: true } });
                showError(error);
              },
            );
          }
          break;
        }
        case "createGroup":
          api(`/api/groups`, {
            method: "POST",
            body: JSON.stringify({ memberIds: action.memberIds, name: action.name, section: action.section }),
          })
            .then(({ group }) => {
              rawDispatch({ type: "groupPatched", group });
              rawDispatch({ type: "select", id: group.id });
            })
            .catch(showError);
          break;
        case "sendGroup":
          api(`/api/groups/${action.groupId}/messages`, {
            method: "POST",
            body: JSON.stringify({ text: action.text, replyToId: action.replyToId }),
          }).catch((error) => {
            showError(error);
            action.onError?.(error instanceof Error ? error.message : String(error));
          });
          break;
        case "patchGroup": {
          const previous = groupBeforePatch;
          const gen = (groupPatchGen.current[action.groupId] =
            (groupPatchGen.current[action.groupId] ?? 0) + 1);
          api(`/api/groups/${action.groupId}`, {
            method: "PATCH",
            body: JSON.stringify(action.patch),
          }).catch((error) => {
            if (groupPatchGen.current[action.groupId] !== gen) return;
            if (previous) rawDispatch({ type: "groupPatched", group: previous });
            showError(error);
          });
          break;
        }
        case "setGroupMessagePin": {
          const { groupId, threadId, pinnedMessageId, expectedPinnedMessageId } = action;
          const group = stateRef.current.groups.find((candidate) => candidate.id === groupId);
          if (group?.supportsScopedMessagePins !== true || group.threadId !== threadId
            || (group.pinnedMessageId ?? null) !== expectedPinnedMessageId) break;
          // The group frame is authoritative. A failed request has no local pin to roll back.
          api(`/api/groups/${groupId}/message-pin`, {
            method: "PATCH",
            body: JSON.stringify({ threadId, pinnedMessageId, expectedPinnedMessageId }),
          }).catch(showError);
          break;
        }
        case "deleteGroup":
          api(`/api/groups/${action.groupId}`, { method: "DELETE" }).catch(showError);
          break;
        case "toggleReaction":
          api(`/api/threads/${action.threadId}/messages/${action.messageId}/reactions`, {
            method: "POST",
            body: JSON.stringify({ emoji: action.emoji, by: "user" }),
          }).catch(showError);
          break;
        case "setModel":
          if (botBeforeUpdate) {
            botPatchQueue.enqueue(action.botId, { modelSelection: action.selection }, botBeforeUpdate);
          }
          break;
        case "interrupt":
        case "interruptTurn": {
          const init: RequestInit = { method: "POST" };
          if (action.type === "interruptTurn") {
            const current = stateRef.current;
            if (!canStopBotTurn(current, action.botId, action.threadId)) {
              showError(new Error("This conversation no longer has the turn you tried to stop."));
              break;
            }
            const { threadId, expectedQueueIds } = action;
            if (expectedQueueIds !== undefined) {
              const waiting = new Set(current.pendingQueued[threadId]?.map((entry) => entry.queueId));
              if (!expectedQueueIds.length || !expectedQueueIds.every((id) => waiting.has(id))) {
                showError(new Error("The queued messages changed before they could steer this turn."));
                break;
              }
            }
            init.body = JSON.stringify({ threadId: expectedQueueIds === undefined ? threadId : { id: threadId, expectedQueueIds } });
          }
          // The server answers `stopped` — whether a live turn was actually
          // reached.  A Stop that silently matched nothing used to look
          // identical to one that worked, which is how a wedged turn could
          // swallow two minutes of presses without a word.
          api(`/api/bots/${action.botId}/interrupt`, init)
            .then((reply: any) => {
              if (reply && reply.stopped === false) {
                // Two opposite problems, so they must not share a message: a refusal
                // means the engine was asked and would not stop, which is the case
                // this endpoint exists to make visible.
                rawDispatch({
                  type: "error",
                  message: reply.refused
                    ? "The engine refused to stop that turn."
                    : "Nothing was running to stop.",
                });
              }
            })
            .catch(showError);
          break;
        }
        // tasks: the server answers with the bot AND the live transcript,
        // because switching changes which conversation is on screen
        case "requestNewTask": {
          const current = stateRef.current;
          if (!allowsMultipleBotThreads(getConversationMode(current.config))) break;
          const bot = current.bots.find((entry) => entry.id === action.botId);
          if (bot && !bot.busy && eligibleTaskApps(bot.id, current.groups).length === 0) {
            wrapped({ type: "newTask", botId: bot.id });
          }
          break;
        }
        case "newTask":
          api(`/api/bots/${action.botId}/tasks`, { method: "POST", body: JSON.stringify({ appRef: action.appRef }) })
            .then((r: any) => r?.bot && dispatch({ type: "taskSwitched", bot: r.bot }))
            .catch(showError);
          break;
        case "switchTask": {
          const bot = stateRef.current.bots.find((candidate) => candidate.id === action.botId);
          if (isThreadArchived(bot?.tasks?.find((task) => task.threadId === action.threadId)?.archivedAt)) {
            if (stateRef.current.selectedId !== action.botId) wrapped({ type: "select", id: action.botId });
            wrapped({ type: "viewThread", botId: action.botId, threadId: action.threadId });
            break;
          }
          api(`/api/bots/${action.botId}/tasks/${action.threadId}`, { method: "POST" })
            .then((r: any) => r?.bot && dispatch({ type: "taskSwitched", bot: r.bot }))
            .catch(showError);
          break;
        }
        case "renameTask":
          api(`/api/bots/${action.botId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ title: action.title }),
          }).catch(showError);
          break;
        case "snoozeTask":
          // The key has to be present for a wake: the harness reads an
          // absent field as "leave the snooze alone", and JSON.stringify
          // would drop an undefined.
          api(`/api/bots/${action.botId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ snoozedUntil: action.snoozedUntil }),
          }).catch(showError);
          break;
        case "archiveTask": {
          const { botId, threadId, archived } = action;
          const bot = stateRef.current.bots.find((candidate) => candidate.id === botId);
          const task = bot?.tasks?.find((candidate) => candidate.threadId === threadId);
          if (!bot || !task || isThreadArchived(task.archivedAt) === archived) break;
          if (archived && archiveBlocked(bot, threadId, stateRef.current.routineRuns)) {
            showError(new Error("Finish the turn or answer its request before archiving this conversation."));
            break;
          }
          const previousArchivedAt = task.archivedAt;
          void threadArchive.setArchived(botId, task, archived).then((receipt) => {
            if (receipt) rawDispatch({
              type: "taskArchiveConfirmed", botId, threadId, archivedAt: receipt.archivedAt, previousArchivedAt,
            });
          }).catch(showError);
          break;
        }
        case "deleteTask":
          api(`/api/bots/${action.botId}/tasks/${action.threadId}`, { method: "DELETE" })
            .then((r: any) => r?.bot && dispatch({ type: "taskSwitched", bot: r.bot }))
            .catch(showError);
          break;
        // Channel tasks mirror bot tasks, but hydrate the whole channel so
        // switching atomically replaces its transcript, folder and pin.
        case "newGroupTask":
          api(`/api/groups/${action.groupId}/tasks`, { method: "POST", body: "{}" })
            .then((r: any) => r?.group && dispatch({ type: "groupPatched", group: r.group }))
            .catch(showError);
          break;
        case "switchGroupTask":
          api(`/api/groups/${action.groupId}/tasks/${action.threadId}`, { method: "POST" })
            .then((r: any) => r?.group && dispatch({ type: "groupPatched", group: r.group }))
            .catch(showError);
          break;
        case "renameGroupTask":
          api(`/api/groups/${action.groupId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ title: action.title }),
          }).catch(showError);
          break;
        case "moveGroupTask":
          api(`/api/groups/${action.groupId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ groupId: action.toGroupId }),
          }).then(() => rawDispatch(action)).catch(showError);
          break;
        case "moveGroupTaskToBot":
          api(`/api/groups/${action.groupId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ botId: action.botId }),
          }).then(() => rawDispatch(action)).catch(showError);
          break;
        case "mergeTasks":
          api(`/api/bots/${action.botId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ mergeInto: action.intoThreadId }),
          }).then(() => rawDispatch(action)).catch(showError);
          break;
        case "mergeAllBotTasks": {
          const bot = stateRef.current.bots.find((candidate) => candidate.id === action.botId);
          if (bot?.tasks?.some((task) => isThreadArchived(task.archivedAt))) {
            const error = "Restore archived conversations before merging all threads.";
            showError(new Error(error));
            action.onSettled?.(null, error);
            break;
          }
          api(`/api/bots/${action.botId}/merge-threads`, {
            method: "POST",
            body: JSON.stringify({ intoThreadId: action.intoThreadId }),
          })
            .then((body) => {
              // The answer crosses the HTTP boundary through a deliberately
              // generic helper, so it is narrowed before anything in it is
              // believed.
              const parsed = MergeAllBotTasksResponseSchema.safeParse(body);
              if (!parsed.success) throw new Error("The merge answer was not in the expected shape.");
              const { bot, merged, skipped } = parsed.data;
              rawDispatch(action);
              // The server's own list of conversations is the truth about
              // what stayed behind, so the roster takes it rather than the
              // guess the optimistic paint made.
              dispatch({
                type: "mergeApplied",
                botId: bot.id,
                threadId: bot.threadId,
                tasks: bot.tasks ?? [],
              });
              // The merge folded conversations into the destination, so the
              // destination's own transcript is the one on screen now, and
              // it is in none of what arrived: the answer carries the
              // roster, and the frames carry only the folded-in batch.  So
              // the destination's page is fetched here, and it lands with
              // its pagination flag, so the older messages of a long
              // conversation stay reachable.
              void api(`/api/threads/${action.intoThreadId}/messages?limit=${PAGE_SIZE}`)
                .then((pageBody) => {
                  const page = threadMessagesPageSchema.safeParse(pageBody);
                  if (!page.success) throw new Error("The conversation page was not in the expected shape.");
                  rawDispatch({
                    type: "earlierLoaded",
                    threadId: action.intoThreadId,
                    messages: page.data.messages ?? [],
                    hasMore: page.data.hasMore === true,
                  });
                })
                .catch((error) => {
                  console.warn(
                    "Failed to load the merged conversation",
                    error instanceof Error ? error.message : "unknown error",
                  );
                });
              action.onSettled?.({ merged, skipped }, null);
            })
            .catch((error) => {
              showError(error);
              action.onSettled?.(null, error instanceof Error ? error.message : String(error));
              // The optimistic paint moved the bot to the chosen conversation
              // and dropped the transcript it was showing, so a merge that
              // failed has to put the server's own state back rather than
              // leave an empty chat under a conversation that never changed.
              api("/api/bots")
                .then((body) => {
                  const list = botListSchema.safeParse(body);
                  if (!list.success) throw new Error("The bot list was not in the expected shape.");
                  // One record that does not fit must not cancel the whole
                  // list: the bot that failed is picked out first and
                  // validated on its own.
                  const candidate = list.data.bots?.find((entry) => entry.id === action.botId);
                  if (!candidate) return;
                  const restored = botRestoreSchema.safeParse(candidate);
                  if (!restored.success) throw new Error("The bot was not in the expected shape.");
                  const current = stateRef.current.bots.find((entry) => entry.id === action.botId);
                  if (!current) return;
                  // the server's own conversation list and transcript win; the
                  // rest of the bot is what this client already holds
                  rawDispatch({
                    type: "botPatched",
                    bot: {
                      ...current,
                      ...restored.data,
                      messages: restored.data.messages ?? current.messages,
                    },
                  });
                })
                .catch((restoreError) => {
                  console.warn(
                    "Failed to restore the bot after a merge did not work",
                    restoreError instanceof Error ? restoreError.message : "unknown error",
                  );
                });
            });
          break;
        }
        case "moveTaskToBot":
          api(`/api/bots/${action.botId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ botId: action.toBotId }),
          }).then(() => rawDispatch(action)).catch(showError);
          break;
        case "moveTaskToGroup":
          api(`/api/bots/${action.botId}/tasks/${action.threadId}`, {
            method: "PATCH",
            body: JSON.stringify({ groupId: action.toGroupId }),
          }).then(() => rawDispatch(action)).catch(showError);
          break;
        case "deleteGroupTask":
          api(`/api/groups/${action.groupId}/tasks/${action.threadId}`, { method: "DELETE" })
            .then((r: any) => r?.group && dispatch({ type: "groupPatched", group: r.group }))
            .catch(showError);
          break;
        case "interruptGroup":
          api(`/api/groups/${action.groupId}/interrupt`, { method: "POST" }).catch(showError);
          break;
        case "updateBot": {
          if (botBeforeUpdate) {
            botPatchQueue.enqueue(action.botId, action.patch, botBeforeUpdate);
          }
          break;
        }
        case "viewThread": {
          const { botId, threadId } = action;
          if (!threadId) break;
          const current = stateRef.current;
          // Only a retained, non-active thread needs its own page; the
          // active thread already lives on the bot.  Reading never
          // consults busy — that guard stays on switching alone.  The
          // ownership check mirrors the reducer: a thread the bot does
          // not list is never fetched or cached from here.
          if (!ownsRetainedThread(current, botId, threadId) || current.threadTranscripts[threadId]) break;
          const pending = threadFetchInFlight.current.get(threadId);
          if (pending?.botId === botId) break;
          pending?.load.cancel();
          const load = beginFirstLoad("Loading this conversation timed out.\u00A0 Open it again to retry.");
          threadFetchInFlight.current.set(threadId, { botId, load });
          const isCurrent = () => threadFetchInFlight.current.get(threadId)?.load === load;
          load.request(`/api/threads/${encodeURIComponent(threadId)}/messages?limit=${INITIAL_PAGE}`)
            .then((page: { messages?: Message[]; hasMore?: boolean }) => {
              if (!isCurrent() || load.signal.aborted) return;
              rawDispatch({
                type: "threadTranscriptLoaded",
                botId,
                threadId,
                messages: page?.messages ?? [],
                hasMore: page?.hasMore === true,
              });
            })
            .catch((error) => {
              if (!isCurrent()) return;
              rawDispatch({
                type: "threadTranscriptFailed",
                botId,
                threadId,
                error: error instanceof Error ? error.message : String(error),
              });
              if (ownsRetainedThread(stateRef.current, botId, threadId)) showError(error);
            })
            .finally(() => {
              load.finish();
              if (isCurrent()) threadFetchInFlight.current.delete(threadId);
            });
          break;
        }
        case "loadEarlier": {
          const current = stateRef.current;
          const conversation =
            current.bots.find((bot) => bot.threadId === action.threadId) ??
            current.groups.find((group) => group.threadId === action.threadId);
          const oldest = conversation?.messages[0]?.id ?? current.threadTranscripts[action.threadId]?.[0]?.id;
          // nothing loaded yet means the hydrate is still in flight; it will
          // bring the tail and the flag, and the pill will be there after
          if (!oldest || current.loadingEarlier[action.threadId]) break;
          rawDispatch({ type: "earlierLoading", threadId: action.threadId });
          api(`/api/threads/${action.threadId}/messages?limit=${PAGE_SIZE}&before=${encodeURIComponent(oldest)}`)
            .then((page: { messages?: Message[]; hasMore?: boolean }) =>
              rawDispatch({
                type: "earlierLoaded",
                threadId: action.threadId,
                messages: page?.messages ?? [],
                hasMore: page?.hasMore === true,
              }),
            )
            // a failed page must not leave the pill spinning forever; the
            // reader can click again
            .catch(() =>
              rawDispatch({ type: "earlierLoaded", threadId: action.threadId, messages: [], hasMore: true }),
            );
          break;
        }
        default:
          break;
      }
    };
    return wrapped;
  }, [botPatchQueue, threadArchive]);

  // ── initial load + SSE fold ──────────────────────────────────────────
  useEffect(() => {
    let alive = true;
    const loadAll = async (
      load: ReturnType<typeof beginFirstLoad>,
      botEpochAtFetch: Record<string, number>,
      groupEpochAtFetch: Record<string, number>,
    ) => {
      const isCurrent = () => alive && !load.signal.aborted;
      const requests = [
        {
          label: "bots",
          request: load.request(`/api/bots?messages=${INITIAL_PAGE}`).then(({ bots, groups, computerControl }) => {
            if (!isCurrent()) return;
            const overlays: Record<string, BotUpdatePatch> = {};
            for (const bot of bots ?? []) {
              const overlay = botPatchQueue.overlayFor(bot.id);
              if (Object.keys(overlay).length) overlays[bot.id] = overlay;
            }
            cancelRetainedThreadLoads();
            rawDispatch({
              type: "hydrate",
              bots,
              groups: groups ?? [],
              computerControl: computerControl ?? {},
              overlays,
              botEpochAtFetch,
              groupEpochAtFetch,
            });
          }),
        },
        {
          label: "engines",
          request: load.request("/api/instances")
            .then(({ instances, describedAt }) => isCurrent() && rawDispatch({ type: "instances", instances, describedAt })),
        },
        {
          label: "settings",
          request: load.request("/api/config")
            .then((config) => isCurrent() && rawDispatch({ type: "configStatus", config })),
        },
        {
          label: "routines",
          request: load.request("/api/routines")
            .then(({ routines, runs }) => isCurrent() && rawDispatch({ type: "routinesHydrated", routines, runs })),
        },
        {
          label: "webhooks",
          request: load.request("/api/webhooks").then(
            ({ webhooks, attempts, ingress }) =>
              isCurrent() && rawDispatch({ type: "webhooksHydrated", webhooks, attempts: attempts ?? [], ingress }),
          ),
        },
        {
          label: "resource triggers",
          request: load.request("/api/resource-triggers")
            .then(({ triggers }) => isCurrent() && rawDispatch({ type: "resourceTriggersHydrated", triggers: triggers ?? [] })),
        },
        // Background jobs: the full set, so a reconnect that could not
        // replay the frames it missed is right again at once.
        {
          label: "jobs",
          request: load.request("/api/jobs").then(({ jobs }) => isCurrent() && rawDispatch({ type: "jobsHydrated", jobs: jobs ?? [] })),
        },
      ];
      await runHydrationRequests(requests);
    };

    // A snapshot and the live fold have to meet at a defined boundary. Start
    // hydration only after the stream says hello, queue frames that arrive
    // while the REST snapshot is in flight, then apply them on top. Otherwise
    // a late hydrate can overwrite a newer event, or an event can land between
    // an eager request and the stream opening and disappear entirely.
    let hydrated = false;
    let hydrationLoad: ReturnType<typeof beginFirstLoad> | null = null;
    let hydrationFailed = false;
    let hydrationRetryAttempts = 0;
    let hydrationRetry: ReturnType<typeof setTimeout> | null = null;
    let rehydrateRequested = false;
    const pendingFrames: any[] = [];
    let handleFrame: (frame: any) => void;
    const hydrate = (supersede = false) => {
      if (!alive) return;
      if (hydrationLoad) {
        // A new connection gap invalidates the snapshot already in flight.
        if (supersede) {
          rehydrateRequested = true;
          hydrationLoad.cancel();
        }
        return;
      }
      if (hydrationRetry) {
        clearTimeout(hydrationRetry);
        hydrationRetry = null;
      }
      const load = beginFirstLoad("Refreshing saved data timed out.");
      hydrationLoad = load;
      hydrated = false;
      rawDispatch({ type: "hydrationStarted" });
      const botEpochAtFetch = { ...stateRef.current.botEpoch };
      const groupEpochAtFetch = { ...stateRef.current.groupEpoch };
      void loadAll(load, botEpochAtFetch, groupEpochAtFetch)
        .then(() => {
          if (!alive || load.signal.aborted) return;
          hydrationFailed = false;
          hydrationRetryAttempts = 0;
          rawDispatch({ type: "hydrationReady" });
        })
        .catch((error) => {
          if (!alive || rehydrateRequested) return;
          hydrationFailed = true;
          const retryDelays = [1_000, 3_000, 10_000] as const;
          const delay = retryDelays[hydrationRetryAttempts++] ?? null;
          const reason = load.signal.aborted ? load.signal.reason : error;
          rawDispatch({
            type: "hydrationFailed",
            message: reason instanceof Error ? reason.message : "Could not refresh saved data.",
            retryAt: delay === null ? null : Date.now() + delay,
          });
          if (delay !== null) hydrationRetry = setTimeout(hydrate, delay);
        })
        .finally(() => {
          load.finish();
          if (!alive) return;
          hydrationLoad = null;
          if (rehydrateRequested) {
            rehydrateRequested = false;
            hydrate();
            return;
          }
          hydrated = true;
          for (const frame of pendingFrames.splice(0)) handleFrame(frame);
        });
    };
    // If SSE is unavailable, the app should still show its saved state. A
    // later first hello hydrates again because it cannot prove there was no
    // gap before that connection opened.
    const hydrationFallback = setTimeout(hydrate, 1_000);

    const es = new EventSource("/api/events?screens=off");
    // The hydrate decision belongs to the hello frame, not to onopen: the
    // server replays what we missed when it can, and re-downloading every
    // transcript on a reconnect it already covered is pure waste.
    es.onopen = () => rawDispatch({ type: "connected", value: true });
    es.onerror = () => {
      documentFeedback.reconnect();
      threadArchive.reset();
      rawDispatch({ type: "connected", value: false });
    };
    handleFrame = (frame) => {
      switch (frame.kind) {
        case "message": {
          rawDispatch({ type: "messageAdded", threadId: frame.threadId, message: frame.message });
          if (frame.message?.role === "user" && typeof frame.message.queueId === "string") {
            rawDispatch({
              type: "consumePendingQueued",
              threadId: frame.threadId,
              queueId: frame.message.queueId,
            });
          }
          // a settled assistant bubble replaces the in-flight stream
          if (frame.message?.role === "bot" && frame.message?.kind === "text") {
            clearStream(frame.threadId);
            // Auto-speak lives HERE rather than in the chat view so a bot
            // you switched away from still reads its answer out — which is
            // the whole point of listening while you do something else. A
            // Auto-speak is disabled during any call. Call mode owns both the
            // singleton speaker and microphone ordering for its whole lifetime.
            const owner = stateRef.current.bots.find((b) => b.threadId === frame.threadId || b.tasks?.some((t) => t.threadId === frame.threadId));
            if (owner && stateRef.current.config?.tts?.enabled !== false && (owner.speechDevices ? owner.speechDevices.includes("mac") : owner.speakReplies) && currentCall() === null && frame.message.text?.trim()) {
              // The reply as stored: the harness owns what is read, and the
              // speaker's local fallback picks the written or voice half
              // by the bot's mode.
              void speaker.speak(frame.message.text, {
                botId: owner.id,
                messageId: frame.message.id,
                threadId: frame.threadId,
                // This Mac's own voice: its override, else the shared one.
                voiceId: voiceForDevice(owner, "mac"),
                scriptKind: voiceScriptKind(owner),
                enqueue: true,
              });
            }
          }
          break;
        }
        case "message.patch":
          rawDispatch({ type: "messagePatched", threadId: frame.threadId, message: frame.message });
          break;
        case "messages":
          rawDispatch({ type: "messagesAdded", threadId: frame.threadId, messages: frame.messages });
          break;
        // An update runs detached and takes minutes; the harness pushes a
        // new status on every step so the Updates card and the floating
        // banner follow it live.  It is not reducer state — only the two
        // update components want it — so it goes out as a window event
        // rather than growing the store.
        case "update.status":
          window.dispatchEvent(new CustomEvent(UPDATE_STATUS_EVENT, { detail: frame.status }));
          break;
        case "thread":
          rawDispatch({ type: "threadActive", threadId: frame.threadId, activeLeafId: frame.activeLeafId });
          // a rewind also invalidates any half-streamed text from the old branch
          clearStream(frame.threadId);
          break;
        case "bot": {
          const bot = frame.bot as BotAnnouncement;
          // reading the selected chat clears its badge immediately
          if (bot.unread && bot.id === stateRef.current.selectedId) {
            bot.unread = false;
            botPatchQueue.enqueue(bot.id, { unread: false }, bot);
          }
          rawDispatch({
            type: "botPatched",
            bot: applyBotPatch(bot, botPatchQueue.overlayFor(bot.id)),
          });
          break;
        }
        case "group": {
          const group = frame.group as Partial<Group> & { id: string };
          // reading the selected room clears its badge immediately
          if (group.unread && group.id === stateRef.current.selectedId) {
            group.unread = false;
            fetch(`/api/groups/${group.id}`, {
              method: "PATCH",
              headers: { "content-type": "application/json" },
              body: JSON.stringify({ unread: false }),
            }).catch(() => {});
          }
          rawDispatch({ type: "groupPatched", group });
          break;
        }
        // the harness decided this was worth interrupting for; the toggle
        // in each bot's settings is what gates it, server-side
        case "notify":
          // the wrapped dispatch, not rawDispatch: `select` clears the badge
          // in local state either way, but only the wrapper PATCHes
          // unread:false back. Opening a bot from its own notification and
          // watching the badge return on the next hydration is exactly the
          // bug that makes notifications feel broken.
          showNotification(
            frame.notification,
            (target) => openNotificationTarget(dispatch, target, stateRef.current),
            stateRef.current.bots.find((bot) => bot.id === frame.notification.botId)?.avatarUrl,
          );
          break;
        case "group.deleted":
          rawDispatch({ type: "groupDeleted", groupId: frame.groupId });
          break;
        case "routine":
          rawDispatch({ type: "routinePatched", routine: frame.routine });
          break;
        case "routine.deleted":
          rawDispatch({ type: "routineDeleted", routineId: frame.routineId });
          break;
        case "routine.run":
          rawDispatch({ type: "routineRunPatched", run: frame.run });
          break;
        case "webhook":
          rawDispatch({ type: "webhookPatched", webhook: frame.webhook });
          break;
        case "webhook.attempt":
          rawDispatch({ type: "webhookAttempted", attempt: frame.attempt });
          break;
        case "webhook.deleted":
          rawDispatch({ type: "webhookDeleted", webhookId: frame.webhookId });
          break;
        case "resource-trigger":
          rawDispatch({ type: "resourceTriggerPatched", trigger: frame.trigger });
          break;
        case "resource-trigger.deleted":
          rawDispatch({ type: "resourceTriggerDeleted", triggerId: frame.triggerId });
          break;
        // a thread's whole job set (debounced on the server); never output
        case "jobs":
          if (typeof frame.threadId === "string" && Array.isArray(frame.jobs)) {
            rawDispatch({ type: "jobsFrame", threadId: frame.threadId, jobs: frame.jobs });
          }
          break;
        case "runtime": {
          const event = frame.event;
          // the Trajectory tab's door: free unless that thread's tab is open
          publishRuntimeEvent(event);
          if (event.type === "content.delta") {
            // A helper's prose belongs on its card, not in the bot's bubble.
            if (event.subagentId) break;
            // Batch token deltas per animation frame (t3code-style): a fast
            // stream dispatches once per frame instead of once per token, so
            // the app tree re-renders at most ~60x/s while streaming.
            const buf = deltaBuffer.current;
            const entry = buf.get(event.threadId) ?? { text: "", reasoning: "" };
            if (event.streamKind === "assistant_text") entry.text += event.delta;
            else if (event.streamKind === "reasoning_text") entry.reasoning += event.delta;
            buf.set(event.threadId, entry);
            if (deltaFlush.current === null) {
              deltaFlush.current = requestAnimationFrame(() => {
                deltaFlush.current = null;
                flushDeltas();
              });
            }
          } else if (event.type === "turn.completed") {
            // flush any buffered tail before clearing so no tokens are lost
            flushDeltas();
            clearStream(event.threadId);
          }
          break;
        }
        case "screen":
          rawDispatch({ type: "screenFrame", botId: frame.botId, png: frame.png, mime: frame.mime ?? "image/png" });
          break;
        case "computer":
          rawDispatch({ type: "provisioning", botId: frame.botId, on: frame.state === "provisioning" });
          break;
        case "computer-control":
          rawDispatch({
            type: "computerControl",
            botId: frame.botId,
            held: frame.held === true,
            helpReason: typeof frame.helpReason === "string" ? frame.helpReason : null,
          });
          break;
        case "bot.deleted":
          botPatchQueue.cancel(frame.botId);
          rawDispatch({ type: "deleteBot", botId: frame.botId });
          break;
        // a key changed and the fleet hot-reloaded — refresh the picker so
        // newly available providers un-dim immediately
        case "config":
          rawDispatch({
            type: "configStatus",
            config: configStatusFromFrame(frame),
          });
          api("/api/instances")
            .then(({ instances, describedAt }) => rawDispatch({ type: "instances", instances, describedAt }))
            .catch(() => {});
          break;
        // A describe finished on the server (a background sweep behind a
        // stale answer, or a slow engine's probe landing late).  Applied
        // directly — re-fetching here would only start another sweep.
        case "instances":
          if (Array.isArray(frame.instances)) {
            rawDispatch({ type: "instances", instances: frame.instances, describedAt: frame.describedAt });
          }
          break;
      }
    };
    es.onmessage = (raw) => {
      if (!alive) return;
      let frame: any;
      try {
        frame = JSON.parse(raw.data);
      } catch {
        return;
      }
      // `hello` is the snapshot boundary. A false `resumed` means the server
      // could not fill the gap, so queue subsequent frames behind a hydrate.
      if (frame.kind === "hello") {
        clearTimeout(hydrationFallback);
        if (frame.resumed !== true) {
          documentFeedback.reconnect();
          threadArchive.reset();
          cancelRetainedThreadLoads(true);
          // The events missed while disconnected are not coming back over the
          // stream: an open Trajectory tab re-reads its thread's log.
          publishRuntimeGap();
          // The snapshot replaces the pre-gap transcript.  Discard both
          // rendered fragments and queued deltas from that older boundary.
          deltaBuffer.current.clear();
          if (deltaFlush.current !== null) {
            cancelAnimationFrame(deltaFlush.current);
            deltaFlush.current = null;
          }
          setStream(EMPTY_STREAM);
          pendingFrames.length = 0;
          // A harness that restarted stamps from its own clock, which a
          // backwards correction can leave below the last process's final
          // stamp.  Keep the engine list, drop the mark, so the hydrate's
          // fetch (and later pushes) are not discarded as "older".
          rawDispatch({ type: "instancesOrderReset" });
        }
        if (shouldHydrateAfterHello(frame.resumed === true, hydrationFailed)) hydrate(frame.resumed !== true);
        return;
      }
      if (hydrated) handleFrame(frame);
      else pendingFrames.push(frame);
    };
    return () => {
      alive = false;
      hydrationLoad?.cancel();
      cancelRetainedThreadLoads();
      documentFeedback.reconnect();
      threadArchive.reset();
      clearTimeout(hydrationFallback);
      if (hydrationRetry) clearTimeout(hydrationRetry);
      es.close();
    };
  }, [cancelRetainedThreadLoads, documentFeedback, threadArchive]);

  // Re-probe the engines on demand. A CLI installed while the app is running
  // is invisible until something asks again — the setup screens expose this
  // as "Check again" so the user isn't told to restart when a refresh will do.
  //
  // Every describe() spawns `--version`/auth/model-discovery per CLI, which
  // costs real seconds on a machine with many engines installed — so this
  // rides the registry's maxAgeMs memo by default (server/index.ts caps it at
  // 15s) the same as the passive callers below (initial hydrate, the `config`
  // SSE push, the throttled focus probe). `fresh: true` is for a caller that
  // just changed something the memo wouldn't know about yet — an explicit
  // "Check again"/"Refresh" click, or a just-saved CLI/fullAuto override.
  const refreshInstances = useCallback(async (opts?: { fresh?: boolean }) => {
    try {
      const { instances, describedAt } = await api(opts?.fresh ? "/api/instances?fresh=1" : "/api/instances");
      rawDispatch({ type: "instances", instances, describedAt });
    } catch {
      /* offline or server down — the existing list stays */
    }
  }, []);

  // Installing a CLI or signing one in happens in a terminal, outside this
  // window — so the moment the user comes back is exactly when our engine
  // snapshot is most likely stale. Re-probe on focus, throttled so that
  // ordinary alt-tabbing doesn't spawn a `--version` call per switch.
  const lastFocusProbe = useRef(0);
  useEffect(() => {
    const onFocus = () => {
      const now = Date.now();
      if (now - lastFocusProbe.current < 3000) return;
      lastFocusProbe.current = now;
      void refreshInstances();
    };
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, [refreshInstances]);

  const flushBotPatches = useCallback(
    (botId: string) => botPatchQueue.flush(botId),
    [botPatchQueue],
  );
  const confirmBotPatches = useCallback(
    async (botId: string): Promise<BotAnnouncement | null> => {
      const saved = await botPatchQueue.flushConfirmed(botId);
      if (saved) return saved;
      // Nothing was queued and no save ever drained through this queue:
      // the bot in state is the server's bot as last broadcast.
      return stateRef.current.bots.find((candidate) => candidate.id === botId) ?? null;
    },
    [botPatchQueue],
  );
  const value = useMemo(
    () => ({ state, dispatch, documentFeedback, flushBotPatches, confirmBotPatches, refreshInstances }),
    [state, dispatch, documentFeedback, flushBotPatches, confirmBotPatches, refreshInstances],
  );
  return (
    <StoreContext.Provider value={value}>
      <StreamContext.Provider value={stream}>{children}</StreamContext.Provider>
    </StoreContext.Provider>
  );
}

export function useStore() {
  const ctx = useContext(StoreContext);
  if (!ctx) throw new Error("useStore outside provider");
  return ctx;
}

export function formatTime(at: number) {
  return new Date(at).toLocaleTimeString([], {
    hour: "numeric",
    minute: "2-digit",
  });
}
