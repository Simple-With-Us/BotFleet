// The harness's background job registry (jobs P1,
// docs/plans/2026-10-01-background-jobs-and-subagents-decision.md).
//
// One registry per harness owns every job a bot starts with `job_start`: it
// admits it, runs it (server/jobs/runner.ts), keeps its log and metadata in
// the data folder, stops it, and says when it ended.  Everything a person or
// a bot sees about a job comes from here: the header pill (a debounced
// full-set frame per thread), `job_output`, and the notice the bot reads.
//
// Rules this file keeps, each from the decision doc:
//
//   - Caps: 3 running jobs per thread, 4 per bot, 8 per host.  The per-thread
//     and per-bot caps stay refusals in every mode, because they are about
//     the bot.  The per-host cap is a refusal in This Mac Only and an
//     eligibility input in a server mode, where a job no host can take right
//     now is `queued` with a `queuedReason`.  Memory/storage pressure queues
//     in every mode.  (The controller-role exception to the jobs decision
//     doc's "refused, never queued" ruling; native server mode plan slice 8a.)
//   - Limits: 60 minutes unless the bot names one, at most 240 (an owner may
//     raise the ceiling to 6 hours).  Deadlines count AWAKE time: the tick
//     credits the monotonic clock's advance (`performance.now()`, which does
//     not run while the Mac sleeps — mach continuous time is the one that
//     does), so a Mac that slept overnight does not wake to every job timed
//     out, and a starved event loop still credits every awake second.
//   - Output: an 8 MiB log, cut back to its newest half when it passes that,
//     checked twice a second while any job runs.  A job printing faster than
//     64 MiB a second is stopped: nothing a person reads prints that fast,
//     and the disk is the owner's.  `jobs.json` keeps at most 500 records; the
//     oldest finished go first, with their files.
//   - Stop: SIGTERM to the group, SIGKILL after 5 s.
//   - Restart (v1): shutdown stops every job and marks it `lost` (a forced
//     update stops them before it restarts).  At boot a job settles from its
//     `exit` file when it has one; otherwise a leader whose start time still
//     matches is killed, and the job is `lost`.  A group whose leader is gone
//     is never signalled by its number — that number may now be someone
//     else's group — so the sweep stops exactly the processes carrying the
//     lost job's id instead.  Nothing at boot wakes a bot.  A five-minute
//     sweep stops any process still carrying the id of a job that is over.
//   - Redaction: labels and output pass `redactSecretsInText` on their way
//     out, and a read never ends inside a line when it can end at one, so a
//     secret is never split across two reads where neither half matches;
//     raw commands are confined to the bounded private pending-command spool
//     approved for restart recovery (BF-2604), never the public record file.
//
// What this file does NOT do: decide whether to wake a bot (server/jobs/
// wake.ts), or ask anyone for approval (the tool host, behind the per-turn
// grant).  It never publishes on the runtime bus either: a job's events must
// not touch the 20-minute stall watchdog or fold into a turn.

import { constants, existsSync, fstatSync, fsyncSync, ftruncateSync, mkdirSync, openSync, closeSync, readFileSync, readSync, statSync, unlinkSync, writeSync } from "node:fs";
import { constants as osConstants } from "node:os";
import { join } from "node:path";

import { z } from "zod";

import {
  JOB_CAP_PER_BOT,
  JOB_CAP_PER_HOST,
  JOB_CAP_PER_THREAD,
  JOB_DEFAULT_MINUTES,
  JOB_FINISHED_MAX_AGE_MS,
  JOB_LOG_MAX_BYTES,
  JOB_MEMORY_LIMIT_REASON,
  JOB_MODEL_MAX_MINUTES,
  JOB_OWNER_MAX_MINUTES,
  JOB_RECORD_MAX,
  formatJobDuration,
  isJobActive,
  jobElapsedMs,
  newJobId,
  sortJobsForDisplay,
  type JobKilledBy,
  type JobOnComplete,
  type JobSnapshot,
  type JobsFrame,
} from "../../shared/jobs.ts";
import { writeFileAtomic } from "../atomic.ts";
import { loadHostId } from "../host-id.ts";
import { HOST_ID_PATTERN, type HostId, type PlacementJobOutput, type PlacementMode } from "../../shared/placement.ts";
import type { PlacementControllerBridge } from "../placement-controller-bridge.ts";
import type { PlacementWorkerRuntime } from "../placement-worker-runtime.ts";
import { redactSecretsInText } from "../redact.ts";
import { commandLabel, groupAlive, killGroup, signalGroup, startedNear, GROUP_KILL_GRACE_MS } from "../tools/process-group.ts";
import { modelShellEnv } from "../tools/shell-env.ts";
import { createHostProbe, DEFAULT_ADMISSION, pressureRefusal, type AdmissionThresholds, type HostProbe } from "./admission.ts";
import { DedicatedJobMemoryObservation, readExitFile, spawnJobProcess, type JobSpawnResult, type JobSpawnSpec } from "./runner.ts";
import { createJobProcessLister, type JobProcessLister } from "./sweep.ts";
import { PendingCommandSpool, PENDING_COMMAND_MAX_CHARS } from "./pending-spool.ts";

/** The live settings the registry reads on every decision. */
export interface JobsSettings {
  /** Job tools are offered at all (default on for HTTP-lane bots). */
  enabled: boolean;
  /** A finished job may wake an idle bot (the `jobs.wake` kill switch). */
  wake: boolean;
  /** Command-line engines are offered the job tools over MCP too (jobs P2).
   *  The owner's `jobs.cliLanes` switch, on unless they turned it off. */
  cliLanes: boolean;
  defaultMinutes: number;
  /** The most a bot may ask for: 240 unless the owner raised it (≤ 360). */
  maxMinutes: number;
  queueWaitMinutes: number;
  admission: AdmissionThresholds;
  /** Cores' worth of CPU time a job may average over its run limit before
   *  `ulimit -t` ends it. */
  cpuCores: number;
}

export const DEFAULT_JOBS_SETTINGS: JobsSettings = {
  enabled: true,
  wake: true,
  cliLanes: true,
  defaultMinutes: JOB_DEFAULT_MINUTES,
  maxMinutes: JOB_MODEL_MAX_MINUTES,
  queueWaitMinutes: 24 * 60,
  admission: DEFAULT_ADMISSION,
  cpuCores: 2,
};

/** The config block as an owner may write it in `config.json`. */
export interface JobsConfigInput {
  enabled?: boolean;
  wake?: boolean;
  /** Jobs are offered to command-line engines over MCP as well (jobs P2).
   *  Absent is on, per the owner's ruling (e); `false` returns the tools to
   *  the HTTP lane only. */
  cliLanes?: boolean;
  defaultMinutes?: number;
  maxMinutes?: number;
  queueWaitMinutes?: number;
  // The three headroom knobs arrive as `number | null` on the wire (`null`
  // clears back to unset); `finite` below already reads null as absent, so
  // resolution keeps emitting `number | undefined` and every downstream
  // `!== undefined` check is unchanged.
  admission?: { maxSwapPercent?: number; minFreeDiskMb?: number | null; minFreeInodes?: number | null; reservedCpuCores?: number | null; reservedRamMb?: number | null; minMemoryAvailablePercent?: number | null };
  cpuCores?: number;
}

const finite = (value: number | null | undefined): value is number =>
  value !== undefined && value !== null && Number.isFinite(value);

/** Resolve the owner's `jobs` config against the defaults and the hard
 *  ceilings: no setting can lift the run limit past 6 hours. */
export function resolveJobsSettings(input: JobsConfigInput | undefined): JobsSettings {
  const maxMinutes = finite(input?.maxMinutes)
    ? Math.min(JOB_OWNER_MAX_MINUTES, Math.max(1, Math.floor(input.maxMinutes)))
    : JOB_MODEL_MAX_MINUTES;
  const defaultMinutes = finite(input?.defaultMinutes)
    ? Math.min(maxMinutes, Math.max(1, Math.floor(input.defaultMinutes)))
    : Math.min(maxMinutes, JOB_DEFAULT_MINUTES);
  const swap = input?.admission?.maxSwapPercent;
  const disk = input?.admission?.minFreeDiskMb;
  const inodes = input?.admission?.minFreeInodes;
  const admission: AdmissionThresholds = {
    maxSwapPercent: finite(swap) ? Math.min(100, Math.max(1, swap)) : DEFAULT_ADMISSION.maxSwapPercent,
    minFreeDiskBytes: finite(disk) ? Math.max(0, disk) * 1024 * 1024 : DEFAULT_ADMISSION.minFreeDiskBytes,
  };
  if (finite(inodes)) admission.minFreeInodes = Math.min(Number.MAX_SAFE_INTEGER, Math.max(0, Math.floor(inodes)));
  // Headroom (P-BF-6 B7): set only when the owner set the knob — no defaults.
  const reservedCpu = input?.admission?.reservedCpuCores;
  const reservedRam = input?.admission?.reservedRamMb;
  const minMemPercent = input?.admission?.minMemoryAvailablePercent;
  if (finite(reservedCpu)) admission.reservedCpuCores = Math.min(64, Math.max(0, Math.floor(reservedCpu)));
  if (finite(reservedRam)) admission.reservedRamBytes = Math.max(0, Math.floor(reservedRam)) * 1024 * 1024;
  if (finite(minMemPercent)) admission.minMemoryAvailablePercent = Math.min(100, Math.max(0, minMemPercent));
  return {
    enabled: input?.enabled !== false,
    wake: input?.wake !== false,
    cliLanes: input?.cliLanes !== false,
    defaultMinutes,
    maxMinutes,
    queueWaitMinutes: finite(input?.queueWaitMinutes) ? Math.min(10080, Math.max(1, Math.floor(input.queueWaitMinutes))) : DEFAULT_JOBS_SETTINGS.queueWaitMinutes,
    admission,
    cpuCores: finite(input?.cpuCores) ? Math.min(64, Math.max(1, input.cpuCores)) : DEFAULT_JOBS_SETTINGS.cpuCores,
  };
}

/** A job as the registry keeps it: the snapshot every client sees, plus what
 *  only the harness needs.  The raw command is deliberately absent. */
interface JobRecord extends JobSnapshot {
  /** Local private payload ownership; no command is stored in this record. */
  pendingCommand?: boolean;
  /** The wrapper shell's pid, which is also the job's process-group id. */
  pid: number | null;
  /** Wall time the spawn was recorded, to recognise the leader at boot. */
  spawnedAt: number;
  /** The leader has exited (its pid may now belong to someone else). */
  leaderExited: boolean;
  logPath: string;
  exitPath: string;
  /** Logical byte offsets each reader has consumed up to. */
  modelCursor: number;
  ownerCursor: number;
  /** Logical bytes cut from the front of the log by the 8 MiB cap. */
  droppedBytes: number;
  /** Awake milliseconds the job has run, credited by the tick. */
  awakeMs: number;
  /** The thread has shown this job's "Job Finished" row. */
  announced: boolean;
}

const RecordFile = z.array(
  z.object({
    id: z.string().regex(/^job_[0-9A-Za-z]{10,40}$/),
    botId: z.string(),
    threadId: z.string(),
    turnId: z.string().optional(),
    origin: z.enum(["botfleet", "native"]),
    kind: z.enum(["shell"]),
    label: z.string(),
    cwd: z.string(),
    status: z.enum(["queued", "dispatching", "worker-unreachable", "running", "stopping", "completed", "failed", "killed", "lost"]),
    controllerHostId: z.string().regex(HOST_ID_PATTERN).transform((value) => value as HostId).optional(),
    host: z.string().regex(HOST_ID_PATTERN).transform((value) => value as HostId).optional(),
    leaseId: z.string().min(1).optional(),
    epoch: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER).optional(),
    placedReason: z.string().optional(),
    queuedReason: z.string().optional(),
    pendingCommand: z.boolean().optional(),
    exitCode: z.number().int().nullable(),
    signal: z.string().nullable(),
    startedAt: z.number(),
    endedAt: z.number().nullable(),
    timeoutMs: z.number(),
    onComplete: z.enum(["wake", "notice", "none"]),
    notice: z.enum(["pending", "delivered", "none"]),
    killedBy: z.enum(["model", "owner", "timeout", "limit", "system"]).optional(),
    reason: z.string().optional(),
    pid: z.number().int().positive().nullable(),
    spawnedAt: z.number(),
    leaderExited: z.boolean(),
    modelCursor: z.number().nonnegative(),
    ownerCursor: z.number().nonnegative(),
    droppedBytes: z.number().nonnegative(),
    awakeMs: z.number().nonnegative(),
    announced: z.boolean().default(false),
  }),
);

export interface JobStartRequest {
  botId: string;
  threadId: string;
  turnId?: string;
  command: string;
  cwd: string;
  /** What the bot asked for; clamped to the settings' ceiling. */
  timeoutMinutes?: number;
  /** `wake` for a 1:1 thread, `notice` for a room. */
  onComplete: Exclude<JobOnComplete, "none">;
}

export type JobStartResult =
  | { ok: true; job: JobSnapshot; note?: string }
  | { ok: false; error: string };

export interface JobOutputChunk {
  /** Redacted text. */
  text: string;
  /** Bytes past this chunk that a further read returns now: more than one
   *  read's worth was waiting.  Zero when the rest is only a line the job is
   *  still printing, which waits for its end rather than being split. */
  remaining: number;
  /** Bytes the reader missed because the log cap cut them first. */
  dropped: number;
  /** Bytes of a line the job is still printing, held back until it ends. */
  held: number;
  /** The worker omitted subsequent output at its capture limit. */
  captureTruncated?: true;
}

export interface OwnerOutput {
  text: string;
  /** Logical offsets of `text`. */
  from: number;
  to: number;
  /** Logical size of everything the job has printed. */
  end: number;
  /** Logical bytes no longer on disk (the 8 MiB cap). */
  dropped: number;
  /** The worker omitted subsequent output at its capture limit. */
  captureTruncated?: true;
}

export interface JobRegistryDeps {
  /** Immutable rollback capability, established before any startup recovery.
   * Passive registries observe records without claiming, settling, or killing. */
  passive?: boolean;
  /** `<data folder>/jobs`. */
  dir: string;
  /** The data folder itself — whose disk admission measures. */
  dataDir: string;
  settings: () => JobsSettings;
  /** Whether the rolling spend ceiling refuses unattended work now. */
  spendBlocked: () => boolean;
  /** Why a running job may not keep running, or null when it may: its bot
   *  or thread was deleted, or the bot lost the host-shell grant a job
   *  needs.  Asked on every tick, so a change made on any screen stops the
   *  job within one tick, whatever route made it.  `forget`: the job's
   *  thread or bot is gone, so once it has stopped its record and log go too
   *  — a deleted conversation's output is not left for its bot to read. */
  stopReason?: (job: JobSnapshot) => { reason: string; forget: boolean } | null;
  /** The launch variables a job's shell is given (server/launch-identity.ts),
   *  for the bot and thread that started it.  A job is a shell the model
   *  started, so a fleet tool run from it must see the same launcher and seat
   *  as one run from the engine.  Absent, the job gets `modelShellEnv()`. */
  launchEnv?: (botId: string, threadId: string) => NodeJS.ProcessEnv;
  /** The debounced full-set frame for one thread. */
  broadcast: (frame: JobsFrame) => void;
  /** A job ended (any status).  `notice` is the line the bot should read,
   *  or null when nobody needs telling.  `row`: the thread has not shown a
   *  "Job Finished" row for it yet.  `boot`: the job was settled while the
   *  harness started, which must never wake a bot. */
  onFinished?: (job: JobSnapshot, notice: string | null, how: { row: boolean; boot: boolean }) => void;
  now?: () => number;
  /** Milliseconds that advance only while the machine is awake: the job
   *  deadline clock.  Default `performance.now()`, which libuv takes from
   *  `mach_absolute_time` / `CLOCK_UPTIME_RAW` on macOS and
   *  `CLOCK_MONOTONIC` on Linux — none of them run during sleep. */
  awakeNow?: () => number;
  /** Most awake time one tick may credit.  A safety net should the clock
   *  above ever count a sleep after all: a sleep then costs a job a minute,
   *  never its whole limit. */
  maxTickCreditMs?: number;
  tickMs?: number;
  /** How often running jobs' logs are held to their cap. */
  logCheckMs?: number;
  /** A job whose output grows faster than this is stopped. */
  floodBytesPerSecond?: number;
  sweepMs?: number;
  frameDebounceMs?: number;
  graceMs?: number;
  logMaxBytes?: number;
  recordMax?: number;
  /** Most disk the logs of finished jobs may hold between them. */
  finishedLogBudgetBytes?: number;
  /** How long a finished job's record and log are kept. */
  finishedMaxAgeMs?: number;
  spawn?: (spec: JobSpawnSpec) => JobSpawnResult;
  /** The placement mode this harness runs under.  Absent is This Mac Only,
   *  where the per-host running cap still refuses; in a server mode a job
   *  past that cap queues instead. */
  placementMode?: () => PlacementMode;
  /** The placement bridge:  in a server mode a job start is a request to the
   *  controller, so the job is admitted into the controller's own queue and
   *  this registry keeps no copy of it.  Absent is This Mac Only, where the
   *  registry runs the job exactly as it always has. */
  placementBridge?: PlacementControllerBridge;
  /** The placement worker runtime (slice T5): when this host runs as an
   *  execution worker, this runtime manages heartbeats, assignment pulls,
   *  stop receipts, and durable report settlement. */
  placementWorkerRuntime?: PlacementWorkerRuntime;
  /** The jobs the controller's queue still holds, named by their bot and
   *  their conversation.  In a server mode this registry keeps no copy of a
   *  controller-owned job, so the per-bot and per-thread caps count them
   *  from there.  Absent is This Mac Only, where the local records are the
   *  only ones and the caps count them alone. */
  placementActiveJobs?: () => Array<{ botId: string; threadId: string }>;
  /** How long a queued job may wait for a host before it expires unrun.
   *  Absent: DEFAULT_QUEUE_WINDOW_MS, so the queue always expires. */
  queueWindowMs?: number;
  probe?: HostProbe;
  listProcesses?: JobProcessLister;
  leaderStartedNear?: (pid: number, at: number) => Promise<boolean>;
  platform?: NodeJS.Platform;
  log?: (line: string) => void;
}

/** Finished records a frame carries per thread, newest first. */
const FRAME_FINISHED_LIMIT = 20;

/** Why a job was lost when the harness stopped: true whether it is quitting
 *  or restarting, which a SIGTERM cannot tell apart. */
export const JOB_STOPPED_REASON = "BotFleet's server stopped";

/** How often finished records are checked for a deleted thread or bot, and
 *  held to their age and disk budget. */
const FORGET_CHECK_MS = 60_000;

/** The logs of finished jobs are kept for a week, and no more than this much
 *  of them: the oldest go first.  (500 records of 8 MiB each would be 4 GiB on
 *  a Mac whose disk gates sit at 2 GB free.) */
export { JOB_FINISHED_MAX_AGE_MS } from "../../shared/jobs.ts";
export const JOB_FINISHED_LOG_BUDGET_BYTES = 256 * 1024 * 1024;

/** A waiting deadline independent of the execution timeout. */
export const DEFAULT_QUEUE_WINDOW_MS = DEFAULT_JOBS_SETTINGS.queueWaitMinutes * 60_000;

/** A finished job whose process could have left strays that matter this long
 *  after it ended.  Past it the sweep has had every chance to stop them. */
const SWEEP_RELEVANT_MS = 24 * 60 * 60_000;

/** Output faster than this is a runaway (`yes`, an error loop), not a log. */
export const JOB_FLOOD_BYTES_PER_SECOND = 64 * 1024 * 1024;

/** A byte that can sit inside a credential: the redactor's patterns are
 *  runs of these, so a cut between two of them can split a secret. */
function tokenByte(byte: number): boolean {
  return (
    (byte >= 0x30 && byte <= 0x39) || // 0-9
    (byte >= 0x41 && byte <= 0x5a) || // A-Z
    (byte >= 0x61 && byte <= 0x7a) || // a-z
    byte === 0x2b || byte === 0x2d || byte === 0x2e || byte === 0x2f || // + - . /
    byte === 0x3d || byte === 0x5f || byte === 0x7e || // = _ ~
    byte >= 0x80 // inside a multi-byte character: never a place to cut
  );
}

const PEM_BEGIN = /-----BEGIN [A-Z ]*PRIVATE KEY-----/g;
const PEM_END = /-----END [A-Z ]*PRIVATE KEY-----/;

/** Where a read of `buffer[0, length)` may end without splitting a secret.
 *
 *  `final`: nothing more will ever follow (the job ended and this is the end
 *  of its log), so everything goes.  Otherwise the read ends after the last
 *  line break in it — the redactor's header and key-value patterns run to
 *  the end of a line, so a whole line is the unit that redacts right.  A
 *  window with no line break at all (one 16 KB line) ends at the last byte
 *  that cannot be part of a token, so no token is split; only a window that
 *  is one unbroken token is cut where it stands.  A private key whose END
 *  marker is not in the window is left for the next read whole.
 *
 *  `full`: the window was filled, so more is waiting — the read must move
 *  forward.  A window that is not full ends at the job's latest byte; its
 *  unfinished last line waits (`0` when nothing whole is there yet). */
export function safeReadEnd(buffer: Buffer, length: number, final: boolean, full: boolean): number {
  if (final || length === 0) return length;
  let end = 0;
  for (let i = length - 1; i >= 0; i -= 1) {
    const byte = buffer[i]!;
    if (byte === 0x0a || byte === 0x0d) {
      end = i + 1;
      break;
    }
  }
  if (end === 0 && full) {
    for (let i = length - 1; i > 0; i -= 1) {
      if (!tokenByte(buffer[i]!)) {
        end = i + 1;
        break;
      }
    }
    if (end === 0) end = length;
  }
  if (end === 0) return 0;
  // A private key cut before its END marker would leave its body bare in the
  // next read (the PEM pattern anchors on BEGIN).  Hold the block back, from
  // the start of the BEGIN line — also when that is the start of this very
  // read, which is where the hold-back of an earlier read leaves it.
  const text = buffer.subarray(0, end).toString("latin1");
  let lastBegin = -1;
  for (const match of text.matchAll(PEM_BEGIN)) lastBegin = match.index;
  if (lastBegin >= 0 && !PEM_END.test(text.slice(lastBegin))) {
    const lineStart = text.lastIndexOf("\n", lastBegin) + 1;
    if (lineStart > 0) return lineStart;
    // The key opens the window.  More is waiting only when the window is
    // full, and then the key is longer than any real one: the read has to
    // move on (the next read finds itself inside a key, see `startsInsideKey`).
    // Otherwise the rest has not been printed yet: wait for it.
    if (!full) return 0;
  }
  return end;
}

/** How far back from a read's start to look for the BEGIN marker of a private
 *  key the read opens inside.  Real keys are a few KB; one that is longer
 *  than this is not a key worth the extra read. */
const PEM_LOOKBACK_BYTES = 32 * 1024;

/** Whether the log's bytes just before logical offset `at` leave a private
 *  key open: a BEGIN marker with no END after it.  A read that starts there
 *  has the key's body with no marker to anchor the redactor on.  `fd` reads
 *  the log file, whose first byte is logical offset `dropped`. */
function startsInsideKey(fd: number, dropped: number, at: number): boolean {
  const base = Math.max(dropped, at - PEM_LOOKBACK_BYTES);
  const span = at - base;
  if (span <= 0) return false;
  const buffer = Buffer.alloc(span);
  const read = readSync(fd, buffer, 0, span, base - dropped);
  const text = buffer.subarray(0, read).toString("latin1");
  let lastBegin = -1;
  for (const match of text.matchAll(PEM_BEGIN)) lastBegin = match.index;
  return lastBegin >= 0 && !PEM_END.test(text.slice(lastBegin));
}

/** A read that opens inside a private key: what comes before the key's END
 *  marker is key body, and goes; the rest is redacted as any text is. */
function redactInsideKey(raw: string): string {
  if (raw === "") return raw;
  const end = PEM_END.exec(raw);
  return `[private key redacted]\n${end ? redactSecretsInText(raw.slice(end.index)) : ""}`;
}

/** Where a read that starts somewhere arbitrary (the owner's "newest 64 KB",
 *  or the front of a log the cap trimmed) may start without opening inside a
 *  secret: just after the first line break in its first 4 KB, when there is
 *  one. */
function safeReadStart(buffer: Buffer, length: number): number {
  const limit = Math.min(length, 4096);
  for (let i = 0; i < limit; i += 1) {
    const byte = buffer[i]!;
    if (byte === 0x0a || byte === 0x0d) return i + 1;
  }
  return 0;
}

function pidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error instanceof Error && "code" in error && error.code === "EPERM";
  }
}

/** The signal a shell exit status above 128 stands for, if it is one. */
function signalForStatus(status: number): string | null {
  if (status <= 128) return null;
  const number = status - 128;
  for (const [name, value] of Object.entries(osConstants.signals)) if (value === number) return name;
  return null;
}

/** Cut a buffer back to the last whole UTF-8 character, so a chunk boundary
 *  never prints a replacement character.  Returns the usable length. */
function utf8Boundary(buffer: Buffer, length: number): number {
  let end = length;
  // walk back over at most three continuation bytes to the lead byte
  let back = 0;
  while (end - back - 1 >= 0 && back < 3 && (buffer[end - back - 1]! & 0xc0) === 0x80) back += 1;
  const leadIndex = end - back - 1;
  if (leadIndex < 0) return end;
  const lead = buffer[leadIndex]!;
  const width = lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 1;
  if (width > back + 1) end = leadIndex;
  return end;
}

/** The capture was redacted before storage. Byte paging only needs to
 *  preserve complete UTF-8 characters. */
function readWorkerCapture(capture: PlacementJobOutput, since: number | undefined, limit: number): OwnerOutput {
  const bytes = Buffer.from(capture.text);
  const end = bytes.length;
  let from = Math.max(0, Math.min(since ?? end - limit, end));
  while (from < end && (bytes[from]! & 0xc0) === 0x80) from += 1;
  const available = bytes.subarray(from);
  const to = from + utf8Boundary(available, Math.min(available.length, limit));
  const output: OwnerOutput = {
    text: bytes.subarray(from, to).toString("utf8"), from, to, end, dropped: 0,
  };
  if (capture.truncated) output.captureTruncated = true;
  return output;
}

export class JobRegistry {
  private readonly passive: boolean;
  private readonly records = new Map<string, JobRecord>();
  private readonly placementOutputCursors = new Map<string, number>();
  private readonly deps: JobRegistryDeps;
  private readonly now: () => number;
  private readonly probe: HostProbe;
  private readonly spawnJob: (spec: JobSpawnSpec) => JobSpawnResult;
  private readonly listProcesses: JobProcessLister;
  private readonly leaderStartedNear: (pid: number, at: number) => Promise<boolean>;
  private readonly platform: NodeJS.Platform;
  private readonly hostId: HostId;
  private readonly graceMs: number;
  private readonly tickMs: number;
  private readonly logMaxBytes: number;
  private readonly recordMax: number;
  private readonly finishedLogBudgetBytes: number;
  private readonly finishedMaxAgeMs: number;
  private readonly awakeNow: () => number;
  private readonly maxTickCreditMs: number;
  private readonly floodBytesPerSecond: number;
  private readonly frameTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly endWaiters = new Map<string, Set<() => void>>();
  /** Kills in flight, so a second Stop joins the first. */
  private readonly stopping = new Map<string, Promise<void>>();
  /** Accepted local waiters with validated private recovery payloads. */
  private readonly pending = new Map<string, { command: string; minutes: number }>();
  private readonly spool: PendingCommandSpool | null;
  private draining = false;
  /** Records read from `jobs.json` at construction that `adopt()` has not
   *  settled yet.  Loaded at construction, not in `adopt()`, so a job that
   *  starts before boot finishes (a routine or a resource trigger can) is
   *  saved beside them rather than over them — and adopt settles only these. */
  private readonly adoptable = new Set<string>();
  /** Each running job's logical log size at the last log check. */
  private readonly lastLogEnd = new Map<string, number>();
  /** Ids of jobs whose records were deleted with their conversation: the
   *  sweep still stops anything that carries one. */
  private readonly forgotten = new Set<string>();
  private lastTick: number;
  private lastLogCheck: number;
  /** When finished records were last checked for a deleted thread or bot. */
  private lastForgetCheck = Number.NEGATIVE_INFINITY;
  private tickTimer: ReturnType<typeof setInterval> | null = null;
  private logTimer: ReturnType<typeof setInterval> | null = null;
  private sweepTimer: ReturnType<typeof setInterval> | null = null;
  private exitHook: (() => void) | null = null;

  constructor(deps: JobRegistryDeps) {
    this.deps = deps;
    this.passive = deps.passive === true;
    this.now = deps.now ?? Date.now;
    this.awakeNow = deps.awakeNow ?? (() => performance.now());
    this.probe = deps.probe ?? createHostProbe();
    this.spawnJob = deps.spawn ?? spawnJobProcess;
    this.listProcesses = deps.listProcesses ?? createJobProcessLister();
    this.leaderStartedNear = deps.leaderStartedNear ?? startedNear;
    this.platform = deps.platform ?? process.platform;
    this.hostId = loadHostId(deps.dataDir, this.platform);
    this.graceMs = deps.graceMs ?? GROUP_KILL_GRACE_MS;
    this.tickMs = deps.tickMs ?? 5_000;
    this.maxTickCreditMs = deps.maxTickCreditMs ?? 60_000;
    this.logMaxBytes = deps.logMaxBytes ?? JOB_LOG_MAX_BYTES;
    this.floodBytesPerSecond = deps.floodBytesPerSecond ?? JOB_FLOOD_BYTES_PER_SECOND;
    this.recordMax = deps.recordMax ?? JOB_RECORD_MAX;
    this.finishedLogBudgetBytes = deps.finishedLogBudgetBytes ?? JOB_FINISHED_LOG_BUDGET_BYTES;
    this.finishedMaxAgeMs = deps.finishedMaxAgeMs ?? JOB_FINISHED_MAX_AGE_MS;
    this.lastTick = this.awakeNow();
    this.lastLogCheck = this.awakeNow();
    if (this.passive) {
      this.spool = null;
      this.load();
      return;
    }
    mkdirSync(deps.dir, { recursive: true, mode: 0o700 });
    try { this.spool = new PendingCommandSpool(deps.dir, this.recordMax); }
    catch { this.spool = null; this.deps.log?.("[jobs] private pending command storage is unavailable"); }
    this.load();
    try {
      this.spool?.reconcile(new Set([...this.records.values()].filter((record) => this.ownsPending(record)).map((record) => record.id)));
    } catch { this.deps.log?.("[jobs] private pending command cleanup failed"); }
  }

  /** Read `jobs.json` into memory.  Settling what an earlier run left
   *  running is `adopt()`'s, at the end of boot. */
  private load(): void {
    let raw: string;
    try {
      raw = readFileSync(join(this.deps.dir, "jobs.json"), "utf8");
    } catch {
      return; // no history yet
    }
    let parsed: ReturnType<typeof RecordFile.safeParse>;
    try {
      parsed = RecordFile.safeParse(JSON.parse(raw));
    } catch {
      parsed = RecordFile.safeParse(null);
    }
    if (!parsed.success) {
      this.deps.log?.("[jobs] jobs.json did not parse; starting with no job history");
      return;
    }
    for (const record of parsed.data) {
      this.records.set(record.id, {
        ...record,
        logPath: join(this.deps.dir, `${record.id}.log`),
        exitPath: join(this.deps.dir, `${record.id}.exit`),
      });
      this.adoptable.add(record.id);
    }
  }

  // ── reads ─────────────────────────────────────────────────────────────

  get(id: string): JobSnapshot | null {
    const record = this.records.get(id);
    return record ? this.snapshot(record) : this.deps.placementBridge?.getJob(id) ?? null;
  }

  /** Placement snapshots are read once and reused for the rest of the
   *  current tick, and until the bridge publishes a change through
   *  placementJobsChanged: list() runs once per thread per frame, so
   *  re-reading the controller's whole job set (and every active job's
   *  payload spool) on each call multiplies one update by the number of
   *  threads.  The reuse never crosses a tick, so a later read always
   *  reloads: the store is shared with other processes, whose commits no
   *  in-process signal can see. */
  private placedJobsCache: JobSnapshot[] | null = null;
  private placedJobsCacheGeneration = 0;

  private placedJobs(): JobSnapshot[] {
    if (this.placedJobsCache === null) {
      const generation = ++this.placedJobsCacheGeneration;
      this.placedJobsCache = this.deps.placementBridge?.listJobs() ?? [];
      queueMicrotask(() => {
        if (this.placedJobsCacheGeneration === generation) this.placedJobsCache = null;
      });
    }
    return this.placedJobsCache;
  }

  /** Every job, or one bot's or one thread's, in display order. */
  list(filter: { botId?: string; threadId?: string } = {}): JobSnapshot[] {
    const matches = (job: Pick<JobSnapshot, "botId" | "threadId">): boolean =>
      (filter.botId === undefined || job.botId === filter.botId) &&
      (filter.threadId === undefined || job.threadId === filter.threadId);
    const local = [...this.records.values()].filter(matches).map((record) => this.snapshot(record));
    const placed = this.placedJobs().filter((job) => !this.records.has(job.id) && matches(job));
    return sortJobsForDisplay([...local, ...placed]);
  }

  /** What one thread's frame carries: every running job, and its newest
   *  finished ones. */
  frameJobs(threadId: string): JobSnapshot[] {
    const all = this.list({ threadId });
    const active = all.filter(isJobActive);
    const finished = all.filter((job) => !isJobActive(job)).slice(0, FRAME_FINISHED_LIMIT);
    return [...active, ...finished];
  }

  /** Threads that hold any job, for a client that just connected. */
  threads(): string[] {
    const threads = new Set([...this.records.values()].map((record) => record.threadId));
    for (const job of this.placedJobs()) {
      if (!this.records.has(job.id)) threads.add(job.threadId);
    }
    return [...threads];
  }

  running(filter: { botId?: string; threadId?: string } = {}): JobSnapshot[] {
    return this.list(filter).filter(isJobActive);
  }

  /** Publish controller state through the same thread frames as local jobs. */
  placementJobsChanged(threadIds: readonly string[]): void {
    // The bridge's state moved: the next read reloads the snapshot once.
    this.placedJobsCacheGeneration += 1;
    this.placedJobsCache = null;
    const changedThreads = new Set(threadIds);
    for (const threadId of changedThreads) this.changed(threadId);
    for (const id of this.endWaiters.keys()) {
      if (this.records.has(id)) continue;
      const placed = this.deps.placementBridge?.getJob(id);
      if (placed && changedThreads.has(placed.threadId) && !isJobActive(placed)) this.resolveEndWaiters(id);
    }
  }

  // ── start ─────────────────────────────────────────────────────────────

  /** Why a job may not start for this bot on this thread right now, or null
   *  when it may: the platform, the switch, the caps, and admission — every
   *  refusal that does not depend on the command.  The tool host asks this
   *  BEFORE it shows an approval card, so nobody is asked to approve a job
   *  that could never start; `start()` asks it again, because the answer can
   *  change while a card waits. */
  refusal(request: Pick<JobStartRequest, "botId" | "threadId">): string | null {
    if (this.passive) return "Background jobs are held by this read-only placement rollback build.";
    if (this.platform === "win32") {
      return "Background jobs are not available on Windows yet: BotFleet cannot reliably stop every process a job starts there.  Run short commands with bash instead.";
    }
    const settings = this.deps.settings();
    if (!settings.enabled) return "Background jobs are turned off in BotFleet's settings.";
    // Locally accepted waiters retain their caps across restart; legacy and
    // foreign controller-owned waiters hold no local slot.
    const active = [...this.records.values()].filter(
      (record) => isJobActive(record) && (record.status !== "queued" || this.ownsPending(record)),
    );
    // In a server mode this registry holds no copy of a job the controller
    // owns, so the bot's and the conversation's caps are counted there
    // instead:  the controller's queue is the only place a job record lives.
    const placed = this.mode() === "localOnly" ? [] : (this.deps.placementActiveJobs?.() ?? []);
    // A bridged job goes into the controller's queue, and that queue is
    // bounded by the authority's own unresolved-record limit.  The registry's
    // queue bound below never sees a bridged job, because the job never
    // reaches `this.records`.
    if (placed.length >= JOB_RECORD_MAX) {
      return "The controller's placement queue is full; wait for a job to finish or stop a waiting job.";
    }
    const threadJobs = active.filter((record) => record.threadId === request.threadId).length
      + placed.filter((job) => job.threadId === request.threadId).length;
    if (threadJobs >= JOB_CAP_PER_THREAD) {
      return `This conversation already has ${JOB_CAP_PER_THREAD} jobs running, the most it may.  Wait for one to finish, or stop one with job_kill.`;
    }
    const botJobs = active.filter((record) => record.botId === request.botId).length
      + placed.filter((job) => job.botId === request.botId).length;
    if (botJobs >= JOB_CAP_PER_BOT) {
      return `You already have ${JOB_CAP_PER_BOT} jobs running, the most a bot may.  Wait for one to finish, or stop one with job_kill.`;
    }
    // The per-host cap refuses only in This Mac Only; in a server mode it is
    // an eligibility input and the job queues (see `queueReasonFor`).
    if (this.mode() === "localOnly" && this.runningLike().length >= JOB_CAP_PER_HOST) {
      return `This computer already runs ${JOB_CAP_PER_HOST} background jobs, the most BotFleet allows.  Try again when one finishes.`;
    }
    if (this.deps.spendBlocked()) {
      return "The spend ceiling for unattended work has been reached, so no new background job can start.  Run the command with bash if it is short, or tell the user.";
    }
    // Memory/storage pressure is not a refusal any more: it queues in every
    // mode, so it must not block the approval ask either.
    return null;
  }

  private mode(): PlacementMode {
    return this.deps.placementMode?.() ?? "localOnly";
  }

  /** The worker runtime hook for this registry, if configured (slice T5). */
  workerRuntime(): PlacementWorkerRuntime | undefined {
    return this.deps.placementWorkerRuntime;
  }

  /** Jobs holding a running slot: everything active except the queued. */
  private runningLike(): JobRecord[] {
    return [...this.records.values()].filter(
      (record) => record.status === "running" || record.status === "stopping" || record.status === "dispatching" || record.status === "worker-unreachable",
    );
  }

  /** Why a job that passed the hard refusals waits instead of starting, or
   *  null when it starts now: the per-host cap in a server mode, or memory
   *  and storage pressure in every mode. */
  private queueReasonFor(settings: JobsSettings): string | null {
    if ([...this.adoptable].some((id) => {
      const record = this.records.get(id);
      return record !== undefined && this.ownsPending(record);
    })) return "Previously accepted background jobs are being recovered";
    if (this.mode() !== "localOnly" && this.runningLike().length >= JOB_CAP_PER_HOST) {
      return `This computer already runs ${JOB_CAP_PER_HOST} background jobs, the most BotFleet allows`;
    }
    return pressureRefusal(this.probe, settings.admission, this.deps.dataDir);
  }

  /** The queue window in force: an explicit knob when the owner set one,
   *  else the fail-safe default, so a queued job always expires. */
  private queueWindowMs(): number {
    return this.deps.queueWindowMs ?? this.deps.settings().queueWaitMinutes * 60_000;
  }

  private ownsPending(record: JobRecord): boolean {
    return record.status === "queued" && record.pendingCommand === true && record.host === this.hostId && record.controllerHostId === this.hostId;
  }

  private discardPending(record: JobRecord): boolean {
    try {
      if (!this.spool) return false;
      this.spool.remove(record.id);
      this.pending.delete(record.id);
      return true;
    }
    catch { this.deps.log?.("[jobs] private pending command cleanup failed"); return false; }
  }

  /** Fire-and-forget a stop from a periodic pass: a rejection must never
   *  escape as an unhandled rejection, and the log carries only the error,
   *  never the job's inputs. */
  private stopInBackground(promise: Promise<unknown>, what: string): void {
    promise.catch((error) => {
      this.deps.log?.(`[jobs] ${what} failed: ${error instanceof Error ? error.message : String(error)}`);
    });
  }

  start(request: JobStartRequest): JobStartResult {
    // Give recovered waiters the first eligible slots before accepting new work.
    this.drainQueue();
    const settings = this.deps.settings();
    const refused = this.refusal(request);
    if (refused) return { ok: false, error: refused };
    const command = request.command.trim();
    if (!command) return { ok: false, error: "command must be a non-empty string" };
    if (command.length > PENDING_COMMAND_MAX_CHARS) return { ok: false, error: "command is too long (16,000 characters at most)." };
    if (!existsSync(request.cwd)) return { ok: false, error: `The working folder ${request.cwd} does not exist.` };

    let minutes = settings.defaultMinutes;
    let note: string | undefined;
    if (request.timeoutMinutes !== undefined && Number.isFinite(request.timeoutMinutes) && request.timeoutMinutes > 0) {
      minutes = Math.ceil(request.timeoutMinutes);
      if (minutes > settings.maxMinutes) {
        note = `The run limit was lowered to ${settings.maxMinutes} minutes, the most allowed.`;
        minutes = settings.maxMinutes;
      }
    }

    const now = this.now();
    const id = newJobId(now);
    // In a server mode the controller owns the record:  the job is admitted
    // into the controller's own queue and this registry keeps no copy of it,
    // because a second queue outside the authoritative one is exactly what
    // the plan rejected.  This Mac Only never reaches the bridge's queue.
    const admission = this.deps.placementBridge?.admit({
      jobId: id,
      botId: request.botId,
      threadId: request.threadId,
      command,
      cwd: request.cwd,
      timeoutMs: minutes * 60_000,
    });
    if (admission?.kind === "refused") return { ok: false, error: admission.reason };
    if (admission?.kind === "queued") {
      const queuedNote = `Waiting for a worker (${admission.queuedReason}).`;
      const owned = this.deps.placementBridge?.getJob(admission.jobId);
      const visible = owned?.botId === request.botId && owned.threadId === request.threadId ? owned : undefined;
      if (visible) this.changed(request.threadId);
      return {
        ok: true,
        job: visible ?? this.snapshot(this.queuedView(admission, request, command, minutes, now)),
        note: note ? `${note}\u00A0 ${queuedNote}` : queuedNote,
      };
    }

    const queuedReason = this.queueReasonFor(settings) ?? undefined;
    if (queuedReason && [...this.records.values()].filter((record) => this.ownsPending(record)).length >= this.recordMax) {
      return { ok: false, error: "The background job queue is full; wait for a job to finish or stop a waiting job." };
    }
    const record: JobRecord = {
      id,
      botId: request.botId,
      threadId: request.threadId,
      turnId: request.turnId,
      origin: "botfleet",
      kind: "shell",
      label: commandLabel(command),
      cwd: request.cwd,
      status: queuedReason ? "queued" : "running",
      queuedReason,
      pendingCommand: queuedReason ? true : undefined,
      controllerHostId: this.hostId,
      host: this.hostId,
      placedReason: this.platform === "darwin" ? "Running on this Mac" : "Running on this server",
      exitCode: null,
      signal: null,
      startedAt: now,
      endedAt: null,
      timeoutMs: minutes * 60_000,
      onComplete: request.onComplete,
      notice: "none",
      pid: null,
      spawnedAt: now,
      leaderExited: false,
      logPath: join(this.deps.dir, `${id}.log`),
      exitPath: join(this.deps.dir, `${id}.exit`),
      modelCursor: 0,
      ownerCursor: 0,
      droppedBytes: 0,
      awakeMs: 0,
      announced: false,
    };
    // Recorded BEFORE the spawn: the sweep only ever stops a process whose
    // id names a record here, so the record has to exist the moment a
    // process carrying that id can.
    this.records.set(id, record);
    this.prune();
    if (queuedReason) {
      try {
        if (!this.spool) throw new Error();
        this.spool.put(record, command);
        if (!this.save(true)) throw new Error();
      } catch {
        this.records.delete(id);
        this.discardPending(record);
        this.save();
        return { ok: false, error: "Private pending command storage is unavailable; the job was not queued." };
      }
      this.pending.set(id, { command, minutes });
      this.changed(record.threadId);
      const queuedNote = `Queued: ${queuedReason}.  It will start when a slot frees; use bash instead if the command is short.`;
      return { ok: true, job: this.snapshot(record), note: note ? `${note}  ${queuedNote}` : queuedNote };
    }
    this.save();
    let spawnError: string | null;
    try { spawnError = this.launch(record, command, minutes, settings); }
    catch {
      // The executor may already have started a child: retain its record for
      // the stray sweep, never retry its command, and never expose its error.
      record.reason = "The background job launch could not be confirmed";
      this.finish(record, "lost");
      return { ok: false, error: record.reason };
    }
    if (spawnError) {
      this.records.delete(id);
      this.removeFiles(record);
      this.save();
      return { ok: false, error: spawnError };
    }
    this.save();
    this.changed(record.threadId);
    return note ? { ok: true, job: this.snapshot(record), note } : { ok: true, job: this.snapshot(record) };
  }

  /** Spawn a record's process and mark it running.  Returns the spawn
   *  error, or null once the leader exists. */
  private launch(record: JobRecord, command: string, minutes: number, settings: JobsSettings): string | null {
    if (this.passive) return "Background jobs are held by this read-only placement rollback build.";
    const spawned = this.spawnJob({
      jobId: record.id,
      command,
      cwd: record.cwd,
      env: { ...modelShellEnv(), ...this.deps.launchEnv?.(record.botId, record.threadId), BOTFLEET_JOB_ID: record.id },
      logPath: record.logPath,
      exitPath: record.exitPath,
      cpuSeconds: minutes * 60 * settings.cpuCores,
    });
    if (!spawned.ok) return spawned.error;
    record.status = "running";
    record.queuedReason = undefined;
    record.pid = spawned.pid;
    record.spawnedAt = this.now();
    spawned.child.on("exit", (code, signal) => this.onLeaderExit(record.id, spawned, code, signal));
    // A spawn that fails after the pid was assigned reports here; the exit
    // event still follows and settles the job.
    spawned.child.on("error", () => undefined);
    return null;
  }

  /** Start queued jobs while a host slot is free: oldest first, and first
   *  in first out within a bot, so a later job of one bot never overtakes an
   *  earlier one that is still waiting, while another bot's job may pass a
   *  bot whose own caps are full.  Runs on the tick and whenever a job ends. */
  drainQueue(): void {
    if (this.passive) return;
    if (this.draining) return;
    this.draining = true;
    try {
      if (this.deps.spendBlocked()) return;
      const settings = this.deps.settings();
      if (!settings.enabled) return;
      const pressure = pressureRefusal(this.probe, settings.admission, this.deps.dataDir);
      // One scan and sort per drain: launching changes running counts but
      // never `startedAt` order, so rebuilding and re-sorting after every
      // launch was pure cost on a deep queue.
      const queued = [...this.records.values()]
        .filter((record) => record.status === "queued" && !this.adoptable.has(record.id))
        .sort((a, b) => a.startedAt - b.startedAt || (a.id < b.id ? -1 : 1));
      if (queued.length === 0) return;
      if (pressure) {
        for (const record of queued) {
          if (record.queuedReason !== pressure) {
            record.queuedReason = pressure;
            this.changed(record.threadId);
          }
        }
        this.save();
        return;
      }
      const blockedBots = new Set<string>();
      for (const record of queued) {
        if (this.ownsPending(record)) {
          const stopped = this.deps.stopReason?.(this.snapshot(record));
          if (stopped) {
            this.stopInBackground(this.kill(record.id, "system", stopped.reason).then(() => {
              if (stopped.forget) this.forget([record.id]);
            }), "queued stop");
            continue;
          }
        }
        if (this.now() - record.startedAt >= this.queueWindowMs() && this.ownsPending(record)) {
          this.discardPending(record);
          record.reason = "The background job queue wait window expired";
          this.finish(record, "lost");
          continue;
        }
        if (this.runningLike().length >= JOB_CAP_PER_HOST) return;
        if (blockedBots.has(record.botId)) continue;
        // Legacy/foreign controller-owned waiters have no local payload.
        const pending = this.pending.get(record.id);
        if (!pending) continue;
        const running = this.runningLike();
        if (
          running.filter((other) => other.threadId === record.threadId).length >= JOB_CAP_PER_THREAD ||
          running.filter((other) => other.botId === record.botId).length >= JOB_CAP_PER_BOT
        ) {
          blockedBots.add(record.botId);
          continue;
        }
        let command: string | null = null;
        try { command = this.spool?.claim(record) ?? null; } catch { /* never spawn without a durable claim */ }
        this.pending.delete(record.id);
        if (command === null) {
          this.discardPending(record);
          record.reason = "The private pending command could not be claimed safely";
          this.finish(record, "lost");
          continue;
        }
        let error: string | null;
        try { error = this.launch(record, command, pending.minutes, settings); }
        catch {
          // A thrown executor may have created a child before failing.
          // The claim stays consumed and the record remains sweepable.
          record.reason = "The queued background job launch could not be confirmed";
          this.finish(record, "lost");
          continue;
        }
        if (error) {
          record.reason = "The queued background job could not be started";
          this.finish(record, "failed");
        } else {
          this.save();
          this.changed(record.threadId);
        }
      }
    } finally {
      this.draining = false;
    }
  }

  // ── output ────────────────────────────────────────────────────────────

  /** The model's next slice of new output: at most `maxBytes`, redacted,
   *  advancing the model's own cursor. */
  readForModel(id: string, maxBytes: number): JobOutputChunk | null {
    const record = this.records.get(id);
    if (!record) {
      const capture = this.readPlacedOutput(id);
      if (!capture) {
        // A missing capture is transient (not yet delivered, or a swallowed
        // store error): keep the model cursor so output is not resent from
        // byte zero when the capture becomes available again.
        return null;
      }
      const cursor = this.placementOutputCursors.get(id);
      const chunk = readWorkerCapture(capture, cursor ?? 0, maxBytes);
      this.placementOutputCursors.delete(id);
      this.placementOutputCursors.set(id, chunk.to);
      if (this.placementOutputCursors.size > JOB_RECORD_MAX) {
        const oldest = this.placementOutputCursors.keys().next().value;
        if (oldest !== undefined) this.placementOutputCursors.delete(oldest);
      }
      const output: JobOutputChunk = {
        text: chunk.text, remaining: chunk.end - chunk.to, dropped: 0, held: 0,
      };
      if (cursor === undefined && chunk.captureTruncated) output.captureTruncated = true;
      return output;
    }
    const chunk = this.readLog(record, record.modelCursor, maxBytes);
    record.modelCursor = chunk.to;
    return {
      text: chunk.text,
      remaining: chunk.full ? chunk.end - chunk.to : 0,
      dropped: chunk.dropped,
      held: chunk.full ? 0 : chunk.end - chunk.to,
    };
  }

  /** What the owner's View Output shows: from `since`, or the newest `limit`
   *  bytes when no offset is given.  Read-only apart from the owner cursor. */
  readForOwner(id: string, options: { since?: number; limit: number }): OwnerOutput | null {
    const record = this.records.get(id);
    if (!record) {
      const capture = this.readPlacedOutput(id);
      return capture ? readWorkerCapture(capture, options.since, options.limit) : null;
    }
    const end = this.logicalEnd(record);
    const from = options.since === undefined ? Math.max(record.droppedBytes, end - options.limit) : options.since;
    // "The newest N bytes" starts wherever N lands, which can be inside a
    // line, and so inside a secret: start at the next line instead.
    const chunk = this.readLog(record, from, options.limit, options.since === undefined && from > record.droppedBytes);
    record.ownerCursor = Math.max(record.ownerCursor, chunk.to);
    return { text: chunk.text, from: chunk.from, to: chunk.to, end: chunk.end, dropped: record.droppedBytes };
  }

  private readPlacedOutput(id: string): PlacementJobOutput | null {
    const bridge = this.deps.placementBridge;
    if (!bridge) return null;
    if (this.deps.stopReason) {
      const job = bridge.getJob(id);
      if (!job || this.deps.stopReason(job)?.forget) return null;
    }
    return bridge.getJobOutput(id);
  }

  /** Resolves when the job is no longer running, `ms` passes, or `signal`
   *  aborts — whichever is first. */
  waitForEnd(id: string, ms: number, signal?: AbortSignal): Promise<void> {
    const job = this.records.get(id) ?? this.deps.placementBridge?.getJob(id);
    if (!job || !isJobActive(job) || ms <= 0 || signal?.aborted) return Promise.resolve();
    return new Promise((resolve) => {
      const waiters = this.endWaiters.get(id) ?? new Set<() => void>();
      const done = () => {
        clearTimeout(timer);
        waiters.delete(done);
        if (waiters.size === 0) this.endWaiters.delete(id);
        signal?.removeEventListener("abort", done);
        resolve();
      };
      const timer = setTimeout(done, ms);
      waiters.add(done);
      this.endWaiters.set(id, waiters);
      signal?.addEventListener("abort", done, { once: true });
    });
  }

  private resolveEndWaiters(id: string): void {
    for (const waiter of this.endWaiters.get(id) ?? []) waiter();
  }

  private logicalEnd(record: JobRecord): number {
    try {
      return record.droppedBytes + statSync(record.logPath).size;
    } catch {
      return record.droppedBytes;
    }
  }

  /** Read `[logicalFrom, +maxBytes)` of a job's log, redacted.  The read
   *  ends where no secret can be split (safeReadEnd); `alignStart` also
   *  moves an arbitrary start to the next line.  `full`: more than this one
   *  read's worth was waiting. */
  private readLog(record: JobRecord, logicalFrom: number, maxBytes: number, alignStart = false) {
    const dropped = Math.max(0, record.droppedBytes - logicalFrom);
    // The cap cut the front of the log since this reader's cursor: whatever
    // is first on disk now may be the back half of a line, so align it.
    const trimmed = logicalFrom < record.droppedBytes;
    const from = Math.max(logicalFrom, record.droppedBytes);
    const end = this.logicalEnd(record);
    const want = Math.max(0, Math.min(maxBytes, end - from));
    if (want === 0) return { text: "", from, to: from, end, dropped, full: false };
    const full = end - from > maxBytes;
    let fd: number | null = null;
    try {
      fd = openSync(record.logPath, "r");
      const buffer = Buffer.alloc(want);
      const read = readSync(fd, buffer, 0, want, from - record.droppedBytes);
      const start = alignStart || trimmed ? safeReadStart(buffer, read) : 0;
      const body = buffer.subarray(start, read);
      // Everything the job will ever print is here: nothing to hold back.
      const final = !isJobActive(record) && from + read >= end;
      // then never split a character, a line, or a token
      const cut = safeReadEnd(body, body.length, final, full);
      const usable = final ? cut : utf8Boundary(body, cut);
      const raw = body.subarray(0, usable).toString("utf8");
      // A private key printed in more than one write, or longer than a
      // window, leaves the next read opening inside it.  Redaction anchors
      // on the BEGIN marker, so that read has to be told.
      const text = startsInsideKey(fd, record.droppedBytes, from + start) ? redactInsideKey(raw) : redactSecretsInText(raw);
      return { text, from, to: from + start + usable, end, dropped, full };
    } catch {
      return { text: "", from, to: from, end, dropped, full: false };
    } finally {
      if (fd !== null) closeSync(fd);
    }
  }

  // ── stop ──────────────────────────────────────────────────────────────

  /** A local stop is accepted when kill has registered its in-flight process
   *  shutdown.  Queued and controller stops must return their actual decision,
   *  including refusal even if the job is still visible and active. */
  async requestOwnerStop(id: string): Promise<{ ok: boolean; job: JobSnapshot | null; error?: string }> {
    const decision = this.kill(id, "owner");
    if (!this.stopping.has(id)) return decision;
    this.stopInBackground(decision, "owner stop");
    return { ok: true, job: this.get(id) };
  }

  /** Stop a local job or request a stop from its controller.
   *  Local stops resolve once settled, while leased stops await a worker report.
   *  For local jobs `model` suppresses the notice; `owner`
   *  and `system` tell the bot without waking it; `timeout` wakes it. */
  async kill(id: string, by: JobKilledBy, reason?: string): Promise<{ ok: boolean; job: JobSnapshot | null; error?: string }> {
    if (this.passive) return { ok: false, job: this.get(id), error: "This read-only rollback build cannot change or stop placement-owned jobs." };
    const record = this.records.get(id);
    if (!record) {
      const stop = this.deps.placementBridge?.stopJob(id, reason ?? (by === "owner" ? "Stopped by the owner" : "Stop requested"));
      if (stop?.ok && stop.job) this.changed(stop.job.threadId);
      return stop ?? { ok: false, job: null, error: "no such job" };
    }
    const inFlight = this.stopping.get(id);
    if (inFlight) {
      await inFlight;
      return { ok: true, job: this.snapshot(record) };
    }
    if (!isJobActive(record)) return { ok: false, job: this.snapshot(record), error: "the job already ended" };
    if (record.status === "queued") {
      if (!this.ownsPending(record)) {
        return { ok: false, job: this.snapshot(record), error: "the job is queued for its controller and this process holds no local command for it; the job was left unchanged" };
      }
      if (!this.discardPending(record)) return { ok: false, job: this.snapshot(record), error: "The private pending command could not be removed safely; try Stop again." };
      record.killedBy = by;
      if (reason) record.reason = reason;
      record.onComplete = by === "model" ? "none" : "notice";
      this.finish(record, "killed");
      return { ok: true, job: this.snapshot(record) };
    }
    if (!this.ownsLocalProcess(record)) {
      return { ok: false, job: this.snapshot(record), error: "Placement control is not available in this build; the job was left unchanged" };
    }
    record.status = "stopping";
    record.killedBy = by;
    if (reason) record.reason = reason;
    // The bot's own kill needs no notice; a limit it ran into (time, output)
    // is news it must act on, so it may wake; anyone else's Stop is told on
    // the bot's next turn without waking it.
    record.onComplete = by === "model" ? "none" : by === "timeout" || by === "limit" ? record.onComplete : "notice";
    this.save();
    this.changed(record.threadId);
    const stop = (async () => {
      if (record.pid !== null) {
        await killGroup(record.pid, this.graceMs, () => this.stillOurs(record));
      }
      if (record.status === "stopping") this.finish(record, "killed");
    })();
    this.stopping.set(id, stop);
    try {
      await stop;
    } finally {
      this.stopping.delete(id);
    }
    return { ok: true, job: this.snapshot(record) };
  }

  /** Stop every running job matching `match` (a deleted thread or bot, a
   *  revoked grant).  The bot is told on its next turn, never woken.
   *  `forget`: the jobs' conversation or bot is gone, so once each has
   *  stopped its record and its log are deleted — finished ones included —
   *  the way deleting a conversation deletes its transcript.  Resolves with
   *  how many were running. */
  async killWhere(match: (job: JobSnapshot) => boolean, reason: string, options: { forget?: boolean } = {}): Promise<number> {
    if (this.passive) return 0;
    const targets = [...this.records.values()].filter((record) => match(this.snapshot(record)));
    const running = targets.filter(isJobActive);
    await Promise.all(running.map((record) => this.kill(record.id, "system", reason)));
    if (options.forget) this.forget(targets.map((record) => record.id));
    return running.length;
  }

  /** Delete finished jobs' records and files.  A job still running keeps
   *  its record: the sweep needs it to know the job's processes are ours. */
  private forget(ids: readonly string[]): void {
    const threads = new Set<string>();
    for (const id of ids) {
      const record = this.records.get(id);
      if (!record || isJobActive(record)) continue;
      this.drop(record);
      threads.add(record.threadId);
    }
    if (threads.size === 0) return;
    this.save();
    for (const threadId of threads) this.changed(threadId);
  }

  /** Legacy process management never acts for another host or a placement state. */
  private ownsLocalProcess(record: JobRecord): boolean {
    return (record.status === "running" || record.status === "stopping") &&
      (record.host === undefined || record.host === this.hostId);
  }

  /** Whether the group a record names is still the one this job started.
   *  Once the leader has exited, a live process holding its pid means the
   *  group ended and the number now belongs to someone else. */
  private stillOurs(record: JobRecord): boolean {
    if (record.pid === null || !groupAlive(record.pid)) return false;
    return !(record.leaderExited && pidAlive(record.pid));
  }

  // ── settle ────────────────────────────────────────────────────────────

  private onLeaderExit(id: string, spawned: Extract<JobSpawnResult, { ok: true }>, code: number | null, signal: NodeJS.Signals | null): void {
    const record = this.records.get(id);
    if (!record || !isJobActive(record) || record.pid !== spawned.pid) return;
    record.leaderExited = true;
    const written = readExitFile(record.exitPath);
    const status = written ?? code;
    if (status !== null) {
      record.exitCode = status;
      record.signal = signalForStatus(status);
    } else {
      record.signal = signal;
    }
    // A kill in flight settles when the whole group is gone, not when the
    // wrapper shell dies to its SIGTERM.
    if (record.status === "stopping") {
      this.save();
      return;
    }
    const memoryLimit = code !== null && code !== 0 && code === written && signal === null
      && spawned.memoryObservation instanceof DedicatedJobMemoryObservation
      && spawned.memoryObservation.confirms(id, spawned.child, spawned.pid);
    if (memoryLimit) {
      record.killedBy = "limit";
      record.reason = JOB_MEMORY_LIMIT_REASON;
      record.signal = "SIGKILL";
    } else if (record.signal === "SIGXCPU") record.reason = "CPU limit reached";
    this.finish(record, memoryLimit ? "killed" : status === 0 ? "completed" : "failed");
    // Something the command started (`cmd &`) may outlive it.  The job is
    // over, so it goes too — nothing would ever report on it.
    if (record.pid !== null && this.stillOurs(record)) {
      record.reason = record.reason ?? "processes it left running were stopped";
      void killGroup(record.pid, this.graceMs, () => this.stillOurs(record));
    }
  }

  private finish(record: JobRecord, status: "completed" | "failed" | "killed" | "lost", boot = false): void {
    record.status = status;
    record.endedAt = this.now();
    record.notice = record.onComplete === "none" ? "none" : "pending";
    this.prune();
    this.changed(record.threadId);
    this.resolveEndWaiters(record.id);
    this.announce(record, boot);
    // A slot just freed: the oldest waiting job takes it.
    if (!boot) this.drainQueue();
  }

  /** Hand a finished job to the hook: its notice, and whether its row and a
   *  wake are still owed.  Marks the row shown and saves. */
  private announce(record: JobRecord, boot: boolean): void {
    const snapshot = this.snapshot(record);
    const row = !record.announced;
    record.announced = true;
    this.save();
    try {
      this.deps.onFinished?.(snapshot, record.notice === "pending" ? noticeLine(snapshot) : null, { row, boot });
    } catch (error) {
      this.deps.log?.(`[jobs] finish hook failed: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  /** The bot was told; it is never told again. */
  markNoticesDelivered(ids: readonly string[]): void {
    if (this.passive) return;
    let dirty = false;
    for (const id of ids) {
      const record = this.records.get(id);
      if (record && record.notice === "pending") {
        record.notice = "delivered";
        dirty = true;
      }
    }
    if (dirty) this.save();
  }

  // ── periodic work ─────────────────────────────────────────────────────

  /** Credit awake time, stop jobs past their limit or without a grant, and
   *  hold logs to their cap.  The credit is the awake clock's advance (it
   *  does not run while the Mac sleeps), capped at `maxTickCreditMs` in case
   *  it ever does: a late tick on a loaded Mac still credits every awake
   *  second, and a sleep never expires a job. */
  tick(): void {
    if (this.passive) return;
    const awake = this.awakeNow();
    const credit = Math.max(0, Math.min(awake - this.lastTick, this.maxTickCreditMs));
    this.lastTick = awake;
    // Finished records (up to 500) are checked once a minute, not every tick.
    const checkFinished = awake - this.lastForgetCheck >= FORGET_CHECK_MS;
    if (checkFinished) {
      this.lastForgetCheck = awake;
      if (this.prune() > 0) this.save();
    }
    for (const record of Array.from(this.records.values())) {
      if (this.adoptable.has(record.id)) continue; // adopt() settles these
      if (record.status === "queued") {
        const windowMs = this.queueWindowMs();
        if (this.now() - record.startedAt >= windowMs) {
          if (this.ownsPending(record)) this.discardPending(record);
          record.reason = `no host could take it within ${Math.max(1, Math.round(windowMs / 60_000))} minutes`;
          this.finish(record, "lost");
          continue;
        }
        const queuedStop = this.deps.stopReason?.(this.snapshot(record)) ?? null;
        if (queuedStop) {
          const id = record.id;
          this.stopInBackground(this.kill(id, "system", queuedStop.reason).then(() => {
            if (queuedStop.forget) this.forget([id]);
          }), "queued stop");
        }
        continue;
      }
      if (record.status !== "running" || !this.ownsLocalProcess(record)) {
        // A finished job whose conversation or bot is gone, deleted by a
        // route that did not stop its jobs itself: drop its output too.
        if (checkFinished && !isJobActive(record) && this.deps.stopReason?.(this.snapshot(record))?.forget) this.forget([record.id]);
        continue;
      }
      record.awakeMs += credit;
      this.capLog(record);
      const stop = this.deps.stopReason?.(this.snapshot(record)) ?? null;
      if (stop) {
        const id = record.id;
        this.stopInBackground(this.kill(id, "system", stop.reason).then(() => {
          if (stop.forget) this.forget([id]);
        }), "stop");
        continue;
      }
      if (record.awakeMs >= record.timeoutMs) {
        this.stopInBackground(this.kill(record.id, "timeout", `it ran past its ${Math.round(record.timeoutMs / 60_000)}-minute limit`), "timeout stop");
      }
    }
    this.drainQueue();
  }

  /** Twice a second while jobs run: hold every running job's log to its cap,
   *  and stop one printing faster than any log is read.  Between two 5 s
   *  ticks a runaway (`yes`, an error loop) can write gigabytes. */
  checkLogs(): void {
    if (this.passive) return;
    const awake = this.awakeNow();
    const seconds = Math.max(0.001, (awake - this.lastLogCheck) / 1000);
    this.lastLogCheck = awake;
    for (const record of this.records.values()) {
      if (record.status !== "running" || !this.ownsLocalProcess(record) || this.adoptable.has(record.id)) {
        this.lastLogEnd.delete(record.id);
        continue;
      }
      const end = this.logicalEnd(record);
      const before = this.lastLogEnd.get(record.id);
      this.lastLogEnd.set(record.id, end);
      const grew = before === undefined ? 0 : end - before;
      if (grew > this.logMaxBytes && grew / seconds > this.floodBytesPerSecond) {
        const mib = Math.round(this.floodBytesPerSecond / (1024 * 1024));
        this.stopInBackground(this.kill(record.id, "limit", `it printed more than ${mib} MiB of output a second`), "flood stop");
      }
      this.capLog(record);
    }
  }

  /** Keep the newest half of a log that passed the cap.  The job writes with
   *  O_APPEND, so its next write lands after what is kept.
   *
   *  The job keeps writing while this runs, so the steps are back to back
   *  and the size is read twice: what the job appended between the read of
   *  the tail and the truncate cannot be kept, and is counted as dropped, so
   *  the next reader is told there is a gap.  (What it appends in the instant
   *  between the truncate and the rewrite is overwritten, and cannot be
   *  measured; that window is two adjacent system calls.) */
  private capLog(record: JobRecord): void {
    let size: number;
    try {
      size = statSync(record.logPath).size;
    } catch {
      return;
    }
    if (size <= this.logMaxBytes) return;
    const keep = Math.floor(this.logMaxBytes / 2);
    let fd: number | null = null;
    try {
      fd = openSync(record.logPath, "r+");
      const tail = Buffer.alloc(keep);
      const at = fstatSync(fd).size;
      const read = readSync(fd, tail, 0, keep, at - keep);
      const cutAt = fstatSync(fd).size;
      ftruncateSync(fd, 0);
      writeSync(fd, tail, 0, read, 0);
      record.droppedBytes += cutAt - read;
    } catch (error) {
      this.deps.log?.(`[jobs] could not cap ${record.id}'s log: ${error instanceof Error ? error.message : String(error)}`);
    } finally {
      if (fd !== null) closeSync(fd);
    }
  }

  /** Whether a stray could exist: a job of ours that ended within a day, or
   *  one deleted since this run began.  Older finished jobs have had two
   *  hundred sweeps to be cleaned up after. */
  private mayHaveStrays(): boolean {
    if (this.forgotten.size > 0) return true;
    const since = this.now() - SWEEP_RELEVANT_MS;
    for (const record of this.records.values()) {
      if (!isJobActive(record) && (record.endedAt ?? record.startedAt) >= since) return true;
    }
    return false;
  }

  /** Stop every process still carrying the id of a job of ours that is
   *  over.  Resolves with how many it stopped. */
  async sweep(): Promise<number> {
    if (this.passive) return 0;
    // Listing every process's environment is the expensive part, and there
    // is nothing to find unless a job of ours ended lately (or was deleted).
    if (!this.mayHaveStrays()) return 0;
    const found = await this.listProcesses();
    const strays = found.filter((proc) => {
      if (proc.pid === process.pid) return false;
      const record = this.records.get(proc.jobId);
      return record !== undefined ? !isJobActive(record) : this.forgotten.has(proc.jobId);
    });
    if (strays.length === 0) return 0;
    const jobs = [...new Set(strays.map((proc) => proc.jobId))];
    this.deps.log?.(`[jobs] stopping ${strays.length} stray process(es) of ${jobs.length} finished job(s): ${jobs.join(", ")}`);
    for (const proc of strays) {
      try {
        process.kill(proc.pid, "SIGTERM");
      } catch {
        /* already gone */
      }
    }
    await new Promise((resolve) => setTimeout(resolve, Math.min(this.graceMs, 5_000)));
    for (const proc of strays) {
      if (!pidAlive(proc.pid)) continue;
      try {
        process.kill(proc.pid, "SIGKILL");
      } catch {
        /* already gone */
      }
    }
    return strays.length;
  }

  private hasRunningJob(): boolean {
    for (const record of this.records.values()) {
      if (record.status === "running") return true;
    }
    return false;
  }

  /** Start the tick and the sweep, and stop every job if the process exits. */
  startTimers(sweepMs: number = this.deps.sweepMs ?? 5 * 60_000): void {
    if (this.passive) return;
    this.lastTick = this.awakeNow();
    this.lastLogCheck = this.awakeNow();
    this.tickTimer ??= setInterval(() => this.tick(), this.tickMs);
    this.tickTimer.unref?.();
    // One stat per running job; nothing at all while none runs.
    this.logTimer ??= setInterval(() => {
      if (this.hasRunningJob()) this.checkLogs();
    }, this.deps.logCheckMs ?? 500);
    this.logTimer.unref?.();
    this.sweepTimer ??= setInterval(() => {
      void this.sweep().catch(() => undefined);
    }, sweepMs);
    this.sweepTimer.unref?.();
    if (!this.exitHook) {
      this.exitHook = () => this.shutdownSync();
      process.on("exit", this.exitHook);
    }
  }

  dispose(): void {
    if (this.tickTimer) clearInterval(this.tickTimer);
    if (this.logTimer) clearInterval(this.logTimer);
    if (this.sweepTimer) clearInterval(this.sweepTimer);
    this.tickTimer = null;
    this.logTimer = null;
    this.sweepTimer = null;
    if (this.exitHook) process.off("exit", this.exitHook);
    this.exitHook = null;
    for (const timer of this.frameTimers.values()) clearTimeout(timer);
    this.frameTimers.clear();
    for (const id of this.endWaiters.keys()) this.resolveEndWaiters(id);
  }

  // ── restart ───────────────────────────────────────────────────────────

  /** Stop every running job and mark it lost: the harness is shutting down
   *  (`reason` says so), or a forced update is about to restart it.  Not the
   *  updater's ordinary quiesce, which can still be rolled back — a job
   *  killed for a restart that never came would be work lost for nothing. */
  async quiesce(reason = JOB_STOPPED_REASON): Promise<number> {
    if (this.passive) return 0;
    const active = [...this.records.values()].filter((record) => this.ownsLocalProcess(record));
    await Promise.all(
      active.map(async (record) => {
        record.status = "stopping";
        record.killedBy = "system";
        record.reason = reason;
        if (record.pid !== null) await killGroup(record.pid, this.graceMs, () => this.stillOurs(record));
        record.onComplete = "notice";
        this.finish(record, "lost");
      }),
    );
    return active.length;
  }

  /** The process is exiting: there is no time for a grace period, so every
   *  running job's group is SIGKILLed now and the job marked lost on disk. */
  shutdownSync(): void {
    if (this.passive) return;
    let dirty = false;
    for (const record of this.records.values()) {
      if (!this.ownsLocalProcess(record)) continue;
      if (record.pid !== null && this.stillOurs(record)) signalGroup(record.pid, "SIGKILL");
      record.status = "lost";
      record.killedBy = "system";
      record.reason = JOB_STOPPED_REASON;
      record.endedAt = this.now();
      record.onComplete = "notice";
      record.notice = "pending";
      dirty = true;
    }
    if (dirty) this.save();
  }

  /** Settle every job an earlier run left running (the records `load()`
   *  read at construction).  Wakes nobody: a settled job's notice waits for
   *  the bot's next turn. */
  async adopt(): Promise<{ settled: number; lost: number }> {
    if (this.passive) return { settled: 0, lost: 0 };
    const loaded = [...this.adoptable].map((id) => this.records.get(id)).filter((record) => record !== undefined);
    this.adoptable.clear();
    let settled = 0;
    let lost = 0;
    let leaderless = false;
    for (const record of loaded) {
      if (this.ownsPending(record)) {
        const expired = this.now() - record.startedAt >= this.queueWindowMs();
        const command = expired ? null : this.spool?.read(record) ?? null;
        if (command !== null && this.pending.size < this.recordMax) {
          this.pending.set(record.id, { command, minutes: record.timeoutMs / 60_000 });
          continue;
        }
        this.discardPending(record);
        record.reason = expired ? "The background job queue wait window expired" : "BotFleet restarted without a safe unclaimed pending command";
        record.onComplete = record.onComplete === "none" ? "none" : "notice";
        this.finish(record, "lost", true);
        lost += 1;
        continue;
      }
      // Placement states await their controller, including queued jobs without a
      // worker host; treating those as local processes would destroy the queue.
      if (isJobActive(record) && !this.ownsLocalProcess(record)) continue;
      // Nothing at boot wakes a bot: whatever ends up announced is a notice
      // for the bot's next turn.
      record.onComplete = record.onComplete === "none" ? "none" : "notice";
      if (!isJobActive(record)) {
        // An earlier run marked it ended (a shutdown, or a notice it never
        // delivered): announce it again, with the row if it never got one.
        if (record.notice === "pending") this.announce(record, true);
        continue;
      }
      const code = readExitFile(record.exitPath);
      if (code !== null) {
        record.exitCode = code;
        record.signal = signalForStatus(code);
        record.leaderExited = true;
        this.finish(record, code === 0 ? "completed" : "failed", true);
        settled += 1;
        continue;
      }
      if (record.pid !== null && groupAlive(record.pid)) {
        if (pidAlive(record.pid)) {
          // The leader's pid is held: it is ours only if that very shell
          // still holds it, which its start time proves.
          if (!record.leaderExited && (await this.leaderStartedNear(record.pid, record.spawnedAt))) {
            await killGroup(record.pid, this.graceMs, () => this.stillOurs(record));
          }
        } else {
          // A live group with no leader proves nothing: after a reboot, or
          // once our group ended, the number can be anybody's group whose
          // leader exited.  Never signal it by number.  The job's own
          // processes carry its id, and the sweep below stops exactly those.
          leaderless = true;
        }
      }
      record.killedBy = "system";
      record.reason = "BotFleet restarted";
      this.finish(record, "lost", true);
      lost += 1;
    }
    this.prune();
    this.save();
    if (settled + lost > 0) this.deps.log?.(`[jobs] boot: ${settled} job(s) settled from their exit files, ${lost} marked lost`);
    // Not awaited: listing every process's environment can take seconds on
    // a loaded Mac, and boot must not wait on it.
    if (leaderless) void this.sweep().catch(() => undefined);
    return { settled, lost };
  }

  // ── bookkeeping ───────────────────────────────────────────────────────

  /** A view of a job the controller owns.  The record itself lives in the
   *  controller's store, so this registry holds no copy of it:  the view
   *  carries no local file, no process and no cursor, because there is
   *  nothing local about a job this host did not admit. */
  private queuedView(
    admission: { jobId: string; queuedReason: string; controllerId: HostId; epoch: number },
    request: JobStartRequest,
    command: string,
    minutes: number,
    now: number,
  ): JobRecord {
    return {
      id: admission.jobId,
      botId: request.botId,
      threadId: request.threadId,
      turnId: request.turnId,
      origin: "botfleet",
      kind: "shell",
      label: commandLabel(command),
      cwd: request.cwd,
      status: "queued",
      controllerHostId: admission.controllerId,
      epoch: admission.epoch,
      queuedReason: admission.queuedReason,
      exitCode: null,
      signal: null,
      startedAt: now,
      endedAt: null,
      timeoutMs: minutes * 60_000,
      onComplete: "none",
      notice: "none",
      pid: null,
      spawnedAt: now,
      leaderExited: false,
      logPath: "",
      exitPath: "",
      modelCursor: 0,
      ownerCursor: 0,
      droppedBytes: 0,
      awakeMs: 0,
      announced: false,
    };
  }

  private snapshot(record: JobRecord): JobSnapshot {
    const snapshot: JobSnapshot = {
      id: record.id,
      botId: record.botId,
      threadId: record.threadId,
      origin: record.origin,
      kind: record.kind,
      label: redactSecretsInText(record.label),
      cwd: record.cwd,
      status: record.status,
      exitCode: record.exitCode,
      signal: record.signal,
      startedAt: record.startedAt,
      endedAt: record.endedAt,
      timeoutMs: record.timeoutMs,
      onComplete: record.onComplete,
      notice: record.notice,
    };
    if (record.controllerHostId !== undefined) snapshot.controllerHostId = record.controllerHostId;
    if (record.host !== undefined) snapshot.host = record.host;
    if (record.leaseId !== undefined) snapshot.leaseId = record.leaseId;
    if (record.epoch !== undefined) snapshot.epoch = record.epoch;
    if (record.placedReason !== undefined) snapshot.placedReason = redactSecretsInText(record.placedReason);
    if (record.queuedReason !== undefined) snapshot.queuedReason = redactSecretsInText(record.queuedReason);
    if (record.turnId) snapshot.turnId = record.turnId;
    if (record.killedBy) snapshot.killedBy = record.killedBy;
    if (record.reason) snapshot.reason = record.reason;
    return snapshot;
  }

  /** Finished records are held to three limits, oldest first: how many
   *  (the record cap), how old (a week), and how much disk their logs take
   *  between them.  A running job is never dropped.  Resolves with how many
   *  went. */
  private prune(): number {
    const finished = [...this.records.values()]
      .filter((record) => !isJobActive(record))
      .sort((a, b) => (a.endedAt ?? a.startedAt) - (b.endedAt ?? b.startedAt));
    let dropped = 0;
    const cutoff = this.now() - this.finishedMaxAgeMs;
    while (finished.length > 0 && (this.records.size > this.recordMax || (finished[0]!.endedAt ?? finished[0]!.startedAt) < cutoff)) {
      this.drop(finished.shift()!);
      dropped += 1;
    }
    // Every log is held to the cap while its job runs, so a handful of
    // finished ones cannot reach the budget: stat them only when they could.
    if (finished.length * this.logMaxBytes > this.finishedLogBudgetBytes) {
      const sizes = new Map<string, number>();
      let total = 0;
      for (const record of finished) {
        let size = 0;
        try {
          size = statSync(record.logPath).size;
        } catch {
          /* never written, or already gone */
        }
        sizes.set(record.id, size);
        total += size;
      }
      while (finished.length > 0 && total > this.finishedLogBudgetBytes) {
        const oldest = finished.shift()!;
        total -= sizes.get(oldest.id) ?? 0;
        this.drop(oldest);
        dropped += 1;
      }
    }
    return dropped;
  }

  /** Delete a finished job's record and files.  Anything it started that
   *  outlives it is still ours to sweep, so its id is remembered. */
  private drop(record: JobRecord): void {
    this.records.delete(record.id);
    this.adoptable.delete(record.id);
    this.lastLogEnd.delete(record.id);
    this.removeFiles(record);
    // Only a job that ended lately can have strays the sweep still looks for
    // (mayHaveStrays); remembering a week-old one would switch the sweep's
    // process listing back on for the rest of this run.
    if ((record.endedAt ?? record.startedAt) >= this.now() - SWEEP_RELEVANT_MS) {
      this.forgotten.add(record.id);
      if (this.forgotten.size > JOB_RECORD_MAX) this.forgotten.delete(this.forgotten.values().next().value!);
    }
  }

  private removeFiles(record: JobRecord): void {
    if (record.pendingCommand) this.discardPending(record);
    for (const path of [record.logPath, record.exitPath, `${record.exitPath}.tmp`]) {
      try {
        unlinkSync(path);
      } catch {
        /* never written, or already gone */
      }
    }
  }

  private save(durable = false): boolean {
    if (this.passive) return false;
    const records = [...this.records.values()].map((record) => {
      // file paths are derived from the id on load; never persisted
      const { logPath: _log, exitPath: _exit, ...stored } = record;
      void _log;
      void _exit;
      return stored;
    });
    try {
      writeFileAtomic(join(this.deps.dir, "jobs.json"), JSON.stringify(records), { mode: 0o600 });
      if (durable) {
        const fd = openSync(this.deps.dir, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
        try { fsyncSync(fd); } finally { closeSync(fd); }
      }
      return true;
    } catch (error) {
      this.deps.log?.(`[jobs] could not save jobs.json: ${error instanceof Error ? error.message : String(error)}`);
      return false;
    }
  }

  /** Debounced: one frame per thread per 250 ms, carrying the whole set. */
  private changed(threadId: string): void {
    if (this.frameTimers.has(threadId)) return;
    const timer = setTimeout(() => {
      this.frameTimers.delete(threadId);
      this.deps.broadcast({ kind: "jobs", threadId, jobs: this.frameJobs(threadId) });
    }, this.deps.frameDebounceMs ?? 250);
    timer.unref?.();
    this.frameTimers.set(threadId, timer);
  }
}

/** The sentence of a notice that sends the bot to a tool.  An engine that has
 *  no job tools reads the notice without it (server/jobs/prompt.ts). */
export const JOB_READ_HINT = "  Read its output with job_output.";

/** The line a bot reads when one of its jobs ended.  Never carries output:
 *  the bot reads that with `job_output`, inside the untrusted-data boundary. */
export function noticeLine(job: JobSnapshot): string {
  const head = `Background job ${job.id} \`${job.label}\``;
  const took = formatJobDuration(jobElapsedMs(job, job.endedAt ?? job.startedAt));
  const read = JOB_READ_HINT;
  switch (job.status) {
    case "completed":
      return `${head} finished: exit code 0 after ${took}.${read}`;
    case "failed":
      if (job.exitCode !== null) {
        const because = job.signal ? ` (${job.signal}${job.reason ? `, ${job.reason}` : ""})` : "";
        return `${head} failed: exit code ${job.exitCode}${because} after ${took}.${read}`;
      }
      return `${head} failed${job.signal ? `: ended by ${job.signal}` : ""} after ${took}.${read}`;
    case "killed":
      if (job.killedBy === "owner") return `${head} was stopped by the owner after ${took}.${read}`;
      if (job.killedBy === "timeout" || job.killedBy === "limit") return `${head} was stopped because ${job.reason ?? "it ran past its limit"}.${read}`;
      if (job.killedBy === "model") return `${head} was stopped by you after ${took}.`;
      return `${head} was stopped${job.reason ? ` because ${job.reason}` : ""} after ${took}.${read}`;
    case "lost":
      return `${head} was lost: ${job.reason ?? "BotFleet restarted"} while it ran.  Start it again if it is still needed.`;
    default:
      return `${head} is ${job.status}.`;
  }
}
