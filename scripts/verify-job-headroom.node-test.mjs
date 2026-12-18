import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { parseJobProcessStat, readExitFile, spawnJobProcess } from "../server/jobs/runner.ts";
import { FIXTURE_WORKLOAD, fixtureCgroup, fixtureJobRegistry, observeJobClassification, observeResourceReadback, parseUnitIdentity, readCounters, validateLimits, verifyFixtureStop, verifyJobResourceLimits, verifyKernelStop } from "./verify-job-headroom.mjs";

const limits = { "cpu.max": "10000 100000", "memory.max": "100663296", "memory.swap.max": "0", "pids.max": "8" };

test("requires all four exact hard kernel limits before the fixture can run", () => {
  assert.doesNotThrow(() => validateLimits(limits));
  for (const [file, value] of [
    ["cpu.max", "max 100000"], ["cpu.max", "20000 100000"], ["cpu.max", "0 0"], ["cpu.max", "9007199254740992 100000"],
    ["memory.max", "max"], ["memory.max", "101711872"], ["memory.swap.max", "1"], ["pids.max", "max"], ["pids.max", "9"],
    ["memory.max", 100663296], ["pids.max", ["8"]], ["cpu.max", ["10000 100000"]],
  ]) {
    assert.throws(() => validateLimits({ ...limits, [file]: value }), /kernel number|quota|fixed limits/);
  }
  for (const file of Object.keys(limits)) {
    assert.throws(() => validateLimits({ ...limits, [file]: null }), /kernel number|quota/);
  }
});

test("requires the generated job cgroup and places the supervisor outside it", () => {
  const unit = "botfleet-job-headroom-12345678-1234-1234-1234-123456789012.service";
  const unified = "29 24 0:26 / /sys/fs/cgroup rw - cgroup2 cgroup rw";
  const job = `0::/user.slice/${unit}`;
  const supervisor = "0::/user.slice/outer.scope";
  assert.equal(fixtureCgroup(job, unified, supervisor, unit), `/sys/fs/cgroup/user.slice/${unit}`);
  assert.throws(() => fixtureCgroup(job, unified, job, unit), /outside/);
  assert.throws(() => fixtureCgroup(job, unified, `${job}/nested.scope`, unit), /outside/);
  assert.throws(() => fixtureCgroup(job, unified, "3:memory:/outer.scope", unit), /outside/);
  assert.throws(() => fixtureCgroup(job, unified.replace("cgroup2", "cgroup"), supervisor, unit), /outside/);
  assert.throws(() => fixtureCgroup("0::/botfleet-server.service", unified, supervisor, "botfleet-server.service"), /outside/);
  assert.throws(() => fixtureCgroup(`0::/user.slice/../${unit}`, unified, supervisor, unit), /outside/);
});

test("uses the cgroup's actual counter fields and refuses missing or ambiguous readings", () => {
  const files = {
    "cpu.stat": "usage_usec 1250\nnr_periods 10\nnr_throttled 6\nthrottled_usec 875\n",
    "memory.events": "low 0\noom 1\noom_kill 1\noom_group_kill 0\n",
    "memory.events.local": "max 9\noom 1\noom_kill 1\n",
  };
  assert.deepEqual(readCounters((path) => files[path]), {
    throttledPeriods: 6, throttledMicroseconds: 875, oomKills: 1, localOomKills: 1, localOomEvents: 1, localMemoryMaxEvents: 9,
  });
  assert.throws(() => readCounters((path) => path === "memory.events.local" ? "oom 1\n" : files[path]), /oom_kill/);
  assert.throws(() => readCounters((path) => path === "cpu.stat" ? `${files[path]}nr_throttled 6\n` : files[path]), /ambiguous/);
  assert.throws(() => readCounters((path) => path === "cpu.stat" ? "nr_throttled 1\nthrottled_usec -1\n" : files[path]), /invalid kernel number/);
});

test("requires one attributable local OOM kill, a killed grandchild and measured CPU throttle", () => {
  const before = { throttledPeriods: 2, throttledMicroseconds: 200, oomKills: 0, localOomKills: 0, localOomEvents: 0, localMemoryMaxEvents: 0 };
  const after = { throttledPeriods: 7, throttledMicroseconds: 670, oomKills: 1, localOomKills: 1, localOomEvents: 1, localMemoryMaxEvents: 4 };
  assert.deepEqual(verifyKernelStop(before, after, -9), {
    throttledPeriods: 5, throttledMicroseconds: 470, oomKills: 1, localOomKills: 1, localOomEvents: 1, localMemoryMaxEvents: 4,
  });
  assert.throws(() => verifyKernelStop(before, after, 137), /attributable/);
  assert.throws(() => verifyKernelStop(before, { ...after, oomKills: 2 }, -9), /attributable/);
  assert.throws(() => verifyKernelStop(before, { ...after, localOomKills: 0 }, -9), /attributable/);
  assert.throws(() => verifyKernelStop(before, { ...after, localOomEvents: 0 }, -9), /attributable/);
  assert.throws(() => verifyKernelStop(before, { ...after, localMemoryMaxEvents: 0 }, -9), /attributable/);
  assert.throws(() => verifyKernelStop({ ...before, oomKills: 1 }, { ...after, oomKills: 2 }, -9), /attributable/);
  assert.throws(() => verifyKernelStop(before, { ...after, throttledPeriods: before.throttledPeriods }, -9), /CPU throttling/);
  assert.throws(() => verifyKernelStop(before, { ...after, throttledMicroseconds: 199 }, -9), /CPU throttling/);
});

test("the CLI prints usage by default and rejects additional arguments", () => {
  const script = fileURLToPath(new URL("./verify-job-headroom.mjs", import.meta.url));
  for (const args of [[], ["--help"], ["--exercise-isolated-job", "/arbitrary"], ["--other"]]) {
    const result = spawnSync(process.execPath, [script, ...args], { encoding: "utf8", timeout: 5000 });
    const want = args.length === 0 || args[0] === "--help" ? 0 : 2;
    assert.equal(result.status, want);
    assert.match(want === 0 ? result.stdout : result.stderr, /Usage:.*--exercise-isolated-job/);
  }
});

test("the matching fixture sentinel verifies only the wrapper exit code", () => {
  assert.equal(verifyFixtureStop({ code: 42, signal: null }, 42), 42);
  assert.throws(() => verifyFixtureStop({ code: 42, signal: null }, null), /fixture's memory-stop status/);
  assert.throws(() => verifyFixtureStop({ code: null, signal: "SIGKILL" }, 42), /fixture's memory-stop status/);
});

test("parses the exact manager invocation and kernel wait status", () => {
  const controlGroup = "/user.slice/fixture.service";
  const invocationId = "1234567890abcdef1234567890abcdef";
  const unit = `InvocationID=${invocationId}\nControlGroup=${controlGroup}\nMainPID=51\n`;
  assert.deepEqual(parseUnitIdentity(unit), { mainPid: 51, controlGroup, invocationId });
  assert.throws(() => parseUnitIdentity(unit.replace("MainPID=51", "MainPID=0")));
  assert.throws(() => parseUnitIdentity(unit.replace(`ControlGroup=${controlGroup}`, "MainPID=51")));
  assert.throws(() => parseUnitIdentity(unit.replace(invocationId, "")));

  const fields = Array(50).fill("0");
  fields[0] = "Z";
  fields[1] = "51";
  fields[19] = "9007199254740993";
  fields[49] = "9";
  const format = (tail) => `52 (worker ) with spaces) ${tail.join(" ")}\n`;
  assert.deepEqual(parseJobProcessStat(format(fields), 52), {
    state: "Z", parentPid: 51, start: "9007199254740993", waitStatus: 9,
  });
  fields[49] = "35072";
  assert.equal(parseJobProcessStat(format(fields), 52).waitStatus, 35072);
  assert.throws(() => parseJobProcessStat(format(fields), 53), /process record/);
  assert.throws(() => parseJobProcessStat(format(fields.slice(0, -1)), 52), /process field/);
});

test("the actual wrapper and registry do not infer a job-local OOM from exit 42 or 137", { skip: process.platform === "win32" }, async (t) => {
  const scratch = mkdtempSync(join(tmpdir(), "bf-headroom-classification-"));
  const registry = fixtureJobRegistry(scratch, (spec) => spawnJobProcess({ ...spec,
    env: { PATH: "/usr/bin:/bin" }, shell: "/bin/sh" }));
  t.after(async () => {
    for (const job of registry.running()) await registry.kill(job.id, "system");
    registry.dispose();
    rmSync(scratch, { recursive: true, force: true });
  });
  for (const [status, signal] of [[42, null], [137, "SIGKILL"]]) {
    const started = registry.start({ botId: "fixture-bot", threadId: "fixture-thread", cwd: scratch,
      command: `exit ${status}`, onComplete: "none" });
    assert.equal(started.ok, true);
    const jobId = started.job.id;
    await registry.waitForEnd(jobId, 3_000);
    const exitFileCode = readExitFile(join(scratch, "jobs", `${jobId}.exit`));
    assert.equal(exitFileCode, status);
    const row = registry.get(jobId);
    assert.deepEqual(observeJobClassification(row, jobId, exitFileCode), {
      jobId, status: "failed", exitCode: status, signal, reason: null, killedBy: null,
    });
    assert.throws(() => observeJobClassification(row, "different-job", exitFileCode), /exact job/);
    assert.throws(() => observeJobClassification(row, jobId, null), /exit file/);
  }
});

test("a failed dedicated observation preserves generic results, an active sibling and owner Stop", { skip: process.platform !== "linux" }, async (t) => {
  const scratch = mkdtempSync(join(tmpdir(), "bf-headroom-unobserved-"));
  const registry = fixtureJobRegistry(scratch, (spec) => {
    const spawned = spawnJobProcess({ ...spec, env: { PATH: "/usr/bin:/bin" }, shell: "/bin/sh" }, {
      name: "unavailable.service",
      inspect: () => { throw new Error("This launcher has no dedicated unit"); },
    });
    assert.ok(spawned.ok);
    assert.ok(spawned.memoryObservation);
    assert.equal(spawned.memoryObservation.captureBaseline(), undefined);
    assert.equal(spawned.memoryObservation.captureWorkloadStop(), undefined);
    return spawned;
  });
  t.after(async () => {
    for (const job of registry.running()) await registry.kill(job.id, "system");
    registry.dispose();
    rmSync(scratch, { recursive: true, force: true });
  });
  const start = (botId, command) => {
    const result = registry.start({ botId, threadId: "fixture-thread", cwd: scratch, command, onComplete: "none" });
    assert.ok(result.ok);
    return result.job.id;
  };
  const sibling = start("sibling", "exec sleep 10");
  const failed = start("allocator", "exit 42");
  await registry.waitForEnd(failed, 3_000);
  assert.equal(registry.get(failed).status, "failed");
  assert.equal(registry.get(failed).killedBy ?? null, null);
  assert.equal(registry.get(sibling).status, "running");

  const completed = start("allocator", "exit 0");
  await registry.waitForEnd(completed, 3_000);
  assert.equal(registry.get(completed).status, "completed");
  const stopped = await registry.kill(sibling, "owner", "Fixture owner stop");
  assert.ok(stopped.ok);
  assert.equal(stopped.job.status, "killed");
  assert.equal(stopped.job.killedBy, "owner");
  assert.equal(stopped.job.reason, "Fixture owner stop");

  const reopened = fixtureJobRegistry(scratch, () => { throw new Error("Unexpected restart"); });
  try {
    for (const id of [failed, completed, sibling]) assert.deepEqual(reopened.get(id), registry.get(id));
  } finally { reopened.dispose(); }
});

test("the production owner responder reports its selected cgroup and rejects companion access", () => {
  const scope = "/user.slice/fixture.service";
  const directory = `/sys/fs/cgroup${scope}`;
  const readGroup = (name) => limits[name];
  const view = observeResourceReadback({
    scratch: "/unused", hostId: "server:fixture", cgroup: `0::${scope}`,
    mountinfo: "29 24 0:26 / /sys/fs/cgroup rw - cgroup2 cgroup rw",
    readText: (path) => path.startsWith(`${directory}/`) ? readGroup(path.slice(directory.length + 1)) : undefined,
  });
  assert.equal(view.ownerStatus, 200);
  assert.equal(view.companionStatus, 403);
  assert.match(view.enforcement.memory.mechanism, /whole server/);
  assert.deepEqual(verifyJobResourceLimits(view, directory, readGroup), limits);
  assert.throws(() => verifyJobResourceLimits(view, "/sys/fs/cgroup/other.service", readGroup), /different cgroup/);
  assert.throws(() => verifyJobResourceLimits(view, directory,
    (name) => name === "memory.max" ? "max" : readGroup(name)), /kernel caps/);
});

test("the embedded workload compiles without executing it", { skip: !existsSync("/usr/bin/python3") }, () => {
  const result = spawnSync("/usr/bin/python3", ["-I", "-S", "-c", "import sys; compile(sys.stdin.read(), '<fixture>', 'exec')"], {
    input: FIXTURE_WORKLOAD, encoding: "utf8", timeout: 5000,
  });
  assert.equal(result.status, 0, result.stderr);
});
