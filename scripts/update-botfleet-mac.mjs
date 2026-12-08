#!/usr/bin/env node

import { spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { createReadStream, realpathSync, rmSync } from "node:fs";
import {
  chmod,
  cp,
  lstat,
  mkdir,
  readdir,
  readFile,
  readlink,
  realpath,
  rename,
  rm,
  mkdtemp,
  stat,
  writeFile
} from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { UpdateRefusedError, applyPreparedUpdate, prepareUpdate, runUpdate } from "./mac-update-transaction.mjs";
import {
  createUpdateProgress,
  instrumentOperations,
  outcomeForError,
  outcomeMessage,
} from "./update-progress.mjs";
import { validUpdateCredentialReceipt } from "../electron/update-credential-preparation.mjs";
import { createDesktopStartupRequest, readDesktopStartupReceipt } from "../electron/desktop-startup-receipt.mjs";
import { stageIsPrunable } from "./stage-entries.mjs";
import {
  FAILED_INSTALL_KEEP,
  failedInstallBundles,
  failedInstallBundlesToPrune,
  pruneFailedInstallBundles,
} from "./failed-install-retention.mjs";

export {
  FAILED_INSTALL_KEEP,
  failedInstallBundles,
  failedInstallBundlesToPrune,
  failedInstallStamp,
} from "./failed-install-retention.mjs";
import {
  downloadBuiltBundle,
  ResolutionError,
  updateSourcePolicy,
} from "./ci-build-resolver.mjs";
import {
  currentCommit as storeCurrentCommit,
  currentLink as storeCurrentLink,
  promoteStaging,
  releasePath as storeReleasePath,
  resolveCurrent as resolveStoreCurrent,
  stageRelease,
  stagingPath as storeStagingPath,
  swapCurrent,
  validateReleaseManifest,
} from "./harness-release-store.mjs";
import { dependencyScopeStatus, verifyReleaseAgainstCommit } from "./release-provenance.mjs";

const EXPECTED_TEAM_ID = "CC8UTF7ATG";
// Transition release: main still BUILDS com.botfleet.app (LEGACY_BUNDLE_ID).
// This updater also accepts the renamed app.botfleet.macos candidate so that,
// once this commit is the checkout every Mac runs its updater from, the NEXT
// update (the bundle rename) can be applied by this code.  Candidates stay
// restricted to these two IDs; see applicationIdentitiesCanTransition().  The
// rename PR drops legacy candidates and keeps legacy only as a predecessor.
const EXPECTED_BUNDLE_ID = "app.botfleet.macos";
const LEGACY_BUNDLE_ID = "com.botfleet.app";
export const SAFE_STORAGE_EXPORT_FLAG = "--export-safe-storage-migration";
const LEGACY_LAUNCH_AGENT_LABEL = "com.jay.botfleet-server";
const PREPARED_SCHEMA_VERSION = 2;
const EXPECTED_SIGN_IDENTITY = "Developer ID Application: Jay Wedgeworth, LLC (CC8UTF7ATG)";
const BUILDER_SIGN_SELECTOR = "Jay Wedgeworth, LLC (CC8UTF7ATG)";
export const DEFAULT_PORTS = [8799, 18799, 28799];
const BUILD_MANIFEST_RELATIVE = "Contents/Resources/server/build-identity.json";
const GENERATED_PATHS = [
  "native/helpers/BotFleet Recorder.app/Contents/MacOS/recorder-helper",
  "native/helpers/BotFleet Speech.app/Contents/MacOS/speech-helper",
  "electron/resources/BotFleet Recorder.app/Contents/MacOS/recorder-helper",
  "electron/resources/BotFleet Speech.app/Contents/MacOS/speech-helper",
  "electron/vendor/electron-updater.cjs",
];
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));

export class CommandError extends Error {
  constructor(command, args, result) {
    super(`${command} ${args.join(" ")} failed with exit ${result.code}`);
    this.name = "CommandError";
    this.command = command;
    this.args = args;
    this.code = result.code;
    this.stdout = result.stdout;
    this.stderr = result.stderr;
  }
}

export const UPDATE_COMPONENT_MODES = Object.freeze(["both", "server", "app"]);

export function normalizeUpdateComponents(value) {
  const raw = String(value ?? "both").trim().toLowerCase();
  if (raw === "server-only") return "server";
  if (!UPDATE_COMPONENT_MODES.includes(raw)) {
    throw new Error(`--components must be one of: ${UPDATE_COMPONENT_MODES.join(", ")} (or --server-only)`);
  }
  return raw;
}

/** Which halves of an install this run owns.  The parsed CLI is the source of truth. */
export function resolveUpdateComponentFlags(components) {
  const mode = normalizeUpdateComponents(components);
  return {
    mode,
    updateServer: mode === "both" || mode === "server",
    updateApp: mode === "both" || mode === "app",
  };
}

export function parseArguments(argv) {
  const args = [...argv];
  const command = ["prepare", "apply", "update", "unquiesce", "status", "recover"].includes(args[0]) ? args.shift() : "update";
  const parsed = {
    command,
    target: "origin/main",
    source: undefined,
    stage: undefined,
    bundle: undefined,
    dependencies: undefined,
    components: "both",
    openApplication: true,
    progress: undefined,
    runId: undefined,
  };
  while (args.length) {
    const arg = args.shift();
    if (arg === "--target") parsed.target = requiredValue(arg, args.shift());
    else if (arg.startsWith("--target=")) parsed.target = requiredValue("--target", arg.slice("--target=".length));
    else if (arg === "--source") parsed.source = resolve(requiredValue(arg, args.shift()));
    else if (arg === "--stage") parsed.stage = resolve(requiredValue(arg, args.shift()));
    else if (arg === "--bundle") parsed.bundle = resolve(requiredValue(arg, args.shift()));
    else if (arg === "--dependencies") parsed.dependencies = resolve(requiredValue(arg, args.shift()));
    else if (arg === "--components") parsed.components = normalizeUpdateComponents(requiredValue(arg, args.shift()));
    else if (arg.startsWith("--components=")) {
      parsed.components = normalizeUpdateComponents(requiredValue("--components", arg.slice("--components=".length)));
    }
    else if (arg === "--server-only") parsed.components = "server";
    else if (arg === "--progress") parsed.progress = resolve(requiredValue(arg, args.shift()));
    else if (arg === "--run-id") parsed.runId = requiredValue(arg, args.shift());
    else if (arg === "--no-open") parsed.openApplication = false;
    else if (arg === "--grace") parsed.graceMs = graceSeconds(requiredValue(arg, args.shift()));
    else if (arg.startsWith("--grace=")) parsed.graceMs = graceSeconds(requiredValue("--grace", arg.slice("--grace=".length)));
    else if (arg === "--wait-for-idle") {
      // The minutes are optional: a bare flag waits the default window.
      parsed.waitForIdleMs = /^\d+(\.\d+)?$/.test(args[0] ?? "") ? idleMinutes(args.shift()) : DEFAULT_WAIT_FOR_IDLE_MS;
    }
    else if (arg.startsWith("--wait-for-idle=")) {
      parsed.waitForIdleMs = idleMinutes(requiredValue("--wait-for-idle", arg.slice("--wait-for-idle=".length)));
    }
    else if (arg === "--force" || arg === "-f") parsed.force = true;
    else if (arg === "--help" || arg === "-h") parsed.help = true;
    else throw new Error(`Unknown option: ${arg}`);
  }
  if (command === "apply" && !parsed.stage) throw new Error("apply requires --stage <directory>");
  if ((command === "unquiesce" || command === "status" || command === "recover") &&
      (parsed.target !== "origin/main" || parsed.source || parsed.stage || parsed.bundle ||
      parsed.dependencies || parsed.components !== "both" || parsed.openApplication === false || parsed.progress ||
      parsed.runId || parsed.graceMs !== undefined || parsed.waitForIdleMs !== undefined || parsed.force)) {
    throw new Error(`${command} accepts no options`);
  }
  if (parsed.force && parsed.waitForIdleMs !== undefined) {
    throw new Error("--force and --wait-for-idle ask for opposite things; pass one");
  }
  if (command === "apply" && (parsed.bundle || parsed.dependencies || parsed.source)) {
    throw new Error("apply accepts only a prepared --stage");
  }
  if (Boolean(parsed.bundle) !== Boolean(parsed.dependencies)) {
    throw new Error("--bundle and --dependencies must be supplied together");
  }
  if (parsed.bundle && !parsed.source) {
    throw new Error("importing a built bundle requires its exact --source checkout");
  }
  if (parsed.components === "app" && !(parsed.bundle && parsed.dependencies)) {
    throw new Error("--components app is only supported when importing a built bundle with --bundle and --dependencies");
  }
  if (parsed.runId !== undefined) {
    if (!parsed.progress) throw new Error("--run-id requires --progress <path>");
    if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(parsed.runId)) throw new Error("--run-id must be a short identifier");
  }
  return parsed;
}

function requiredValue(flag, value) {
  if (!value || value.startsWith("--")) throw new Error(`${flag} requires a value`);
  return value;
}

/** `--grace` is in seconds: how long work in flight gets before it is paused. */
function graceSeconds(value) {
  const seconds = Number(value);
  if (!Number.isFinite(seconds) || seconds < 0 || seconds > 600) {
    throw new Error("--grace must be a number of seconds from 0 to 600");
  }
  return Math.round(seconds * 1_000);
}

/** `--wait-for-idle` is in minutes, because a person types it. */
function idleMinutes(value) {
  const minutes = Number(value);
  if (!Number.isFinite(minutes) || minutes <= 0 || minutes > 360) {
    throw new Error("--wait-for-idle must be a number of minutes above 0 and at most 360");
  }
  return Math.round(minutes * 60_000);
}

function usage() {
  return `Usage:
  update-botfleet-mac.mjs update  [--target REF] [--source PATH] [--stage PATH] [--no-open]
                              [--grace SECONDS | --wait-for-idle [MINUTES] | --force]
  update-botfleet-mac.mjs prepare [--target REF] [--source PATH] [--stage PATH]
                              [--bundle PATH --dependencies PATH]
  update-botfleet-mac.mjs apply   --stage PATH [--no-open]
                              [--grace SECONDS | --wait-for-idle [MINUTES] | --force]
  update-botfleet-mac.mjs unquiesce
  update-botfleet-mac.mjs status
  update-botfleet-mac.mjs recover

--components both|server|app (or --server-only) states which halves a run owns, defaulting to both.
A server-only run stops the harness, swaps the dependency tree, restarts it, and proves it is the
single authenticated data owner, without quitting the desktop app, renaming its bundle, preparing
its credentials, reopening it, or sampling its processes.  --components app is refused unless the
caller imports a built bundle with --bundle and --dependencies.

With no --target, update and prepare (run through scripts/update-botfleet.sh) install the newest
commit on origin/main whose hosted Mac build succeeded and that is newer than the installed build,
rather than main's tip, whose build is usually still running or was cancelled by the next push.
They print which commit was chosen and how far behind the tip it is, and stop with an explanation
when nothing newer has a successful build.  --target installs exactly the commit named, and
BOTFLEET_UPDATE_SOURCE=local keeps main's tip.

Any of update/prepare/apply also accepts --progress PATH [--run-id ID], which records each
step and the final outcome to a JSON file a detached caller can read while the run is going.

prepare builds and validates without touching the live checkout, installed app, or processes.
An existing exact-source build can be imported with --bundle and --dependencies.
apply installs one prepared stage, verifies exact runtime identity, and rolls the prior bundle and
checkout back if any install or startup step fails.
unquiesce is the authenticated recovery action if the updater exits after fencing admission but before shutdown.

status prints the installed version, any staged or in-progress update, pending-recovery markers,
backup locations, and the last result.\u00A0 It changes nothing.

recover restores the newest backup and leaves that backup where it is.\u00A0 A second run does nothing
when the installed app already matches the backup, which makes the command safe to repeat.\u00A0
A rollback bundle is copied back only while BotFleet is not running.\u00A0 A Resources backup is
copied back into the installed bundle the same way.

Busy bots never block an update.  Before it stops anything, apply asks BotFleet to hold new work
(new turns, routine and webhook runs, job wakes) and gives the work already running a short grace
to finish on its own: 60 seconds, or --grace SECONDS (BOTFLEET_UPDATE_GRACE_MS).  Whatever is
still running then is interrupted, saved to pending-update-resume.json and resumed after the
update.  Held work is queued, never dropped: it runs after the restart.  The one thing that is
never interrupted is a live room turn, because a room turn cannot be resumed without repeating
it; apply waits up to 5 more minutes for rooms to go quiet (BOTFLEET_UPDATE_ROOM_WAIT_MS), and
then lets everything go and stops without updating.

A process that is not BotFleet but holds BotFleet's files or ports (a bot's own sqlite3, node or
curl) is never signalled.  apply waits up to 90 seconds for it to let go
(BOTFLEET_UNKNOWN_HOLDER_WAIT_MS), and names its executable if it is still there after that.

--wait-for-idle [MINUTES] never interrupts anything.  It waits for the work already running to
finish, 20 minutes unless MINUTES says otherwise, and if bots are still busy when the time runs
out, everything held runs now and the update stops without changing anything.

--force (-f, or BOTFLEET_FORCE=1) skips the grace and interrupts at once, and also reinstalls when
the checkout is already current.  Interrupted work is saved to pending-update-resume.json and
resumed after the update.  A live room turn still refuses it.

A slow boot is not a failure.  After the new build starts, apply waits up to 15 minutes for the
harness (and then the app) to come up, saying once a minute how long it has waited
(BOTFLEET_STARTUP_TIMEOUT_MS, in milliseconds, overrides).  Only a real crash ends the wait early:
the harness's launchd job exiting or being killed, or the app disappearing after it started.`;
}

async function exists(path) {
  try {
    await stat(path);
    return true;
  } catch (error) {
    // ENOTDIR is a parent that is a file: the path is not there, same as ENOENT.
    if (error?.code === "ENOENT" || error?.code === "ENOTDIR") return false;
    throw error;
  }
}

async function existingAncestor(path) {
  let current = resolve(path);
  for (;;) {
    if (await exists(current)) return current;
    const parent = dirname(current);
    if (parent === current) return current;
    current = parent;
  }
}

/**
 * A rename is atomic only inside one filesystem, so the rollback bundle may
 * live in the update cache only when that cache shares a volume with the
 * installed application.  Neither path needs to exist yet; the nearest
 * existing ancestor carries the same device number.
 */
export async function sameVolume(left, right, statPath = stat) {
  const [leftAncestor, rightAncestor] = await Promise.all([
    existingAncestor(left),
    existingAncestor(right),
  ]);
  const [leftDetails, rightDetails] = await Promise.all([
    statPath(leftAncestor),
    statPath(rightAncestor),
  ]);
  return leftDetails.dev === rightDetails.dev;
}

/**
 * Prefer the update's own private cache directory so a hidden bundle never
 * sits in /Applications, where Spotlight and Launchpad still index it and
 * where a process whose bundle was renamed underneath it shows the rollback
 * name in the Dock.  Fall back to the adjacent hidden name only when an
 * atomic rename into the cache would cross a volume, and say so in the receipt.
 */
export async function resolveRollbackPlacement(
  { livePath, stageDirectory, stageName, generation, adjacentPath },
  sameVolumeCheck = sameVolume,
) {
  // A stage can be reused across applies (`--stage` names one explicitly), so
  // the cache placement carries the same per-run generation the adjacent name
  // has always carried.  Without it a second apply into one stage would find
  // its rollback path already occupied by the first apply's bundle.
  const stageRollbackDirectory = join(stageDirectory, "rollback", generation);
  if (await sameVolumeCheck(stageRollbackDirectory, livePath)) {
    return {
      path: join(stageRollbackDirectory, stageName),
      directory: stageRollbackDirectory,
      placement: "stage",
      crossVolume: false,
    };
  }
  return {
    path: adjacentPath,
    directory: dirname(adjacentPath),
    placement: "adjacent",
    crossVolume: true,
    crossVolumeReason: `${stageRollbackDirectory} is on a different volume than ${livePath}, so an atomic rename into the update cache is not possible`,
  };
}

/**
 * Receipts written before this change carried no status and were only ever
 * written after a verified install, so a missing status still means verified.
 */
export function rollbackGenerationStatus(receipt) {
  const status = receipt?.status;
  if (status === undefined || status === null || status === "verified") return "verified";
  return String(status);
}

/**
 * A receipt written before placement was recorded names no app path, and its
 * bundle name cannot supply one: the earlier code spelled `.BotFleet.rollback-`
 * literally no matter what `BOTFLEET_APP_PATH` pointed at, so two installs
 * sharing a folder produced indistinguishable copies.  Testing the claimant's
 * own basename only decided which of them got to delete the other's bundle.
 * Nothing may claim such a receipt; `unclaimedGenerations` reports them for a
 * person to remove deliberately.
 */
export function generationBelongsToApp(receipt, appPath) {
  if (!appPath) return true;
  return typeof receipt?.appPath === "string" && receipt.appPath === appPath;
}

export function unclaimedGenerations(generations) {
  return generations.filter((item) => typeof item.receipt?.appPath !== "string");
}

/**
 * Keep exactly one rollback generation per installed app path.  An unverified
 * or still-installing generation is never a prune candidate and never counts
 * as the generation being kept: its bundle may be the only way back.  When a
 * specific generation must be kept and it is not among those discovered,
 * nothing is pruned — deleting on the strength of a list that does not contain
 * the copy just made is how the newest bundle gets destroyed.
 */
export function rollbackGenerationsToPrune(generations, { appPath, keepReceiptPath } = {}) {
  const mine = generations.filter((item) => generationBelongsToApp(item.receipt, appPath));
  const verified = mine.filter((item) => rollbackGenerationStatus(item.receipt) === "verified");
  const ordered = [...verified].sort((left, right) =>
    String(right.receipt?.installedAt || "").localeCompare(String(left.receipt?.installedAt || "")));
  if (keepReceiptPath) {
    if (!ordered.some((item) => item.receiptPath === keepReceiptPath)) return [];
    return ordered.filter((item) => item.receiptPath !== keepReceiptPath);
  }
  return ordered.slice(1);
}

/**
 * A receipt names the paths to remove, so refuse any that a corrupted or
 * hostile receipt could point outside the three roots this updater owns.
 */
export function prunablePath(path, roots) {
  if (typeof path !== "string" || !path) return false;
  const target = resolve(path);
  return roots.some((root) => {
    const base = resolve(root);
    return target !== base && target.startsWith(`${base}${sep}`);
  });
}

/**
 * A candidate is named after the updater process that staged it, so an
 * interrupted run leaves one behind with no receipt.  Remove only the ones
 * whose updater is provably gone: a name whose pid segment does not parse
 * was written by something other than this updater and is reported, never
 * deleted.  Both kinds are swept — the bundle beside the installed app and
 * the dependency tree beside the live checkout.
 */
export function staleCandidateNames(names, { prefix, suffix = "", keepNames = [], isAlive = processExists } = {}) {
  const stale = [];
  const unrecognised = [];
  for (const name of names) {
    if (!name.startsWith(prefix) || !name.endsWith(suffix) || name.length <= prefix.length + suffix.length) continue;
    if (keepNames.includes(name)) continue;
    const pid = Number(name.slice(prefix.length).split("-")[0]);
    if (!Number.isInteger(pid) || pid <= 0) unrecognised.push(name);
    else if (!isAlive(pid)) stale.push(name);
  }
  return { stale, unrecognised };
}

export const CANDIDATE_BUNDLE_PREFIX = ".BotFleet.update-";
export const CANDIDATE_DEPENDENCY_PREFIX = ".botfleet-server.node_modules.update-";
// A failed replacement's dependency tree is set aside beside the checkout, not
// inside it: anything left in the checkout shows up as untracked in
// `git status --porcelain`, and the dirty-checkout guard would then refuse
// every later update forever.  It carries the updater's pid so the ordinary
// candidate rule sweeps it once that process is gone.
export const FAILED_DEPENDENCY_PREFIX = ".botfleet-server.node_modules.failed-";
// The allowlist lives in scripts/stage-entries.mjs because
// server/update-control.ts sweeps with the same rules, and two copies of it
// already drifted once — which leaked a full copy of the app and a
// multi-gigabyte dependency tree on every update.
export const ABANDONED_STAGE_AGE_MS = 24 * 60 * 60 * 1000;

/**
 * A port that answers is not by itself a reason to refuse or to keep waiting.
 * Three cases are genuinely different: BotFleet still owns the port, something
 * else owns it, or the probe could not tell.  Only the first says the shutdown
 * did not finish.
 */
export function quiescedPortError(results) {
  const named = (items) => items.map((item) => `${item.port}`).join(", ");
  const botfleet = results.filter((item) => item.kind === "botfleet");
  if (botfleet.length) {
    return `BotFleet still answers on port ${named(botfleet)} (pid ${[...new Set(botfleet.map((item) => item.pid))].join(", ")}) after graceful shutdown`;
  }
  const foreign = results.filter((item) => item.kind === "foreign" || item.kind === "http");
  if (foreign.length) {
    const detail = foreign
      .map((item) => `${item.port} (${item.kind === "http" ? `HTTP ${item.status}` : "a health response that is not BotFleet's"})`)
      .join(", ");
    return `Another service answers port ${detail}; free that port or point BOTFLEET_UPDATE_PORTS elsewhere before updating`;
  }
  const unavailable = results.filter((item) => item.kind === "unavailable");
  if (unavailable.length) {
    return `Port ${named(unavailable)} did not answer conclusively after retries (${unavailable.map((item) => item.reason || "unknown").join(", ")})`;
  }
  return null;
}

/**
 * After the boundary the question is not whether a port answers but whether
 * anything this transaction owns is still alive.  A stranger on one of the
 * fallback ports, or a probe that timed out once, must never hold a rollback
 * open — that would leave the Mac mid-install waiting on something the update
 * has no relationship with.
 */
export function ownedRuntimePids({ holders = [], bundlePids = [], health = [], ownerPid } = {}) {
  const fromHealth = health.filter((item) => item.kind === "botfleet").map((item) => item.pid);
  return [...new Set([...holders, ...bundlePids, ...fromHealth, ownerPid].filter(Number.isInteger))];
}

/**
 * Stage directories this updater creates end in `Date.now()`.  The suffix has
 * to be exactly that and nothing else: a hand-made directory ending in a date
 * like `-20260912` parses as a number too, and reading it as epoch
 * milliseconds would date that stage to 1970 and make it look ancient.
 */
export function stageStamp(name) {
  const last = name.split("-").at(-1);
  return /^\d{13}$/.test(last) ? Number(last) : null;
}

/**
 * A stage nobody references, with no prepared manifest and no rollback
 * generation, is leftover.  An empty one goes immediately.  A stale one goes
 * only when everything still inside it is something this updater wrote; a
 * stage holding anything else was arranged by a person and is only reported.
 */
export function abandonedStages(entries, { now = Date.now(), referenced = [], ageMs = ABANDONED_STAGE_AGE_MS } = {}) {
  const prune = [];
  const report = [];
  for (const entry of entries) {
    if (referenced.includes(entry.path)) continue;
    if (entry.hasPrepared || entry.hasGeneration) continue;
    if (!entry.names.length) {
      prune.push(entry.path);
      continue;
    }
    const stamp = stageStamp(entry.name) ?? entry.mtimeMs;
    const stale = Number.isFinite(stamp) && now - stamp > ageMs;
    if (stale && stageIsPrunable(entry.names)) prune.push(entry.path);
    else report.push(entry.path);
  }
  return { prune, report };
}

/**
 * A run killed between the swap and its verification leaves a receipt stuck at
 * `installing`, which prune must never touch.  It can still be settled with
 * evidence rather than left forever: if it names as its replacement exactly the
 * build that was installed and running when this run captured the previous
 * state, that install plainly succeeded — the preflight proved that bundle was
 * a healthy, single-owner runtime before anything moved.
 */
export function reconcilableGenerations(generations, { appPath, installedCommit } = {}) {
  if (!installedCommit) return [];
  return generations.filter((item) =>
    generationBelongsToApp(item.receipt, appPath) &&
    rollbackGenerationStatus(item.receipt) === "installing" &&
    item.receipt?.replacementCommit === installedCommit);
}

/**
 * `ps` reports the arguments captured at exec, and they do not follow a later
 * rename of the bundle, so an argv match cannot find a process still running
 * out of a bundle this updater just renamed.  The kernel's open reference does
 * follow it: the running binary and everything it maps stay open as `txt`
 * descriptors, and lsof prints their current paths.
 */
/**
 * `/var` is a symlink to `/private/var`.  lsof prints one of them and
 * `realpath` returns the other, so both have to count as the same bundle.
 */
function bundlePathPrefixes(bundleRealPath) {
  const prefixes = [`${bundleRealPath}${sep}`];
  if (bundleRealPath.startsWith("/private/var/")) {
    prefixes.push(`${bundleRealPath.slice("/private".length)}${sep}`);
  } else if (bundleRealPath.startsWith("/var/")) {
    prefixes.push(`/private${bundleRealPath}${sep}`);
  }
  return prefixes;
}

export function txtHolderPids(lsofOutput, bundleRealPath) {
  const prefixes = bundlePathPrefixes(bundleRealPath);
  const pids = new Set();
  let pid = null;
  for (const line of lsofOutput.split("\n")) {
    if (line.startsWith("p")) {
      const value = Number(line.slice(1));
      pid = Number.isInteger(value) && value > 0 ? value : null;
      continue;
    }
    if (pid === null || !line.startsWith("n")) continue;
    const name = line.slice(1);
    if (prefixes.some((prefix) => name.startsWith(prefix))) pids.add(pid);
  }
  return [...pids];
}

/**
 * macOS binds a running process to the bundle it was launched from, so a
 * process that survives the swap keeps running out of the renamed bundle and
 * shows that name in the Dock and menu bar until it is relaunched.
 */
export function survivingRollbackProcessError(pids, rollbackPath) {
  if (!pids.length) return null;
  return `BotFleet process ${pids.join(", ")} still runs from the prior bundle ${rollbackPath}; it would keep showing that bundle's name until relaunch`;
}

async function assertPrivateDirectory(path, label) {
  const details = await lstat(path);
  if (!details.isDirectory() || details.isSymbolicLink()) throw new Error(`${label} must be a real directory: ${path}`);
  if (details.uid !== process.getuid()) throw new Error(`${label} must be owned by the current user: ${path}`);
  if ((details.mode & 0o077) !== 0) throw new Error(`${label} must not be accessible by group or other users: ${path}`);
}

async function assertPrivateRegularFile(path, label) {
  const details = await lstat(path);
  if (!details.isFile() || details.isSymbolicLink()) throw new Error(`${label} must be a regular file: ${path}`);
  if (details.uid !== process.getuid()) throw new Error(`${label} must be owned by the current user: ${path}`);
  if ((details.mode & 0o077) !== 0) throw new Error(`${label} must not be accessible by group or other users: ${path}`);
}

export function run(command, args, { cwd, env, allowFailure = false, inherit = false } = {}) {
  return new Promise((resolveRun, rejectRun) => {
    const child = spawn(command, args, {
      cwd,
      env: env ? { ...process.env, ...env } : process.env,
      stdio: inherit ? ["ignore", "inherit", "inherit"] : ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    if (!inherit) {
      child.stdout.setEncoding("utf8");
      child.stderr.setEncoding("utf8");
      child.stdout.on("data", (chunk) => { stdout += chunk; });
      child.stderr.on("data", (chunk) => { stderr += chunk; });
    }
    let settled = false;
    child.once("error", (error) => {
      if (settled) return;
      settled = true;
      rejectRun(error);
    });
    child.once("close", (code, signal) => {
      if (settled) return;
      settled = true;
      const result = { code: code ?? 128, signal, stdout, stderr };
      if (result.code === 0 || allowFailure) resolveRun(result);
      else rejectRun(new CommandError(command, args, result));
    });
  });
}

async function output(command, args, options) {
  return (await run(command, args, options)).stdout.trim();
}

function sha256(value) {
  return createHash("sha256").update(value).digest("hex");
}

function pathsOverlap(left, right) {
  return left === right || left.startsWith(`${right}${sep}`) || right.startsWith(`${left}${sep}`);
}

export async function dependencyFingerprint(nodeModulesPath) {
  const details = await lstat(nodeModulesPath);
  if (!details.isDirectory() || details.isSymbolicLink()) {
    throw new Error(`Staged dependency root must be a real directory: ${nodeModulesPath}`);
  }
  const digest = createHash("sha256");
  const frame = (kind, relativePath, value = "") => {
    digest.update(`${kind}\0${Buffer.byteLength(relativePath)}\0${relativePath}\0${Buffer.byteLength(value)}\0${value}\0`);
  };
  const walk = async (directory, relativeDirectory = "") => {
    const entries = await readdir(directory, { withFileTypes: true });
    entries.sort((left, right) => Buffer.from(left.name).compare(Buffer.from(right.name)));
    for (const entry of entries) {
      const relativePath = relativeDirectory ? `${relativeDirectory}/${entry.name}` : entry.name;
      const path = join(directory, entry.name);
      const entryDetails = await lstat(path);
      const mode = String(entryDetails.mode & 0o777);
      if (entryDetails.isSymbolicLink()) {
        frame("link", relativePath, `${mode}\0${await readlink(path)}`);
      } else if (entryDetails.isDirectory()) {
        frame("directory", relativePath, mode);
        await walk(path, relativePath);
      } else if (entryDetails.isFile()) {
        frame("file", relativePath, `${mode}\0${entryDetails.size}`);
        for await (const chunk of createReadStream(path)) digest.update(chunk);
        digest.update("\0");
      } else {
        throw new Error(`Unsupported entry in staged dependency tree: ${path}`);
      }
    }
  };
  frame("root", "", String(details.mode & 0o777));
  await walk(nodeModulesPath);
  return digest.digest("hex");
}

/** The one lockfile document pnpm actually wrote, from a project lockfile
 *  that may be a YAML STREAM.
 *
 *  pnpm 12 records `packageManagerDependencies` — the self-hosted pnpm it
 *  installs for `packageManager: "pnpm@12.x"` — as a SEPARATE leading document,
 *  with the real lockfile after a second `---`.  Its internal copy at
 *  `node_modules/.pnpm/lock.yaml` is that second document alone: verified
 *  byte-for-byte on this repo, in both directions.
 *
 *  This matters because comparing the two whole files compares a stream against
 *  one of its own documents, which can never match — so the dependency gate
 *  below rejected EVERY install on every Mac.  That is silent in the common
 *  case (`pnpm install --frozen-lockfile` still succeeds, because pnpm reads
 *  what it needs), so it only surfaces as "update failed" at the one moment
 *  someone tries to update, fleet-wide.
 *
 *  Split on a line that is exactly `---`, after an optional leading one, and
 *  take the last chunk.  A single-document lockfile (pnpm < 12) is returned
 *  unchanged apart from that leading marker, which is what it was. */
export function effectiveLockDocument(text) {
  const body = text.startsWith("---\n") ? text.slice(4) : text;
  const chunks = body.split("\n---\n");
  return chunks[chunks.length - 1];
}

/** Say out loud when the always-on checkout is not serving origin/main.
 *
 *  The updater leaves that checkout detached at the commit it applied, so the
 *  normal state is origin/main and nothing is printed.  Anything else — a seat
 *  having switched it to a working branch, a merge left unpulled — is drift
 *  the owner cannot see from inside the app, and it is the whole answer to
 *  "why is this running old code".  Advisory only: the update proceeds and
 *  repairs the checkout on apply, which is where the fix belongs.
 *
 *  Never throws.  A checkout in a state git cannot describe here is reported
 *  as unknown rather than failing an update that would otherwise succeed. */
export async function reportCheckoutDrift(checkout) {
  try {
    // Module-level `output`, not the `gitOutput` closure inside createConfig —
    // that one is not in scope here, and reaching for it fails at runtime in a
    // way this function's own catch would quietly turn back into silence.
    const readGit = (args) => output("git", ["-C", checkout, ...args]);
    const head = (await readGit(["rev-parse", "--short", "HEAD"])).trim();
    const remote = (await readGit(["rev-parse", "--short", "origin/main"])).trim();
    const branch = await readGit(["symbolic-ref", "--short", "HEAD"]).catch(() => null);
    if (head === remote) return null;
    const where = branch ? `branch ${branch.trim()}` : "a detached HEAD";
    const message = `Always-on checkout is on ${where} at ${head}, not origin/main ${remote}; this update moves it to ${remote}.`;
    console.error(`WARNING:  ${message}`);
    return message;
  } catch {
    return null;
  }
}

async function assertDependenciesMatchSource(nodeModulesPath, sourcePath) {
  const [sourceLock, installedLock] = await Promise.all([
    readFile(join(sourcePath, "pnpm-lock.yaml")),
    readFile(join(nodeModulesPath, ".pnpm/lock.yaml")),
  ]);
  // A Buffer comparison, because `effectiveLockDocument` returns a string and
  // String has no `.equals` — calling one throws a TypeError that surfaces as
  // an unexplained updater crash instead of the message below.
  const effective = Buffer.from(effectiveLockDocument(sourceLock.toString("utf8")), "utf8");
  if (!effective.equals(installedLock)) {
    throw new Error("Staged dependency tree does not match the exact source lockfile");
  }
}

async function atomicJson(path, value, mode = 0o600) {
  const temporary = `${path}.${process.pid}.${randomUUID()}.tmp`;
  await writeFile(temporary, `${JSON.stringify(value, null, 2)}\n`, { mode });
  await rename(temporary, path);
}

async function acquireDirectoryLock(path, mode) {
  await mkdir(dirname(path), { recursive: true });
  const token = randomUUID();
  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      await mkdir(path, { mode: 0o700 });
      await atomicJson(join(path, "owner.json"), { version: 1, pid: process.pid, token, mode, startedAt: Date.now() });
      return {
        release: async () => {
          let owner;
          try { owner = JSON.parse(await readFile(join(path, "owner.json"), "utf8")); } catch { return; }
          if (owner?.token === token) await rm(path, { recursive: true, force: true });
        },
      };
    } catch (error) {
      if (error?.code !== "EEXIST") throw error;
      let owner;
      try { owner = JSON.parse(await readFile(join(path, "owner.json"), "utf8")); } catch {
        throw new Error(`Updater lock ${path} exists without a readable owner; inspect it before retrying`);
      }
      if (Number.isInteger(owner?.pid) && await processIsAlive(owner.pid)) {
        throw new Error(`Another BotFleet update is running (pid ${owner.pid}, phase ${owner.mode || "unknown"})`);
      }
      if (attempt > 0) throw new Error(`Could not recover stale updater lock ${path}`);
      await rename(path, `${path}.stale-${Date.now()}`);
    }
  }
  throw new Error(`Could not acquire updater lock ${path}`);
}

/**
 * The raw signal-0 probe.  ESRCH is the only proof of absence: EPERM means the
 * pid exists and belongs to someone else.  A zombie still has a pid, so this
 * answers true for one; processIsAlive below is the check that knows better.
 */
function processExists(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error?.code !== "ESRCH";
  }
}

/**
 * A `ps` state column that begins with Z names a zombie: the process has
 * exited and only its pid and exit status remain, waiting for a parent that
 * never reaped it.  On 2026-10-08 a long-running grok CLI left two of
 * BotFleet's bundled `cua-driver` processes in that state, `kill -0` kept
 * answering success for them, and every apply refused to go on with "BotFleet
 * did not exit after graceful quit and SIGTERM ... refusing SIGKILL".
 */
export function isZombieState(state) {
  return String(state ?? "").trim().startsWith("Z");
}

/**
 * The `ps` state column for every pid in one spawn, as a Map of pid to state.
 * `ps` exits nonzero when some listed pid has gone but still prints the rest,
 * so the rows are read whatever the exit code says.  A pid with no row is
 * simply absent from the map.
 */
export async function processStates(pids) {
  const states = new Map();
  if (!pids.length) return states;
  const result = await run("ps", ["-o", "pid=,stat=", "-p", pids.join(",")], { allowFailure: true });
  for (const line of result.stdout.split("\n")) {
    const match = line.trim().match(/^(\d+)\s+(\S+)$/);
    if (match) states.set(Number(match[1]), match[2]);
  }
  return states;
}

/**
 * The pids in `pids` that are still running.  Every place the updater asks
 * "does anything still hold BotFleet state" goes through this, so a zombie is
 * never captured, waited on, signalled, or reported as a survivor.  A zombie
 * holds no files, no ports and no database handle, so it can never hold
 * BotFleet state, and no signal can make it exit sooner (only its parent
 * reaping it can).
 *
 * `kill -0` runs first (ESRCH is the proof of absence), then ONE `ps` spawn
 * reads the state of everything left, so a poll over N pids costs one spawn,
 * not N.  This fails toward alive: a pid with no `ps` row, or a `ps` that
 * fails, proves nothing, and reading that as "exited" would let the swap
 * proceed under a live process.  Only a state beginning with Z says exited.
 * (A `ps` that hangs blocks this check, as it blocks processCommand; run()
 * has no timeout.)
 *
 * A caller may inject `isAlive`, synchronous or asynchronous.  The verdicts
 * are awaited together because a Promise is always truthy and cannot be
 * filtered on directly.
 */
export async function withoutExitedPids(pids, { isAlive, exists = processExists, statesOf = processStates } = {}) {
  if (isAlive) {
    const verdicts = await Promise.all(pids.map((pid) => isAlive(pid)));
    return pids.filter((_, index) => verdicts[index]);
  }
  const present = pids.filter((pid) => exists(pid));
  if (!present.length) return [];
  let states;
  try {
    states = await statesOf(present);
  } catch {
    return present;
  }
  return present.filter((pid) => !isZombieState(states.get(pid)));
}

/** Is this one pid still running?  See withoutExitedPids; a zombie is not. */
export async function processIsAlive(pid, options) {
  return (await withoutExitedPids([pid], options)).length === 1;
}

async function parseJsonFile(path, label) {
  let value;
  try {
    value = JSON.parse(await readFile(path, "utf8"));
  } catch {
    throw new Error(`${label} is missing or invalid: ${path}`);
  }
  return value;
}

async function requestJson(url, { headers = {}, method = "GET", timeoutMs = 3_000, accept = [200] } = {}) {
  let response;
  try {
    response = await fetch(url, {
      headers,
      method,
      redirect: "error",
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (error) {
    const code = error?.cause?.code || error?.code;
    if (code === "ECONNREFUSED") return { kind: "none" };
    return { kind: "unavailable", reason: code || error?.name || "request failed" };
  }
  let body;
  try { body = await response.json(); } catch { body = null; }
  if (!accept.includes(response.status)) return { kind: "http", status: response.status, body };
  return { kind: "ok", status: response.status, body };
}

async function probeHealthWithRetry(port, { attempts = 3, backoffMs = 250, dataDirectory } = {}) {
  let result;
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    result = await probeHealth(port, { dataDirectory });
    // none, botfleet, foreign and http are all definitive; only an
    // unreachable or ambiguous response is worth asking again, because a
    // single three-second timeout is not evidence that a port is owned.
    if (result.kind !== "unavailable") return { ...result, port };
    if (attempt + 1 < attempts) await sleep(backoffMs * (attempt + 1));
  }
  return { ...result, port };
}

export async function localListenerPids(port) {
  const result = await run("lsof", ["-nP", `-iTCP:${port}`, "-sTCP:LISTEN", "-t"], { allowFailure: true });
  if (![0, 1].includes(result.code)) return [];
  return [...new Set(result.stdout.split(/\s+/).filter(Boolean).map(Number)
    .filter((pid) => Number.isSafeInteger(pid) && pid > 0))];
}

export function classifyLocalHealth(body, port, listeners, owner) {
  if (body?.app !== "botfleet" || !Number.isSafeInteger(body?.pid) || body.pid <= 0) return { kind: "foreign" };
  if (listeners.length !== 1) return { kind: "unavailable", reason: "local listener ownership is ambiguous", port };
  // A UI shim forwards the far end's health unchanged; its PID is never a local process identity.
  if (listeners[0] !== body.pid || (owner && owner.port !== port)) return { kind: "proxy", port };
  if (!owner || owner.pid !== body.pid || owner.port !== port) {
    return { kind: "unavailable", reason: "local runtime has no matching private owner record", port };
  }
  if (body.ready === false || body.booting === true) return { kind: "unavailable", reason: "booting", port };
  return { kind: "botfleet", pid: body.pid, static: Boolean(body.static), port };
}

async function probeHealth(port, { timeoutMs = 3_000, dataDirectory } = {}) {
  const result = await requestJson(`http://127.0.0.1:${port}/api/health`, { accept: [200], timeoutMs });
  if (result.kind !== "ok") return result;
  if (result.body?.app !== "botfleet" || !Number.isSafeInteger(result.body?.pid) || result.body.pid <= 0) {
    return { kind: "foreign" };
  }
  const directory = dataDirectory ?? resolve(process.env.BOTFLEET_DATA_DIR || join(homedir(), ".botfleet"));
  const [listeners, state] = await Promise.all([localListenerPids(port), ownerRecordState(directory)]);
  return classifyLocalHealth(result.body, port, listeners, state.state === "live" ? state.owner : null);
}

async function sqliteHolders(dataDirectory) {
  const files = ["messages.db", "messages.db-wal", "messages.db-shm"].map((name) => join(dataDirectory, name));
  const present = [];
  for (const file of files) if (await exists(file)) present.push(file);
  if (!present.length) return [];
  const result = await run("lsof", ["-t", "--", ...present], { allowFailure: true });
  if (![0, 1].includes(result.code)) throw new Error("Could not inspect BotFleet database ownership with lsof");
  // lsof lists open files, which a zombie no longer has, so this filter is
  // belt and braces: a zombie reported here would hold the database "open"
  // forever and no signal could ever close it.
  return withoutExitedPids([...new Set(result.stdout.split(/\s+/).filter(Boolean).map(Number).filter(Number.isInteger))]);
}

export function healthTopologyResult(results, { allowMultiple = false } = {}) {
  if (results.some((item) => item.kind === "unavailable")) {
    return { safe: false, reason: "A BotFleet port returned an unavailable or ambiguous response" };
  }
  const botfleet = results.filter((item) => item.kind === "botfleet");
  if (!botfleet.length) return { safe: false, reason: "No BotFleet harness answered the expected ports" };
  const pids = [...new Set(botfleet.map((item) => item.pid))];
  if (!allowMultiple && pids.length !== 1) {
    return { safe: false, reason: `Multiple BotFleet runtime owners answered (${pids.length})` };
  }
  return { safe: true, pid: pids[0], pids, port: botfleet[0].port, health: botfleet };
}

async function healthTopology(ports, options = {}) {
  const probe = (port) => probeHealth(port, options);
  return healthTopologyResult(await Promise.all(ports.map(probe)), options);
}

/** A loaded Mac (load average in the hundreds) answers, just slowly: the
 *  preflight reads wait this long for each answer instead of three seconds. */
const PATIENT_REQUEST_MS = 10_000;

const OWNER_KEYS = ["version", "pid", "port", "nonce"];

/**
 * Strict on the unknown-key case as well as the field cases, so a record
 * carrying anything beyond the four documented fields is refused rather than
 * partially believed.  The updater is the one module in this directory that
 * imports nothing from node_modules — only node: builtins and two sibling
 * project modules — because it has to run while the app, the checkout and the
 * stage's own dependency tree are all in flux, and it installs that tree
 * itself.  It therefore cannot take a schema package at this trust boundary.
 */
function validOwner(owner) {
  if (!owner || typeof owner !== "object" || Array.isArray(owner)) return false;
  if (Object.keys(owner).some((key) => !OWNER_KEYS.includes(key))) return false;
  return owner.version === 1 && Number.isInteger(owner.pid) && owner.pid > 0 &&
    Number.isInteger(owner.port) && owner.port > 0 && owner.port <= 65535 &&
    typeof owner.nonce === "string" && /^[a-f0-9]{64}$/.test(owner.nonce);
}

/** Runtime calls authenticate with BOTFLEET_OWNER_NONCE only — never read the
 *  bearer credential back out of harness-owner.json in this process. */
/* oxlint-disable anti-slop/no-runtime-typeof -- env bearer credential boundary; zod is unavailable in the updater bootstrap graph. */
export function requireHarnessBearerCredential() {
  const credential = process.env.BOTFLEET_OWNER_NONCE;
  if (typeof credential !== "string" || credential.length === 0) {
    throw new Error("BOTFLEET_OWNER_NONCE is required when a harness owner record exists");
  }
  if (!/^[a-f0-9]{64}$/.test(credential)) {
    throw new Error("BOTFLEET_OWNER_NONCE is not a valid harness bearer credential");
  }
  return credential;
}
/* oxlint-enable anti-slop/no-runtime-typeof */

/** Transition fallback for launchers that predate the credential handoff: an
 *  installed harness or app older than that change, or a terminal run with no
 *  launcher at all, never sets BOTFLEET_OWNER_NONCE.  The live owner record is
 *  already in memory at every call site, so use its value rather than
 *  refusing an update the old launcher started.  A present-but-malformed
 *  variable still fails: that is a real misconfiguration, not an old
 *  launcher.  Remove this fallback once the installed base carries the
 *  handoff. */
/* oxlint-disable anti-slop/no-runtime-typeof -- env credential boundary; zod is unavailable in the updater bootstrap graph. */
export function resolveHarnessBearerCredential(owner) {
  const credential = process.env.BOTFLEET_OWNER_NONCE;
  if (typeof credential === "string" && credential.length > 0) {
    if (!/^[a-f0-9]{64}$/.test(credential)) {
      throw new Error("BOTFLEET_OWNER_NONCE is not a valid harness bearer credential");
    }
    return credential;
  }
  if (owner && typeof owner.nonce === "string" && /^[a-f0-9]{64}$/.test(owner.nonce)) {
    return owner.nonce;
  }
  throw new Error("BOTFLEET_OWNER_NONCE is required when a harness owner record exists");
}
/* oxlint-enable anti-slop/no-runtime-typeof */

function harnessAuthorizationHeader(owner) {
  return { Authorization: `Bearer ${resolveHarnessBearerCredential(owner)}` };
}

/**
 * Classify the owner record instead of collapsing it to a boolean.  "No record"
 * and "a record naming a process that is gone" are different operator problems:
 * the first is a machine that has never adopted this build, the second is a
 * harness that crashed or was booted out.  Both used to answer null, so the
 * caller reported the second as a first adoption and named a manual procedure
 * that does not apply to it.
 */
async function ownerRecordState(dataDirectory) {
  const path = join(dataDirectory, "harness-owner.json");
  let owner;
  try {
    await assertPrivateRegularFile(path, "Harness owner record");
    owner = JSON.parse(await readFile(path, "utf8"));
    if (!validOwner(owner)) throw new Error("Harness owner record is invalid");
  } catch (error) {
    if (error?.code === "ENOENT") return { state: "absent" };
    throw error;
  }
  if (!(await processIsAlive(owner.pid))) return { state: "stale", owner };
  return { state: "live", owner };
}

async function readOwner(dataDirectory) {
  const { state, owner } = await ownerRecordState(dataDirectory);
  if (state !== "live") return null;
  const listeners = await localListenerPids(owner.port);
  return listeners.length === 1 && listeners[0] === owner.pid ? owner : null;
}

/** Environment handed to the release-store helpers: the updater's own, with
 *  HOME pinned to the account this config was built for. */
function storeEnvFor(config) {
  return { ...process.env, HOME: config.home ?? homedir() };
}

/**
 * Whether this host's launcher will start the harness from the release store.
 * Mirrors botfleet-server-start.sh: BOTFLEET_SERVER_ROOT overrides the
 * pointer, the pointer wins when it exists (even dangling, which the launcher
 * also treats as present), and the checkout is the fallback.  A store-backed
 * host deploys through the store; a checkout-backed host deploys as it always
 * has, and this file's store paths never touch it.
 */
export async function storeHarnessState(config) {
  const env = storeEnvFor(config);
  if (process.env.BOTFLEET_SERVER_ROOT) return { mode: "checkout", env };
  let pointerPresent = false;
  try {
    await lstat(storeCurrentLink(env));
    pointerPresent = true;
  } catch { /* an absent pointer is the fallback case */ }
  if (!pointerPresent) return { mode: "checkout", env };
  return { mode: "release", env, physical: await resolveStoreCurrent(env) };
}

/** The physical directory a process runs from, via its cwd descriptor. */
async function runningRootOfPid(pid) {
  const result = await run("lsof", ["-Fn", "-a", "-p", String(pid), "-d", "cwd"], { allowFailure: true });
  if (result.code !== 0) return null;
  const line = result.stdout.split("\n").find((entry) => entry.startsWith("n/"));
  return line ? line.slice(1) : null;
}

/** A release manifest that binds to its own directory name, or null. */
async function readRunningReleaseManifest(root) {
  try {
    const manifest = validateReleaseManifest(JSON.parse(await readFile(join(root, ".botfleet-release.json"), "utf8")));
    if (!manifest || manifest.commit !== basename(root)) return null;
    return manifest;
  } catch {
    return null;
  }
}

async function readReleasePackageVersion(root, commit) {
  try {
    const value = JSON.parse(await readFile(join(root, "package.json"), "utf8"));
    // Bootstrap archives have no node_modules; these checks parse the consumed JSON boundary without a third-party schema dependency.
    // oxlint-disable-next-line anti-slop/no-runtime-typeof -- dependency-free JSON boundary parse
    if (!value || typeof value !== "object" || Array.isArray(value) || !Object.hasOwn(value, "version")) throw new Error("invalid package object");
    // Keep the same version syntax as validBuildIdentity, rather than introduce a stricter release dialect here.
    // oxlint-disable-next-line anti-slop/no-runtime-typeof -- dependency-free JSON boundary parse
    if (typeof value.version !== "string" || !/^\d+\.\d+\.\d+(?:[-+][\w.-]+)?$/.test(value.version)) throw new Error("invalid package version");
    return value.version;
  } catch {
    throw new Error(
      `Existing release ${commit.slice(0, 12)} cannot be trusted: package.json is missing, unreadable or has an invalid runtime version.\u00A0 ` +
        "Discard and re-stage it before retrying.",
    );
  }
}

/** The two refusals a store-backed harness can legitimately need cleared by
 *  EXTERNAL verification: its runtime predates release identity reporting
 *  (all-zeros commit), or it could not verify itself at boot.  Anything else
 *  — wrong app, wrong pid, wrong commit, wrong build, work in flight — is
 *  never overridden. */
const STORE_CLEARABLE_IDENTITY_ERRORS = new Set([
  "Authenticated runtime did not report an exact source commit",
  "Authenticated runtime reports a dirty or unknown source checkout",
]);

/**
 * Prove the RUNNING harness's identity from outside the process when the
 * runtime cannot prove it itself: resolve the owner process's real working
 * directory (not the mutable pointer — between a swap and a restart the two
 * name different releases), require it to be a manifest-bound store release,
 * and verify the exported bytes against the commit's tree objects in the
 * updater's checkout.  The release's own manifest supplies only WHICH commit
 * to check; the proof comes from git's objects, which a writer inside the
 * release cannot recompute.  Returns null when identity is proven, else the
 * refusal to report.
 */
export async function clearStoreIdentityError(config, owner, runtime, expectedBuild, identityError, { requireIdle = false } = {}, adapters = {}) {
  if (!STORE_CLEARABLE_IDENTITY_ERRORS.has(identityError)) return identityError;
  const store = await (adapters.storeState ?? storeHarnessState)(config);
  if (store.mode !== "release") return identityError;
  const root = await (adapters.runningRoot ?? runningRootOfPid)(owner.pid);
  const physicalRoot = root ? await realpath(root).catch(() => null) : null;
  const manifest = physicalRoot ? await readRunningReleaseManifest(physicalRoot) : null;
  if (!manifest) {
    return "Harness runs from a tree that is not a manifest-bound store release; its identity cannot be proven";
  }
  // Root association: the launcher cd's (physically) into the release before
  // exec, the verified server source contains no chdir, so the owner pid's
  // cwd IS the root its code was loaded from — and that root must be the very
  // directory the STORE names for this commit, not an arbitrary manifest-
  // carrying tree elsewhere.  Residue: a same-UID writer with repo control is
  // outside this check's scope, as the verifier's header states.
  const storeRoot = await realpath(storeReleasePath(manifest.commit, store.env)).catch(() => null);
  if (!storeRoot || physicalRoot !== storeRoot) {
    return `Harness runs from ${physicalRoot}, which is not the store's release ${storeRoot ?? "(unresolvable)"} for ${manifest.commit.slice(0, 12)}`;
  }
  let expectedDepsFingerprint = adapters.expectedDepsFingerprint ?? null;
  if (adapters.expectedDepsFingerprintFor) {
    // The updater's per-commit custody: a fingerprint it captured while
    // holding that commit's dependency scope known-good THIS run, or one it
    // builds now from a fresh install of that commit's byte-verified
    // lockfile.  Never the release's own snapshot of itself.
    try {
      expectedDepsFingerprint = (await adapters.expectedDepsFingerprintFor(manifest.commit)) ?? expectedDepsFingerprint;
    } catch (error) {
      return `Running release's dependency scope cannot be proven: ${error?.message || error}`;
    }
  }
  const verdict = await (adapters.verify ?? verifyReleaseAgainstCommit)({
    releaseRoot: physicalRoot,
    commit: manifest.commit,
    repo: config.checkout,
    referenceDeps: adapters.referenceDeps ?? null,
    expectedDepsFingerprint,
  });
  if (!verdict?.ok) {
    return verdict?.reason === "drift"
      ? `Running release is not the commit it names: ${verdict.detail}`
      : `Running release cannot be verified against the updater's checkout: ${verdict?.detail ?? "verification unavailable"}`;
  }
  // The remaining gates run in the SAME order authenticatedRuntimeError would
  // have run them had the self-report been complete: commit, then build, then
  // idleness.  Clearing the first refusal must never mask a later one.
  if (expectedBuild && manifest.commit !== expectedBuild.targetCommit) {
    return `Harness is running ${manifest.commit.slice(0, 12)}, expected ${expectedBuild.targetCommit.slice(0, 12)}`;
  }
  if (expectedBuild && (runtime.version !== expectedBuild.version || runtime.apiVersion !== expectedBuild.apiVersion ||
      (runtime.uiHash !== null && runtime.uiHash !== expectedBuild.uiHash))) {
    return "Harness runtime identity does not match the prepared application build";
  }
  // Whole-runtime proof at EVERY gate, pre- or post-apply.  This clear
  // overrides a refusal to move the harness; a verified source tree says
  // nothing about the executable dependency scope, and unknown executable
  // bytes are never cleared on a source-only claim.  The pre-apply question
  // (WHICH commit serves, for rollback targeting) is answered by the
  // verified source; the gate to ACT on that answer needs the whole runtime.
  if (verdict.dependencies === "unverified") {
    return "Running release's dependency tree cannot be verified; identity requires whole-runtime proof";
  }
  const activeWorkCount = runtime?.activeWorkCount ?? runtime?.activeWork?.count;
  if (requireIdle && (runtime.safeToRestart !== true || activeWorkCount !== 0)) {
    return `${Number.isInteger(activeWorkCount) ? activeWorkCount : "Unknown"} active operations prevent update`;
  }
  return null;
}

/**
 * Deploy the prepared commit through the release store when the launcher is
 * store-backed: stage the export (with dependencies, from the checkout the
 * transaction just advanced), promote it with the prepared build's version
 * stamped into the manifest, and move the pointer.  The running process keeps
 * serving its own release until startHarness restarts it — the pointer is a
 * launch-time decision, so swapping it here interrupts nothing.
 */
/**
 * Fingerprint a dependency scope this run holds known-good.  A scope whose
 * links reach outside the tree can never be trusted: its fingerprint records
 * target text for bytes nobody hashed.
 */
function captureDepsFingerprint(root) {
  const status = dependencyScopeStatus(root);
  if (status.linkProblems.length) {
    throw new Error(`dependency scope has links outside the tree's custody: ${status.linkProblems[0]}`);
  }
  return status.fingerprint;
}

/**
 * Build a fresh, throwaway dependency reference for a commit: export the
 * commit's tree from git objects, prove the exported source bytes BEFORE any
 * install hook runs, install from that verified tree's lockfile, and prove
 * the hooks left the source alone.  The result is the ONE dependency tree
 * this run holds known-good, used to prove an existing release whose staging
 * custody this run never saw.  The caller removes the directory.
 */
export async function installReferenceDeps(config, commit, env, adapters = {}) {
  const dir = await mkdtemp(join(tmpdir(), "botfleet-ref-"));
  const archive = join(dir, ".botfleet-reference-source.tar");
  const verify = adapters.verifyRelease ?? verifyReleaseAgainstCommit;
  try {
    await run("git", ["-C", config.checkout, "archive", "--format=tar", "--output", archive, commit], { timeout: 300_000 });
    await run("tar", ["-xf", archive, "-C", dir], { timeout: 300_000 });
    await rm(archive, { force: true });
    const exported = verify({ releaseRoot: dir, commit, repo: config.checkout });
    if (!exported.ok) {
      throw new Error(`reference export of ${commit.slice(0, 12)} is not the commit's tree before install: ${exported.detail}`);
    }
    if (exported.dependencies !== "absent") {
      throw new Error(`reference export of ${commit.slice(0, 12)} already carries a dependency scope before install`);
    }
    await (adapters.install ?? (async (target) => {
      await run("pnpm", ["install", "--frozen-lockfile"], {
        cwd: target,
        timeout: 30 * 60_000,
        maxBuffer: 32 * 1024 * 1024,
        env: { ...env },
      });
    }))(dir);
    const settled = verify({ releaseRoot: dir, commit, repo: config.checkout });
    if (!settled.ok) {
      throw new Error(`dependency install mutated the reference source of ${commit.slice(0, 12)}: ${settled.detail}`);
    }
  } catch (error) {
    await rm(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }).catch(() => {});
    throw new Error(`Could not build a trusted dependency reference for ${commit.slice(0, 12)}: ${error?.message || error}`);
  }
  return dir;
}

/**
 * PREPARE the release-store deploy, entirely outside the interruption
 * window: stage the export, prove the exported source bytes BEFORE any
 * install hook runs (git archive honors attributes; the export is the tree
 * the lockfile will be interpreted against), install, prove the hooks left
 * the source alone, promote, and capture dependency custody.  An existing
 * release is proven against a fresh trusted reference instead.  Every slow
 * failure mode here — minutes of install, network, drift — fires while the
 * harness still serves; the boundary itself only swaps the pointer.
 */
export async function prepareStoreReleaseDeploy(config, prepared, previous, adapters = {}) {
  const store = await storeHarnessState(config);
  if (store.mode !== "release") return false;
  const commit = prepared.targetCommit;
  const releaseDir = storeReleasePath(commit, store.env);
  const stage = adapters.stageRelease ?? stageRelease;
  const install = adapters.install ?? (async (dir) => {
    await run("pnpm", ["install", "--frozen-lockfile"], {
      cwd: dir,
      timeout: 30 * 60_000,
      maxBuffer: 32 * 1024 * 1024,
      env: { ...store.env },
    });
  });
  const verify = adapters.verifyRelease ?? verifyReleaseAgainstCommit;
  let trustedDepsFingerprint = null;
  if (!(await isReleaseDirectoryForUpdater(releaseDir))) {
    await stage({
      commit,
      repo: config.checkout,
      env: store.env,
      install: false,
      log: (line) => console.log(line),
    });
    const staging = storeStagingPath(commit, store.env);
    const exported = verify({ releaseRoot: staging, commit, repo: config.checkout });
    if (!exported.ok) {
      throw new Error(`Staged export of ${commit.slice(0, 12)} is not the commit's tree before install: ${exported.detail}`);
    }
    if (exported.dependencies !== "absent") {
      throw new Error(`Staged export of ${commit.slice(0, 12)} already carries a dependency scope before install`);
    }
    await install(staging);
    const settled = verify({ releaseRoot: staging, commit, repo: config.checkout });
    if (!settled.ok) {
      throw new Error(`Dependency install mutated the staged source of ${commit.slice(0, 12)}: ${settled.detail}`);
    }
    await promoteStaging({ commit, env: store.env, version: prepared.version, build: prepared.build });
    // Installed from the byte-verified lockfile by THIS run, over a source
    // tree verified before AND after the hooks: the dependency scope is
    // known-good now, and the fingerprint keeps that custody through the
    // pointer swap and restart.
    trustedDepsFingerprint = captureDepsFingerprint(releaseDir);
  } else {
    // Reusing an existing release: its stamped version must BE the prepared
    // one.  The manifest is only transport — the updater's expectedBuild is
    // the authority — so a mismatch is a refusal before the pointer moves,
    // never a post-apply surprise.  An unstamped manifest falls back to the
    // exported package.json version, the same value the runtime would report.
    const manifest = await readRunningReleaseManifest(releaseDir);
    const releaseVersion = manifest?.version
      ?? await readReleasePackageVersion(releaseDir, commit);
    if (!/^\d+\.\d+\.\d+(?:[-+][\w.-]+)?$/.test(releaseVersion)) {
      throw new Error(
        `Existing release ${commit.slice(0, 12)} cannot be trusted: its stamped runtime version is invalid.\u00A0 ` +
          "Discard and re-stage it before retrying.",
      );
    }
    if (releaseVersion !== prepared.version) {
      throw new Error(
        `Existing release ${commit.slice(0, 12)} carries version ${releaseVersion}, but this update prepared ${prepared.version}.  ` +
          "Refusing to point the store at a release whose version was not the validated one; discard and re-stage it first.",
      );
    }
    // An existing release was staged by an earlier run whose custody this
    // run cannot see; snapshotting its own dependency tree would prove only
    // stability, never that the bytes came from the lockfile.  Prove it
    // instead against a FRESH reference installed right now from git objects
    // plus the byte-verified lockfile — source bytes AND dependency scope
    // must both match, or the store never points at it.
    const referenceDir = await (adapters.installReference ?? installReferenceDeps)(config, commit, store.env);
    let referenceFingerprint = null;
    try {
      referenceFingerprint = captureDepsFingerprint(referenceDir);
    } finally {
      await rm(referenceDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }).catch(() => {});
    }
    const verify = adapters.verifyRelease ?? verifyReleaseAgainstCommit;
    const verdict = verify({
      releaseRoot: releaseDir,
      commit,
      repo: config.checkout,
      expectedDepsFingerprint: referenceFingerprint,
    });
    if (!verdict.ok || (referenceFingerprint ? verdict.dependencies !== "verified" : verdict.dependencies !== "absent")) {
      throw new Error(
        `Existing release ${commit.slice(0, 12)} cannot be trusted: ${verdict.ok ? "its dependency scope could not be proven against a fresh install" : verdict.detail}  ` +
          "Discard and re-stage it instead of pointing the store at unproven bytes.",
      );
    }
    trustedDepsFingerprint = referenceFingerprint;
  }
  // The post-apply gates compare the RUNNING release against the fingerprint
  // captured while the updater held the dependency scope known-good, closing
  // the window between install and restart.
  if (previous) {
    previous.releaseDepsFingerprint = trustedDepsFingerprint;
    previous.storeDeployPrepared = commit;
  }
  await (config.storeAdapters?.registerTrustedFingerprint ?? (() => {}))(commit, trustedDepsFingerprint);
  return true;
}

/**
 * The boundary half of the store deploy: preparation already proved the
 * release outside the interruption window, so inside the fence the deploy is
 * the pointer swap and NOTHING else.  It fails closed: an unprepared commit
 * is a hard refusal — never a fallback install with the harness down.  A
 * standalone caller runs prepareStoreReleaseDeploy first, explicitly.
 */
export async function deployStoreReleaseIfBacked(config, prepared, previous, _adapters = {}) {
  const store = await storeHarnessState(config);
  if (store.mode !== "release") return false;
  const commit = prepared.targetCommit;
  if (previous?.storeDeployPrepared !== commit) {
    throw new Error(`Release ${commit.slice(0, 12)} was not prepared outside the boundary by this run; refusing to deploy unprepared (no install inside the fence)`);
  }
  const result = await swapCurrent({ commit, env: store.env });
  if (result.activated !== storeReleasePath(commit, store.env)) {
    throw new Error(`Release store did not activate ${commit.slice(0, 12)}`);
  }
  console.log(`Release store now points at ${commit.slice(0, 12)}.`);
  return true;
}

/**
 * Post-apply, on a store-backed host: the owner process must run from the
 * release the prepared commit was activated into, and that release must
 * verify byte-for-byte against the commit's tree in the checkout.  Both
 * checks are external to the process being checked.
 */
async function assertStoreReleaseRunning(config, prepared, previous) {
  const store = await storeHarnessState(config);
  if (store.mode !== "release") return;
  const owner = await readOwner(config.dataDirectory);
  if (!owner) throw new Error("Updated harness has no live owner record for release verification");
  const root = await runningRootOfPid(owner.pid);
  const physicalRoot = root ? await realpath(root).catch(() => null) : null;
  const expectedRoot = await realpath(storeReleasePath(prepared.targetCommit, store.env)).catch(() => null);
  if (!physicalRoot || !expectedRoot || physicalRoot !== expectedRoot) {
    throw new Error(`Updated harness runs from ${physicalRoot ?? "an unknown root"}, not the activated release ${expectedRoot ?? storeReleasePath(prepared.targetCommit, store.env)}`);
  }
  const verdict = verifyReleaseAgainstCommit({
    releaseRoot: physicalRoot,
    commit: prepared.targetCommit,
    repo: config.checkout,
    expectedDepsFingerprint: previous?.releaseDepsFingerprint ?? null,
  });
  if (!verdict.ok) {
    throw new Error(`Activated release failed byte verification: ${verdict.detail}`);
  }
  // The dependency scope is executable code git never exported: when the
  // updater holds a known-good fingerprint the scope must still match it,
  // and a scope the verifier could not see (unverified while one exists) is
  // a refusal, never a skip.
  if (previous?.releaseDepsFingerprint && verdict.dependencies !== "verified") {
    throw new Error("Activated release's dependency scope changed between install and verification");
  }
}

// The store's own isReleaseDirectory, aliased at import time would shadow
// nothing, but the call sites read better when the check names its subject.
async function isReleaseDirectoryForUpdater(path) {
  return (await readRunningReleaseManifest(path)) !== null;
}

export function authenticatedRuntimeError(runtime, owner, expectedBuild, { requireIdle }) {
  const activeWorkCount = runtime?.activeWorkCount ?? runtime?.activeWork?.count;
  if (runtime?.app !== "botfleet" || runtime?.pid !== owner.pid ||
      runtime?.dataOwner?.pid !== owner.pid || runtime?.dataOwner?.port !== owner.port) {
    return "Authenticated runtime identity does not match the data owner";
  }
  if (typeof runtime.sourceCommit !== "string" || !/^[a-f0-9]{40}$/.test(runtime.sourceCommit)) {
    return "Authenticated runtime did not report an exact source commit";
  }
  if (runtime.sourceDirty !== false) {
    return "Authenticated runtime reports a dirty or unknown source checkout";
  }
  if (expectedBuild && runtime.sourceCommit !== expectedBuild.targetCommit) {
    return `Harness is running ${runtime.sourceCommit.slice(0, 12)}, expected ${expectedBuild.targetCommit.slice(0, 12)}`;
  }
  if (expectedBuild && (runtime.version !== expectedBuild.version || runtime.apiVersion !== expectedBuild.apiVersion ||
      (runtime.uiHash !== null && runtime.uiHash !== expectedBuild.uiHash))) {
    return "Harness runtime identity does not match the prepared application build";
  }
  if (requireIdle && (runtime.safeToRestart !== true || activeWorkCount !== 0)) {
    return `${Number.isInteger(activeWorkCount) ? activeWorkCount : "Unknown"} active operations prevent update`;
  }
  return null;
}

/** The topology reason a port that timed out produces: on a loaded Mac that
 *  is a slow harness, not a wrong one, and worth asking again. */
const TOPOLOGY_UNAVAILABLE = /unavailable or ambiguous/;

async function strictRuntimePreflight(config, expectedBuild, { requireIdle, depsFingerprint = null }) {
  const { state, owner } = await ownerRecordState(config.dataDirectory);
  // A record naming a dead pid is a stopped or crashed harness, not an
  // unadopted one.  Say which it is, so the operator restarts the app instead
  // of looking for a first-adoption procedure that does not exist.
  //
  // Descriptive only, deliberately.  This reason is shared with
  // runtimeIdentityPreflight, and applyPreparedUpdate starts the harness and
  // then polls it, so a dead pid is the expected state on the first poll
  // before the new one has written its own record.  An imperative here would
  // tell the operator to start the app at the exact moment the updater had
  // already started it, and would contradict the caller's own failure text
  // ("Updated harness did not prove its expected build").
  if (state === "stale") {
    return { safe: false, reason: `BotFleet harness (pid ${owner.pid}) is not running` };
  }
  if (state !== "live") return null;
  const listeners = await localListenerPids(owner.port);
  if (listeners.length !== 1 || listeners[0] !== owner.pid) {
    return { safe: false, reason: "Private runtime owner does not own the local listening socket" };
  }
  const response = await requestJson(`http://127.0.0.1:${owner.port}/api/runtime`, {
    headers: harnessAuthorizationHeader(owner),
    accept: [200],
    timeoutMs: PATIENT_REQUEST_MS,
  });
  if (response.kind === "http" && response.status === 404) return null;
  // `transient` marks the answers a slow harness gives: no answer at all, or
  // a health port that timed out.  runtimePreflight asks again for those.
  if (response.kind !== "ok") {
    return { safe: false, transient: true, reason: "Authenticated runtime readiness could not be verified" };
  }
  const runtime = response.body;
  const identityError = authenticatedRuntimeError(runtime, owner, expectedBuild, { requireIdle });
  if (identityError) {
    // A store-backed harness whose runtime cannot self-prove is not refused
    // yet: the updater verifies the running release's bytes itself, against
    // git objects, before it believes or disbelieves anything.
    const storeAdapters = { ...config.storeAdapters };
    if (depsFingerprint && storeAdapters.expectedDepsFingerprint == null) {
      storeAdapters.expectedDepsFingerprint = depsFingerprint;
    }
    const standing = await clearStoreIdentityError(config, owner, runtime, expectedBuild, identityError, { requireIdle }, storeAdapters);
    if (standing) return { safe: false, reason: standing };
  }
  const topology = await healthTopology(config.ports, { timeoutMs: PATIENT_REQUEST_MS, dataDirectory: config.dataDirectory });
  if (!topology.safe || topology.pid !== owner.pid) {
    return {
      safe: false,
      transient: TOPOLOGY_UNAVAILABLE.test(topology.reason || ""),
      reason: topology.reason || "Health endpoints do not share the authenticated runtime owner",
    };
  }
  // A bot's own `sqlite3` or `node` holding the database for a moment is
  // waited out, never signalled, and named if it stays (finding 5).
  const settled = await settledDatabaseHolders(config, owner.pid, { report: config.reportDetail });
  if (!settled.holders) return { safe: false, reason: settled.reason };
  const holders = settled.holders;
  if (holders.length !== 1 || holders[0] !== owner.pid) {
    return { safe: false, reason: `Database ownership is ambiguous (${holders.length} live holders)` };
  }
  return { safe: true, mode: "authenticated", pid: owner.pid, port: owner.port, runtime, holders, health: topology.health };
}

/** How long a preflight keeps asking a harness that does not answer. */
export const DEFAULT_PREFLIGHT_RETRY_MS = 60_000;

/**
 * Ask again while the answer is only "too slow to tell", with backoff, inside
 * a bounded window.  A loaded Mac (load average in the hundreds) can miss a
 * three-second request now and then, and one missed request used to abort the
 * whole apply.  A definitive answer — wrong identity, two database holders,
 * no harness — returns at once, and so does the last attempt in the window.
 */
export async function retryTransient(attempt, {
  windowMs = DEFAULT_PREFLIGHT_RETRY_MS,
  now = Date.now,
  wait = sleep,
  firstDelayMs = 1_000,
  maxDelayMs = 10_000,
} = {}) {
  const deadline = now() + Math.max(0, windowMs);
  let delay = firstDelayMs;
  for (;;) {
    const result = await attempt();
    const remaining = deadline - now();
    if (!result?.transient || remaining <= 0) return result;
    await wait(Math.min(delay, remaining));
    delay = Math.min(maxDelayMs, delay * 2);
  }
}

/** The non-interrupting mode: zero, or how long `--wait-for-idle` waits. */
function waitForIdleFor(config) {
  const value = config?.waitForIdleMs;
  return Number.isFinite(value) && value > 0 ? value : 0;
}

function forcedRun(config) {
  return Boolean(config?.force || process.env.BOTFLEET_FORCE === "1");
}

/** How the fence step treats work in flight.  See `usage()`.  `now` is one
 *  plain ask with no hold and no grace (a rollback under --wait-for-idle). */
export function fenceMode(config) {
  if (config?.fenceNow === "force") return "force";
  if (config?.fenceNow === "idle") return "now";
  if (forcedRun(config)) return "force";
  return waitForIdleFor(config) > 0 ? "wait-for-idle" : "grace";
}

/**
 * The fence a rollback takes on the replacement: at once, never the hold,
 * grace and pause cycle an update runs.  A replacement that failed its checks
 * should not keep its work waiting 60 seconds before it is paused, and under
 * --wait-for-idle it could otherwise wait hours.  So the forced quiesce runs
 * straight away (the replacement's work is saved and the restored build
 * resumes it) — except under --wait-for-idle, the opt-in that never
 * interrupts: there it asks once, and a busy replacement defers the rollback
 * with a recovery receipt rather than being interrupted.
 */
export function rollbackFenceConfig(config) {
  return { ...config, fenceNow: waitForIdleFor(config) > 0 ? "idle" : "force" };
}

export async function runtimePreflight(config, expectedBuild, adapters = {}, { depsFingerprint = null } = {}) {
  // Work in flight is never a reason to stop here: the fence step decides
  // what happens to it.  What this checks is that the harness is the one this
  // Mac owns, and a harness too slow to say so is asked again.
  const strict = await retryTransient(
    () => (adapters.strictPreflight ?? strictRuntimePreflight)(config, expectedBuild, { requireIdle: false, depsFingerprint }),
    {
      windowMs: Number.isFinite(config?.preflightRetryMs) ? config.preflightRetryMs : DEFAULT_PREFLIGHT_RETRY_MS,
      now: adapters.now,
      wait: adapters.sleep,
    },
  );
  if (strict) return strict;
  return { safe: false, reason: "Runtime does not expose complete authenticated readiness; manual first adoption is required" };
}

async function runtimeIdentityPreflight(config, expectedBuild, { depsFingerprint = null } = {}) {
  const strict = await strictRuntimePreflight(config, expectedBuild, { requireIdle: false, depsFingerprint });
  return strict || { safe: false, reason: "Expected build does not expose authenticated runtime identity" };
}

/** How long running work gets to finish on its own before it is paused. */
export const DEFAULT_GRACE_MS = 60_000;
/** How long `--wait-for-idle` waits when no minutes are given. */
export const DEFAULT_WAIT_FOR_IDLE_MS = 20 * 60_000;
/** After the grace, how long the updater keeps trying to pause work that the
 *  harness will not interrupt — a live room turn — before it gives up. */
export const DEFAULT_ROOM_WAIT_MS = 5 * 60_000;
const DEFAULT_DRAIN_POLL_MS = 5_000;
/** Between two forced attempts the harness refused for something other than
 *  a room turn: each one interrupts and resumes, so they are spaced out. */
const FORCE_RETRY_MS = 30_000;
/** A forced quiesce interrupts every busy bot and waits up to 15 s for them
 *  to settle, so its answer can take a while on a loaded Mac. */
const FORCED_QUIESCE_TIMEOUT_MS = 90_000;
const QUIESCE_TIMEOUT_MS = 20_000;
/** How long the hold keeps polling a harness that has stopped answering. */
const DRAIN_SILENCE_LIMIT_MS = 60_000;

function plural(count, one, many = `${one}s`) {
  return `${count} ${count === 1 ? one : many}`;
}

/** "20 minutes", "1 minute", "45 seconds": a window as a person says it. */
export function describeWindow(ms) {
  if (ms >= 60_000 && ms % 60_000 === 0) return plural(ms / 60_000, "minute");
  if (ms >= 60_000) return plural(Math.round(ms / 6_000) / 10, "minute");
  return plural(Math.max(1, Math.round(ms / 1_000)), "second");
}

/** The refusal `--wait-for-idle` ends with when bots stay busy. */
export function waitForIdleTimeoutMessage(ms) {
  return `Bots were still busy after ${describeWindow(ms)}; nothing was interrupted.  `
    + "Try again later, or run without --wait-for-idle to pause and resume them.";
}

/** The refusal the default mode ends with when work would not pause.  The
 *  one known cause is a room conversation, which is never interrupted. */
export function pauseTimeoutMessage(ms, runtime) {
  const rooms = Number.isInteger(runtime?.drain?.rooms) ? runtime.drain.rooms : 0;
  if (rooms > 0) {
    return `A room conversation was still running after ${describeWindow(ms)}, and a room turn cannot be paused `
      + "without repeating it, so the update did not start.  Nothing was interrupted.  Try again when the room is quiet.";
  }
  return `BotFleet could not pause its work within ${describeWindow(ms)}, so the update did not start.  `
    + "Anything it paused was resumed.  Try again in a few minutes.";
}

/** What the update is waiting for, for the progress record and the terminal.
 *  `runtime` is a `/api/runtime` or quiesce answer: a drain-capable harness
 *  reports `drain`, an older one only `activeWorkCount`. */
export function drainProgressDetail(runtime, phase = "wait") {
  const drain = runtime?.drain;
  const bots = Number.isInteger(drain?.bots) ? drain.bots : 0;
  const rooms = Number.isInteger(drain?.rooms) ? drain.rooms : 0;
  const inFlight = Number.isInteger(drain?.inFlight) ? drain.inFlight
    : Number.isInteger(runtime?.activeWorkCount) ? runtime.activeWorkCount : null;
  if (phase === "pause") {
    if (rooms > 0) return `Waiting for ${plural(rooms, "room conversation")} to finish`;
    return bots > 0 ? `Pausing ${plural(bots, "bot")} to resume after the update` : "Pausing work to resume after the update";
  }
  if (bots > 0) return `Waiting for ${plural(bots, "bot")} to finish`;
  if (inFlight !== null && inFlight > 0) return `Waiting for ${plural(inFlight, "operation")} to finish`;
  return "Waiting for work in flight to finish";
}

/**
 * Whether a runtime answer shows a fence this run may use: up, and settled.
 *
 * A forced quiesce still interrupting and saving work can still roll back, so
 * a fence is only usable once the harness says it settled (`fencing: false`).
 * The harness installed before this updater never reports `fencing`, and it
 * raises `quiescing` BEFORE it starts interrupting, so for it the only proof
 * of a settled fence is the work count itself: nothing in flight.  One rule
 * for every path that can meet a fence — a forced answer, a second forced
 * ask, and a fence discovered after an answer was lost.
 */
export function fenceUsable(body) {
  if (body?.quiescing !== true) return false;
  if (body.fencing === false) return true;
  if (body.fencing === true) return false;
  return body.safeToRestart === true && body.activeWorkCount === 0;
}

/** Whether a runtime answer shows a forced quiesce still interrupting and
 *  saving work: the opposite of a settled fence, for a fence that is up. */
export function fenceStillSettling(body) {
  return body?.quiescing === true && !fenceUsable(body);
}

/** A fenced quiesce answer this run may use. */
function runtimeQuiesced(response) {
  return response?.kind === "ok" && response.status === 200 && fenceUsable(response.body);
}

const STOPPED_HOLDING = "BotFleet stopped holding new work before the update could start; nothing was interrupted.  Try again.";

/** How long the harness keeps a fence this run took without hearing from it
 *  (server/index.ts `armFenceLease`).  Long enough for a loaded Mac to miss a
 *  few renewals; short enough that an updater killed between the fence and
 *  the shutdown does not leave every bot refused for long. */
export const FENCE_LEASE_MS = 3 * 60_000;
/** How often this run renews it, from the fence until the harness is gone. */
export const FENCE_LEASE_RENEW_MS = 20_000;
const LEASE_QUERY = `leaseMs=${FENCE_LEASE_MS}`;

/**
 * SIGINT and SIGTERM, watched for the whole fence step: the hold, every
 * request (one that fences after the signal arrived included), the pause,
 * and the checks after the fence.  A signal anywhere in that window lifts
 * what this run took — hold, fence, or a forced quiesce still settling — and
 * ends the run with a refusal, instead of killing the updater with BotFleet
 * fenced until someone runs `unquiesce`.  A listener replaces Node's default
 * exit for these signals, which is why the run must end by returning: every
 * path out of the step checks `stoppedBy`.
 */
export function watchStopSignals(signals) {
  let stoppedBy = null;
  const wakers = new Set();
  const listeners = ["SIGINT", "SIGTERM"].map((signal) => {
    const listener = () => {
      stoppedBy ??= signal;
      // Each wake removes itself; deleting the visited entry is safe in a Set.
      for (const wake of wakers) wake();
    };
    signals?.on?.(signal, listener);
    return [signal, listener];
  });
  return {
    get stoppedBy() {
      return stoppedBy;
    },
    /** `sleepFor`, cut short by a signal. */
    sleeper(sleepFor) {
      return (ms) => new Promise((resolve) => {
        if (stoppedBy) return resolve();
        const wake = () => {
          wakers.delete(wake);
          resolve();
        };
        wakers.add(wake);
        sleepFor(ms).then(wake, wake);
      });
    },
    dispose() {
      for (const [signal, listener] of listeners) signals?.off?.(signal, listener);
    },
  };
}

/**
 * Keep the fence's lease alive from the moment this run holds the fence until
 * it lets go or the harness that holds it is gone: refused, restarted (a new
 * nonce), or the fence down.  Renews at once, which also arms a lease the
 * fence answer did not carry.  Runs past the fence step on purpose: the
 * harness lives on through `quiesce` until bootout or SIGTERM reaches it, and
 * an updater killed in between must not leave it fenced.  Only ever started
 * on a harness that reports `lease`: one that predates it would read the
 * renewal as a plain quiesce.  `stop()` waits for a renewal in flight, so a
 * release that follows can never be overtaken by one.
 */
export function keepFenceLease(owner, {
  request = requestJson,
  leaseMs = FENCE_LEASE_MS,
  everyMs = FENCE_LEASE_RENEW_MS,
  setTimer = setTimeout,
  clearTimer = clearTimeout,
} = {}) {
  const url = `http://127.0.0.1:${owner.port}/api/runtime/quiesce?renew=1&leaseMs=${leaseMs}`;
  const headers = harnessAuthorizationHeader(owner);
  let stopped = false;
  let timer = null;
  let inFlight = Promise.resolve();
  let renewals = 0;
  const renew = () => {
    timer = null;
    if (stopped) return;
    renewals += 1;
    inFlight = Promise.resolve()
      .then(() => request(url, { method: "POST", headers, accept: [200], timeoutMs: QUIESCE_TIMEOUT_MS }))
      .then((answer) => {
        const gone = answer.kind === "http" || answer.kind === "none" ||
          (answer.kind === "ok" && (answer.body?.pid !== owner.pid || answer.body?.quiescing !== true));
        if (gone) stopped = true;
      }, () => {})
      .finally(() => {
        if (stopped) return;
        timer = setTimer(renew, everyMs);
        timer?.unref?.();
      });
  };
  renew();
  return {
    get active() {
      return !stopped;
    },
    get renewals() {
      return renewals;
    },
    async stop() {
      stopped = true;
      if (timer) clearTimer(timer);
      timer = null;
      await inFlight;
    },
  };
}

/**
 * Hold new work, give the work in flight its window, then take the fence.
 *
 * Resolves `{ ok: true, response, forced }` with the fenced quiesce answer,
 * or `{ ok: false, reason }` having released whatever it held.  Every way
 * out that is not a fence lifts the hold: the window closing, a signal, a
 * harness that stops answering.  The harness's own lease is the backstop for
 * an updater killed outright (server/update-drain.ts).
 *
 * `grace` (the default): work in flight gets `windowMs` to finish on its own;
 * whatever is still running is then paused with the forced quiesce, saved to
 * pending-update-resume.json and resumed after the restart.  The forced path
 * still will not interrupt a live room turn, so for up to `roomWaitMs` more
 * the updater waits for rooms to go quiet and asks again.
 *
 * `wait-for-idle`: the opt-in that never interrupts.  When `windowMs` runs
 * out with bots still busy, it lets everything go and refuses.
 *
 * A harness that predates drains answers the first request as a plain
 * quiesce, fenced when idle and refused when busy, with no `draining` field.
 * That is the first update to carry this code, so it is not an error: the
 * wait retries the plain fence, and the grace mode then forces as before.
 */
async function holdAndFence(config, owner, deps) {
  const { request, now, pause: sleepFor, report, releaseAdmission, stop, mode, windowMs, roomWaitMs, pollMs } = deps;
  const base = `http://127.0.0.1:${owner.port}`;
  const headers = harnessAuthorizationHeader(owner);
  const quiesce = (query = "", timeoutMs = QUIESCE_TIMEOUT_MS) => request(`${base}/api/runtime/quiesce${query}`, {
    method: "POST",
    headers,
    accept: [200, 409],
    timeoutMs,
  });
  // Every request that can raise the fence asks for its lease.
  const fenceQuiesce = () => quiesce(`?${LEASE_QUERY}`);
  let forcedYet = false;
  const forceQuiesce = () => {
    forcedYet = true;
    return quiesce(`?force=true&${LEASE_QUERY}`, FORCED_QUIESCE_TIMEOUT_MS);
  };
  const pause = stop.sleeper(sleepFor);
  // A signal: lift whatever this run may hold — the hold, a fence an answer
  // raised after the signal arrived, or a forced quiesce still settling
  // (the release waits for it) — and end the run.
  const stopped = async () => {
    const reason = `Stopped by ${stop.stoppedBy} before the update started; `
      + (forcedYet ? "anything paused was resumed." : "nothing was interrupted.");
    try {
      await releaseAdmission(config);
      return { ok: false, reason };
    } catch (error) {
      return {
        ok: false,
        reason: `${reason}  Releasing BotFleet also failed; run update-botfleet.sh unquiesce: ${error instanceof Error ? error.message : String(error)}`,
      };
    }
  };
  const waitDeadline = now() + windowMs;
  const finalDeadline = mode === "grace" ? waitDeadline + roomWaitMs : waitDeadline;
  // The harness holds a little past the updater's whole window, so its lease
  // never runs out under a run that is still deciding.
  const first = await retryTransient(async () => {
    const answer = await quiesce(`?drain=1&timeoutMs=${Math.max(1_000, finalDeadline - now())}`);
    return { ...answer, transient: answer.kind === "unavailable" && !stop.stoppedBy };
  }, { windowMs: DRAIN_SILENCE_LIMIT_MS, now, wait: pause });
  if (stop.stoppedBy) return stopped();
  if (first.kind !== "ok") {
    // The harness may have started holding and only the answer was lost:
    // let go of whatever it holds rather than leave automations waiting on a
    // lease nobody will collect.
    const reason = "Runtime admission fence could not be established";
    try {
      await releaseAdmission(config);
      return { ok: false, reason };
    } catch {
      return { ok: false, reason: `${reason}.  If BotFleet is holding new work, run update-botfleet.sh unquiesce.` };
    }
  }
  if (runtimeQuiesced(first)) return { ok: true, response: first, forced: false };
  const draining = first.body?.draining === true;
  let holding = draining;
  const release = async (reason) => {
    if (!holding) return { ok: false, reason };
    try {
      await releaseAdmission(config);
      holding = false;
      return { ok: false, reason };
    } catch (error) {
      return {
        ok: false,
        reason: `${reason}  Releasing the held work also failed; run update-botfleet.sh unquiesce: ${error instanceof Error ? error.message : String(error)}`,
      };
    }
  };

  {
    let last = first.body;
    let phase = "wait";
    let silentSince = null;
    let nextForceAt = 0;
    let lastDetail = null;
    for (;;) {
      if (stop.stoppedBy) return stopped();
      if (phase === "wait" && draining && last?.draining === true && last.drain?.inFlight === 0) {
        // Nothing in flight: ask for the fence.  Work can land between the
        // poll and this request; the harness then keeps holding and answers
        // 409, and this simply goes round again.
        const fenced = await fenceQuiesce();
        // A signal that arrived while this was in flight wins over the fence.
        if (stop.stoppedBy) return stopped();
        if (runtimeQuiesced(fenced)) {
          holding = false;
          return { ok: true, response: fenced, forced: false };
        }
        if (fenced.kind === "ok") last = fenced.body;
        if (fenced.kind === "ok" && fenced.body?.draining !== true) {
          holding = false;
          return { ok: false, reason: STOPPED_HOLDING };
        }
      }
      if (phase === "wait" && now() >= waitDeadline) {
        if (mode !== "grace") return release(waitForIdleTimeoutMessage(windowMs));
        phase = "pause";
      }
      if (phase === "pause") {
        const rooms = Number.isInteger(last?.drain?.rooms) ? last.drain.rooms : 0;
        // A live room turn refuses the forced quiesce without touching
        // anything, so asking while one runs only costs a request; an older
        // harness cannot say, so it is simply asked.
        // Never a second forced ask while the first is still fencing.
        if (rooms === 0 && now() >= nextForceAt && last?.fencing !== true) {
          const forced = await forceQuiesce();
          if (stop.stoppedBy) return stopped();
          if (runtimeQuiesced(forced)) {
            holding = false;
            return { ok: true, response: forced, forced: true };
          }
          if (forced.kind === "ok") {
            last = forced.body;
            // A refusal with no room turn interrupted and resumed work; do
            // not churn through that again straight away.
            if (!(Number.isInteger(last?.drain?.rooms) && last.drain.rooms > 0)) nextForceAt = now() + FORCE_RETRY_MS;
          } else {
            // No answer in time.  The harness may still be fencing; the next
            // ask either collects the fence or is refused, so just go round.
            nextForceAt = now() + pollMs;
          }
        }
        if (now() >= finalDeadline) return release(pauseTimeoutMessage(windowMs + roomWaitMs, last));
      }
      const detail = drainProgressDetail(last, phase);
      if (detail !== lastDetail) {
        lastDetail = detail;
        report(detail);
      }
      const deadline = phase === "wait" ? waitDeadline : finalDeadline;
      await pause(Math.max(0, Math.min(pollMs, deadline - now())));
      if (stop.stoppedBy) continue;
      if (!draining) {
        // An older harness: nothing is held, so there is nothing to poll.
        // While waiting, retry the plain fence for an idle moment; the pause
        // phase above asks for the forced one itself.
        if (phase === "wait") {
          const retried = await fenceQuiesce();
          if (stop.stoppedBy) return stopped();
          if (runtimeQuiesced(retried)) return { ok: true, response: retried, forced: false };
          if (retried.kind === "ok") last = retried.body;
        }
        continue;
      }
      const polled = await request(`${base}/api/runtime`, { headers, accept: [200], timeoutMs: QUIESCE_TIMEOUT_MS });
      if (stop.stoppedBy) return stopped();
      if (polled.kind !== "ok") {
        silentSince ??= now();
        if (now() - silentSince >= DRAIN_SILENCE_LIMIT_MS) {
          return release("BotFleet stopped answering while the update waited for bots to finish; nothing was interrupted.");
        }
        continue;
      }
      silentSince = null;
      if (polled.body?.pid !== owner.pid) {
        holding = false;
        return { ok: false, reason: STOPPED_HOLDING };
      }
      if (polled.body?.quiescing === true) {
        // An ask whose answer timed out on this side landed on that one.  A
        // forced fence still interrupting and saving work is not usable yet
        // (it can still roll back), so wait for it to settle; a settled one
        // is this run's fence (`fenceUsable`).  Only a harness that says it
        // settled skips the idle check: it raises the fence idle, or having
        // saved what it interrupted.
        if (!fenceUsable(polled.body)) {
          last = polled.body;
          continue;
        }
        holding = false;
        return { ok: true, response: { kind: "ok", status: 200, body: polled.body }, forced: polled.body.fencing === false };
      }
      if (polled.body?.draining !== true) {
        // The lease ran out, something released it, or the harness restarted.
        // Whatever it held is running again, so there is nothing to release.
        holding = false;
        return { ok: false, reason: STOPPED_HOLDING };
      }
      last = polled.body;
    }
  }
}

/**
 * `--force`: one forced quiesce, watched to its end.  A forced quiesce can take
 * a while (it interrupts every busy bot and waits for them to settle), and on a
 * loaded Mac its answer can miss the timeout while the harness carries on.
 * Asking again would only be told "already fencing", so the runtime is read
 * until the fence settles one way or the other.  Resolves the settled answer,
 * or `{ kind: "unavailable" }` when it never could tell.
 */
async function forceFence(owner, { request, now, wait, pollMs, stop }) {
  const base = `http://127.0.0.1:${owner.port}`;
  const headers = harnessAuthorizationHeader(owner);
  const answer = await request(`${base}/api/runtime/quiesce?force=true&${LEASE_QUERY}`, {
    method: "POST",
    headers,
    accept: [200, 409],
    timeoutMs: FORCED_QUIESCE_TIMEOUT_MS,
  });
  // A signal that arrived while the forced quiesce ran wins over its fence.
  if (stop?.stoppedBy) return { kind: "stopped" };
  if (runtimeQuiesced(answer)) return answer;
  if (answer.kind === "ok" && answer.body?.quiescing !== true) return answer;
  const deadline = now() + FORCED_QUIESCE_TIMEOUT_MS;
  const interval = Number.isFinite(pollMs) && pollMs > 0 ? pollMs : DEFAULT_DRAIN_POLL_MS;
  while (now() < deadline) {
    await wait(Math.min(interval, Math.max(0, deadline - now())));
    if (stop?.stoppedBy) return { kind: "stopped" };
    const polled = await request(`${base}/api/runtime`, { headers, accept: [200], timeoutMs: QUIESCE_TIMEOUT_MS });
    if (stop?.stoppedBy) return { kind: "stopped" };
    if (polled.kind !== "ok" || polled.body?.pid !== owner.pid) continue;
    if (polled.body?.fencing === true) continue;
    // No fence: the forced quiesce rolled itself back (or never started).
    if (polled.body?.quiescing !== true) return { kind: "ok", status: 409, body: polled.body };
    // A fence is only collected once it is settled: the harness says so, or
    // (one that predates `fencing`) nothing is left in flight.  The installed
    // harness raises its fence before it interrupts anything, so a fence seen
    // with work still counted may yet roll back.
    if (fenceUsable(polled.body)) return { kind: "ok", status: 200, body: polled.body };
  }
  return { kind: "unavailable", reason: "forced quiesce did not settle" };
}

export async function fenceRuntimeAdmission(config, adapters = {}) {
  const readRuntimeOwner = adapters.readOwner ?? readOwner;
  const request = adapters.requestJson ?? requestJson;
  const inspectTopology = adapters.healthTopology ?? healthTopology;
  const inspectHolders = adapters.sqliteHolders ?? sqliteHolders;
  const now = adapters.now ?? Date.now;
  const wait = adapters.sleep ?? sleep;
  const releaseAdmission = adapters.releaseRuntimeAdmission ??
    ((cfg) => releaseRuntimeAdmission(cfg, { readOwner: readRuntimeOwner, requestJson: request, now, sleep: wait }));
  const owner = await readRuntimeOwner(config.dataDirectory);
  if (!owner) return { safe: false, reason: "Authenticated runtime owner is unavailable for the admission fence" };
  // One watcher for the whole fenced window (finding 6): from the first ask to
  // the last check after the fence.  Handed back to Node's default the moment
  // this step returns, by which time the run either holds a leased fence or
  // has let go of everything.
  const stop = watchStopSignals(adapters.signals === undefined ? process : adapters.signals);
  try {
    return await fenceWithin(config, owner, {
      request, inspectTopology, inspectHolders, now, wait, releaseAdmission, stop, adapters,
    });
  } finally {
    stop.dispose();
  }
}

async function fenceWithin(config, owner, { request, inspectTopology, inspectHolders, now, wait, releaseAdmission, stop, adapters }) {
  const pause = stop.sleeper(wait);
  const mode = fenceMode(config);
  const stopReason = (what) => `Stopped by ${stop.stoppedBy} before the update started; ${what}`;
  let response;
  let forced = mode === "force";
  if (mode === "force" || mode === "now") {
    response = mode === "force"
      ? await forceFence(owner, { request, now, wait: pause, pollMs: config?.drainPollMs, stop })
      : await request(`http://127.0.0.1:${owner.port}/api/runtime/quiesce?${LEASE_QUERY}`, {
        method: "POST",
        headers: harnessAuthorizationHeader(owner),
        accept: [200, 409],
        timeoutMs: QUIESCE_TIMEOUT_MS,
      });
    if (stop.stoppedBy || response.kind !== "ok") {
      // A signal, or no answer and the harness may be fenced: never leave it
      // that way.  The release waits for a forced quiesce still settling.
      const reason = stop.stoppedBy
        ? stopReason(mode === "force" ? "the fence was released and anything paused was resumed." : "nothing was interrupted.")
        : "Runtime admission fence could not be established";
      try {
        await releaseAdmission(config);
        return { safe: false, reason };
      } catch {
        return { safe: false, reason: `${reason}${stop.stoppedBy ? "" : "."}  If BotFleet is fenced, run update-botfleet.sh unquiesce.` };
      }
    }
  } else {
    const atLeastZero = (value, fallback) => (Number.isFinite(value) && value >= 0 ? value : fallback);
    const held = await holdAndFence(config, owner, {
      request,
      releaseAdmission,
      mode,
      windowMs: mode === "grace" ? atLeastZero(config?.graceMs, DEFAULT_GRACE_MS) : waitForIdleFor(config),
      roomWaitMs: atLeastZero(config?.roomWaitMs, DEFAULT_ROOM_WAIT_MS),
      pollMs: Number.isFinite(config?.drainPollMs) && config.drainPollMs > 0 ? config.drainPollMs : DEFAULT_DRAIN_POLL_MS,
      now,
      pause: wait,
      report: adapters.report ?? config?.reportDetail ?? (() => {}),
      stop,
    });
    if (!held.ok) return { safe: false, reason: held.reason };
    response = held.response;
    forced = held.forced;
  }
  if (response.kind !== "ok") return { safe: false, reason: "Runtime admission fence could not be established" };
  const runtime = response.body;
  const fenceHeld = response.status === 200 && runtime?.quiescing === true;
  // The fence's lease, renewed from now until this run lets go or the harness
  // is gone.  Only a harness that reports `lease` gets renewals.
  const lease = fenceHeld && runtime && Object.hasOwn(runtime, "lease")
    ? keepFenceLease(owner, { request, setTimer: adapters.setTimer, clearTimer: adapters.clearTimer })
    : null;
  const refuseAfterFence = async (reason) => {
    await lease?.stop();
    if (!fenceHeld) return { safe: false, reason };
    try {
      await releaseAdmission(config);
      return { safe: false, reason };
    } catch (error) {
      return {
        safe: false,
        reason: `${reason}.  Admission recovery also failed; run update-botfleet.sh unquiesce before retrying: ${error instanceof Error ? error.message : String(error)}`,
      };
    }
  };
  const stoppedAfterFence = () => refuseAfterFence(stopReason("the fence was released and anything paused was resumed."));
  if (stop.stoppedBy) return stoppedAfterFence();
  // A fence taken without forcing must be idle on the harness's own terms;
  // a forced one has interrupted and saved whatever was running.
  const identityError = authenticatedRuntimeError(runtime, owner, undefined, { requireIdle: !forced });
  if (identityError || !fenceHeld) {
    return refuseAfterFence(identityError || "Runtime refused the admission fence because work is active");
  }
  let topology;
  let settled;
  try {
    [topology, settled] = await Promise.all([
      retryTransient(async () => {
        const result = await inspectTopology(config.ports, { dataDirectory: config.dataDirectory });
        return { ...result, transient: !stop.stoppedBy && !result.safe && TOPOLOGY_UNAVAILABLE.test(result.reason || "") };
      }, { windowMs: 30_000, now, wait: pause }),
      // A bot's own tool holding the database for a moment is waited out,
      // never signalled, and named if it stays (finding 5).
      settledDatabaseHolders(config, owner.pid, {
        inspect: inspectHolders,
        identify: adapters.processIdentity ?? {},
        now,
        wait: pause,
        report: adapters.report ?? config?.reportDetail,
        stopped: () => Boolean(stop.stoppedBy),
      }),
    ]);
  } catch {
    if (stop.stoppedBy) return stoppedAfterFence();
    return refuseAfterFence("Runtime ownership could not be verified after the admission fence");
  }
  if (stop.stoppedBy) return stoppedAfterFence();
  if (!topology.safe || topology.pid !== owner.pid) {
    return refuseAfterFence(topology.reason || "Health endpoints do not share the fenced runtime owner");
  }
  if (!settled.holders) return refuseAfterFence(settled.reason);
  const holders = settled.holders;
  if (holders.length !== 1 || holders[0] !== owner.pid) {
    return refuseAfterFence(`Database ownership is ambiguous after admission fence (${holders.length} live holders)`);
  }
  return { safe: true, mode: "authenticated", pid: owner.pid, port: owner.port, runtime, holders, health: topology.health, lease };
}

/** How long a release waits for a forced quiesce the harness says is settling. */
const RELEASE_SETTLE_MS = FORCED_QUIESCE_TIMEOUT_MS;
/** How long it waits on a harness that predates `fencing` and still counts
 *  work under its fence: it may be interrupting, or rolling back. */
const LEGACY_RELEASE_SETTLE_MS = 30_000;
const RELEASE_POLL_MS = 1_000;

/**
 * Stand the fence down, or lift the hold, and confirm it.
 *
 * Never while a forced quiesce is still settling: a release that lands
 * mid-settle used to stand the fence down under it, so its resume snapshot
 * and held messages landed on an unfenced harness — bots latched stopped,
 * cancelled routine runs left cancelled, held sends waiting for a restart
 * that was not coming.  So this waits for the settle first (bounded), and a
 * harness that still defers the release (`releasePending`) is watched until
 * it has honoured it.  Every caller gets the wait: a hold given up on, a
 * fence refused after its checks, the `--force` give-up, and `unquiesce`.
 */
export async function releaseRuntimeAdmission(config, adapters = {}) {
  const readRuntimeOwner = adapters.readOwner ?? readOwner;
  const request = adapters.requestJson ?? requestJson;
  const now = adapters.now ?? Date.now;
  const wait = adapters.sleep ?? sleep;
  const owner = await readRuntimeOwner(config.dataDirectory);
  if (!owner) throw new Error("Authenticated runtime owner is unavailable for admission recovery");
  const base = `http://127.0.0.1:${owner.port}`;
  const headers = harnessAuthorizationHeader(owner);
  const read = () => request(`${base}/api/runtime`, { headers, accept: [200], timeoutMs: QUIESCE_TIMEOUT_MS });
  /** Poll while `still` holds, up to a window chosen from the first answer.
   *  Resolves the last answer read, or null when none came. */
  const watch = async (still, windowFor) => {
    let deadline = null;
    let last = null;
    for (;;) {
      const answer = await read();
      if (answer.kind !== "ok") {
        // A harness too slow to say: the release itself retries, so go on.
        if (deadline === null) return last;
      } else {
        last = answer.body;
        if (!still(answer.body)) return answer.body;
        deadline ??= now() + windowFor(answer.body);
      }
      if (now() >= deadline) return last;
      await wait(Math.min(RELEASE_POLL_MS, Math.max(0, deadline - now())));
    }
  };
  const settleWindow = (body) => (body?.fencing === true ? RELEASE_SETTLE_MS : LEGACY_RELEASE_SETTLE_MS);
  await watch(fenceStillSettling, settleWindow);
  // Releasing is the one request that must not be lost to a slow harness:
  // a fence or a hold left behind keeps every bot on this Mac waiting.
  const response = await retryTransient(async () => {
    const answer = await request(`${base}/api/runtime/quiesce`, {
      method: "DELETE",
      headers,
      accept: [200],
      timeoutMs: QUIESCE_TIMEOUT_MS,
    });
    return { ...answer, transient: answer.kind === "unavailable" };
  }, { windowMs: 30_000, now, wait });
  let body = response.kind === "ok" ? response.body : null;
  if (body && (body.releasePending === true || body.fencing === true)) {
    // Still settling after all: the harness keeps the release and honours it
    // the moment the forced quiesce settles.  Watch it land.
    body = await watch(
      (current) => current?.quiescing !== false || current?.draining === true || current?.fencing === true,
      () => RELEASE_SETTLE_MS,
    );
  }
  if (body?.quiescing !== false || body?.draining === true) {
    throw new Error("Runtime admission fence could not be released");
  }
}

async function signatureIdentity(bundlePath, { allowLegacyBundleId = false, skipSealVerify = false } = {}) {
  // A --force update already copied local Resources changes aside.  The seal
  // on those files is then expected to fail, and the candidate is still
  // verified on its own.  Every other install still verifies the live seal.
  if (!skipSealVerify) await run("codesign", ["--verify", "--deep", "--strict", bundlePath]);
  const details = await run("codesign", ["-dvv", bundlePath], { allowFailure: true });
  const text = `${details.stdout}\n${details.stderr}`;
  const teamIdentifier = text.match(/^TeamIdentifier=(.+)$/m)?.[1]?.trim();
  const identifier = text.match(/^Identifier=(.+)$/m)?.[1]?.trim();
  const acceptedBundleIds = allowLegacyBundleId
    ? [EXPECTED_BUNDLE_ID, LEGACY_BUNDLE_ID]
    : [EXPECTED_BUNDLE_ID];
  if (teamIdentifier !== EXPECTED_TEAM_ID || !acceptedBundleIds.includes(identifier)) {
    throw new Error(`BotFleet signature identity mismatch (team ${teamIdentifier || "missing"}, bundle ${identifier || "missing"})`);
  }
  const requirement = await run("codesign", ["-dr", "-", bundlePath], { allowFailure: true });
  const designatedRequirement = designatedRequirementFromOutput(`${requirement.stdout}\n${requirement.stderr}`);
  if (!designatedRequirement.includes(`identifier "${identifier}"`) ||
      !designatedRequirement.includes(`certificate leaf[subject.OU] = ${EXPECTED_TEAM_ID}`)) {
    throw new Error("BotFleet designated signing requirement is missing its stable bundle or team identity");
  }
  return { teamIdentifier, bundleIdentifier: identifier, designatedRequirement: sha256(designatedRequirement) };
}

export function shouldExportSafeStorageBeforeRename(installedBundleId, candidateBundleId) {
  return installedBundleId === LEGACY_BUNDLE_ID && candidateBundleId === EXPECTED_BUNDLE_ID;
}

export function applicationIdentitiesCanTransition(installed, candidate) {
  if (candidate.teamIdentifier !== EXPECTED_TEAM_ID || installed.teamIdentifier !== EXPECTED_TEAM_ID) return false;
  const sameRequirement = installed.designatedRequirement === candidate.designatedRequirement;
  // Transition release only: a legacy-ID candidate (what main builds until the
  // rename lands) may replace a legacy-ID install with the same designated
  // requirement -- exactly the pre-transition rule.  It may never replace a
  // renamed install (no identity downgrade).
  if (candidate.bundleIdentifier === LEGACY_BUNDLE_ID) {
    return installed.bundleIdentifier === LEGACY_BUNDLE_ID && sameRequirement;
  }
  return candidate.bundleIdentifier === EXPECTED_BUNDLE_ID &&
    (installed.bundleIdentifier === EXPECTED_BUNDLE_ID || installed.bundleIdentifier === LEGACY_BUNDLE_ID) &&
    (installed.bundleIdentifier === LEGACY_BUNDLE_ID || sameRequirement);
}

export function designatedRequirementFromOutput(outputText) {
  return outputText
    .split("\n")
    .find((line) => line.startsWith("designated => "))
    ?.trim() || "";
}

export async function validateBuiltBundle(bundlePath, expectedCommit) {
  if (!(await exists(bundlePath))) throw new Error(`Packaged app is missing: ${bundlePath}`);
  const details = await lstat(bundlePath);
  if (!details.isDirectory() || details.isSymbolicLink()) {
    throw new Error(`Packaged app must be a real directory: ${bundlePath}`);
  }
  const build = await parseJsonFile(join(bundlePath, BUILD_MANIFEST_RELATIVE), "Packaged build manifest");
  if (build?.sourceCommit !== expectedCommit || !/^[a-f0-9]{40}$/.test(build?.sourceCommit || "")) {
    throw new Error("Packaged app does not contain the expected source commit");
  }
  if (build.app !== "botfleet" || build.sourceDirty !== false ||
      typeof build.version !== "string" || !Number.isInteger(build.apiVersion) ||
      typeof build.uiHash !== "string" || !/^[a-f0-9]{64}$/.test(build.uiHash)) {
    throw new Error("Packaged build manifest is dirty or missing application, version, API, or UI identity");
  }
  // Transition release: main still builds the legacy bundle ID, so a built
  // candidate may carry either accepted ID; applicationIdentitiesCanTransition()
  // decides which installed app it may replace.
  const identity = { ...(await signatureIdentity(bundlePath, { allowLegacyBundleId: true })), version: build.version,
    apiVersion: build.apiVersion, uiHash: build.uiHash };
  if (build.build !== undefined) identity.build = build.build;
  if (build.desktopStartupProtocol !== undefined) identity.desktopStartupProtocol = build.desktopStartupProtocol;
  return identity;
}

// ---------------------------------------------------------------------------
// Pre-activation smoke test.
//
// validateBuiltBundle above reads files: it proves the bytes are signed, from
// the expected team, and stamped with the expected commit.  None of that proves
// the artifact runs.  0.1.24 shipped a server that passed every one of those
// checks and died on every launch with ERR_MODULE_NOT_FOUND, because tsc
// leaves bare imports verbatim and the packaged tree carries no node_modules.
// The hosted release pipeline has caught that class of bug since
// (scripts/smoke-packaged-server.mjs), but only for artifacts GitHub built.
// A candidate downloaded from a CI build, imported from a stage, or produced
// by a local fallback has had no equivalent gate on this Mac.
//
// So mirror MCode's validatePrefixPackage here: before the stage is published
// or anything live is touched, actually run the candidate — boot the packaged
// server with no node_modules in reach, wait for real readiness, and prove the
// native SQLite binding initializes.  Three properties, deliberately, because
// a busy Mac produces timeouts and a timeout must never be reported as a
// corrupt artifact.  That mistake shipped twice on this machine already (see
// scripts/native-version-probe.mjs); the classifier below exists so the same
// mistake cannot ship a third time here.
// ---------------------------------------------------------------------------

// Generous on purpose.  prepare runs on the owner's Mac, often while five to
// ten agent seats are compiling; the Sep 17 and Oct 1 outages were both a
// healthy binary plus a starved CPU.  One retry on timeout only — a genuinely
// bad artifact fails identically a second later, so retrying it would only
// delay the real error, and a missing file cannot become present by waiting.
// Not a lesson learned here: fleet recall ("busy host update timeout
// classified as corrupt artifact not a failure", 2026-10-04) returns the Oct 1
// cloudflared probe incident (PR #780, board fd1736f8) and an open board sweep
// for six more short-timeout probes with the same failure.  This is the third
// place that mistake has been paid for.
const SMOKE_BOOT_TIMEOUT_MS = 180_000;
const SMOKE_BOOT_ATTEMPTS = 2;
const SMOKE_SQLITE_TIMEOUT_MS = 60_000;
const SMOKE_HEALTH_REQUEST_TIMEOUT_MS = 3_000;
const SMOKE_OUTPUT_EXCERPT = 2_000;
// What we hold, versus what we show.  Generous enough to keep a full stack trace
// and a boot log, small enough that two failed attempts cannot exhaust memory.
const SMOKE_OUTPUT_CAPTURE = 256 * 1024;

export function smokeTestEnabled(env = process.env) {
  const value = (env.BOTFLEET_UPDATE_SMOKE ?? "").trim().toLowerCase();
  return !(value === "0" || value === "off" || value === "false" || value === "no");
}

/**
 * Turn a failed boot into a cause a human can act on.  The distinction that
 * matters most is "this artifact is broken" versus "this Mac was too busy to
 * finish the probe" — the two look identical to a naive boolean and call for
 * opposite responses, so they must never collapse into one value.  A child
 * still alive with no readiness and no exit is the busy case by elimination,
 * so the default has to be the busy case rather than an unlabelled unknown.
 */
/**
 * Decide readiness from an untrusted response body, strictly.
 *
 * `body?.ready !== false` treats a truncated body, an HTML error page, and a
 * bare `{}` as ready, because every one of them is "not false".  This is a
 * hand-written shape check rather than zod for a structural reason: the updater
 * bootstraps itself by archiving a five-file graph into a temp directory with no
 * node_modules beside it, so it cannot import a third-party validator at all.
 * Every other module in that graph imports nothing but node: builtins.  The rule
 * being satisfied is "never read a field off an untrusted response without
 * checking its shape" — adding zod here would break updater bootstrap on every
 * Mac, which is a far worse failure than a longer predicate.
 */
/* oxlint-disable anti-slop/no-runtime-typeof -- hand-written health body boundary parse; zod is unavailable in the updater bootstrap graph (see comment above). */
export function parseHealthBody(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) return false;
  // The health contract is an object with an explicit boolean `ready` and an app
  // name.  Anything else is not a health response we recognise.
  if (typeof body.ready !== "boolean" || typeof body.app !== "string") return false;
  return body.ready;
}
/* oxlint-enable anti-slop/no-runtime-typeof */

export function classifySmokeFailure({ exitCode, signal, spawnError, spawnTimedOut } = {}) {
  if (spawnError) return "spawn-failed";
  if (spawnTimedOut) return "sqlite-probe-timed-out";
  if (exitCode !== null && exitCode !== undefined) return "server-exited";
  if (signal) return `server-killed-${signal}`;
  return "server-never-ready";
}

const SMOKE_CAUSES = {
  "spawn-failed": "could not be started",
  "server-exited": "exited during boot",
  "server-never-ready": "never reported ready",
  "sqlite-probe-timed-out": "timed out initializing its native SQLite binding",
  "sqlite-unavailable": "could not initialize its native SQLite binding",
  "owner-mismatch": "wrote an owner record naming a different process",
};

export function smokeFailureMessage({ cause, exitCode, signal, spawnError, targetCommit, output, bundlePath: _bundlePath }) {
  const summary = SMOKE_CAUSES[cause] || cause;
  const detail = [];
  if (exitCode !== null && exitCode !== undefined) detail.push(`exit=${exitCode}`);
  if (signal) detail.push(`signal=${signal}`);
  if (spawnError) detail.push(`spawn=${spawnError}`);
  detail.push(`commit=${targetCommit?.slice(0, 12) || "unknown"}`);
  const excerpt = (output || "").trim().slice(-SMOKE_OUTPUT_EXCERPT);
  const headline = `Staged BotFleet candidate ${summary} (${detail.join(", ")}); nothing was installed.`;
  if (cause === "server-never-ready" || cause === "sqlite-probe-timed-out") {
    return `${headline}  This Mac may simply have been too busy to finish the probe — re-run when it is quieter before treating the build as bad.${excerpt ? `\n--- candidate output ---\n${excerpt}` : ""}`;
  }
  return `${headline}${excerpt ? `\n--- candidate output ---\n${excerpt}` : ""}`;
}

/**
 * `run` has no timeout, and a probe that can hang forever is worse than no
 * probe at all — it would strand the updater lock.  Bound it explicitly and
 * report a timeout as its own outcome rather than as a non-zero exit, for the
 * same reason the boot classifier has a distinct "too busy" cause.
 */
function runBounded(command, args, { cwd, env, timeoutMs, maxBytes = 1024 * 1024 } = {}) {
  return new Promise((resolveRun) => {
    const child = spawn(command, args, {
      cwd,
      // A probe this runs must not inherit the updater's real environment.
      // It writes a probe file and, in the SQLite case, touches HOME and the
      // Sentry/OMB variables; a smoke test that can reach the owner's real
      // state, or ship the owner's real telemetry under the updater's key, is
      // not a smoke test.  PATH is carried because the probe needs node; the
    // rest of the ambient environment is not.
      env: env ? { PATH: process.env.PATH, ...env } : { PATH: process.env.PATH },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    // Capped, unlike the sibling helpers' absence of a cap elsewhere: a command
    // that writes without bound would grow these strings until the updater
    // itself ran out of memory, which is a worse outcome than a truncated
    // diagnostic.  `overflow` is reported so the caller can tell a truncated
    // capture from a short one.
    let overflow = false;
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    const append = (which, chunk) => {
      if (overflow) return;
      if (stdout.length + stderr.length + chunk.length > maxBytes) {
        overflow = true;
        stdout = stdout.slice(0, Math.max(0, maxBytes - stderr.length));
        stderr = stderr.slice(0, Math.max(0, maxBytes - stdout.length));
        child.kill("SIGKILL");
        return;
      }
      if (which === "out") stdout += chunk;
      else stderr += chunk;
    };
    child.stdout.on("data", (chunk) => append("out", chunk));
    child.stderr.on("data", (chunk) => append("err", chunk));
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      child.kill("SIGKILL");
      resolveRun({ code: null, signal: "SIGKILL", stdout, stderr, timedOut: true, overflow });
    }, timeoutMs);
    const settle = (result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolveRun(result);
    };
    child.once("error", (error) => settle({ code: null, signal: null, stdout, stderr, spawnError: error, timedOut: false, overflow }));
    child.once("close", (code, signal) => settle({ code, signal, stdout, stderr, timedOut: false, overflow }));
  });
}

/**
 * Prove `node:sqlite` initializes in the runtime that will actually serve the
 * candidate.  The store opens its database through DatabaseSync from node:sqlite
 * (server/message-db.ts), a native binding that has to load before the harness
 * can run at all — the same reason MCode initializes better-sqlite3 in memory
 * before it trusts a downloaded release.  In-memory keeps the probe from
 * depending on the store's own file lifecycle: a lazy database is not a broken
 * one, and this gate must never fail a healthy build for being lazy.
 */
async function smokeNativeSqlite({ serverDirectory, nodeBin, nodeEnv, runImpl = runBounded }) {
  const script = [
    'import { DatabaseSync } from "node:sqlite";',
    'const db = new DatabaseSync(":memory:");',
    'db.exec("CREATE TABLE smoke (id INTEGER PRIMARY KEY, value TEXT)");',
    'db.prepare("INSERT INTO smoke (value) VALUES (?)").run("botfleet");',
    'const row = db.prepare("SELECT value FROM smoke WHERE id = 1").get();',
    'if (row?.value !== "botfleet") throw new Error(`unexpected row: ${JSON.stringify(row)}`);',
    'db.close();',
    'console.log("sqlite-ok");',
  ].join("\n");
  const probePath = join(serverDirectory, `smoke-sqlite-${process.pid}-${randomUUID()}.mjs`);
  await writeFile(probePath, `${script}\n`, { mode: 0o600 });
  try {
    const result = await runImpl(nodeBin, [probePath], {
      cwd: serverDirectory,
      env: nodeEnv,
      timeoutMs: SMOKE_SQLITE_TIMEOUT_MS,
    });
    if (result.timedOut) return { ok: false, timedOut: true, detail: "probe exceeded its time budget" };
    if (result.spawnError) return { ok: false, timedOut: false, detail: `probe could not start: ${result.spawnError.message}` };
    if (result.stdout.includes("sqlite-ok")) return { ok: true, timedOut: false, detail: null };
    return {
      ok: false,
      timedOut: false,
      detail: `node:sqlite did not initialize (exit=${result.code}, signal=${result.signal}): ${(result.stderr || result.stdout).trim().slice(0, 400)}`,
    };
  } finally {
    await rm(probePath, { force: true });
  }
}

async function freeLoopbackPort() {
  const { createServer } = await import("node:net");
  return new Promise((resolvePort, rejectPort) => {
    const probe = createServer();
    probe.unref();
    probe.on("error", rejectPort);
    probe.listen(0, "127.0.0.1", () => {
      const address = probe.address();
      const chosen = address?.port ?? 0;
      probe.close(() => resolvePort(chosen));
    });
  });
}

/**
 * The attempt policy, separated from the probe so it can be tested without a
 * real candidate.  Retry exactly one readiness timeout and nothing else: a
 * candidate that exited, or whose native SQLite binding will not load, fails
 * identically a second later, so waiting again would only delay the real
 * diagnosis.  A busy Mac and a broken build must not produce the same verdict.
 */
export async function runStagedSmokeTest({ builtBundle, targetCommit, smokeImpl, attempts = SMOKE_BOOT_ATTEMPTS, onRetry } = {}) {
  const scratchRoot = join(tmpdir(), "botfleet-update-smoke");
  await mkdir(scratchRoot, { recursive: true, mode: 0o700 });
  let lastFailure = null;
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    // A structural problem (no entry point, ditto failed, no free port) is not
    // a busy-host symptom, so it propagates without earning a retry.
    const result = await smokeImpl({ bundlePath: builtBundle, targetCommit, attempt, scratchRoot });
    if (result.ready && result.sqlite?.ok) return { ok: true, attempts: attempt };
    if (result.ready && result.sqlite?.timedOut) {
      lastFailure = { cause: "sqlite-probe-timed-out", output: result.output };
    } else if (result.ready) {
      // Booted, but the native binding would not initialize.  That is a real
      // defect in the artifact, and the probe's own detail is the diagnosis.
      lastFailure = { cause: "sqlite-unavailable", output: `${result.output}\n${result.sqlite?.detail || ""}` };
    } else {
      // The probe may know more than the process state does (an owner record
      // that names the wrong pid looks exactly like a live, unready child).
      // Its explicit cause wins; otherwise classify from what the process did.
      lastFailure = {
        cause: result.cause || classifySmokeFailure({
          exitCode: result.exitCode,
          signal: result.signal,
          spawnError: result.spawnError,
        }),
        exitCode: result.exitCode,
        signal: result.signal,
        spawnError: result.spawnError,
        output: result.output,
      };
    }
    if (lastFailure.cause !== "server-never-ready" || attempt === attempts) break;
    onRetry?.({ attempt, attempts });
  }
  throw new Error(smokeFailureMessage({ ...lastFailure, targetCommit, bundlePath: builtBundle }));
}

/**
 * Boot the candidate's packaged server with no node_modules in reach and wait
 * for genuine readiness.  Health answers as soon as the port binds, which is
 * before boot work finishes, so `ready` — not the first 200 — is the signal.
 * Readiness plus the owner record together are the same contract
 * scripts/smoke-packaged-server.mjs asserts in CI; proving it locally is what
 * makes a CI-built or imported candidate as trustworthy as a locally built one.
 */
export async function smokeStagedServer({ bundlePath, targetCommit, attempt, scratchRoot }) {
  const serverDirectory = join(bundlePath, "Contents/Resources/server");
  if (!(await exists(join(serverDirectory, "index.js")))) {
    throw new Error(`Staged BotFleet candidate has no packaged server entry point: ${serverDirectory}/index.js`);
  }
  // Checked BEFORE any scratch directory exists.  This used to sit after the
  // ditto below, so a candidate with no packaged executable threw with a full
  // copy of Contents/Resources/server already on disk, and the cleanup
  // finally-block had not been entered yet — a structural throw is not retried,
  // so every imported --bundle candidate without that binary leaked a /tmp
  // directory for the life of the machine.
  const packagedBinary = join(bundlePath, "Contents/MacOS/BotFleet");
  if (!(await exists(packagedBinary))) {
    throw new Error(`Staged BotFleet candidate has no packaged executable: ${packagedBinary}`);
  }
  const scratch = join(scratchRoot, `smoke-${targetCommit.slice(0, 12)}-${attempt}-${randomUUID()}`);
  const staging = join(scratch, "server");
  const home = join(scratch, "home");
  await mkdir(home, { recursive: true, mode: 0o700 });
  // Copy out of the bundle before running, exactly as the CI smoke test does.
  // A bare import resolves differently depending on what sits above the tree,
  // and the point of the probe is the layout the candidate will really ship.
  await run("ditto", [serverDirectory, staging]);
  const port = await freeLoopbackPort();
  if (!port || DEFAULT_PORTS.includes(port)) {
    throw new Error(`Could not reserve a loopback port for the staged smoke test (got ${port})`);
  }

  // Run the candidate on the runtime that will actually serve it: the packaged
  // Electron binary under ELECTRON_RUN_AS_NODE=1, which is exactly how the
  // harness launches it (server/index.ts's AGENTS_NODE_FLAG) and why
  // electron-builder.yml keeps the runAsNode fuse on.  Using the updater's own
  // Node would test a different runtime than the one under test — the
  // Homebrew/nvm Node could have node:sqlite while Electron's bundled Node does
  // not, or the reverse, and the probe would be answering a question nobody
  // asked.  Dropping the flag would launch GUI Electron instead of the server.
  const child = spawn(packagedBinary, [join(staging, "index.js")], {
    cwd: staging,
    env: {
      PATH: process.env.PATH,
      HOME: home,
      ELECTRON_RUN_AS_NODE: "1",
      OMB_PORT: String(port),
      // No Sentry configuration at all, deliberately.  This child environment is
      // built from scratch rather than inherited, so omitting the variable is
      // what guarantees the probe cannot reach a real project.  A hard-coded
      // loopback DSN would still be a DSN in source, and still one edit away
      // from a real one.
    },
    stdio: ["ignore", "pipe", "pipe"],
  });

  // Bounded, because only the tail is ever rendered (SMOKE_OUTPUT_EXCERPT) and a
  // candidate stuck in a crash loop — precisely the case this gate exists to
  // diagnose — would otherwise append to this for two full boot windows and get
  // the updater OOM-killed by the thing it was diagnosing.  Keep the tail: that
  // is the part that names the failure.
  let output = "";
  const capture = (chunk) => {
    output = (output + chunk).slice(-SMOKE_OUTPUT_CAPTURE);
  };
  child.stdout.on("data", capture);
  child.stderr.on("data", capture);

  try {
    const deadline = Date.now() + SMOKE_BOOT_TIMEOUT_MS;
    let ready = false;
    let spawnError = null;
    child.on("error", (error) => { spawnError = error; });
    while (Date.now() < deadline) {
      if (spawnError || child.exitCode !== null) break;
      try {
        // Bound each request, not just the loop: the deadline is only checked
        // between iterations, so a candidate that accepts the connection and
        // never answers would otherwise hold the updater lock for undici's
        // default 300s headers timeout instead of returning at 180s.
        const response = await fetch(`http://127.0.0.1:${port}/api/health`, {
          signal: AbortSignal.timeout(SMOKE_HEALTH_REQUEST_TIMEOUT_MS),
        });
        if (response.ok && parseHealthBody(await response.json().catch(() => null))) {
          ready = true;
          break;
        }
      } catch {
        /* not up yet */
      }
      await sleep(300);
    }
    if (!ready) {
      return { ready: false, output, spawnError, exitCode: child.exitCode, signal: child.signalCode };
    }
    // The owner record is written at the end of a successful boot, so its
    // presence and matching pid prove the candidate finished starting rather
    // than merely binding a port.
    const owner = await parseJsonFile(join(home, ".botfleet", "harness-owner.json"), "Staged runtime owner record");
    if (owner?.pid !== child.pid) {
      // A wrong owner record is a real defect, not a slow host, so it carries
      // its own cause: without this it would classify as a readiness timeout,
      // earn a retry, and be reported as "too busy".
      return {
        ready: false,
        cause: "owner-mismatch",
        output: `${output}\nowner record pid ${owner?.pid} does not match the staged server pid ${child.pid}`,
        exitCode: child.exitCode,
        signal: child.signalCode,
      };
    }
    const sqlite = await smokeNativeSqlite({
      serverDirectory: staging,
      nodeBin: packagedBinary,
      nodeEnv: { ELECTRON_RUN_AS_NODE: "1" },
    });
    return { ready: true, output, sqlite };
  } finally {
    child.kill("SIGKILL");
    await rm(scratch, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }).catch(() => {});
  }
}


/**
 * The pids in `ps -axo pid=,stat=,command=` output whose arguments name
 * `executable`.  Rows in a zombie state are skipped: the process is gone, and
 * `ps` may keep printing its recorded command line until the parent reaps it.
 */
export function exactAppPidsFromPs(psOutput, executable) {
  return psOutput.split("\n").flatMap((line) => {
    const match = line.trim().match(/^(\d+)\s+(\S+)\s+(.+)$/);
    if (!match || isZombieState(match[2])) return [];
    return match[3] === executable || match[3].startsWith(`${executable} `) ? [Number(match[1])] : [];
  });
}

async function exactAppPids(appPath) {
  const result = await run("ps", ["-axo", "pid=,stat=,command="], { allowFailure: true });
  return exactAppPidsFromPs(result.stdout, join(appPath, "Contents/MacOS/BotFleet"));
}

function pidsFromFieldLsof(stdout) {
  const pids = [];
  for (const line of stdout.split("\n")) {
    if (!line.startsWith("p")) continue;
    const pid = Number(line.slice(1));
    if (Number.isInteger(pid) && pid > 0) pids.push(pid);
  }
  return pids;
}

function lsofFieldPids(args) {
  return run("lsof", ["-Fn", ...args], { allowFailure: true }).then((result) => ({
    ok: [0, 1].includes(result.code),
    pids: pidsFromFieldLsof(result.stdout),
  }));
}

/** Open-file pids under one directory, without walking into children.
 * A flat directory uses `lsof -Fn +D`, the command the release-store probe
 * uses.  Hosted macOS 14 answers that for an ordinary open file.  `lsof -t`
 * on the same image returned exit 1 and an empty pid list.  A directory that
 * contains a subdirectory, such as `Contents/Resources/server`, is not given
 * to `+D`.  `+D` would walk that tree.  Its top-level files are named
 * instead, including a symlink, so `cua-driver` is still visible.
 * `Dirent.isFile()` is false for a symlink, so the filter is "not a directory". */
async function scanOpenDirectory(directory) {
  let names;
  try {
    names = await readdir(directory, { withFileTypes: true });
  } catch (error) {
    if (error?.code === "ENOENT") return null;
    throw error;
  }
  const files = names.filter((entry) => !entry.isDirectory());
  if (!names.some((entry) => entry.isDirectory()) && names.length <= 64) {
    return lsofFieldPids(["+D", directory]);
  }
  if (!files.length) return null;
  return lsofFieldPids(files.slice(0, 64).map((entry) => join(directory, entry.name)));
}

/**
 * Every process holding any executable or mapped library inside the bundle, by
 * the kernel's open reference rather than by recorded arguments.  This is what
 * finds a bundle this updater has already renamed, and it is also what finds
 * the processes that live inside the bundle but are not its main binary — the
 * embedded computer-use driver at `Contents/Resources/cua-driver` and the
 * `BotFleet Speech.app` / `BotFleet Recorder.app` helpers.  Renaming the
 * bundle while any of them runs is the thing to avoid.
 *
 * The text scan is what a developer Mac reports for a mapped binary.  Hosted
 * macOS 14 often prints nothing for that mapping.  `lsof -Fn +D` on a flat
 * directory is the form that image already answers for an open file.
 */
export function isMacSystemBundleInspector(executable = "") {
  return executable.trim().startsWith("/System/Library/");
}

export async function bundleHolderPids(bundlePath, { executableOf = processExecutable } = {}) {
  let root;
  try {
    root = await realpath(bundlePath);
  } catch (error) {
    if (error?.code === "ENOENT") return [];
    throw error;
  }
  const resourcesDir = join(root, "Contents", "Resources");
  const [textScan, macosScan, resourcesScan] = await Promise.all([
    (async () => {
      const result = await run("lsof", ["-F", "pn", "-d", "txt"], { allowFailure: true });
      return { ok: [0, 1].includes(result.code), pids: txtHolderPids(result.stdout, root) };
    })(),
    scanOpenDirectory(join(root, "Contents", "MacOS")),
    scanOpenDirectory(resourcesDir),
  ]);
  const results = [textScan, macosScan, resourcesScan].filter((result) => result);
  const usable = results.filter((result) => result.ok);
  if (!usable.length) throw new Error("Could not inspect BotFleet bundle ownership with lsof");
  const pids = new Set();
  for (const result of usable) {
    for (const pid of result.pids) pids.add(pid);
  }
  const live = await withoutExitedPids([...pids]);
  const kept = [];
  for (const pid of live) {
    if (isMacSystemBundleInspector(await executableOf(pid))) continue;
    kept.push(pid);
  }
  return kept;
}

/**
 * The union of what the kernel knows and what the process arguments say.  The
 * argument match stays as a second signal before any rename, where it is still
 * accurate and does not depend on lsof being able to see the process.
 */
async function bundleProcessPids(bundlePath) {
  const [holders, byArguments] = await Promise.all([bundleHolderPids(bundlePath), exactAppPids(bundlePath)]);
  return [...new Set([...holders, ...byArguments])].filter(Number.isInteger);
}

async function installedBuildCommit(appPath) {
  try {
    const build = JSON.parse(await readFile(join(appPath, BUILD_MANIFEST_RELATIVE), "utf8"));
    return /^[a-f0-9]{40}$/.test(build?.sourceCommit || "") ? build.sourceCommit : null;
  } catch {
    return null;
  }
}

async function processCommand(pid) {
  const result = await run("ps", ["-p", String(pid), "-o", "command="], { allowFailure: true });
  return result.code === 0 ? result.stdout.trim() : "";
}

/** The executable a process runs, as a full path where `ps` knows it. */
async function processExecutable(pid) {
  const result = await run("ps", ["-p", String(pid), "-o", "comm="], { allowFailure: true });
  return result.code === 0 ? result.stdout.trim() : "";
}

async function processCwd(pid) {
  const result = await run("lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"], { allowFailure: true });
  return result.code === 0 ? result.stdout.split("\n").find((line) => line.startsWith("n"))?.slice(1) || "" : "";
}

async function processTxtPaths(pid) {
  const result = await run("lsof", ["-a", "-p", String(pid), "-d", "txt", "-Fn"], { allowFailure: true });
  return result.code === 0 ? result.stdout.split("\n").filter((line) => line.startsWith("n")).map(line => line.slice(1)) : [];
}

/**
 * Which resolution failures justify quietly packaging on this Mac instead.
 *
 * Only "this commit was never built on CI" is a legitimate reason: the point of
 * `auto` is to install a commit that predates the workflow.  A network failure,
 * a rate limit, or a checksum mismatch must NOT fall back, because a silent
 * 15-minute local build would turn a broken pipeline or a tampered artifact
 * into "it worked, just slowly".
 */
export function isRecoverableResolutionFailure(error) {
  if (!(error instanceof ResolutionError)) return false;
  if (error.cause === "no-build") return true;
  // Only a run the workflow was *expected* to cancel justifies a local
  // fallback.  A genuinely failed build is a signal: its signature gate, its
  // tests, or its packaging step rejected the commit, and quietly building the
  // same commit locally for 15 minutes would turn a broken pipeline into a
  // deceptively successful install.  `cancelled` is the expected outcome
  // whenever a newer commit lands on main; `in_progress` is worth a moment.
  if (error.cause === "build-failed") {
    return ["cancelled", "in_progress"].includes(error.conclusion);
  }
  // Network, rate limit, checksum, and bad manifest must all surface: a silent
  // local package would turn a broken pipeline or a tampered artifact into "it
  // worked, just slowly".
  return false;
}

export async function isExpectedBotFleetProcess(command, cwd, config, pid, { txtPathsOf = processTxtPaths } = {}) {
  const appExecutable = join(config.appPath, "Contents/MacOS/BotFleet");
  if (command === appExecutable || command.startsWith(`${appExecutable} `) || command.startsWith(`${config.appPath}/Contents/`)) {
    return true;
  }
  const executable = command.trim().split(/\s+/)[0] || "";
  const isNode = ["node", "nodejs"].includes(basename(executable));
  const serverArgument = command.split(/\s+/).some((argument) => argument === "server/index.ts" || argument === join(config.checkout, "server/index.ts"));
  if (isNode && serverArgument && cwd === config.checkout) {
    return true;
  }
  if (pid) {
    const txtPaths = await txtPathsOf(pid);
    const helperPrefix = join(config.appPath, "Contents/Frameworks/BotFleet Helper");
    if (txtPaths.includes(appExecutable) || txtPaths.some((p) => p.startsWith(helperPrefix))) {
      return true;
    }
  }
  return false;
}

export function stableApplicationProcessError(firstPids, secondPids, openApplication) {
  if (!openApplication) return null;
  if (firstPids.length !== 1 || secondPids.length !== 1 || firstPids[0] !== secondPids[0]) {
    return "Updated BotFleet application did not remain running as one exact installed-bundle process";
  }
  return null;
}

/**
 * Which LaunchAgent plist should the post-install harness start bootstrap?
 *
 * The bundle rename left already-installed Macs with only the legacy
 * com.jay.botfleet-server.plist on disk; the renamed
 * app.botfleet.server.plist is materialized by the migration that can only
 * run once the updated harness is up.  Bootstrapping a plist that does not
 * exist fails the transaction, so the first automatic update on a
 * legacy-only Mac rolled itself back.  Until the renamed plist lands, keep
 * bootstrapping the legacy one -- it launches the same live checkout this
 * transaction just advanced.  With neither plist present, keep the original
 * loud failure against the renamed path rather than silently starting
 * nothing.
 */
export function harnessBootstrapPlist(config, { plistExists, legacyPlistExists }) {
  if (plistExists || !legacyPlistExists) return config.plist;
  return config.legacyPlist;
}

/**
 * Restore every harness that was loaded before the transaction from a plist
 * that actually exists.  During the bundle-label migration the new launchd
 * label can still have been bootstrapped from the legacy-named plist, so the
 * loaded label alone does not identify the plist path to restore.
 */
export function rollbackHarnessBootstrapPlists(config, previous, existence) {
  const plists = [];
  // BOTFLEET_LAUNCH_AGENT_LABEL may name the legacy label itself.  Capture
  // then reports the same job as both launchdLoaded and legacyLaunchdLoaded;
  // treat it as one job and restore it once, from the plist startHarness
  // would use, instead of also queueing the hardcoded legacy plist (which may
  // be missing, or would double-bootstrap an already-loaded label).
  if (config.label === config.legacyLabel) {
    if (previous.launchdLoaded || previous.legacyLaunchdLoaded) plists.push(harnessBootstrapPlist(config, existence));
    return plists;
  }
  if (previous.launchdLoaded) plists.push(harnessBootstrapPlist(config, existence));
  if (previous.legacyLaunchdLoaded) plists.push(legacyJobRollbackPlist(config, previous, existence));
  return [...new Set(plists)];
}

/**
 * The plist the legacy-label job is restored from when config.label is the
 * renamed label.  BOTFLEET_LAUNCH_AGENT_PLIST may point at a custom plist
 * whose job runs under the legacy label on a pre-transition Mac; the
 * hardcoded legacy path was never written there, so restoring from it
 * bootstraps nothing and the harness never comes back.  But a plist carries
 * exactly one Label: when the renamed and legacy jobs were both loaded, the
 * custom plist cannot be the source of both, and restoring both from it
 * collapses into a single bootstrap that leaves one job down.  So the custom
 * plist restores the legacy job only when it actually carries the legacy
 * label -- read from the file when available, otherwise inferred from the
 * renamed job not also having been loaded.
 */
function legacyJobRollbackPlist(config, previous, { plistExists, plistLabel }) {
  if (!config.customPlist || !plistExists) return config.legacyPlist;
  if (plistLabel) return plistLabel === config.legacyLabel ? config.plist : config.legacyPlist;
  return previous.launchdLoaded ? config.legacyPlist : config.plist;
}

/**
 * The launchd Label a plist declares, or null when it cannot be read.
 */
export async function launchAgentPlistLabel(plist, runCommand = run) {
  try {
    const result = await runCommand("plutil", ["-extract", "Label", "raw", "-o", "-", plist], { allowFailure: true });
    const label = result.code === 0 ? result.stdout.trim() : "";
    return label || null;
  } catch {
    return null;
  }
}

/**
 * The launchd label a bootstrap of `plist` is assumed to load when nobody
 * reads its Label.  The legacy-named com.jay.botfleet-server.plist does not
 * reliably carry the legacy label: a pre-transition Mac declares
 * com.jay.botfleet-server in it, but a Mac migrated in place declares
 * app.botfleet.server in that same file (the owner's Mac did on 2026-10-02).
 * Mapping the legacy path to the legacy label is the covering guess, not a
 * fact about the file: rollback boots out config.label unconditionally, so a
 * legacy-named plist that carries the renamed label is stopped either way.
 */
export function harnessLaunchdLabel(config, plist) {
  return plist === config.legacyPlist ? config.legacyLabel : config.label;
}

/**
 * The label startHarness() is about to bootstrap from `plist`.  A custom
 * BOTFLEET_LAUNCH_AGENT_PLIST can declare any Label, including the legacy
 * com.jay.botfleet-server, so the path alone does not say which job launchctl
 * starts: read the Label the plist declares, as the rollback restore does,
 * and fall back to the path mapping only when it cannot be read.
 */
export async function startedHarnessLabel(config, plist, readLabel = launchAgentPlistLabel) {
  if (config.customPlist && plist === config.plist) {
    const declared = await readLabel(plist);
    if (declared) return declared;
  }
  return harnessLaunchdLabel(config, plist);
}

/**
 * Every label rollback has to boot out before it may restore files: the
 * renamed label, plus whichever label startHarness() actually bootstrapped.
 * Booting out only the renamed label would leave a legacy-label replacement
 * loaded, and its KeepAlive would restart the failed replacement while
 * rollback waits for ownership to clear.  A quiesce that fails before
 * startHarness runs leaves startedHarnessLabel unset, so the labels the
 * capture found loaded are retried from the recorded launchd state too.
 */
export function rollbackHarnessBootoutLabels(config, previous) {
  const labels = [config.label];
  if (previous?.launchdLoaded) labels.push(config.label);
  if (previous?.legacyLaunchdLoaded) labels.push(config.legacyLabel);
  labels.push(previous?.startedHarnessLabel);
  return [...new Set(labels.filter(Boolean))];
}

/**
 * Labels quiesce must boot out before install, deduplicated: the renamed
 * label and the legacy label, each once.  BOTFLEET_LAUNCH_AGENT_LABEL may
 * name the legacy label itself; deduping first keeps that configuration
 * from matching the skip condition on every pass and never booting out.
 */
export function quiesceBootoutLabels(config, previous) {
  const labels = new Set();
  if (previous?.launchdLoaded) labels.add(config.label);
  if (previous?.legacyLaunchdLoaded) labels.add(config.legacyLabel);
  return [...labels];
}

/**
 * `launchctl bootout` exits nonzero when the job was already gone, so its
 * exit code cannot separate "removed" from "failed".  Confirm with
 * `launchctl print` that the job is actually absent, retrying briefly while
 * launchd tears it down: a job that survives bootout can be relaunched by
 * KeepAlive while rollback is restoring files.
 */
export async function waitForLaunchdBootout(domain, label, {
  attempts = 5,
  delayMs = 500,
  probe = () => run("launchctl", ["print", `${domain}/${label}`], { allowFailure: true }),
  wait = sleep,
} = {}) {
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    const printed = await probe();
    if (printed.code !== 0) return true;
    if (attempt + 1 < attempts) await wait(delayMs);
  }
  return false;
}

/**
 * Boot out every harness job before install: each label loaded now, as well
 * as each label the capture saw.  The capture ran minutes earlier, and a job
 * can have been bootstrapped since (a watchdog restarting the harness it
 * found stopped).  Left loaded, its KeepAlive relaunches the harness the
 * moment quiesce signals it.  A label found loaded here is recorded on
 * `previous`, so rollback restores it exactly like one the capture saw.
 * `launchctl bootout` exits nonzero when the job is already gone, so success
 * is judged by `launchctl print`, as rollback judges it: only a job that is
 * still loaded is a refusal.
 */
export async function bootOutHarnessForQuiesce(config, previous, {
  print = (label) => run("launchctl", ["print", `${config.domain}/${label}`], { allowFailure: true }),
  bootout = (label) => run("launchctl", ["bootout", `${config.domain}/${label}`], { allowFailure: true }),
  confirmAbsent = (label) => waitForLaunchdBootout(config.domain, label),
} = {}) {
  const [loaded, legacyLoaded] = await Promise.all([print(config.label), print(config.legacyLabel)]);
  if (loaded.code === 0) previous.launchdLoaded = true;
  if (legacyLoaded.code === 0) previous.legacyLaunchdLoaded = true;
  // BOTFLEET_LAUNCH_AGENT_LABEL may name the legacy label itself; the
  // deduplicated list boots each loaded label out exactly once.
  for (const label of quiesceBootoutLabels(config, previous)) {
    await bootout(label);
    if (!(await confirmAbsent(label))) {
      throw new Error(`Could not boot out ${label} before install: ${config.domain}/${label} is still loaded`);
    }
  }
}

export function applicationAttachmentError(snapshot, openApplication) {
  if (!openApplication) return null;
  const health = Array.isArray(snapshot?.health) ? snapshot.health : [];
  if (health.some((item) => item?.static === true) || health.length >= 2) return null;
  return "Updated BotFleet application stayed open but did not expose its bundled UI through the verified harness";
}

export function rollbackReadinessError(runningProcessCount, snapshot, { harnessAnswers = true } = {}) {
  if (runningProcessCount === 0 || snapshot?.safe === true) return null;
  // No harness answers its port: nothing owns active work, only processes on
  // their way out (2026-10-09: a replacement slow to quit at a load average
  // in the hundreds).  Deferring then left BotFleet stopped until the owner
  // relaunched it by hand.  The rollback waits those processes out instead
  // (bounded, SIGTERM to verified BotFleet processes only, never SIGKILL);
  // only a live harness that refuses the fence defers it.
  if (!harnessAnswers) return null;
  return snapshot?.reason || "Current BotFleet work state is unavailable";
}

export function pendingRecoveryReceiptPath(prepared) {
  return join(prepared.stageDirectory, "pending-recovery.json");
}

/** Verdict of a live health probe.  Pending-recovery markers are cleared only for this value. */
export const LIVE_OK = "live-ok";

export function liveHealthMark(topology) {
  if (topology?.safe === true && Array.isArray(topology.health) && topology.health.some((item) => item?.kind === "botfleet")) {
    return LIVE_OK;
  }
  return "not-live";
}

export const LAST_RESULT_NAME = "last-result.json";
export const RESOURCE_BACKUP_DIRNAME = "resource-backups";

export function resourceBackupRoot(updatesDirectory) {
  return join(updatesDirectory, RESOURCE_BACKUP_DIRNAME);
}

/**
 * Finder and copier metadata are not local app changes.  Treating them as
 * drift would refuse an ordinary update on a Mac where the bundle was opened
 * in Finder, which is the current default path.
 */
function isResourceNoise(resourcePath) {
  const base = resourcePath.split("/").pop();
  return base === ".DS_Store" || base.startsWith("._");
}

/* oxlint-disable anti-slop/no-runtime-typeof -- dependency-free JSON boundary parse; zod is unavailable in the updater bootstrap graph. */
function isString(value) {
  return typeof value === "string";
}
/* oxlint-enable anti-slop/no-runtime-typeof */

/**
 * Rules for `Contents/Resources` from a CodeResources plist.  `null` means the
 * seal could not be read, which is not treated as drift.  A later `files2`
 * entry replaces the same path from `files`.
 */
export function sealedResourceRules(plistXml) {
  if (!isString(plistXml) || !plistXml.includes("<plist")) return null;
  const rules = new Map();
  const pattern = /<key>(Resources\/[^<]+)<\/key>\s*(<data>([\s\S]*?)<\/data>|<dict>([\s\S]*?)<\/dict>)/g;
  let found = false;
  for (const match of plistXml.matchAll(pattern)) {
    found = true;
    const rule = {};
    if (match[2].startsWith("<data>")) {
      rule.hash = match[3].replace(/\s+/g, "");
    } else {
      const dict = match[4];
      const hash2 = dict.match(/<key>hash2<\/key>\s*<data>([\s\S]*?)<\/data>/);
      const hash = dict.match(/<key>hash<\/key>\s*<data>([\s\S]*?)<\/data>/);
      const symlink = dict.match(/<key>symlink<\/key>\s*<string>([^<]*)<\/string>/);
      if (hash2) rule.hash2 = hash2[1].replace(/\s+/g, "");
      if (hash) rule.hash = hash[1].replace(/\s+/g, "");
      if (symlink) rule.symlink = symlink[1];
      // A nested bundle is sealed by its own signature.  The outer seal names
      // the bundle (cdhash) and does not list the files inside it.
      if (/<key>cdhash<\/key>/.test(dict) && !rule.hash2 && !rule.hash && rule.symlink === undefined) rule.nested = true;
    }
    rules.set(match[1], rule);
  }
  if (!found) return /<key>files2?<\/key>/.test(plistXml) ? rules : null;
  return rules;
}

const NESTED_BUNDLE = /^(.*?\.(?:app|framework|xpc|plugin|bundle|kext|appex))(?:\/|$)/;

function coveredByNestedSeal(rules, resourcePath) {
  const match = NESTED_BUNDLE.exec(resourcePath);
  const root = match?.[1];
  if (!root || root === resourcePath) return false;
  return rules.get(root)?.nested === true;
}

export function classifyResourceDrift(rules, entries) {
  const findings = [];
  for (const entry of entries) {
    const rule = rules.get(entry.path);
    if (!rule) {
      if (!isResourceNoise(entry.path) && !coveredByNestedSeal(rules, entry.path)) {
        findings.push({ path: entry.path, reason: "leftover" });
      }
      continue;
    }
    if (rule.symlink !== undefined) {
      if (entry.kind !== "symlink" || entry.link !== rule.symlink) findings.push({ path: entry.path, reason: "modified" });
      continue;
    }
    const expected = rule.hash2 || rule.hash;
    const actual = rule.hash2 ? entry.hash2 : entry.hash;
    if (expected && actual && expected !== actual) findings.push({ path: entry.path, reason: "modified" });
  }
  findings.sort((left, right) => left.path.localeCompare(right.path) || left.reason.localeCompare(right.reason));
  return findings;
}

async function hashResourceFile(path) {
  const sha1 = createHash("sha1");
  const sha256Hash = createHash("sha256");
  await new Promise((resolveHash, rejectHash) => {
    const stream = createReadStream(path);
    stream.on("data", (chunk) => {
      sha1.update(chunk);
      sha256Hash.update(chunk);
    });
    stream.on("error", rejectHash);
    stream.on("end", resolveHash);
  });
  return { hash: sha1.digest("base64"), hash2: sha256Hash.digest("base64") };
}

async function walkResourceEntries(resourcesDir) {
  const entries = [];
  const visit = async (directory, prefix) => {
    let names;
    try {
      names = await readdir(directory, { withFileTypes: true });
    } catch (error) {
      if (error?.code === "ENOENT") return;
      throw error;
    }
    for (const name of names) {
      const relative = prefix ? `${prefix}/${name.name}` : name.name;
      const absolute = join(directory, name.name);
      const resourcePath = `Resources/${relative}`;
      if (name.isSymbolicLink()) {
        entries.push({ path: resourcePath, kind: "symlink", link: await readlink(absolute), absolute });
        continue;
      }
      if (name.isDirectory()) {
        await visit(absolute, relative);
        continue;
      }
      if (!name.isFile()) continue;
      entries.push({ path: resourcePath, kind: "file", absolute });
    }
  };
  await visit(resourcesDir, "");
  return entries;
}

async function readCodeResourcesText(codeResourcesPath) {
  let bytes;
  try {
    bytes = await readFile(codeResourcesPath);
  } catch (error) {
    if (error?.code === "ENOENT") return { text: null, reason: "no-seal" };
    throw error;
  }
  if (bytes.subarray(0, 6).toString() === "bplist") {
    const converted = await run("plutil", ["-convert", "xml1", "-o", "-", codeResourcesPath], { allowFailure: true });
    if (converted.code !== 0 || !converted.stdout.includes("<plist")) return { text: null, reason: "binary-seal" };
    return { text: converted.stdout, reason: null };
  }
  return { text: bytes.toString("utf8"), reason: null };
}

/** Local modifications and leftovers under the installed bundle's Resources. */
export async function inspectInstalledResourceDrift(appPath) {
  const codeResourcesPath = join(appPath, "Contents", "_CodeSignature", "CodeResources");
  const read = await readCodeResourcesText(codeResourcesPath);
  if (!read.text) return { checked: false, findings: [], reason: read.reason };
  const rules = sealedResourceRules(read.text);
  if (!rules) return { checked: false, findings: [], reason: "unreadable-seal" };
  const entries = await walkResourceEntries(join(appPath, "Contents", "Resources"));
  for (const entry of entries) {
    if (entry.kind !== "file" || !rules.has(entry.path)) continue;
    const hashed = await hashResourceFile(entry.absolute);
    entry.hash = hashed.hash;
    entry.hash2 = hashed.hash2;
  }
  return { checked: true, findings: classifyResourceDrift(rules, entries), reason: null };
}

export function dirtyResourcesRefusal(appPath, findings, backupRoot) {
  const sample = findings.slice(0, 8).map((item) => `${item.reason} ${item.path}`).join(", ");
  const extra = findings.length > 8 ? ` and ${findings.length - 8} more` : "";
  return `Refusing to replace ${appPath} because its Resources folder has local changes (${sample}${extra}).\u00A0 Re-run with --force to back them up under ${backupRoot} and continue.`;
}

export function resourceDriftAction({ updateApp, force, drift }) {
  if (!updateApp || !drift?.checked || !drift.findings?.length) return "skip";
  return force ? "backup" : "refuse";
}

export async function backupDirtyResources({ appPath, backupDirectory, findings, now = new Date() }) {
  await mkdir(backupDirectory, { recursive: true, mode: 0o700 });
  for (const finding of findings) {
    if (!isString(finding.path) || !finding.path.startsWith("Resources/") || finding.path.split("/").includes("..")) {
      throw new Error(`Refusing to back up a Resources path outside the bundle: ${finding.path}`);
    }
    const source = join(appPath, "Contents", finding.path);
    const destination = join(backupDirectory, finding.path);
    await mkdir(dirname(destination), { recursive: true, mode: 0o700 });
    await cp(source, destination, { recursive: true, verbatimSymlinks: true });
  }
  await atomicJson(join(backupDirectory, "manifest.json"), {
    schemaVersion: 1,
    kind: "resources",
    appPath,
    createdAt: now.toISOString(),
    findings,
  });
  return backupDirectory;
}

/**
 * Before the app bundle is swapped, refuse local Resources changes unless
 * `--force` copied them aside.  A clean or unreadable seal keeps today's path.
 */
export async function guardInstalledResources({ appPath, updatesDirectory, updateApp, force, now = new Date() }) {
  if (!updateApp) return { skipSealVerify: false, backupPath: null };
  const drift = await inspectInstalledResourceDrift(appPath);
  const action = resourceDriftAction({ updateApp, force, drift });
  if (action === "skip") return { skipSealVerify: false, backupPath: null };
  const backupRoot = resourceBackupRoot(updatesDirectory);
  if (action === "refuse") throw new UpdateRefusedError(dirtyResourcesRefusal(appPath, drift.findings, backupRoot));
  const backupPath = join(backupRoot, `${now.getTime()}-${process.pid}`);
  await backupDirtyResources({ appPath, backupDirectory: backupPath, findings: drift.findings, now });
  console.log(`Backed up ${drift.findings.length} local Resources change(s) to ${backupPath} and continuing because --force was set.`);
  return { skipSealVerify: true, backupPath };
}

export async function clearPendingRecoveryAfterLiveOk({
  updatesDirectory,
  liveMark,
  listNames = listDirectory,
  fileExists = exists,
  remove = (path) => rm(path, { force: true }),
} = {}) {
  if (liveMark !== LIVE_OK) return [];
  const cleared = [];
  for (const name of await listNames(updatesDirectory)) {
    const receipt = join(updatesDirectory, name, "pending-recovery.json");
    if (!(await fileExists(receipt))) continue;
    await remove(receipt);
    cleared.push(receipt);
  }
  return cleared;
}

export async function writeLastResult(updatesDirectory, result) {
  await mkdir(updatesDirectory, { recursive: true, mode: 0o700 });
  await atomicJson(join(updatesDirectory, LAST_RESULT_NAME), { schemaVersion: 1, ...result });
}

async function readBundleCommit(appPath) {
  try {
    const build = JSON.parse(await readFile(join(appPath, BUILD_MANIFEST_RELATIVE), "utf8"));
    return /^[a-f0-9]{40}$/.test(build?.sourceCommit || "") ? build.sourceCommit : null;
  } catch {
    return null;
  }
}

export async function collectUpdateStatus(config) {
  let installedVersion = null;
  let installedBuild = null;
  let installedCommit = null;
  try {
    const build = JSON.parse(await readFile(join(config.appPath, BUILD_MANIFEST_RELATIVE), "utf8"));
    installedCommit = /^[a-f0-9]{40}$/.test(build?.sourceCommit || "") ? build.sourceCommit : null;
    installedVersion = isString(build?.version) ? build.version : null;
    installedBuild = build.build ?? null;
  } catch {
    installedCommit = null;
  }
  const installed = {
    version: installedVersion,
    build: installedBuild,
    sourceCommit: installedCommit,
    appPath: config.appPath,
  };

  const staged = [];
  const pendingRecovery = [];
  for (const name of await listDirectory(config.updatesDirectory)) {
    if (name === RESOURCE_BACKUP_DIRNAME || name === "recover-displaced" || name === LAST_RESULT_NAME) continue;
    const directory = join(config.updatesDirectory, name);
    let details;
    try {
      details = await lstat(directory);
    } catch {
      continue;
    }
    if (!details.isDirectory() || details.isSymbolicLink()) continue;
    const manifestPath = join(directory, "prepared.json");
    if (await exists(manifestPath)) {
      try {
        const manifest = JSON.parse(await readFile(manifestPath, "utf8"));
        if (manifest?.sourceCommit && manifest.sourceCommit !== installedCommit) {
          staged.push({
            path: directory,
            sourceCommit: manifest.sourceCommit,
            version: manifest.version || null,
            createdAt: manifest.createdAt || null,
          });
        }
      } catch {
        staged.push({ path: directory, sourceCommit: null, version: null, createdAt: null });
      }
    }
    const receipt = join(directory, "pending-recovery.json");
    if (await exists(receipt)) {
      let reason = null;
      try {
        reason = JSON.parse(await readFile(receipt, "utf8"))?.reason || null;
      } catch {
        reason = null;
      }
      pendingRecovery.push({ path: receipt, reason });
    }
  }

  const backups = [];
  for (const name of await listDirectory(resourceBackupRoot(config.updatesDirectory))) {
    const directory = join(resourceBackupRoot(config.updatesDirectory), name);
    let createdAt = null;
    let count = null;
    try {
      const manifest = JSON.parse(await readFile(join(directory, "manifest.json"), "utf8"));
      if (manifest?.kind === "resources" && manifest.schemaVersion === 1) {
        createdAt = manifest.createdAt || null;
        count = Array.isArray(manifest.findings) ? manifest.findings.length : null;
        backups.push({ kind: "resources", path: directory, createdAt, count });
      }
    } catch {
      /* A directory without a manifest is not a backup this updater can restore. */
    }
  }
  const { generations } = await rollbackGenerations(config);
  for (const item of generations) {
    if (rollbackGenerationStatus(item.receipt) !== "verified") continue;
    if (!isString(item.receipt.rollbackBundle)) continue;
    backups.push({
      kind: "rollback",
      path: item.receipt.rollbackBundle,
      createdAt: item.receipt.installedAt || null,
      receiptPath: item.receiptPath,
    });
  }

  let lastResult = null;
  try {
    const parsed = JSON.parse(await readFile(join(config.updatesDirectory, LAST_RESULT_NAME), "utf8"));
    if (parsed?.schemaVersion === 1 && isString(parsed.outcome)) lastResult = parsed;
  } catch {
    lastResult = null;
  }

  let updateInProgress = null;
  try {
    const owner = JSON.parse(await readFile(join(config.lockDirectory, "owner.json"), "utf8"));
    if (Number.isInteger(owner?.pid) && owner.pid !== process.pid && await processIsAlive(owner.pid)) {
      updateInProgress = { pid: owner.pid, mode: owner.mode || null };
    }
  } catch {
    updateInProgress = null;
  }

  return { installed, staged, pendingRecovery, backups, lastResult, updateInProgress };
}

export function renderUpdateStatus(status) {
  const lines = ["BotFleet updater status"];
  const installed = status.installed;
  if (!installed?.sourceCommit) {
    lines.push(`Installed: none at ${installed?.appPath || "unknown"}`);
  } else {
    const build = installed.build != null ? ` build ${installed.build}` : "";
    lines.push(`Installed: ${installed.version || "unknown"}${build} (${installed.sourceCommit.slice(0, 12)})`);
    lines.push(`App: ${installed.appPath}`);
  }
  if (status.updateInProgress) {
    lines.push(`Pending update: running pid ${status.updateInProgress.pid}${status.updateInProgress.mode ? ` (${status.updateInProgress.mode})` : ""}`);
  }
  if (status.staged?.length) {
    for (const stage of status.staged) {
      const commit = stage.sourceCommit ? stage.sourceCommit.slice(0, 12) : "unreadable";
      lines.push(`Staged update: ${stage.path} ${commit}${stage.version ? ` (${stage.version})` : ""}`);
    }
  } else if (!status.updateInProgress) {
    lines.push("Staged update: none");
  }
  if (status.pendingRecovery?.length) {
    for (const item of status.pendingRecovery) {
      lines.push(`Pending recovery: ${item.path}${item.reason ? ` (${item.reason})` : ""}`);
    }
  } else {
    lines.push("Pending recovery: none");
  }
  if (status.backups?.length) {
    for (const backup of status.backups) {
      const count = backup.kind === "resources" && backup.count != null ? ` (${backup.count} files)` : "";
      lines.push(`Backup: ${backup.path}${count}`);
    }
  } else {
    lines.push("Backup: none");
  }
  if (status.lastResult?.outcome) {
    const live = status.lastResult.live ? ` ${status.lastResult.live}` : "";
    const message = status.lastResult.message ? ` ${status.lastResult.message}` : "";
    lines.push(`Last result: ${status.lastResult.outcome}${live}${message}`);
  } else {
    lines.push("Last result: none");
  }
  return `${lines.join("\n")}\n`;
}

export function newestBackup(backups) {
  return [...(backups || [])]
    .filter((item) => item && (item.kind === "resources" || item.kind === "rollback") && isString(item.path))
    .sort((left, right) => String(right.createdAt || "").localeCompare(String(left.createdAt || "")) || left.path.localeCompare(right.path))[0] || null;
}

function ownedBackupPath(path, config) {
  const target = resolve(path);
  const updates = resolve(config.updatesDirectory);
  const appDirectory = dirname(resolve(config.appPath));
  const underUpdates = target.startsWith(`${updates}${sep}`);
  const adjacentRollback = target.startsWith(`${appDirectory}${sep}`) && basename(target).startsWith(".BotFleet.rollback-") && target.endsWith(".app");
  return underUpdates || adjacentRollback;
}

async function restoreRollbackBackup(config, backup, { holders, copyTree, renamePath }) {
  if (!ownedBackupPath(backup.path, config)) {
    throw new Error(`Refusing to restore a backup outside the updater's directories: ${backup.path}`);
  }
  if (!(await exists(backup.path))) {
    throw new Error(`The newest backup bundle is missing: ${backup.path}`);
  }
  const backupCommit = await readBundleCommit(backup.path);
  const installedCommit = await readBundleCommit(config.appPath);
  if (!backupCommit) throw new Error(`Backup bundle has no build identity: ${backup.path}`);
  if (backupCommit === installedCommit) {
    const message = `Already restored from ${backup.path}.`;
    console.log(message);
    return { restored: false, reason: "already", message, backupPath: backup.path };
  }
  const busy = await holders(config.appPath);
  if (busy.length) {
    throw new Error(`BotFleet is still running (pid ${busy.join(", ")}).\u00A0 Quit it before ubf recover.`);
  }
  const stamp = `${Date.now()}-${process.pid}`;
  // The two renames are atomic only on one volume.  The cache is that volume
  // when it shares one with the installed app; otherwise the work stays beside
  // the app, which is the same fallback the update swap uses.
  const shareVolume = await sameVolume(config.updatesDirectory, config.appPath).catch(() => false);
  const displacedRoot = shareVolume
    ? join(config.updatesDirectory, "recover-displaced", stamp)
    : join(dirname(config.appPath), `.BotFleet.recover-displaced-${stamp}`);
  const displaced = join(displacedRoot, basename(config.appPath));
  const staging = join(displacedRoot, `.staging-${basename(config.appPath)}`);
  await mkdir(displacedRoot, { recursive: true, mode: 0o700 });
  await copyTree(backup.path, staging);
  let movedLive = false;
  try {
    if (await exists(config.appPath)) {
      await renamePath(config.appPath, displaced);
      movedLive = true;
    }
    await renamePath(staging, config.appPath);
  } catch (error) {
    if (movedLive && !(await exists(config.appPath)) && await exists(displaced)) {
      await renamePath(displaced, config.appPath);
    }
    throw error;
  }
  const message = `Restored ${config.appPath} from ${backup.path}.\u00A0 The backup was left in place.\u00A0 The previous app is at ${displaced}.`;
  console.log(message);
  return { restored: true, reason: "restored", message, backupPath: backup.path, displaced };
}

async function restoreResourceBackup(config, backup, { holders, copyTree }) {
  if (!ownedBackupPath(backup.path, config)) {
    throw new Error(`Refusing to restore a backup outside the updater's directories: ${backup.path}`);
  }
  const manifest = JSON.parse(await readFile(join(backup.path, "manifest.json"), "utf8"));
  const findings = Array.isArray(manifest?.findings) ? manifest.findings : [];
  const pending = [];
  for (const finding of findings) {
    if (!isString(finding?.path) || !finding.path.startsWith("Resources/") || finding.path.split("/").includes("..")) {
      throw new Error(`Backup manifest names a path outside Resources: ${finding?.path}`);
    }
    const source = join(backup.path, finding.path);
    const destination = join(config.appPath, "Contents", finding.path);
    if (!(await exists(source))) throw new Error(`Backup is missing ${finding.path}: ${backup.path}`);
    const sourceStat = await lstat(source);
    let same = false;
    if (await exists(destination)) {
      const destinationStat = await lstat(destination);
      if (sourceStat.isSymbolicLink() && destinationStat.isSymbolicLink()) {
        same = await readlink(source) === await readlink(destination);
      } else if (sourceStat.isFile() && destinationStat.isFile()) {
        const [sourceHash, destinationHash] = await Promise.all([hashResourceFile(source), hashResourceFile(destination)]);
        same = sourceHash.hash2 === destinationHash.hash2;
      }
    }
    if (!same) pending.push({ source, destination });
  }
  if (!pending.length) {
    const message = `Already restored from ${backup.path}.`;
    console.log(message);
    return { restored: false, reason: "already", message, backupPath: backup.path };
  }
  const busy = await holders(config.appPath);
  if (busy.length) {
    throw new Error(`BotFleet is still running (pid ${busy.join(", ")}).\u00A0 Quit it before ubf recover.`);
  }
  for (const item of pending) {
    await mkdir(dirname(item.destination), { recursive: true, mode: 0o700 });
    await copyTree(item.source, item.destination);
  }
  const message = `Restored ${pending.length} Resources file(s) into ${config.appPath} from ${backup.path}.\u00A0 The backup was left in place.`;
  console.log(message);
  return { restored: true, reason: "restored", message, backupPath: backup.path };
}

export async function recoverFromLatestBackup(config, {
  holders = bundleHolderPids,
  copyTree = (source, destination) => cp(source, destination, { recursive: true, verbatimSymlinks: true, force: true }),
  renamePath = rename,
} = {}) {
  const status = await collectUpdateStatus(config);
  const backup = newestBackup(status.backups);
  if (!backup) {
    const message = "No BotFleet backup to restore.";
    console.log(message);
    return { restored: false, reason: "none", message };
  }
  if (backup.kind === "rollback") return restoreRollbackBackup(config, backup, { holders, copyTree, renamePath });
  return restoreResourceBackup(config, backup, { holders, copyTree });
}

export function credentialPreparationReceiptPath(prepared) {
  return join(prepared.stageDirectory, "credential-migration.json");
}

async function waitForExit(pids, timeoutMs, { isAlive, wait = sleep, now = Date.now } = {}) {
  const deadline = now() + timeoutMs;
  let remaining = await withoutExitedPids(pids, { isAlive });
  while (remaining.length && now() < deadline) {
    await wait(250);
    remaining = await withoutExitedPids(remaining, { isAlive });
  }
  return remaining;
}

/**
 * Send `signal` to `pid` and report whether it was delivered.  ESRCH means
 * the process has already exited, which is the outcome a shutdown wants, so
 * it comes back as false rather than as an exception: the 2026-10-02 apply
 * rolled back on a bare "kill ESRCH" because a BotFleet process finished its
 * own quit between being verified and being signalled.  Every other failure,
 * EPERM above all, still throws and names the pid, because a process that
 * refuses the signal is still running.
 */
export function signalProcess(pid, signal, kill = (target, name) => process.kill(target, name)) {
  try {
    kill(pid, signal);
    return true;
  } catch (error) {
    if (error?.code === "ESRCH") return false;
    const reason = error instanceof Error ? error.message : String(error);
    throw new Error(`Could not send ${signal} to BotFleet process ${pid}: ${reason}`, { cause: error });
  }
}

/**
 * A running process holds BotFleet state — the database, the bundle, a BotFleet
 * port — and is not a BotFleet process.  The updater never signals one.  It is
 * usually brief: a bot's own tool (`sqlite3`, `node`, `curl` against a BotFleet
 * port) opening something for a second, which is why the callers wait it out
 * (`waitOutUnrecognizedHolders`) before they refuse.
 */
export class UnrecognizedHolderError extends Error {
  constructor(pid, executable, message) {
    super(`${message}${executable ? ` (${executable})` : ""}`);
    this.name = "UnrecognizedHolderError";
    this.pid = pid;
    this.executable = executable || "";
  }
}

/** How long the updater waits for BotFleet's own processes to finish quitting
 *  once they have been asked to, before it gives up (never with SIGKILL).
 *  Fixed and generous rather than load-aware: on 2026-10-09 the app took
 *  longer than the old one-shot check at load averages of 50 to 500 per core,
 *  and a longer wait costs nothing on a quiet Mac, where it ends at once. */
export const DEFAULT_EXIT_WAIT_MS = 180_000;
const EXIT_WAIT_POLL_MS = 2_000;
/** How long into that wait a BotFleet process still there gets one SIGTERM. */
const EXIT_WAIT_NUDGE_MS = 20_000;

/**
 * Wait, bounded, for whatever `check` reports to clear: BotFleet processes
 * still quitting, the database still held, a port still answering.  `check`
 * re-resolves on every pass and returns null once clear, or `{ reason, pids }`.
 * Progress is reported in a person's words.  `nudge` runs once, after
 * `nudgeAfterMs`, with what is still there (a verified SIGTERM; never
 * SIGKILL).  Throws the last reason when the window closes.
 */
export async function waitForBotFleetExit(check, {
  windowMs = DEFAULT_EXIT_WAIT_MS,
  pollMs = EXIT_WAIT_POLL_MS,
  now = Date.now,
  wait = sleep,
  report = () => {},
  nudge,
  nudgeAfterMs = EXIT_WAIT_NUDGE_MS,
} = {}) {
  const started = now();
  const deadline = started + Math.max(0, windowMs);
  let nudged = false;
  let lastLine = null;
  for (;;) {
    const blocker = await check();
    if (!blocker) return;
    if (now() >= deadline) {
      throw new Error(`${blocker.reason} (waited ${describeWindow(windowMs)} for it to quit; never SIGKILL)`);
    }
    if (nudge && !nudged && now() - started >= nudgeAfterMs) {
      nudged = true;
      try {
        await nudge(blocker);
      } catch (error) {
        console.error(`Could not ask BotFleet process ${blocker.pids?.join(", ") || "?"} to quit: ${error instanceof Error ? error.message : String(error)}`);
      }
      continue;
    }
    const count = blocker.pids?.length ?? 0;
    const line = `Waiting for BotFleet to finish quitting${count ? ` (${plural(count, "process", "processes")})` : ""}`;
    if (line !== lastLine) {
      lastLine = line;
      (report ?? (() => {}))(line);
    }
    await wait(Math.min(pollMs, Math.max(0, deadline - now())));
  }
}

/**
 * Make sure a BotFleet harness answers, starting it when none does.
 *
 * The invariant every updater exit keeps (2026-10-09): BotFleet is left
 * running, the new build or the prior one, never stopped.  A no-op when a
 * harness already answers, so a genuine deferral (a live replacement that
 * refused) never gets a second one.  An instance still quitting is waited
 * out first (bounded), because `open` would only bring it forward and a
 * harness started beside it would race it for the database.  A checkout and
 * an app that do not match (a rollback that failed partway) are started
 * anyway, and said: a running BotFleet is better than none, and the next
 * update replaces both.
 */
export async function ensureBotFleetRunning({
  answers,
  bundleBusy = async () => [],
  mismatch = async () => null,
  start,
  timeoutMs = 90_000,
  exitWaitMs = DEFAULT_EXIT_WAIT_MS,
  pollMs = 1_000,
  now = Date.now,
  wait = sleep,
  report = () => {},
} = {}) {
  const say = report ?? (() => {});
  if (await answers()) return { started: false };
  let quitting = await bundleBusy();
  const quitDeadline = now() + Math.max(0, exitWaitMs);
  while (quitting.length && now() < quitDeadline) {
    say("Waiting for BotFleet to finish quitting before starting it again");
    await wait(Math.min(pollMs, Math.max(0, quitDeadline - now())));
    if (await answers()) return { started: false };
    quitting = await bundleBusy();
  }
  const mixed = await mismatch();
  if (mixed) {
    console.error(`Starting BotFleet although ${mixed}: a running BotFleet is better than none, and the next update replaces both.`);
  }
  say("Starting BotFleet again");
  await start({ appStillQuitting: quitting.length > 0 });
  const deadline = now() + Math.max(0, timeoutMs);
  const tick = startupProgress("BotFleet", { report: say, now });
  for (;;) {
    if (await answers()) return { started: true, mixed };
    if (now() >= deadline) break;
    tick();
    await wait(Math.min(pollMs, Math.max(0, deadline - now())));
  }
  throw new Error(`BotFleet was not running and did not answer within ${describeWindow(timeoutMs)} of being started${mixed ? ` (${mixed})` : ""}`);
}

/**
 * How long the updater waits for a freshly started harness (and the app) to
 * come up before it calls the update failed and rolls back.
 *
 * It was 90 seconds, and on 2026-10-09 that was shorter than a healthy boot:
 * at load averages of 150 to 900 the new harness logged "booting" and was still
 * working through its start-up when the window closed, so a perfectly good
 * build was rolled back, and the restored build then took about two minutes to
 * become ready itself.  A slow boot is not a failure, so the wait is long and
 * reports its progress; what ends it early is a real crash (see
 * `launchdExitReason`), not the clock.  BOTFLEET_STARTUP_TIMEOUT_MS overrides.
 */
export const DEFAULT_STARTUP_TIMEOUT_MS = 15 * 60_000;
const STARTUP_POLL_MS = 500;
const STARTUP_REPORT_EVERY_MS = 60_000;

/**
 * A function to call on every pass of a start-up wait.  Once a minute it says
 * how long the wait has run ("Waiting for the new version to start, 3 min so
 * far"), so a slow boot is visibly a wait and not a hang.
 */
export function startupProgress(what, { report, now = Date.now, everyMs = STARTUP_REPORT_EVERY_MS } = {}) {
  const startedAt = now();
  let next = startedAt + everyMs;
  return () => {
    const current = now();
    if (current < next) return;
    next = current + everyMs;
    const minutes = Math.max(1, Math.round((current - startedAt) / 60_000));
    (report ?? (() => {}))(`Waiting for ${what} to start, ${minutes} min so far`);
  };
}

/**
 * Wait for `attempt` to report a safe snapshot, as long as `timeoutMs` allows,
 * unless `crashed` says the thing being waited for has really died.
 *
 * `crashed` resolves to a reason string or null.  It is only asked after an
 * attempt that was not safe, so a build that came up between two polls is never
 * called crashed.  A crash ends the wait at once, with that reason: waiting
 * longer for a process that has exited can only waste the owner's time.
 */
export async function waitForStartup({
  attempt,
  crashed = async () => null,
  timeoutMs,
  what,
  fallback,
  report,
  now = Date.now,
  wait = sleep,
  pollMs = STARTUP_POLL_MS,
  reportEveryMs = STARTUP_REPORT_EVERY_MS,
}) {
  const deadline = now() + Math.max(0, timeoutMs);
  const tick = startupProgress(what, { report, now, everyMs: reportEveryMs });
  let snapshot;
  for (;;) {
    snapshot = await attempt();
    if (snapshot?.safe) return snapshot;
    const crash = await crashed();
    if (crash) {
      throw new Error(`${what[0].toUpperCase()}${what.slice(1)} stopped before it was ready: ${crash}.${snapshot?.reason ? `  Last check: ${snapshot.reason}` : ""}`);
    }
    if (now() >= deadline) break;
    tick();
    await wait(Math.min(pollMs, Math.max(0, deadline - now())));
  }
  throw new Error(snapshot?.reason || fallback);
}

/**
 * Wait for the updated application to be running as one exact process and to
 * have attached to the single authenticated data owner.
 *
 * Two kinds of "not yet" are told apart.  An app that has not produced a
 * process at all is only slow to launch (a loaded Mac can take minutes), so
 * nothing about pid stability is said of it and the wait ends, if it must, with
 * the plain timeout message.  An app that was running and is now gone has
 * crashed, and that ends the wait at once.  Pid stability is judged only once
 * there are pids to judge.
 */
export async function waitForStableApplication({
  samplePids,
  attachmentError: checkAttachment,
  timeoutMs,
  report,
  now = Date.now,
  wait = sleep,
  sampleGapMs = 1_000,
}) {
  const deadline = now() + Math.max(0, timeoutMs);
  let appError = "Timeout waiting for application to stabilize";
  let attachmentError = "Timeout waiting for UI attachment";
  const tick = startupProgress("the app", { report, now });
  let appWasRunning = false;
  while (now() < deadline) {
    const firstPids = await samplePids();
    await wait(sampleGapMs);
    const secondPids = await samplePids();
    if (firstPids.length || secondPids.length) {
      appWasRunning = true;
      appError = stableApplicationProcessError(firstPids, secondPids, true);
      if (!appError) {
        attachmentError = await checkAttachment();
        if (!attachmentError) return;
      }
    } else if (appWasRunning) {
      throw new Error("The updated application exited after it had started");
    }
    tick();
  }
  if (appError) throw new Error(appError);
  throw new Error(attachmentError);
}

/**
 * The few fields of `launchctl print <domain>/<label>` that say whether the job
 * has exited since it was bootstrapped.  A job that is still booting is running
 * and has never exited; one that crashed has a last exit code or signal, and
 * KeepAlive may already have started it again (runs above one).
 */
export function parseLaunchdJob(text) {
  const field = (name) => new RegExp(`^[ \\t]*${name} = (.+)$`, "m").exec(String(text))?.[1]?.trim();
  const runs = Number(field("runs"));
  return {
    state: field("state"),
    runs: Number.isInteger(runs) ? runs : null,
    lastExit: field("last exit code") ?? field("last exit status"),
    signal: field("last terminating signal"),
  };
}

/** Why a launchd job counts as crashed, or null while it is merely running. */
export function describeLaunchdExit(job) {
  // "0" is launchd's no-signal sentinel, and a non-empty string is truthy, so
  // `job?.signal` alone misreads a healthy job as one killed by signal 0.
  const signal = job?.signal;
  if (signal && signal !== "0" && signal !== 0) return `its process was killed by a signal (${signal})`;
  if (job?.lastExit && !/never exited/i.test(job.lastExit)) {
    return /^\d+$/.test(job.lastExit) ? `its process exited with code ${job.lastExit}` : `its process exited (${job.lastExit})`;
  }
  if (job?.runs !== null && job?.runs > 1) return `launchd has had to start it ${job.runs} times`;
  return null;
}

/**
 * The reason any of these launchd jobs has exited since it was bootstrapped,
 * or null.  A label launchd does not know is not a crash (it may belong to the
 * other plist name), and neither is a `print` that fails: the wait just keeps
 * going and the timeout is the backstop.
 */
export async function launchdExitReason(labels, { print }) {
  for (const label of labels) {
    const result = await print(label);
    if (result.code !== 0) continue;
    const reason = describeLaunchdExit(parseLaunchdJob(result.stdout));
    if (reason) return `launchd job ${label}: ${reason}`;
  }
  return null;
}

/** How long apply waits for a non-BotFleet process to let go of BotFleet state. */
export const DEFAULT_UNKNOWN_HOLDER_WAIT_MS = 90_000;
const UNKNOWN_HOLDER_POLL_MS = 2_000;

/**
 * Run `attempt` again while it trips over an unrecognised holder, until the
 * window closes.  `attempt` re-resolves what holds BotFleet state every time,
 * so a holder that has gone simply is not there on the next pass.  One that is
 * still there when the window closes is refused by name, and still never
 * signalled: it is not ours to stop.
 */
export async function waitOutUnrecognizedHolders(attempt, {
  windowMs = DEFAULT_UNKNOWN_HOLDER_WAIT_MS,
  pollMs = UNKNOWN_HOLDER_POLL_MS,
  now = Date.now,
  wait = sleep,
  report = () => {},
  // A signal ends the wait at once; the caller says why it stopped.
  stopped = () => false,
} = {}) {
  const deadline = now() + Math.max(0, windowMs);
  let lastReport = null;
  for (;;) {
    try {
      return await attempt();
    } catch (error) {
      if (!(error instanceof UnrecognizedHolderError)) throw error;
      if (stopped()) throw error;
      if (now() >= deadline) {
        throw new UnrecognizedHolderError(
          error.pid,
          error.executable,
          `Process ${error.pid} still holds BotFleet state after ${describeWindow(windowMs)} and is not a BotFleet process, `
            + "so the updater will not stop it.  Quit it or let it finish, then update again",
        );
      }
      const line = `Waiting for ${error.executable ? basename(error.executable) : `process ${error.pid}`} to let go of BotFleet's files`;
      if (line !== lastReport) {
        lastReport = line;
        report(line);
      }
      await wait(Math.min(pollMs, Math.max(0, deadline - now())));
    }
  }
}

/**
 * The processes holding the BotFleet database, once any that is not BotFleet
 * has let go.
 *
 * The preflight and the check after the fence used to count every holder and
 * refuse "Database ownership is ambiguous" at once — which is exactly where a
 * bot's own `sqlite3` or `node` reading the database for a second trips an
 * update.  An extra holder that is not a BotFleet process is now waited out
 * the same bounded way capture and quiesce wait (`waitOutUnrecognizedHolders`),
 * never signalled, and named when it stays.  A second holder that IS a
 * BotFleet process is still a definitive ambiguity for the caller to refuse.
 * Resolves `{ holders }`, or `{ holders: null, reason }` when a foreign holder
 * outlasted the window.
 */
export async function settledDatabaseHolders(config, ownerPid, {
  inspect = sqliteHolders,
  identify = {},
  windowMs = Number.isFinite(config?.unknownHolderWaitMs) ? config.unknownHolderWaitMs : DEFAULT_UNKNOWN_HOLDER_WAIT_MS,
  now = Date.now,
  wait = sleep,
  report = () => {},
  stopped = () => false,
} = {}) {
  try {
    const holders = await waitOutUnrecognizedHolders(async () => {
      const current = await inspect(config.dataDirectory);
      const others = current.filter((pid) => pid !== ownerPid);
      if (!others.length) return current;
      // Throws for a live holder that is not BotFleet; drops one that exited.
      const { pids } = await captureProcessIdentities(others, config, identify);
      return current.filter((pid) => pid === ownerPid || pids.includes(pid));
    }, { windowMs, now, wait, report: report ?? (() => {}), stopped });
    return { holders };
  } catch (error) {
    if (error instanceof UnrecognizedHolderError) return { holders: null, reason: error.message };
    throw error;
  }
}

/**
 * Record the identity of every running process that holds BotFleet state, so
 * quiesce can tell the process it captured from a recycled pid.  Exited pids
 * (a zombie above all) are dropped first: they hold nothing, and a zombie's
 * command line and working directory are unreliable or empty, so verifying
 * one would refuse a healthy machine with "owns BotFleet state but does not
 * match an expected BotFleet executable".  Returns the surviving pids too, so
 * the caller records only those.
 */
export async function captureProcessIdentities(pids, config, {
  isAlive,
  commandOf = processCommand,
  cwdOf = processCwd,
  executableOf = processExecutable,
  txtPathsOf = processTxtPaths,
} = {}) {
  const live = await withoutExitedPids([...new Set(pids)], { isAlive });
  const processCommands = {};
  const processCwds = {};
  for (const pid of live) {
    const command = await commandOf(pid);
    const cwd = await cwdOf(pid);
    if (!(await isExpectedBotFleetProcess(command, cwd, config, pid, { txtPathsOf }))) {
      // Gone while it was being described: it holds nothing any more.
      if ((await withoutExitedPids([pid], { isAlive })).length === 0) continue;
      throw new UnrecognizedHolderError(
        pid,
        (await executableOf(pid)) || command.trim().split(/\s+/)[0] || "",
        `Process ${pid} owns BotFleet state but does not match an expected BotFleet executable and working directory`,
      );
    }
    processCommands[pid] = command;
    processCwds[pid] = cwd;
  }
  return { pids: live.filter((pid) => processCommands[pid] !== undefined), processCommands, processCwds };
}

/**
 * Stop the BotFleet processes in `pids`: wait for a graceful exit, SIGTERM
 * whatever is left once its identity checks out, then wait again.  Never
 * SIGKILL.
 *
 * `current` names the pids resolved just now from what holds BotFleet state
 * (database holders, processes inside the bundle, the owner answering a
 * BotFleet port).  Each of those must verify as a BotFleet executable or the
 * step refuses.  Any other pid was recorded at capture, minutes earlier, and
 * is only a hint: its process may have finished its own shutdown since, and
 * the number may now name an unrelated process.  A captured-only pid whose
 * identity no longer matches is therefore not ours any more.  It is skipped,
 * never signalled, and never waited on.  Without `current` every pid is
 * held to the strict rule.
 *
 * A zombie counts as exited.  It has already died and holds nothing; only its
 * parent can reap it, so it is neither waited on nor signalled, and its parent
 * is never touched.  `kill -0` cannot tell the difference, which is how two
 * defunct `cua-driver` processes left by a grok CLI that never reaped them
 * blocked every apply on 2026-10-08 (processIsAlive reads the `ps` state).
 *
 * A process exiting on its own is success at every point.  Under load `ps`
 * and `lsof` take seconds, so a process can pass the liveness check and be
 * gone by the time its identity comes back (empty), or by the time the
 * signal goes out (ESRCH).  Neither is a refusal.  What still has to hold
 * afterwards: every process actually signalled must exit, and the
 * transaction's assertQuiesced step re-reads the database holders, the
 * bundle's processes, and every BotFleet port before anything is installed.
 */
export async function terminateVerified(pids, previous, config, {
  current,
  isAlive,
  commandOf = processCommand,
  cwdOf = processCwd,
  executableOf = processExecutable,
  txtPathsOf = processTxtPaths,
  kill,
  wait = sleep,
  now = Date.now,
} = {}) {
  const timing = { isAlive, wait, now };
  const resolvedNow = current ? new Set(current) : null;
  const survivors = await waitForExit([...new Set(pids)], config.gracefulExitMs, timing);
  // Every survivor is identified before any is signalled, so an unrecognised
  // holder stops the step with nothing half-stopped behind it.
  const verified = [];
  for (const pid of survivors) {
    const command = await commandOf(pid);
    const cwd = await cwdOf(pid);
    const sameAsCaptured = Boolean(previous.processCommands?.[pid]) && previous.processCommands[pid] === command &&
      previous.processCwds?.[pid] === cwd;
    if (!sameAsCaptured && !(await isExpectedBotFleetProcess(command, cwd, config, pid, { txtPathsOf }))) {
      // Exited while ps and lsof were still describing it: there was no
      // process left to describe, so its identity came back empty.
      if ((await withoutExitedPids([pid], { isAlive })).length === 0) continue;
      // A captured pid that now names something else: the process the
      // capture saw is gone, and this one never held BotFleet state.
      if (resolvedNow && !resolvedNow.has(pid)) continue;
      throw new UnrecognizedHolderError(
        pid,
        (await executableOf(pid)) || command.trim().split(/\s+/)[0] || "",
        `Process ${pid} still holds BotFleet state but its executable is not an expected BotFleet path`,
      );
    }
    verified.push(pid);
  }
  const signalled = [];
  for (const pid of verified) {
    if (signalProcess(pid, "SIGTERM", kill)) signalled.push(pid);
  }
  const remaining = await waitForExit(signalled, config.termExitMs, timing);
  if (remaining.length) {
    throw new Error(`BotFleet did not exit after graceful quit and SIGTERM (pid ${remaining.join(", ")}); refusing SIGKILL`);
  }
}

export async function swapPreparedFiles({
  appPath,
  candidateApp,
  rollbackApp,
  liveDependencies,
  candidateDependencies,
  rollbackDependencies,
  progress = {},
}, renamePath = rename) {
  // `progress` records whether the rollback paths actually hold the prior
  // copies right now.  Recovery must restore from them only when THIS run put
  // them there: a bundle left at a rollback path by some earlier run belongs
  // to an older generation, and promoting it over the live app would install
  // software nobody asked for.
  progress.rollbackAppHolds = false;
  progress.rollbackDependenciesHold = false;
  let newAppMoved = false;
  let newDependenciesMoved = false;
  try {
    await renamePath(appPath, rollbackApp);
    progress.rollbackAppHolds = true;
    await renamePath(liveDependencies, rollbackDependencies);
    progress.rollbackDependenciesHold = true;
    await renamePath(candidateApp, appPath);
    newAppMoved = true;
    await renamePath(candidateDependencies, liveDependencies);
    newDependenciesMoved = true;
  } catch (error) {
    if (newDependenciesMoved) await renamePath(liveDependencies, candidateDependencies);
    if (newAppMoved) await renamePath(appPath, candidateApp);
    if (progress.rollbackDependenciesHold) {
      await renamePath(rollbackDependencies, liveDependencies);
      progress.rollbackDependenciesHold = false;
    }
    if (progress.rollbackAppHolds) {
      await renamePath(rollbackApp, appPath);
      progress.rollbackAppHolds = false;
    }
    throw error;
  }
}

/** Application bundle half of swapPreparedFiles — same progress flags and restore-on-failure behaviour. */
export async function swapApplicationBundle({
  appPath,
  candidateApp,
  rollbackApp,
  progress = {},
}, renamePath = rename) {
  progress.rollbackAppHolds = false;
  let newAppMoved = false;
  try {
    await renamePath(appPath, rollbackApp);
    progress.rollbackAppHolds = true;
    await renamePath(candidateApp, appPath);
    newAppMoved = true;
  } catch (error) {
    if (newAppMoved) await renamePath(appPath, candidateApp);
    if (progress.rollbackAppHolds) {
      await renamePath(rollbackApp, appPath);
      progress.rollbackAppHolds = false;
    }
    throw error;
  }
}

/** Dependency half of swapPreparedFiles — same progress flags and restore-on-failure behaviour. */
export async function swapDependencyTree({
  liveDependencies,
  candidateDependencies,
  rollbackDependencies,
  progress = {},
}, renamePath = rename) {
  progress.rollbackDependenciesHold = false;
  let newDependenciesMoved = false;
  try {
    await renamePath(liveDependencies, rollbackDependencies);
    progress.rollbackDependenciesHold = true;
    await renamePath(candidateDependencies, liveDependencies);
    newDependenciesMoved = true;
  } catch (error) {
    if (newDependenciesMoved) await renamePath(liveDependencies, candidateDependencies);
    if (progress.rollbackDependenciesHold) {
      await renamePath(rollbackDependencies, liveDependencies);
      progress.rollbackDependenciesHold = false;
    }
    throw error;
  }
}

/**
 * One receipt shape for both writes.  Every key the first schema carried stays
 * in place and keeps its meaning, so an older reader still resolves the prior
 * bundle, dependency tree, and commit; the added keys describe placement and
 * whether the install has been verified yet.
 */
/** Receipt path for this run: beside the bundle rollback or the dependency rollback. */
export function rollbackReceiptPathForPrevious(previous) {
  return previous.rollbackPath
    ? `${previous.rollbackPath}.json`
    : `${previous.rollbackDependencies}.json`;
}

function rollbackReceipt(prepared, previous, config, extra) {
  const receipt = {
    schemaVersion: 1,
    previousCommit: previous.checkoutCommit,
    // The checkout commit and the installed build can disagree: `ubf --force`
    // exists precisely because the checkout can sit at origin/main while the
    // installed app still carries older code.  `previousCommit` keeps its
    // original meaning, the checkout, and this names what the rollback bundle
    // actually is — the build anyone recovering from it would get.
    previousInstalledCommit: previous.installedCommit ?? null,
    replacementCommit: prepared.targetCommit,
    rollbackBundle: previous.rollbackPath ?? config.appPath,
    rollbackDependencies: previous.rollbackDependencies,
    installedAt: previous.installedAt,
    appPath: config.appPath,
    stageDirectory: prepared.stageDirectory,
    rollbackPlacement: previous.rollbackPlacement,
    crossVolume: previous.crossVolume === true,
    candidateBundle: previous.candidatePath,
    candidateDependencies: previous.candidateDependencies,
    ...extra,
  };
  if (previous.crossVolumeReason) {
    receipt.crossVolumeReason = previous.crossVolumeReason;
  }
  if (previous.resourceBackup) receipt.resourceBackup = previous.resourceBackup;
  return receipt;
}

async function readRollbackReceipt(receiptPath) {
  let receipt;
  try {
    receipt = JSON.parse(await readFile(receiptPath, "utf8"));
  } catch {
    return null;
  }
  const rollbackBundle = receipt?.rollbackBundle;
  if (!receipt || rollbackBundle == null || rollbackBundle !== `${rollbackBundle}`) return null;
  return { receiptPath, receipt };
}

async function listDirectory(path) {
  try {
    return await readdir(path);
  } catch {
    return [];
  }
}

/**
 * Rollback generations are discovered through their receipts rather than by
 * globbing, so a bundle whose receipt is missing is reported instead of
 * deleted.  Both placements are covered: the cache directory this change
 * introduces and the adjacent hidden bundles earlier updates left behind.
 */
export async function rollbackGenerations(config, { stageDirectories = [] } = {}) {
  const applicationsDirectory = dirname(config.appPath);
  const bundleName = basename(config.appPath);
  const found = [];
  const orphans = [];
  const receiptPaths = [];
  const consider = async (bundlePath) => {
    const receiptPath = `${bundlePath}.json`;
    const [hasBundle, hasReceipt] = await Promise.all([exists(bundlePath), exists(receiptPath)]);
    if (hasReceipt) receiptPaths.push(receiptPath);
    else if (hasBundle) orphans.push(bundlePath);
  };
  for (const name of await listDirectory(applicationsDirectory)) {
    if (!name.startsWith(".BotFleet.rollback-") || !name.endsWith(".app")) continue;
    await consider(join(applicationsDirectory, name));
  }
  if (config.checkout) {
    const checkoutParent = dirname(config.checkout);
    for (const name of await listDirectory(checkoutParent)) {
      if (!name.startsWith(".botfleet-server.node_modules.rollback-")) continue;
      const dependencyPath = join(checkoutParent, name);
      const receiptPath = `${dependencyPath}.json`;
      const [hasTree, hasReceipt] = await Promise.all([exists(dependencyPath), exists(receiptPath)]);
      if (hasReceipt) receiptPaths.push(receiptPath);
      else if (hasTree) orphans.push(dependencyPath);
    }
  }
  // A stage named with `--stage` need not sit under the updates root, so the
  // caller passes the stages it knows about as well.  Each stage's rollback
  // directory is scanned for bundles rather than assumed, so a run killed
  // between the first rename and its receipt leaves a reported orphan instead
  // of an invisible one.
  const stages = [...new Set([
    ...(await listDirectory(config.updatesDirectory)).map((name) => join(config.updatesDirectory, name)),
    ...stageDirectories.map((path) => resolve(path)),
  ])];
  for (const stage of stages) {
    const rollbackRoot = join(stage, "rollback");
    // The flat layout predates per-run generations; both are read.
    await consider(join(rollbackRoot, bundleName));
    for (const name of await listDirectory(rollbackRoot)) {
      if (name === bundleName || name === `${bundleName}.json`) continue;
      await consider(join(rollbackRoot, name, bundleName));
    }
  }
  for (const receiptPath of [...new Set(receiptPaths)]) {
    const generation = await readRollbackReceipt(receiptPath);
    if (generation) found.push(generation);
  }
  return { generations: found, orphans: [...new Set(orphans)] };
}

/**
 * One entry per stage directory under the updates root, with just enough to
 * decide whether it is leftover: whether it still carries a prepared manifest,
 * whether any rollback generation lives in it, and what else is inside.
 */
export async function stageEntries(config, generations = []) {
  const referencedStages = new Set();
  for (const item of generations) {
    if (typeof item.receipt?.stageDirectory === "string") referencedStages.add(resolve(item.receipt.stageDirectory));
    referencedStages.add(resolve(dirname(dirname(item.receiptPath))));
    referencedStages.add(resolve(dirname(dirname(dirname(item.receiptPath)))));
  }
  const entries = [];
  for (const name of await listDirectory(config.updatesDirectory)) {
    const path = join(config.updatesDirectory, name);
    let details;
    try {
      details = await lstat(path);
    } catch {
      continue;
    }
    if (!details.isDirectory() || details.isSymbolicLink()) continue;
    const names = await listDirectory(path);
    entries.push({
      name,
      path,
      names,
      mtimeMs: details.mtimeMs,
      hasPrepared: names.includes("prepared.json"),
      hasGeneration: generations.some((item) => resolve(item.receiptPath).startsWith(`${resolve(path)}${sep}`)),
    });
  }
  return { entries, referenced: [...referencedStages] };
}

function createConfig(parsed) {
  const home = homedir();
  return {
    home,
    checkout: resolve(process.env.BOTFLEET_CHECKOUT || join(home, "apps/botfleet-server")),
    appPath: resolve(process.env.BOTFLEET_APP_PATH || "/Applications/BotFleet.app"),
    dataDirectory: resolve(process.env.BOTFLEET_DATA_DIR || join(home, ".botfleet")),
    plist: resolve(process.env.BOTFLEET_LAUNCH_AGENT_PLIST || join(home, "Library/LaunchAgents/app.botfleet.server.plist")),
    customPlist: Boolean(process.env.BOTFLEET_LAUNCH_AGENT_PLIST),
    label: process.env.BOTFLEET_LAUNCH_AGENT_LABEL || "app.botfleet.server",
    legacyPlist: join(home, `Library/LaunchAgents/${LEGACY_LAUNCH_AGENT_LABEL}.plist`),
    legacyLabel: LEGACY_LAUNCH_AGENT_LABEL,
    domain: `gui/${process.getuid()}`,
    lockDirectory: resolve(process.env.BOTFLEET_UPDATE_LOCK || join(home, "Library/Caches/BotFleet/update.lock")),
    updatesDirectory: resolve(process.env.BOTFLEET_UPDATE_ROOT || join(home, "Library/Caches/BotFleet/updates")),
    ports: (process.env.BOTFLEET_UPDATE_PORTS || DEFAULT_PORTS.join(",")).split(",").map(Number),
    gracefulExitMs: Number(process.env.BOTFLEET_GRACEFUL_EXIT_MS || 20_000),
    termExitMs: Number(process.env.BOTFLEET_TERM_EXIT_MS || 60_000),
    exitWaitMs: environmentMs("BOTFLEET_EXIT_WAIT_MS", DEFAULT_EXIT_WAIT_MS),
    // How long a freshly started harness (and the app) may take to come up
    // before the update is called failed.  Long on purpose; see
    // DEFAULT_STARTUP_TIMEOUT_MS.
    startupTimeoutMs: environmentMs("BOTFLEET_STARTUP_TIMEOUT_MS", DEFAULT_STARTUP_TIMEOUT_MS),
    // How long work in flight gets to finish before apply pauses it, and,
    // only with --wait-for-idle, how long apply waits instead of pausing.
    // A flag wins over the environment; an unreadable value is the default.
    graceMs: parsed.graceMs ?? environmentMs("BOTFLEET_UPDATE_GRACE_MS", DEFAULT_GRACE_MS),
    waitForIdleMs: parsed.waitForIdleMs,
    roomWaitMs: environmentMs("BOTFLEET_UPDATE_ROOM_WAIT_MS", DEFAULT_ROOM_WAIT_MS),
    preflightRetryMs: environmentMs("BOTFLEET_PREFLIGHT_RETRY_MS", DEFAULT_PREFLIGHT_RETRY_MS),
    // How long a process that is not BotFleet may hold BotFleet state before
    // apply refuses (it is never signalled either way).
    unknownHolderWaitMs: environmentMs("BOTFLEET_UNKNOWN_HOLDER_WAIT_MS", DEFAULT_UNKNOWN_HOLDER_WAIT_MS),
    drainPollMs: environmentMs("BOTFLEET_DRAIN_POLL_MS", 5_000),
    force: Boolean(parsed.force || process.env.BOTFLEET_FORCE === "1"),
    // Set by main() once the progress record exists: what the drain is
    // waiting for, for the terminal and for the Mac and the phone.
    reportDetail: undefined,
    parsed,
  };
}

function environmentMs(name, fallback) {
  const raw = process.env[name];
  if (raw === undefined || raw.trim() === "") return fallback;
  const value = Number(raw);
  return Number.isFinite(value) && value >= 0 ? value : fallback;
}

async function sweepExpiredFailedInstallBundles(config, { reportKept = false } = {}) {
  const appDir = dirname(config.appPath);
  const bundleName = basename(config.appPath);
  const present = await listDirectory(appDir);
  const kept = present.filter(
    (name) => failedInstallBundles([name], bundleName).length === 1
      && !failedInstallBundlesToPrune(present, bundleName).includes(name),
  );
  if (reportKept) {
    for (const name of kept) {
      console.error(`A previous update left ${join(appDir, name)} behind; it is recent enough to keep as evidence of that failure.`);
    }
  }
  const { removed, failures } = pruneFailedInstallBundles(config.appPath, {
    listNames: () => present,
    remove: (target) => rmSync(target, { recursive: true, force: true }),
  });
  for (const path of removed) {
    console.log(`Removed ${basename(path)}, past the ${FAILED_INSTALL_KEEP}-bundle retention limit for failed installs.`);
  }
  for (const { path, error } of failures) {
    console.error(
      `Could not remove expired failed-install bundle ${path}: ${error?.message ?? error}; it will be cleaned up on a later sweep`,
    );
  }
}

async function sweepAbandonedStageDirectories(config, stageDirectories = []) {
  const { generations } = await rollbackGenerations(config, { stageDirectories });
  const { entries, referenced } = await stageEntries(config, generations);
  const stages = abandonedStages(entries, {
    referenced: [...referenced, ...stageDirectories.map((path) => resolve(path))],
  });
  for (const path of stages.prune) {
    if (!prunablePath(path, [config.updatesDirectory])) continue;
    await rm(path, { recursive: true, force: true });
    console.log(`Removed the leftover update stage ${path}`);
  }
  for (const path of stages.report) {
    console.error(`Update stage ${path} has no prepared manifest and no rollback generation, and holds files this updater did not write; it was left in place for manual review.`);
  }
}

/** Establish the requested desktop owner before its watchdog can start a source release. */
export function shouldStartDesktop({ updateApp, openApplication, wasRunning = true }) {
  return updateApp && openApplication !== false && wasRunning;
}

export async function startDesktopBeforeWatchdog({ desktop, open, verify, bootstrap }) {
  if (desktop) {
    await open();
    await verify();
  }
  await bootstrap();
}

/** A receipt is accepted only after the installed app and its local socket are independently observed. */
export async function desktopStartupPreflight(receipt, { appPids, listeners, localRuntime }) {
  if (!receipt || !["local", "remote"].includes(receipt.mode) ||
      !Number.isSafeInteger(receipt.pid) || receipt.pid <= 0 ||
      !Number.isSafeInteger(receipt.uiPort) || receipt.uiPort < 1 || receipt.uiPort > 65535 ||
      !Array.isArray(appPids) || appPids.length !== 1 || appPids[0] !== receipt.pid) {
    return { safe: false, reason: "Installed desktop has not confirmed its exact running process" };
  }
  const uiListeners = await listeners(receipt.uiPort);
  if (receipt.mode === "remote") {
    return uiListeners.length === 1 && uiListeners[0] === receipt.pid
      ? { safe: true, mode: "remote-desktop", pid: receipt.pid }
      : { safe: false, reason: "Remote desktop does not own its local UI listening socket" };
  }
  const snapshot = await localRuntime();
  if (!snapshot?.safe || snapshot.mode !== "authenticated") {
    return { safe: false, reason: snapshot?.reason || "Local desktop has no authenticated runtime owner" };
  }
  const uiOwner = uiListeners.length === 1 ? uiListeners[0] : null;
  if (uiOwner !== receipt.pid && uiOwner !== snapshot.pid) {
    return { safe: false, reason: "Desktop UI socket is not owned by the app or its authenticated local harness" };
  }
  return snapshot;
}

/** An in-place receipt write may be observed between bytes; every retry still validates the whole receipt. */
export async function observeDesktopStartup({ readReceipt, ...dependencies }) {
  let receipt;
  try { receipt = readReceipt(); }
  catch { return { safe: false, reason: "Desktop startup confirmation is not readable yet" }; }
  return desktopStartupPreflight(receipt, dependencies);
}

/** Recovery still attempts every watchdog if the preferred desktop cannot start. */
export async function restoreDesktopBeforeWatchdogs({ desktop, open, verify, bootstraps, record }) {
  if (desktop) await record(async () => { await open(); await verify(); });
  for (const bootstrap of bootstraps) await record(bootstrap);
}

export function createOperations(config) {
  let lastPreflight;
  const storeDeployPreparer = config.storeDeployPreparer ?? prepareStoreReleaseDeploy;
  // Trusted dependency custody for the release store, scoped to THIS run: a
  // fingerprint enters only from a tree this run installed from the
  // byte-verified lockfile (fresh stage or fresh reference), never from a
  // release's own snapshot of itself.  Built lazily during preflight or
  // preparation — always BEFORE the fence, never inside the interruption.
  const storeReferenceFingerprints = new Map();
  const referenceFingerprintFor = async (commit) => {
    if (storeReferenceFingerprints.has(commit)) return storeReferenceFingerprints.get(commit);
    const store = await storeHarnessState(config);
    const dir = await installReferenceDeps(config, commit, store.env);
    let fingerprint = null;
    try {
      fingerprint = captureDepsFingerprint(dir);
    } finally {
      await rm(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }).catch(() => {});
    }
    storeReferenceFingerprints.set(commit, fingerprint);
    return fingerprint;
  };
  config.storeAdapters = {
    ...config.storeAdapters,
    expectedDepsFingerprintFor: config.storeAdapters?.expectedDepsFingerprintFor ?? referenceFingerprintFor,
    registerTrustedFingerprint: (commit, fingerprint) => {
      storeReferenceFingerprints.set(commit, fingerprint);
    },
  };
  let desktopStartupRequest;
  let desktopStartupPath;
  const componentFlags = () => resolveUpdateComponentFlags(config.parsed.components);
  const git = (cwd, args, options) => run("git", ["-C", cwd, ...args], options);
  const gitOutput = (cwd, args, options) => output("git", ["-C", cwd, ...args], options);

  const sweepCandidates = async (directory, prefix, suffix, keepNames, roots) => {
    const { stale, unrecognised } = staleCandidateNames(await listDirectory(directory), { prefix, suffix, keepNames });
    for (const name of stale) {
      const path = join(directory, name);
      if (!prunablePath(path, roots)) continue;
      await rm(path, { recursive: true, force: true });
      console.log(`Removed the abandoned update candidate ${path}`);
    }
    for (const name of unrecognised) {
      console.error(`Update candidate ${join(directory, name)} does not name an updater process; it was left in place for manual review.`);
    }
  };

  const pruneSuperseded = async (keepReceiptPath, prepared, previous) => {
    const stageDirectories = prepared?.stageDirectory ? [prepared.stageDirectory] : [];
    const roots = [
      dirname(config.appPath),
      dirname(config.checkout),
      config.updatesDirectory,
      ...stageDirectories.map((path) => resolve(path)),
    ];
    const { generations, orphans } = await rollbackGenerations(config, { stageDirectories });

    // Settle anything an interrupted run left at `installing` before choosing
    // what to keep, so a stranded receipt does not sit there forever.
    for (const item of reconcilableGenerations(generations, {
      appPath: config.appPath,
      installedCommit: previous?.installedCommit,
    })) {
      const settled = {
        ...item.receipt,
        status: "verified",
        verifiedAt: new Date().toISOString(),
        reconciled: `Settled by a later update: this receipt's replacement ${String(item.receipt.replacementCommit).slice(0, 12)} was the installed, health-verified build when that update began.`,
      };
      await atomicJson(item.receiptPath, settled);
      item.receipt = settled;
      console.log(`Settled the interrupted rollback receipt ${item.receiptPath} as verified.`);
    }

    if (keepReceiptPath && !generations.some((item) => item.receiptPath === keepReceiptPath)) {
      console.error(`Refusing to prune: the rollback generation just written (${keepReceiptPath}) was not among those discovered.`);
    } else {
      for (const item of rollbackGenerationsToPrune(generations, { appPath: config.appPath, keepReceiptPath })) {
        for (const path of [item.receipt.rollbackBundle, item.receipt.rollbackDependencies]) {
          if (!prunablePath(path, roots)) continue;
          await rm(path, { recursive: true, force: true });
        }
        await rm(item.receiptPath, { force: true });
        const prunedBuild = item.receipt.previousInstalledCommit || item.receipt.previousCommit || "unknown";
        console.log(`Pruned the superseded rollback copy of ${String(prunedBuild).slice(0, 12)} (${item.receipt.rollbackBundle})`);
      }
    }

    await sweepCandidates(
      dirname(config.appPath),
      CANDIDATE_BUNDLE_PREFIX,
      ".app",
      previous?.candidatePath ? [basename(previous.candidatePath)] : [],
      roots,
    );
    await sweepCandidates(
      dirname(config.checkout),
      CANDIDATE_DEPENDENCY_PREFIX,
      "",
      previous?.candidateDependencies ? [basename(previous.candidateDependencies)] : [],
      roots,
    );
    // A dependency tree set aside by a failed rollback carries the pid of the
    // updater that parked it, so the same rule applies: gone once that process
    // is.  These are large, and unlike a failed application bundle there is
    // nothing in one to examine.
    await sweepCandidates(dirname(config.checkout), FAILED_DEPENDENCY_PREFIX, "", [], roots);

    await sweepAbandonedStageDirectories(config, stageDirectories);

    for (const orphan of orphans) {
      console.error(`Rollback bundle ${orphan} has no receipt; it was left in place for manual review.`);
    }
    for (const item of unclaimedGenerations(generations)) {
      console.error(`Rollback receipt ${item.receiptPath} names no installed application; it was left in place for manual review.`);
    }
    await sweepExpiredFailedInstallBundles(config, { reportKept: true });
  };

  return {
    acquireLock: (mode) => acquireDirectoryLock(config.lockDirectory, mode),

    resolveTarget: async (plan) => {
      // The wrapper (scripts/update-botfleet.sh) looked for the newest commit
      // on main with a successful hosted build and found none newer than the
      // installed one.  It hands that explanation here instead of ending the
      // run itself, so it is recorded in the progress file like any other
      // failure rather than being reported as an updater that never started.
      // An explicit --target never carries it.
      const nothingNewer = (process.env.BOTFLEET_UPDATE_SELECTION_FAILURE ?? "").trim();
      if (nothingNewer) throw new ResolutionError(nothingNewer, "no-green-build");
      const repository = plan.source || config.checkout;
      await git(repository, ["fetch", "origin", "main"]);
      const commit = await gitOutput(repository, ["rev-parse", "--verify", `${plan.target}^{commit}`]);
      if (!/^[a-f0-9]{40}$/.test(commit)) throw new Error(`Target did not resolve to a full commit: ${plan.target}`);
      const onMain = await git(repository, ["merge-base", "--is-ancestor", commit, "origin/main"], { allowFailure: true });
      if (onMain.code !== 0) throw new Error(`Target ${commit.slice(0, 12)} is not reachable from origin/main`);
      return commit;
    },

    prepareSource: async ({ source, stage, bundle, dependencies, targetCommit }) => {
      const stageDirectory = stage || join(config.updatesDirectory, `${targetCommit.slice(0, 12)}-${Date.now()}`);
      await mkdir(stageDirectory, { recursive: true, mode: 0o700 });
      await assertPrivateDirectory(stageDirectory, "Update stage");
      const live = await realpath(config.checkout);
      const staged = await realpath(stageDirectory);
      if (pathsOverlap(live, staged)) throw new Error("Update stage must be separate from the live always-on checkout");
      if (source) return {
        path: source,
        temporary: false,
        stageDirectory,
        providedBundle: bundle,
        providedDependencies: dependencies,
      };
      const sourcePath = join(stageDirectory, "source");
      await git(config.checkout, ["worktree", "add", "--detach", sourcePath, targetCommit]);
      return { path: sourcePath, temporary: true, stageDirectory };
    },

    assertStagingSource: async (source, targetCommit) => {
      const live = await realpath(config.checkout);
      const staging = await realpath(source.path);
      if (pathsOverlap(live, staging)) throw new Error("Staging source must be separate from the live always-on checkout");
      const liveDependencies = join(config.checkout, "node_modules");
      if (source.providedDependencies && await exists(liveDependencies) &&
          pathsOverlap(await realpath(source.providedDependencies), await realpath(liveDependencies))) {
        throw new Error("Imported dependencies must not be the live dependency tree");
      }
      if (source.providedBundle && await exists(config.appPath) &&
          pathsOverlap(await realpath(source.providedBundle), await realpath(config.appPath))) {
        throw new Error("Imported bundle must not be the installed application");
      }
      const head = await gitOutput(source.path, ["rev-parse", "HEAD"]);
      if (head !== targetCommit) throw new Error("Staging source is not at the requested target commit");
      const dirty = await gitOutput(source.path, ["status", "--porcelain"]);
      if (dirty) throw new Error("Staging source has changes; refusing a non-reproducible package");
    },

    installDependencies: async (source) => {
      if (source.providedDependencies) {
        await dependencyFingerprint(source.providedDependencies);
        await assertDependenciesMatchSource(source.providedDependencies, source.path);
        return;
      }
      console.log(`Installing locked dependencies in staging source ${source.path}`);
      await run("pnpm", ["install", "--frozen-lockfile"], { cwd: source.path, inherit: true, env: { CI: "true" } });
      await assertDependenciesMatchSource(join(source.path, "node_modules"), source.path);
    },

    buildBundle: async (source, targetCommit) => {
      if (source.providedBundle) return source.providedBundle;
      // Owner ruling 2026-10-01: GitHub's Mac runners do the building, always.
      // `pnpm package:mac:local` below is the 10-15 minute electron-builder run
      // that every recorded update failure was inside, so it is now the
      // explicit bypass rather than the default.
      const policy = updateSourcePolicy();
      if (policy !== "local") {
        try {
          const hosted = await downloadBuiltBundle({
            commit: targetCommit,
            destination: join(source.stageDirectory, "hosted"),
          });
          console.log(`Using the hosted build of ${targetCommit.slice(0, 12)} instead of packaging on this Mac`);
          return hosted.appPath;
        } catch (error) {
          // `ci` must fail loudly: silently falling back to a 15-minute local
          // build would make the ruling a suggestion and hide a broken pipeline.
          if (policy === "ci" || !isRecoverableResolutionFailure(error)) throw error;
          console.error(`No usable hosted build, so packaging on this Mac instead: ${error.message}`);
        }
      }
      const identities = await output("security", ["find-identity", "-v", "-p", "codesigning"]);
      if (!identities.includes(EXPECTED_SIGN_IDENTITY)) {
        throw new Error(`Required stable signing identity is unavailable: ${EXPECTED_SIGN_IDENTITY}`);
      }
      console.log(`Packaging staged commit ${targetCommit.slice(0, 12)} with the stable BotFleet signing identity`);
      const args = [
        join(source.path, "scripts/with-sentry-dsn.sh"),
        "pnpm",
        "package:mac:local",
        `-c.mac.identity=${BUILDER_SIGN_SELECTOR}`,
        "-c.mac.timestamp=none",
      ];
      try {
        await run("bash", args, {
          cwd: source.path,
          inherit: true,
          // This packages --arm64 --dir for the machine applying the update
          // (never --x64), so staging both cloudflared architectures here
          // downloads one only to discard it every run.  See
          // scripts/prepare-cloudflared.mjs's currentOnlyFromEnv().
          env: { CSC_IDENTITY_AUTO_DISCOVERY: "true", OMB_CLOUDFLARED_CURRENT: "1" },
        });
      } finally {
        await git(source.path, ["checkout", "--", ...GENERATED_PATHS], { allowFailure: true });
      }
      return join(source.path, "release/mac-arm64/BotFleet.app");
    },

    validateBundle: validateBuiltBundle,

    smokeTestBundle: async (builtBundle, targetCommit) => {
      if (!smokeTestEnabled()) {
        console.log("Skipping the staged smoke test (BOTFLEET_UPDATE_SMOKE=0); the candidate is unproven.");
        return;
      }
      const result = await runStagedSmokeTest({
        builtBundle,
        targetCommit,
        smokeImpl: smokeStagedServer,
        onRetry: ({ attempt, attempts }) =>
          console.log(`Staged candidate did not report ready (attempt ${attempt}/${attempts}); retrying once for a busy host.`),
      });
      console.log(`Staged candidate ${targetCommit.slice(0, 12)} booted, reported ready, and initialized node:sqlite ✓ (attempt ${result.attempts})`);
    },

    persistPrepared: async ({ source, targetCommit, builtBundle, identity }) => {
      const bundlePath = join(source.stageDirectory, "BotFleet.app");
      if (resolve(builtBundle) !== resolve(bundlePath)) {
        await rm(bundlePath, { recursive: true, force: true });
        await run("ditto", [builtBundle, bundlePath]);
      }
      const copiedIdentity = await validateBuiltBundle(bundlePath, targetCommit);
      if (copiedIdentity.designatedRequirement !== identity.designatedRequirement) {
        throw new Error("Staged copy changed the BotFleet signing requirement");
      }
      // The download unpacked into <stage>/hosted and the app was just copied out
      // of it, so that directory is now a second full copy of the bundle sitting
      // in the stage.  A stage holding prepared.json is never prunable — it is a
      // build a later `apply` can still install — so leaving it there means every
      // prepared stage, which is the normal state between two updates, holds a
      // duplicate of the app for as long as it exists.  Removed only after the
      // copy has been validated, so a failure still leaves it for diagnosis.
      const hostedScratch = join(source.stageDirectory, "hosted");
      if (resolve(hostedScratch) !== resolve(bundlePath) && await exists(hostedScratch)) {
        await rm(hostedScratch, { recursive: true, force: true });
      }
      const dependenciesPath = join(source.stageDirectory, "node_modules");
      const sourceDependencies = source.providedDependencies || join(source.path, "node_modules");
      const sourceDependencyFingerprint = await dependencyFingerprint(sourceDependencies);
      if (resolve(sourceDependencies) !== resolve(dependenciesPath)) {
        await rm(dependenciesPath, { recursive: true, force: true });
        await run("/bin/cp", ["-cR", sourceDependencies, dependenciesPath]);
      }
      const copiedDependencyFingerprint = await dependencyFingerprint(dependenciesPath);
      if (copiedDependencyFingerprint !== sourceDependencyFingerprint) {
        throw new Error("Staged dependency tree does not match the packaged source dependencies");
      }
      const manifest = {
        schemaVersion: PREPARED_SCHEMA_VERSION,
        sourceCommit: targetCommit,
        version: identity.version,
        apiVersion: identity.apiVersion,
        uiHash: identity.uiHash,
        build: identity.build,
        desktopStartupProtocol: identity.desktopStartupProtocol,
        teamIdentifier: identity.teamIdentifier,
        bundleIdentifier: identity.bundleIdentifier,
        designatedRequirement: identity.designatedRequirement,
        bundleName: basename(bundlePath),
        dependenciesName: basename(dependenciesPath),
        dependencyFingerprint: copiedDependencyFingerprint,
        createdAt: new Date().toISOString(),
      };
      const manifestPath = join(source.stageDirectory, "prepared.json");
      await atomicJson(manifestPath, manifest, 0o600);
      await chmod(manifestPath, 0o400);
      console.log(`Prepared ${targetCommit.slice(0, 12)} at ${source.stageDirectory}`);
      return { ...manifest, stageDirectory: source.stageDirectory, bundlePath, dependenciesPath, manifestPath, targetCommit };
    },

    releaseSource: async (source) => {
      if (source.temporary) {
        await git(config.checkout, ["worktree", "remove", "--force", source.path], { allowFailure: true });
      }
    },

    validatePrepared: async (prepared) => {
      const identity = await validateBuiltBundle(prepared.bundlePath, prepared.targetCommit);
      if (shouldStartDesktop({ updateApp: componentFlags().updateApp, openApplication: config.parsed.openApplication }) &&
          identity.desktopStartupProtocol !== 1) {
        throw new Error("The candidate predates desktop startup confirmation; a newer verified build is required");
      }
      if (identity.teamIdentifier !== prepared.teamIdentifier ||
          identity.bundleIdentifier !== prepared.bundleIdentifier ||
          identity.designatedRequirement !== prepared.designatedRequirement ||
          identity.version !== prepared.version || identity.apiVersion !== prepared.apiVersion || identity.uiHash !== prepared.uiHash ||
          identity.build !== prepared.build || identity.desktopStartupProtocol !== prepared.desktopStartupProtocol) {
        throw new Error("Prepared bundle identity no longer matches its immutable manifest");
      }
      if (await dependencyFingerprint(prepared.dependenciesPath) !== prepared.dependencyFingerprint) {
        throw new Error("Prepared dependency tree no longer matches its manifest");
      }
    },

    preflight: async (_prepared) => {
      // The always-on checkout is supposed to be a detached origin/main
      // checkout; this update moves it there when it applies.  If something
      // else moved it — a seat switching the checkout to a working branch is
      // the way this happens — the harness keeps serving that branch until the
      // next successful update, which is a long time to run code nobody
      // deployed on purpose.  Naming it costs one line and answers "why is my
      // app weeks behind main" without anyone having to remember to ask.
      await reportCheckoutDrift(config.checkout);
      lastPreflight = await runtimePreflight(config);
      return lastPreflight;
    },

    // What an earlier run left behind: a candidate bundle or dependency tree,
    // or a failed replacement's dependency tree, named after an updater that
    // is gone.  Swept at the start of every apply, not only after a verified
    // one, so a run of failures cannot pile them up (2026-10-09 left
    // /Applications/.BotFleet.update-86863-… and its dependency tree).  A
    // A deferred rollback's pending-recovery.json is reported here, not acted
    // on.  finish clears it after a later update is verified and live-ok.
    sweepLeftovers: async () => {
      const roots = [dirname(config.appPath), dirname(config.checkout), config.updatesDirectory];
      await sweepCandidates(dirname(config.appPath), CANDIDATE_BUNDLE_PREFIX, ".app", [], roots);
      await sweepCandidates(dirname(config.checkout), CANDIDATE_DEPENDENCY_PREFIX, "", [], roots);
      await sweepCandidates(dirname(config.checkout), FAILED_DEPENDENCY_PREFIX, "", [], roots);
      await sweepAbandonedStageDirectories(config);
      await sweepExpiredFailedInstallBundles(config);
      for (const name of await listDirectory(config.updatesDirectory)) {
        const receipt = join(config.updatesDirectory, name, "pending-recovery.json");
        if (await exists(receipt)) {
          console.error(`An earlier update deferred its rollback (${receipt}); this update goes ahead and supersedes it.`);
        }
      }
    },

    // The invariant: BotFleet is left running.  Called before the first
    // preflight (a harness an earlier failure left stopped is started, so a
    // stale owner record does not refuse every later update) and after every
    // failure.  A no-op when a harness answers.
    ensureRunning: async () => ensureBotFleetRunning({
      answers: async () => (await Promise.all(config.ports.map((port) => probeHealthWithRetry(port, { dataDirectory: config.dataDirectory }))))
        .some((item) => item.kind === "botfleet"),
      bundleBusy: () => bundleProcessPids(config.appPath),
      mismatch: async () => {
        const [head, appCommit] = await Promise.all([
          gitOutput(config.checkout, ["rev-parse", "HEAD"]).catch(() => null),
          installedBuildCommit(config.appPath),
        ]);
        return head && appCommit && head !== appCommit
          ? `the checkout is at ${head.slice(0, 12)} but ${config.appPath} was built from ${appCommit.slice(0, 12)}`
          : null;
      },
      start: async ({ appStillQuitting }) => {
        const plist = harnessBootstrapPlist(config, {
          plistExists: await exists(config.plist),
          legacyPlistExists: await exists(config.legacyPlist),
        });
        if (await exists(plist)) {
          const label = await startedHarnessLabel(config, plist);
          const loaded = await run("launchctl", ["print", `${config.domain}/${label}`], { allowFailure: true });
          // Loaded but not running: kickstart it.  Not loaded: bootstrap it.
          await run("launchctl", loaded.code === 0
            ? ["kickstart", `${config.domain}/${label}`]
            : ["bootstrap", config.domain, plist], { allowFailure: true });
        }
        if (config.parsed.openApplication !== false && !appStillQuitting) {
          await run("open", [config.appPath], { allowFailure: true });
        }
      },
      timeoutMs: config.startupTimeoutMs,
      exitWaitMs: config.exitWaitMs,
      report: config.reportDetail,
    }),

    fence: async () => fenceRuntimeAdmission(config),

    capturePrevious: async (prepared) => {
      const { updateApp } = componentFlags();
      const checkoutCommit = await gitOutput(config.checkout, ["rev-parse", "HEAD"]);
      // What the store-backed launcher currently serves, so rollback can
      // point the store back at it.  Null on a checkout-backed host.
      const storeState = await storeHarnessState(config);
      const releaseCommit = storeState.mode === "release" ? await storeCurrentCommit(storeState.env) : null;
      if (storeState.mode === "release" && !releaseCommit) {
        // The pointer exists but names nothing resolvable (a dangling link, a
        // non-commit directory, or a manifest that does not bind to it).  A
        // capture with no prior release would let rollback restore the
        // checkout while the FAILED release kept serving, so refuse here,
        // before anything moves.
        throw new Error("Release store pointer is present but unresolvable; refusing update until the store is cleared");
      }
      const dirty = await gitOutput(config.checkout, ["status", "--porcelain"]);
      if (dirty) {
        // Name them.  An untracked directory left by an earlier failure blocks
        // every later update, and a refusal that does not say which path is at
        // fault gives the operator nothing to act on.
        throw new Error(`Live always-on checkout has changes; refusing update:\n${dirty}`);
      }
      if (!(await exists(config.appPath))) throw new Error(`Installed BotFleet app is missing: ${config.appPath}`);
      const resourceGuard = await guardInstalledResources({
        appPath: config.appPath,
        updatesDirectory: config.updatesDirectory,
        updateApp,
        force: config.force,
      });
      const liveDependencies = join(config.checkout, "node_modules");
      const dependencyDetails = await lstat(liveDependencies);
      if (!dependencyDetails.isDirectory() || dependencyDetails.isSymbolicLink()) {
        throw new Error(`Live dependency tree must be a real directory: ${liveDependencies}`);
      }
      const installedIdentity = await signatureIdentity(config.appPath, {
        allowLegacyBundleId: true,
        skipSealVerify: resourceGuard.skipSealVerify,
      });
      const installedCommit = await installedBuildCommit(config.appPath);
      const installedDependencyFingerprint = await dependencyFingerprint(liveDependencies);
      const [launchd, legacyLaunchd] = await Promise.all([
        run("launchctl", ["print", `${config.domain}/${config.label}`], { allowFailure: true }),
        run("launchctl", ["print", `${config.domain}/${config.legacyLabel}`], { allowFailure: true }),
      ]);
      // Every process inside the bundle, not only its main binary: the swap
      // renames the whole directory, so an embedded driver or helper app has
      // to be accounted for too.  Resolved afresh on every pass: a bot's own
      // tool holding the database for a moment is waited out, not refused
      // (`waitOutUnrecognizedHolders`), and the next pass no longer sees it.
      const { bundlePids, runtimeCandidates, pids: livePids, processCommands, processCwds } =
        await waitOutUnrecognizedHolders(async () => {
          const bundle = await bundleProcessPids(config.appPath);
          const holders = await sqliteHolders(config.dataDirectory);
          const candidates = [...new Set([...(lastPreflight?.pids || []), lastPreflight?.pid, ...holders].filter(Number.isInteger))];
          // Exited processes (zombies above all) are not captured: quiesce
          // would wait on a pid that can never go away, and a defunct process
          // fails the identity check below.
          const captured = await captureProcessIdentities([...candidates, ...bundle], config);
          return { ...captured, bundlePids: bundle, runtimeCandidates: candidates };
        }, { windowMs: config.unknownHolderWaitMs, report: config.reportDetail });
      const runtimePids = runtimeCandidates.filter((pid) => livePids.includes(pid));
      const appPids = bundlePids.filter((pid) => livePids.includes(pid));
      const stamp = Date.now();
      const generation = `${stamp}-${checkoutCommit.slice(0, 12)}`;
      let rollback = {
        path: null,
        directory: null,
        placement: null,
        crossVolume: false,
        crossVolumeReason: undefined,
      };
      if (updateApp) {
        rollback = await resolveRollbackPlacement({
          livePath: config.appPath,
          stageDirectory: prepared.stageDirectory,
          stageName: basename(config.appPath),
          generation,
          adjacentPath: join(dirname(config.appPath), `.BotFleet.rollback-${generation}.app`),
        });
        // Refuse here, before the interruption boundary, rather than at the
        // install step: after the boundary this refusal would run rollback(),
        // and rollback() restores whatever sits at the rollback path — which in
        // that case is an older generation, not this run's prior bundle.
        if (await exists(rollback.path)) {
          throw new Error(`Rollback path already exists before install: ${rollback.path}`);
        }
      }
      const rollbackDependencies = join(dirname(config.checkout), `.botfleet-server.node_modules.rollback-${generation}`);
      if (await exists(rollbackDependencies)) {
        throw new Error(`Dependency rollback path already exists before install: ${rollbackDependencies}`);
      }
      return {
        checkoutCommit,
        releaseCommit,
        installedIdentity,
        installedCommit,
        installedDependencyFingerprint,
        swap: {},
        launchdLoaded: launchd.code === 0,
        legacyLaunchdLoaded: legacyLaunchd.code === 0,
        appWasRunning: appPids.length > 0,
        runtimePids,
        appPids,
        processCommands,
        processCwds,
        rollbackPath: rollback.path,
        rollbackDirectory: rollback.directory,
        rollbackPlacement: rollback.placement,
        crossVolume: rollback.crossVolume,
        crossVolumeReason: rollback.crossVolumeReason,
        candidatePath: join(dirname(config.appPath), `${CANDIDATE_BUNDLE_PREFIX}${process.pid}-${stamp}.app`),
        rollbackDependencies,
        candidateDependencies: join(dirname(config.checkout), `${CANDIDATE_DEPENDENCY_PREFIX}${process.pid}-${stamp}`),
        resourceBackup: resourceGuard.backupPath,
      };
    },

    materializeCandidate: async (prepared, previous) => {
      const { updateApp, updateServer } = componentFlags();
      if (updateApp) {
        await rm(previous.candidatePath, { recursive: true, force: true });
        await run("ditto", [prepared.bundlePath, previous.candidatePath]);
        const identity = await validateBuiltBundle(previous.candidatePath, prepared.targetCommit);
        if (identity.designatedRequirement !== prepared.designatedRequirement ||
            !applicationIdentitiesCanTransition(previous.installedIdentity, identity)) {
          throw new Error("Candidate and installed app do not share an accepted signing identity");
        }
      }
      if (updateServer) {
        await rm(previous.candidateDependencies, { recursive: true, force: true });
        await run("/bin/cp", ["-cR", prepared.dependenciesPath, previous.candidateDependencies]);
        if (await dependencyFingerprint(previous.candidateDependencies) !== prepared.dependencyFingerprint) {
          throw new Error("Materialized dependency candidate does not match the prepared tree");
        }
      }
      // The release-store deploy is PREPARED here, before the fence: staging,
      // source verification, the dependency install, and any trusted
      // reference build are minutes of work and network failure modes that
      // must never sit inside the interruption window.  The boundary itself
      // (advanceCheckout) only swaps the pointer.
      await storeDeployPreparer(config, prepared, previous);
      // A rollback would restore the release serving NOW: keep its trusted
      // dependency custody ready too, so a mid-transaction rollback never
      // needs an install inside its own fence.
      if (previous.releaseCommit && previous.releaseCommit !== prepared.targetCommit) {
        await (config.storeAdapters?.expectedDepsFingerprintFor ?? referenceFingerprintFor)(previous.releaseCommit);
      }
    },

    cleanupCandidate: async (_prepared, previous) => {
      await rm(previous.candidatePath, { recursive: true, force: true });
      await rm(previous.candidateDependencies, { recursive: true, force: true });
    },

    quiesce: async (previous) => {
      const { updateApp } = componentFlags();
      await bootOutHarnessForQuiesce(config, previous);
      if (updateApp) {
        await run("osascript", ["-e", 'if application "BotFleet" is running then tell application "BotFleet" to quit'], { allowFailure: true });
      }
      // Re-resolve what holds BotFleet state now rather than trusting the
      // capture.  The embedded driver and the helper apps start on demand, so
      // one can appear between the capture and the shutdown; and the harness
      // the capture saw can have been replaced since, so its recorded pid is
      // gone or names someone else while the replacement owns the database
      // and port 8799.  The captured pids still go in, as hints that
      // terminateVerified drops once their identity no longer matches.
      // Re-resolved on every pass, for the same reason as at capture: a
      // non-BotFleet process holding BotFleet state is waited out and never
      // signalled, and a refusal names it.
      await waitOutUnrecognizedHolders(async () => {
        const [currentHolders, health] = await Promise.all([
          sqliteHolders(config.dataDirectory),
          Promise.all(config.ports.map((port) => probeHealth(port, { dataDirectory: config.dataDirectory }))),
        ]);
        const currentBundlePids = updateApp ? await bundleProcessPids(config.appPath) : [];
        const current = ownedRuntimePids({ holders: currentHolders, bundlePids: currentBundlePids, health });
        const shutdownPids = updateApp
          ? [...previous.runtimePids, ...previous.appPids, ...current]
          : [...previous.runtimePids, ...current];
        await terminateVerified(
          shutdownPids,
          previous,
          config,
          { current },
        );
      }, { windowMs: config.unknownHolderWaitMs, report: config.reportDetail });
    },

    assertQuiesced: async (previous) => {
      const { updateApp } = componentFlags();
      // Waited for, not checked once: on a loaded Mac the app's own verified
      // processes can take minutes to quit (2026-10-09, "BotFleet process
      // 11736 still runs from inside /Applications/BotFleet.app after
      // graceful shutdown").  A process still there gets one verified SIGTERM;
      // never SIGKILL.
      await waitForBotFleetExit(async () => {
        const holders = await sqliteHolders(config.dataDirectory);
        if (holders.length) {
          return { reason: `BotFleet database still has ${holders.length} live holders after graceful shutdown`, pids: holders };
        }
        if (updateApp) {
          // A process can hold no database handle and answer no port while still
          // running out of the installed bundle.  Renaming that bundle under it is
          // exactly what leaves the owner looking at a rollback name, so the swap
          // waits for the bundle to be empty of processes, not only for its state
          // — and that means the whole bundle: the main binary, the embedded
          // computer-use driver, and the speech and recorder helper apps.
          const appPids = await bundleProcessPids(config.appPath);
          if (appPids.length) {
            return { reason: `BotFleet process ${appPids.join(", ")} still runs from inside ${config.appPath} after graceful shutdown`, pids: appPids };
          }
        }
        const health = await Promise.all(config.ports.map((port) => probeHealthWithRetry(port, { dataDirectory: config.dataDirectory })));
        const portError = quiescedPortError(health);
        return portError ? { reason: portError, pids: [] } : null;
      }, {
        windowMs: config.exitWaitMs,
        report: config.reportDetail,
        nudge: ({ pids }) => (pids.length ? terminateVerified(pids, previous ?? {}, config, { current: pids }) : undefined),
      });
    },

    advanceCheckout: async (prepared, previous) => {
      const targetCommit = prepared.targetCommit;
      await git(config.checkout, ["checkout", "--detach", targetCommit]);
      const head = await gitOutput(config.checkout, ["rev-parse", "HEAD"]);
      if (head !== targetCommit) throw new Error("Live checkout did not advance to the prepared commit");
      // The checkout is the updater's source of truth either way.  What RUNS
      // is a second question: a store-backed launcher serves the release the
      // pointer names, so the deploy is not done until the store holds this
      // commit and the pointer says so.  A checkout-backed host is untouched.
      await deployStoreReleaseIfBacked(config, prepared, previous);
    },

    installCandidate: async (prepared, previous) => {
      const { updateApp, updateServer, mode } = componentFlags();
      const liveDependencies = join(config.checkout, "node_modules");
      if (await exists(previous.rollbackDependencies)) {
        throw new Error(`Dependency rollback path already exists: ${previous.rollbackDependencies}`);
      }
      previous.installedAt = new Date().toISOString();
      const receiptPath = rollbackReceiptPathForPrevious(previous);
      if (updateApp) {
        // The renamed executable cannot decrypt the Keychain item Electron
        // safeStorage created under com.botfleet.app.  The still-authorized
        // predecessor writes credentials.migration.json before the swap.
        if (shouldExportSafeStorageBeforeRename(
          previous.installedIdentity.bundleIdentifier,
          prepared.bundleIdentifier,
        )) {
          const executable = join(config.appPath, "Contents/MacOS/BotFleet");
          await run(executable, [SAFE_STORAGE_EXPORT_FLAG]);
        }
        // capturePrevious already refused a pre-existing rollback path before the
        // boundary; this repeats the check because the window between them is
        // where a concurrent run would have to have raced the updater lock.
        if (await exists(previous.rollbackPath)) throw new Error(`Rollback path already exists: ${previous.rollbackPath}`);
        await mkdir(previous.rollbackDirectory, { recursive: true, mode: 0o700 });
      }
      // Written before the first rename, so a run killed mid-swap leaves a
      // record naming which application the displaced bundle came from and
      // what commit it is, not just a directory somebody has to identify.
      await atomicJson(receiptPath, rollbackReceipt(prepared, previous, config, { status: "installing", components: mode }));
      if (updateApp && updateServer) {
        await swapPreparedFiles({
          appPath: config.appPath,
          candidateApp: previous.candidatePath,
          rollbackApp: previous.rollbackPath,
          liveDependencies,
          candidateDependencies: previous.candidateDependencies,
          rollbackDependencies: previous.rollbackDependencies,
          progress: previous.swap,
        });
      } else if (updateServer) {
        await swapDependencyTree({
          liveDependencies,
          candidateDependencies: previous.candidateDependencies,
          rollbackDependencies: previous.rollbackDependencies,
          progress: previous.swap,
        });
      } else {
        await swapApplicationBundle({
          appPath: config.appPath,
          candidateApp: previous.candidatePath,
          rollbackApp: previous.rollbackPath,
          progress: previous.swap,
        });
      }
      await atomicJson(receiptPath, rollbackReceipt(prepared, previous, config, { status: "installing", components: mode }));
      if (updateApp) {
        await run("touch", [config.appPath]);
        const register = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister";
        await run(register, ["-f", config.appPath], { allowFailure: true });
      }
    },

    prepareCredentials: async (prepared) => {
      if (!componentFlags().updateApp) return;
      const receiptPath = credentialPreparationReceiptPath(prepared);
      await rm(receiptPath, { force: true });
      const executable = join(config.appPath, "Contents/MacOS/BotFleet");
      await run(executable, [`--prepare-update-credentials=${receiptPath}`]);
      await assertPrivateRegularFile(receiptPath, "Credential migration receipt");
      const receipt = await parseJsonFile(receiptPath, "Credential migration receipt");
      if (!validUpdateCredentialReceipt(receipt, prepared.targetCommit)) {
        throw new Error("Installed candidate did not prove durable credential marker preparation");
      }
    },

    startHarness: async (prepared, previous) => {
      const plist = harnessBootstrapPlist(config, {
        plistExists: await exists(config.plist),
        legacyPlistExists: await exists(config.legacyPlist),
      });
      if (plist === config.legacyPlist) {
        console.error(`LaunchAgent ${config.label} is not installed at ${config.plist} yet; bootstrapping the legacy ${config.legacyLabel} plist until the migration materializes it.`);
      }
      // Recorded before the bootstrap: a bootstrap that errors can still have
      // loaded the job, and rollback must boot out the label that is running.
      if (previous) previous.startedHarnessLabel = await startedHarnessLabel(config, plist);
      await startDesktopBeforeWatchdog({
        desktop: shouldStartDesktop({ updateApp: componentFlags().updateApp, openApplication: config.parsed.openApplication }),
        open: async () => {
          desktopStartupPath = join(prepared.stageDirectory, "desktop-startup.json");
          await rm(desktopStartupPath, { force: true });
          const startupIdentity = {
            sourceCommit: prepared.targetCommit, version: prepared.version, apiVersion: prepared.apiVersion, uiHash: prepared.uiHash,
          };
          if (prepared.build !== undefined) startupIdentity.build = prepared.build;
          desktopStartupRequest = createDesktopStartupRequest(desktopStartupPath, startupIdentity);
          await run("open", ["-a", config.appPath, "--args", `--update-startup-receipt=${desktopStartupPath}`]);
        },
        verify: () => waitForStartup({
          attempt: async () => observeDesktopStartup({
              readReceipt: () => readDesktopStartupReceipt(desktopStartupPath, desktopStartupRequest),
              appPids: await exactAppPids(config.appPath), listeners: localListenerPids,
              localRuntime: () => runtimeIdentityPreflight(config, prepared, { depsFingerprint: previous?.releaseDepsFingerprint ?? null }),
            }),
          timeoutMs: config.startupTimeoutMs,
          what: "the packaged version",
          fallback: "Installed application did not prove its expected build and ownership",
          report: config.reportDetail,
        }),
        bootstrap: () => run("launchctl", ["bootstrap", config.domain, plist]),
      });
    },

    verifyHarness: async (prepared, previous) => {
      // A slow boot is waited out, with progress; only a harness that has really
      // died (its launchd job exited) ends the wait early.
      await waitForStartup({
        attempt: () => runtimeIdentityPreflight(config, prepared, { depsFingerprint: previous?.releaseDepsFingerprint ?? null }),
        crashed: () => launchdExitReason(
          [previous?.startedHarnessLabel ?? config.label],
          { print: (label) => run("launchctl", ["print", `${config.domain}/${label}`], { allowFailure: true }) },
        ),
        timeoutMs: config.startupTimeoutMs,
        what: "the new version",
        fallback: "Updated harness did not prove its expected build and ownership before timeout",
        report: config.reportDetail,
      });
      // The runtime's own answer is not the whole proof on a store-backed
      // host: also verify, from outside the process, that the owner runs from
      // the activated release and that the release's bytes ARE the prepared
      // commit's tree.  A runtime can only claim; this checks.
      await assertStoreReleaseRunning(config, prepared, previous);
    },

    startApplication: async (_prepared, previous, options) => {
      if (!componentFlags().updateApp) return;
      // open(1) activates an already-running instance of the bundle identifier
      // instead of launching a second one, so a survivor from the renamed
      // bundle would simply come forward under the rollback name.  Refuse
      // before opening anything and let the transaction roll back.
      const survivors = await bundleProcessPids(previous.rollbackPath);
      const survivingError = survivingRollbackProcessError(survivors, previous.rollbackPath);
      if (survivingError) throw new Error(survivingError);
      if (options.openApplication !== false) await run("open", [config.appPath]);
    },

    verifySingleOwner: async (prepared, previous) => {
      const { updateApp } = componentFlags();
      if (!updateApp) {
        const snapshot = await runtimeIdentityPreflight(config, prepared, { depsFingerprint: previous?.releaseDepsFingerprint ?? null });
        if (!snapshot.safe || snapshot.mode !== "authenticated") {
          throw new Error(snapshot.reason || "Updated harness did not prove authenticated single ownership");
        }
        return;
      }
      if (config.parsed.openApplication !== false) {
        await waitForStableApplication({
          samplePids: () => exactAppPids(config.appPath),
          attachmentError: async () => {
            const snapshot = await runtimeIdentityPreflight(config, prepared, { depsFingerprint: previous?.releaseDepsFingerprint ?? null });
            if (!snapshot.safe || snapshot.mode !== "authenticated") {
              return snapshot.reason || "Updated application did not attach to the authenticated single data owner";
            }
            const desktop = await observeDesktopStartup({
                readReceipt: () => readDesktopStartupReceipt(desktopStartupPath, desktopStartupRequest),
                appPids: await exactAppPids(config.appPath), listeners: localListenerPids, localRuntime: async () => snapshot,
              });
            return desktop?.safe ? null : desktop?.reason || "Desktop startup is incomplete";
          },
          timeoutMs: config.startupTimeoutMs,
          report: config.reportDetail,
        });
      } else {
        const snapshot = await runtimeIdentityPreflight(config, prepared, { depsFingerprint: previous?.releaseDepsFingerprint ?? null });
        if (!snapshot.safe || snapshot.mode !== "authenticated") {
          throw new Error(snapshot.reason || "Updated application did not attach to the authenticated single data owner");
        }
      }
      const survivors = await bundleProcessPids(previous.rollbackPath);
      const survivingError = survivingRollbackProcessError(survivors, previous.rollbackPath);
      if (survivingError) throw new Error(survivingError);
    },

    finish: async (prepared, previous) => {
      const { updateApp, mode } = componentFlags();
      const receiptPath = rollbackReceiptPathForPrevious(previous);
      await atomicJson(receiptPath, rollbackReceipt(prepared, previous, config, {
        status: "verified",
        verifiedAt: new Date().toISOString(),
        components: mode,
      }));
      console.log(`Updated BotFleet to ${prepared.targetCommit.slice(0, 12)} (${mode} components).`);
      if (updateApp) console.log(`Recoverable prior bundle: ${previous.rollbackPath}`);
      console.log(`Recoverable prior dependency tree: ${previous.rollbackDependencies}`);
      console.log(`Recoverable prior checkout commit: ${previous.checkoutCommit}`);
      if (previous.rollbackPlacement === "adjacent") {
        console.log(`The prior bundle stayed beside the installed app: ${previous.crossVolumeReason}`);
      }
      // The update is verified, so everything older than this generation is
      // now dead weight.  A prune failure is reported but never fails a good
      // install: the new bundle is already running.
      try {
        await pruneSuperseded(receiptPath, prepared, previous);
      } catch (error) {
        console.error(`Could not prune superseded BotFleet rollback copies: ${error instanceof Error ? error.message : String(error)}`);
      }
      let live = "not-live";
      try {
        live = liveHealthMark(await healthTopology(config.ports, { dataDirectory: config.dataDirectory }));
        if (live === LIVE_OK) {
          const cleared = await clearPendingRecoveryAfterLiveOk({
            updatesDirectory: config.updatesDirectory,
            liveMark: live,
          });
          if (cleared.length) console.log(`Cleared pending recovery after live-ok: ${cleared.join(", ")}`);
        }
      } catch (error) {
        live = "not-live";
        console.error(`Pending-recovery markers were left in place: ${error instanceof Error ? error.message : String(error)}`);
      }
      try {
        await writeLastResult(config.updatesDirectory, {
          outcome: "verified",
          command: config.parsed.command,
          at: new Date().toISOString(),
          message: `Updated BotFleet to ${prepared.targetCommit.slice(0, 12)}.`,
          targetCommit: prepared.targetCommit,
          live,
        });
      } catch (error) {
        console.error(`Could not record the update result: ${error instanceof Error ? error.message : String(error)}`);
      }
    },

    rollback: async (prepared, previous, originalError) => {
      const { updateApp } = componentFlags();
      const [holders, appPids, health] = await Promise.all([
        sqliteHolders(config.dataDirectory),
        updateApp ? bundleProcessPids(config.appPath) : Promise.resolve([]),
        Promise.all(config.ports.map((port) => probeHealth(port, { dataDirectory: config.dataDirectory }))),
      ]);
      const runtimePids = health.filter((item) => item.kind === "botfleet").map((item) => item.pid);
      const runningPids = [...new Set([...holders, ...appPids, ...runtimePids])];
      // Only a harness that answers can own active work.  Processes with no
      // harness answering are on their way out, and are waited out below.
      const harnessAnswers = runtimePids.length > 0;
      let readiness = { safe: true };
      if (runningPids.length && harnessAnswers) {
        try {
          // At once: no hold and no grace against the replacement.
          readiness = await fenceRuntimeAdmission(rollbackFenceConfig(config));
        } catch (error) {
          readiness = { safe: false, reason: error instanceof Error ? error.message : String(error) };
        }
      }
      const refusal = rollbackReadinessError(runningPids.length, readiness, { harnessAnswers });
      if (refusal) {
        const receiptPath = pendingRecoveryReceiptPath(prepared);
        try {
          await atomicJson(receiptPath, {
            schemaVersion: 1,
            status: "pending-recovery",
            reason: refusal,
            updateError: originalError instanceof Error ? originalError.message : String(originalError),
            replacementCommit: prepared.targetCommit,
            previousCommit: previous.checkoutCommit,
            installedApp: config.appPath,
            rollbackBundle: previous.rollbackPath,
            rollbackPlacement: previous.rollbackPlacement,
            liveDependencies: join(config.checkout, "node_modules"),
            rollbackDependencies: previous.rollbackDependencies,
            candidateBundle: previous.candidatePath,
            candidateDependencies: previous.candidateDependencies,
            rollbackBundleHoldsPriorCopy: previous.swap?.rollbackAppHolds === true,
            rollbackDependenciesHoldPriorCopy: previous.swap?.rollbackDependenciesHold === true,
            liveCheckout: config.checkout,
            runningPids,
            observedAt: new Date().toISOString(),
          });
        } catch (receiptError) {
          throw new AggregateError(
            [new Error(refusal), receiptError],
            "Replacement may own active work; rollback was deferred and its recovery receipt could not be written",
          );
        }
        throw new Error(`Replacement may own active work; rollback was deferred without interrupting it.  Recovery receipt: ${receiptPath}`);
      }

      const stopErrors = [];
      const recordStop = async (operation) => {
        try { await operation(); } catch (error) { stopErrors.push(error); }
      };
      for (const label of rollbackHarnessBootoutLabels(config, previous)) {
        await recordStop(async () => {
          await run("launchctl", ["bootout", `${config.domain}/${label}`], { allowFailure: true });
          // bootout exits nonzero when the job was already gone, so its exit
          // code cannot separate "removed" from "failed".  Confirm the job
          // is absent before any file moves, or its KeepAlive can relaunch
          // the failed replacement over the restore.
          if (!(await waitForLaunchdBootout(config.domain, label))) {
            throw new Error(`Could not boot out ${label} for rollback: ${config.domain}/${label} is still loaded`);
          }
        });
      }
      if (updateApp) {
        await recordStop(async () => {
          await run("osascript", ["-e", 'if application "BotFleet" is running then tell application "BotFleet" to quit'], { allowFailure: true });
        });
      }
      await recordStop(async () => {
        const holders = await sqliteHolders(config.dataDirectory);
        const bundlePids = updateApp ? await bundleProcessPids(config.appPath) : [];
        await terminateVerified(
          [...holders, ...bundlePids],
          { ...previous, runtimePids: [...new Set([...previous.runtimePids, ...holders])] },
          config,
        );
      });
      await recordStop(async () => {
        let strangerSaid = false;
        // Waited for, bounded, like the install's own shutdown: a replacement
        // slow to quit is not a reason to leave the Mac half-rolled-back.
        await waitForBotFleetExit(async () => {
          const [holders, bundlePids, health, owner] = await Promise.all([
            sqliteHolders(config.dataDirectory),
            updateApp ? bundleProcessPids(config.appPath) : Promise.resolve([]),
            Promise.all(config.ports.map((port) => probeHealthWithRetry(port, { dataDirectory: config.dataDirectory }))),
            readOwner(config.dataDirectory).catch(() => null),
          ]);
          const stranger = health.filter((item) => item.kind === "foreign" || item.kind === "http");
          if (stranger.length && !strangerSaid) {
            strangerSaid = true;
            console.error(`Something other than BotFleet answers port ${stranger.map((item) => item.port).join(", ")}; rollback is not waiting on it.`);
          }
          const owned = ownedRuntimePids({ holders, bundlePids, health, ownerPid: owner?.pid });
          return owned.length
            ? { reason: `Rollback cannot mutate files while BotFleet process ${owned.join(", ")} still owns its bundle, database, or health endpoint`, pids: owned }
            : null;
        }, {
          windowMs: config.exitWaitMs,
          report: config.reportDetail,
          nudge: ({ pids }) => terminateVerified(pids, { ...previous, runtimePids: [...new Set([...previous.runtimePids, ...pids])] }, config, { current: pids }),
        });
      });
      if (stopErrors.length) throw new AggregateError(stopErrors, "Could not quiesce the failed replacement for safe rollback");

      const errors = [];
      const record = async (operation) => {
        try { await operation(); } catch (error) { errors.push(error); }
      };
      // Restore only from copies THIS run put at the rollback paths.  A bundle
      // that was already sitting there belongs to an older generation, and
      // promoting it over the installed app would silently downgrade the Mac
      // by two releases instead of undoing one failed install.
      await record(async () => {
        const liveDependencies = join(config.checkout, "node_modules");
        if (previous.swap?.rollbackDependenciesHold && await exists(previous.rollbackDependencies)) {
          if (await exists(liveDependencies)) {
            // Beside the checkout, never inside it.  `.gitignore` covers
            // `node_modules` exactly, so a sibling named `node_modules.failed-…`
            // is untracked, and the dirty-checkout guard would then refuse
            // every later update until somebody found and removed it.
            const setAside = join(dirname(config.checkout), `${FAILED_DEPENDENCY_PREFIX}${process.pid}-${Date.now()}`);
            await rename(liveDependencies, setAside);
            console.error(`The failed replacement's dependency tree was set aside at ${setAside}`);
          }
          await rename(previous.rollbackDependencies, liveDependencies);
          previous.swap.rollbackDependenciesHold = false;
        }
      });
      await record(async () => {
        if (previous.swap?.rollbackAppHolds && await exists(previous.rollbackPath)) {
          let failedReplacementPath = null;
          if (await exists(config.appPath)) {
            failedReplacementPath = `${config.appPath}.failed-${Date.now()}`;
            await rename(config.appPath, failedReplacementPath);
          }
          await rename(previous.rollbackPath, config.appPath);
          previous.swap.rollbackAppHolds = false;
          if (failedReplacementPath && await exists(failedReplacementPath)) {
            try {
              await rm(failedReplacementPath, { recursive: true, force: true });
              console.log(`Removed the failed replacement bundle ${failedReplacementPath}`);
            } catch (cleanupError) {
              console.error(
                `Could not remove the failed replacement bundle ${failedReplacementPath}: ${cleanupError.message}; it will be cleaned up by the next sweep`,
              );
            }
          }
        }
      });
      await record(async () => { await git(config.checkout, ["checkout", "--detach", previous.checkoutCommit]); });
      await record(async () => {
        if (previous.releaseCommit) {
          // The launcher serves the release the pointer names: restoring the
          // checkout without restoring the pointer would leave the FAILED
          // release serving under a restored checkout.
          await swapCurrent({ commit: previous.releaseCommit, env: storeEnvFor(config) });
        }
      });
      await record(async () => { await rm(previous.candidatePath, { recursive: true, force: true }); });
      await record(async () => { await rm(previous.candidateDependencies, { recursive: true, force: true }); });
      // The receipt describes two copies, the bundle and the dependency tree,
      // so it may only go when neither is still parked at a rollback path.
      // Each restore clears its own flag on success; a dependency restore that
      // throws leaves its flag set even though the bundle restore afterwards
      // succeeds, and that tree is then the only copy there is.  Deleting the
      // receipt is right when both flags are clear: either both copies were
      // restored, or the swap failed on its first rename and neither ever left
      // its place, which the provisional receipt cannot know when it is written.
      await record(async () => {
        if (previous.swap?.rollbackAppHolds || previous.swap?.rollbackDependenciesHold) return;
        await rm(rollbackReceiptPathForPrevious(previous), { force: true });
      });
      await record(async () => {
        const head = await gitOutput(config.checkout, ["rev-parse", "HEAD"]);
        if (head !== previous.checkoutCommit) throw new Error("Rollback did not restore the prior checkout commit");
        if (previous.releaseCommit) {
          const current = await storeCurrentCommit(storeEnvFor(config));
          if (current !== previous.releaseCommit) throw new Error("Rollback did not restore the prior release pointer");
        }
        const identity = await signatureIdentity(config.appPath, {
          allowLegacyBundleId: previous.installedIdentity.bundleIdentifier === LEGACY_BUNDLE_ID,
        });
        if (identity.designatedRequirement !== previous.installedIdentity.designatedRequirement) {
          throw new Error("Rollback did not restore the prior application identity");
        }
        const fingerprint = await dependencyFingerprint(join(config.checkout, "node_modules"));
        if (fingerprint !== previous.installedDependencyFingerprint) {
          throw new Error("Rollback did not restore the prior dependency tree");
        }
      });
      if (errors.length) throw new AggregateError(errors, "One or more rollback file restorations failed");

      const rollbackPlistExists = await exists(config.plist);
      const rollbackHarnessPlists = rollbackHarnessBootstrapPlists(config, previous, {
        plistExists: rollbackPlistExists,
        legacyPlistExists: await exists(config.legacyPlist),
        plistLabel: config.customPlist && rollbackPlistExists ? await launchAgentPlistLabel(config.plist) : null,
      });
      await restoreDesktopBeforeWatchdogs({
        desktop: shouldStartDesktop({ updateApp, openApplication: config.parsed.openApplication, wasRunning: previous.appWasRunning }),
        open: () => run("open", [config.appPath]),
        verify: () => waitForStartup({
          attempt: () => runtimePreflight(config),
          timeoutMs: config.startupTimeoutMs,
          what: "the restored application",
          fallback: "Restored application did not regain authenticated ownership",
          report: config.reportDetail,
        }),
        bootstraps: rollbackHarnessPlists.map((plist) => () => run("launchctl", ["bootstrap", config.domain, plist])),
        record,
      });
      if (previous.launchdLoaded || previous.legacyLaunchdLoaded || previous.appWasRunning) await record(async () => {
        // The restored build boots as slowly as the one it replaced did: on
        // 2026-10-09 it took about two minutes at a load average near 900.  The
        // same long wait, with progress, and the same early stop for a job that
        // has really died.
        await waitForStartup({
          attempt: () => runtimePreflight(config),
          crashed: () => launchdExitReason(
            [config.label, config.legacyLabel],
            { print: (label) => run("launchctl", ["print", `${config.domain}/${label}`], { allowFailure: true }) },
          ),
          timeoutMs: config.startupTimeoutMs,
          what: "the restored version",
          fallback: "Restored BotFleet runtime did not regain safe single ownership",
          report: config.reportDetail,
        });
      });
      if (errors.length) throw new AggregateError(errors, "One or more rollback restart operations failed");
      console.error(`Update failed; restored BotFleet bundle and checkout ${previous.checkoutCommit.slice(0, 12)}.`);
    },
  };
}

export async function loadPrepared(stageDirectory) {
  await assertPrivateDirectory(stageDirectory, "Update stage");
  const manifestPath = join(stageDirectory, "prepared.json");
  await assertPrivateRegularFile(manifestPath, "Prepared update manifest");
  const manifest = await parseJsonFile(manifestPath, "Prepared update manifest");
  if (manifest?.schemaVersion !== PREPARED_SCHEMA_VERSION || !/^[a-f0-9]{40}$/.test(manifest?.sourceCommit || "") ||
      manifest?.teamIdentifier !== EXPECTED_TEAM_ID ||
      (manifest?.bundleIdentifier !== EXPECTED_BUNDLE_ID && manifest?.bundleIdentifier !== LEGACY_BUNDLE_ID) ||
      !Number.isInteger(manifest?.apiVersion) || !/^[a-f0-9]{64}$/.test(manifest?.uiHash || "") ||
      typeof manifest?.designatedRequirement !== "string" || manifest?.bundleName !== "BotFleet.app" ||
      manifest?.dependenciesName !== "node_modules" ||
      !/^[a-f0-9]{64}$/.test(manifest?.dependencyFingerprint || "")) {
    throw new Error("Prepared update manifest has an invalid identity");
  }
  return {
    ...manifest,
    targetCommit: manifest.sourceCommit,
    stageDirectory,
    manifestPath,
    bundlePath: join(stageDirectory, manifest.bundleName),
    dependenciesPath: join(stageDirectory, manifest.dependenciesName),
  };
}

/**
 * Has this run already finished?
 *
 * The second of two guards against a relaunch loop.  `launchctl submit` keeps
 * a job ALIVE ON FAILURE, so every non-zero exit is relaunched by launchd —
 * and a deterministic failure is then retried forever, each attempt staging
 * another full copy of the source.  The harness removes the label as soon as
 * it sees a run settle (`server/update-control.ts`), but a relaunch can race
 * that removal, so the relaunched process asks the progress record it was
 * pointed at whether this run id is already over.  A different run id is a
 * different run and says nothing about this one.
 */
export function settledRunOutcome(record, runId) {
  if (!record || typeof record !== "object" || Array.isArray(record)) return null;
  if (!runId || record.runId !== runId) return null;
  if (typeof record.finishedAt !== "string" || !record.finishedAt) return null;
  if (typeof record.outcome !== "string" || !record.outcome) return null;
  return { outcome: record.outcome, message: typeof record.message === "string" ? record.message : "" };
}

/** The progress record on disk, or null for anything unreadable or torn.  A
 * record nobody can parse is not evidence that the run finished. */
async function readProgressRecord(path) {
  try {
    return JSON.parse(await readFile(path, "utf8"));
  } catch {
    return null;
  }
}

export async function main(argv = process.argv.slice(2)) {
  if (process.platform !== "darwin" && process.env.BOTFLEET_UPDATE_ALLOW_NON_DARWIN !== "1") {
    throw new Error("The BotFleet Mac updater only runs on macOS");
  }
  const parsed = parseArguments(argv);
  if (parsed.help) {
    console.log(usage());
    return;
  }
  // Before anything is created, touched or locked: a relaunch of a run that
  // already has an outcome does nothing at all and exits 0, which is also
  // what tells launchd to stop relaunching it.
  if (parsed.progress && parsed.runId) {
    const settled = settledRunOutcome(await readProgressRecord(parsed.progress), parsed.runId);
    if (settled) {
      console.log(
        `Update run ${parsed.runId} already finished as ${settled.outcome}; this relaunch is doing nothing.${
          settled.message ? `  ${settled.message}` : ""}`,
      );
      return;
    }
  }
  const config = createConfig(parsed);
  if (parsed.command === "unquiesce") {
    const lock = await acquireDirectoryLock(config.lockDirectory, "unquiesce");
    try {
      await releaseRuntimeAdmission(config);
    } finally {
      await lock.release();
    }
    console.log("Released the BotFleet runtime admission fence.");
    return;
  }
  if (parsed.command === "status") {
    console.log(renderUpdateStatus(await collectUpdateStatus(config)).trimEnd());
    return;
  }
  if (parsed.command === "recover") {
    const lock = await acquireDirectoryLock(config.lockDirectory, "recover");
    try {
      const outcome = await recoverFromLatestBackup(config);
      try {
        await writeLastResult(config.updatesDirectory, {
          outcome: outcome.restored ? "restored" : "unchanged",
          command: "recover",
          at: new Date().toISOString(),
          message: outcome.message,
          live: null,
        });
      } catch (error) {
        console.error(`Could not record the recover result: ${error instanceof Error ? error.message : String(error)}`);
      }
    } finally {
      await lock.release();
    }
    return;
  }
  const bare = createOperations(config);
  // The detached run is the only kind the desktop app and the phone can
  // start, and neither can be its parent — so a progress file is the whole
  // channel.  Instrumenting the adapter keeps the coordinator untouched.
  // Creating the recorder writes that file once, and throws if it cannot:
  // the channel is proven here, before `perform` touches anything, because an
  // install nobody can report on is worse than an install that never ran.
  const progress = parsed.progress
    ? createUpdateProgress({
        path: parsed.progress,
        runId: parsed.runId || randomUUID(),
        command: parsed.command,
        target: parsed.target,
      })
    : null;
  config.reportDetail = (detail) => {
    console.log(`${detail}...`);
    progress?.note({ detail });
  };
  const operations = progress ? instrumentOperations(bare, progress) : bare;
  const perform = async () => {
    if (parsed.command === "prepare") return prepareUpdate(parsed, operations);
    if (parsed.command === "apply") {
      return applyPreparedUpdate(await loadPrepared(parsed.stage), { ...parsed, signals: process }, operations);
    }
    return runUpdate(parsed, { ...parsed, signals: process }, operations);
  };
  const recordFailure = async (error) => {
    if (!["update", "apply", "prepare"].includes(parsed.command)) return;
    try {
      await writeLastResult(config.updatesDirectory, {
        outcome: "failed",
        command: parsed.command,
        at: new Date().toISOString(),
        message: error instanceof Error ? error.message : String(error),
        live: null,
      });
    } catch (recordError) {
      console.error(`Could not record the update result: ${recordError instanceof Error ? recordError.message : recordError}`);
    }
  };
  if (!progress) {
    try {
      await perform();
    } catch (error) {
      await recordFailure(error);
      throw error;
    }
    return;
  }
  try {
    await perform();
    progress.finish("verified", parsed.command === "prepare"
      ? "The update was prepared."
      : "The update installed and verified.");
  } catch (error) {
    await recordFailure(error);
    progress.finish(
      outcomeForError(error, { rolledBack: progress.record.rolledBack }),
      outcomeMessage(error),
    );
    throw error;
  }
}

// Node's ESM loader realpaths the entry module, so import.meta.url names the
// physical file while process.argv[1] keeps whatever spelling the caller used.
// On macOS os.tmpdir() is /var/folders/..., and /var is a symlink to
// /private/var, so the wrapper's bootstrap copy under mktemp -d compared
// unequal, main() never ran, and the updater exited 0 without a word.  Compare
// physical paths.  This file must stay self-contained: the installed wrapper
// archives a fixed list of updater files, so a new import here would break the
// bootstrap on every Mac that already has that wrapper.
function isEntryModule() {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return realpathSync(entry) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isEntryModule()) {
  main().catch((error) => {
    console.error(`BotFleet update failed: ${error?.message || error}`);
    process.exitCode = 1;
  });
}


