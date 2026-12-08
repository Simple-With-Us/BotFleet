import { z } from "zod";

import {
  clippedAnswer, SIDE_ID_PATTERN, sideContext, sideQuestionPrompt, SIDE_QUESTION_MAX_CHARS,
  type SideContextRow, type SideQuestionAnswer,
} from "../shared/side-question.ts";
import { sideConversationFull, type SideConversations } from "./side-conversations.ts";
import type { ModelSelection } from "./contracts.ts";

export const SIDE_QUESTION_PATH = "/api/side-question";
export const SIDE_QUESTION_TIMEOUT_MS = 120_000;

/** The body a side question asks with. */
export const sideQuestionRequest = z.object({
  botId: z.string().min(1).max(200),
  threadId: z.string().min(1).max(200),
  text: z.string().trim().min(1).max(SIDE_QUESTION_MAX_CHARS),
  sideId: z.string().regex(SIDE_ID_PATTERN).optional(),
}).strict();

/** The body a drop carries:  the side id travels in the path, the owner in the body. */
export const sideQuestionDrop = z.object({
  botId: z.string().min(1).max(200),
  threadId: z.string().min(1).max(200),
}).strict();

export type SideQuestionRequest = z.infer<typeof sideQuestionRequest>;
export type SideQuestionOwner = z.infer<typeof sideQuestionDrop>;

export interface SideQuestionDeps {
  /** The bot's name, when this thread is one of its own conversations. */
  ownerName(botId: string, threadId: string): string | null;
  /** The conversation's messages on its active branch, up to the anchor the
   *  side conversation started at.  Only the rows a side question reads are
   *  returned:  the text rows at or before the anchor. */
  messages(threadId: string, anchorId?: string): readonly SideContextRow[];
  /** A tool-free one-off call on this conversation's own engine, or null when it has none.
   *  The fork's engines take a prompt and nothing else, so the answer's own
   *  ceiling is the character clip, not a token count. */
  writer(botId: string, threadId: string): { generateText(prompt: string): Promise<string> } | null;
  /** Why this bot may not answer now, the same as for a chat turn: held or off. */
  refusal(botId: string, threadId: string): string | null;
  conversations: SideConversations;
  /** How long one answer may take before the caller gives up on it. */
  timeoutMs?: number;
}

export interface SideQuestionResult {
  status: number;
  body: { error: string } | SideQuestionAnswer | Record<string, never>;
}

/** The side conversations this server is answering for, one at a time each:  a
 *  follow-up is answered from the turns before it, so two questions never race. */
const answering = new Set<string>();

/** One question, one answer.  The answer never reaches the chat it was asked beside. */
export async function answerSideQuestion(deps: SideQuestionDeps, request: SideQuestionRequest): Promise<SideQuestionResult> {
  const { botId, threadId, text, sideId } = request;
  const botName = deps.ownerName(botId, threadId);
  if (!botName) return { status: 404, body: { error: "No such conversation." } };
  const owner = { botId, threadId };
  const side = sideId === undefined ? null : deps.conversations.get(sideId, owner);
  if (sideId !== undefined && !side) return { status: 404, body: { error: "That side question has ended." } };
  // Checked before the call, so a full conversation never pays for an answer it cannot keep.
  if (side && sideConversationFull(side)) return { status: 409, body: { error: "That side question has too many answers." } };
  if (side && answering.has(side.id)) return { status: 409, body: { error: "That side question is still being answered." } };
  const context = sideContext(deps.messages(threadId, side?.anchorId), side?.anchorId);
  if (!context) return { status: side ? 404 : 409, body: { error: side ? "That side question has ended." : "That conversation has no words to read yet." } };
  const refused = deps.refusal(botId, threadId);
  if (refused) return { status: 409, body: { error: refused } };
  const writer = deps.writer(botId, threadId);
  if (!writer) return { status: 409, body: { error: "That bot has no engine that can answer a side question." } };
  if (side) answering.add(side.id);
  let answer: string;
  try {
    const prompt = sideQuestionPrompt({ botName, context: context.rows, earlier: side?.turns ?? [], question: text });
    answer = clippedAnswer(await withTimeout(writer.generateText(prompt), deps.timeoutMs ?? SIDE_QUESTION_TIMEOUT_MS));
  } catch (error) {
    const timedOut = error instanceof Error && error.message === SIDE_QUESTION_TIMEOUT;
    return { status: 502, body: { error: timedOut ? "That side question took too long to answer." : "That side question could not be answered." } };
  } finally {
    if (side) answering.delete(side.id);
  }
  if (!answer) return { status: 502, body: { error: "That side question could not be answered." } };
  const saved = deps.conversations.add(side?.id, owner, context.anchorId, text, answer);
  if (saved === "gone") return { status: 404, body: { error: "That side question has ended." } };
  if (saved === "full") return { status: 409, body: { error: "That side question has too many answers." } };
  return { status: 200, body: { sideId: saved.id, text: answer } };
}

/** Ends a side conversation.  Its answers go with it.  The side id travels in
 *  the path and the owner in the body, so a drop cannot end another
 *  conversation's side question. */
export function dropSideQuestion(deps: SideQuestionDeps, sideId: string, owner: SideQuestionOwner): SideQuestionResult {
  if (!SIDE_ID_PATTERN.test(sideId)) return { status: 404, body: { error: "No such side question." } };
  deps.conversations.drop(sideId, owner);
  return { status: 200, body: {} };
}

const SIDE_QUESTION_TIMEOUT = "the side question timed out";

/** The engine a side question answers on:  the task's own model when the
 *  task has one, and the bot's otherwise.  A task that runs on its own model
 *  answers its side questions there too. */
export function sideQuestionSelection(
  bot: { modelSelection?: ModelSelection },
  task: { modelSelection?: ModelSelection } | undefined,
): ModelSelection | undefined {
  return task?.modelSelection ?? bot.modelSelection;
}

/** The engines of this fork take no options, so the answer's own ceiling is a timeout. */
async function withTimeout<T>(work: Promise<T>, timeoutMs: number): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  try {
    return await Promise.race([
      work,
      new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => reject(new Error(SIDE_QUESTION_TIMEOUT)), timeoutMs);
      }),
    ]);
  } finally {
    if (timer) clearTimeout(timer);
  }
}
