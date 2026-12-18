import { spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { z } from "zod";

import { DEFAULT_ADMISSION } from "../server/jobs/admission.ts";
import { DEFAULT_JOBS_SETTINGS, JobRegistry } from "../server/jobs/registry.ts";
import { readExitFile, spawnJobProcess } from "../server/jobs/runner.ts";
import { createHostResourcesResponder, ownCgroupDirectory } from "../server/host-resources.ts";
import { JOB_MEMORY_LIMIT_REASON, jobExitChip, jobStatusLine } from "../shared/jobs.ts";

const CGROUP_ROOT = "/sys/fs/cgroup/";
const CPU_QUOTA_PERCENT = 10;
const MEMORY_LIMIT_BYTES = 96 * 1024 * 1024;
const PID_LIMIT = 8;
const RUNTIME_LIMIT_SECONDS = 20;
const FIXTURE_OOM_SENTINEL = 42;
const EXERCISE = "--exercise-isolated-job";
const UNIT_NAME = /^botfleet-job-headroom-[a-f0-9-]{36}\.service$/;
const USAGE = `Usage: node scripts/verify-job-headroom.mjs ${EXERCISE}`;

const kernelUnsigned = z.string().regex(/^\d+$/).transform(Number).refine(Number.isSafeInteger);
const cpuLimit = z.string().regex(/^\d+ \d+$/);

function uint(raw) {
  const parsed = kernelUnsigned.safeParse(raw);
  if (!parsed.success) {
    throw new Error("Missing or invalid kernel number");
  }
  return parsed.data;
}

export function validateLimits(limits) {
  const cpu = cpuLimit.safeParse(limits["cpu.max"]);
  if (!cpu.success) throw new Error("Invalid fixture CPU quota");
  const [quota, period] = cpu.data.split(" ").map(uint);
  if (quota === 0 || period === 0 || BigInt(quota) * 100n !== BigInt(period) * BigInt(CPU_QUOTA_PERCENT)) {
    throw new Error("Fixture CPU quota differs from its fixed 10% limit");
  }
  if (uint(limits["memory.max"]) !== MEMORY_LIMIT_BYTES || uint(limits["memory.swap.max"]) !== 0 || uint(limits["pids.max"]) !== PID_LIMIT) {
    throw new Error("Fixture memory, swap or process cap differs from its fixed limits");
  }
}

export function fixtureCgroup(cgroup, mountinfo, supervisorCgroup, unit) {
  const directory = ownCgroupDirectory(cgroup, mountinfo);
  const supervisor = ownCgroupDirectory(supervisorCgroup, mountinfo);
  if (!UNIT_NAME.test(unit) || !directory?.startsWith(CGROUP_ROOT) || basename(directory) !== unit ||
      !supervisor || supervisor === directory || supervisor.startsWith(`${directory}/`)) {
    throw new Error("The job must have its own cgroup with the supervisor outside it");
  }
  return directory;
}

function counter(text, key) {
  const matching = text.trim().split("\n").map((line) => line.split(/\s+/)).filter(([name]) => name === key);
  if (matching.length !== 1 || matching[0].length !== 2) throw new Error(`Missing or ambiguous kernel counter ${key}`);
  return uint(matching[0][1]);
}

export function readCounters(read) {
  const cpu = read("cpu.stat");
  const localMemory = read("memory.events.local");
  return {
    throttledPeriods: counter(cpu, "nr_throttled"),
    throttledMicroseconds: counter(cpu, "throttled_usec"),
    oomKills: counter(read("memory.events"), "oom_kill"),
    localOomKills: counter(localMemory, "oom_kill"),
    localOomEvents: counter(localMemory, "oom"),
    localMemoryMaxEvents: counter(localMemory, "max"),
  };
}

export function verifyKernelStop(before, after, grandchildStatus) {
  const delta = {
    throttledPeriods: after.throttledPeriods - before.throttledPeriods,
    throttledMicroseconds: after.throttledMicroseconds - before.throttledMicroseconds,
    oomKills: after.oomKills - before.oomKills,
    localOomKills: after.localOomKills - before.localOomKills,
    localOomEvents: after.localOomEvents - before.localOomEvents,
    localMemoryMaxEvents: after.localMemoryMaxEvents - before.localMemoryMaxEvents,
  };
  // oom_kill can also count local victims of a global or ancestor OOM.
  // Require a local cap hit and OOM event to attribute the kill to this job.
  if (before.oomKills !== 0 || before.localOomKills !== 0 || delta.oomKills !== 1 || delta.localOomKills !== 1 ||
      !(delta.localOomEvents > 0) || !(delta.localMemoryMaxEvents > 0) || grandchildStatus !== -9) {
    throw new Error("The fixture grandchild did not produce exactly one attributable cgroup OOM kill");
  }
  if (!(delta.throttledPeriods > 0) || !(delta.throttledMicroseconds > 0)) {
    throw new Error("The fixture cgroup did not report CPU throttling");
  }
  return delta;
}

export function verifyFixtureStop(terminal, exitFileCode) {
  if (terminal.code !== FIXTURE_OOM_SENTINEL || terminal.signal !== null || exitFileCode !== FIXTURE_OOM_SENTINEL) {
    throw new Error("The actual job wrapper did not return the fixture's memory-stop status");
  }
  // The wrapper sentinel only corroborates its own completion. The registry
  // needs the launcher's independent kernel observation to classify the stop.
  return terminal.code;
}

export function fixtureJobRegistry(scratch, spawn) {
  return new JobRegistry({
    dir: join(scratch, "jobs"), dataDir: scratch, platform: "linux",
    settings: () => DEFAULT_JOBS_SETTINGS, spendBlocked: () => false, broadcast: () => {},
    probe: { swapUsedPercent: () => null, freeDiskBytes: () => null }, listProcesses: async () => [],
    graceMs: 300, spawn,
  });
}

export function observeJobClassification(job, expectedId, exitFileCode) {
  if (!job || job.id !== expectedId || !Number.isInteger(exitFileCode) || job.exitCode !== exitFileCode || !Number.isFinite(job.endedAt) ||
      !["completed", "failed", "killed", "lost"].includes(job.status)) {
    throw new Error("The job registry did not settle the exact job with the wrapper's exit file");
  }
  return {
    jobId: job.id, status: job.status, exitCode: job.exitCode, signal: job.signal,
    reason: job.reason ?? null, killedBy: job.killedBy ?? null,
  };
}

// The job and its fork are the only processes that remain in this unit.
// The outer supervisor uses private markers to hold the unit open across
// both independent kernel snapshots. No work starts without its permit.
export const FIXTURE_WORKLOAD = String.raw`
import json
import os
import pathlib
import sys
import time

scratch = pathlib.Path.cwd()
unit = sys.argv[1]
deadline = time.monotonic() + 16

def write_marker(name, payload):
    pending = scratch / (name + ".tmp")
    pending.write_text(json.dumps(payload), encoding="utf-8")
    pending.replace(scratch / name)

def wait_for(name):
    marker = scratch / name
    while not marker.is_file():
        if time.monotonic() >= deadline:
            raise RuntimeError("Timed out waiting for fixture supervisor")
        time.sleep(0.025)

def validate_scope():
    scope = pathlib.Path("/proc/self/cgroup").read_text(encoding="utf-8").strip()
    if not scope.startswith("0::/") or "\n" in scope:
        raise RuntimeError("A unified cgroup is required")
    parts = scope[4:].split("/")
    if not parts or parts[-1] != unit or any(part in ("", ".", "..") for part in parts):
        raise RuntimeError("Workload is outside the disposable fixture unit")
    root = pathlib.Path("/sys/fs/cgroup").joinpath(*parts)
    quota, period = map(int, (root / "cpu.max").read_text().split())
    if quota <= 0 or period <= 0 or quota * 100 != period * ${CPU_QUOTA_PERCENT}:
        raise RuntimeError("Unexpected CPU fence")
    for path, want in (("memory.max", ${MEMORY_LIMIT_BYTES}), ("memory.swap.max", 0), ("pids.max", ${PID_LIMIT}), ("memory.oom.group", 0)):
        if int((root / path).read_text()) != want:
            raise RuntimeError("Unexpected " + path + " fence")
    return scope

scope = validate_scope()
child = os.fork()
if child == 0:
    try:
        wait_for("run")
        if validate_scope() != scope:
            raise RuntimeError("Grandchild moved to a different cgroup")
        # Bias the kernel toward the allocator so the job can report its stop.
        pathlib.Path("/proc/self/oom_score_adj").write_text("1000", encoding="utf-8")
        until = time.monotonic() + 1.5
        while time.monotonic() < until:
            pass
        blocks = []
        for _ in range(32):
            block = bytearray(4 * 1024 * 1024)
            for offset in range(0, len(block), 4096):
                block[offset] = 1
            blocks.append(block)
        os._exit(1)
    except Exception as error:
        print(str(error), file=sys.stderr, flush=True)
        os._exit(2)

write_marker("ready", {})
# Keep the child wait status available in /proc until the supervisor reads it.
os.waitid(os.P_PID, child, os.WEXITED | os.WNOWAIT)
wait_for("collected")
_, status = os.waitpid(child, 0)
exit_status = os.waitstatus_to_exitcode(status)
sys.exit(${FIXTURE_OOM_SENTINEL} if exit_status == -9 else 1)
`;

function read(path) {
  return readFileSync(path, "utf8").trim();
}

function groupIdentity(directory) {
  const stat = statSync(directory, { bigint: true });
  if (!stat.isDirectory()) throw new Error("Fixture cgroup is no longer a directory");
  return `${stat.dev}:${stat.ino}`;
}

function assertMembers(directory, expected) {
  const pids = read(join(directory, "cgroup.procs")).split(/\s+/).map(uint);
  if (pids.length !== expected.length || !expected.every((pid) => pids.includes(pid))) {
    throw new Error("The fixture cgroup contains unexpected processes");
  }
}

export function observeResourceReadback({ scratch, cgroup, mountinfo, hostId, readText = read }) {
  const cgroupDirectory = ownCgroupDirectory(cgroup, mountinfo);
  if (!cgroupDirectory) throw new Error("Resource scope could not be resolved");
  // Use the production endpoint's responder against an observed process's
  // proc record. A job-scoped injection does not add a per-job endpoint.
  const respond = createHostResourcesResponder({
    hostId, platform: "linux", version: null, dataDir: scratch,
    probe: { capacitySample: () => ({ swapTotalBytes: null, swapUsedBytes: null, diskFreeBytes: null, memoryAvailablePercent: null }) },
    thresholds: () => DEFAULT_ADMISSION,
    readText: (path) => path === "/proc/self/cgroup" ? cgroup : path === "/proc/self/mountinfo" ? mountinfo : readText(path),
  });
  const caller = { localOwner: true, fromCompanion: false, viaNamedTunnel: false };
  const owner = respond(caller);
  const companionStatus = respond({ ...caller, fromCompanion: true }).status;
  if (owner.status !== 200 || companionStatus !== 403 || owner.body.hostId !== hostId) {
    throw new Error("The production resource responder did not preserve the owner and companion boundary");
  }
  const { observedLimits, enforcement, limitations } = owner.body;
  return { hostId, cgroupDirectory, ownerStatus: owner.status, companionStatus, observedLimits, enforcement, limitations };
}

export function verifyJobResourceLimits(resource, directory, readGroup) {
  if (resource.cgroupDirectory !== directory) throw new Error("The reported limits refer to a different cgroup");
  const limits = Object.fromEntries(["cpu.max", "memory.max", "memory.swap.max", "pids.max"].map((key) => [key, resource.observedLimits[key]]));
  validateLimits(limits);
  if (Object.entries(limits).some(([key, value]) => readGroup(key) !== value) ||
      ["cpu", "memory", "swap"].some((key) => resource.enforcement[key].kind !== "kernelCap")) {
    throw new Error("The resource reporter could not identify the fixture kernel caps");
  }
  return limits;
}

function shellQuote(arg) {
  return `'${arg.replaceAll("'", "'\\''")}'`;
}

function unitCommand(unit, scratch) {
  const properties = [
    `RuntimeMaxSec=${RUNTIME_LIMIT_SECONDS}s`, "TimeoutStopSec=2s", "KillMode=control-group",
    `MemoryMax=${MEMORY_LIMIT_BYTES}`, "MemorySwapMax=0", `CPUQuota=${CPU_QUOTA_PERCENT}%`,
    `TasksMax=${PID_LIMIT}`, "NoNewPrivileges=yes", "OOMPolicy=continue", `WorkingDirectory=${scratch}`,
  ];
  return [
    "/usr/bin/systemd-run", "--user", "--pipe", "--collect", "--wait", "--quiet", `--unit=${unit}`,
    ...properties.map((spec) => `--property=${spec}`), "--", "/usr/bin/env", "-i", "/usr/bin/python3", "-I", "-S",
    join(scratch, "workload.py"), unit,
  ].map(shellQuote).join(" ");
}

export function parseUnitIdentity(stdout) {
  const fields = stdout.trim().split("\n").map((line) => /^([A-Za-z]+)=(.+)$/.exec(line));
  if (fields.length !== 3 || fields.some((parts) => !parts)) throw new Error("Missing systemd job unit identity");
  const identity = z.strictObject({
    MainPID: kernelUnsigned.refine((pid) => pid > 1),
    ControlGroup: z.string().regex(/^\/[^\n]+$/),
    InvocationID: z.string().regex(/^[\da-f]{32}$/i),
  }).parse(Object.fromEntries(fields.map(([, key, value]) => [key, value])));
  return { mainPid: identity.MainPID, controlGroup: identity.ControlGroup, invocationId: identity.InvocationID };
}

function inspectUnit(unit, env) {
  const result = spawnSync("/usr/bin/systemctl", ["--user", "show", "--no-pager", "--property=MainPID,ControlGroup,InvocationID", "--", unit], {
    env, stdio: ["ignore", "pipe", "ignore"], encoding: "utf8", timeout: 1_000,
  });
  if (result.status !== 0) throw new Error("The user manager could not identify the fixture unit");
  return parseUnitIdentity(result.stdout);
}

async function exercise(signal) {
  if (process.platform !== "linux") throw new Error("This fixture requires Linux with systemd and cgroup v2");
  const uid = process.getuid();
  if (uid === 0) throw new Error("Use an unprivileged user systemd session for this fixture");
  const id = randomUUID();
  const unit = `botfleet-job-headroom-${id}.service`;
  const userBus = `/run/user/${uid}`;
  const env = { PATH: "/usr/bin:/bin", XDG_RUNTIME_DIR: userBus, DBUS_SESSION_BUS_ADDRESS: `unix:path=${userBus}/bus` };
  const supervisorCgroup = read("/proc/self/cgroup");
  const mountinfo = read("/proc/self/mountinfo");
  if (!ownCgroupDirectory(supervisorCgroup, mountinfo)) throw new Error("The supervisor has no resolvable cgroup v2");
  const scratch = mkdtempSync("/tmp/botfleet-job-headroom-");
  let log;
  let exitPath;
  let child;
  let memoryObservation;
  let exit;
  let jobId;
  let complete = false;
  let registry;
  const deadline = performance.now() + 24_000;
  const until = async (probe, { allowTerminal = false } = {}) => {
    while (performance.now() < deadline) {
      signal.throwIfAborted();
      const state = probe();
      if (state !== undefined) return state;
      if (exit && !allowTerminal) throw new Error(`The fixture job exited early (${exit.code ?? exit.signal})`);
      await sleep(25, undefined, { signal });
    }
    throw new Error("Timed out collecting the isolated fixture results");
  };

  try {
    signal.throwIfAborted();
    writeFileSync(join(scratch, "workload.py"), FIXTURE_WORKLOAD, { mode: 0o600 });
    registry = fixtureJobRegistry(scratch, (spec) => {
      log = spec.logPath;
      exitPath = spec.exitPath;
      const spawned = spawnJobProcess({ ...spec, env: { ...env, BOTFLEET_JOB_ID: spec.env.BOTFLEET_JOB_ID }, cpuSeconds: 8, shell: "/bin/sh" }, {
        name: unit, inspect: () => inspectUnit(unit, env),
      });
      if (spawned.ok) {
        child = spawned.child;
        memoryObservation = spawned.memoryObservation;
        child.once("exit", (code, childSignal) => { exit = { code, signal: childSignal }; });
        child.once("error", (error) => { exit = { code: null, signal: error.code ?? "spawn failed" }; });
      }
      return spawned;
    });
    const started = registry.start({
      botId: "fixture-bot", threadId: "fixture-thread", command: unitCommand(unit, scratch), cwd: scratch, onComplete: "none",
    });
    if (!started.ok) throw new Error(started.error);
    jobId = started.job.id;
    const hostId = started.job.host;
    if (!hostId?.startsWith("server:")) throw new Error("The registry did not create an isolated Linux job");
    await until(() => existsSync(join(scratch, "ready")) ? true : undefined);
    const baseline = memoryObservation?.captureBaseline();
    if (!baseline) throw new Error("Could not bind the job and its workload to their dedicated kernel cgroup");
    const { mainPid: jobPid, workloadPid: grandchildPid } = baseline;
    const cgroup = read(`/proc/${jobPid}/cgroup`);
    const directory = fixtureCgroup(cgroup, mountinfo, supervisorCgroup, unit);
    const jobMountinfo = read(`/proc/${jobPid}/mountinfo`);
    if (baseline.directory !== directory || ownCgroupDirectory(cgroup, jobMountinfo) !== directory) {
      throw new Error("The fixture job and supervisor resolve different cgroup paths");
    }
    const identity = groupIdentity(directory);
    assertMembers(directory, [jobPid, grandchildPid]);
    const grandchildProc = read(`/proc/${grandchildPid}/status`);
    if (read(`/proc/${grandchildPid}/cgroup`) !== cgroup || !new RegExp(`^PPid:[ \\t]+${jobPid}$`, "m").test(grandchildProc)) {
      throw new Error("The allocator is not a child of the fixture job in its cgroup");
    }
    if (!/^NoNewPrivs:[ \t]+1$/m.test(grandchildProc)) throw new Error("The fixture grandchild did not inherit NoNewPrivileges");
    const readGroup = (name) => read(join(directory, name));
    const resourceBefore = observeResourceReadback({ scratch, cgroup, mountinfo: jobMountinfo, hostId });
    const limits = verifyJobResourceLimits(resourceBefore, directory, readGroup);
    const supervisorReadback = observeResourceReadback({ scratch, cgroup: supervisorCgroup, mountinfo, hostId });
    const before = readCounters(readGroup);
    if (readGroup("memory.oom.group") !== "0" || before.oomKills !== 0 || before.localOomKills !== 0 ||
        before.localOomEvents !== 0 || before.localMemoryMaxEvents !== 0 || groupIdentity(directory) !== identity) {
      throw new Error("The fixture restarted or did not begin with a clean isolated OOM counter");
    }
    writeFileSync(join(scratch, "run"), "", { mode: 0o600, flag: "wx" });

    const grandchildStatus = await until(() => memoryObservation.captureWorkloadStop());
    const after = readCounters(readGroup);
    if (groupIdentity(directory) !== identity || read("/proc/self/cgroup") !== supervisorCgroup) {
      throw new Error("The fixture cgroup or the supervisor's scope changed during the test");
    }
    const resourceAfter = observeResourceReadback({
      scratch, cgroup: read(`/proc/${jobPid}/cgroup`), mountinfo: read(`/proc/${jobPid}/mountinfo`), hostId,
    });
    const finalLimits = verifyJobResourceLimits(resourceAfter, directory, readGroup);
    if (Object.keys(limits).some((key) => limits[key] !== finalLimits[key])) throw new Error("The fixture kernel caps changed during the test");
    const delta = verifyKernelStop(before, after, grandchildStatus);
    writeFileSync(join(scratch, "collected"), "", { mode: 0o600, flag: "wx" });
    const terminal = await until(() => exit);
    const exitFileCode = readExitFile(exitPath);
    const wrapperExitCode = verifyFixtureStop(terminal, exitFileCode);
    const registryClassification = observeJobClassification(registry.get(jobId), jobId, exitFileCode);
    if (registryClassification.status !== "killed" || registryClassification.killedBy !== "limit"
        || registryClassification.reason !== JOB_MEMORY_LIMIT_REASON || registryClassification.signal !== "SIGKILL") {
      throw new Error("The registry did not classify the observed job-local memory kill");
    }
    const reopened = fixtureJobRegistry(scratch, () => { throw new Error("The reopened fixture must not start work"); });
    try {
      const persistedJob = reopened.get(jobId);
      const persisted = observeJobClassification(persistedJob, jobId, exitFileCode);
      if (JSON.stringify(persisted) !== JSON.stringify(registryClassification)) {
        throw new Error("The job-local memory classification did not survive reopening the registry");
      }
      if (jobExitChip(persistedJob) !== "Memory limit reached"
        || !jobStatusLine(persistedJob, Date.now()).includes("stopped by: memory limit")) {
        throw new Error("The reopened job does not display its memory limit stop");
      }
    } finally { reopened.dispose(); }
    await until(() => existsSync(directory) ? undefined : true, { allowTerminal: true });
    complete = true;
    return {
      kind: "isolated-job-cgroup", unit, runtimeLimitSeconds: RUNTIME_LIMIT_SECONDS, limits, before, after, delta,
      fixtureStop: { evidence: "local cgroup OOM kill", wrapperExitCode, grandchildSignal: registryClassification.signal },
      registryClassification, registryClassificationPersisted: true,
      resourceReadback: { fixtureJobBefore: resourceBefore, fixtureJobAfter: resourceAfter, supervisor: supervisorReadback },
      supervisor: { pid: process.pid, outsideJobCgroup: true, survived: true },
      unitCollected: true, productionJobEnforcementVerified: false,
    };
  } catch (error) {
    const detail = log && existsSync(log) ? read(log).slice(-1200) : "";
    throw new Error(detail ? `${error.message}\nFixture job: ${detail}` : error.message, { cause: error });
  } finally {
    try {
      if (!complete && child) {
        spawnSync("/usr/bin/systemctl", ["--user", "stop", unit], { env, stdio: "ignore", timeout: 2_500, killSignal: "SIGKILL" });
        if (!exit && jobId) await registry.kill(jobId, "system");
        else if (!exit) child.kill();
      }
    } finally {
      registry?.dispose();
      rmSync(scratch, { recursive: true, force: true });
    }
  }
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  if (args.length === 0 || (args.length === 1 && args[0] === "--help")) {
    console.log(USAGE);
  } else if (args.length !== 1 || args[0] !== EXERCISE) {
    console.error(USAGE);
    process.exitCode = 2;
  } else {
    const abort = new AbortController();
    const stop = () => abort.abort(new Error("Interrupted fixture"));
    process.on("SIGINT", stop);
    process.on("SIGTERM", stop);
    try {
      console.log(JSON.stringify(await exercise(abort.signal), null, 2));
    } catch (error) {
      console.error(String(error));
      process.exitCode = 1;
    } finally {
      process.removeListener("SIGINT", stop);
      process.removeListener("SIGTERM", stop);
    }
  }
}
