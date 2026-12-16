// side-question.ts: the side question's own rules —  the answer is read from
// the conversation beside it, the answer never enters that conversation, a
// follow-up reads the earlier turns, and a full or busy side question is
// refused before it pays for an answer.
import { describe, expect, it, vi } from "vitest";

import {
  answerSideQuestion, dropSideQuestion, sideQuestionRequest, sideQuestionSelection,
  type SideQuestionDeps, type SideQuestionResult,
} from "./side-question.ts";
import { createSideConversations } from "./side-conversations.ts";
import { SIDE_QUESTION_MAX_EXCHANGES, type SideContextRow } from "../shared/side-question.ts";

const row = (id: string, role: SideContextRow["role"], text: string): SideContextRow =>
  ({ id, role, kind: "text", text });

/** The side id a result carries;  an error carries none. */
function sideIdOf(result: SideQuestionResult): string {
  if ("sideId" in result.body) return result.body.sideId;
  throw new Error("the result carries no side id");
}

function fixture(overrides: Partial<SideQuestionDeps> = {}) {
  const prompts: string[] = [];
  const transcript: SideContextRow[] = [
    row("m1", "user", "How does the deploy work?"),
    row("m2", "bot", "The server pulls the image and restarts it."),
    row("m3", "system", "A routine delivered this line."),
  ];
  const deps: SideQuestionDeps = {
    ownerName: (botId, threadId) => (botId === "bot-a" && threadId === "t1" ? "Ada" : null),
    messages: () => transcript,
    writer: () => ({
      generateText: async (prompt: string) => {
        prompts.push(prompt);
        return "It pulls the image and restarts the service.";
      },
    }),
    refusal: () => null,
    conversations: createSideConversations(),
    ...overrides,
  };
  return { deps, prompts, transcript };
}

describe("sideQuestionSelection", () => {
  it("answers on the task's own model when the task has one", () => {
    const selection = sideQuestionSelection(
      { modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } },
      { modelSelection: { instanceId: "minimax", model: "minimax-m2" } }
    );
    expect(selection).toEqual({ instanceId: "minimax", model: "minimax-m2" });
  });

  it("answers on the bot's model when the task has none", () => {
    const selection = sideQuestionSelection(
      { modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } },
      undefined
    );
    expect(selection).toEqual({ instanceId: "claude", model: "claude-sonnet-5" });
  });

  it("has no engine when neither the task nor the bot names one", () => {
    expect(sideQuestionSelection({}, undefined)).toBeUndefined();
  });
});

describe("answerSideQuestion", () => {
  it("answers beside the conversation and never writes into it", async () => {
    const { deps, prompts, transcript } = fixture();
    const result = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "And who watches it?" });
    expect(result.status).toBe(200);
    expect(result.body).toMatchObject({ text: "It pulls the image and restarts the service." });
    expect(transcript).toHaveLength(3);
    expect(prompts).toHaveLength(1);
    expect(prompts[0]).toContain("<side-question>");
    expect(prompts[0]).toContain("And who watches it?");
  });

  it("reads the recent conversation, and leaves the system's own lines out", async () => {
    const { deps, prompts } = fixture();
    await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "Why?" });
    expect(prompts[0]).toContain("How does the deploy work?");
    expect(prompts[0]).toContain("The server pulls the image and restarts it.");
    expect(prompts[0]).not.toContain("A routine delivered this line.");
  });

  it("gives a follow-up the earlier turns", async () => {
    const { deps, prompts } = fixture();
    const first = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "And who watches it?" });
    const sideId = sideIdOf(first);
    const second = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "And on weekends?", sideId });
    expect(second.status).toBe(200);
    expect(sideIdOf(second)).toBe(sideId);
    expect(prompts[1]).toContain("<side-conversation>");
    expect(prompts[1]).toContain("And who watches it?");
  });

  it("refuses a question beside a conversation that is not there", async () => {
    const { deps, prompts } = fixture();
    const result = await answerSideQuestion(deps, { botId: "bot-b", threadId: "t1", text: "Hello?" });
    expect(result.status).toBe(404);
    expect(prompts).toHaveLength(0);
  });

  it("refuses a bot that may not answer now, before it pays for an answer", async () => {
    const { deps, prompts } = fixture({ refusal: () => "this bot is off" });
    const result = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "Hello?" });
    expect(result.status).toBe(409);
    expect(result.body).toMatchObject({ error: "this bot is off" });
    expect(prompts).toHaveLength(0);
  });

  it("refuses a bot with no engine that can answer", async () => {
    const { deps, prompts } = fixture({ writer: () => null });
    const result = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "Hello?" });
    expect(result.status).toBe(409);
    expect(prompts).toHaveLength(0);
  });

  it("refuses a question with no words to read", async () => {
    const { deps } = fixture({ messages: () => [] });
    const result = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "Hello?" });
    expect(result.status).toBe(409);
  });

  it("ends a side question that was dropped", async () => {
    const { deps } = fixture();
    const first = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "And who watches it?" });
    const sideId = sideIdOf(first);
    const dropped = dropSideQuestion(deps, sideId, { botId: "bot-a", threadId: "t1" });
    expect(dropped.status).toBe(200);
    const after = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "Still there?", sideId });
    expect(after.status).toBe(404);
  });

  it("takes a deleted bot's side conversations with it", async () => {
    // The bot is gone, so the answers kept beside its conversations go too.
    const conversations = createSideConversations();
    const { deps } = fixture({ conversations });
    const first = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "And who watches it?" });
    const sideId = sideIdOf(first);
    conversations.dropBot("bot-a");
    const after = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "Still there?", sideId });
    expect(after.status).toBe(404);
  });

  it("will not end another conversation's side question", async () => {
    const { deps } = fixture();
    const first = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "And who watches it?" });
    const sideId = sideIdOf(first);
    const dropped = dropSideQuestion(deps, sideId, { botId: "bot-a", threadId: "t2" });
    expect(dropped.status).toBe(200);
    const after = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "Still there?", sideId });
    expect(after.status).toBe(200);
  });

  it("refuses a full side question before it pays for an answer", async () => {
    const { deps, prompts } = fixture();
    const first = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "One?" });
    const sideId = sideIdOf(first);
    // The first ask and these follow-ups fill the side question;  the one after them is refused.
    for (let index = 0; index < SIDE_QUESTION_MAX_EXCHANGES - 1; index += 1) {
      const result = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: `Follow up ${index}`, sideId });
      expect(result.status).toBe(200);
    }
    const before = prompts.length;
    const full = await answerSideQuestion(deps, { botId: "bot-a", threadId: "t1", text: "One more?", sideId });
    expect(full.status).toBe(409);
    expect(prompts).toHaveLength(before);
  });

  it("refuses a body that names nothing", () => {
    const parsed = sideQuestionRequest.safeParse({ threadId: "t1", text: "Hello?" });
    expect(parsed.success).toBe(false);
  });

  it("refuses a body that names a side id that is not one", () => {
    const parsed = sideQuestionRequest.safeParse({ botId: "bot-a", threadId: "t1", text: "Hello?", sideId: "no spaces here" });
    expect(parsed.success).toBe(false);
  });
});

describe("selected-prompt skill review", () => {
  const request = { botId: "bot-a", threadId: "t1", text: "caller-text-canary" };
  const saved = { id: "m1", text: "How does the deploy work?" };

  it("only sends the exact selected prompts and never opens a side conversation", async () => {
    const first = 'Compare "before" and "after".\nRecord the result.';
    const second = "Verify the backup.";
    const messages = vi.fn(() => [
      row("selected-first", "user", first),
      row("m2", "bot", "unselected-bot-canary"),
      row("m3", "system", "system-canary"),
      row("unselected", "user", "unselected-user-canary"),
      row("selected-second", "user", second),
    ]);
    const { deps, prompts } = fixture({ ownerName: () => "bot-name-canary", messages });
    const get = vi.spyOn(deps.conversations, "get");
    const add = vi.spyOn(deps.conversations, "add");
    const drop = vi.spyOn(deps.conversations, "drop");
    const parsed = sideQuestionRequest.parse({
      ...request,
      skillReview: [{ id: "selected-first", text: first }, { id: "selected-second", text: second }],
    });

    await expect(answerSideQuestion(deps, parsed)).resolves.toEqual({
      status: 200, body: { text: "It pulls the image and restarts the service." },
    });
    expect(messages).toHaveBeenCalledExactlyOnceWith("t1");
    expect(prompts).toHaveLength(1);
    expect(prompts[0]).toContain("Do not use tools or take actions.");
    expect(prompts[0]?.split("\n\n").at(-1)).toBe(JSON.stringify([first, second]));
    for (const excluded of [request.text, "bot-name-canary", "unselected-bot-canary", "unselected-user-canary", "system-canary", "selected-first", "selected-second"]) {
      expect(prompts[0]).not.toContain(excluded);
    }
    expect(get).not.toHaveBeenCalled();
    expect(add).not.toHaveBeenCalled();
    expect(drop).not.toHaveBeenCalled();
  });

  it("rejects a wrong owner before reading any transcript", async () => {
    const { deps, prompts } = fixture();
    const messages = vi.spyOn(deps, "messages");
    for (const owner of [{ botId: "bot-b" }, { threadId: "other-thread" }]) {
      const result = await answerSideQuestion(deps, sideQuestionRequest.parse({ ...request, ...owner, skillReview: [saved] }));
      expect(result.status).toBe(404);
    }
    expect(messages).not.toHaveBeenCalled();
    expect(prompts).toEqual([]);
  });

  it("checks the normal refusal and writer on the exact owner and thread", async () => {
    const refusal = vi.fn(() => "this bot is off");
    const writer = vi.fn(() => null);
    const { deps, prompts } = fixture({ refusal, writer });
    const parsed = sideQuestionRequest.parse({ ...request, skillReview: [saved] });
    await expect(answerSideQuestion(deps, parsed)).resolves.toEqual({ status: 409, body: { error: "this bot is off" } });
    expect(refusal).toHaveBeenCalledExactlyOnceWith(request.botId, request.threadId);
    expect(writer).not.toHaveBeenCalled();
    deps.refusal = () => null;
    await expect(answerSideQuestion(deps, parsed)).resolves.toMatchObject({ status: 409 });
    expect(writer).toHaveBeenCalledExactlyOnceWith(request.botId, request.threadId);
    expect(prompts).toEqual([]);
  });

  it("refuses stale, substituted, bot, and older prompts before a writer is selected", async () => {
    const writer = vi.fn(() => null);
    const active = row("latest", "user", "Check the manifest.");
    const history = [
      row("old", "user", "This prompt is outside the active window."),
      ...Array.from({ length: 8 }, (_, index) => row(`bot-${index}`, "bot", "A bot response.")),
      active,
      row("system-ignored", "system", "A delivered instruction"),
      row("empty-ignored", "user", " "),
      row("tool-ignored", "bot", "Tool detail."),
    ];
    const { deps } = fixture({ writer, messages: () => history });
    for (const selected of [
      { id: "old", text: "This prompt is outside the active window." },
      { id: "off-branch", text: active.text },
      { id: active.id, text: "Check" },
      { id: active.id, text: "Check the credential." },
      { id: "bot-0", text: "A bot response." },
      { id: "system-ignored", text: "A delivered instruction" },
    ]) {
      await expect(answerSideQuestion(deps, sideQuestionRequest.parse({ ...request, skillReview: [selected] })))
        .resolves.toMatchObject({ status: 409 });
    }
    expect(writer).not.toHaveBeenCalled();
  });

  it.each([
    'Inspect <attached-file path="/private/example.txt" />',
    'Look at </ ATTACHED-IMAGE path="/private/example.png">',
    "<file-comments>private excerpt</file-comments>",
    "Authorization: Bearer synthetic-test-value-1234567",
  ])("rejects a selected message with an attachment or recognized secret", async (text) => {
    const { deps, prompts } = fixture({ messages: () => [row("selected", "user", text)] });
    const parsed = sideQuestionRequest.parse({ ...request, skillReview: [{ id: "selected", text }] });
    await expect(answerSideQuestion(deps, parsed)).resolves.toMatchObject({ status: 409 });
    expect(prompts).toEqual([]);
  });

  it("refuses non-text, queued, tool, duplicate, and structured file-comment rows", async () => {
    const selected = row("selected", "user", "Check the file.");
    const unreadable: ReturnType<SideQuestionDeps["messages"]>[] = [
      [{ ...selected, kind: "activity" }],
      [{ ...selected, text: ` ${selected.text} ` }],
      [{ ...selected, queued: true }],
      [{ ...selected, queueId: selected.id }],
      [{ ...selected, tool: { name: "Synthetic Tool" } }],
      [selected, selected],
      [{ ...selected, fileComments: [{
        kind: "file", name: "example.txt", path: "/private/example.txt",
        anchor: { kind: "lines", start: 1, end: 1 }, quote: "private excerpt", note: "Check this",
      }] }],
    ];
    const parsed = sideQuestionRequest.parse({ ...request, skillReview: [selected].map(({ id, text }) => ({ id, text })) });
    for (const rows of unreadable) {
      const { deps, prompts } = fixture({ messages: () => rows });
      await expect(answerSideQuestion(deps, parsed)).resolves.toMatchObject({ status: 409 });
      expect(prompts).toEqual([]);
    }
  });

  it("rejects invalid selection shapes and a side conversation ID", () => {
    for (const skillReview of [
      [], [saved, saved], [saved, ...["b", "c", "d"].map((id) => ({ id, text: "Prompt" }))],
      [{ ...saved, ignored: true }], [{ ...saved, text: " Make a plan" }],
      [{ ...saved, text: "🧭".repeat(101) }], [{ ...saved, text: "" }],
    ]) {
      expect(sideQuestionRequest.safeParse({ ...request, skillReview }).success).toBe(false);
    }
    expect(sideQuestionRequest.safeParse({ ...request, text: "", skillReview: [saved] }).success).toBe(false);
    expect(sideQuestionRequest.safeParse({ ...request, sideId: "side-1", skillReview: [saved] }).success).toBe(false);
    expect(sideQuestionRequest.safeParse({ ...request, skillReview: [{ ...saved, text: "🧭".repeat(100) }] }).success).toBe(true);
    expect(sideQuestionRequest.safeParse({ ...request, sideId: "side-1" }).success).toBe(true);
  });

  it("redacts recognized credentials in a generated draft", async () => {
    const { deps } = fixture({
      writer: () => ({ generateText: async () => "Check access\nAuthorization: Bearer synthetic-test-value-1234567" }),
    });
    const parsed = sideQuestionRequest.parse({ ...request, skillReview: [saved] });
    const result = await answerSideQuestion(deps, parsed);
    expect(result.status).toBe(200);
    expect(result.body).toMatchObject({ text: expect.stringContaining("«redacted ") });
    expect(JSON.stringify(result.body)).not.toContain("synthetic-test-value");
  });
});
