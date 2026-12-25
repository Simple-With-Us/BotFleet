// A task's working folder is pinned on its first turn, and the pin survives
// for the life of the task. That is right for a folder that stays put, and
// wrong for one that does not: when the app's data root moved, every task
// pinned before the move kept the old path, and every turn in those tasks
// then spawned into a directory that was no longer there.
//
// Node reports a missing working folder with the same ENOENT it reports for
// a missing CLI, so the turn said the engine was not installed when it was
// installed and working.
//
// The repair is deliberately narrow, because a repair that guesses is worse
// than no repair at all. It fires only when ALL of these hold:
//
//   1. the pinned folder is CONFIRMED ABSENT (ENOENT - a folder that exists
//      but cannot be read, or is not a folder, is not absent);
//   2. the pinned folder is the workspace of THIS bot under a data root this
//      host is KNOWN to have used - the live one, or a former one the
//      deployment names in the persisted migration mapping. A path that
//      merely ends in `workspaces/<botId>` is not provenance;
//   3. the destination is the CANONICAL workspace of the same bot, created
//      by ensureWorkspace - never an arbitrary folder that happens to exist.
//
// The suite is isolated: OMB_DATA_DIR points it at a scratch directory, so
// no live data is read or written.
import { chmodSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// DATA_DIR is resolved at import time, so the scratch dir is chosen first.
vi.hoisted(async () => {
  const { mkdtempSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  process.env.OMB_DATA_DIR = mkdtempSync(join(tmpdir(), "botfleet-store-cwd-"));
});

import { DATA_DIR } from "./config.ts";
import type { ModelSelection } from "./contracts.ts";
import { Store, isManagedBotWorkspace, knownDataRoots } from "./store.ts";
import { describeSpawnFailure } from "./procs.ts";
import { workspaceDir } from "./workspace.ts";


/** Node's ENOENT, as the spawn layer sees it. */
function enoent(): NodeJS.ErrnoException {
  const error = new Error("spawn ENOENT") as NodeJS.ErrnoException;
  error.code = "ENOENT";
  return error;
}

const selection = (): ModelSelection => ({ instanceId: "claude", model: "claude-sonnet-4" });

let store: Store | null = null;

/** A former data root this host is PROVEN to have used, named in the
 *  persisted migration mapping the deployment writes. */
function legacyRoot(): string {
  return join(tmpdir(), "botfleet-legacy-root");
}

function writeLegacyMapping(roots: readonly string[]): void {
  mkdirSync(DATA_DIR, { recursive: true });
  writeFileSync(join(DATA_DIR, "legacy-data-roots.json"), JSON.stringify(roots), "utf8");
}

describe("Store task working folder: a pin whose folder is gone is repaired", () => {
  beforeEach(() => {
    rmSync(DATA_DIR, { recursive: true, force: true });
  });

  afterEach(() => {
    store?.flushBotsNow();
    rmSync(DATA_DIR, { recursive: true, force: true });
  });

  it("re-pins a proven former workspace of this bot to the canonical workspace", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;

    // The deployment's migration mapping names the former data root.
    writeLegacyMapping([legacyRoot()]);

    const gone = join(legacyRoot(), "workspaces", bot.id);
    mkdirSync(gone, { recursive: true });
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    try {
      store.pinTaskCwd(bot.id, task.threadId, gone);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(gone);

      // The folder is gone. The next turn must not spawn into it.
      rmSync(gone, { recursive: true, force: true });
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(canonical);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(canonical);
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps the repaired pin after a reload, with the same bot, task and thread", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    writeLegacyMapping([legacyRoot()]);

    const gone = join(legacyRoot(), "workspaces", bot.id);
    mkdirSync(gone, { recursive: true });
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    try {
      store.pinTaskCwd(bot.id, task.threadId, gone);
      rmSync(gone, { recursive: true, force: true });
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(canonical);
      store.flushBotsNow();

      // A fresh store over the same data directory reads the repaired pin
      // back, against the same bot and the same task.
      const reloaded = new Store(selection);
      const reloadedTask = reloaded.taskByThread(bot.id, task.threadId);
      expect(reloadedTask?.cwd).toBe(canonical);
      expect(reloadedTask?.threadId).toBe(task.threadId);
      expect(reloaded.bot(bot.id)?.id).toBe(bot.id);
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps the pin when no migration mapping names a former root", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    try {
      // Nothing proves this root was ever ours.
      const gone = join(legacyRoot(), "workspaces", bot.id);
      store.pinTaskCwd(bot.id, task.threadId, gone);
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(gone);
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin whose folder only LOOKS like a managed workspace", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    try {
      // A project folder that happens to end in workspaces/<botId>, a Mac
      // data root on this Linux host, and a relative path: none of them is
      // provenance, so none of them is re-pointed.
      for (const lookalike of [
        join("/home/operator/project/workspaces", bot.id),
        join("/Users/example/.botfleet/workspaces", bot.id),
        join("workspaces", bot.id),
      ]) {
        // A fresh task per lookalike: a pin is set once and then kept.
        const one = store.createTask(bot.id, "Active")!;
        store.pinTaskCwd(bot.id, one.threadId, lookalike);
        expect(store.pinTaskCwd(bot.id, one.threadId, canonical)).toBe(lookalike);
      }
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps the pin of a task that has a saved provider session", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    writeLegacyMapping([legacyRoot()]);
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    const gone = join(legacyRoot(), "workspaces", bot.id);
    try {
      store.pinTaskCwd(bot.id, task.threadId, gone);
      // A saved provider session: moving the working folder under it would
      // break the resume or rebind the session to another identity, so the
      // pin is held and the run is told which folder is missing.
      store.taskByThread(bot.id, task.threadId)!.resumeCursors["claude"] = { cursor: "saved" };
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(gone);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(gone);
      // The held pin is still honest: the spawn layer names the folder that
      // is missing, and does not claim the CLI is absent.
      const held = store.taskByThread(bot.id, task.threadId)?.cwd;
      expect(held).toBe(gone);
      const failure = describeSpawnFailure(enoent(), "muse-code-acp", held);
      expect(failure.message).toContain(gone);
      expect(failure.message).not.toContain("isn't installed");
      expect(failure.setup).toBe(false);
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin whose folder cannot be entered", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    const lockedParent = join(tmpdir(), "botfleet-locked-parent");
    const lockedChild = join(lockedParent, "workspaces", bot.id);
    mkdirSync(lockedChild, { recursive: true });
    try {
      store.pinTaskCwd(bot.id, task.threadId, lockedChild);
      if (process.getuid?.() === 0) {
        // root ignores the permission bits, so there is nothing to prove.
        expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(lockedChild);
        return;
      }
      chmodSync(lockedParent, 0o000);
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(lockedChild);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(lockedChild);
    } finally {
      try {
        chmodSync(lockedParent, 0o755);
      } catch {
        /* the parent may be unreadable already */
      }
      rmSync(lockedParent, { recursive: true, force: true });
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin whose path runs through a dangling link", () => {
    // A dangling link is not a folder that moved. Something replaced part
    // of the path, and the link does not say where it points, so the pin is
    // held rather than moved on the strength of a guess.
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    writeLegacyMapping([legacyRoot()]);
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    mkdirSync(join(legacyRoot(), "workspaces"), { recursive: true });
    const dangling = join(legacyRoot(), "workspaces", bot.id);
    symlinkSync(join(legacyRoot(), "gone"), dangling);
    try {
      store.pinTaskCwd(bot.id, task.threadId, dangling);
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(dangling);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(dangling);
    } finally {
      rmSync(dangling, { force: true });
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin whose path runs through a link anybody can rewrite", () => {
    // A live link the operator owns says nothing trustworthy about where
    // the path really is: anybody with access to the folder can point it
    // anywhere at all, so the work is not moved.
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    const elsewhere = mkdtempSync(join(tmpdir(), "botfleet-elsewhere-"));
    const link = join(legacyRoot(), "link");
    mkdirSync(legacyRoot(), { recursive: true });
    rmSync(link, { force: true });
    symlinkSync(elsewhere, link);
    // The migration mapping names the linked root, so the shape of the
    // path looks like a managed workspace of this bot: only the link
    // itself says it may not be trusted.
    writeLegacyMapping([link]);
    const pinned = join(link, "workspaces", bot.id);
    try {
      if (process.getuid?.() === 0) {
        // root owns the link, so it is a trusted link and there is nothing
        // to prove.
        expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBeUndefined();
        return;
      }
      store.pinTaskCwd(bot.id, task.threadId, pinned);
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(pinned);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(pinned);
    } finally {
      rmSync(link, { force: true });
      rmSync(elsewhere, { recursive: true, force: true });
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin that names a credential folder", () => {
    // A folder that holds keys or logins is never moved, however it is
    // spelled: the shape of a managed workspace is not proof, and a repair
    // must never turn a credential folder into a working folder.
    const home = mkdtempSync(join(tmpdir(), "botfleet-home-"));
    const previousHome = process.env.HOME;
    process.env.HOME = home;
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const credentials = join(home, ".ssh");
    mkdirSync(join(credentials, "workspaces"), { recursive: true });
    writeLegacyMapping([credentials]);
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    const pinned = join(credentials, "workspaces", bot.id);
    try {
      store.pinTaskCwd(bot.id, task.threadId, pinned);
      rmSync(pinned, { recursive: true, force: true });
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(pinned);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(pinned);
    } finally {
      if (previousHome === undefined) delete process.env.HOME;
      else process.env.HOME = previousHome;
      rmSync(home, { recursive: true, force: true });
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin when the destination is only a link to the canonical workspace", () => {
    // The destination must BE the canonical workspace. A link that points
    // at it says nothing about where the work would really run.
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    writeLegacyMapping([legacyRoot()]);
    const gone = join(legacyRoot(), "workspaces", bot.id);
    mkdirSync(gone, { recursive: true });
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    const viaLink = join(tmpdir(), `botfleet-workspace-link-${bot.id}`);
    rmSync(viaLink, { force: true });
    symlinkSync(canonical, viaLink);
    try {
      store.pinTaskCwd(bot.id, task.threadId, gone);
      rmSync(gone, { recursive: true, force: true });
      expect(store.pinTaskCwd(bot.id, task.threadId, viaLink)).toBe(gone);
      expect(store.taskByThread(bot.id, task.threadId)?.cwd).toBe(gone);
    } finally {
      rmSync(viaLink, { force: true });
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin when the destination is not the canonical workspace of the bot", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    writeLegacyMapping([legacyRoot()]);
    const gone = join(legacyRoot(), "workspaces", bot.id);
    const arbitrary = mkdtempSync(join(tmpdir(), "botfleet-arbitrary-folder-"));
    try {
      store.pinTaskCwd(bot.id, task.threadId, gone);
      // An arbitrary existing folder is not the canonical workspace of this
      // bot, so the work is not moved there.
      expect(store.pinTaskCwd(bot.id, task.threadId, arbitrary)).toBe(gone);
    } finally {
      rmSync(arbitrary, { recursive: true, force: true });
    }
  });

  it("keeps a pin that belongs to another bot", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const other = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    writeLegacyMapping([legacyRoot()]);
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    try {
      const otherWorkspace = join(legacyRoot(), "workspaces", other.id);
      store.pinTaskCwd(bot.id, task.threadId, otherWorkspace);
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(otherWorkspace);
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a pin for a task with a live provider session, even when its folder is gone", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    writeLegacyMapping([legacyRoot()]);
    const gone = join(legacyRoot(), "workspaces", bot.id);
    mkdirSync(gone, { recursive: true });
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    try {
      store.pinTaskCwd(bot.id, task.threadId, gone);
      // A live provider session keys to the folder it started in: moving
      // the pin would lose it, so the repair must not fire for this task.
      store.setResumeCursor(bot.id, "claude", { session: "s-1" }, task.threadId);
      rmSync(gone, { recursive: true, force: true });
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(gone);
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });

  it("keeps a group-pinned folder", () => {
    store = new Store(selection);
    const bot = store.createBot();
    const task = store.createTask(bot.id, "Active")!;
    const canonical = workspaceDir(bot.id);
    mkdirSync(canonical, { recursive: true });
    try {
      store.pinTaskCwd(bot.id, task.threadId, join(tmpdir(), "botfleet-groups", "group-1"));
      expect(store.pinTaskCwd(bot.id, task.threadId, canonical)).toBe(
        join(tmpdir(), "botfleet-groups", "group-1"),
      );
    } finally {
      rmSync(canonical, { recursive: true, force: true });
    }
  });
});

describe("isManagedBotWorkspace", () => {
  it("accepts a workspace folder under a root this host is known to have used", () => {
    const roots = ["/srv/botfleet/data", "/srv/old-install/botfleet/data"];
    expect(isManagedBotWorkspace("/srv/botfleet/data/workspaces/bot-1", "bot-1", roots)).toBe(true);
    expect(isManagedBotWorkspace("/srv/old-install/botfleet/data/workspaces/bot-1", "bot-1", roots)).toBe(true);
  });

  it("refuses a lookalike, another bot's folder, and another host's root", () => {
    const roots = ["/srv/botfleet/data"];
    expect(isManagedBotWorkspace("/home/operator/project/workspaces/bot-1", "bot-1", roots)).toBe(false);
    expect(isManagedBotWorkspace("/Users/example/.botfleet/workspaces/bot-1", "bot-1", roots)).toBe(false);
    expect(isManagedBotWorkspace("/srv/botfleet/data/workspaces/bot-2", "bot-1", roots)).toBe(false);
    expect(isManagedBotWorkspace("/srv/botfleet/data/groups/group-1", "bot-1", roots)).toBe(false);
  });

  it("refuses a folder that only shares a suffix with a managed workspace, and a relative path", () => {
    const roots = ["/mnt/fleet-extra/apps/botfleet-server/data"];
    // `dataworkspaces` ends in the managed suffix but is not under the root.
    expect(
      isManagedBotWorkspace("/mnt/fleet-extra/apps/botfleet-server/dataworkspaces/bot-1", "bot-1", roots),
    ).toBe(false);
    // A relative pin is ambiguous: it must never be resolved against the
    // folder this process happens to run from.
    expect(isManagedBotWorkspace("workspaces/bot-1", "bot-1", roots)).toBe(false);
  });
});

describe("knownDataRoots", () => {
  beforeEach(() => {
    rmSync(DATA_DIR, { recursive: true, force: true });
  });

  afterEach(() => {
    rmSync(DATA_DIR, { recursive: true, force: true });
  });

  it("names the live root, and the former roots the mapping records", () => {
    writeLegacyMapping(["/srv/old-install/botfleet/data"]);
    const roots = knownDataRoots();
    expect(roots).toContain(resolve("/srv/old-install/botfleet/data"));
    expect(roots).toContain(resolve(DATA_DIR));
  });

  it("names the app's own legacy home data dirs even when no mapping was written", () => {
    const roots = knownDataRoots();
    expect(roots).toContain(resolve(DATA_DIR));
    expect(roots).toContain(join(homedir(), ".openmausbot"));
    expect(roots).toContain(join(homedir(), ".opengrokbot"));
    expect(roots).toHaveLength(3);
  });

  it("records no former root from a mapping that is not a list of strings", () => {
    mkdirSync(DATA_DIR, { recursive: true });
    writeFileSync(join(DATA_DIR, "legacy-data-roots.json"), JSON.stringify([42]), "utf8");
    expect(knownDataRoots()).toHaveLength(3);
  });
});
