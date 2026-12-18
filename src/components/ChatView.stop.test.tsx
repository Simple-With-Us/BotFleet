// @vitest-environment happy-dom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { expect, it, vi } from "vitest";

import { getStore, setDraft } from "@/lib/drafts";
import { StoreProvider, useStore, type Bot, type Message } from "@/state/store";
import { ChatView } from "./ChatView";

const bot: Bot = {
  id: "worker", threadId: "active", name: "Scout", title: "", description: "",
  notifications: true, color: "blue", unread: false, busy: true,
  modelSelection: { instanceId: "fixture", model: "fixture" }, messages: [],
  tasks: [
    { threadId: "active", title: "Active Work", createdAt: 1 },
    { threadId: "retained", title: "Earlier Work", createdAt: 2 },
  ],
};

const approval: Message = {
  id: "approval", at: 1, role: "bot", kind: "options",
  card: { title: "Read a file?", subtitle: "Read notes", options: ["Allow", "Deny"], requestId: "request", tool: "Read" },
};

interface Fixture {
  container: HTMLElement;
  store: () => ReturnType<typeof useStore>;
  stop: ReturnType<typeof vi.fn<(url: string, init?: RequestInit) => Promise<Response>>>;
  send: ReturnType<typeof vi.fn<(url: string, init?: RequestInit) => Promise<Response>>>;
}

async function withChat(
  options: {
    viewed?: string; inflight?: string; retainedMessages?: Message[];
    refuse?: boolean; draft?: string; busySendDefault?: "queue" | "steer";
  },
  check: (fixture: Fixture) => Promise<void>,
) {
  const stop = vi.fn<(url: string, init?: RequestInit) => Promise<Response>>(async () => options.refuse
    ? Response.json({ error: "the bot switched tasks before it could be interrupted" }, { status: 409 })
    : Response.json({ ok: true, stopped: true }));
  const send = vi.fn<(url: string, init?: RequestInit) => Promise<Response>>(async () =>
    Response.json({ ok: true }, { status: 202 }));
  vi.stubGlobal("fetch", vi.fn(async (url: string, init?: RequestInit) => {
    if (url.endsWith("/interrupt") && init?.method === "POST") return stop(url, init);
    if (url === "/api/bots/worker/messages" && init?.method === "POST") return send(url, init);
    if (url.startsWith("/api/threads/retained/messages?")) return Response.json({ messages: options.retainedMessages ?? [] });
    if (url.startsWith("/api/bots?")) return Response.json({ bots: [], groups: [] });
    return Response.json({});
  }));
  vi.stubGlobal("EventSource", class { close() {} });
  Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
  setDraft(getStore(), "bot:worker", options.draft ?? "");
  const container = document.body.appendChild(document.createElement("div"));
  const root = createRoot(container);
  let currentStore!: ReturnType<typeof useStore>;
  function Probe() {
    currentStore = useStore();
    const currentBot = currentStore.state.bots.find((candidate) => candidate.id === currentStore.state.selectedId);
    if (!currentBot) return null;
    return <ChatView bot={currentBot} explicitThreadId={currentStore.state.viewedThreadId ?? undefined} />;
  }
  try {
    await act(async () => root.render(<StoreProvider><Probe /></StoreProvider>));
    await act(async () => {
      if (options.busySendDefault) {
        currentStore.dispatch({
          type: "configStatus",
          config: {
            composio: { configured: false }, box: { configured: false },
            vps: { configured: false, sshAlias: "" }, rooms: { turnTimeoutMinutes: 60 },
            localVm: { mode: "shared", maxInstances: 1 },
            busySendDefault: options.busySendDefault,
          },
        });
      }
      currentStore.dispatch({ type: "botPatched", bot: { ...bot, inflightThreadId: options.inflight } });
      currentStore.dispatch({ type: "select", id: bot.id, viewedThreadId: options.viewed });
    });
    await check({ container, store: () => currentStore, stop, send });
  } finally {
    act(() => root.unmount());
    container.remove();
    setDraft(getStore(), "bot:worker", "");
    vi.unstubAllGlobals();
    Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  }
}

function stopButtons(container: HTMLElement) {
  return [...container.querySelectorAll<HTMLButtonElement>('button[aria-label="Stop This Turn"]')];
}

function expectScopedStops(stop: Fixture["stop"], threadId: string, count: number) {
  expect(stop).toHaveBeenCalledTimes(count);
  for (const [url, init] of stop.mock.calls) {
    expect(url).toBe("/api/bots/worker/interrupt");
    expect(init).toMatchObject({ method: "POST", body: JSON.stringify({ threadId }) });
  }
}

it("uses the displayed active thread for both Stop controls, Steer, and Cmd/Ctrl+Enter", async () => {
  await withChat({}, async ({ container, store, stop }) => {
    const buttons = stopButtons(container);
    expect(buttons).toHaveLength(2);
    for (const button of buttons) await act(async () => button.click());
    expectScopedStops(stop, "active", 2);
    stop.mockClear();
    await act(async () => store().dispatch({ type: "pendingQueued", threadId: "active", queueId: "next", text: "Next prompt" }));
    const steer = container.querySelector<HTMLButtonElement>('button[aria-label="Steer Now"]');
    const input = container.querySelector("textarea");
    expect(steer).not.toBeNull();
    expect(input).not.toBeNull();
    await act(async () => steer?.click());
    for (const modifiers of [{ metaKey: true }, { ctrlKey: true }]) {
      await act(async () => {
        input?.focus();
        input?.dispatchEvent(new KeyboardEvent("keydown", {
          key: "Enter", bubbles: true, cancelable: true, ...modifiers,
        }));
      });
    }
    expect(stop).toHaveBeenCalledTimes(3);
    for (const [url, init] of stop.mock.calls) {
      expect(url).toBe("/api/bots/worker/interrupt");
      expect(init).toMatchObject({
        method: "POST", body: JSON.stringify({ threadId: { id: "active", expectedQueueIds: ["next"] } }),
      });
    }
  });
});

it.each(["Alt+Enter", "Alt+Click", "Steer Now"])("scopes %s with a draft to the same conversation", async (gesture) => {
  await withChat({ draft: "Send now", busySendDefault: "queue" }, async ({ container, store, stop }) => {
    const input = container.querySelector("textarea");
    expect(input?.value).toBe("Send now");
    expect(store().state.config?.busySendDefault).toBe("queue");
    expect(stopButtons(container)).toHaveLength(2);
    if (gesture === "Alt+Enter") {
      await act(async () => {
        input?.focus();
        input?.dispatchEvent(new KeyboardEvent("keydown", {
          key: "Enter", bubbles: true, cancelable: true, altKey: true,
        }));
      });
    } else {
      const label = gesture === "Alt+Click"
        ? "Queue Message (Alt+Click to Steer Now)" : "Steer Now (send and interrupt current turn)";
      const button = container.querySelector(`button[aria-label="${label}"]`);
      expect(button).not.toBeNull();
      await act(async () => button?.dispatchEvent(new MouseEvent("click", {
        bubbles: true, cancelable: true, altKey: gesture === "Alt+Click",
      })));
    }
    expectScopedStops(stop, "active", 1);
  });
});

it("keeps a retained approval visible without offering Cancel Turn for another task", async () => {
  await withChat({ viewed: "retained", inflight: "active", retainedMessages: [approval] }, async ({ container, store, stop }) => {
    await act(async () => store().dispatch({ type: "pendingQueued", threadId: "retained", queueId: "next", text: "Next prompt" }));
    expect(container.textContent).toContain("Read notes");
    expect(container.textContent).not.toContain("Cancel turn");
    expect(stopButtons(container)).toHaveLength(0);
    expect(container.querySelector('[aria-label="Steer Now"]')).toBeNull();
    const input = container.querySelector("textarea");
    expect(input?.disabled).toBe(true);
    await act(async () => input?.dispatchEvent(new KeyboardEvent("keydown", {
      key: "Enter", bubbles: true, cancelable: true, metaKey: true,
    })));
    await act(async () => store().dispatch({ type: "interruptTurn", botId: bot.id, threadId: "retained" }));
    expect(stop).not.toHaveBeenCalled();
  });
});

it("allows a retained turn to be stopped when the same bot is actually running it", async () => {
  await withChat({ viewed: "retained", inflight: "retained", retainedMessages: [approval] }, async ({ container, stop }) => {
    const cancel = [...container.querySelectorAll("button")].find((button) => button.textContent === "Cancel turn");
    expect(cancel).toBeDefined();
    expect(stopButtons(container)).toHaveLength(1);
    await act(async () => cancel?.click());
    for (const button of stopButtons(container)) await act(async () => button.click());
    expectScopedStops(stop, "retained", 2);
  });
});

it("rejects a stale captured turn after switching the displayed conversation", async () => {
  await withChat({}, async ({ store, stop }) => {
    await act(async () => store().dispatch({ type: "select", id: bot.id, viewedThreadId: "retained" }));
    await act(async () => store().dispatch({ type: "interruptTurn", botId: bot.id, threadId: "active" }));
    expect(stop).not.toHaveBeenCalled();
    expect(store().state.error).toBe("This conversation no longer has the turn you tried to stop.");
  });
});

it("refuses a stale queued Steer snapshot before it can stop a replacement turn", async () => {
  await withChat({}, async ({ store, stop }) => {
    await act(async () => store().dispatch({ type: "pendingQueued", threadId: "active", queueId: "new", text: "Replacement" }));
    await act(async () => store().dispatch({
      type: "interruptTurn", botId: bot.id, threadId: "active", expectedQueueIds: ["old"],
    }));
    expect(stop).not.toHaveBeenCalled();
    expect(store().state.error).toBe("The queued messages changed before they could steer this turn.");
  });
});

it("offers Queue in the bot chat while the bot is speaking in a Room", async () => {
  await withChat({ draft: "Wait for the Room", busySendDefault: "steer" }, async ({ container, store, stop, send }) => {
    await act(async () => store().dispatch({
      type: "groupPatched",
      group: {
        id: "room", threadId: "room-thread", name: "Fixture Room", memberIds: [bot.id],
        busyBotId: bot.id, defaultResponder: { kind: "mentions" }, bulletin: "", unread: false, createdAt: 1, messages: [],
      },
    }));
    expect(stopButtons(container)).toHaveLength(0);
    expect(container.querySelector('[aria-label="Steer Now (send and interrupt current turn)"]')).toBeNull();
    const queue = container.querySelector<HTMLButtonElement>('[aria-label="Queue Message"]');
    expect(queue).not.toBeNull();
    await act(async () => queue?.click());
    expect(stop).not.toHaveBeenCalled();
    expect(send).toHaveBeenCalledExactlyOnceWith("/api/bots/worker/messages", expect.objectContaining({
      method: "POST", body: expect.stringContaining('"busyDelivery":"queue"'),
    }));
  });
});

it("leaves a refused scoped Stop in scope and shows the server error", async () => {
  await withChat({ refuse: true }, async ({ container, store, stop }) => {
    const [header] = stopButtons(container);
    await act(async () => header?.click());
    expectScopedStops(stop, "active", 1);
    expect(store().state.error).toBe("the bot switched tasks before it could be interrupted");
  });
});
