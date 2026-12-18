// Per-turn workspace checkpoints: a shadow git repository per bot+folder.
//
// Before a turn's engine can touch files, the working folder is snapshotted
// into a shadow repo at DATA_DIR/checkpoints/<botId>/<sha256(cwd)[..16]>/.git.
// The user's own .git (if the folder is a repository) is never read, written,
// or locked: every git call runs with GIT_DIR pointing at the shadow repo and
// GIT_WORK_TREE pointing at the folder, so the shadow index is the only index
// involved — and git always skips directories named .git when walking a work
// tree, so the user's repository internals are invisible to the snapshot.
//
// Restore commits a safety point, then checks out the two-tree difference
// while HEAD stays put, so the state that was replaced can itself be restored.
// Untracked files outside the safety point stay put.
// If one would be overwritten, the restore is refused.
//
// Failure policy: checkpointing is best-effort convenience, never load-bearing.
// Any git failure disables the feature for that bot for the rest of the
// session and logs — nothing here ever throws into the turn path.
//
// Adapted from the checkpoint designs of Cline, Roo-Code, and Gemini CLI
// (all Apache-2.0): the per-call GIT_DIR/GIT_WORK_TREE/GIT_CONFIG_* env
// override and restore shape follow Gemini CLI's gitService, the sanitized
// GIT_* env list and the exclude categories follow Roo-Code's checkpoint
// service, and the snapshot-before-every-turn cadence follows Cline.
import { execFile, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, realpathSync, statSync, writeFileSync } from "node:fs";
import { lstat } from "node:fs/promises";
import { homedir } from "node:os";
import { isAbsolute, join, parse, resolve, sep } from "node:path";

import { DATA_DIR } from "./config.ts";

export const CHECKPOINTS_DIR = join(DATA_DIR, "checkpoints");

export type Checkpoint = { hash: string; at: number; label: string };
export type RestoreResult = { ok: true } | { ok: false; error: string };

/** Full sha1 hex only. The API hands out full hashes; accepting anything
 * looser would let arbitrary revspecs ("HEAD~3", "main@{u}") reach git. */
const COMMIT_HASH = /^[0-9a-f]{40}$/;

// What a checkpoint deliberately does not carry. Restore leaves these
// untracked files alone and refuses to overwrite them. Categories follow
// Roo-Code's checkpoint excludes: VCS internals, dependency trees, build
// output, caches, logs, secrets, media, archives, databases, model weights.
const EXCLUDES = `# BotFleet checkpoint excludes — never snapshotted, never removed by restore
.git/
.svn/
.hg/
node_modules/
bower_components/
.pnpm-store/
.venv/
venv/
.direnv/
__pycache__/
.pytest_cache/
.mypy_cache/
.ruff_cache/
.tox/
.gradle/
Pods/
dist/
build/
out/
.next/
.nuxt/
.output/
.svelte-kit/
target/
coverage/
.cache/
.parcel-cache/
.turbo/
.vite/
.terraform/
*.log
logs/
*.tmp
*.swp
.DS_Store
Thumbs.db
*.env*
.env
.env.*
*.pem
*.key
*.jpg
*.jpeg
*.png
*.gif
*.bmp
*.tiff
*.webp
*.ico
*.icns
*.psd
*.mp3
*.wav
*.flac
*.ogg
*.mp4
*.mov
*.avi
*.mkv
*.webm
*.zip
*.tar
*.gz
*.tgz
*.bz2
*.xz
*.7z
*.rar
*.jar
*.iso
*.dmg
*.sqlite
*.sqlite3
*.db
*.parquet
*.onnx
*.safetensors
*.gguf
`;

// gpgsign off: the user's global config may demand signing, and a shadow
// commit must never block on a passphrase prompt. gc off: background gc in
// a repo we treat as disposable only risks lock contention with snapshots.
const GITCONFIG = "[commit]\n\tgpgsign = false\n[core]\n\tautocrlf = false\n[gc]\n\tauto = 0\n";

// Skip new regular files over 100 MB (decimal), before Git hashes any contents.
// Files already tracked in the shadow index retain normal Git behavior.
const MAX_UNTRACKED_FILE_BYTES = 100_000_000;

/** One failed git call disables checkpoints for that bot until restart —
 * a broken shadow repo must cost the user one log line, not a failed turn. */
const disabledBots = new Set<string>();

function disable(botId: string, message: string): void {
  disabledBots.add(botId);
  console.warn(`workspace checkpoints disabled for bot ${botId} this session: ${message}`);
}

// probed once: either the system has a usable git or checkpoints stay off
let gitProbe: Promise<boolean> | null = null;
function gitAvailable(): Promise<boolean> {
  gitProbe ??= new Promise((resolveProbe) => {
    execFile("git", ["--version"], { windowsHide: true }, (err) => resolveProbe(!err));
  });
  return gitProbe;
}

/** Folders a checkpoint must never be taken in: missing paths, the sprawling
 * personal folders (home, Desktop, Documents, Downloads), and the filesystem
 * root — snapshotting those would trawl unbounded personal data into a repo. */
export function refusalReason(cwd: string): string | null {
  if (!isAbsolute(cwd)) return "the working folder must be an absolute path";
  const requested = resolve(cwd);
  let stat;
  let dir: string;
  try {
    stat = statSync(requested);
    dir = realpathSync(requested);
  } catch {
    return "the working folder does not exist";
  }
  if (!stat.isDirectory()) return "the working folder is not a folder";
  // Compare canonical paths too: otherwise /tmp/home-link -> $HOME bypasses
  // the refusal while git still follows the symlink into the protected tree.
  if (dir === parse(dir).root) return "checkpoints are not taken at the filesystem root";
  const requestedHome = resolve(homedir());
  const home = existsSync(requestedHome) ? realpathSync(requestedHome) : requestedHome;
  if (requested === requestedHome || dir === home) return "checkpoints are not taken in the home folder";
  for (const name of ["Desktop", "Documents", "Downloads"]) {
    const requestedProtected = join(requestedHome, name);
    const protectedDir = existsSync(requestedProtected) ? realpathSync(requestedProtected) : requestedProtected;
    if (requested === requestedProtected || dir === protectedDir) {
      return `checkpoints are not taken in the ${name} folder`;
    }
  }
  return null;
}

function shadowDir(botId: string, cwd: string): string {
  const key = createHash("sha256").update(resolve(cwd)).digest("hex").slice(0, 16);
  return join(CHECKPOINTS_DIR, botId, key);
}

function gitEnv(shadow: string, cwd: string): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...process.env };
  // Git has several redirection/config environment variables beyond the
  // common GIT_DIR set (for example GIT_COMMON_DIR and GIT_CONFIG_KEY_*).
  // None are needed by a local shadow repo, so clear the complete namespace
  // before installing the small, explicit environment below.
  for (const name of Object.keys(env)) {
    if (name.startsWith("GIT_")) delete env[name];
  }
  env.GIT_DIR = join(shadow, ".git");
  env.GIT_WORK_TREE = resolve(cwd);
  env.GIT_CONFIG_GLOBAL = join(shadow, "gitconfig");
  env.GIT_CONFIG_SYSTEM = join(shadow, "gitconfig_empty");
  env.GIT_AUTHOR_NAME = "BotFleet Checkpoint";
  env.GIT_AUTHOR_EMAIL = "checkpoint@botfleet.local";
  env.GIT_COMMITTER_NAME = "BotFleet Checkpoint";
  env.GIT_COMMITTER_EMAIL = "checkpoint@botfleet.local";
  return env;
}

/** Run one git command against the shadow repo. cwd is the WORK TREE — the
 * "." pathspec in add/restore resolves relative to it. A hung git (index
 * lock, dead network filesystem) would otherwise jam the per-repo queue for
 * the whole session, so every call carries a hard timeout. */
function runGit(args: string[], cwd: string, env: NodeJS.ProcessEnv): Promise<string> {
  return new Promise((resolvePromise, rejectPromise) => {
    execFile(
      "git",
      args,
      { cwd, env, windowsHide: true, encoding: "utf8", timeout: 120_000, maxBuffer: 16 * 1024 * 1024 },
      (err, stdout, stderr) => {
        if (err) rejectPromise(new Error(`git ${args[0]}: ${(stderr || err.message).trim().slice(0, 400)}`));
        else resolvePromise(stdout);
      },
    );
  });
}

/** `git diff --cached --quiet`: is there anything staged beyond HEAD? Used
 * instead of `status --porcelain` emptiness on purpose — a nested repo with
 * a dirty work tree shows up in status forever while staging nothing, which
 * would either commit empty churn every turn or fail the commit outright. */
function hasStagedChanges(cwd: string, env: NodeJS.ProcessEnv): Promise<boolean> {
  return new Promise((resolvePromise, rejectPromise) => {
    execFile(
      "git",
      ["diff", "--cached", "--quiet", "--ignore-submodules=dirty"],
      { cwd, env, windowsHide: true, encoding: "utf8", timeout: 120_000, maxBuffer: 16 * 1024 * 1024 },
      (err, _stdout, stderr) => {
        if (err === null) resolvePromise(false);
        else if (err.code === 1) resolvePromise(true);
        else rejectPromise(new Error(`git diff: ${(stderr || err.message).trim().slice(0, 400)}`));
      },
    );
  });
}

// One operation at a time per shadow repo: snapshots and restores against the
// same folder queue behind each other (git's index lock would fail the loser
// anyway — this turns a crash into a wait). The stored tail never rejects, so
// one failed operation can't poison the queue.
const chains = new Map<string, Promise<void>>();
function serialize<T>(key: string, fn: () => Promise<T>): Promise<T> {
  const tail = chains.get(key) ?? Promise.resolve();
  const run = tail.then(fn);
  chains.set(
    key,
    run.then(
      () => undefined,
      () => undefined,
    ),
  );
  return run;
}

/** Create the shadow repo on first use; self-heal its config files on every
 * use (they are tiny, and rewriting them lets exclude-list updates reach
 * shadows that already exist). The base commit is an EMPTY marker so HEAD
 * always resolves — it is filtered from listings and refused as a restore
 * target, because "restore to empty" on a user's own project folder would
 * delete their files. */
async function ensureShadow(cwd: string, env: NodeJS.ProcessEnv, shadow: string): Promise<void> {
  mkdirSync(shadow, { recursive: true, mode: 0o700 });
  writeFileSync(join(shadow, "gitconfig"), GITCONFIG, { mode: 0o600 });
  writeFileSync(join(shadow, "gitconfig_empty"), "", { mode: 0o600 });
  if (!existsSync(join(shadow, ".git", "HEAD"))) {
    // --template= keeps the user's init.templateDir hooks/config out
    await runGit(["init", "--initial-branch=main", "--template="], cwd, env);
  }
  mkdirSync(join(shadow, ".git", "info"), { recursive: true });
  writeFileSync(join(shadow, ".git", "info", "exclude"), EXCLUDES);
  try {
    await runGit(["rev-parse", "--verify", "HEAD"], cwd, env);
  } catch {
    // brand-new repo (or a crash between init and first commit)
    await runGit(["commit", "--no-verify", "--allow-empty", "-m", "checkpoint base"], cwd, env);
  }
}

/** Stream a NUL-delimited Git inventory without decoding or buffering the
 * full listing.
 * File names can include newlines and non-UTF-8 bytes. */
async function* gitPaths(args: string[], cwd: string, env: NodeJS.ProcessEnv, signal?: AbortSignal): AsyncGenerator<Buffer> {
  const git = spawn("git", args, {
    cwd,
    env,
    windowsHide: true,
    timeout: 120_000,
    killSignal: "SIGKILL",
    signal,
    stdio: ["ignore", "pipe", "ignore"],
  });
  const closed = new Promise<number | null>((resolveClose) => {
    git.once("error", () => {});
    git.once("close", resolveClose);
  });
  const stdout: AsyncIterable<Buffer> = git.stdout;
  let pending: Buffer = Buffer.alloc(0);
  try {
    for await (const chunk of stdout) {
      const bytes = pending.length ? Buffer.concat([pending, chunk]) : chunk;
      let start = 0;
      for (let end = bytes.indexOf(0); end !== -1; end = bytes.indexOf(0, start)) {
        yield bytes.subarray(start, end);
        start = end + 1;
      }
      pending = bytes.subarray(start);
    }
    if ((await closed) !== 0 || pending.length) throw new Error(`git ${args[0]} did not return a complete path inventory`);
  } finally {
    if (git.exitCode === null && git.signalCode === null) git.kill("SIGKILL");
    await closed;
  }
}

/** Generate literal excludes without decoding or expanding any path names. */
async function* checkpointPathspec(cwd: string, env: NodeJS.ProcessEnv, signal: AbortSignal): AsyncGenerator<Buffer> {
  const root = Buffer.from(cwd + sep);
  const exclude = Buffer.from(":(top,literal,exclude)");
  const nul = Buffer.from("\0");
  yield Buffer.from(".\0");
  for await (const name of gitPaths(["ls-files", "--others", "--exclude-standard", "-z"], cwd, env, signal)) {
    const info = await lstat(Buffer.concat([root, name])).catch((error: NodeJS.ErrnoException) => {
      if (error.code !== "ENOENT") throw error;
    });
    if (info?.isFile() && info.size > MAX_UNTRACKED_FILE_BYTES) {
      yield Buffer.concat([exclude, name, nul]);
    }
  }
}

async function stageCheckpoint(cwd: string, env: NodeJS.ProcessEnv): Promise<boolean> {
  const git = spawn("git", ["add", "-A", "--no-ignore-errors", "--pathspec-from-file=-", "--pathspec-file-nul"], {
    cwd,
    env,
    windowsHide: true,
    timeout: 120_000,
    killSignal: "SIGKILL",
    stdio: ["pipe", "ignore", "ignore"],
  });
  const closed = new Promise<number | null>((resolveClose) => {
    // Close follows spawn errors as well as an ordinary process exit.
    git.once("error", () => {});
    git.once("close", resolveClose);
  });
  // The write callback handles errors during each write. Also consume a
  // stream error from a child that closes its input between writes.
  git.stdin.on("error", () => {});
  const inventory = new AbortController();
  let inputComplete = false;
  const writePathspec = async () => {
    for await (const chunk of checkpointPathspec(cwd, env, inventory.signal)) {
      inventory.signal.throwIfAborted();
      await new Promise<void>((resolveWrite, rejectWrite) => {
        git.stdin.write(chunk, (error) => {
          if (error) rejectWrite(error);
          else resolveWrite();
        });
      });
    }
    inventory.signal.throwIfAborted();
    inputComplete = true;
    git.stdin.end();
    return closed;
  };
  try {
    const code = await Promise.race([writePathspec(), closed]);
    return inputComplete && code === 0;
  } finally {
    // Git reads the full pathspec through EOF before updating its index.
    // Kill the child after an inventory or pipe failure without sending EOF.
    inventory.abort();
    if (git.exitCode === null && git.signalCode === null) git.kill("SIGKILL");
    await closed;
  }
}

function checkoutPathKey(path: Buffer): string {
  // Match aliases on default macOS and Windows filesystems. Elsewhere,
  // Latin-1 encoding gives every byte its own character for comparison.
  return process.platform === "darwin" || process.platform === "win32"
    ? path.toString("utf8").normalize().toUpperCase()
    : path.toString("latin1");
}

/** Git's checkout protects ordinary untracked files, but may allow an
 * ignored obstruction to be replaced.
 * Check exact paths and both directions of directory/file replacement
 * before letting Git mutate the work tree. */
async function hasIgnoredRestoreConflict(cwd: string, env: NodeJS.ProcessEnv, hash: string): Promise<boolean> {
  const changedPaths = new Set<string>();
  const changedParents = new Set<string>();
  for await (const name of gitPaths(["diff", "--name-only", "--no-renames", "-z", "HEAD", hash], cwd, env)) {
    const path = checkoutPathKey(name);
    changedPaths.add(path);
    for (let slash = path.lastIndexOf("/"); slash > 0; slash = path.lastIndexOf("/", slash - 1)) {
      changedParents.add(path.slice(0, slash));
    }
  }
  if (!changedPaths.size) return false;
  const ignored = ["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"];
  for await (const name of gitPaths(ignored, cwd, env)) {
    const path = checkoutPathKey(name).replace(/\/$/, "");
    if (changedPaths.has(path) || changedParents.has(path)) return true;
    for (let slash = path.lastIndexOf("/"); slash > 0; slash = path.lastIndexOf("/", slash - 1)) {
      if (changedPaths.has(path.slice(0, slash))) return true;
    }
  }
  return false;
}

async function commitIndex(cwd: string, env: NodeJS.ProcessEnv, label: string): Promise<void> {
  if (await hasStagedChanges(cwd, env)) {
    await runGit(["commit", "--no-verify", "-m", label], cwd, env);
  }
}

/** A checkpoint is committed only after Git successfully stages the entire
 * pathspec. Intentional skips are protected by Git's checkout checks. */
async function commitAll(cwd: string, env: NodeJS.ProcessEnv, label: string): Promise<boolean> {
  if (!(await stageCheckpoint(cwd, env))) return false;
  await commitIndex(cwd, env, label);
  return true;
}

/** Snapshot the folder. Returns the checkpoint hash, or null when the
 * feature is off for this bot, git is missing, or the folder is refused.
 * Never throws into the turn path. */
export async function snapshot(botId: string, cwd: string, label: string): Promise<string | null> {
  if (disabledBots.has(botId)) return null;
  if (!(await gitAvailable())) return null;
  if (refusalReason(cwd) !== null) return null;
  try {
    const worktree = realpathSync(resolve(cwd));
    const shadow = shadowDir(botId, worktree);
    return await serialize(shadow, async () => {
      const env = gitEnv(shadow, worktree);
      await ensureShadow(worktree, env, shadow);
      if (!(await commitAll(worktree, env, label))) return null;
      return (await runGit(["rev-parse", "HEAD"], worktree, env)).trim();
    });
  } catch (e) {
    disable(botId, e instanceof Error ? e.message : String(e));
    return null;
  }
}

/** Every checkpoint for this bot+folder, newest first. Empty when nothing
 * was ever snapshotted (listing never creates the shadow repo). The empty
 * base marker is omitted — it is not a state anyone should return to. */
export async function listCheckpoints(botId: string, cwd: string): Promise<Checkpoint[]> {
  if (disabledBots.has(botId)) return [];
  if (!(await gitAvailable())) return [];
  if (refusalReason(cwd) !== null) return [];
  try {
    const worktree = realpathSync(resolve(cwd));
    const shadow = shadowDir(botId, worktree);
    if (!existsSync(join(shadow, ".git", "HEAD"))) return [];
    return await serialize(shadow, async () => {
      const env = gitEnv(shadow, worktree);
      const out = await runGit(["log", "--format=%H%x09%ct%x09%s"], worktree, env);
      const lines = out.split("\n").filter((line) => line.trim() !== "");
      lines.pop(); // the root of the log is always the empty base marker
      return lines.flatMap((line) => {
        const [hash, seconds, ...subject] = line.split("\t");
        if (!hash || !COMMIT_HASH.test(hash)) return [];
        return [{ hash, at: Number(seconds) * 1000, label: subject.join("\t") }];
      });
    });
  } catch (e) {
    disable(botId, e instanceof Error ? e.message : String(e));
    return [];
  }
}

/** Can this bot take/restore checkpoints in this folder right now? */
export async function checkpointsEnabled(botId: string, cwd: string): Promise<boolean> {
  return !disabledBots.has(botId) && (await gitAvailable()) && refusalReason(cwd) === null;
}

/** Move the folder's files back to a checkpoint. The current state is
 * committed first ("before restore"), so the restore itself shows up as a
 * checkpoint and can be undone; HEAD never moves backwards, only forward
 * over the "restored" commit. Excluded and gitignored files are untouched. */
export async function restore(botId: string, cwd: string, hash: string): Promise<RestoreResult> {
  if (disabledBots.has(botId)) {
    return { ok: false, error: "checkpoints are disabled for this bot until the app restarts (an earlier snapshot failed — see the server log)" };
  }
  if (!(await gitAvailable())) return { ok: false, error: "git is not installed on this machine" };
  const reason = refusalReason(cwd);
  if (reason !== null) return { ok: false, error: reason };
  if (!COMMIT_HASH.test(hash)) return { ok: false, error: "hash must be a full 40-character checkpoint hash" };
  try {
    const worktree = realpathSync(resolve(cwd));
    const shadow = shadowDir(botId, worktree);
    if (!existsSync(join(shadow, ".git", "HEAD"))) {
      return { ok: false, error: "no checkpoints exist for this folder" };
    }
    return await serialize(shadow, async (): Promise<RestoreResult> => {
      const env = gitEnv(shadow, worktree);
      try {
        await runGit(["cat-file", "-e", `${hash}^{commit}`], worktree, env);
      } catch {
        return { ok: false, error: "no such checkpoint" };
      }
      const base = (await runGit(["rev-list", "--max-parents=0", "HEAD"], worktree, env)).trim();
      if (base === hash) return { ok: false, error: "that is the empty base marker, not a checkpoint" };
      // safety point: whatever is about to be overwritten becomes restorable
      if (!(await commitAll(worktree, env, "before restore"))) {
        return {
          ok: false,
          error: "restore stopped because some current files could not be added to the safety checkpoint",
        };
      }
      try {
        if (await hasIgnoredRestoreConflict(worktree, env, hash)) {
          return { ok: false, error: "restore stopped because ignored files would be overwritten" };
        }
        // The two-tree checkout changes only paths that differ from the
        // safety commit and checks newer edits and untracked obstructions.
        await runGit(["read-tree", "-m", "-u", "HEAD", hash], worktree, env);
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        return { ok: false, error: `could not safely apply checkpoint: ${message}` };
      }
      await commitIndex(worktree, env, `restored ${hash.slice(0, 8)}`);
      return { ok: true };
    });
  } catch (e) {
    const message = e instanceof Error ? e.message : String(e);
    disable(botId, message);
    return { ok: false, error: `restore failed: ${message}` };
  }
}
