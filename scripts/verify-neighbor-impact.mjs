// Opt-in Linux field measurement. Every service is a transient user unit.
// The observer uses only a separate loopback health fixture, never a live app.
import { execFileSync, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, get } from "node:http";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { setTimeout as sleep } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(import.meta.url);
const MiB = 1024 * 1024;
const prefix = "botfleet-fixture-";
const servicePattern = /^botfleet-fixture-(health|load)-[0-9a-f-]{36}\.service$/;
const minuteSeconds = 60;
const loadSeconds = 600;
const read = (root, field) => readFileSync(join(root, field), "utf8").trim();

export function verifyEnvelope(role, unit, group, files) {
  const match = unit.match(servicePattern);
  if (!match || match[1] !== role || !group.endsWith("/" + unit) || group.includes("..")) {
    throw new Error("Unverified fixture identity");
  }
  const [quota, period, extra] = files.cpu.split(/\s+/);
  const fraction = role === "load" ? 0.1 : 0.5;
  if (extra || !/^\d+$/.test(quota) || !/^\d+$/.test(period) || Number(period) !== 100000 ||
      Number(quota) !== fraction * Number(period) || files.memory !== String(96 * MiB) ||
      files.swap !== "0" || files.tasks !== "32") {
    throw new Error("Refusing to run without the exact kernel limits");
  }
}

function counter(root, file, field) {
  const row = read(root, file).split("\n").find(line => line.startsWith(field + " "));
  const value = Number(row?.split(" ")[1]);
  if (!Number.isSafeInteger(value) || value < 0) throw new Error("Missing kernel counter " + field);
  return value;
}

function counters(root) {
  return {
    throttledUsec: counter(root, "cpu.stat", "throttled_usec"),
    oomKills: counter(root, "memory.events", "oom_kill"),
  };
}

async function worker(role, unit) {
  const group = readFileSync("/proc/self/cgroup", "utf8").trim().split("0::")[1];
  if (!group || !group.startsWith("/") || group.includes("..")) throw new Error("Missing cgroup v2");
  const root = join("/sys/fs/cgroup", group);
  const limits = {
    cpu: read(root, "cpu.max"), memory: read(root, "memory.max"),
    swap: read(root, "memory.swap.max"), tasks: read(root, "pids.max"),
  };
  verifyEnvelope(role, unit, group, limits);
  const report = { role, unit, group, limits, initial: counters(root) };
  if (role === "health") {
    const server = createServer((req, res) => {
      if (req.method !== "GET" || req.url !== "/health") {
        res.writeHead(404).end();
        return;
      }
      res.writeHead(200, { "content-type": "text/plain", "cache-control": "no-store" }).end("ok");
    });
    server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ ...report, port: server.address().port })));
    return;
  }
  console.log(JSON.stringify(report));
  // One bounded CPU-only job under 10% of one core. No memory pressure.
  const deadline = performance.now() + 610_000;
  let value = 0;
  while (performance.now() < deadline) {
    for (let n = 0; n < 10000; n++) value = (value + Math.sqrt(n)) % 997;
  }
  process.exitCode = Number.isFinite(value) ? 0 : 1;
}

function probe(port, signal) {
  const started = performance.now();
  return new Promise((resolveProbe) => {
    const timer = setTimeout(() => req.destroy(new Error("Health deadline expired")), 900);
    const finish = ok => {
      clearTimeout(timer);
      resolveProbe(ok ? performance.now() - started : null);
    };
    const req = get({ host: "127.0.0.1", port, path: "/health", agent: false, signal }, res => {
      let body = "";
      res.setEncoding("utf8");
      res.on("data", chunk => { if (body.length < 3) body += chunk; });
      res.on("error", () => finish(false));
      res.on("end", () => finish(res.statusCode === 200 && body === "ok"));
    });
    req.on("error", () => finish(false));
  });
}

export function summarize(rows) {
  const times = rows.map(r => r.ms).filter(ms => Number.isFinite(ms) && ms >= 0).sort((a, b) => a - b);
  return {
    count: rows.length, failed: rows.length - times.length,
    p95Ms: times[Math.ceil(times.length * 0.95) - 1] ?? null,
    maxLagMs: Math.max(0, ...rows.map(r => r.lagMs)),
  };
}

async function observe(health, load, seconds, signal) {
  signal.throwIfAborted();
  const beginning = performance.now();
  const start = Date.now();
  const samples = [];
  const snapshot = () => ({ health: counters(health.root), ...(load && { load: counters(load.root) }) });
  const before = snapshot();
  const minuteBoundaries = load ? [{ second: 0, ...before }] : [];
  for (let i = 0; i < seconds; i++) {
    const target = beginning + i * 1000;
    await sleep(Math.max(0, target - performance.now()), undefined, { signal });
    if (load && i > 0 && i % minuteSeconds === 0) minuteBoundaries.push({ second: i, ...snapshot() });
    const lagMs = performance.now() - target;
    samples.push({ second: i, lagMs, ms: await probe(health.port, signal) });
  }
  await sleep(Math.max(0, beginning + seconds * 1000 - performance.now()), undefined, { signal });
  const after = snapshot();
  if (load) minuteBoundaries.push({ second: seconds, ...after });
  return { start, durationMs: performance.now() - beginning, before, after, minuteBoundaries, samples, ...summarize(samples) };
}

async function launch(role, directory, units, signal) {
  signal.throwIfAborted();
  const unit = prefix + role + "-" + randomUUID() + ".service";
  const proc = spawn("/usr/bin/systemd-run", [
    "--user", "--pipe", "--collect", "--wait", "--quiet", "--unit=" + unit,
    "--property=RuntimeMaxSec=" + (role === "load" ? "625s" : "800s"),
    "--property=TimeoutStopSec=2s", "--property=KillMode=control-group",
    "--property=MemoryMax=96M", "--property=MemorySwapMax=0", "--property=TasksMax=32",
    "--property=CPUQuota=" + (role === "load" ? "10%" : "50%"),
    "--property=NoNewPrivileges=yes", "--working-directory=" + directory,
    "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", process.execPath, script, "--worker", role, unit,
  ], { stdio: ["ignore", "pipe", "inherit"] });
  units.add(unit);
  const lines = createInterface({ input: proc.stdout });
  const first = await new Promise((resolveFirst, rejectFirst) => {
    const finish = () => {
      clearTimeout(timeout);
      signal.removeEventListener("abort", abort);
    };
    const fail = error => {
      finish();
      rejectFirst(error);
    };
    const abort = () => {
      proc.kill();
      fail(signal.reason);
    };
    const timeout = setTimeout(() => {
      proc.kill();
      fail(new Error("Worker launch deadline expired"));
    }, 12000);
    proc.once("error", fail);
    proc.once("exit", () => fail(new Error("Worker exited before verification")));
    lines.once("line", line => { finish(); resolveFirst(line); });
    signal.addEventListener("abort", abort, { once: true });
  }).finally(() => lines.close());
  signal.throwIfAborted();
  const data = JSON.parse(first);
  if (data.unit !== unit || data.role !== role || (role === "health" &&
      (!Number.isInteger(data.port) || data.port < 1024 || data.port > 65535))) throw new Error("Invalid worker report");
  verifyEnvelope(role, unit, data.group, data.limits);
  return { ...data, root: join("/sys/fs/cgroup", data.group) };
}

function stop(unit, units) {
  if (!units.has(unit) || !servicePattern.test(unit)) throw new Error("Unknown unit");
  execFileSync("/usr/bin/systemctl", ["--user", "stop", unit], { timeout: 10000, stdio: "ignore" });
  units.delete(unit);
}

export function verdict(before, during, after) {
  const phases = [before, during, after];
  const coverage = phases.every((r, i) => r?.count === [60, loadSeconds, 30][i] && r.failed === 0 &&
    Number.isFinite(r.maxLagMs) && r.maxLagMs >= 0 && r.maxLagMs < 1000 &&
    Number.isFinite(r.durationMs) && r.durationMs >= r.count * 1000 - 5 &&
    Number.isFinite(r.p95Ms) && r.p95Ms >= 0);
  const boundaries = during?.minuteBoundaries;
  const validCounter = value => Number.isSafeInteger(value) && value >= 0;
  const completeMinutes = Array.isArray(boundaries) && boundaries.length === loadSeconds / minuteSeconds + 1 &&
    Array.from(boundaries).every((point, index) => point?.second === index * minuteSeconds && validCounter(point.load?.throttledUsec)) &&
    boundaries[0].load.throttledUsec === during.before?.load?.throttledUsec &&
    boundaries.at(-1).load.throttledUsec === during.after?.load?.throttledUsec;
  const minuteThrottleUsec = completeMinutes
    ? boundaries.slice(1).map((point, index) => point.load.throttledUsec - boundaries[index].load.throttledUsec)
    : [];
  const busy = completeMinutes && minuteThrottleUsec.every(delta => delta > 0);
  const healthKills = [...phases.flatMap(r => [r?.before, r?.after]), ...(completeMinutes ? boundaries : [])]
    .map(point => point?.health?.oomKills);
  const loadKills = [during?.before, ...(completeMinutes ? boundaries : []), during?.after].map(point => point?.load?.oomKills);
  const noKills = [...healthKills, ...loadKills].every(value => value === 0);
  return {
    coverage, busy, noKills, minuteThrottleUsec,
    withinBaseline: coverage && busy && noKills && during.p95Ms <= before.p95Ms,
    recoveryWithinBaseline: coverage && noKills && after.p95Ms <= before.p95Ms,
  };
}

async function measure(output, signal) {
  signal.throwIfAborted();
  if (process.platform !== "linux" || process.getuid() === 0) throw new Error("Use an unprivileged Linux user manager");
  const directory = resolve(output);
  mkdirSync(directory, { mode: 0o700 });
  const units = new Set();
  const report = {
    source: execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf8" }).trim(),
    target: "Independent loopback HTTP fixture in a separate capped user unit",
    scope: "Isolated units only. No live service or placement setting changed.",
  };
  const save = () => writeFileSync(join(directory, "neighbor-impact.json"), JSON.stringify(report, null, 2) + "\n", {
    mode: 0o600, flag: "wx",
  });
  try {
    const health = await launch("health", directory, units, signal);
    report.health = health;
    report.baseline = await observe(health, null, 60, signal);
    if (report.baseline.failed) throw new Error("Baseline unhealthy");
    const load = await launch("load", directory, units, signal);
    report.load = load;
    report.during = await observe(health, load, loadSeconds, signal);
    stop(load.unit, units);
    report.recovery = await observe(health, null, 30, signal);
    report.verdict = verdict(report.baseline, report.during, report.recovery);
  } finally {
    for (const unit of units) {
      try { stop(unit, units); } catch { process.exitCode = 1; }
    }
    report.cleanup = { confirmedStopped: units.size === 0 };
    report.interrupted = signal.aborted;
    report.passed = !report.interrupted && report.cleanup.confirmedStopped &&
      Boolean(report.verdict?.withinBaseline && report.verdict.recoveryWithinBaseline);
    save();
  }
  console.log(JSON.stringify({ passed: report.passed, verdict: report.verdict,
    p95Ms: [report.baseline.p95Ms, report.during.p95Ms, report.recovery.p95Ms] }));
  if (!report.passed) process.exitCode = 1;
}

if (process.argv[1] && realpathSync(process.argv[1]) === script) {
  const [, , verb, argument, unit] = process.argv;
  if (verb === "--worker" && unit) await worker(argument, unit);
  else if (verb === "--run" && argument && process.argv.length === 4) {
    const controller = new AbortController();
    const interrupt = () => controller.abort(new Error("Neighbor fixture interrupted"));
    process.on("SIGINT", interrupt);
    process.on("SIGTERM", interrupt);
    try { await measure(argument, controller.signal); }
    finally {
      process.removeListener("SIGINT", interrupt);
      process.removeListener("SIGTERM", interrupt);
    }
  }
  else throw new Error("Usage: node scripts/verify-neighbor-impact.mjs --run NEW_PRIVATE_DIRECTORY");
}
