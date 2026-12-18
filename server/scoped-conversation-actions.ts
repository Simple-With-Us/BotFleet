import { createHash } from "node:crypto";
import { z } from "zod";
import { isThreadArchived } from "../shared/thread-archive.ts";
import { readConversationActionReceipt } from "./message-db.ts";
import { queuedMessageCountFor } from "./steer-queue.ts";
import type { BotRecord, Message, Store } from "./store.ts";
import type { HeldQueueEntry } from "./update-drain.ts";

const id = z.string().regex(/^[A-Za-z0-9_-]{1,200}$/);
const key = {
  threadId: id,
  expectedActiveLeafId: id,
  requestId: z.uuid().transform((value) => value.toLowerCase()),
};
const maxPromptBytes = 64 * 1024;
const changed = "This conversation changed.\u00A0 Reload and try again.";
const editText = z.string().trim().min(1).refine((text) => Buffer.byteLength(text) <= maxPromptBytes);
const editScope = z.strictObject({
  scope: z.discriminatedUnion("action", [
    z.strictObject({ ...key, action: z.literal("edit"), anchorMessageId: id, text: editText }),
    z.strictObject({ ...key, action: z.literal("retry"), anchorMessageId: id }),
    z.strictObject({ ...key, action: z.literal("regenerate"), anchorMessageId: id }),
  ]),
});
const switchScope = z.strictObject({ scope: z.strictObject({ ...key, messageId: id }) });

// Both alternatives are strict, so a malformed scoped request cannot fall
// through to a legacy edit or switch that lacks the active-leaf guard.
export const conversationEditBody = z.union([editScope, z.strictObject({ text: z.string().trim().min(1) })]);
export type ConversationEditBody = z.infer<typeof conversationEditBody>;
export const activeBranchBody = z.union([switchScope, z.strictObject({ messageId: z.string().min(1) })]);
export type ActiveBranchBody = z.infer<typeof activeBranchBody>;

type BranchScope = z.infer<typeof editScope>["scope"];
type Refusal = { status: number; body: { error: string; code?: string } };
type Accepted = { status: 200 | 202; body: { ok: true; threadId: string; activeLeafId: string; messageId?: string } };
type Reply = Refusal | Accepted;
type BranchStore = Pick<Store,
  "bot" | "botByThread" | "groupByThread" | "taskByThread" | "activeLeaf" | "messagesFor"
  | "branchMessage" | "setActiveLeaf" | "patchBot" | "flushBotsNow"
>;

interface ParkedConversationSends {
  journal: readonly HeldQueueEntry[];
  hasUpdateCarrier(): boolean;
}

// A historical reply may predate the branch restriction. Resolve a quote only
// when both rows are on this path and the source precedes the citing row.
export function branchReplyContext(active: readonly Message[]): (message: Message) => ReadonlyMap<string, Message> {
  const positions = new Map(active.map((row, index) => [row.id, index]));
  const empty = new Map<string, Message>();
  return (message) => {
    if (!message.replyToId || positions.size !== active.length) return empty;
    const source = positions.get(message.replyToId);
    const current = positions.get(message.id);
    if (source === undefined || current === undefined || !(source < current) || active[current] !== message) return empty;
    const target = active[source];
    if (target.kind !== "text" || !settled(target)) return empty;
    return new Map([[target.id, target]]);
  };
}

export function scopedConversationHasPendingSends(
  bot: Pick<BotRecord, "id" | "threadId">,
  parked?: ParkedConversationSends,
): boolean {
  if (queuedMessageCountFor(bot.threadId) > 0) return true;
  if (!parked) return false;
  // The pending update carrier is restored by the boot coordinator. Until
  // then its target cannot safely be inferred from the live queue.
  return parked.journal.some((entry) => entry.botId === bot.id && entry.threadId === bot.threadId && entry.items.length > 0)
    || parked.hasUpdateCarrier();
}

function failure(status: number, error: string): Refusal {
  return { status, body: { error } };
}

function accepted(threadId: string, activeLeafId: string, switchOnly: boolean): Accepted {
  return switchOnly
    ? { status: 200, body: { ok: true, threadId, activeLeafId } }
    : { status: 202, body: { ok: true, threadId, messageId: activeLeafId, activeLeafId } };
}

function activePath(messages: ReadonlyMap<string, Message>, leafId: string): Message[] | undefined {
  const reverse: Message[] = [];
  const seen = new Set<string>();
  let current: string | null = leafId;
  while (current !== null) {
    const row = messages.get(current);
    if (!row || seen.has(current)) return undefined;
    seen.add(current);
    reverse.push(row);
    current = row.parentId ?? null;
  }
  return reverse.reverse();
}

function settled(row: Message): boolean {
  return (row.queued === undefined || row.queued === false) && row.queueId !== row.id;
}

export function replayPath(rows: readonly Message[], leafId: string | null): Message[] {
  if (!leafId) return [];
  const byId = new Map(rows.map((row) => [row.id, row]));
  return byId.size === rows.length ? activePath(byId, leafId) ?? [] : [];
}

export function quoteStillCurrent(rows: readonly Message[], leafId: string | null, quote: Message): boolean {
  const current = conversationReplyTarget(rows, leafId, quote.id);
  return !!current && current.text === quote.text && current.at === quote.at && current.role === quote.role;
}

/** Validate the entire lineage before expanding a stored message into a prompt.
 * During an edit the new fork inherits only the ancestors of the source. */
export function conversationReplyTarget(
  rows: readonly Message[], leafId: string | null, targetId: string, beforeMessageId?: string,
): Message | undefined {
  if (!leafId || !targetId.trim()) return undefined;
  const path = replayPath(rows, leafId);
  const limit = beforeMessageId === undefined ? path.length : path.findIndex((row) => row.id === beforeMessageId);
  const target = path.find((row, index) => index < limit && row.id === targetId);
  return target?.kind === "text" && settled(target) && target.text?.trim() ? target : undefined;
}

function isStarter(row: Message): boolean {
  return row.kind === "text" && (row.role === "user" || row.role === "system") && settled(row);
}

function isReply(row: Message): boolean {
  return row.kind === "text" && row.role === "bot" && settled(row);
}

function isTurnError(row: Message): boolean {
  return row.kind === "activity" && row.role === "bot" && row.tool?.name.startsWith("error:") === true;
}

function isPlainPrompt(text: string): boolean {
  return Boolean(text.trim()) && Buffer.byteLength(text) <= maxPromptBytes
    && !text.includes("\0") && !/<\/?\s*(?:attached[-_]|file[-_]comments|pasted[-_]text)|\/api\/attachments\//i.test(text);
}

function canFork(source: Message): source is Message & { text: string } {
  return isStarter(source) && source.role === "user" && Boolean(source.text) && isPlainPrompt(source.text ?? "")
    && !source.automationSource && !source.command && !source.steered && !source.recording && !source.recordingReview
    && !source.fileComments?.length && !source.png && !source.mime && !source.audio?.length && !source.audioByVoice
    && !source.card && !source.tool && !source.connector && !source.secret && !source.signIn && !source.comm && !source.from;
}

function canRerun(scope: BranchScope, source: Message, path: Message[]): boolean {
  if (scope.action === "edit") return scope.anchorMessageId === source.id;
  const anchor = path.find((row) => row.id === scope.anchorMessageId);
  const tail = path.at(-1);
  if (!anchor || !tail || anchor.command) return false;
  const lastTurnRow = path.findLast((row) => isStarter(row) || isReply(row));
  if (scope.action === "retry") return anchor === tail && isTurnError(anchor) && lastTurnRow === source;
  return isReply(anchor) && Boolean(anchor.text?.trim()) && lastTurnRow === anchor && !isTurnError(tail)
    && path.slice(0, path.indexOf(anchor)).findLast(isStarter) === source;
}

interface ScopedConversationActionDeps {
  store: BranchStore;
  hold(bot: BotRecord, switchOnly: boolean): Refusal | undefined;
  parkedSends(): ParkedConversationSends | undefined;
  /** Invoke commit only once, after normal turn admission and before context replay. */
  start(input: {
    botId: string;
    threadId: string;
    text: string;
    source: Message;
    replyTo?: Message;
    commit(): Message;
  }): Promise<void>;
}

export async function runScopedConversationAction(
  deps: ScopedConversationActionDeps,
  botId: string,
  sourceId: string | undefined,
  body: unknown,
): Promise<Reply> {
  const switchOnly = sourceId === undefined;
  const parsed = (switchOnly ? switchScope : editScope).safeParse(body);
  if (!parsed.success || !id.safeParse(botId).success || (sourceId !== undefined && !id.safeParse(sourceId).success)) {
    return failure(400, "A valid scoped conversation action is required.");
  }
  const { scope } = parsed.data;
  const { requestId, threadId, expectedActiveLeafId } = scope;
  const { store } = deps;
  const bot = store.bot(botId);
  if (!bot) return failure(404, "No such bot.");
  const task = store.taskByThread(botId, threadId);
  if (!task || store.botByThread(threadId)?.id !== botId || store.groupByThread(threadId)) {
    return failure(409, changed);
  }
  const fingerprint = createHash("sha256").update(JSON.stringify([botId, sourceId, scope])).digest("hex");
  const receipt = readConversationActionReceipt(threadId, requestId);
  if (receipt) {
    return receipt.fingerprint === fingerprint
      ? accepted(threadId, receipt.leafId, switchOnly)
      : failure(409, "This request ID belongs to an earlier conversation action.");
  }
  if (isThreadArchived(task.archivedAt) || bot.hidden) return failure(409, "Restore this conversation before making a change.");
  const held = deps.hold(bot, switchOnly);
  if (held) return held;
  if (bot.threadId !== threadId) return failure(409, changed);
  if (scopedConversationHasPendingSends(bot, deps.parkedSends())) {
    return failure(409, "Wait for queued messages to finish before changing conversation versions.");
  }
  if (store.activeLeaf(threadId) !== expectedActiveLeafId) {
    return failure(409, changed);
  }
  const all = store.messagesFor(threadId);
  const byId = new Map(all.map((row) => [row.id, row]));
  const path = activePath(byId, expectedActiveLeafId);
  if (byId.size !== all.length || !path) return failure(409, "This conversation's active branch is unavailable.");

  const markRewound = () => {
    // If the process stops after the SQLite commit, a later turn must still
    // rebuild this conversation instead of resuming the old provider branch.
    store.patchBot(botId, { rewound: true });
    store.flushBotsNow();
  };
  const token = { requestId, fingerprint };
  if ("messageId" in scope) {
    const target = byId.get(scope.messageId);
    if (!target || !isStarter(target) || target.command || path.includes(target) || !path.some((row) =>
      isStarter(row) && !row.command && row.role === target.role && (row.parentId ?? null) === (target.parentId ?? null))) {
      return failure(409, "That version is unavailable from the active branch.");
    }
    markRewound();
    const leaf = store.setActiveLeaf(threadId, target.id, token);
    return leaf ? accepted(threadId, leaf, true) : failure(409, "That version is unavailable.");
  }

  const source = sourceId === undefined ? undefined : byId.get(sourceId);
  if (!source || !path.includes(source) || !canRerun(scope, source, path)) {
    return failure(409, "That message is unavailable from the active branch.");
  }
  // The steer drain may send several stored rows as one prompt. A single
  // queue receipt cannot reconstruct the original batch or its attachments.
  if (source.queueId !== undefined) return failure(409, "Queued messages can be part of a larger turn and cannot be changed here.");
  if (!canFork(source)) return failure(409, "Only ordinary text prompts without attachments can be edited or run again.");
  const text = scope.action === "edit" ? scope.text : source.text;
  if (!isPlainPrompt(text)) return failure(400, "Enter a plain text prompt without attachments.");
  const replyTo = source.replyToId === undefined ? undefined
    : path.slice(0, path.indexOf(source)).find((row) => row.id === source.replyToId && row.kind === "text" && settled(row));
  if (source.replyToId && !replyTo) return failure(409, "The original quoted message is unavailable on this branch.");
  let leafId: string | undefined;
  try {
    await deps.start({
      botId, threadId, text, source, replyTo,
      commit: () => {
        if (leafId || store.bot(botId)?.threadId !== threadId || store.activeLeaf(threadId) !== expectedActiveLeafId) {
          throw Object.assign(new Error(changed), { status: 409 });
        }
        markRewound();
        const message = store.branchMessage(threadId, source.id, text, token);
        if (!message) throw Object.assign(new Error("That message is unavailable."), { status: 409 });
        leafId = message.id;
        return message;
      },
    });
  } catch (error) {
    // Once the fork is durable the same request ID replays that acceptance.
    // A provider failure after this point must never invite a second fork.
    if (leafId) return accepted(threadId, leafId, false);
    const status = error && typeof error === "object" && "status" in error ? error.status : undefined;
    if (typeof status === "number" && Number.isInteger(status) && status >= 400 && status < 600) {
      return failure(status, status === 409 ? changed : "The bot could not start this turn.");
    }
    return failure(500, "The bot could not start this turn.");
  }
  if (!leafId) return failure(500, "The conversation action could not be saved.");
  return accepted(threadId, leafId, false);
}
