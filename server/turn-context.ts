// Building the text a driver actually receives. Two situations force an
// inline replay of the active branch: a rewind (the visible branch
// changed) and a fresh engine (this instance has no session here — the
// user switched the bot's model mid-thread). They coincide today but are
// distinct markers on purpose: rewound also invalidates OTHER instances'
// cursors, fresh does not.
import {
  DEFAULT_CONTEXT_POLICY,
  DEFAULT_HYBRID_EXCHANGES,
  type ContextBudgetKind,
  type ContextPolicy,
} from "../shared/bot-profile.ts";

export interface TurnContextInput {
  /** the user's new message */
  text: string;
  /** settled text turns on the active branch, oldest first, capped upstream */
  transcript: Array<{ role: "user" | "assistant"; text: string }>;
  /** the visible branch changed (edit / version switch) */
  rewound: boolean;
  /** this driver instance has no session cursor for this thread */
  fresh: boolean;
  /** transcript-replay drivers get history via SendTurnInput.transcript instead */
  replaysNatively: boolean;
  /** Optional exchange limit (complete prompt/reply exchanges kept verbatim). */
  keepExchanges?: number;
  /** Compaction policy: hybrid (default), summarize, or cutoff. */
  contextPolicy?: ContextPolicy;
  /** Pre-computed or rolling summary note for older omitted history. */
  summaryNote?: string;
  /** How many of this transcript's leading messages `summaryNote` covers.
   *  Those messages are never replayed verbatim while the note stands:
   *  the watermark a compaction persisted holds at replay until it is
   *  cleared (Revert), even when the resolved budget drops nothing on its
   *  own.  Beyond the covered count the omission marker rides along, so a
   *  stale note never stands in for history it does not summarize. */
  summaryCoveredMessages?: number;
  /** Cap on replayed messages, applied AFTER the exchange slice and the
   *  summary watermark:  compaction is resolved against the full path
   *  first, and only then is the surviving tail windowed, so a stored
   *  summary's covered prefix is never silently discarded by the window
   *  before the budget sees it — and the note (or omission marker) is
   *  presented whenever the window drops history beyond the summary. */
  windowMessages?: number;
}

/** The profile fields compaction resolution reads.  A bot record carries
 *  them all; nothing else about the bot matters here. */
export interface CompactionProfile {
  contextPolicy?: ContextPolicy;
  contextBudgetKind?: ContextBudgetKind;
  contextBudgetValue?: number;
  maxHistoryTurns?: number;
}

/** The replay policy a bot runs under, and its exchange limit if it has one. */
export interface BotCompactionSettings {
  contextPolicy: ContextPolicy;
  keepExchanges: number | undefined;
}

/** Resolve a bot's compaction settings: the policy that shapes replay and
 *  the exchange limit it replays under, if any.  An Off budget resolves to
 *  NO exchange limit — replay is then bounded only by the byte budget and
 *  by a stored summary's watermark, never by an exchange count. */
export function resolveBotCompactionSettings(bot: CompactionProfile): BotCompactionSettings {
  const contextPolicy: ContextPolicy = bot.contextPolicy ?? DEFAULT_CONTEXT_POLICY;
  let keepExchanges: number | undefined;
  if (bot.contextBudgetKind === "off") {
    keepExchanges = undefined;
  } else if (bot.contextBudgetKind === "exchanges") {
    keepExchanges = bot.contextBudgetValue ?? DEFAULT_HYBRID_EXCHANGES;
  } else if (bot.contextBudgetKind === "tokens") {
    keepExchanges = bot.maxHistoryTurns !== undefined ? Math.ceil(bot.maxHistoryTurns / 2) : DEFAULT_HYBRID_EXCHANGES;
  } else if (bot.maxHistoryTurns !== undefined) {
    // A legacy cap counts turns (messages);  an exchange is two of them.
    keepExchanges = Math.ceil(bot.maxHistoryTurns / 2);
  } else {
    // No budget kind and no saved cap:  the settings screens show this state
    // as keeping everything, so replay stays unbounded.
    keepExchanges = undefined;
  }
  return { contextPolicy, keepExchanges };
}

/** The bot-record fields a compaction application reads besides the
 *  profile:  which conversation is on screen, the summary the bot
 *  already holds, and a staged manual request.  A bot record carries
 *  them all; nothing else about the bot matters here. */
export interface CompactionSubject {
  /** The conversation the bot is currently showing. */
  threadId: string;
  contextSummary?: { threadId: string } | null | undefined;
  /** A manual compaction staged while the bot was working, applied at
   *  the next safe turn settle boundary. */
  pendingManualCompaction?: boolean;
  /** The conversation a staged manual compaction was requested on,
   *  recorded with the request:  the bot may be showing a different
   *  conversation by the time the staged request settles, and the
   *  compaction belongs to the conversation it was pressed on. */
  pendingManualCompactionThreadId?: string;
}

/** Which conversation a compaction applies to.  An immediate compaction
 *  applies to the conversation on screen.  A staged one applies to the
 *  conversation it was requested on — the target recorded with the
 *  request — even when the bot has since switched conversations:
 *  applying it to whichever conversation is current at the settle
 *  would compact a conversation nobody asked to compact, and the
 *  summary it persisted would displace the pressed conversation's.
 *  A staged request recorded before targets were kept falls back to
 *  the conversation on screen, as it did then. */
export function compactionTargetThreadId(bot: CompactionSubject, manual: boolean): string {
  if (manual && bot.pendingManualCompaction && bot.pendingManualCompactionThreadId) {
    return bot.pendingManualCompactionThreadId;
  }
  return bot.threadId;
}

/** The summary a compaction persists, in the bot record's own shape. */
export interface CompactionSummary {
  threadId: string;
  /** Undefined under cutoff:  coverage persists without a note. */
  text?: string;
  coveredMessages: number;
  coveredMessageIds: string[];
  coveredPrefixHash: string;
  method: ContextPolicy;
  updatedAt: number;
  manual: boolean;
}

export interface CompactionPlan {
  compacted: boolean;
  /** The conversation the compaction was planned for. */
  targetThreadId: string;
  /** The summary to persist, when the compaction takes effect. */
  summary?: CompactionSummary;
  /** A different conversation whose summary this write displaces:
   *  the bot holds ONE summary, so an effective compaction on one
   *  conversation replaces the summary another conversation was
   *  compacted under, and that conversation's sessions are stale the
   *  same way the target's are. */
  displacedSummaryThreadId?: string;
}

/** A message on a conversation's active path, as the store returns
 *  them:  the compaction reads the settled text turns only. */
export interface CompactionPathMessage {
  id: string;
  role: string;
  kind: string;
  text?: string | null;
  command?: unknown;
}

/** Plan a compaction:  the whole decision the Compact Now endpoint and
 *  the staged settle sites apply — which conversation (see
 *  compactionTargetThreadId), what its settled transcript drops under
 *  the bot's resolved budget, the note the policy builds, and the
 *  coverage provenance the dispatch will validate.  It lives here,
 *  beside the settings resolution and the payload builders, so the
 *  endpoint's write and the tests drive this one function instead of
 *  copies of it.  The caller performs the plan's effects:  persist
 *  `summary`, clear the staged request, and request a rebuild for the
 *  target conversation — and for the displaced one, when named. */
export function planBotCompaction(input: {
  bot: CompactionProfile & CompactionSubject;
  manual: boolean;
  /** The active path of the conversation it is given, oldest first. */
  activeMessages: (threadId: string) => ReadonlyArray<CompactionPathMessage>;
  buildNote: (droppedTexts: string[], droppedCount: number) => string;
  now: number;
}): CompactionPlan {
  const { bot, manual } = input;
  const targetThreadId = compactionTargetThreadId(bot, manual);
  const { contextPolicy, keepExchanges } = resolveBotCompactionSettings(bot);
  const keep = keepExchanges ?? DEFAULT_HYBRID_EXCHANGES;
  const displacedSummaryThreadId =
    bot.contextSummary && bot.contextSummary.threadId !== targetThreadId ? bot.contextSummary.threadId : undefined;
  const activeMessages = input.activeMessages(targetThreadId);
  const settled = activeMessages.filter((m) => m.kind === "text" && m.text && !m.command);
  const transcript = settled.map((m) => ({
    role: m.role === "user" || m.role === "system" ? ("user" as const) : ("assistant" as const),
    text: m.text ?? "",
  }));
  const { dropped } = sliceTailExchanges(transcript, keep);
  if (dropped.length === 0) return { compacted: false, targetThreadId };
  const summaryNote =
    contextPolicy === "cutoff"
      ? undefined
      : input.buildNote(
          dropped.map((m) => m.text),
          dropped.length,
        );
  // Coverage is persisted for every policy, with or without a note:
  // under cutoff there is no summary text, but the covered prefix must
  // still drop at replay or the compaction changed nothing while
  // reporting success.  The dropped slice is the transcript's leading
  // prefix, so its provenance is the same-length prefix of the settled
  // messages — the dispatch validates it against the active replay
  // prefix before applying either the note or the count.
  const coverage = compactionCoverageFor(
    settled.slice(0, dropped.length).map((m) => ({ id: m.id, text: m.text ?? "" })),
  );
  return {
    compacted: true,
    targetThreadId,
    displacedSummaryThreadId,
    summary: {
      threadId: targetThreadId,
      // Undefined under cutoff:  coverage persists without a note.
      text: summaryNote,
      coveredMessages: dropped.length,
      coveredMessageIds: coverage.coveredMessageIds,
      coveredPrefixHash: coverage.coveredPrefixHash,
      method: contextPolicy,
      updatedAt: input.now,
      manual,
    },
  };
}

/** Does this engine need the thread replayed to it? True when a DIFFERENT
 * instance ran the last turn here — a cursor of our own is not enough,
 * because it only proves we once had a session covering some prefix of the
 * thread; every turn another engine took since is missing from it. Tasks
 * from before `lastInstanceId` existed fall back to the cursor map: a lone
 * cursor that is ours means a single-engine thread we can keep resuming;
 * anything else is ambiguous, and replaying is the safe side of ambiguous.
 * Gated on a prior USER turn: a new bot's thread is seeded with its own
 * greeting, and that alone is nothing to join. */
export function engineIsFresh(input: {
  instanceId: string;
  lastInstanceId: string | undefined;
  resumeCursors: Record<string, unknown>;
  transcript: Array<{ role: "user" | "assistant"; text: string }>;
}): boolean {
  const { instanceId, lastInstanceId, resumeCursors, transcript } = input;
  if (!transcript.some((m) => m.role === "user")) return false;
  if (lastInstanceId !== undefined) return lastInstanceId !== instanceId || resumeCursors[instanceId] === undefined;
  const cursorIds = Object.keys(resumeCursors);
  return !(cursorIds.length === 1 && cursorIds[0] === instanceId);
}

export const REWOUND_PREAMBLE =
  "[The user rewound this conversation (edited a message or switched to another version). Everything before this point was replaced by the following history:]";
export const FRESH_PREAMBLE =
  "[You are joining this conversation mid-thread (the user switched this bot over to you). The conversation so far:]";

/** The line between replayed history and the message the person just sent.
 *  The ACP prompt budget treats everything after this cue as the current
 *  user message and will not trim it. */
export const TURN_REPLY_CUE = "[Now reply to the user's latest message:]";

/** Harness boundary between replayed room lines and the member reply
 *  instruction (see `runGroupMemberTurn` in index.ts).  The bot name
 *  follows this prefix on the same line. */
export const ROOM_REPLY_PREFIX = "(Reply to the conversation above as ";

const MAX_REPLAY_BYTES = 128 * 1024;
export const OMITTED_HISTORY = "[Earlier conversation omitted for length]";

/** Slice the newest `keepExchanges` complete prompt/reply exchanges from
 *  a transcript without splitting a user prompt from its assistant reply. */
export function sliceTailExchanges(
  transcript: Array<{ role: "user" | "assistant"; text: string }>,
  keepExchanges: number,
) {
  if (keepExchanges <= 0) return { kept: [], dropped: transcript };
  let exchanges = 0;
  let splitIndex = 0;
  for (let i = transcript.length - 1; i >= 0; i--) {
    if (transcript[i].role === "user") {
      exchanges += 1;
      if (exchanges >= keepExchanges) {
        splitIndex = i;
        break;
      }
    }
  }
  if (exchanges < keepExchanges) {
    return { kept: transcript, dropped: [] };
  }
  return {
    kept: transcript.slice(splitIndex),
    dropped: transcript.slice(0, splitIndex),
  };
}

/** A transcript without the prefix a stored summary covers, and how many messages that prefix held. */
export interface CoveredMessagesDrop<T> {
  kept: T[];
  droppedCount: number;
}

/** Drop the leading `coveredMessages` of a transcript — the prefix a
 *  stored summary already covers — without splitting an exchange:  a count
 *  that would land mid-exchange backs off to that exchange's start, so a
 *  prompt is never dropped while its reply is kept.  The note then covers
 *  slightly less than its count, never more. */
export function dropCoveredMessages<T extends { role: "user" | "assistant" }>(
  transcript: T[],
  coveredMessages: number,
): CoveredMessagesDrop<T> {
  if (coveredMessages <= 0 || transcript.length === 0) return { kept: transcript, droppedCount: 0 };
  let count = Math.min(coveredMessages, transcript.length);
  while (count > 0 && count < transcript.length && transcript[count].role === "assistant") {
    count -= 1;
  }
  return { kept: transcript.slice(count), droppedCount: count };
}

/** Keep only the newest `windowMessages` messages of a transcript,
 *  backing the cut off to an exchange start so a reply is never kept
 *  without its prompt (the window may therefore keep one extra message —
 *  it is a cap on history, not a target size). */
export function windowTailMessages<T extends { role: "user" | "assistant" }>(
  transcript: T[],
  windowMessages: number,
) {
  if (windowMessages <= 0 || transcript.length <= windowMessages) {
    return { kept: transcript, droppedCount: 0 };
  }
  let cut = transcript.length - windowMessages;
  while (cut > 0 && transcript[cut].role === "assistant") cut -= 1;
  return { kept: transcript.slice(cut), droppedCount: cut };
}

/** Provenance a persisted compaction summary carries about the exact
 *  prefix it covers:  the covered messages' ids, oldest first, and a
 *  fingerprint of their (id, text) pairs.  A count alone cannot tell the
 *  covered prefix apart from a different branch of the same thread that
 *  merely has the same length — after a branch switch the old branch's
 *  note would otherwise replace the new branch's own early exchanges. */
export interface CompactionCoverage {
  coveredMessageIds: string[];
  coveredPrefixHash: string;
}

/** FNV-1a over the covered (id, text) pairs.  A fingerprint, not a
 *  signature:  it only has to change when any covered message's id or
 *  text changes, and it must be identical at write and read time. */
function compactionPrefixHash(entries: ReadonlyArray<{ id: string; text: string }>): string {
  let hash = 0x811c9dc5;
  const mix = (value: string) => {
    for (let i = 0; i < value.length; i++) {
      hash ^= value.charCodeAt(i);
      hash = Math.imul(hash, 0x01000193);
    }
    hash = Math.imul(hash, 0x01000193);
  };
  for (const entry of entries) {
    mix(entry.id);
    mix(entry.text);
  }
  return (hash >>> 0).toString(16).padStart(8, "0");
}

/** The coverage record for the messages a compaction dropped, in the
 *  order they were dropped (the transcript's leading prefix). */
export function compactionCoverageFor(
  dropped: ReadonlyArray<{ id: string; text: string }>,
) {
  return {
    coveredMessageIds: dropped.map((m) => m.id),
    coveredPrefixHash: compactionPrefixHash(dropped),
  };
}

/** How many leading replay messages a stored summary's watermark covers
 *  on THIS replay, or undefined when the watermark must not be applied
 *  at all.  The covered ids must match the replay's own leading messages
 *  exactly, position for position, and the fingerprint of those messages'
 *  current texts must match what the compaction recorded — so a branch
 *  switch, an edit to a covered message, or a replay exclusion that
 *  removes a covered message invalidates the watermark wholesale:  the
 *  note is not applied either, because it summarizes a prefix this
 *  replay does not have.  A summary persisted before provenance was
 *  recorded carries no coverage and is likewise not applied.  `replay`
 *  holds the replay transcript's source messages (post-exclusion) with
 *  their raw texts, oldest first. */
export function validateCompactionCoverage(
  coverage: { coveredMessageIds?: string[]; coveredPrefixHash?: string } | undefined | null,
  replay: ReadonlyArray<{ id: string; text: string }>,
): number | undefined {
  const ids = coverage?.coveredMessageIds;
  const hash = coverage?.coveredPrefixHash;
  if (!ids || ids.length === 0 || !hash) return undefined;
  if (replay.length < ids.length) return undefined;
  for (let i = 0; i < ids.length; i++) {
    if (replay[i].id !== ids[i]) return undefined;
  }
  if (compactionPrefixHash(replay.slice(0, ids.length)) !== hash) return undefined;
  return ids.length;
}

/** The rebuild bookkeeping a bot record carries: the threads whose engine
 * sessions must rebuild once before they may resume, each named with the
 * revision of the request that marked it, and the counter that issues
 * those revisions. A single marker field cannot express this: a request
 * for one thread must not disturb another thread's pending rebuild, and a
 * repeated request for the same thread must supersede — never erase — the
 * rebuild it already owed. */
export interface ContextRebuildLedger {
  contextRebuilds?: Record<string, number>;
  contextRebuildSeq?: number;
}

/** Record that `threadId`'s engine sessions must rebuild before resuming,
 * and return the revision identifying this request. Issuing a request is
 * also what invalidates the thread's pre-existing resume cursors — that is
 * the store's half of the operation (see Store.requestContextRebuild);
 * cursors saved after the request belong to sessions built under the new
 * state and are never touched by it. */
export function requestContextRebuild(ledger: ContextRebuildLedger, threadId: string): number {
  const revision = (ledger.contextRebuildSeq ?? 0) + 1;
  ledger.contextRebuildSeq = revision;
  (ledger.contextRebuilds ??= {})[threadId] = revision;
  return revision;
}

/** The revision of the rebuild `threadId` still owes, if any. A dispatch
 * reads this when it starts and spends exactly the revision it read. */
export function pendingContextRebuild(ledger: ContextRebuildLedger, threadId: string): number | undefined {
  return ledger.contextRebuilds?.[threadId];
}

/** Spend the rebuild a dispatch captured. Only the matching revision
 * spends: if a newer compact or clear landed after the dispatch began,
 * the entry now names that newer revision and the rebuild it owes
 * survives this spend. Returns whether the entry was spent. */
export function consumeContextRebuild(ledger: ContextRebuildLedger, threadId: string, revision: number): boolean {
  if (ledger.contextRebuilds?.[threadId] !== revision) return false;
  delete ledger.contextRebuilds[threadId];
  return true;
}

/** The rebuild sequence a ledger has issued up to now. A dispatch reads
 * this as its origin stamp: it names the history state every session
 * the dispatch starts was built under. */
export function contextRebuildOrigin(ledger: ContextRebuildLedger): number {
  return ledger.contextRebuildSeq ?? 0;
}

/** Whether a resume-cursor write whose session originated at
 * `originSeq` still belongs to the current history state. Requesting a
 * rebuild invalidates the thread's stored cursors, but a session that
 * started before the request can still report its start late — its
 * event arriving after the invalidation must not write the cursor
 * back, or a retry would resume the superseded session the rebuild
 * exists to replace. The check is the bot-wide sequence, not the
 * thread's pending entry: a request for any of the bot's threads
 * supersedes the state a session was built under, and dropping such a
 * write only ever costs a fresh replay, never a wrong resume. */
export function cursorWriteIsCurrent(ledger: ContextRebuildLedger, originSeq: number): boolean {
  return contextRebuildOrigin(ledger) <= originSeq;
}

/** Chat-completions drivers resend this history on every request and tool round.
 * Keep its newest complete turns within a byte budget; one oversized newest
 * turn is clipped so a single paste cannot defeat the limit. */
export function boundNativeTranscript(
  transcript: Array<{ role: "user" | "assistant"; text: string }>,
  options?: {
    keepExchanges?: number;
    policy?: ContextPolicy;
    summaryNote?: string;
    summaryCoveredMessages?: number;
    /** Newest-messages cap, applied after the exchange slice and the
     *  watermark (see TurnContextInput.windowMessages). */
    windowMessages?: number;
  },
): Array<{ role: "user" | "assistant"; text: string }> {
  let working = transcript;
  let droppedByExchange = false;
  if (options?.keepExchanges !== undefined) {
    const sliced = sliceTailExchanges(transcript, options.keepExchanges);
    working = sliced.kept;
    droppedByExchange = sliced.dropped.length > 0;
  }
  // The stored summary's watermark, as in buildTurnContext:  the messages
  // it covers are replaced by the notice below until the summary is
  // cleared, even when no exchange limit drops them.
  if (options?.summaryCoveredMessages !== undefined) {
    const alreadyDropped = transcript.length - working.length;
    if (alreadyDropped < options.summaryCoveredMessages) {
      const floored = dropCoveredMessages(working, options.summaryCoveredMessages - alreadyDropped);
      working = floored.kept;
      droppedByExchange = droppedByExchange || floored.droppedCount > 0;
    }
  }
  // The replay window comes last:  compaction (slice + watermark) is
  // resolved against the full path first, so the window can only drop
  // history the summary does not cover — and the notice below then pairs
  // the note with the omission marker for exactly that excess.
  if (options?.windowMessages !== undefined) {
    const windowed = windowTailMessages(working, options.windowMessages);
    working = windowed.kept;
    droppedByExchange = droppedByExchange || windowed.droppedCount > 0;
  }

  const sliceDropped = transcript.length - working.length;
  const summaryNoteText = options?.summaryNote;
  const coveredCount = options?.summaryCoveredMessages;
  // The notice is picked before the byte pass because the pass budgets
  // around it, but byte loss is only known after the pass — so the pass
  // runs as a unit and re-runs once with the combo notice when the byte
  // cap dropped history the note alone would have claimed to cover (the
  // covered prefix is already gone by then, so byte loss is never inside
  // what the note covers).
  let noticeText = OMITTED_HISTORY;
  if (options?.policy !== "cutoff" && summaryNoteText) {
    noticeText =
      coveredCount !== undefined && sliceDropped > coveredCount
        ? `${summaryNoteText}\n${OMITTED_HISTORY}`
        : summaryNoteText;
  }
  const accumulate = (budget: number) => {
    const keptAcc: typeof transcript = [];
    let accBytes = 0;
    let accByteDropped = false;
    for (let i = working.length - 1; i >= 0; i--) {
      const entry = working[i];
      const entryBytes = Buffer.byteLength(entry.text, "utf8");
      if (accBytes + entryBytes > budget) {
        accByteDropped = true;
        if (keptAcc.length === 0) {
          keptAcc.unshift({ ...entry, text: clipUtf8(entry.text, budget) });
        }
        break;
      }
      keptAcc.unshift(entry);
      accBytes += entryBytes;
    }
    return { kept: keptAcc, byteDropped: accByteDropped };
  };
  // Leave space for the notice and message framing in the provider payload.
  let acc = accumulate(MAX_REPLAY_BYTES - Buffer.byteLength(noticeText, "utf8") - 64);
  if (acc.byteDropped && options?.policy !== "cutoff" && summaryNoteText) {
    const comboNotice = `${summaryNoteText}\n${OMITTED_HISTORY}`;
    if (noticeText !== comboNotice) {
      noticeText = comboNotice;
      acc = accumulate(MAX_REPLAY_BYTES - Buffer.byteLength(noticeText, "utf8") - 64);
    }
  }
  if (!droppedByExchange && !acc.byteDropped) return working;
  acc.kept.unshift({ role: "user", text: noticeText });
  return acc.kept;
}

/** Room turns send recent messages as one prompt.  Keep the newest message
 * intact when it triggered the turn; a card continuation instead makes all
 * stored messages prior history.  An oversized current message needs a
 * separate explicit size error rather than truncation (board 93034769). */
export function boundRoomContextLines(lines: string[], preserveNewest = true): string {
  if (lines.length === 0) return "";
  const newest = lines[lines.length - 1];
  const noticeBytes = Buffer.byteLength(OMITTED_HISTORY, "utf8") + 1;
  // A card/secret continuation is the current prompt, so even the newest
  // stored room line is prior history and may be clipped when oversized.
  if (!preserveNewest && Buffer.byteLength(newest, "utf8") > MAX_REPLAY_BYTES - noticeBytes) {
    return `${OMITTED_HISTORY}\n${clipUtf8(newest, MAX_REPLAY_BYTES - noticeBytes)}`;
  }
  const earlierBudget = Math.max(
    0,
    MAX_REPLAY_BYTES - noticeBytes - Buffer.byteLength(newest, "utf8"),
  );
  const kept = [newest];
  let bytes = 0;
  let omitted = false;
  for (let i = lines.length - 2; i >= 0; i--) {
    const entryBytes = Buffer.byteLength(lines[i], "utf8") + 1;
    if (bytes + entryBytes > earlierBudget) {
      omitted = true;
      break;
    }
    kept.unshift(lines[i]);
    bytes += entryBytes;
  }
  return (omitted ? [OMITTED_HISTORY, ...kept] : kept).join("\n");
}

/** Clip a string to at most `maxBytes` of UTF-8 without splitting a character. */
function clipUtf8(value: string, maxBytes: number): string {
  const buf = Buffer.from(value, "utf8");
  if (buf.length <= maxBytes) return value;
  let end = maxBytes;
  // Back off to the start of the last complete code point.
  while (end > 0 && (buf[end] & 0xc0) === 0x80) end--;
  return buf.subarray(0, end).toString("utf8");
}

export function buildTurnContext(input: TurnContextInput): {
  turnText: string;
  /** false when the native session must not be resumed */
  resume: boolean;
} {
  const { text, transcript, rewound, fresh, replaysNatively, keepExchanges, contextPolicy, summaryNote, summaryCoveredMessages, windowMessages } = input;
  const resume = !rewound && !fresh;
  const replay = !resume && !replaysNatively && transcript.length > 0;
  if (!replay) return { turnText: text, resume };

  let working = transcript;
  let truncated = false;
  if (keepExchanges !== undefined) {
    const sliced = sliceTailExchanges(transcript, keepExchanges);
    working = sliced.kept;
    truncated = sliced.dropped.length > 0;
  }
  // The stored summary's watermark:  the messages it covers are replaced
  // by the note for as long as the summary stands (until Revert clears
  // it), even when the resolved budget — Off resolves to no exchange
  // limit — drops nothing on its own.  Without this floor a manual
  // compaction under Off reported success while the next replay quietly
  // restored everything the note had replaced.
  if (summaryCoveredMessages !== undefined) {
    const alreadyDropped = transcript.length - working.length;
    if (alreadyDropped < summaryCoveredMessages) {
      const floored = dropCoveredMessages(working, summaryCoveredMessages - alreadyDropped);
      working = floored.kept;
      truncated = truncated || floored.droppedCount > 0;
    }
  }
  // The replay window comes last, as in boundNativeTranscript:  the
  // slice and the watermark are resolved against the full path first,
  // and the window then drops only history beyond them — marked as
  // truncated so the notice line is presented, never a silent cut.
  if (windowMessages !== undefined) {
    const windowed = windowTailMessages(working, windowMessages);
    working = windowed.kept;
    truncated = truncated || windowed.droppedCount > 0;
  }

  const lines: string[] = [];
  let bytes = 0;
  let byteDropped = false;
  for (let i = working.length - 1; i >= 0; i--) {
    const entry = `${working[i].role === "user" ? "User" : "Assistant"}: ${working[i].text}`;
    const entryBytes = Buffer.byteLength(entry, "utf8");
    if (bytes + entryBytes > MAX_REPLAY_BYTES) {
      truncated = true;
      byteDropped = true;
      if (lines.length === 0) {
        // The newest entry alone is over budget — a single pasted message or a
        // long generated output.  Clip it instead of replaying it whole, so one
        // oversized entry cannot defeat the cap the omission marker promises.
        lines.unshift(clipUtf8(entry, MAX_REPLAY_BYTES));
        bytes += Buffer.byteLength(lines[0], "utf8");
      }
      break;
    }
    lines.unshift(entry);
    bytes += entryBytes;
  }

  const preamble = rewound ? REWOUND_PREAMBLE : FRESH_PREAMBLE;
  const sliceDropped = transcript.length - working.length;
  // The omission marker pairs with the note whenever history was lost
  // beyond what the note covers:  the slice/window dropping more than
  // the covered count, or the byte cap dropping a kept message — byte
  // loss happens after the covered prefix was already removed, so it is
  // never inside what the note covers, and presenting the note alone
  // would claim coverage the payload does not have.
  const noticeLine =
    contextPolicy !== "cutoff" && summaryNote
      ? byteDropped || (summaryCoveredMessages !== undefined && sliceDropped > summaryCoveredMessages)
        ? `${summaryNote}\n${OMITTED_HISTORY}`
        : summaryNote
      : OMITTED_HISTORY;
  return {
    turnText: [
      preamble,
      ...(truncated ? [noticeLine, ""] : [""]),
      ...lines,
      "",
      TURN_REPLY_CUE,
      "",
      text,
    ].join("\n"),
    resume,
  };
}
