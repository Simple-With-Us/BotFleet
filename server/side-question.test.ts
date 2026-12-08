// side-question.ts: the side question's own rules —  the answer is read from
// the conversation beside it, the answer never enters that conversation, a
// follow-up reads the earlier turns, and a full or busy side question is
// refused before it pays for an answer.
import { describe, expect, it } from "vitest";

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
