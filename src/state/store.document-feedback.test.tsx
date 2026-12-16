// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { FileComment } from "../../shared/file-comment";
import { StoreProvider, useStore, type Bot, type Group, type Message } from "./store";

const name = "123e4567-e89b-42d3-a456-426614174000.txt";
const path = `/api/attachments/${name}`;
const prompt: Message = { id: "attachment", at: 1, role: "user", kind: "text", text: `<attached-file path="${path}" />` };
const comment: FileComment = { kind: "file", name, path, anchor: { kind: "passage", offset: 2, length: 3 }, quote: "😀a", note: "Check this" };
const bot: Bot = {
  id: "bot", threadId: "active", name: "Fixture", title: "", description: "",
  busy: true, modelSelection: { instanceId: "fixture", model: "fixture" },
  notifications: false, color: "green", unread: false, supportsFileComments: true,
  tasks: [{ threadId: "active", title: "Active", createdAt: 1 }, { threadId: "side", title: "Side", createdAt: 2 }],
  messages: [prompt],
};

describe("sending document feedback through the renderer store", () => {
  let container: HTMLDivElement;
  let root: Root;
  let store: ReturnType<typeof useStore>;
  const posts = vi.fn<(url: string, init?: RequestInit) => Promise<Response>>();

  beforeEach(async () => {
    posts.mockReset();
    posts.mockImplementation(async () => Response.json({ ok: true }, { status: 202 }));
    vi.stubGlobal("fetch", vi.fn(async (url: string, init?: RequestInit) => {
      if (init?.method === "POST") return posts(url, init);
      return Response.json({});
    }));
    vi.stubGlobal("EventSource", class { close() {} });
    Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
    container = document.body.appendChild(document.createElement("div"));
    root = createRoot(container);
    function Probe() {
      store = useStore();
      return null;
    }
    await act(async () => root.render(<StoreProvider><Probe /></StoreProvider>));
  });

  afterEach(() => {
    act(() => root.unmount());
    container.remove();
    vi.unstubAllGlobals();
    Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  });

  const seed = (record = bot) => act(() => {
    store.dispatch({ type: "hydrate", bots: [record], groups: [], computerControl: {} });
    store.dispatch({ type: "hydrationReady" });
  });

  const submit = (threadId: string) => {
    const feedback = store.documentFeedback;
    if (!feedback) throw new Error("Document feedback transport missing");
    return feedback.submit({ target: { kind: "bot", id: bot.id, threadId }, comment, requestId: "test-once", signal: new AbortController().signal });
  };

  it("includes the original thread id and queue mode on the active route", async () => {
    seed();
    await expect(submit("active")).resolves.toBeUndefined();
    expect(posts).toHaveBeenCalledExactlyOnceWith("/api/bots/bot/messages", expect.objectContaining({
      body: JSON.stringify({ text: `File comment on ${name}`, fileComments: [comment], idempotencyKey: "test-once", threadId: "active", busyDelivery: "queue" }),
    }));
  });

  it("checks the pinned side transcript and posts without activating it", async () => {
    seed({ ...bot, busy: false });
    act(() => store.dispatch({ type: "threadTranscriptLoaded", threadId: "side", messages: [prompt], hasMore: false }));
    act(() => store.dispatch({ type: "viewThread", botId: "bot", threadId: "side" }));
    await expect(submit("side")).resolves.toBeUndefined();
    expect(posts).toHaveBeenCalledExactlyOnceWith("/api/bots/bot/threads/side/messages", expect.objectContaining({
      body: JSON.stringify({ text: `File comment on ${name}`, fileComments: [comment], idempotencyKey: "test-once" }),
    }));
    expect(store.state.bots[0]?.threadId).toBe("active");
  });

  it("blocks unsupported hosts, stale attachments, archives, and an outdated thread selection before transport", async () => {
    seed({ ...bot, supportsFileComments: undefined });
    await expect(submit("active")).rejects.toThrow("does not support");
    seed({ ...bot, messages: [] });
    await expect(submit("active")).rejects.toThrow("no longer attached");
    seed({ ...bot, tasks: [{ threadId: "active", title: "Archived", createdAt: 1, archivedAt: 2 }] });
    await expect(submit("active")).rejects.toThrow("unavailable for feedback");
    seed();
    await expect(submit("side")).rejects.toThrow("conversation this document came from");
    expect(posts).not.toHaveBeenCalled();
  });

  it("rejects an incorrect queue receipt from the harness", async () => {
    seed();
    posts.mockResolvedValueOnce(Response.json({ ok: true, queued: true, queueId: "late", threadId: "foreign" }, { status: 202 }));
    await expect(submit("active")).rejects.toThrow("did not confirm");
    expect(store.state.pendingQueued.foreign).toBeUndefined();
  });

  it("submits feedback to the exact active room thread", async () => {
    const room: Group = {
      id: "room", threadId: "room-thread", name: "Fixture Room", defaultResponder: { kind: "everyone" },
      memberIds: [bot.id], bulletin: "", unread: false, createdAt: 1, messages: [prompt], supportsFileComments: true,
    };
    act(() => {
      store.dispatch({ type: "hydrate", bots: [bot], groups: [room], computerControl: {} });
      store.dispatch({ type: "hydrationReady" });
      store.dispatch({ type: "select", id: room.id });
    });
    const feedback = store.documentFeedback;
    if (!feedback) throw new Error("Document feedback transport missing");
    const target = { kind: "room", id: room.id, threadId: room.threadId } as const;
    await expect(feedback.submit({ target, comment, requestId: "room-once", signal: new AbortController().signal })).resolves.toBeUndefined();
    expect(posts).toHaveBeenCalledExactlyOnceWith("/api/groups/room/messages", expect.objectContaining({
      body: JSON.stringify({ text: `File comment on ${name}`, fileComments: [comment], idempotencyKey: "room-once", threadId: "room-thread" }),
    }));
  });
});
