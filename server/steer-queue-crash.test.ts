// A queued send must survive a crash.  The steer queue lives in memory, so a
// send accepted while the bot is busy is journaled (steer-queue-journal.json)
// and put back at the next boot (BF-2442: queue is now the default busy mode).
import type { ChildProcess } from "node:child_process";
import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { fileURLToPath } from "node:url";
import { afterAll, describe, expect, it } from "vitest";
import { z } from "zod";

import { spawnDetached, waitForExit } from "./testing/cleanup.ts";
import { harnessReady } from "./testing/harness-ready.ts";
import { appendHeldWork, HELD_SENDS_FILE, HELD_SENDS_MAX_AGE_MS, STEER_JOURNAL_FILE, writeQueueJournal } from "./update-drain.ts";

const SERVER_DIR = dirname(fileURLToPath(import.meta.url));
const FAKE_CLI = join(SERVER_DIR, "testing", "fake-acp-cli.ts");
const PORT = 29800 + Math.floor(Math.random() * 10_000);
const BASE = `http://127.0.0.1:${PORT}`;

const MessageSchema = z.object({
  id: z.string(), role: z.string(), kind: z.string().optional(), text: z.string().optional(),
  clientNonce: z.string().optional(), queueId: z.string().optional(),
});
const BotSnapshotSchema = z.object({ id: z.string(), busy: z.boolean().optional(), messages: z.array(MessageSchema).default([]) });
const BotsResponseSchema = z.object({ bots: z.array(BotSnapshotSchema) });
const CreatedBotSchema = z.object({ bot: z.object({ id: z.string(), threadId: z.string() }) });
const CreatedTaskSchema = z.object({ task: z.object({ threadId: z.string() }) });
const ThreadHistorySchema = z.object({ messages: z.array(MessageSchema) });
const RefusalSchema = z.object({ queued: z.unknown().optional(), error: z.unknown().optional() });
const QueueReceiptSchema = z.object({ queueId: z.string() });
type BotSnapshot = z.infer<typeof BotSnapshotSchema>;

describe("steer-queue crash journal e2e", () => {
  let child: ChildProcess | null = null;
  let home = "";
  let stderr = "";

  const api = async (method: string, path: string, body?: {
    text?: string; name?: string; title?: string; clientNonce?: string; modelSelection?: { instanceId: string; model: string };
  }): Promise<{ status: number; body: unknown }> => {
    const res = await fetch(`${BASE}${path}`, {
      method,
      headers: body ? { "content-type": "application/json" } : undefined,
      body: body ? JSON.stringify(body) : undefined,
    });
    return { status: res.status, body: await res.json() };
  };
  const botById = async (id: string): Promise<BotSnapshot | undefined> =>
    BotsResponseSchema.parse((await api("GET", "/api/bots")).body).bots.find((b) => b.id === id);
  const botOrThrow = async (id: string): Promise<BotSnapshot> => {
    const found = await botById(id);
    if (!found) throw new Error(`bot ${id} is not in /api/bots`);
    return found;
  };
  const createBot = async (): Promise<string> => CreatedBotSchema.parse((await api("POST", "/api/bots")).body).bot.id;
  const until = async (probe: () => Promise<boolean>, what: string, timeoutMs = 40_000) => {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      try {
        if (await probe()) return;
      } catch {
        /* not up yet */
      }
      if (Date.now() > deadline) throw new Error(`${what} never happened. stderr: ${stderr.slice(-2000)}`);
      await new Promise((r) => setTimeout(r, 200));
    }
  };
  const start = async (preload?: string) => {
    const env: NodeJS.ProcessEnv = { HOME: home, USERPROFILE: home, OMB_PORT: String(PORT) };
    if (process.env.PATH) env.PATH = process.env.PATH;
    child = spawnDetached(process.execPath, [...(preload ? ["--import", preload] : []), join(SERVER_DIR, "index.ts")], {
      cwd: join(SERVER_DIR, ".."),
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    child.stderr!.on("data", (c) => (stderr += c));
    await until(() => harnessReady(BASE), "the server to come up", 30_000);
  };

  afterAll(async () => {
    if (child && child.exitCode === null) await waitForExit(child, { signal: "SIGTERM" });
    if (home) rmSync(home, { recursive: true, force: true });
  });

  it(
    "puts a queued send back after the server is killed before it drained",
    async () => {
      chmodSync(FAKE_CLI, 0o755);
      home = mkdtempSync(join(tmpdir(), "omb-steer-crash-"));
      mkdirSync(join(home, ".botfleet"), { recursive: true });
      mkdirSync(join(home, "gates"), { recursive: true });
      const gate = join(home, "gates", "drain.gate");
      writeFileSync(
        join(home, ".botfleet", "config.json"),
        JSON.stringify({
          instances: {
            steer: {
              driver: "grokAgent",
              environment: { FAKE_ACP_MODE: "echo-gated", FAKE_ACP_GATE_FILE: gate },
              config: { cli: FAKE_CLI, fullAuto: true },
            },
          },
        }),
      );
      await start();

      const botId = await createBot();
      await api("PATCH", `/api/bots/${botId}`, { name: "Crashy", modelSelection: { instanceId: "steer", model: "fake-model" } });
      expect((await api("POST", `/api/bots/${botId}/messages`, { text: "long job" })).status).toBe(202);
      expect((await botOrThrow(botId)).busy).toBe(true);
      const clientNonce = randomUUID();
      const queued = await api("POST", `/api/bots/${botId}/messages`, { text: "survive the crash", clientNonce });
      expect(queued.body).toMatchObject({ ok: true, queued: true });
      const { queueId } = QueueReceiptSchema.parse(queued.body);

      // accepted means journaled: the words are on disk before the 202 matters
      const journal = join(home, ".botfleet", STEER_JOURNAL_FILE);
      expect(existsSync(journal)).toBe(true);

      // kill -9: no shutdown hook, no update carrier
      const dying = child!;
      try {
        process.kill(-dying.pid!, "SIGKILL");
      } catch {
        dying.kill("SIGKILL");
      }
      await new Promise((r) => dying.once("exit", r));
      child = null;
      expect(existsSync(journal)).toBe(true);

      writeFileSync(gate, "open");
      await start();
      await until(async () => {
        const snapshot = await botById(botId);
        return snapshot !== undefined && snapshot.messages.some((m) => m.role === "user" && m.text === "survive the crash");
      }, "the queued send to come back");
      await until(async () => {
        const snapshot = await botOrThrow(botId);
        return snapshot.messages.some((m) => m.role === "bot" && m.kind === "text" && String(m.text).includes("survive the crash"));
      }, "the restored send to run");

      // exactly one copy, and the journal has been emptied by the drain
      const final = await botOrThrow(botId);
      const restored = final.messages.filter((m) => m.role === "user" && m.text === "survive the crash");
      expect(restored).toHaveLength(1);
      expect(restored[0]).toMatchObject({ clientNonce, queueId });
      expect(restored[0]!.id).not.toBe(queueId);
      await until(async () => !existsSync(journal), "the journal to empty");
    },
    120_000,
  );

  it(
    "only acknowledges a queued send or cancellation after writing the journal",
    async () => {
      if (child && child.exitCode === null) await waitForExit(child, { signal: "SIGTERM" });
      child = null;
      if (home) rmSync(home, { recursive: true, force: true });
      chmodSync(FAKE_CLI, 0o755);
      home = mkdtempSync(join(tmpdir(), "omb-steer-nojournal-"));
      mkdirSync(join(home, ".botfleet"), { recursive: true });
      mkdirSync(join(home, "gates"), { recursive: true });
      writeFileSync(
        join(home, ".botfleet", "config.json"),
        JSON.stringify({
          instances: {
            steer: {
              driver: "grokAgent",
              environment: { FAKE_ACP_MODE: "echo-gated", FAKE_ACP_GATE_FILE: join(home, "gates", "drain.gate") },
              config: { cli: FAKE_CLI, fullAuto: true },
            },
          },
        }),
      );
      await start();
      const botId = await createBot();
      await api("PATCH", `/api/bots/${botId}`, { name: "NoJournal", modelSelection: { instanceId: "steer", model: "fake-model" } });
      expect((await api("POST", `/api/bots/${botId}/messages`, { text: "long job" })).status).toBe(202);
      expect((await botOrThrow(botId)).busy).toBe(true);

      // A directory where the journal file goes makes every journal write fail, as a full disk would.
      mkdirSync(join(home, ".botfleet", STEER_JOURNAL_FILE));
      const refused = await api("POST", `/api/bots/${botId}/messages`, { text: "cannot be saved" });
      expect(refused.status).toBe(503);
      const refusal = RefusalSchema.parse(refused.body);
      expect(refusal.queued).toBeUndefined();
      expect(String(refusal.error)).toMatch(/could not save/);
      // The words are not left behind in memory: nothing queued, nothing in the thread.
      expect((await botOrThrow(botId)).messages.some((m) => m.text === "cannot be saved")).toBe(false);
      expect(stderr).not.toContain("cannot be saved");

      // Once journaling works again the same send is accepted.
      rmSync(join(home, ".botfleet", STEER_JOURNAL_FILE), { recursive: true });
      const accepted = await api("POST", `/api/bots/${botId}/messages`, { text: "cannot be saved" });
      expect(accepted.body).toMatchObject({ ok: true, queued: true });
      const { queueId } = QueueReceiptSchema.parse(accepted.body);
      const tail = await api("POST", `/api/bots/${botId}/messages`, { text: "keep the next queued prompt" });
      expect(tail.body).toMatchObject({ ok: true, queued: true });
      const journal = join(home, ".botfleet", STEER_JOURNAL_FILE);
      const original = readFileSync(journal, "utf8");
      const blockedWrite = `${journal}.${child!.pid}.tmp`;
      mkdirSync(blockedWrite);
      try {
        const failedCancel = await api("DELETE", `/api/bots/${botId}/queue/${queueId}`);
        expect(failedCancel.status).toBe(503);
        expect(failedCancel.body).not.toHaveProperty("ok", true);
        expect(readFileSync(journal, "utf8")).toBe(original);
      } finally {
        rmSync(blockedWrite, { recursive: true, force: true });
      }

      const cancelled = await api("DELETE", `/api/bots/${botId}/queue/${queueId}`);
      expect(cancelled).toEqual({ status: 200, body: { ok: true } });
      expect(readFileSync(journal, "utf8")).not.toContain(queueId);
      expect(readFileSync(journal, "utf8")).toContain("keep the next queued prompt");
      writeFileSync(join(home, "gates", "drain.gate"), "open");
      await until(async () => {
        const snapshot = await botOrThrow(botId);
        return !snapshot.busy && snapshot.messages.some((m) => m.role === "user" && m.text === "keep the next queued prompt");
      }, "the remaining queued send to drain");
      expect((await botOrThrow(botId)).messages.some((m) => m.role === "user" && m.text === "cannot be saved")).toBe(false);
    },
    120_000,
  );

  it("revalidates recovered thread ownership and keeps stale recovery idempotent", async () => {
    if (child && child.exitCode === null) await waitForExit(child, { signal: "SIGTERM" });
    child = null;
    if (home) rmSync(home, { recursive: true, force: true });
    chmodSync(FAKE_CLI, 0o755);
    home = mkdtempSync(join(tmpdir(), "omb-steer-orphan-"));
    const dataDir = join(home, ".botfleet");
    mkdirSync(dataDir, { recursive: true });
    const providerGate = join(home, "provider-ready");
    writeFileSync(join(dataDir, "config.json"), JSON.stringify({
      conversationMode: "projects",
      instances: {
        steer: {
          driver: "grokAgent",
          environment: { FAKE_ACP_MODE: "echo-gated", FAKE_ACP_GATE_FILE: providerGate },
          config: { cli: FAKE_CLI, fullAuto: true },
        },
      },
    }));

    await start();
    const { bot } = CreatedBotSchema.parse((await api("POST", "/api/bots", {
      modelSelection: { instanceId: "steer", model: "fake-model" },
    })).body);
    const newTask = async (title: string) =>
      CreatedTaskSchema.parse((await api("POST", `/api/bots/${bot.id}/tasks`, { title })).body).task.threadId;
    const removed = await newTask("deleted retained task");
    const retained = await newTask("saved retained task");
    expect((await api("POST", `/api/bots/${bot.id}/tasks/${bot.threadId}`)).status).toBe(200);
    expect((await api("DELETE", `/api/bots/${bot.id}/tasks/${removed}`)).status).toBe(200);
    await waitForExit(child!, { signal: "SIGTERM" });
    child = null;

    const fresh = Date.now();
    const stale = fresh - HELD_SENDS_MAX_AGE_MS - 60_000;
    const entry = (threadId: string, heldAt: number, text: string) => ({
      botId: bot.id, threadId, heldAt,
      items: [{ messageId: randomUUID(), text, prompt: text, relayed: false, clientNonce: randomUUID() }],
    });
    const aged = entry(bot.threadId, stale, "older accepted words");
    const cancellable = entry(retained, fresh, "cancel these parked words");
    const keeper = entry(retained, fresh, "run these retained words");
    expect(writeQueueJournal(dataDir, [
      entry(removed, fresh, "fresh journal orphan"), entry(removed, stale, "stale journal orphan"), aged, cancellable,
    ])).toBeNull();
    appendHeldWork(dataDir, {
      queued: [entry(removed, fresh, "fresh carrier orphan"), entry(removed, stale, "stale carrier orphan"), keeper],
      sends: [{
        botId: bot.id, threadId: removed, prompt: "stale committed orphan", heldAt: stale,
        userMessageId: randomUUID(), excludeIds: [], relayed: false,
      }],
    });
    const journal = join(dataDir, STEER_JOURNAL_FILE);
    const recoveryGate = join(home, "recover-queue");
    const recoveryArmed = join(home, "recovery-is-parked");
    const preload = join(home, "park-queue-recovery.mjs");
    writeFileSync(preload, `
import { existsSync, writeFileSync } from "node:fs";
const schedule = globalThis.setTimeout;
globalThis.setTimeout = (callback, delay, ...args) => {
  if (!String(callback).includes("runBootRecovery()")) return schedule(callback, delay, ...args);
  globalThis.setTimeout = schedule;
  writeFileSync(${JSON.stringify(recoveryArmed)}, "parked");
  const wait = () => existsSync(${JSON.stringify(recoveryGate)}) ? callback(...args) : schedule(wait, 20);
  return schedule(wait, 20);
};
`);

    await start(preload);
    await until(async () => existsSync(recoveryArmed), "startup queue recovery to park");
    const queueId = cancellable.items[0]!.messageId;
    const cancelPath = `/api/bots/${bot.id}/queue/${queueId}`;
    const carrier = join(dataDir, HELD_SENDS_FILE);
    const aside = `${carrier}.fixture`;
    renameSync(carrier, aside);
    try {
      expect(await api("DELETE", cancelPath)).toEqual({
        status: 503, body: { error: "queued messages are still being restored; try again" },
      });
      expect((await api("DELETE", `/api/bots/${bot.id}/queue/${randomUUID()}`)).status).toBe(404);
    } finally {
      renameSync(aside, carrier);
    }
    expect(await api("DELETE", `/api/bots/${bot.id}/queue/${keeper.items[0]!.messageId}`)).toEqual({
      status: 503, body: { error: "queued messages are still being restored; try again" },
    });
    expect(readFileSync(journal, "utf8")).toContain(queueId);
    expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "keep the bot busy while restoring" })).status).toBe(202);
    expect((await botOrThrow(bot.id)).busy).toBe(true);

    writeFileSync(recoveryGate, "open");
    await until(async () => !existsSync(carrier) && !readFileSync(journal, "utf8").includes(removed), "the live queue to replace the parked journal");
    expect(await api("DELETE", cancelPath)).toEqual({ status: 200, body: { ok: true } });
    expect(readFileSync(journal, "utf8")).toContain(keeper.items[0]!.messageId);
    writeFileSync(providerGate, "open");
    await until(async () => {
      const reply = ThreadHistorySchema.parse((await api("GET", `/api/threads/${retained}/messages`)).body);
      return reply.messages.some((row) => row.role === "bot" && row.text?.includes(keeper.items[0]!.text));
    }, "the surviving retained send to run");
    const db = new DatabaseSync(join(dataDir, "messages.db"), { readOnly: true });
    try {
      expect(db.prepare("SELECT id FROM messages WHERE thread_id = ?").all(removed)).toEqual([]);
      expect(db.prepare("SELECT active_leaf_id FROM thread_state WHERE thread_id = ?").all(removed)).toEqual([]);
      expect(db.prepare("SELECT id FROM messages WHERE text = ?").all(cancellable.items[0]!.text)).toEqual([]);
    } finally {
      db.close();
    }
    await until(async () => !existsSync(journal) && !(await botOrThrow(bot.id)).busy, "the surviving queue to settle");
    await waitForExit(child!, { signal: "SIGTERM" });
    child = null;

    // Put back the older snapshot as if the transcript write landed just
    // before a crash while replacing the journal.
    expect(writeQueueJournal(dataDir, [aged])).toBeNull();
    await start();
    await until(async () => !existsSync(journal), "the stale journal to be checked again");
    const saved = (await botOrThrow(bot.id)).messages.filter((row) => row.text === aged.items[0]!.text);
    expect(saved).toHaveLength(1);
    expect(saved[0]).toMatchObject({ queueId: aged.items[0]!.messageId, clientNonce: aged.items[0]!.clientNonce });
  }, 120_000);
});
