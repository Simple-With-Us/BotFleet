// Thread archive on the harness side: what the store keeps, what the route
// refuses, and what a thread that is running may not do.
//
// The contract this pins is the narrow one.  Archiving puts ONE conversation
// away from the active list; it never stops it.  The transcript, the
// provider session and the automation keys all stay, so a routine or a
// webhook that fires into an archived thread still appends to it, and
// nothing unarchives it on its own — a person does.
//
// The HTTP half boots a real harness over a throwaway home, the way
// `server/delete-refusal-routes.test.ts` does, so the route answers from the
// code the app itself talks to.  The running case uses the hanging fake
// Claude CLI from `server/testing/`, so the thread really is mid-turn when
// the archive is refused.
import type { ChildProcess } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { z } from "zod";

import { applyArchive, isThreadArchived } from "../shared/thread-archive.ts";
import { removeTempDir, spawnDetached, waitForExit } from "./testing/cleanup.ts";
import { freePortBlock } from "./testing/ports.ts";

const SERVER_DIR = dirname(fileURLToPath(import.meta.url));
const ROOT = join(SERVER_DIR, "..");
const FAKE_CLAUDE_CLI = join(SERVER_DIR, "testing", "fake-claude-cli.ts");

describe("the rules a thread's archive is made of", () => {
  it("treats absent as not archived and a stamp as archived, forever", () => {
    expect(isThreadArchived(undefined)).toBe(false);
    expect(isThreadArchived(1_700_000_000_000)).toBe(true);
    // The stamp is not a clock: an archive never expires on its own.
    expect(isThreadArchived(1)).toBe(true);
  });

  it("stamps an archive, clears an unarchive, and leaves a record that is already archived alone", () => {
    const NOW = 1_700_000_000_000;
    expect(applyArchive({}, true, NOW)).toBe(NOW);
    expect(applyArchive({ archivedAt: NOW }, false, NOW + 5)).toBeUndefined();
    // Asking again does not make the archive newer: the record still says
    // when the thread was put away.
    expect(applyArchive({ archivedAt: NOW }, true, NOW + 5)).toBe(NOW);
  });
});

describe("per-thread archive in the store", () => {
  let home = "";
  let fixtureStore: import("./store.ts").Store | undefined;

  /** A store over a throwaway home, so a test never touches real user data. */
  async function freshStore() {
    home = mkdtempSync(join(tmpdir(), "omb-thread-archive-"));
    vi.resetModules();
    vi.stubEnv("HOME", home);
    vi.stubEnv("USERPROFILE", home);
    const { Store } = await import("./store.ts");
    fixtureStore = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5" }));
    return fixtureStore;
  }

  afterEach(async () => {
    // Let the debounced writer finish while its temporary home still exists.
    fixtureStore?.flushBotsNow();
    fixtureStore = undefined;
    // freshStore resets the module graph, so this closes the same SQLite
    // module instance that the freshly imported Store used.
    const { closeMessageDb } = await import("./message-db.ts");
    closeMessageDb();
    vi.unstubAllEnvs();
    rmSync(home, { recursive: true, force: true });
  });

  it("puts one thread away and leaves its siblings live", async () => {
    const store = await freshStore();
    const bot = store.createBot();
    const first = store.taskByThread(bot.id, bot.threadId)!;
    const second = store.createTask(bot.id, "Second")!;

    store.patchTask(bot.id, second.threadId, { archived: true });

    expect(store.taskByThread(bot.id, second.threadId)?.archivedAt).toEqual(expect.any(Number));
    expect(store.taskByThread(bot.id, first.threadId)?.archivedAt).toBeUndefined();
  });

  it("brings a thread back and clears the stamp", async () => {
    const store = await freshStore();
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Away")!;

    store.patchTask(bot.id, task.threadId, { archived: true });
    store.patchTask(bot.id, task.threadId, { archived: false });

    expect(store.taskByThread(bot.id, task.threadId)?.archivedAt).toBeUndefined();
  });

  it("leaves the archive alone when the field is omitted", async () => {
    const store = await freshStore();
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Away")!;
    store.patchTask(bot.id, task.threadId, { archived: true });
    const stamp = store.taskByThread(bot.id, task.threadId)?.archivedAt;

    // A rename omits the field, and an omitted field means "leave it alone".
    store.patchTask(bot.id, task.threadId, { title: "Renamed while away" });

    expect(store.taskByThread(bot.id, task.threadId)?.archivedAt).toBe(stamp);
  });

  it("keeps the archive across a relaunch — it is a decision, not a runtime flag like busy", async () => {
    const store = await freshStore();
    const bot = store.createBot();
    store.patchTask(bot.id, bot.threadId, { archived: true });
    const stamp = store.taskByThread(bot.id, bot.threadId)?.archivedAt;
    // A relaunch goes through the shutdown flush of the debounced roster save.
    store.flushBotsNow();

    const { Store } = await import("./store.ts");
    const reloaded = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5" }));
    expect(reloaded.taskByThread(bot.id, bot.threadId)?.archivedAt).toBe(stamp);
  });

  it("keeps the stamp when a conversation moves into a channel and back", async () => {
    const store = await freshStore();
    const bot = store.createBot();
    const channel = store.createGroup("Project App", [bot.id]);
    const away = store.createTask(bot.id, "Away")!;
    const other = store.createTask(bot.id, "Other")!;
    store.patchTask(bot.id, away.threadId, { archived: true });
    const stamp = store.taskByThread(bot.id, away.threadId)?.archivedAt;

    // A move is not a person unarchiving a thread:  the stamp travels with it,
    // into the channel and back out again.
    expect(store.moveTaskToGroup(bot.id, away.threadId, channel.id)).not.toBeNull();
    expect(store.moveTaskToGroup(bot.id, other.threadId, channel.id)).not.toBeNull();
    expect(store.groupTaskByThread(channel.id, away.threadId)?.archivedAt).toBe(stamp);
    expect(store.groupTaskByThread(channel.id, other.threadId)?.archivedAt).toBeUndefined();

    expect(store.moveGroupTaskToBot(channel.id, away.threadId, bot.id)).not.toBeNull();
    expect(store.taskByThread(bot.id, away.threadId)?.archivedAt).toBe(stamp);
  });
});

describe("thread archive over HTTP", () => {
  // One real harness for the whole block, booted over a throwaway home.
  let home = "";
  let child: ChildProcess;
  let stdout = "";
  let stderr = "";
  let portBase = 0;

  const base = () => `http://127.0.0.1:${portBase}`;
  /** The body travels as JSON text, so the helper takes exactly what the
   *  route receives and never an unparsed value. */
  const request = (method: string, path: string, json?: string): Promise<Response> =>
    fetch(`${base()}${path}`, {
      method,
      headers: json === undefined ? undefined : { "content-type": "application/json" },
      body: json,
    });

  // Every answer is parsed at the boundary, so a test reads the shape the
  // harness actually promised rather than an untyped object.
  const TaskSchema = z.object({
    threadId: z.string(),
    archivedAt: z.number().optional(),
    supportsThreadArchive: z.literal(true),
  });
  const BotSchema = z.object({
    id: z.string(),
    threadId: z.string(),
    busy: z.boolean().optional(),
    tasks: z.array(TaskSchema).optional(),
  });
  const BotListSchema = z.object({ bots: z.array(BotSchema) });
  const CreatedBotSchema = z.object({ bot: BotSchema });
  const TaskResponseSchema = z.object({ task: TaskSchema });
  const RefusalSchema = z.object({ error: z.string() });
  const InstancesSchema = z.object({
    instances: z.array(z.object({ instanceId: z.string(), models: z.object({ default: z.string() }) })),
  });

  const serverReady = async (): Promise<boolean> => {
    try {
      const res = await fetch(`${base()}/api/health`);
      // The harness answers /api/health with 200 while it is still booting,
      // so readiness is the body, not the status code: `ready` is false
      // until the routes are installed.
      const health = z.object({ ready: z.boolean().optional() }).passthrough().safeParse(await res.json());
      return res.ok && (!health.success || health.data.ready !== false);
    } catch {
      return false;
    }
  };
  const createBot = async () => CreatedBotSchema.parse(await (await request("POST", "/api/bots")).json()).bot;
  const botOf = async (botId: string) => {
    const res = await request("GET", "/api/bots?messages=0");
    return BotListSchema.parse(await res.json()).bots.find((bot) => bot.id === botId);
  };
  const taskOf = async (botId: string, threadId: string) =>
    (await botOf(botId))?.tasks?.find((task) => task.threadId === threadId);

  beforeAll(async () => {
    home = mkdtempSync(join(tmpdir(), "omb-thread-archive-http-"));
    const data = join(home, ".botfleet");
    const staticDir = join(home, "static");
    mkdirSync(data, { recursive: true });
    mkdirSync(staticDir, { recursive: true });
    writeFileSync(join(staticDir, "index.html"), "<!doctype html><title>BotFleet</title>");
    // One fake Claude engine whose CLI hangs, so a turn really stays in
    // flight while the archive is refused.
    writeFileSync(
      join(data, "config.json"),
      JSON.stringify({
        instances: {
          claude: { driver: "claudeAgent", displayName: "Fixture Claude", config: { cli: FAKE_CLAUDE_CLI } },
        },
      }),
    );
    portBase = await freePortBlock([0, 1]);
    child = spawnDetached(process.execPath, [join(SERVER_DIR, "index.ts")], {
      cwd: ROOT,
      env: {
        // The fake CLI runs through its own shebang, so node has to be on
        // PATH for the spawned turn.
        PATH: `${dirname(process.execPath)}:${process.env.PATH ?? ""}`,
        HOME: home,
        USERPROFILE: home,
        OMB_PORT: String(portBase),
        OMB_WEBHOOK_PORT: String(portBase + 1),
        OMB_STATIC_DIR: staticDir,
        FAKE_CLAUDE_MODE: "hang",
        OMB_DISABLE_ANTIGRAVITY_QUOTA: "1",
      },
      stdio: ["ignore", "pipe", "pipe"],
    });
    child.stdout!.on("data", (chunk) => (stdout += chunk));
    child.stderr!.on("data", (chunk) => (stderr += chunk));
    const deadline = Date.now() + 150_000;
    for (;;) {
      if (await serverReady()) break;
      if (Date.now() > deadline) {
        throw new Error(`server never came up. stdout:\n${stdout}\nstderr:\n${stderr}`);
      }
      if (child.exitCode !== null) {
        throw new Error(`server exited ${child.exitCode}. stdout:\n${stdout}\nstderr:\n${stderr}`);
      }
      await new Promise((resolve) => setTimeout(resolve, 200));
    }
  }, 180_000);

  afterAll(async () => {
    await waitForExit(child, { signal: "SIGTERM" });
    await removeTempDir(home);
  }, 30_000);

  it("puts a thread away, brings it back, and says which it is on the wire", async () => {
    const bot = await createBot();

    const archived = await request(
      "PATCH",
      `/api/bots/${bot.id}/tasks/${bot.threadId}`,
      JSON.stringify({ archived: true }),
    );
    expect(archived.status).toBe(200);
    expect(TaskResponseSchema.parse(await archived.json()).task.archivedAt).toEqual(expect.any(Number));

    // The roster carries it too, so a client sees the same answer there.
    expect((await taskOf(bot.id, bot.threadId))?.archivedAt).toEqual(expect.any(Number));

    const back = await request(
      "PATCH",
      `/api/bots/${bot.id}/tasks/${bot.threadId}`,
      JSON.stringify({ archived: false }),
    );
    expect(back.status).toBe(200);
    expect(TaskResponseSchema.parse(await back.json()).task.archivedAt).toBeUndefined();
    expect((await taskOf(bot.id, bot.threadId))?.archivedAt).toBeUndefined();

    await request("DELETE", `/api/bots/${bot.id}`);
  }, 30_000);

  it("refuses anything that is not a boolean, and 404s a thread that does not exist", async () => {
    const bot = await createBot();
    for (const archived of ["yes", 1, null, {}]) {
      const res = await request(
        "PATCH",
        `/api/bots/${bot.id}/tasks/${bot.threadId}`,
        JSON.stringify({ archived }),
      );
      expect(res.status).toBe(400);
      expect(RefusalSchema.parse(await res.json()).error).toMatch(/archived/);
    }
    // A field the route does not know is a client mistake as well:  the
    // schema is strict, so it is refused rather than silently ignored, and
    // nothing in the refused request reached the store.
    for (const extra of [{ title: "Renamed" }, { snoozedUntil: 0 }, { unknown: 1 }]) {
      const res = await request(
        "PATCH",
        `/api/bots/${bot.id}/tasks/${bot.threadId}`,
        JSON.stringify({ archived: true, ...extra }),
      );
      expect(res.status).toBe(400);
      expect(RefusalSchema.parse(await res.json()).error).toMatch(/archived/);
    }
    expect((await taskOf(bot.id, bot.threadId))?.archivedAt).toBeUndefined();

    expect(
      (await request("PATCH", `/api/bots/${bot.id}/tasks/missing-thread`, JSON.stringify({ archived: true })))
        .status,
    ).toBe(404);
    await request("DELETE", `/api/bots/${bot.id}`);
  }, 30_000);

  it("refuses to put a running thread away, and always lets it come back", async () => {
    const bot = await createBot();
    const instances = InstancesSchema.parse(await (await request("GET", "/api/instances")).json()).instances;
    const claude = instances.find((instance) => instance.instanceId === "claude");
    if (!claude) throw new Error("the fixture engine is missing");
    await request(
      "PATCH",
      `/api/bots/${bot.id}`,
      JSON.stringify({ modelSelection: { instanceId: "claude", model: claude.models.default } }),
    );

    // The thread is put away first, while it is idle.
    expect(
      (await request("PATCH", `/api/bots/${bot.id}/tasks/${bot.threadId}`, JSON.stringify({ archived: true })))
        .status,
    ).toBe(200);

    // Then a turn starts on it and stays in flight: the fake Claude CLI hangs.
    await request("POST", `/api/bots/${bot.id}/messages`, JSON.stringify({ text: "keep working" }));
    await expect
      .poll(async () => Boolean((await botOf(bot.id))?.busy), { timeout: 60_000, interval: 250 })
      .toBe(true);

    const refused = await request(
      "PATCH",
      `/api/bots/${bot.id}/tasks/${bot.threadId}`,
      JSON.stringify({ archived: true }),
    );
    expect(refused.status).toBe(409);
    expect(RefusalSchema.parse(await refused.json()).error).toMatch(/running/i);

    // Unarchiving is always allowed, even while the thread works.
    const back = await request(
      "PATCH",
      `/api/bots/${bot.id}/tasks/${bot.threadId}`,
      JSON.stringify({ archived: false }),
    );
    expect(back.status).toBe(200);
    expect(TaskResponseSchema.parse(await back.json()).task.archivedAt).toBeUndefined();

    await request("POST", `/api/bots/${bot.id}/interrupt`, JSON.stringify({ threadId: bot.threadId }));
    await request("DELETE", `/api/bots/${bot.id}`);
  }, 120_000);
});
