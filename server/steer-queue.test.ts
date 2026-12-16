// Queue-and-steer for busy 1:1 bots, at two levels:
//
// Unit: the steer-queue module against a fake store — queue bookkeeping,
// the drain-once property, and the joined single-prompt shape.
//
// e2e: the real harness server with the grokAgent driver on the fake ACP
// CLI in echo-gated mode, whose turns stay open until a gate file exists —
// a deterministic busy window. The echo reply carries the FULL prompt
// (system + turn text), which pins both what a drained turn was sent (the
// queued texts joined with newlines, in ONE turn) and what it was not (the
// webhook untrusted-data paragraph an attended turn must never get).
import type { ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";

import { spawnDetached, waitForExit } from "./testing/cleanup.ts";
import {
  cancelSteeredMessage,
  drainEveryReadyBatch,
  drainSteeredMessages,
  dropQueuedForOffBot,
  dropSteeredMessagesForBot,
  queueSteeredMessage,
  queuedMessageIdsForBot,
  queuedStopMatchesDispatch,
  restoreSteeredEntries,
  setSteerQueueObserver,
  snapshotSteerQueue,
  steerBacklogInstruction,
  takeSteeredEntries,
  STEER_BACKLOG_THRESHOLD,
  _queuedCount,
  type SteerStore,
} from "./steer-queue.ts";
import type { BotRecord, Message } from "./store.ts";
import type { JsonObject } from "./schema.ts";
import { harnessReady } from "./testing/harness-ready.ts";
import { STEER_JOURNAL_FILE } from "./update-drain.ts";

const SERVER_DIR = dirname(fileURLToPath(import.meta.url));
const FAKE_CLI = join(SERVER_DIR, "testing", "fake-acp-cli.ts");
const FAKE_CLAUDE_CLI = join(SERVER_DIR, "testing", "fake-claude-cli.ts");
const LATE_STEER = "late note after the provider settles";
const PORT = 18800 + Math.floor(Math.random() * 10_000);
const BASE = `http://127.0.0.1:${PORT}`;

// ── unit: the queue module against a fake store ────────────────────────
function fakeBot(id: string, threadId: string, busy: boolean): BotRecord {
  return {
    id,
    threadId,
    name: id,
    title: "",
    description: "",
    notifications: false,
    color: "green",
    unread: false,
    modelSelection: { instanceId: "fake", model: "fake-model" },
    resumeCursors: {},
    busy,
    createdAt: 0,
  };
}

function fakeStore(bots: BotRecord[]): SteerStore & { messages: Message[] } {
  const messages: Message[] = [];
  let nextId = 0;
  return {
    messages,
    bot: (id) => bots.find((b) => b.id === id) ?? null,
    appendMessage: (threadId, message) => {
      const full: Message = { id: `m${(nextId += 1)}-${threadId}`, at: Date.now(), ...message };
      messages.push(full);
      return full;
    },
    patchMessage: (_threadId, messageId, patch) => {
      const at = messages.findIndex((m) => m.id === messageId);
      if (at === -1) return null;
      messages[at] = { ...messages[at], ...patch };
      return messages[at];
    },
    messagesFor: (threadId) => messages.filter((m) => m.id.endsWith(`-${threadId}`)),
  };
}

describe("steer-queue module", () => {
  it("only lets a captured queue id stop the dispatch it waited behind", () => {
    const bot = fakeBot("captured-bot", "captured-thread", true);
    const store = fakeStore([bot]);
    const lead = queueSteeredMessage(bot, "first batch", { linqChatId: "fixture-chat", stopDispatchId: 7 });
    const tail = queueSteeredMessage(bot, "still queued", { stopDispatchId: 7 });
    try {
      expect(queuedStopMatchesDispatch(bot.id, bot.threadId, [lead.id, tail.id], 7)).toBe(true);
      expect(queuedStopMatchesDispatch("other-bot", bot.threadId, [tail.id], 7)).toBe(false);
      expect(queuedStopMatchesDispatch(bot.id, "other-thread", [tail.id], 7)).toBe(false);
      bot.busy = false;
      const start = vi.fn(() => { bot.busy = true; });
      drainSteeredMessages(store, start);
      expect(start).toHaveBeenCalledOnce();
      expect(queuedMessageIdsForBot(bot.id)).toEqual([tail.id]);
      expect(queuedStopMatchesDispatch(bot.id, bot.threadId, [lead.id, tail.id], 7)).toBe(false);
      expect(queuedStopMatchesDispatch(bot.id, bot.threadId, [tail.id], 8)).toBe(false);
      restoreSteeredEntries(takeSteeredEntries((botId) => botId === bot.id));
      expect(queuedMessageIdsForBot(bot.id)).toEqual([tail.id]);
      expect(queuedStopMatchesDispatch(bot.id, bot.threadId, [tail.id], 7)).toBe(false);
    } finally {
      dropSteeredMessagesForBot(bot.id);
    }
  });

  it("asks the user what to do only once the backlog reaches the threshold", () => {
    expect(steerBacklogInstruction(0)).toBeNull();
    expect(steerBacklogInstruction(STEER_BACKLOG_THRESHOLD - 1)).toBeNull();
    const deep = steerBacklogInstruction(STEER_BACKLOG_THRESHOLD);
    expect(deep).toContain(`${STEER_BACKLOG_THRESHOLD} messages were sent`);
    expect(deep).toMatch(/ask the user/i);
  });

  it("drains a short queue in plain order and a deep one as an ask", () => {
    const short = fakeBot("bot-short", "thread-short", true);
    const deep = fakeBot("bot-deep", "thread-deep", true);
    const store = fakeStore([short, deep]);
    queueSteeredMessage(short, "one");
    queueSteeredMessage(short, "two");
    for (const text of ["alpha", "beta", "gamma", "delta"]) queueSteeredMessage(deep, text);
    short.busy = false;
    deep.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    // SAFETY: the mocked runner is always called with the prompt string in slot 2.
    const promptFor = (botId: string) => run.mock.calls.find(([id]) => id === botId)?.[2] as string;

    // Under the threshold the turn is just the messages, in order.
    expect(promptFor("bot-short")).toBe("one\ntwo");
    // Over it, the turn opens by handing the choice back, and still carries
    // every waiting message — the ask is not a filter.
    const deepPrompt = promptFor("bot-deep");
    expect(deepPrompt).toContain("4 messages were sent");
    expect(deepPrompt).toMatch(/ask the user/i);
    expect(deepPrompt.endsWith("alpha\nbeta\ngamma\ndelta")).toBe(true);
  });

  it("asks about the batch, not the tail still queued behind it", () => {
    // A Linq boundary hands the bot one chat per turn while a long tail waits.
    // The ask is about the messages running together NOW, so a one-message
    // turn must not claim a pile it is not answering — and must not stall the
    // pipeline by asking the user to prioritise on every turn (BF-2442).
    const bot = fakeBot("bot-linq-tail", "thread-linq-tail", true);
    const store = fakeStore([bot]);
    for (let chat = 0; chat < 6; chat += 1) queueSteeredMessage(bot, `chat ${chat}`, { linqChatId: `chat-${chat}` });
    bot.busy = false;
    const run = vi.fn();
    drainEveryReadyBatch(store, run);
    expect(run).toHaveBeenCalledTimes(6);
    // Every turn carried exactly one chat and asked about exactly one chat,
    // even though five waited behind it.
    expect(run.mock.calls.map((call) => call[2])).toEqual(Array.from({ length: 6 }, (_, chat) => `chat ${chat}`));
  });

  it("never asks the user on an unattended relayed batch", () => {
    const bot = fakeBot("bot-relayed", "thread-relayed", true);
    const store = fakeStore([bot]);
    for (const text of ["one", "two", "three"]) queueSteeredMessage(bot, text, { relayed: true });
    bot.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0]?.[2]).toBe("one\ntwo\nthree");
  });

  it("lets an update carry a bot's waiting sends off the transcript and put them back in line", () => {
    const interrupted = fakeBot("bot-carry", "thread-carry", true);
    const other = fakeBot("bot-stay", "thread-stay", true);
    const store = fakeStore([interrupted, other]);
    const first = queueSteeredMessage(interrupted, "carried one", { linqChatId: "chat-c" });
    queueSteeredMessage(other, "stays queued");
    const taken = takeSteeredEntries((botId) => botId === "bot-carry");
    expect(taken).toEqual([{
      threadId: "thread-carry",
      botId: "bot-carry",
      items: [expect.objectContaining({ messageId: first.id, text: "carried one", linqChatId: "chat-c" })],
    }]);
    // Out of the queue and still off the transcript.
    expect(_queuedCount("thread-carry")).toBe(0);
    expect(_queuedCount("thread-stay")).toBe(1);
    expect(store.messages).toHaveLength(0);

    // Something queued on the thread since waits behind what is restored.
    queueSteeredMessage(interrupted, "queued after the restart");
    restoreSteeredEntries(taken);
    expect(_queuedCount("thread-carry")).toBe(2);
    interrupted.busy = false;
    other.busy = false;
    const run = vi.fn();
    // A Linq line drains on its own, so the carried thread takes two passes.
    drainSteeredMessages(store, run);
    drainSteeredMessages(store, run);
    const said = (threadId: string) =>
      store.messages.filter((m) => m.role === "user" && m.id.endsWith(threadId)).map((m) => m.text);
    expect(said("thread-carry")).toEqual(["carried one", "queued after the restart"]);
    expect(said("thread-stay")).toEqual(["stays queued"]);
    expect(store.messages.find((m) => m.text === "carried one")).toMatchObject({ queueId: first.id });
  });

  it("does not append a queued user message until drain", () => {
    const bot = fakeBot("bot-a", "thread-a", true);
    const store = fakeStore([bot]);
    const queued = queueSteeredMessage(bot, "hold that thought");
    expect(queued).toMatchObject({ id: expect.any(String) });
    expect(store.messages).toHaveLength(0);
    expect(_queuedCount("thread-a")).toBe(1);

    bot.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(store.messages).toHaveLength(1);
    expect(store.messages[0]).toMatchObject({
      role: "user",
      kind: "text",
      text: "hold that thought",
      queueId: queued.id,
    });
    expect(store.messages[0]!.queued).toBeUndefined();
    expect(run).toHaveBeenCalledTimes(1);
    expect(_queuedCount("thread-a")).toBe(0);
  });

  it("holds the queue while the bot is busy and drains it once when idle", () => {
    const bot = fakeBot("bot-b", "thread-b", true);
    const store = fakeStore([bot]);
    const first = queueSteeredMessage(bot, "first note");
    const second = queueSteeredMessage(bot, "second note");
    const run = vi.fn();

    drainSteeredMessages(store, run);
    expect(run).not.toHaveBeenCalled();
    expect(store.messages).toHaveLength(0);
    expect(_queuedCount("thread-b")).toBe(2);

    bot.busy = false;
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    const [botId, threadId, prompt, userMessage] = run.mock.calls[0];
    expect(botId).toBe("bot-b");
    expect(threadId).toBe("thread-b");
    // ONE turn for the whole burst: the texts joined with newlines
    expect(prompt).toBe("first note\nsecond note");
    expect(run.mock.calls[0][5]).toBeUndefined();
    // appended at drain, last message so startTurn adds nothing new
    expect(store.messages.map((m) => m.text)).toEqual(["first note", "second note"]);
    expect(store.messages.map((m) => m.queueId)).toEqual([first.id, second.id]);
    expect(userMessage.text).toBe("second note");
    expect(run.mock.calls[0][4]).toEqual(store.messages.map((m) => m.id));
    expect(store.messages.every((m) => !m.queued)).toBe(true);
    expect(_queuedCount("thread-b")).toBe(0);

    // drain-once: a second settle finds nothing and fires nothing
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
  });

  it("drains each Linq inbound as its own turn so chat bindings cannot mix", () => {
    const bot = fakeBot("bot-linq", "thread-linq", true);
    const store = fakeStore([bot]);
    queueSteeredMessage(bot, "from chat a", { linqChatId: "chat-a" });
    queueSteeredMessage(bot, "from chat b", { linqChatId: "chat-b" });
    bot.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0][2]).toBe("from chat a");
    expect(run.mock.calls[0][5]).toBe("chat-a");
    expect(_queuedCount("thread-linq")).toBe(1);
    expect(store.messages.map((m) => m.text)).toEqual(["from chat a"]);

    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(2);
    expect(run.mock.calls[1][2]).toBe("from chat b");
    expect(run.mock.calls[1][5]).toBe("chat-b");
    expect(_queuedCount("thread-linq")).toBe(0);
  });

  it("drains ordinary steered notes before a later Linq inbound, then isolates that chat", () => {
    const bot = fakeBot("bot-mix", "thread-mix", true);
    const store = fakeStore([bot]);
    queueSteeredMessage(bot, "desktop note");
    queueSteeredMessage(bot, "from chat a", { linqChatId: "chat-a" });
    bot.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0][2]).toBe("desktop note");
    expect(run.mock.calls[0][5]).toBeUndefined();
    expect(_queuedCount("thread-mix")).toBe(1);

    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(2);
    expect(run.mock.calls[1][2]).toBe("from chat a");
    expect(run.mock.calls[1][5]).toBe("chat-a");
    expect(_queuedCount("thread-mix")).toBe(0);
  });

  it("drops a cancelled message so drain does not send it", () => {
    const bot = fakeBot("bot-cancel", "thread-cancel", true);
    const store = fakeStore([bot]);
    const first = queueSteeredMessage(bot, "keep me");
    const second = queueSteeredMessage(bot, "drop me");
    expect(cancelSteeredMessage(bot.id, "thread-cancel", second.id)).toBe("removed");
    expect(cancelSteeredMessage(bot.id, "thread-cancel", "missing")).toBe("missing");
    expect(_queuedCount("thread-cancel")).toBe(1);

    bot.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0][2]).toBe("keep me");
    expect(store.messages.map((m) => m.queueId)).toEqual([first.id]);
    expect(_queuedCount("thread-cancel")).toBe(0);
  });

  it("keeps reply metadata and the provider-facing reply prompt while queued", () => {
    const bot = fakeBot("bot-reply", "thread-reply", true);
    const store = fakeStore([bot]);
    queueSteeredMessage(bot, "That part", {
      replyToId: "original-message",
      prompt: "Reply context\nThat part",
    });
    bot.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(store.messages[0]).toMatchObject({ text: "That part", replyToId: "original-message" });
    expect(run.mock.calls[0][2]).toBe("Reply context\nThat part");
  });

  it("fires nothing when nothing is queued", () => {
    const run = vi.fn();
    drainSteeredMessages(fakeStore([fakeBot("bot-c", "thread-c", false)]), run);
    expect(run).not.toHaveBeenCalled();
  });

  it("runs batches an update already committed one at a time, in their place, without appending them again", () => {
    // Finding 3: carried sends used to start all at once after a restart, so a
    // second one for the same bot ended as "already working" and never ran.
    const bot = fakeBot("bot-carried", "thread-carried", false);
    const store = fakeStore([bot]);
    const committed = (text: string, heldAt: number) => {
      const line = store.appendMessage("thread-carried", { role: "user", kind: "text", text });
      return {
        messageId: line.id,
        text,
        prompt: text,
        committed: { userMessageId: line.id, excludeIds: [line.id], relayed: text.includes("relayed"), heldAt },
      };
    };
    const first = committed("first carried send", 1);
    const second = committed("second carried send, relayed", 2);
    restoreSteeredEntries([{ threadId: "thread-carried", botId: "bot-carried", items: [first, second] }]);
    // Something queued since waits behind both.
    bot.busy = true;
    queueSteeredMessage(bot, "typed after the restart");
    bot.busy = false;
    const before = store.messages.length;

    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0]).toEqual([
      "bot-carried", "thread-carried", "first carried send",
      expect.objectContaining({ id: first.messageId }), [first.messageId], undefined, first.committed,
    ]);
    expect(store.messages).toHaveLength(before);

    // The first one is running: the second waits, and nothing errors.
    bot.busy = true;
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    bot.busy = false;
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(2);
    expect(run.mock.calls[1][2]).toBe("second carried send, relayed");
    expect(run.mock.calls[1][6]).toMatchObject({ relayed: true });
    expect(store.messages).toHaveLength(before);

    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(3);
    expect(run.mock.calls[2][2]).toBe("typed after the restart");
    expect(run.mock.calls[2][6]).toBeUndefined();
    expect(store.messages.at(-1)).toMatchObject({ text: "typed after the restart" });
    expect(_queuedCount("thread-carried")).toBe(0);
  });

  it("skips a committed batch whose line has left the thread", () => {
    const bot = fakeBot("bot-gone-line", "thread-gone-line", false);
    const store = fakeStore([bot]);
    restoreSteeredEntries([{
      threadId: "thread-gone-line",
      botId: "bot-gone-line",
      items: [
        { messageId: "gone", text: "gone", prompt: "gone", committed: { userMessageId: "gone", excludeIds: ["gone"], relayed: false, heldAt: 1 } },
        { messageId: "q1", text: "still here", prompt: "still here" },
      ],
    }]);
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0][2]).toBe("still here");
    expect(_queuedCount("thread-gone-line")).toBe(0);
  });

  it("starts one batch per bot per pass, even across two of its threads", () => {
    const bot = fakeBot("bot-two-threads", "thread-one", true);
    bot.tasks = ["thread-one", "thread-two"].map((threadId) => ({ threadId, title: threadId, createdAt: 0, resumeCursors: {} }));
    const store = fakeStore([bot]);
    queueSteeredMessage(bot, "on the first thread");
    bot.threadId = "thread-two";
    queueSteeredMessage(bot, "on the second thread");
    bot.busy = false;
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0][2]).toBe("on the first thread");
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(2);
    expect(run.mock.calls[1][2]).toBe("on the second thread");
  });

  it("rechecks an idle bot without admitting another bot's queued work", () => {
    const target = fakeBot("recheck-target", "recheck-target-thread", false);
    const other = fakeBot("recheck-other", "recheck-other-thread", false);
    const store = fakeStore([target, other]);
    queueSteeredMessage(other, "unrelated work");
    queueSteeredMessage(target, "declined steer");
    const run = vi.fn();
    drainSteeredMessages(store, run, target.id);
    expect(run.mock.calls.map(([botId, , prompt]) => ({ botId, prompt })))
      .toEqual([{ botId: target.id, prompt: "declined steer" }]);
    expect(_queuedCount(other.threadId)).toBe(1);
    drainSteeredMessages(store, run);
    expect(run.mock.calls.map(([botId]) => botId)).toEqual([target.id, other.id]);
  });

  it("commits every waiting batch for an update with no pass cap, and leaves a busy bot's for the caller", () => {
    // Kody 4227445923: the update's commit loop stopped after 100 passes, and
    // every batch past that was never carried: lost with the restart.  150
    // Linq chats are 150 batches, one per pass.
    const idle = fakeBot("bot-many", "thread-many", true);
    const busy = fakeBot("bot-busy-commit", "thread-busy-commit", true);
    const store = fakeStore([idle, busy]);
    for (let chat = 0; chat < 150; chat += 1) queueSteeredMessage(idle, `chat ${chat}`, { linqChatId: `chat-${chat}` });
    queueSteeredMessage(busy, "waits behind a running turn");
    idle.busy = false;
    const run = vi.fn();
    drainEveryReadyBatch(store, run);
    expect(run).toHaveBeenCalledTimes(150);
    expect(run.mock.calls.map((call) => call[2])).toEqual(Array.from({ length: 150 }, (_, chat) => `chat ${chat}`));
    expect(_queuedCount("thread-many")).toBe(0);
    // A busy bot's queue is left where it is, for the update to carry.
    expect(_queuedCount("thread-busy-commit")).toBe(1);
    expect(takeSteeredEntries((botId) => botId === "bot-busy-commit")).toHaveLength(1);
  });

  it("drops the queue of a deleted bot without running it", () => {
    const bot = fakeBot("bot-d", "thread-d", true);
    queueSteeredMessage(bot, "orphaned");
    const run = vi.fn();
    drainSteeredMessages(fakeStore([]), run);
    expect(run).not.toHaveBeenCalled();
    expect(_queuedCount("thread-d")).toBe(0);
  });

  it("drops former-owner sends without appending an Off notice or touching the new owner's queue", () => {
    const old = fakeBot("bot-transferred-from", "thread-transferred", true);
    const next = fakeBot("bot-transferred-to", "thread-transferred", true);
    const store = fakeStore([old, next]);
    queueSteeredMessage(old, "orphan behind the old owner");
    old.threadId = "old-owner-new-thread";
    const run = vi.fn();
    drainSteeredMessages(store, run);
    expect(_queuedCount(next.threadId)).toBe(0);
    expect(run).not.toHaveBeenCalled();
    expect(store.messages).toEqual([]);

    const orphan = queueSteeredMessage(old, "stale queue for a moved thread", { threadId: next.threadId });
    expect(cancelSteeredMessage(next.id, next.threadId, orphan.id)).toBe("missing");
    dropQueuedForOffBot(store, old.id);
    expect(store.messages).toEqual([]);

    queueSteeredMessage(old, "left over before new admission", { threadId: next.threadId });
    const accepted = queueSteeredMessage(next, "the new owner's send");
    next.busy = false;
    drainSteeredMessages(store, run);
    expect(run).toHaveBeenCalledTimes(1);
    expect(run.mock.calls[0]?.slice(0, 3)).toEqual([next.id, next.threadId, "the new owner's send"]);
    expect(store.messages).toMatchObject([{ queueId: accepted.id, text: "the new owner's send" }]);
  });

  it("restores all parked threads before notifying the journal", () => {
    const bots = [fakeBot("restore-one", "restored-one", true), fakeBot("restore-two", "restored-two", true)];
    for (const bot of bots) queueSteeredMessage(bot, bot.threadId);
    const entries = takeSteeredEntries((botId) => bots.some((bot) => bot.id === botId));
    const record = vi.fn(snapshotSteerQueue);
    setSteerQueueObserver(record);
    try {
      restoreSteeredEntries(entries, false);
      expect(record).not.toHaveBeenCalled();
      expect(snapshotSteerQueue()).toEqual(expect.arrayContaining(entries));
      takeSteeredEntries((botId) => bots.some((bot) => bot.id === botId));

      record.mockClear();
      restoreSteeredEntries(entries);
      expect(record).toHaveBeenCalledTimes(1);
      expect(record.mock.results[0]?.value).toEqual(expect.arrayContaining(entries));
    } finally {
      setSteerQueueObserver(null);
      takeSteeredEntries((botId) => bots.some((bot) => bot.id === botId));
    }
  });

  it("drops every thread one bot owns for a typed /stop, and no one else's", () => {
    const mine = fakeBot("bot-stop-all", "thread-stop-active", true);
    const other = fakeBot("bot-untouched", "thread-untouched", true);
    fakeStore([mine, other]);
    queueSteeredMessage(mine, "on the active thread");
    queueSteeredMessage(mine, "on a side thread", { threadId: "thread-stop-side" });
    queueSteeredMessage(other, "not mine");
    expect(queuedMessageIdsForBot(mine.id)).toHaveLength(2);
    expect(dropSteeredMessagesForBot(mine.id)).toBe(2);
    expect(_queuedCount("thread-stop-active")).toBe(0);
    expect(_queuedCount("thread-stop-side")).toBe(0);
    expect(_queuedCount("thread-untouched")).toBe(1);
  });

});

// ── e2e: the real server on the gated fake ACP fleet ───────────────────
describe("steer-queue e2e (fake ACP fleet)", () => {
  let child: ChildProcess;
  let home: string;
  let stderr = "";
  let drainGate: string;
  let stopGate: string;
  let stopRpcDump: string;

  const api = async (
    method: string,
    path: string,
    body?: JsonObject,
  ): Promise<{ status: number; body: any }> => {
    const res = await fetch(`${BASE}${path}`, {
      method,
      headers: body ? { "content-type": "application/json" } : undefined,
      body: body ? JSON.stringify(body) : undefined,
    });
    return { status: res.status, body: await res.json() };
  };

  const botById = async (id: string) =>
    (await api("GET", "/api/bots")).body.bots.find((b: any) => b.id === id);

  const echoes = (bot: any): any[] =>
    bot.messages.filter((m: any) => m.role === "bot" && m.kind === "text" && m.text?.startsWith("echo: "));

  const until = async (probe: () => Promise<boolean>, what: string, timeoutMs = 30_000) => {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      if (await probe()) return;
      if (Date.now() > deadline) throw new Error(`${what} never happened. stderr: ${stderr.slice(-2000)}`);
      await new Promise((r) => setTimeout(r, 200));
    }
  };

  const newBot = async (instanceId: string, name: string) => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    await api("PATCH", `/api/bots/${bot.id}`, { name, modelSelection: { instanceId, model: "fake-model" } });
    return bot;
  };

  const claudeGates = (mode: string) => ({
    turn: join(home, "gates", `${mode}-claude.gate`),
    entered: join(home, "gates", `${mode}-late-write-entered`),
    release: join(home, "gates", `${mode}-late-write-release`),
  });

  beforeAll(async () => {
    chmodSync(FAKE_CLI, 0o755);
    home = mkdtempSync(join(tmpdir(), "omb-steer-test-"));
    mkdirSync(join(home, ".botfleet"), { recursive: true });
    mkdirSync(join(home, "gates"), { recursive: true });
    drainGate = join(home, "gates", "drain.gate");
    stopGate = join(home, "gates", "stop.gate");
    stopRpcDump = join(home, "gates", "stop.rpc");
    const bootJournal = join(home, ".botfleet", STEER_JOURNAL_FILE);
    writeFileSync(bootJournal, JSON.stringify({ version: 1, sends: [], queued: [], rooms: [] }));
    const lateWriteFixture = join(home, "late-write.mjs");
    // Hold only the first provider stdin write for this prompt. The harness
    // still drives the real HTTP route, Claude adapter, and completion fold.
    writeFileSync(lateWriteFixture, `
      import { existsSync, writeFileSync } from "node:fs";
      import { Socket } from "node:net";
      const originalWrite = Socket.prototype.write;
      const gates = ${JSON.stringify({
        [LATE_STEER + " legacy"]: claudeGates("legacy"),
        [LATE_STEER + " lifecycle"]: claudeGates("lifecycle"),
      })};
      const held = new Set();
      Socket.prototype.write = function (data, ...args) {
        const prompt = typeof data === "string" && data.startsWith('{"type":"user",')
          ? JSON.parse(data).message.content
          : undefined;
        if (typeof prompt === "string" && Object.hasOwn(gates, prompt) && !held.has(prompt)) {
          held.add(prompt);
          const paths = gates[prompt];
          writeFileSync(paths.entered, "entered");
          const callback = args.at(-1);
          const gate = setInterval(() => {
            if (!existsSync(paths.release)) return;
            clearInterval(gate);
            callback(new Error("fixture declined the stdin write"));
          }, 10);
          gate.unref();
          return true;
        }
        return originalWrite.call(this, data, ...args);
      };
    `);
    chmodSync(FAKE_CLAUDE_CLI, 0o755);
    writeFileSync(
      join(home, ".botfleet", "config.json"),
      JSON.stringify({
        conversationMode: "projects",
        instances: {
          steer: {
            driver: "grokAgent",
            environment: { FAKE_ACP_MODE: "echo-gated", FAKE_ACP_GATE_FILE: drainGate },
            config: { cli: FAKE_CLI, fullAuto: true },
          },
          legacy: {
            driver: "claudeAgent",
            // Legacy result frames report the provider's queued count. A
            // write still awaiting its callback does not change that count.
            environment: { FAKE_CLAUDE_MODE: "queued-steer", FAKE_CLAUDE_GATE: claudeGates("legacy").turn, FAKE_CLAUDE_LIFECYCLE: "0" },
            config: { cli: FAKE_CLAUDE_CLI },
          },
          lifecycle: {
            driver: "claudeAgent",
            environment: { FAKE_CLAUDE_MODE: "queued-steer", FAKE_CLAUDE_GATE: claudeGates("lifecycle").turn },
            config: { cli: FAKE_CLAUDE_CLI },
          },
          // the RPC dump lets the interrupt test wait for session/prompt to
          // be in flight — interrupting earlier would be a no-op on a turn
          // the driver has not registered yet
          steerStop: {
            driver: "grokAgent",
            environment: {
              FAKE_ACP_MODE: "echo-gated",
              FAKE_ACP_GATE_FILE: stopGate,
              FAKE_ACP_RPC_DUMP: stopRpcDump,
            },
            config: { cli: FAKE_CLI, fullAuto: true },
          },
        },
      }),
    );

    const env: NodeJS.ProcessEnv = {
      HOME: home,
      USERPROFILE: home,
      OMB_PORT: String(PORT),
    };
    if (process.env.PATH) env.PATH = process.env.PATH;
    // Without SystemRoot, winsock fails to initialize in the child.
    if (process.env.SystemRoot) env.SystemRoot = process.env.SystemRoot;
    child = spawnDetached(process.execPath, ["--import", lateWriteFixture, join(SERVER_DIR, "index.ts")], {
      cwd: join(SERVER_DIR, ".."),
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    child.stderr!.on("data", (c) => (stderr += c));

    const deadline = Date.now() + 20_000;
    for (;;) {
      try {
        if (await harnessReady(BASE)) break;
      } catch {
        /* not up yet */
      }
      if (Date.now() > deadline) throw new Error(`server never came up. stderr:\n${stderr}`);
      if (child.exitCode !== null) throw new Error(`server exited ${child.exitCode}. stderr:\n${stderr}`);
      await new Promise((r) => setTimeout(r, 150));
    }
    // Let boot recovery's own queue drain finish before the tests exercise
    // settlement. The empty fixture journal is removed only at that point.
    await until(async () => !existsSync(bootJournal), "the boot journal cleanup");
  }, 30_000);

  afterAll(async () => {
    await waitForExit(child, { signal: "SIGTERM" });
    rmSync(home, { recursive: true, force: true });
  });

  it.each(["legacy", "lifecycle"])("drains a declined late steer once (%s Claude)", async (mode) => {
    const gates = claudeGates(mode);
    const text = `${LATE_STEER} ${mode}`;
    const instance = (await api("GET", "/api/instances")).body.instances
      .find((candidate: any) => candidate.instanceId === mode);
    const bot = (await api("POST", "/api/bots")).body.bot;
    expect((await api("PATCH", `/api/bots/${bot.id}`, {
      modelSelection: { instanceId: mode, model: instance.models.default },
    })).status).toBe(200);
    const sendPath = `/api/bots/${bot.id}/messages`;
    expect((await api("POST", sendPath, { text: "original Claude turn" })).status).toBe(202);
    await until(async () => (await botById(bot.id)).busy, "the gated original turn");

    const send = { text, busyDelivery: "steer", idempotencyKey: "late-steer-fixture" };
    const pending = api("POST", sendPath, send);
    try {
      await until(async () => existsSync(gates.entered), "the pending steer write", 5_000);
      writeFileSync(gates.turn, "settle first");
      const nativeLog = join(home, ".botfleet", "native", `${bot.threadId}.ndjson`);
      await until(async () => existsSync(nativeLog) && readFileSync(nativeLog, "utf8").includes('"type":"result"'),
        "the original provider result before the declined write", 5_000);
      const snapshot = await botById(bot.id);
      // The lifecycle-aware driver waits on the pending write UUID. The
      // legacy driver already reported the bot idle on the same result.
      expect(snapshot.busy).toBe(mode === "lifecycle");
      expect(snapshot.messages.some((message: Message) => message.text === text)).toBe(false);
    } finally {
      writeFileSync(gates.turn, "settle first");
      writeFileSync(gates.release, "decline write");
    }
    const receipt = await pending;
    expect(receipt).toMatchObject({ status: 202, body: { queued: true, threadId: bot.threadId } });
    expect((await botById(bot.id)).messages).toContainEqual(expect.objectContaining({ text, queueId: receipt.body.queueId }));
    const retry = await api("POST", sendPath, send);
    expect(retry).toMatchObject({ status: 202, body: { queueId: receipt.body.queueId, replayed: true } });
    await until(async () => {
      const snapshot = await botById(bot.id);
      return !snapshot.busy && snapshot.messages.some((message: Message) =>
        message.role === "bot" && message.text?.includes(text));
    }, "the declined steer follow-up", 5_000);
    const { messages } = await botById(bot.id);
    expect(messages.filter((message: Message) => message.role === "user" && message.text === text))
      .toEqual([expect.objectContaining({ queueId: receipt.body.queueId })]);
    expect(messages.filter((message: Message) => message.role === "bot" && message.text?.includes(text)))
      .toHaveLength(1);
  }, 30_000);

  it(
    "queues sends while busy and drains them into exactly one attended turn",
    async () => {
      const bot = await newBot("steer", "Steerable");

      // the first send starts a turn that stays open until the gate exists
      const first = await api("POST", `/api/bots/${bot.id}/messages`, { text: "first task please" });
      expect(first.status).toBe(202);
      expect(first.body.queued).toBeUndefined();
      expect((await botById(bot.id)).busy).toBe(true);

      // sends while busy stay off the transcript so they cannot become the leaf
      const second = await api("POST", `/api/bots/${bot.id}/messages`, { text: "steer two" });
      expect(second.status).toBe(202);
      expect(second.body).toMatchObject({ ok: true, queued: true });
      const third = await api("POST", `/api/bots/${bot.id}/messages`, { text: "steer three" });
      expect(third.body.queued).toBe(true);

      let snapshot = await botById(bot.id);
      expect(snapshot.busy).toBe(true);
      expect(snapshot.messages.filter((m: any) => m.role === "user").map((m: any) => m.text)).toEqual([
        "first task please",
      ]);
      expect(echoes(snapshot)).toHaveLength(0); // nothing has answered yet

      // open the gate: turn 1 settles, and the queue drains into ONE turn
      writeFileSync(drainGate, "open");
      await until(async () => {
        snapshot = await botById(bot.id);
        return !snapshot.busy && echoes(snapshot).length >= 2;
      }, "the queued turn");

      const replies = echoes(snapshot);
      // exactly one drained turn for two queued messages — not one each
      expect(replies).toHaveLength(2);
      expect(replies[0].text).toContain("first task please");
      // the drained prompt is the queued texts joined with newlines
      expect(replies[1].text).toContain("steer two\nsteer three");
      // ...and it is an ordinary attended turn: no webhook untrusted-data
      // framing, no rewind replay wrapper
      expect(replies[1].text).not.toContain("authenticated external webhook");
      expect(replies[1].text).not.toContain("[The user rewound");
      // drain appends the queued lines after the first turn's reply
      const userTexts = snapshot.messages.filter((m: any) => m.role === "user").map((m: any) => m.text);
      expect(userTexts).toEqual(["first task please", "steer two", "steer three"]);
      expect(snapshot.messages.some((m: any) => m.queued)).toBe(false);

      // an idle send with an empty queue runs one normal turn — the drain
      // adds nothing behind it
      const followUp = await api("POST", `/api/bots/${bot.id}/messages`, { text: "plain follow-up" });
      expect(followUp.body.queued).toBeUndefined();
      await until(async () => {
        snapshot = await botById(bot.id);
        return !snapshot.busy && echoes(snapshot).length >= 3;
      }, "the follow-up turn");
      expect(echoes(snapshot)).toHaveLength(3);
    },
    60_000,
  );

  it(
    "drains the queue after an interrupt — stop-then-steer",
    async () => {
      const bot = await newBot("steerStop", "Stoppable");

      const first = await api("POST", `/api/bots/${bot.id}/messages`, { text: "long job" });
      expect(first.status).toBe(202);
      expect((await botById(bot.id)).busy).toBe(true);

      const queued = await api("POST", `/api/bots/${bot.id}/messages`, { text: "after stop please" });
      expect(queued.body.queued).toBe(true);

      // wait for the prompt to be genuinely in flight before stopping it
      await until(async () => {
        try {
          return readFileSync(stopRpcDump, "utf8").includes("session/prompt");
        } catch {
          return false;
        }
      }, "the hung prompt");
      expect((await api("POST", `/api/bots/${bot.id}/interrupt`)).status).toBe(200);

      // the interrupt settles the hung turn (ACP cancel grace), and the
      // drain consumes the queue: its message loses the queued flag while
      // the steered turn waits on the still-missing gate
      await until(async () => {
        const snapshot = await botById(bot.id);
        const message = snapshot.messages.find((m: any) => m.text === "after stop please");
        return Boolean(message) && !message.queued;
      }, "the post-interrupt drain");

      writeFileSync(stopGate, "open");
      let snapshot: any;
      await until(async () => {
        snapshot = await botById(bot.id);
        return !snapshot.busy && echoes(snapshot).length >= 1;
      }, "the steered turn");

      // the interrupted turn produced no reply; the steered one answers
      const replies = echoes(snapshot);
      expect(replies).toHaveLength(1);
      expect(replies[0].text).toContain("after stop please");
    },
    60_000,
  );

  it.each(["same", "other"] as const)(
    "keeps the replacement on the %s thread running after a stale queued Stop",
    async (destination) => {
      rmSync(stopGate, { force: true });
      rmSync(stopRpcDump, { force: true });
      const bot = await newBot("steerStop", "Guarded Stop");
      const base = `/api/bots/${bot.id}`;
      const created = await api("POST", `${base}/tasks`, { title: "Current Conversation" });
      expect(created.status).toBe(201);
      const threadId: string = created.body.task.threadId;
      const otherThread: string = bot.threadId;
      const messages = `${base}/messages`;
      const interrupt = `${base}/interrupt`;
      const replacementText = `follow-up on the ${destination} thread`;
      try {
        expect((await api("POST", messages, { text: "original held turn" })).status).toBe(202);
        await until(async () => {
          try {
            return readFileSync(stopRpcDump, "utf8").includes("session/prompt");
          } catch {
            return false;
          }
        }, "the original prompt");

        if (destination === "other") {
          const other = await api("POST", `${base}/threads/${otherThread}/messages`, { text: replacementText });
          expect(other.body).toMatchObject({ queued: true, threadId: otherThread });
        }
        const queued = await api("POST", messages, {
          text: destination === "same" ? replacementText : "follow-up still waiting on original thread",
          busyDelivery: "queue",
        });
        expect(queued.body).toMatchObject({ queued: true, threadId, queueId: expect.any(String) });
        const guarded = { threadId: { id: threadId, expectedQueueIds: [queued.body.queueId] } };
        expect((await api("POST", interrupt, {
          threadId: { id: threadId, expectedQueueIds: [queued.body.queueId, queued.body.queueId] },
        })).status).toBe(400);
        expect((await api("POST", interrupt, guarded)).body).toMatchObject({ ok: true, stopped: true });

        const replacementThread = destination === "same" ? threadId : otherThread;
        await until(async () => {
          const snapshot = await botById(bot.id);
          if (!snapshot.busy || snapshot.inflightThreadId !== replacementThread) return false;
          return destination === "other" || snapshot.messages.some(
            (message: Message) => message.role === "user" && message.text === replacementText,
          );
        }, "the replacement turn");
        const stale = await api("POST", interrupt, guarded);
        expect(stale.status).toBe(409);
        expect(await botById(bot.id)).toMatchObject({ busy: true, inflightThreadId: replacementThread });

        writeFileSync(stopGate, "open");
        await until(async () => !(await botById(bot.id)).busy, "the replacement reply");
        const transcript = await api("GET", `/api/threads/${replacementThread}/messages?limit=200`);
        const replies = echoes(transcript.body);
        expect(replies).toHaveLength(1);
        expect(replies[0].text).toContain(replacementText);
      } finally {
        writeFileSync(stopGate, "open");
        await api("DELETE", base);
      }
    },
    60_000,
  );

  it("cancels the scoped routine receipt and lets another routine on the same thread run", async () => {
    rmSync(stopGate, { force: true });
    rmSync(stopRpcDump, { force: true });
    const bot = await newBot("steerStop", "Routine Stop");
    const routineIds: string[] = [];
    const runRoutine = async (name: string) => {
      const make = await api("POST", "/api/routines", {
        name, prompt: name, botId: bot.id, runOn: "bot", enabled: false,
        schedule: { type: "daily", time: "10:00", weekdays: [1] },
      });
      expect(make.status).toBe(201);
      routineIds.push(make.body.routine.id);
      const run = await api("POST", `/api/routines/${make.body.routine.id}/run`, {});
      expect(run.status).toBe(201);
      return String(run.body.run.id);
    };
    const runById = async (id: string) => (await api("GET", "/api/routines")).body.runs.find(
      (run: { id: string }) => run.id === id,
    );
    try {
      const first = await runRoutine("Original scoped routine");
      await until(async () => {
        try {
          return readFileSync(stopRpcDump, "utf8").includes("session/prompt");
        } catch {
          return false;
        }
      }, "the original routine prompt");
      const original = await runById(first);
      const second = await runRoutine("Unrelated queued routine");
      expect(await runById(second)).toMatchObject({ status: "queued" });

      const stopped = await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: original.threadId });
      expect(stopped.body).toMatchObject({ ok: true, stopped: true });
      expect(await runById(first)).toMatchObject({
        status: "cancelled", outcomeCode: "cancelled", failurePhase: "lifecycle",
      });
      await until(async () => (await runById(second)).status === "running", "the unrelated routine starting");
      const successor = await runById(second);
      expect(successor.threadId).toBe(original.threadId);
      writeFileSync(stopGate, "open");
      await until(async () => (await runById(second)).status === "completed", "the unrelated routine completing");
    } finally {
      writeFileSync(stopGate, "open");
      for (const id of routineIds) await api("DELETE", `/api/routines/${id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 60_000);
});
