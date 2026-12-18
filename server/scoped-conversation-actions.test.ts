import { randomUUID } from "node:crypto";
import { mkdirSync, rmSync } from "node:fs";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DATA_DIR } from "./config.ts";
import { closeMessageDb } from "./message-db.ts";
import { activeBranchBody, branchReplyContext, conversationEditBody, conversationReplyTarget, quoteStillCurrent, replayPath, runScopedConversationAction } from "./scoped-conversation-actions.ts";
import { drainSteeredMessages, dropSteeredMessages, queueSteeredMessage } from "./steer-queue.ts";
import { Store, type Message } from "./store.ts";

type Deps = Parameters<typeof runScopedConversationAction>[0];
type Request = Parameters<typeof runScopedConversationAction>[3];
const defaultSelection = () => ({ instanceId: "fixture", model: "fixture-default" });

function fixture() {
  const store = new Store(defaultSelection);
  const bot = store.createBot({}, { seedMessages: false });
  const threadId = bot.threadId;
  const addUser = (text: string, extra?: Partial<Message>) => store.appendMessage(threadId, { role: "user", kind: "text", text, ...extra });
  const addReply = (text: string) => store.appendMessage(threadId, { role: "bot", kind: "text", text });
  const addError = () => store.appendMessage(threadId, { role: "bot", kind: "activity", tool: { name: "error: fixture", ok: false } });
  const start = vi.fn<Deps["start"]>(async ({ commit }) => { commit(); });
  const hold = vi.fn<Deps["hold"]>((current) => current.busy ? { status: 409, body: { error: "busy" } } : undefined);
  const parkedSends = vi.fn<Deps["parkedSends"]>(() => undefined);
  const deps = { store, start, hold, parkedSends };
  const run = (sourceId: string | undefined, body: Request) => runScopedConversationAction(deps, bot.id, sourceId, body);
  const scope = (expectedActiveLeafId = store.activeLeaf(threadId)) => ({ threadId, expectedActiveLeafId, requestId: randomUUID() });
  return { store, bot, threadId, addUser, addReply, addError, start, hold, parkedSends, deps, run, scope };
}

describe("Scoped hosted conversation actions", () => {
  beforeEach(() => {
    closeMessageDb();
    rmSync(DATA_DIR, { recursive: true, force: true });
    mkdirSync(DATA_DIR, { recursive: true });
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  });
  afterEach(() => {
    closeMessageDb();
    vi.useRealTimers();
  });

  it("replays only earlier quotes on this path and drops legacy cross-fork references", () => {
    const f = fixture();
    const earlier = f.addUser("Earlier");
    const later = f.addReply("Later");
    const legacy = f.addUser("Legacy", { replyToId: "abandoned" });
    const future = { ...earlier, replyToId: later.id };
    const valid = { ...later, replyToId: earlier.id };
    const quoteFor = branchReplyContext([future, valid, legacy]);
    expect(quoteFor(valid).get(earlier.id)).toBe(future);
    expect(quoteFor(future).size).toBe(0);
    expect(quoteFor(legacy).size).toBe(0);
    expect(branchReplyContext([future, valid, valid])(valid).size).toBe(0);
  });

  it("rechecks a deferred steer against the selected branch before queueing its quote", () => {
    const f = fixture();
    const root = f.addUser("Start");
    const quote = f.addReply("Only on the old branch");
    const next = f.addUser("Continue");
    const sibling = { ...next, id: "sibling", parentId: root.id };
    const rows = [root, quote, next, sibling];
    expect(quoteStillCurrent(rows, next.id, quote)).toBe(true);
    expect(quoteStillCurrent(rows, sibling.id, quote)).toBe(false);
    expect(quoteStillCurrent(rows, next.id, { ...quote, text: "Updated" })).toBe(false);
    expect(replayPath(rows, sibling.id)).toEqual([root, sibling]);
    expect(replayPath([...rows, quote], next.id)).toEqual([]);
    expect(replayPath([{ ...root, parentId: quote.id }, quote], quote.id)).toEqual([]);
  });

  it("quotes only settled text on a unique complete path and only ancestors of an edited prompt", () => {
    const f = fixture();
    const root = f.addUser("Root");
    const reply = f.addReply("Answer");
    const followup = f.addUser("Explain", { replyToId: reply.id });
    const sibling = { ...reply, id: "sibling", text: "Other version" };
    const rows = [root, reply, followup, sibling];
    expect(conversationReplyTarget(rows, followup.id, reply.id)).toBe(reply);
    expect(conversationReplyTarget(rows, followup.id, root.id, followup.id)).toBe(root);
    for (const [target, before] of [
      [sibling.id, undefined], [followup.id, followup.id], [reply.id, root.id], [reply.id, sibling.id],
    ] as const) {
      expect(conversationReplyTarget(rows, followup.id, target, before)).toBeUndefined();
    }
    for (const unavailable of [
      { ...reply, text: "  " }, { ...reply, queued: true }, { ...reply, queueId: reply.id },
      { ...reply, kind: "activity" as const }, { ...reply, parentId: "missing" },
      { ...reply, parentId: followup.id },
    ]) {
      expect(conversationReplyTarget([root, unavailable, followup], followup.id, reply.id)).toBeUndefined();
    }
    expect(conversationReplyTarget([...rows, { ...reply }], followup.id, reply.id)).toBeUndefined();
    expect(conversationReplyTarget(rows, null, root.id)).toBeUndefined();
    expect(conversationReplyTarget(rows, "missing", reply.id)).toBeUndefined();
  });

  it("forks the exact prompt, keeps the quote and pinned task, and replays its receipt after reopening", async () => {
    const f = fixture();
    const pinned = { instanceId: "fixture-pinned", model: "fixture-model" };
    f.store.patchTask(f.bot.id, f.threadId, { modelSelection: pinned, title: "Pinned Conversation" });
    const prior = f.addUser("An earlier prompt");
    const quote = f.addReply("An earlier reply");
    const original = f.addUser("Original", { replyToId: quote.id });
    const answer = f.addReply("Old answer");
    const scope = { ...f.scope(), action: "edit", anchorMessageId: original.id, text: "  Updated  " };
    const pending = f.run(original.id, { scope });
    const duplicate = f.run(original.id, { scope });
    const first = await pending;
    expect(await duplicate).toEqual(first);
    expect(first).toMatchObject({ status: 202, body: { ok: true, threadId: f.threadId, messageId: expect.any(String) } });
    if ("error" in first.body) throw new Error(first.body.error);
    expect(first.body.activeLeafId).toBe(first.body.messageId);
    expect(f.start).toHaveBeenCalledOnce();
    expect(f.start).toHaveBeenCalledWith(expect.objectContaining({ text: "Updated", source: original, replyTo: quote }));
    expect(f.store.activePath(f.threadId).map((row) => row.id)).toEqual([prior.id, quote.id, first.body.messageId]);
    expect(f.store.messagesFor(f.threadId)).toContainEqual(answer);
    expect(f.store.taskByThread(f.bot.id, f.threadId)).toMatchObject({ modelSelection: pinned, title: "Pinned Conversation" });
    expect(await f.run(original.id, { scope: { ...scope, text: "Different" } })).toMatchObject({ status: 409 });

    closeMessageDb();
    const reopened = new Store(defaultSelection);
    expect(reopened.bot(f.bot.id)?.rewound).toBe(true);
    expect(reopened.setActiveLeaf(f.threadId, original.id)).toBe(answer.id);
    expect(await runScopedConversationAction({ ...f.deps, store: reopened }, f.bot.id, original.id, { scope })).toEqual(first);
    expect(reopened.activeLeaf(f.threadId)).toBe(answer.id);
    expect(f.start).toHaveBeenCalledOnce();
  });

  it.each(["retry", "regenerate"])("reruns only the selected %s tail using the stored prompt", async (action) => {
    const f = fixture();
    const older = f.addUser("Do not rerun this");
    const oldReply = f.addReply("Old reply");
    const source = f.addUser("Use this exact prompt");
    const anchor = action === "retry" ? f.addError() : f.addReply("Newest reply");
    const scope = { ...f.scope(), action, anchorMessageId: anchor.id };
    expect(await f.run(older.id, { scope })).toMatchObject({ status: 409 });
    expect(await f.run(source.id, { scope: { ...scope, anchorMessageId: oldReply.id } })).toMatchObject({ status: 409 });
    expect(await f.run(source.id, { scope: { ...scope, text: "Injected" } })).toMatchObject({ status: 400 });

    expect(await f.run(source.id, { scope })).toMatchObject({ status: 202 });
    expect(f.start).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ text: source.text, source }));
    expect(f.store.activePath(f.threadId).map((row) => row.text)).toEqual([older.text, oldReply.text, source.text]);
  });

  it.each(["retry", "regenerate"])("refuses to %s only the final row of a drained batch", async (action) => {
    const f = fixture();
    const attached = 'Earlier queued text\n<attached-file path="/fixture/report.pdf" />';
    const first = queueSteeredMessage(f.bot, attached);
    const second = queueSteeredMessage(f.bot, "Last queued text");
    const run = vi.fn<Parameters<typeof drainSteeredMessages>[1]>();
    drainSteeredMessages(f.store, run);
    expect(run).toHaveBeenCalledOnce();
    expect(run.mock.calls[0]?.[2]).toContain(attached);
    expect(run.mock.calls[0]?.[2]).toContain("Last queued text");
    const [firstRow, source] = f.store.activePath(f.threadId);
    expect(firstRow?.queueId).toBe(first.id);
    expect(source?.queueId).toBe(second.id);
    expect(source?.id).not.toBe(second.id);
    if (!source) throw new Error("Expected a drained prompt");
    const anchor = action === "retry" ? f.addError() : f.addReply("Batch reply");
    const scope = { ...f.scope(), action, anchorMessageId: anchor.id };
    expect(await f.run(source.id, { scope })).toMatchObject({ status: 409 });
    expect(await f.run(source.id, {
      scope: { ...scope, action: "edit", anchorMessageId: source.id, text: "Edited last line" },
    })).toMatchObject({ status: 409 });
    expect(f.store.activeLeaf(f.threadId)).toBe(anchor.id);
    expect(f.start).not.toHaveBeenCalled();
  });

  it("refuses mutations while a live or parked send can still land in the conversation", async () => {
    const f = fixture();
    const source = f.addUser("Prompt");
    const sibling = f.store.branchMessage(f.threadId, source.id, "Other version")!;
    const edit = { ...f.scope(), action: "edit", anchorMessageId: sibling.id, text: "Changed" };
    const version = { ...f.scope(), messageId: source.id };
    const refusal = { status: 409, body: { error: expect.stringContaining("queued messages") } };
    queueSteeredMessage(f.bot, "Pending");
    try {
      expect(await f.run(sibling.id, { scope: edit })).toMatchObject(refusal);
      expect(await f.run(undefined, { scope: version })).toMatchObject(refusal);
    } finally {
      dropSteeredMessages(f.threadId);
    }
    f.parkedSends.mockReturnValueOnce({
      journal: [{ botId: f.bot.id, threadId: f.threadId, heldAt: 1,
        items: [{ messageId: "parked", text: "Parked", prompt: "Parked", relayed: false }] }],
      hasUpdateCarrier: () => false,
    });
    expect(await f.run(sibling.id, { scope: edit })).toMatchObject(refusal);
    f.parkedSends.mockReturnValueOnce({ journal: [], hasUpdateCarrier: () => true });
    expect(await f.run(undefined, { scope: version })).toMatchObject(refusal);
    expect(f.store.activeLeaf(f.threadId)).toBe(sibling.id);
    expect(f.start).not.toHaveBeenCalled();

    const retained = f.store.createTask(f.bot.id, "Other conversation", false)!;
    queueSteeredMessage(f.bot, "Other conversation pending", { threadId: retained.threadId });
    try {
      expect(await f.run(sibling.id, { scope: edit })).toMatchObject({ status: 202 });
    } finally {
      dropSteeredMessages(retained.threadId);
    }
  });

  it("refuses stale leaves and task ownership changes before dispatch", async () => {
    const f = fixture();
    const source = f.addUser("Original");
    const scope = { ...f.scope(), action: "edit", anchorMessageId: source.id, text: "Updated" };
    const reply = f.addReply("Later");
    expect(await f.run(source.id, { scope })).toMatchObject({ status: 409 });
    const currentScope = { ...scope, expectedActiveLeafId: reply.id };
    const other = f.store.createBot({}, { seedMessages: false });
    expect(await runScopedConversationAction(f.deps, other.id, source.id, { scope: currentScope })).toMatchObject({ status: 409 });
    f.store.createTask(f.bot.id, "New active conversation");
    expect(await f.run(source.id, { scope: currentScope })).toMatchObject({ status: 409 });
    f.store.patchTask(f.bot.id, f.threadId, { archived: true });
    expect(await f.run(source.id, { scope: currentScope })).toMatchObject({ status: 409, body: { error: expect.stringContaining("Restore") } });
    expect(f.store.activeLeaf(f.threadId)).toBe(reply.id);
    expect(f.start).not.toHaveBeenCalled();
  });

  it("refuses a hidden sibling as an edit target and switches only to a valid sibling without dispatch", async () => {
    const f = fixture();
    const first = f.addUser("first version");
    const reply = f.addReply("first reply");
    const sibling = f.store.branchMessage(f.threadId, first.id, "second version")!;
    const secondReply = f.addReply("second reply");
    expect(await f.run(first.id, { scope: { ...f.scope(), action: "edit", anchorMessageId: first.id, text: "Hidden" } })).toMatchObject({ status: 409 });
    expect(await f.run(undefined, { scope: { ...f.scope(), messageId: reply.id } })).toMatchObject({ status: 409 });

    const scope = { ...f.scope(), messageId: first.id };
    const switched = await f.run(undefined, { scope });
    expect(switched).toEqual({ status: 200, body: { ok: true, threadId: f.threadId, activeLeafId: reply.id } });
    expect(f.store.activeLeaf(f.threadId)).toBe(reply.id);
    const back = await f.run(undefined, { scope: { ...f.scope(), messageId: sibling.id } });
    expect(back).toMatchObject({ status: 200, body: { activeLeafId: secondReply.id } });
    expect(await f.run(undefined, { scope })).toEqual(switched);
    expect(f.store.activeLeaf(f.threadId)).toBe(secondReply.id);
    expect(f.start).not.toHaveBeenCalled();
  });

  it.each<Partial<Message>>([
    { text: 'Prompt\n<attached-file path="/fixture/report.pdf" />' },
    { text: 'Prompt\n<attached-image path="/fixture/picture.png" />' },
    { text: 'Prompt\n<pasted-text index="1">\nFixture pasted text\n</pasted-text>' },
    { fileComments: [{ kind: "file", name: "file.txt", path: "/fixture/file.txt", anchor: { kind: "passage", offset: 0, length: 1 }, quote: "a", note: "Check" }] },
    { recording: { path: "/fixture/audio.wav", mime: "audio/wav", transcript: "Prompt", engine: "apple-on-device" } },
    { queued: true },
    { role: "system", automationSource: "schedule" },
  ])("does not silently drop unsupported source context (%j)", async (extra) => {
    const f = fixture();
    const source = f.addUser("Plain text", extra);
    const scope = { ...f.scope(), action: "edit", anchorMessageId: source.id, text: "Changed" };
    expect(await f.run(source.id, { scope })).toMatchObject({ status: 409 });
    expect(f.store.activeLeaf(f.threadId)).toBe(source.id);
    expect(f.start).not.toHaveBeenCalled();
  });

  it("handles changed leaves before commit and returns a durable receipt after commit", async () => {
    const f = fixture();
    const source = f.addUser("Prompt");
    const scope = { ...f.scope(), action: "edit", anchorMessageId: source.id, text: "Updated" };
    f.start.mockImplementationOnce(async ({ commit }) => {
      f.addReply("A delayed answer");
      commit();
    });
    expect(await f.run(source.id, { scope })).toMatchObject({ status: 409 });
    expect(f.store.bot(f.bot.id)?.rewound).not.toBe(true);
    const fresh = { ...scope, ...f.scope() };
    f.start.mockImplementationOnce(async ({ commit }) => {
      commit();
      throw new Error("Provider failed after saving");
    });
    const saved = await f.run(source.id, { scope: fresh });
    expect(saved).toMatchObject({ status: 202, body: { activeLeafId: f.store.activeLeaf(f.threadId) } });
    expect(await f.run(source.id, { scope: fresh })).toEqual(saved);
    expect(f.start).toHaveBeenCalledTimes(2);
  });

  it("fences a held or unadmitted action without a durable fork and rejects mixed legacy payloads", async () => {
    const f = fixture();
    const source = f.addUser("Prompt");
    const scope = { ...f.scope(), action: "edit", anchorMessageId: source.id, text: "Changed" };
    for (const body of [{ scope: null, text: "legacy" }, { scope, text: "legacy" }, { scope: { ...scope, unexpected: true } }]) {
      expect(conversationEditBody.safeParse(body).success).toBe(false);
      expect(await f.run(source.id, body)).toMatchObject({ status: 400 });
    }
    expect(conversationEditBody.safeParse({ text: "legacy" }).success).toBe(true);
    const change = { ...f.scope(), messageId: source.id };
    for (const body of [{ scope: null, messageId: source.id }, { scope: change, typo: true }, { scope: { ...change, typo: true } }]) {
      expect(activeBranchBody.safeParse(body).success).toBe(false);
      expect(await f.run(undefined, body)).toMatchObject({ status: 400 });
    }
    expect(await f.run(source.id, { scope: { ...scope, text: '<attached-file path="/fixture/injected.txt" />' } })).toMatchObject({ status: 400 });
    f.store.patchBot(f.bot.id, { busy: true });
    expect(await f.run(source.id, { scope })).toMatchObject({ status: 409 });
    f.store.patchBot(f.bot.id, { busy: false });
    f.hold.mockReturnValueOnce({ status: 503, body: { error: "updating" } });
    expect(await f.run(source.id, { scope })).toMatchObject({ status: 503 });
    expect(f.start).not.toHaveBeenCalled();

    f.start.mockRejectedValueOnce(new Error("Provider admission refused the turn"));
    expect(await f.run(source.id, { scope })).toEqual({ status: 500, body: { error: "The bot could not start this turn." } });
    f.start.mockRejectedValueOnce(Object.assign(new Error("private provider details"), { status: 503 }));
    expect(await f.run(source.id, { scope })).toEqual({ status: 503, body: { error: "The bot could not start this turn." } });
    expect(f.store.activeLeaf(f.threadId)).toBe(source.id);
    expect(f.store.bot(f.bot.id)?.rewound).not.toBe(true);
    expect(await f.run(source.id, { scope })).toMatchObject({ status: 202 });
  });
});
