// checkpoints.ts contract, exercised against REAL git in mkdtemp folders:
// snapshots are commits in a shadow repo (idempotent when nothing changed),
// restore moves the work tree back without moving HEAD (so a restore can be
// undone), excluded/ignored files are neither snapshotted nor deleted, a
// user's own git repo in the folder is never touched, and dangerous folders
// (home) are refused outright.
import { execFileSync } from "node:child_process";
import {
  chmodSync, closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readdirSync, readFileSync, readSync, rmSync,
  statSync, symlinkSync, truncateSync, writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { afterAll, describe, expect, it, vi } from "vitest";

import { CHECKPOINTS_DIR, checkpointsEnabled, listCheckpoints, refusalReason, restore, snapshot } from "./checkpoints.ts";
import { removeTempDir } from "./testing/cleanup.ts";
import { runningAsRoot, titledForPrivilege } from "./testing/privilege.ts";

// The Vitest setup resolves CHECKPOINTS_DIR inside its throwaway home.
const scratchDirs: string[] = [];
afterAll(async () => {
  for (const dir of scratchDirs) await removeTempDir(dir);
});

let seq = 0;
function workspace() {
  const cwd = mkdtempSync(join(tmpdir(), "omb-ckpt-ws-"));
  scratchDirs.push(cwd);
  seq += 1;
  return { bot: `ckpt-test-bot-${seq}`, cwd };
}

function shadowDirectory(bot: string): string {
  const parent = join(CHECKPOINTS_DIR, bot);
  return join(parent, readdirSync(parent)[0]!);
}

// Exact threshold coverage without allocating a large data buffer.
const OVERSIZED_BYTES = 100_000_001;
function writeSparseFile(path: string) {
  writeFileSync(path, "keep");
  truncateSync(path, OVERSIZED_BYTES);
}

function expectSparseFile(path: string) {
  expect(statSync(path).size).toBe(OVERSIZED_BYTES);
  const contents = Buffer.alloc(4);
  const file = openSync(path, "r");
  try {
    expect(readSync(file, contents, 0, contents.length, 0)).toBe(contents.length);
  } finally {
    closeSync(file);
  }
  expect(contents.toString()).toBe("keep");
}

/** The user's own git, as the user would run it — no shadow env involved. */
function userGit(cwd: string, ...args: string[]): string {
  return execFileSync("git", args, {
    cwd,
    encoding: "utf8",
    env: {
      ...process.env,
      GIT_CONFIG_GLOBAL: "/dev/null",
      GIT_CONFIG_SYSTEM: "/dev/null",
      GIT_AUTHOR_NAME: "User",
      GIT_AUTHOR_EMAIL: "user@example.com",
      GIT_COMMITTER_NAME: "User",
      GIT_COMMITTER_EMAIL: "user@example.com",
    },
  });
}

describe("snapshot", () => {
  it("creates a checkpoint commit and is idempotent while nothing changes", async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    const before = Date.now();
    const first = await snapshot(bot, cwd, "turn 11111111");
    expect(first).toMatch(/^[0-9a-f]{40}$/);

    // unchanged folder → same hash, no second commit
    const again = await snapshot(bot, cwd, "turn 22222222");
    expect(again).toBe(first);
    const unchanged = await listCheckpoints(bot, cwd);
    expect(unchanged).toHaveLength(1);
    expect(unchanged[0]).toMatchObject({ hash: first, label: "turn 11111111" });
    expect(unchanged[0]!.at).toBeGreaterThanOrEqual(before - 2000);
    expect(unchanged[0]!.at).toBeLessThanOrEqual(Date.now() + 2000);

    // a real change → a new checkpoint, newest first
    writeFileSync(join(cwd, "a.txt"), "two");
    const second = await snapshot(bot, cwd, "turn 33333333");
    expect(second).toMatch(/^[0-9a-f]{40}$/);
    expect(second).not.toBe(first);
    const list = await listCheckpoints(bot, cwd);
    expect(list.map((c) => c.label)).toEqual(["turn 33333333", "turn 11111111"]);
  });

  it("never touches the user's folder itself (no .git appears in cwd)", async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    await snapshot(bot, cwd, "turn 1");
    expect(existsSync(join(cwd, ".git"))).toBe(false);
  });

  it("serializes concurrent snapshots instead of corrupting the shadow index", async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    const hashes = await Promise.all([
      snapshot(bot, cwd, "turn a"),
      snapshot(bot, cwd, "turn b"),
      snapshot(bot, cwd, "turn c"),
    ]);
    for (const hash of hashes) expect(hash).toMatch(/^[0-9a-f]{40}$/);
    // all three saw the same unchanged tree → all landed on one commit
    expect(new Set(hashes).size).toBe(1);
  });

  it("omits several large files by their literal names and keeps snapshotting other changes", async () => {
    const { bot, cwd } = workspace();
    const name = process.platform === "win32" ? "download[1].bin" : "download[1]\npart.bin";
    const download = join(cwd, name);
    const anotherDownload = join(cwd, "second[2].bin");
    const anotherOrdinary = join(cwd, "second2.bin");
    writeFileSync(join(cwd, name.replace("[1]", "1")), "first");
    const first = await snapshot(bot, cwd, "before download");

    writeSparseFile(download);
    writeSparseFile(anotherDownload);
    expect(await snapshot(bot, cwd, "only the downloads changed")).toBe(first);
    writeFileSync(join(cwd, name.replace("[1]", "1")), "second");
    writeFileSync(anotherOrdinary, "ordinary untracked file");
    expect(await snapshot(bot, cwd, "an ordinary file changed")).not.toBe(first);
    expect((await listCheckpoints(bot, cwd)).map((item) => item.label)).toEqual([
      "an ordinary file changed", "before download",
    ]);
    expectSparseFile(download);
    expectSparseFile(anotherDownload);
    const shadowGit = join(shadowDirectory(bot), ".git");
    expect(userGit(cwd, "--git-dir", shadowGit, "show", "HEAD:second2.bin")).toBe("ordinary untracked file");
  });

  it.skipIf(process.platform === "win32" || runningAsRoot())(
    titledForPrivilege("snapshots and restores without creating a pathspec file in the shadow directory"),
    async () => {
      const { bot, cwd } = workspace();
      const draft = join(cwd, "draft.txt");
      writeFileSync(draft, "before");
      const target = (await snapshot(bot, cwd, "before work"))!;
      const shadow = shadowDirectory(bot);
      writeSparseFile(join(cwd, "large.bin"));
      writeFileSync(draft, "after");

      // Git can still update its own .git directory and the existing config
      // files are writable.
      // The parent cannot hold a new temporary pathspec file.
      chmodSync(shadow, 0o500);
      try {
        expect(await snapshot(bot, cwd, "changed")).not.toBeNull();
        expect(await restore(bot, cwd, target)).toEqual({ ok: true });
        expect(readFileSync(draft, "utf8")).toBe("before");
        expectSparseFile(join(cwd, "large.bin"));
      } finally {
        chmodSync(shadow, 0o700);
      }
    },
  );

  it.skipIf(process.platform === "win32")("does not stage or commit a partial inventory", async () => {
    const { bot, cwd } = workspace();
    const file = join(cwd, "draft.txt");
    writeFileSync(file, "before");
    const first = (await snapshot(bot, cwd, "before work"))!;
    const shadowGit = join(shadowDirectory(bot), ".git");
    writeFileSync(file, "after");
    writeSparseFile(join(cwd, "large.bin"));

    const shimDir = mkdtempSync(join(tmpdir(), "omb-ckpt-git-"));
    scratchDirs.push(shimDir);
    const git = execFileSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" }).trim();
    writeFileSync(join(shimDir, "git"), `#!/bin/sh
if [ "$1" = ls-files ] && [ "$2" = --others ] && [ "$3" = --exclude-standard ]; then
  printf 'large.bin\\0'
  exit 1
fi
exec "$BF_CHECKPOINT_TEST_GIT" "$@"
`, { mode: 0o700 });
    vi.stubEnv("BF_CHECKPOINT_TEST_GIT", git);
    vi.stubEnv("PATH", `${shimDir}${delimiter}${process.env.PATH ?? ""}`);
    try {
      expect(await snapshot(bot, cwd, "interrupted inventory")).toBeNull();
    } finally {
      vi.unstubAllEnvs();
    }

    expect(userGit(cwd, "--git-dir", shadowGit, "rev-parse", "HEAD").trim()).toBe(first);
    expect(userGit(cwd, "--git-dir", shadowGit, "diff", "--cached", "--name-only")).toBe("");
    expect(readFileSync(file, "utf8")).toBe("after");
    expectSparseFile(join(cwd, "large.bin"));
  });
});

describe("restore", () => {
  it("rolls modified and newly created files back to the checkpoint, and can undo the rollback", async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    const checkpoint = await snapshot(bot, cwd, "turn 1");
    expect(checkpoint).not.toBeNull();

    // the "turn" edits a file and creates a brand-new untracked one
    writeFileSync(join(cwd, "a.txt"), "two");
    writeFileSync(join(cwd, "b.txt"), "made by the turn");

    const result = await restore(bot, cwd, checkpoint!);
    expect(result).toEqual({ ok: true });
    expect(readFileSync(join(cwd, "a.txt"), "utf8")).toBe("one");
    expect(existsSync(join(cwd, "b.txt"))).toBe(false);

    // the pre-restore state became a checkpoint itself ("before restore"),
    // because HEAD never moved — so the restore is undoable
    const list = await listCheckpoints(bot, cwd);
    const safety = list.find((c) => c.label === "before restore");
    expect(safety).toBeDefined();
    expect(list.some((c) => c.label === `restored ${checkpoint!.slice(0, 8)}`)).toBe(true);
    const undo = await restore(bot, cwd, safety!.hash);
    expect(undo).toEqual({ ok: true });
    expect(readFileSync(join(cwd, "a.txt"), "utf8")).toBe("two");
    expect(readFileSync(join(cwd, "b.txt"), "utf8")).toBe("made by the turn");
  });

  it("leaves excluded and gitignored files alone in both directions", async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    writeFileSync(join(cwd, ".gitignore"), "secret.txt\n");
    writeFileSync(join(cwd, "secret.txt"), "user-ignored, not checkpointed");
    mkdirSync(join(cwd, "node_modules"));
    writeFileSync(join(cwd, "node_modules", "x.txt"), "installed dependency");
    writeFileSync(join(cwd, ".env"), "API_KEY=hunter2");
    writeFileSync(join(cwd, "run.log"), "log line");
    const checkpoint = await snapshot(bot, cwd, "turn 1");

    writeFileSync(join(cwd, "a.txt"), "two");
    writeFileSync(join(cwd, "node_modules", "x.txt"), "changed by npm install");
    const result = await restore(bot, cwd, checkpoint!);
    expect(result).toEqual({ ok: true });

    expect(readFileSync(join(cwd, "a.txt"), "utf8")).toBe("one");
    // Excluded files stay outside both the safety point and the checkout.
    expect(readFileSync(join(cwd, "node_modules", "x.txt"), "utf8")).toBe("changed by npm install");
    expect(readFileSync(join(cwd, ".env"), "utf8")).toBe("API_KEY=hunter2");
    expect(readFileSync(join(cwd, "secret.txt"), "utf8")).toBe("user-ignored, not checkpointed");
    expect(existsSync(join(cwd, "run.log"))).toBe(true);
  });

  // The fixture is a directory the bot may not write to, and root writes to
  // every directory, so the refusal this case needs never happens as root.
  it.skipIf(process.platform === "win32" || runningAsRoot())(titledForPrivilege("refuses to restore when the safety checkpoint misses a path"), async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    const checkpoint = await snapshot(bot, cwd, "turn 1");

    // Neither the index nor the work tree may change after the failed add.
    const locked = join(cwd, "locked.txt");
    writeFileSync(locked, "unreadable");
    chmodSync(locked, 0o000);
    writeFileSync(join(cwd, "a.txt"), "two");

    const result = await restore(bot, cwd, checkpoint!);
    expect(result).toEqual({
      ok: false,
      error: "restore stopped because some current files could not be added to the safety checkpoint",
    });
    expect(readFileSync(join(cwd, "a.txt"), "utf8")).toBe("two");
    expect(existsSync(locked)).toBe(true);
    const shadowGit = join(shadowDirectory(bot), ".git");
    expect(userGit(cwd, "--git-dir", shadowGit, "rev-parse", "HEAD").trim()).toBe(checkpoint);
    expect(userGit(cwd, "--git-dir", shadowGit, "diff", "--cached", "--name-only")).toBe("");
  });

  it("refuses garbage hashes and the empty base marker", async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    await snapshot(bot, cwd, "turn 1");
    const bogus = await restore(bot, cwd, "0123456789abcdef0123456789abcdef01234567");
    expect(bogus.ok).toBe(false);
    const revspec = await restore(bot, cwd, "HEAD~1");
    expect(revspec.ok).toBe(false);
    // the folder is intact either way
    expect(readFileSync(join(cwd, "a.txt"), "utf8")).toBe("one");
  });

  it("rolls back and undoes captured changes while keeping an uncaptured download", async () => {
    const { bot, cwd } = workspace();
    const draft = join(cwd, "draft.txt");
    const generated = join(cwd, "generated.txt");
    const download = join(cwd, "download.bin");
    writeFileSync(draft, "before");
    const checkpoint = (await snapshot(bot, cwd, "before work"))!;
    writeFileSync(draft, "after");
    writeFileSync(generated, "keep in the safety point");
    writeSparseFile(download);

    expect(await restore(bot, cwd, checkpoint)).toEqual({ ok: true });
    expect(readFileSync(draft, "utf8")).toBe("before");
    expect(existsSync(generated)).toBe(false);
    expectSparseFile(download);
    const safety = (await listCheckpoints(bot, cwd)).find((point) => point.label === "before restore")!;
    expect(await restore(bot, cwd, safety.hash)).toEqual({ ok: true });
    expect(readFileSync(draft, "utf8")).toBe("after");
    expect(readFileSync(generated, "utf8")).toBe("keep in the safety point");
    expectSparseFile(download);
  });

  it.each([
    ["the same path", "download.bin", "download.bin"],
    ["an obstructing ancestor", "download/old.txt", "download"],
    ["an obstructing descendant", "download", "download/new.bin"],
  ])("refuses restore before editing when a skipped download is %s", async (_label, targetPath, downloadPath) => {
    const { bot, cwd } = workspace();
    const draft = join(cwd, "draft.txt");
    writeFileSync(draft, "before");
    const old = join(cwd, targetPath);
    mkdirSync(dirname(old), { recursive: true });
    writeFileSync(old, "old data");
    const target = (await snapshot(bot, cwd, "before work"))!;
    rmSync(join(cwd, targetPath.split("/")[0]!), { recursive: true });
    await snapshot(bot, cwd, "old path removed");
    const download = join(cwd, downloadPath);
    mkdirSync(dirname(download), { recursive: true });
    writeSparseFile(download);
    writeFileSync(draft, "after");

    expect(await restore(bot, cwd, target)).toMatchObject({ ok: false });
    expect(readFileSync(draft, "utf8")).toBe("after");
    expectSparseFile(download);
    expect(await checkpointsEnabled(bot, cwd)).toBe(true);
  });

  it.each([
    ["the same path", "private.txt", "private.txt"],
    ["an obstructing ancestor", "private/old.txt", "private"],
    ["an obstructing descendant", "private", "private/hidden.txt"],
  ])("refuses restore before editing when an ignored replacement is %s", async (_label, targetPath, privatePath) => {
    const { bot, cwd } = workspace();
    const draft = join(cwd, "draft.txt");
    const ignore = join(cwd, ".gitignore");
    const old = join(cwd, targetPath);
    const privateFile = join(cwd, privatePath);
    writeFileSync(draft, "before");
    mkdirSync(dirname(old), { recursive: true });
    writeFileSync(old, "former tracked copy");
    const target = (await snapshot(bot, cwd, "before work"))!;
    rmSync(join(cwd, targetPath.split("/")[0]!), { recursive: true });
    await snapshot(bot, cwd, "file removed");
    mkdirSync(dirname(privateFile), { recursive: true });
    writeFileSync(ignore, `/${privatePath}\n`);
    writeFileSync(privateFile, "ignored replacement");
    writeFileSync(draft, "after");

    expect(await restore(bot, cwd, target)).toEqual({
      ok: false,
      error: "restore stopped because ignored files would be overwritten",
    });
    expect(readFileSync(draft, "utf8")).toBe("after");
    expect(readFileSync(privateFile, "utf8")).toBe("ignored replacement");
    expect(readFileSync(ignore, "utf8")).toBe(`/${privatePath}\n`);
  });

  it("continues tracking an existing file after it exceeds the new-file limit", async () => {
    const { bot, cwd } = workspace();
    const file = join(cwd, "tracked.bin");
    writeFileSync(file, "keep");
    const before = (await snapshot(bot, cwd, "small"))!;
    truncateSync(file, OVERSIZED_BYTES);
    const after = await snapshot(bot, cwd, "large");
    expect(after).toMatch(/^[a-f0-9]{40}$/);
    expect(after).not.toBe(before);
    expect(await restore(bot, cwd, before)).toEqual({ ok: true });
    expect(readFileSync(file, "utf8")).toBe("keep");
  });
});

describe("nested and user-owned git repos", () => {
  it("accepts a nested git repo as a gitlink and stays idempotent while it churns", async () => {
    const { bot, cwd } = workspace();
    writeFileSync(join(cwd, "a.txt"), "one");
    const nested = join(cwd, "lib");
    mkdirSync(nested);
    userGit(nested, "init");
    writeFileSync(join(nested, "inner.txt"), "inner");
    userGit(nested, "add", "-A");
    userGit(nested, "commit", "-m", "inner commit");
    const nestedHead = userGit(nested, "rev-parse", "HEAD").trim();

    const first = await snapshot(bot, cwd, "turn 1");
    expect(first).toMatch(/^[0-9a-f]{40}$/);
    // dirty nested work tree (tracked file modified, nested HEAD unmoved)
    // must not force a new outer checkpoint every turn
    writeFileSync(join(nested, "inner.txt"), "inner edited, uncommitted");
    const second = await snapshot(bot, cwd, "turn 2");
    expect(second).toBe(first);
    // A restore of ordinary files leaves the nested repository untouched.
    writeFileSync(join(cwd, "a.txt"), "two");
    expect(await restore(bot, cwd, first!)).toEqual({ ok: true });
    expect(readFileSync(join(cwd, "a.txt"), "utf8")).toBe("one");
    expect(readFileSync(join(nested, "inner.txt"), "utf8")).toBe("inner edited, uncommitted");
    expect(userGit(nested, "rev-parse", "HEAD").trim()).toBe(nestedHead);
  });

  it("never touches the user's own repo when the workspace IS one", async () => {
    const { bot, cwd } = workspace();
    userGit(cwd, "init");
    writeFileSync(join(cwd, "a.txt"), "one");
    userGit(cwd, "add", "-A");
    userGit(cwd, "commit", "-m", "user's own commit");
    const userHead = userGit(cwd, "rev-parse", "HEAD").trim();

    const checkpoint = await snapshot(bot, cwd, "turn 1");
    expect(checkpoint).toMatch(/^[0-9a-f]{40}$/);
    writeFileSync(join(cwd, "a.txt"), "two");
    await snapshot(bot, cwd, "turn 2");
    expect((await restore(bot, cwd, checkpoint!)).ok).toBe(true);
    expect(readFileSync(join(cwd, "a.txt"), "utf8")).toBe("one");

    // the user's repository: HEAD unmoved, log intact, status clean (a.txt
    // is back at the committed content), reflog free of checkpoint commits
    expect(userGit(cwd, "rev-parse", "HEAD").trim()).toBe(userHead);
    expect(userGit(cwd, "log", "--format=%s").trim()).toBe("user's own commit");
    expect(userGit(cwd, "status", "--porcelain").trim()).toBe("");
  });
});

describe("refusals", () => {
  it("refuses the home folder, protected folders, and missing paths", async () => {
    const { bot } = workspace();
    expect(refusalReason(homedir())).not.toBeNull();
    expect(refusalReason("/")).not.toBeNull();
    expect(refusalReason(join(homedir(), "Documents"))).not.toBeNull();
    expect(refusalReason(join(tmpdir(), "omb-ckpt-definitely-missing-xyz"))).not.toBeNull();
    expect(refusalReason("relative/path")).not.toBeNull();

    expect(await snapshot(bot, homedir(), "turn 1")).toBeNull();
    expect(await checkpointsEnabled(bot, homedir())).toBe(false);
    const result = await restore(bot, homedir(), "0123456789abcdef0123456789abcdef01234567");
    expect(result.ok).toBe(false);
    // refusal is a per-folder condition, not a failure: the bot is still
    // enabled in a legitimate folder afterwards
    const { cwd } = workspace();
    expect(await checkpointsEnabled(bot, cwd)).toBe(true);
  });

  it("refuses a symlink that resolves to the home folder", async () => {
    const { bot, cwd } = workspace();
    const linkedHome = join(cwd, "linked-home");
    symlinkSync(homedir(), linkedHome, process.platform === "win32" ? "junction" : "dir");

    expect(refusalReason(linkedHome)).toBe("checkpoints are not taken in the home folder");
    expect(await snapshot(bot, linkedHome, "turn 1")).toBeNull();
    expect(await checkpointsEnabled(bot, linkedHome)).toBe(false);
  });

  it("lists nothing (and creates nothing) for a folder never snapshotted", async () => {
    const { bot, cwd } = workspace();
    expect(await listCheckpoints(bot, cwd)).toEqual([]);
    const shadow = join(CHECKPOINTS_DIR, bot);
    expect(existsSync(shadow)).toBe(false);
  });
});
