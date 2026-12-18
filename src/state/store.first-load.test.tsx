// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { Response as TransportResponse } from "undici";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { api, FIRST_LOAD_TIMEOUT_MS, INITIAL_PAGE, StoreProvider, useStore, type Bot, type Message } from "./store";

const botsRoute = `/api/bots?messages=${INITIAL_PAGE}`;
const retainedRoute = `/api/threads/retained/messages?limit=${INITIAL_PAGE}`;
const bot: Bot = {
  id: "fixture", threadId: "active", name: "Fixture", title: "", description: "",
  notifications: false, color: "green", unread: false, messages: [],
  modelSelection: { instanceId: "fixture", model: "fixture" },
  tasks: [{ threadId: "active", title: "Active", createdAt: 1 }, { threadId: "retained", title: "Retained", createdAt: 2 }],
};

const message = (id: string): Message => ({ id, at: 1, role: "bot", kind: "text", text: id });
const snapshot = (name = bot.name) => Response.json({ bots: [{ ...bot, name }], groups: [], computerControl: {} });
type FetchResult = Pick<Response, "bodyUsed" | "json" | "ok" | "status" | "statusText"> & {
  body: Pick<ReadableStream, "locked"> | null;
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((fulfil) => { resolve = fulfil; });
  return { promise, resolve };
}

function brokenResponse(error: TypeError): FetchResult {
  const partial = new TextEncoder().encode('{"messages":[');
  // Use native Fetch body errors rather than Happy DOM's EncodingError wrapper.
  return new TransportResponse(new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(partial);
    },
    pull(controller) {
      controller.error(error);
    },
  }));
}

class TestEventSource {
  onmessage: ((event: MessageEvent) => void) | null = null;
  close = vi.fn();

  send(frame: { kind: "hello"; resumed: boolean }) {
    this.onmessage?.(new MessageEvent("message", { data: JSON.stringify(frame) }));
  }
}

describe("renderer first-load deadlines", () => {
  let container: HTMLDivElement;
  let root: Root | undefined;
  let stream: TestEventSource;
  let store: ReturnType<typeof useStore>;
  const routes = new Map<string, () => Promise<FetchResult>>();
  const requests = vi.fn<(path: string, init?: RequestInit) => Promise<FetchResult>>();

  beforeEach(async () => {
    vi.useFakeTimers();
    routes.clear();
    requests.mockReset();
    requests.mockImplementation(async (path) => routes.get(path)?.() ?? (path === botsRoute ? snapshot() : Response.json({})));
    vi.stubGlobal("fetch", requests);
    stream = new TestEventSource();
    vi.stubGlobal("EventSource", function EventSource() { return stream; });
    Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
    container = document.body.appendChild(document.createElement("div"));
    const mounted = createRoot(container);
    root = mounted;
    function Probe() {
      store = useStore();
      return null;
    }
    await act(async () => mounted.render(<StoreProvider><Probe /></StoreProvider>));
  });

  afterEach(() => {
    act(() => root?.unmount());
    container.remove();
    vi.useRealTimers();
    vi.unstubAllGlobals();
    Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  });

  const hello = () => act(async () => stream.send({ kind: "hello", resumed: false }));
  const advance = (ms: number) => act(async () => vi.advanceTimersByTimeAsync(ms));
  const openRetained = () => act(async () => store.dispatch({ type: "viewThread", botId: bot.id, threadId: "retained" }));
  const calls = (path: string) => requests.mock.calls.filter(([url]) => url === path);

  it("retries rejected hydration fetches within the same first-load budget", async () => {
    const response = vi.fn<() => Promise<Response>>()
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValueOnce(snapshot("Recovered"));
    routes.set(botsRoute, response);
    await hello();
    expect(store.state.hydration.status).toBe("loading");
    await advance(199);
    expect(response).toHaveBeenCalledOnce();
    await advance(1);
    expect(calls(botsRoute)).toHaveLength(2);
    expect(calls(botsRoute)[0]?.[1]?.signal).toBe(calls(botsRoute)[1]?.[1]?.signal);
    expect(store.state.hydration.status).toBe("ready");
    expect(store.state.bots[0]?.name).toBe("Recovered");
  });

  it("retries an interrupted retained transcript body before attempting to apply it", async () => {
    await hello();
    const response = vi.fn<() => Promise<FetchResult>>()
      .mockResolvedValueOnce(brokenResponse(new TypeError("Connection closed while reading body")))
      .mockResolvedValueOnce(Response.json({ messages: [message("recovered")] }));
    routes.set(retainedRoute, response);
    await openRetained();
    expect(response).toHaveBeenCalledOnce();
    expect(store.state.loadingThread.retained).toBe(true);
    expect(store.state.threadTranscripts.retained).toBeUndefined();
    await advance(200);
    expect(response).toHaveBeenCalledTimes(2);
    expect(store.state.threadTranscriptErrors.retained).toBeUndefined();
    expect(store.state.threadTranscripts.retained).toEqual([message("recovered")]);
  });

  it("drops the old transient retry when a gap supersedes its hydration", async () => {
    const older = vi.fn<() => Promise<Response>>().mockRejectedValue(new TypeError("Failed to fetch"));
    routes.set(botsRoute, older);
    await hello();
    expect(older).toHaveBeenCalledOnce();
    await advance(100);

    routes.set(botsRoute, async () => snapshot("Current"));
    await hello();
    expect(calls(botsRoute)[0]?.[1]?.signal?.aborted).toBe(true);
    await advance(200);
    expect(calls(botsRoute)).toHaveLength(2);
    expect(store.state.hydration.status).toBe("ready");
    expect(store.state.bots[0]?.name).toBe("Current");
  });

  it("preserves the malformed JSON fallback without a transport retry", async () => {
    routes.set(retainedRoute, async () => new Response('{"messages":['));
    const result = expect(api(retainedRoute)).resolves.toEqual({});
    await advance(200);
    await result;
    expect(calls(retainedRoute)).toHaveLength(1);
  });

  it("does not retry a rejected fetch caused by invalid request options", async () => {
    const error = new TypeError("GET cannot carry a body");
    routes.set(retainedRoute, vi.fn<() => Promise<Response>>().mockRejectedValue(error));
    const result = expect(api(retainedRoute, { body: "invalid" })).rejects.toBe(error);
    await advance(200);
    await result;
    expect(calls(retainedRoute)).toHaveLength(1);
  });

  it("only retries a transient GET once and surfaces the last transport error", async () => {
    const last = new TypeError("Second failure");
    const response = vi.fn<() => Promise<Response>>()
      .mockRejectedValueOnce(new TypeError("First failure"))
      .mockRejectedValueOnce(last);
    routes.set(retainedRoute, response);
    const result = expect(api(retainedRoute)).rejects.toBe(last);
    await advance(400);
    await result;
    expect(response).toHaveBeenCalledTimes(2);
  });

  it.each(["headers", "body"] as const)("does not retry a write with interrupted %s", async (phase) => {
    const error = new TypeError("Connection lost");
    const routesWrite = vi.fn<() => Promise<FetchResult>>();
    if (phase === "headers") routesWrite.mockRejectedValueOnce(error);
    else routesWrite.mockResolvedValueOnce(brokenResponse(error));
    routes.set(retainedRoute, routesWrite);
    const result = expect(api(retainedRoute, { method: "POST", body: "{}" })).rejects.toBe(error);
    await advance(200);
    await result;
    expect(calls(retainedRoute)).toHaveLength(1);
    expect(calls(retainedRoute)[0]?.[1]?.method).toBe("POST");
  });

  it("times out stalled hydration headers, then retries without applying the late snapshot", async () => {
    const old = deferred<Response>();
    routes.set(botsRoute, () => old.promise);
    await hello();
    const signal = calls(botsRoute)[0]?.[1]?.signal;
    expect(store.state.hydration.status).toBe("loading");

    await advance(FIRST_LOAD_TIMEOUT_MS - 1);
    expect(signal?.aborted).toBe(false);
    await advance(1);
    expect(signal?.aborted).toBe(true);
    expect(store.state.hydration).toEqual({ status: "failed", error: "Refreshing saved data timed out.", retryAt: Date.now() + 1_000 });
    routes.set(botsRoute, async () => snapshot("Fresh"));
    await advance(999);
    expect(calls(botsRoute)).toHaveLength(1);
    await advance(1);
    expect(store.state.hydration.status).toBe("ready");
    expect(store.state.bots[0]?.name).toBe("Fresh");

    const staleResponse = snapshot("Old");
    const readStaleBody = vi.spyOn(staleResponse, "json");
    await act(async () => old.resolve(staleResponse));
    expect(readStaleBody).not.toHaveBeenCalled();
    expect(store.state.bots[0]?.name).toBe("Fresh");
  });

  it("bounds a hanging sibling body and preserves the successful transcript slice", async () => {
    const old = deferred<unknown>();
    const headers = Response.json({ instances: [] });
    const readBody = vi.spyOn(headers, "json").mockReturnValue(old.promise);
    routes.set("/api/instances", async () => headers);
    await advance(1_000); // Fallback when no stream hello arrives.
    expect(readBody).toHaveBeenCalledOnce();
    expect(store.state.bots[0]?.name).toBe(bot.name);
    expect(store.state.hydration.status).toBe("loading");

    await advance(FIRST_LOAD_TIMEOUT_MS);
    expect(calls("/api/instances")[0]?.[1]?.signal?.aborted).toBe(true);
    expect(store.state.hydration.status).toBe("failed");
    const retry = deferred<Response>();
    routes.set("/api/instances", () => retry.promise);
    await advance(1_000);
    await act(async () => stream.send({ kind: "hello", resumed: true }));
    expect(calls("/api/instances")).toHaveLength(2);
    expect(calls("/api/instances")[1]?.[1]?.signal?.aborted).toBe(false);
    await act(async () => retry.resolve(Response.json({ instances: [] })));
    expect(store.state.hydration.status).toBe("ready");
    await act(async () => old.resolve({ instances: [{ id: "old" }] }));
    expect(store.state.instances).toEqual([]);
  });

  it("unblocks a retained page with a stalled body, keeps 502 retry, and discards the old page", async () => {
    await hello();
    const old = deferred<unknown>();
    const headers = Response.json({});
    const readBody = vi.spyOn(headers, "json").mockReturnValue(old.promise);
    routes.set(retainedRoute, async () => headers);
    await openRetained();
    await openRetained();
    expect(calls(retainedRoute)).toHaveLength(1);
    expect(readBody).toHaveBeenCalledOnce();
    expect(store.state.loadingThread.retained).toBe(true);

    await advance(FIRST_LOAD_TIMEOUT_MS);
    expect(calls(retainedRoute)[0]?.[1]?.signal?.aborted).toBe(true);
    expect(store.state.loadingThread.retained).toBeUndefined();
    expect(store.state.threadTranscriptErrors.retained).toContain("timed out");
    expect(store.state.threadTranscripts.retained).toBeUndefined();

    const responses = [Response.json({}, { status: 502 }), Response.json({ messages: [message("fresh")] })];
    routes.set(retainedRoute, async () => responses.shift()!);
    await openRetained();
    await advance(200);
    expect(calls(retainedRoute)).toHaveLength(3);
    expect(calls(retainedRoute)[1]?.[1]?.signal).toBe(calls(retainedRoute)[2]?.[1]?.signal);
    expect(store.state.threadTranscriptErrors.retained).toBeUndefined();
    await act(async () => old.resolve({ messages: [message("old")] }));
    expect(store.state.threadTranscripts.retained).toEqual([message("fresh")]);
  });

  it("aborts a superseded snapshot and retained request across a stream gap", async () => {
    await hello();
    const retained = deferred<Response>();
    const snapshotBeforeGap = deferred<Response>();
    routes.set(retainedRoute, () => retained.promise);
    await openRetained();
    routes.set(botsRoute, () => snapshotBeforeGap.promise);
    await hello();
    expect(calls(retainedRoute)[0]?.[1]?.signal?.aborted).toBe(true);
    expect(store.state.loadingThread.retained).toBeUndefined();

    routes.set(botsRoute, async () => snapshot("After Gap"));
    await hello();
    expect(calls(botsRoute)[1]?.[1]?.signal?.aborted).toBe(true);
    expect(store.state.hydration.status).toBe("ready");
    await act(async () => {
      retained.resolve(Response.json({ messages: [message("old")] }));
      snapshotBeforeGap.resolve(snapshot("Before Gap"));
    });
    expect(store.state.bots[0]?.name).toBe("After Gap");
    expect(store.state.threadTranscripts.retained).toBeUndefined();
    expect(store.state.threadTranscriptErrors.retained).toBeUndefined();
  });

  it("drops a retained page whose original bot lost the thread while it was loading", async () => {
    await hello();
    const old = deferred<Response>();
    routes.set(retainedRoute, () => old.promise);
    await openRetained();
    await act(async () => store.dispatch({
      type: "taskSwitched", bot: { id: bot.id, threadId: "active", messages: [], tasks: [bot.tasks![0]!] },
    }));
    await act(async () => old.resolve(Response.json({ messages: [message("old")] })));
    expect(store.state.loadingThread.retained).toBeUndefined();
    expect(store.state.threadTranscripts.retained).toBeUndefined();
  });

  it("cancels both loads on disposal and does not retry or consume late headers", async () => {
    await hello();
    const pending = deferred<Response>();
    routes.set(botsRoute, () => pending.promise);
    routes.set(retainedRoute, async () => Response.json({}, { status: 502 }));
    await hello();
    await openRetained();
    expect(store.state.loadingThread.retained).toBe(true);
    const count = requests.mock.calls.length;

    await act(async () => root?.unmount());
    root = undefined;
    expect(stream.close).toHaveBeenCalledOnce();
    expect(calls(botsRoute)[1]?.[1]?.signal?.aborted).toBe(true);
    expect(calls(retainedRoute)[0]?.[1]?.signal?.aborted).toBe(true);
    const late = snapshot("Disposed");
    const readBody = vi.spyOn(late, "json");
    await act(async () => pending.resolve(late));
    await advance(FIRST_LOAD_TIMEOUT_MS + 10_000);
    expect(readBody).not.toHaveBeenCalled();
    expect(requests).toHaveBeenCalledTimes(count);
  });
});
