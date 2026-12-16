import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { FIXTURE_WORKLOAD, fixtureCgroup, readCounters, validateLimits, verifyFixtureStop, verifyKernelStop } from "./verify-job-headroom.mjs";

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

test("the matching fixture sentinel proves the wrapper exit without assigning a registry status", () => {
  assert.deepEqual(verifyFixtureStop({ code: 42, signal: null }, 42), {
    evidence: "local cgroup OOM kill", wrapperExitCode: 42, grandchildSignal: "SIGKILL",
  });
  assert.throws(() => verifyFixtureStop({ code: 42, signal: null }, null), /fixture's memory-stop status/);
  assert.throws(() => verifyFixtureStop({ code: null, signal: "SIGKILL" }, 42), /fixture's memory-stop status/);
});

test("the embedded workload compiles without executing it", { skip: !existsSync("/usr/bin/python3") }, () => {
  const result = spawnSync("/usr/bin/python3", ["-I", "-S", "-c", "import sys; compile(sys.stdin.read(), '<fixture>', 'exec')"], {
    input: FIXTURE_WORKLOAD, encoding: "utf8", timeout: 5000,
  });
  assert.equal(result.status, 0, result.stderr);
});
