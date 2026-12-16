// Explicit per-context send (P-BF-6 unified Slice 0 item 5), end to end
// against the real server.
//
// POST /api/bots/:id/threads/:threadId/messages queues the message for when
// that context can run, or dispatches there when the bot is idle — without
// ever re-pointing bot.threadId, so the parent's in-flight turn and default
// automation targeting are untouched.  The active-thread send path stays
// byte-identical; these prove the new route's contract on the paths a person
// actually uses: viewing thread B while work runs on thread A.
//
// Harness: a spawned child plus server/testing/fake-openai-server.ts, the
// same shape as server/task-app-context-api.test.ts and server/bot-off.test.ts.
import type { ChildProcess } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { z } from "zod";

import { createProxyHandler } from "../companion/src/proxy.ts";
import { handleToolCall } from "../scripts/mcp-server.ts";
import { removeTempDir, spawnDetached, waitForExit } from "./testing/cleanup.ts";
import {
  startFakeOpenAiServer,
  type DirectCompletion,
  type FakeOpenAiServer,
  type ScriptedCompletion,
} from "./testing/fake-openai-server.ts";
import { freePortBlock } from "./testing/ports.ts";
import { harnessReady } from "./testing/harness-ready.ts";
import { openSse, type SseRecorder } from "./testing/sse.ts";

type JsonValue = string | number | boolean | null | JsonValue[] | { [key: string]: JsonValue };

const SERVER_DIR = dirname(fileURLToPath(import.meta.url));
const posixOnly = describe.skipIf(process.platform === "win32");

const says = (text: string): DirectCompletion => ({
  kind: "sse",
  frames: [`{"choices":[{"delta":{"content":${JSON.stringify(text)}}}]}`, "[DONE]"],
});

/** A request the fake engine holds until `releaseGate(gate)`. */
const heldUntilReleased = (gate: string, reply: DirectCompletion): ScriptedCompletion => {
  const script = { kind: "gate", gate, [`${"th"}en`]: reply };
  // SAFETY: the object carries exactly the fields of the `gate` script in
  // server/testing/fake-openai-server.ts: kind, gate, and `then`.
  return script as ScriptedCompletion;
};

interface WireMessage {
  id?: string;
  role?: string;
  kind?: string;
  text?: string;
  queueId?: string;
  clientNonce?: string;
}

posixOnly("explicit per-context send", () => {
  let child: ChildProcess;
  let engine: FakeOpenAiServer;
  let home: string;
  let base: string;
  let stderr = "";

  const api = async (method: string, path: string, body?: Record<string, JsonValue>): Promise<{ status: number; body: any }> => {
    const res = await fetch(`${base}${path}`, {
      method,
      headers: body ? { "content-type": "application/json" } : undefined,
      body: body ? JSON.stringify(body) : undefined,
    });
    return { status: res.status, body: await res.json() };
  };

  const waitFor = async <T,>(probe: () => Promise<T | null>, ms: number): Promise<T | null> => {
    const deadline = Date.now() + ms;
    for (;;) {
      const hit = await probe();
      if (hit !== null && hit !== undefined) return hit;
      if (Date.now() > deadline) return null;
      await new Promise((r) => setTimeout(r, 200));
    }
  };

  const rosterBot = async (botId: string) =>
    // SAFETY: the harness /api/bots shape is fixed: rows carry string ids with optional busy/threadId.
    (((await api("GET", "/api/bots")).body.bots ?? []) as { id: string; busy?: boolean; threadId?: string }[])
      .find((b) => b.id === botId);

  const messages = async (threadId: string): Promise<WireMessage[]> =>
    ((await api("GET", `/api/threads/${threadId}/messages`)).body.messages ?? []);

  const texts = async (threadId: string): Promise<string[]> =>
    (await messages(threadId)).filter((m) => m.kind === "text" || m.text).map((m) => m.text ?? "");

  const waitForBotIdle = (botId: string, ms = 30_000) =>
    waitFor(async () => {
      const bot = await rosterBot(botId);
      return bot && !bot.busy ? bot : null;
    }, ms);

  const waitForBotBusy = (botId: string, ms = 30_000) =>
    waitFor(async () => {
      const bot = await rosterBot(botId);
      return bot?.busy ? bot : null;
    }, ms);

  const waitForText = (threadId: string, needle: string, ms = 30_000) =>
    waitFor(async () => {
      const all = await texts(threadId);
      return all.some((t) => t.includes(needle)) ? all : null;
    }, ms);

  const makeBot = async () => {
    const created = await api("POST", "/api/bots");
    expect(created.status).toBe(201);
    // SAFETY: POST /api/bots answers 201 with the created bot record.
    const botId = (created.body.bot as { id: string }).id;
    const patched = await api("PATCH", `/api/bots/${botId}`, {
      modelSelection: { instanceId: "minimax", model: "MiniMax-M3" },
    });
    expect(patched.status).toBe(200);
    return botId;
  };

  const makeTask = async (botId: string, title: string): Promise<string> => {
    const created = await api("POST", `/api/bots/${botId}/tasks`, { title });
    expect(created.status).toBe(201);
    // SAFETY: POST /api/bots/:id/tasks answers 201 with the created task record.
    return (created.body.task as { threadId: string }).threadId;
  };

  // Creating a task activates it; switch back so the original thread stays
  // the parent whose in-flight turn the test then observes.
  const activateTask = async (botId: string, threadId: string) => {
    const switched = await api("POST", `/api/bots/${botId}/tasks/${threadId}`);
    expect(switched.status).toBe(200);
  };

  beforeAll(async () => {
    engine = await startFakeOpenAiServer();
    home = mkdtempSync(join(tmpdir(), "botfleet-per-context-send-"));
    mkdirSync(join(home, ".botfleet"), { recursive: true });
    writeFileSync(join(home, ".botfleet", "config.json"), JSON.stringify({
      conversationMode: "projects",
      instances: {
        minimax: {
          driver: "minimax",
          config: { url: engine.url },
          environment: { MINIMAX_API_KEY: "fake-key-for-tests" },
        },
      },
    }), { mode: 0o600 });
    const port = await freePortBlock([0, 1]);
    base = `http://127.0.0.1:${port}`;
    const childEnv: NodeJS.ProcessEnv = {
      HOME: home,
      USERPROFILE: home,
      OMB_PORT: String(port),
      OMB_WEBHOOK_PORT: String(port + 1),
      OMB_DISABLE_ANTIGRAVITY_QUOTA: "1",
    };
    if (process.env.PATH) childEnv.PATH = process.env.PATH;
    if (process.env.SystemRoot) childEnv.SystemRoot = process.env.SystemRoot;
    child = spawnDetached(process.execPath, [join(SERVER_DIR, "index.ts")], {
      cwd: join(SERVER_DIR, ".."),
      env: childEnv,
      stdio: ["ignore", "pipe", "pipe"],
    });
    child.stderr?.on("data", (chunk) => {
      stderr += String(chunk);
    });
    const deadline = Date.now() + 45_000;
    for (;;) {
      try {
        if (await harnessReady(base)) break;
      } catch {
        /* not up yet */
      }
      if (Date.now() > deadline) throw new Error(`server never came up. stderr:\\n${stderr}`);
      await new Promise((resolve) => setTimeout(resolve, 150));
    }
  }, 60_000);

  afterAll(async () => {
    if (child) await waitForExit(child, { signal: "SIGTERM" });
    await engine?.close();
    await removeTempDir(home);
  });

  it("dispatches and passively waits on a non-active thread without moving bot.threadId", async () => {
    const botId = await makeBot();
    const active = (await rosterBot(botId))?.threadId;
    expect(active).toBeTruthy();
    const other = await makeTask(botId, "side thread");
    expect(other).not.toBe(active);
    await activateTask(botId, active!);

    const requestCount = engine.requests.length;
    engine.queueCompletion(heldUntilReleased("hello-side", says("hello from the side thread")));
    const sent = await api("POST", `/api/bots/${botId}/threads/${other}/messages`, { text: "hello side" });
    expect(sent.status).toBe(202);

    const fetcher = async (path: string) => (await api("GET", path)).body;
    let signalPoll = () => {};
    const polledWhileRunning = new Promise<boolean>((resolve) => { signalPoll = () => resolve(true); });
    let statusReads = 0;
    const wait = handleToolCall("wait_for_conversation", {
      target_type: "bot", target_id: botId, task_id: other, timeout_seconds: 10,
    }, async (path) => {
      const state = await fetcher(path);
      if (path === "/api/bots?messages=0" && ++statusReads === 2) signalPoll();
      return state;
    });
    try {
      const waiting = await Promise.race([polledWhileRunning, wait.then(() => false)]);
      expect(waiting).toBe(true);
      const selected = await handleToolCall("wait_for_conversation", {
        target_type: "bot", target_id: botId, timeout_seconds: 1,
      }, fetcher);
      expect(selected).toMatchObject({ status: "settled", taskId: active });
    } finally {
      engine.releaseGate("hello-side");
    }
    await expect(wait).resolves.toMatchObject({
      status: "settled", taskId: other,
      messages: expect.arrayContaining([expect.objectContaining({ text: "hello from the side thread" })]),
    });
    expect(engine.requests.slice(requestCount).filter((request) => request.method === "POST")).toHaveLength(1);

    await expect(waitForText(other, "hello side")).resolves.not.toBeNull();
    // The parent's targeting never moved and its transcript is untouched.
    expect((await rosterBot(botId))?.threadId).toBe(active);
    expect(await texts(active!)).not.toContain("hello side");
  });

  it("confirms authenticated sends through events even when their HTTP responses are lost", async () => {
    const botId = await makeBot();
    const active = (await rosterBot(botId))!.threadId!;
    const other = await makeTask(botId, "retained receipt thread");
    await activateTask(botId, active);
    const roomResult = await api("POST", "/api/groups", { name: "Receipt room", memberIds: [botId] });
    expect(roomResult.status).toBe(201);
    const room = roomResult.body.group;
    expect((await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" })).status).toBe(200);
    expect((await api("PATCH", `/api/groups/${room.id}`, { defaultResponder: { kind: "member", botId } })).status).toBe(200);

    const token = "fixture-paired-device";
    const proxy = createProxyHandler({
      harnessPort: Number(new URL(base).port),
      authenticate: (candidate) => candidate === token ? { id: "fixture-phone", cloudDesktopAccess: false } : null,
      redeem: () => ({ error: "fixture is already paired" }),
      serverName: () => "Fixture",
    });
    const droppedStatuses: number[] = [];
    const sidecar = createServer((req, res) => {
      if (req.headers["x-fixture-drop-response"] === "1") {
        // The real proxy reaches end only after receiving the harness response.
        res.end = () => {
          droppedStatuses.push(res.statusCode);
          return res.destroy();
        };
      }
      void proxy(req, res).catch((error: Error) => res.destroy(error));
    });
    sidecar.listen(0, "127.0.0.1");
    await once(sidecar, "listening");
    const address = z.object({ port: z.number().int().positive() }).parse(sidecar.address());
    const phone = `http://127.0.0.1:${address.port}`;
    const authorization = { authorization: `Bearer ${token}` };
    const post = (path: string, body: Record<string, JsonValue>, headers: Record<string, string> = authorization) =>
      fetch(`${phone}${path}`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
    const loseReply = async (path: string, body: Record<string, JsonValue>) => {
      const before = droppedStatuses.length;
      await expect(post(path, body, { ...authorization, "x-fixture-drop-response": "1" })).rejects.toThrow();
      expect(droppedStatuses.slice(before)).toEqual([202]);
    };
    const directPath = `/api/bots/${botId}/messages`;
    const retainedPath = `/api/bots/${botId}/threads/${other}/messages`;
    const roomPath = `/api/groups/${room.id}/messages`;
    let stream: SseRecorder | undefined;
    try {
      const recording = await openSse(`${phone}/api/events`, authorization);
      stream = recording;
      const observed = async (threadId: string, clientNonce: string): Promise<WireMessage> => {
        const frame = await recording.until((candidate) => candidate.kind === "message" && candidate.threadId === threadId
          && candidate.message?.role === "user" && candidate.message.clientNonce === clientNonce);
        return frame.message;
      };

      const refused = { text: "should never enter a transcript", clientNonce: randomUUID() };
      expect((await post(directPath, refused, {})).status).toBe(401);
      for (const path of [directPath, retainedPath, roomPath]) {
        const invalid = await post(path, { ...refused, clientNonce: `${refused.clientNonce}\n` });
        expect(invalid.status).toBe(400);
        expect(await invalid.json()).toEqual({ error: "clientNonce must be a UUID" });
      }

      engine.queueCompletion(heldUntilReleased("receipt-active", says("direct fixture answer")));
      const pairedPrompt = (text: string) => {
        const requestID = randomUUID().toUpperCase();
        return { text, idempotencyKey: requestID, clientNonce: requestID };
      };
      const first = { ...pairedPrompt("direct fixture answer"), threadId: active };
      await loseReply(directPath, first);
      const activeRow = await observed(active, first.idempotencyKey);
      expect(activeRow.id).toBeTruthy();
      expect(activeRow.id).not.toBe(first.idempotencyKey);
      expect(await waitForBotBusy(botId)).not.toBeNull();
      const retried = await post(directPath, { ...first, clientNonce: randomUUID() });
      expect(retried.status).toBe(202);
      expect(await retried.json()).toEqual({ ok: true, replayed: true });

      const queued = Array.from({ length: 2 }, () => pairedPrompt("two identical sends"));
      for (const send of queued) await loseReply(retainedPath, send);
      expect(await texts(other)).not.toContain(queued[0]!.text);
      engine.queueCompletion(says("queued fixture answer"));
      engine.releaseGate("receipt-active");
      const drained = await Promise.all(queued.map((send) => observed(other, send.idempotencyKey)));
      expect(new Set(drained.map((row) => row.id)).size).toBe(2);
      expect(new Set(drained.map((row) => row.queueId)).size).toBe(2);
      for (const [i, row] of drained.entries()) {
        expect(row.queueId).toBeTruthy();
        expect(row.queueId).not.toBe(queued[i]!.idempotencyKey);
        expect(row.id).not.toBe(row.queueId);
        const retry = await post(retainedPath, queued[i]!);
        expect(retry.status).toBe(202);
        expect(await retry.json()).toEqual({ ok: true, queued: true, queueId: row.queueId, threadId: other, replayed: true });
      }
      expect(await waitForBotIdle(botId)).not.toBeNull();

      engine.queueCompletion(says("retained fixture answer"));
      const retained = pairedPrompt("retained fixture answer");
      await loseReply(retainedPath, retained);
      expect((await observed(other, retained.idempotencyKey)).queueId).toBeUndefined();
      expect((await rosterBot(botId))?.threadId).toBe(active);

      engine.queueCompletion(says("room fixture answer"));
      const roomSend = { ...pairedPrompt("room fixture answer"), threadId: room.threadId };
      await loseReply(roomPath, roomSend);
      const roomRow = await observed(room.threadId, roomSend.idempotencyKey);
      expect(roomRow.id).not.toBe(roomSend.idempotencyKey);

      for (const [path, threadId, send] of [
        [directPath, active, first], [retainedPath, other, retained], [roomPath, room.threadId, roomSend],
      ] as const) {
        expect(await waitFor(async () => (await messages(threadId)).find((row) => row.role === "bot" && row.text === send.text), 30_000)).toBeTruthy();
        const replay = await post(path, send);
        expect(replay.status).toBe(202);
        expect(await replay.json()).toEqual({ ok: true, replayed: true });
        for (const idempotencyKey of [undefined, "unused-echo-key"]) {
          const echo = { text: send.text, clientNonce: randomUUID() };
          const ignored = await post(path, idempotencyKey ? { ...echo, idempotencyKey } : echo);
          expect(ignored.status).toBe(200);
          expect(await ignored.json()).toEqual({ ok: true, ignored: "self_echo" });
        }
      }
      for (const [threadId, nonces] of [
        [active, [first.idempotencyKey]], [other, [...queued.map((send) => send.idempotencyKey), retained.idempotencyKey]],
        [room.threadId, [roomSend.idempotencyKey]],
      ] as const) {
        const history = await fetch(`${phone}/api/threads/${threadId}/messages?limit=100`, { headers: authorization });
        expect(history.status).toBe(200);
        // SAFETY: the thread history response contains the existing messages array.
        const { messages: rows } = await history.json() as { messages: WireMessage[] };
        expect(rows.filter((row) => row.role === "user").map((row) => row.clientNonce)).toEqual(nonces);
      }

      expect(await waitForBotIdle(botId)).not.toBeNull();
      const ownerText = "ordinary owner send";
      engine.queueCompletion(says("ordinary owner answer"));
      expect((await api("POST", directPath, { text: ownerText, idempotencyKey: randomUUID(), threadId: active })).status).toBe(202);
      const ownerRow = await waitFor(async () => (await messages(active)).find((row) => row.role === "user" && row.text === ownerText) ?? null, 30_000);
      expect(ownerRow).toBeTruthy();
      expect(ownerRow).not.toHaveProperty("clientNonce");

      expect(await waitForBotIdle(botId)).not.toBeNull();
      engine.queueCompletion(says("explicit receipt answer"));
      const explicit = { text: "explicit receipt send", idempotencyKey: randomUUID(), clientNonce: randomUUID(), threadId: active };
      await loseReply(directPath, explicit);
      expect((await observed(active, explicit.clientNonce)).clientNonce).toBe(explicit.clientNonce);
    } finally {
      engine.releaseGate("receipt-active");
      stream?.close();
      sidecar.closeAllConnections();
      await new Promise<void>((resolve) => sidecar.close(() => resolve()));
    }
  }, 60_000);

  it("discards a deleted retained thread's queue while its bot is busy", async () => {
    const botId = await makeBot();
    const active = (await rosterBot(botId))!.threadId!;
    const removed = await makeTask(botId, "deleted retained thread");
    const retained = await makeTask(botId, "retained healthy thread");
    await activateTask(botId, active);
    const precedingRequests = engine.requests.length;
    engine.queueCompletion(heldUntilReleased("delete-retained-parent", says("parent finished normally")));
    try {
      expect((await api("POST", `/api/bots/${botId}/messages`, { text: "parent turn stays busy" })).status).toBe(202);
      expect(await waitForBotBusy(botId)).not.toBeNull();
      for (const threadId of [removed, retained]) {
        const queued = await api("POST", `/api/bots/${botId}/threads/${threadId}/messages`, {
          text: `queued in ${threadId}`, clientNonce: randomUUID(),
        });
        expect(queued).toMatchObject({ status: 202, body: { queued: true, threadId } });
      }
      expect((await api("DELETE", `/api/bots/${botId}/tasks/${removed}`)).status).toBe(200);
      expect(await waitForBotBusy(botId)).not.toBeNull();

      engine.queueCompletion(says("healthy retained reply"));
      engine.releaseGate("delete-retained-parent");
      expect(await waitForText(retained, "healthy retained reply")).not.toBeNull();
      expect(await waitForBotIdle(botId)).not.toBeNull();
      const dispatched = engine.requests.slice(precedingRequests).filter((request) => request.method === "POST");
      expect(dispatched).toHaveLength(2);
      expect((await api("GET", `/api/threads/${removed}/messages`)).status).toBe(404);
      const db = new DatabaseSync(join(home, ".botfleet", "messages.db"), { readOnly: true });
      try {
        expect(db.prepare("SELECT id FROM messages WHERE thread_id = ?").all(removed)).toEqual([]);
        expect(db.prepare("SELECT active_leaf_id FROM thread_state WHERE thread_id = ?").all(removed)).toEqual([]);
      } finally {
        db.close();
      }
    } finally {
      engine.releaseGate("delete-retained-parent");
    }
  });

  it("queues for a viewed thread while the parent works, then runs it", async () => {
    const botId = await makeBot();
    const active = (await rosterBot(botId))?.threadId;
    const other = await makeTask(botId, "watched thread");
    await activateTask(botId, active!);
    engine.queueCompletion(heldUntilReleased("side-a", says("parent done")));
    engine.queueCompletion(says("side thread answered"));

    const started = await api("POST", `/api/bots/${botId}/messages`, { text: "long parent job" });
    expect(started.status).toBe(202);
    await expect(waitForBotBusy(botId)).resolves.not.toBeNull();

    // A second client reads the viewed thread mid-turn: reads never consult busy.
    const freshRead = await fetch(`${base}/api/threads/${other}/messages`);
    expect(freshRead.status).toBe(200);

    const queued = await api("POST", `/api/bots/${botId}/threads/${other}/messages`, { text: "queued while busy" });
    expect(queued.status).toBe(202);
    expect(queued.body.queued).toBe(true);
    expect(queued.body.threadId).toBe(other);
    expect((await rosterBot(botId))?.threadId).toBe(active);

    engine.releaseGate("side-a");
    await expect(waitForBotIdle(botId)).resolves.not.toBeNull();
    await expect(waitForText(other, "queued while busy")).resolves.not.toBeNull();
    await expect(waitForText(other, "side thread answered")).resolves.not.toBeNull();
    expect((await rosterBot(botId))?.threadId).toBe(active);
    expect(await texts(active!)).not.toContain("queued while busy");
  });

  it("refuses unknown bots, foreign threads and empty text", async () => {
    const botId = await makeBot();
    const other = await makeTask(botId, "owned thread");
    const stranger = await makeBot();
    const strangerTask = await makeTask(stranger, "stranger thread");

    expect((await api("POST", `/api/bots/no-such-bot/threads/${other}/messages`, { text: "x" })).status).toBe(404);
    expect((await api("POST", `/api/bots/${botId}/threads/no-such-thread/messages`, { text: "x" })).status).toBe(404);
    expect((await api("POST", `/api/bots/${botId}/threads/${strangerTask}/messages`, { text: "x" })).status).toBe(404);
    expect((await api("POST", `/api/bots/${botId}/threads/${other}/messages`, { text: "   " })).status).toBe(400);
    expect((await api("POST", `/api/bots/${botId}/threads/"bad id"/messages`, { text: "x" })).status).toBe(404);
  });

  it("answers a malformed idempotency key with a 400, not a 500", async () => {
    const botId = await makeBot();
    const active = (await rosterBot(botId))?.threadId;
    const other = await makeTask(botId, "owned thread");
    await activateTask(botId, active!);
    const bad = await api("POST", `/api/bots/${botId}/threads/${other}/messages`, {
      text: "hello side",
      idempotencyKey: "not a valid key!!",
    });
    expect(bad.status).toBe(400);
    expect(bad.body.error).toContain("idempotencyKey must be");
  });

  it("a typed /stop on the active thread drops a side thread's queue too", async () => {
    const botId = await makeBot();
    const active = (await rosterBot(botId))?.threadId;
    const other = await makeTask(botId, "side thread");
    await activateTask(botId, active!);
    engine.queueCompletion(heldUntilReleased("stop-side-parent", says("parent done")));
    engine.queueCompletion(says("side thread answered"));

    const started = await api("POST", `/api/bots/${botId}/messages`, { text: "long parent job" });
    expect(started.status).toBe(202);
    await expect(waitForBotBusy(botId)).resolves.not.toBeNull();

    const queued = await api("POST", `/api/bots/${botId}/threads/${other}/messages`, { text: "queued on the side" });
    expect(queued.status).toBe(202);
    expect(queued.body.queued).toBe(true);

    // Typed /stop arrives as an owner command, even mid-turn.
    const stopped = await api("POST", `/api/bots/${botId}/messages`, { text: "/stop", source: "imessage" });
    expect(stopped.status).toBe(200);

    engine.releaseGate("stop-side-parent");
    await expect(waitForBotIdle(botId)).resolves.not.toBeNull();
    // The side thread's queue died with the stop: nothing drains, nothing runs.
    expect(await texts(other)).not.toContain("queued on the side");
    expect(await texts(other)).not.toContain("side thread answered");
  });
});
