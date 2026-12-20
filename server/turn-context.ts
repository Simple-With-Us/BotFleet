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
}

/** The profile fields compaction resolution reads.  A bot record carries
 *  them all; nothing else about the bot matters here. */
export interface CompactionProfile {
  contextPolicy?: ContextPolicy;
  contextBudgetKind?: ContextBudgetKind;
  contextBudgetValue?: number;
  maxHistoryTurns?: number;
}

/** Resolve a bot's compaction settings: the policy that shapes replay and
 *  the exchange limit it replays under, if any.  An Off budget resolves to
 *  NO exchange limit — replay is then bounded only by the byte budget and
 *  by a stored summary's watermark, never by an exchange count. */
export function resolveBotCompactionSettings(bot: CompactionProfile): {
  contextPolicy: ContextPolicy;
  keepExchanges: number | undefined;
} {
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

/** Drop the leading `coveredMessages` of a transcript — the prefix a
 *  stored summary already covers — without splitting an exchange:  a count
 *  that would land mid-exchange backs off to that exchange's start, so a
 *  prompt is never dropped while its reply is kept.  The note then covers
 *  slightly less than its count, never more. */
export function dropCoveredMessages<T extends { role: "user" | "assistant" }>(
  transcript: T[],
  coveredMessages: number,
): { kept: T[]; droppedCount: number } {
  if (coveredMessages <= 0 || transcript.length === 0) return { kept: transcript, droppedCount: 0 };
  let count = Math.min(coveredMessages, transcript.length);
  while (count > 0 && count < transcript.length && transcript[count].role === "assistant") {
    count -= 1;
  }
  return { kept: transcript.slice(count), droppedCount: count };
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

  const sliceDropped = transcript.length - working.length;
  const noticeText =
    options?.policy !== "cutoff" && options?.summaryNote
      ? options.summaryCoveredMessages !== undefined && sliceDropped > options.summaryCoveredMessages
        ? `${options.summaryNote}\n${OMITTED_HISTORY}`
        : options.summaryNote
      : OMITTED_HISTORY;
  // Leave space for the notice and message framing in the provider payload.
  const contentBudget = MAX_REPLAY_BYTES - Buffer.byteLength(noticeText, "utf8") - 64;
  const kept: typeof transcript = [];
  let bytes = 0;
  let omitted = droppedByExchange;
  for (let i = working.length - 1; i >= 0; i--) {
    const entry = working[i];
    const entryBytes = Buffer.byteLength(entry.text, "utf8");
    if (bytes + entryBytes > contentBudget) {
      omitted = true;
      if (kept.length === 0) {
        kept.unshift({ ...entry, text: clipUtf8(entry.text, contentBudget) });
      }
      break;
    }
    kept.unshift(entry);
    bytes += entryBytes;
  }
  if (!omitted) return working;
  kept.unshift({ role: "user", text: noticeText });
  return kept;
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
  const { text, transcript, rewound, fresh, replaysNatively, keepExchanges, contextPolicy, summaryNote, summaryCoveredMessages } = input;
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

  const lines: string[] = [];
  let bytes = 0;
  for (let i = working.length - 1; i >= 0; i--) {
    const entry = `${working[i].role === "user" ? "User" : "Assistant"}: ${working[i].text}`;
    const entryBytes = Buffer.byteLength(entry, "utf8");
    if (bytes + entryBytes > MAX_REPLAY_BYTES) {
      truncated = true;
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
  const noticeLine =
    contextPolicy !== "cutoff" && summaryNote
      ? summaryCoveredMessages !== undefined && sliceDropped > summaryCoveredMessages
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
