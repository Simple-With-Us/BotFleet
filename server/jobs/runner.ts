// How one background job's process is started (jobs P1,
// docs/plans/2026-10-01-background-jobs-and-subagents-decision.md).
//
// The rules the decision doc sets, and how each is kept here:
//
//   - A detached process group.  `/bin/sh` is spawned with `detached`, so it
//     leads a new group and one signal to `-pgid` reaches everything the
//     command starts.  The registry, not this file, decides when to send it.
//   - `nice -n 10 taskpolicy -c utility` with a `ulimit -t` CPU limit.  A job
//     is background work on the owner's own Mac; it must not take the
//     foreground's CPU, and a runaway loop must end on its own.  `taskpolicy`
//     is macOS only, so elsewhere it is `nice` alone.
//   - The environment is exactly what the caller passes: `modelShellEnv()`
//     plus `BOTFLEET_JOB_ID`.  Never the harness's own environment, which
//     holds provider keys.
//   - Output goes to a 0600 file in the data folder through a file
//     descriptor.  Never a pipe: a pipe ties the job to this process, and a
//     restart that kept jobs running (a later phase) would have to break it.
//     Never `/tmp`, which other users can list.
//   - The exit code is written atomically to an `exit` file (`printf > tmp &&
//     mv tmp exit`), so a harness that was not running when the job ended can
//     still settle it from disk at boot.
//
// The wrapper is `/bin/sh` on every POSIX host, whatever `SHELL` says: it is
// the one shell guaranteed to exist.  The command itself runs in the owner's
// shell, the same one the `bash` tool uses.

import { spawn, type ChildProcess } from "node:child_process";
import { closeSync, existsSync, lstatSync, openSync, readFileSync, realpathSync } from "node:fs";
import { basename, join } from "node:path";
import { ownCgroupDirectory } from "../host-resources.ts";

const TASKPOLICY = "/usr/sbin/taskpolicy";

/** The wrapper `/bin/sh` runs.  Positional parameters, never interpolation:
 *  `$1` is the command, `$2` the exit file, `$3` the owner's shell, `$4` the
 *  CPU limit in seconds.  The command never touches this script's text, so
 *  nothing in it can break out of a quote. */
export function wrapperScript(useTaskpolicy: boolean): string {
  const runner = useTaskpolicy ? `nice -n 10 ${TASKPOLICY} -c utility "$3" -c "$1"` : `nice -n 10 "$3" -c "$1"`;
  return [
    `ulimit -t "$4" 2>/dev/null`,
    runner,
    `code=$?`,
    `printf '%s\\n' "$code" > "$2.tmp" && mv -f "$2.tmp" "$2"`,
    `exit "$code"`,
  ].join("\n");
}

export interface JobSpawnSpec {
  /** Registry identity, supplied by the supervisor and independent of the job's environment. */
  jobId?: string;
  command: string;
  cwd: string;
  /** Exactly the job's environment: `modelShellEnv()` + `BOTFLEET_JOB_ID`. */
  env: NodeJS.ProcessEnv;
  logPath: string;
  exitPath: string;
  /** `ulimit -t` for every process the job starts. */
  cpuSeconds: number;
  /** The shell the command runs in; defaults to the owner's. */
  shell?: string;
}

export type JobSpawnResult = {
  ok: true; child: ChildProcess; pid: number; memoryObservation?: DedicatedJobMemoryObservation;
} | { ok: false; error: string };

/** Identity returned by the trusted manager of a dedicated unit the caller launched. */
export interface DedicatedJobUnit {
  mainPid: number;
  controlGroup: string;
  invocationId: string;
}

interface KernelProcess {
  parentPid: number;
  start: string;
  state: string;
  waitStatus: number;
}

interface MemoryEvents {
  limit: number;
  max: number;
  oom: number;
  killed: number;
}

interface DedicatedMemoryBaseline {
  unit: DedicatedJobUnit;
  directory: string;
  directoryId: string;
  supervisorGroup: string;
  wrapperGroup: string;
  wrapper: KernelProcess;
  main: KernelProcess;
  workloadPid: number;
  workload: KernelProcess;
  memory: MemoryEvents;
}

function kernelUInt(raw: string | undefined): number {
  const value = Number(raw);
  if (!raw || !/^\d+$/.test(raw) || !Number.isSafeInteger(value)) throw new Error("Invalid kernel counter or process field");
  return value;
}

export function parseJobProcessStat(raw: string, pid: number): KernelProcess {
  const end = raw.lastIndexOf(") ");
  if (end < 0 || !raw.startsWith(`${pid} (`)) throw new Error("Invalid kernel process record");
  const fields = raw.slice(end + 2).trim().split(/\s+/);
  const [state] = fields;
  const start = fields[19];
  if (!state || !start || !/^\d+$/.test(start)) throw new Error("Invalid kernel process identity");
  return { state, start, parentPid: kernelUInt(fields[1]), waitStatus: kernelUInt(fields[49]) };
}

/** Observe Linux procfs/cgroupfs from the launching supervisor, never from child output. */
export class DedicatedJobMemoryObservation {
  private readonly jobId: string;
  private readonly wrapper: ChildProcess;
  private readonly unitName: string;
  private readonly inspectUnit: () => DedicatedJobUnit;
  readonly #spawnedWrapper: KernelProcess | undefined;
  #baseline: DedicatedMemoryBaseline | undefined;
  #confirmed = false;

  constructor(
    jobId: string,
    wrapper: ChildProcess,
    unitName: string,
    inspectUnit: () => DedicatedJobUnit,
  ) {
    this.jobId = jobId;
    this.wrapper = wrapper;
    this.unitName = unitName;
    this.inspectUnit = inspectUnit;
    try {
      if (process.platform === "linux" && wrapper.pid) this.#spawnedWrapper = this.processRecord(wrapper.pid);
    } catch { /* Missing process identity leaves the observation disabled. */ }
  }

  /** The trusted launcher calls this while the workload is waiting to start. */
  captureBaseline(): { directory: string; mainPid: number; workloadPid: number } | undefined {
    if (this.#baseline || !this.#spawnedWrapper || !this.wrapper.pid || this.wrapper.exitCode !== null || this.wrapper.signalCode !== null) return undefined;
    try {
      const wrapper = this.processRecord(this.wrapper.pid);
      const wrapperGroup = this.groupOf(this.wrapper.pid);
      const supervisorGroup = this.groupOf(process.pid);
      const unit = this.inspectUnit();
      const main = this.processRecord(unit.mainPid);
      const directory = this.unitDirectory(unit);
      if (wrapper.start !== this.#spawnedWrapper.start || wrapper.parentPid !== process.pid || wrapper.state === "Z" || main.state === "Z"
        || [supervisorGroup, wrapperGroup].some((group) => group === directory || group.startsWith(`${directory}/`))) return undefined;
      const directoryId = this.directoryIdentity(directory);
      const members = this.members(directory);
      const workloadPid = members.find((pid) => pid !== unit.mainPid);
      if (members.length !== 2 || !members.includes(unit.mainPid) || workloadPid === undefined) return undefined;
      const workload = this.processRecord(workloadPid);
      const memory = this.memoryEvents(directory);
      if (workload.parentPid !== unit.mainPid || workload.state === "Z" || this.groupOf(workloadPid) !== directory
        || memory.max !== 0 || memory.oom !== 0 || memory.killed !== 0 || this.directoryIdentity(directory) !== directoryId) return undefined;
      this.#baseline = { unit, directory, directoryId, supervisorGroup, wrapperGroup, wrapper, main, workloadPid, workload, memory };
      return { directory, mainPid: unit.mainPid, workloadPid };
    } catch { return undefined; }
  }

  /** Sample before the manager collects the unit and before its main process reaps the workload. */
  captureWorkloadStop(): number | undefined {
    const baseline = this.#baseline;
    if (!baseline || !this.wrapper.pid || this.wrapper.exitCode !== null || this.wrapper.signalCode !== null) return undefined;
    try {
      const workload = this.processRecord(baseline.workloadPid);
      if (workload.state !== "Z" || workload.start !== baseline.workload.start || workload.parentPid !== baseline.unit.mainPid) return undefined;
      // /proc/PID/stat field 52 carries the kernel wait status. SIGKILL has
      // no core bit and differs from a process choosing to exit with 137.
      if (workload.waitStatus !== 9) return undefined;
      const unit = this.inspectUnit();
      const { directory, directoryId } = baseline;
      const wrapper = this.processRecord(this.wrapper.pid);
      const main = this.processRecord(unit.mainPid);
      if (unit.invocationId !== baseline.unit.invocationId || unit.mainPid !== baseline.unit.mainPid
        || this.unitDirectory(unit) !== directory || this.directoryIdentity(directory) !== directoryId
        || wrapper.start !== baseline.wrapper.start || wrapper.parentPid !== process.pid || wrapper.state === "Z"
        || main.start !== baseline.main.start || main.state === "Z" || this.groupOf(process.pid) !== baseline.supervisorGroup
        || this.groupOf(this.wrapper.pid) !== baseline.wrapperGroup) return undefined;
      const members = this.members(directory);
      if (!members.includes(unit.mainPid) || new Set(members).size !== members.length
        || members.some((pid) => pid !== unit.mainPid && pid !== baseline.workloadPid)) return undefined;
      const memory = this.memoryEvents(directory);
      if (memory.limit !== baseline.memory.limit || memory.max <= baseline.memory.max || memory.oom <= baseline.memory.oom
        || memory.killed - baseline.memory.killed !== 1 || this.directoryIdentity(directory) !== directoryId) return undefined;
      this.#confirmed = true;
      return -workload.waitStatus;
    } catch { return undefined; }
  }

  confirms(jobId: string, wrapper: ChildProcess, pid: number): boolean {
    return this.#confirmed && this.jobId === jobId && this.wrapper === wrapper && this.wrapper.pid === pid;
  }

  private processRecord(pid: number): KernelProcess {
    if (!Number.isSafeInteger(pid) || pid <= 1) throw new Error("Invalid kernel process ID");
    return parseJobProcessStat(readFileSync(`/proc/${pid}/stat`, "utf8"), pid);
  }

  private groupOf(pid: number): string {
    const directory = ownCgroupDirectory(readFileSync(`/proc/${pid}/cgroup`, "utf8"), readFileSync(`/proc/${pid}/mountinfo`, "utf8"));
    if (!directory) throw new Error("Missing unified process cgroup");
    return directory;
  }

  private unitDirectory(unit: DedicatedJobUnit): string {
    const directory = this.groupOf(unit.mainPid);
    const supervisorView = ownCgroupDirectory(`0::${unit.controlGroup}`, readFileSync("/proc/self/mountinfo", "utf8"));
    if (!/^[\da-f]{32}$/i.test(unit.invocationId) || !directory.startsWith("/sys/fs/cgroup/")
      || directory !== supervisorView || basename(directory) !== this.unitName || realpathSync(directory) !== directory) {
      throw new Error("The job does not own this dedicated unit");
    }
    return directory;
  }

  private directoryIdentity(directory: string): string {
    const stat = lstatSync(directory, { bigint: true });
    if (!stat.isDirectory()) throw new Error("Missing dedicated cgroup directory");
    return `${stat.dev}:${stat.ino}`;
  }

  private members(directory: string): number[] {
    return readFileSync(join(directory, "cgroup.procs"), "utf8").trim().split(/\s+/).map(kernelUInt);
  }

  private memoryEvents(directory: string): MemoryEvents {
    const read = (file: string) => readFileSync(join(directory, file), "utf8").trim();
    const limit = kernelUInt(read("memory.max"));
    const counter = (raw: string, name: string) => {
      const lines = raw.split("\n").map((line) => line.split(/\s+/)).filter(([key]) => key === name);
      if (lines.length !== 1 || lines[0]?.length !== 2) throw new Error("Missing or ambiguous kernel counter");
      return kernelUInt(lines[0][1]);
    };
    if (limit === 0 || read("cgroup.type") !== "domain" || counter(read("cgroup.stat"), "nr_descendants") !== 0) {
      throw new Error("The job does not have a dedicated finite memory limit");
    }
    const local = read("memory.events.local");
    return { limit, max: counter(local, "max"), oom: counter(local, "oom"), killed: counter(local, "oom_kill") };
  }
}

/** The shell a job's command runs in: the owner's, when it exists, else
 *  `/bin/sh`. */
export function jobShell(env: NodeJS.ProcessEnv = process.env): string {
  const shell = env.SHELL;
  return shell && existsSync(shell) ? shell : "/bin/sh";
}

/** Start the job.  Never throws.  The returned child is unref'd: a running
 *  job never holds the harness open, and the registry stops every job on the
 *  way out anyway. */
export function spawnJobProcess(
  spec: JobSpawnSpec,
  dedicatedUnit?: { name: string; inspect(): DedicatedJobUnit },
): JobSpawnResult {
  if (process.platform === "win32") {
    return { ok: false, error: "Background jobs are not available on Windows yet." };
  }
  let logFd: number;
  try {
    // "a": the registry may have written nothing yet, and a restart that
    // adopts jobs later must never truncate a log the job still writes.
    logFd = openSync(spec.logPath, "a", 0o600);
  } catch (error) {
    return { ok: false, error: `Could not open the job's log: ${error instanceof Error ? error.message : String(error)}` };
  }
  try {
    const child = spawn(
      "/bin/sh",
      [
        "-c",
        wrapperScript(process.platform === "darwin" && existsSync(TASKPOLICY)),
        "botfleet-job",
        spec.command,
        spec.exitPath,
        spec.shell ?? jobShell(spec.env),
        String(Math.max(1, Math.floor(spec.cpuSeconds))),
      ],
      {
        cwd: spec.cwd,
        env: spec.env,
        detached: true,
        stdio: ["ignore", logFd, logFd],
        windowsHide: true,
      },
    );
    if (child.pid === undefined) {
      // spawn reports ENOENT and friends on the next tick through `error`;
      // a child with no pid never started.
      child.on("error", () => undefined);
      return { ok: false, error: "The job's shell did not start." };
    }
    child.unref();
    const result: JobSpawnResult = { ok: true, child, pid: child.pid };
    if (dedicatedUnit && spec.jobId && process.platform === "linux") {
      result.memoryObservation = new DedicatedJobMemoryObservation(spec.jobId, child, dedicatedUnit.name, () => dedicatedUnit.inspect());
    }
    return result;
  } catch (error) {
    return { ok: false, error: `Could not start the job: ${error instanceof Error ? error.message : String(error)}` };
  } finally {
    // The child holds its own copy of the descriptor; ours is not needed.
    try {
      closeSync(logFd);
    } catch {
      /* already closed */
    }
  }
}

/** The exit code a finished job wrote, or null when there is none (the job
 *  is still running, or was killed before the wrapper could write it). */
export function readExitFile(path: string): number | null {
  try {
    const text = readFileSync(path, "utf8").trim();
    if (!/^\d{1,3}$/.test(text)) return null;
    return Number(text);
  } catch {
    return null;
  }
}
