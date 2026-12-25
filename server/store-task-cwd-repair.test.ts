// A task's working folder is pinned on its first turn, and the pin survives
// for the life of the task. That is right for a folder that stays put, and
// wrong for one that does not: when the app's data root moved, every task
// pinned before the move kept the old path, and every turn in those tasks
// then spawned into a directory that was no longer there.
//
// Node reports a missing working folder with the same ENOENT it reports for
// a missing CLI, so the turn said the engine was not installed when it was
// installed and working. The pin is repaired instead - but ONLY for a pin
// that authoritatively identifies a BotFleet-managed workspace of THIS bot.
// A folder the operator chose, and a folder belonging to another bot, are
// never re-pointed.
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { DATA_DIR } from "./config.ts";
import type { ModelSelection } from "./contracts.ts";
import { Store, isManagedBotWorkspace } from "./store.ts";

const selection = (): ModelSelection => ({ instanceId: "claude", model: "claude-sonnet-4" });

/** The store under test, so the afterEach can flush its pending save before
 * the data directory is wiped. */
let store: Store | null = null;

describe("Store task working folder: a pin whose folder is gone is repaired", () => {
  beforeEach(() => {
    rmSync(DATA_DIR, { recursive: true, force: true });
  });

  afterEach(() => {
    // The store's save is debounced behind a timer, and a pending flush that
    // fires after DATA_DIR is gone logs an ENOENT. Let it land first.
    store?.flushBotsNow();
    rmSync(DATA_DIR, { recursive: true, force: true });
  });

  it("re-pins a task whose BotFleet workspace folder no longer exists, to the live workspace", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;

    // The app's own workspace shape for this bot: <root>/workspaces/<botId>.
    const gone = join(tmpdir(), "botfleet-old-root", "workspaces", bot.id);
    mkdirSync(gone, { recursive: true });
    const live = mkdtempSync(join(tmpdir(), "botfleet-live-workspace-"));
    try {
      store.pinTaskCwd(bot.id, task.threadId, gone);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(gone);

      // The folder is gone. The next turn must not spawn into it.
      rmSync(gone, { recursive: true, force: true });
      expect(store.pinTaskCwd(bot.id, task.threadId, live)).toBe(live);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(live);
    } finally {
      rmSync(live, { recursive: true, force: true });
    }
  });

  it("leaves a pin alone when its folder is still there", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const here = mkdtempSync(join(tmpdir(), "botfleet-still-here-"));
    try {
      store.pinTaskCwd(bot.id, task.threadId, here);
      expect(store.pinTaskCwd(bot.id, task.threadId, "/tmp/somewhere-else")).toBe(here);
    } finally {
      rmSync(here, { recursive: true, force: true });
    }
  });

  it("leaves a pin alone when the folder is the operator's own project folder", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const live = mkdtempSync(join(tmpdir(), "botfleet-live-workspace-"));
    try {
      store.pinTaskCwd(bot.id, task.threadId, "/home/someone/projects/my-app");
      // The folder is gone, but it is not a BotFleet workspace: the operator
      // chose it, so we do not guess where it moved to.
      expect(store.pinTaskCwd(bot.id, task.threadId, live)).toBe("/home/someone/projects/my-app");
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe("/home/someone/projects/my-app");
    } finally {
      rmSync(live, { recursive: true, force: true });
    }
  });

  it("never re-pins a task into ANOTHER bot's workspace", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const other = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const live = mkdtempSync(join(tmpdir(), "botfleet-live-workspace-"));
    try {
      // The stale folder belongs to the OTHER bot (its bot id is in the path).
      const otherWorkspace = join(tmpdir(), "botfleet-old-root", "workspaces", other.id);
      store.pinTaskCwd(bot.id, task.threadId, otherWorkspace);
      expect(store.pinTaskCwd(bot.id, task.threadId, live)).toBe(otherWorkspace);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(otherWorkspace);
    } finally {
      rmSync(live, { recursive: true, force: true });
    }
  });

  it("leaves a group-pinned folder alone", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const live = mkdtempSync(join(tmpdir(), "botfleet-live-workspace-"));
    try {
      // A group folder is named after the group, not the bot.
      store.pinTaskCwd(bot.id, task.threadId, join(tmpdir(), "botfleet-groups", "group-1"));
      expect(store.pinTaskCwd(bot.id, task.threadId, live)).toBe(
        join(tmpdir(), "botfleet-groups", "group-1"),
      );
    } finally {
      rmSync(live, { recursive: true, force: true });
    }
  });
});

describe("isManagedBotWorkspace", () => {
  it("accepts a BotFleet workspace folder of the same bot", () => {
    expect(isManagedBotWorkspace("/srv/botfleet/data/workspaces/bot-1", "bot-1")).toBe(true);
    expect(isManagedBotWorkspace("/Users/jay/.botfleet/workspaces/bot-1", "bot-1")).toBe(true);
  });

  it("refuses a folder of another bot, a project folder, and a group folder", () => {
    expect(isManagedBotWorkspace("/srv/botfleet/data/workspaces/bot-2", "bot-1")).toBe(false);
    expect(isManagedBotWorkspace("/home/someone/projects/my-app", "bot-1")).toBe(false);
    expect(isManagedBotWorkspace("/srv/botfleet/data/groups/group-1", "bot-1")).toBe(false);
  });
});
