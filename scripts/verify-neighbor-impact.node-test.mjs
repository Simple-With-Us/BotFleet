import test from "node:test";
import assert from "node:assert/strict";
import { summarize, verdict, verifyEnvelope } from "./verify-neighbor-impact.mjs";

const unit = "botfleet-fixture-load-bd030496-b3b7-4547-bfce-92961c40243b.service";
const group = "/user.slice/fixture/" + unit;
const limits = { cpu: "10000 100000", memory: "100663296", tasks: "32", swap: "0" };

test("only the exact restricted transient unit can begin work", () => {
  verifyEnvelope("load", unit, group, limits);
  for (const mismatch of [{ cpu: "max 100000" }, { cpu: "100000 100000" }, { swap: "max" },
    { memory: "max" }, { memory: "100663297" }, { tasks: "33" }]) {
    assert.throws(() => verifyEnvelope("load", unit, group, { ...limits, ...mismatch }));
  }
  assert.throws(() => verifyEnvelope("load", unit, "/user.slice/other.service", limits));
  assert.throws(() => verifyEnvelope("health", unit, group, limits));
});

test("nearest-rank p95 and failed requests are separate", () => {
  const samples = Array.from({ length: 20 }, (_, i) => ({ lagMs: i, ms: i + 1 }));
  samples.push({ lagMs: 30, ms: null });
  assert.deepEqual(summarize(samples), { count: 21, failed: 1, p95Ms: 19, maxLagMs: 30 });
});

const snapshot = (throttledUsec = 0, oomKills = 0) => ({
  health: { oomKills }, load: { throttledUsec, oomKills: 0 },
});
const phase = count => ({
  count, durationMs: count * 1000, failed: 0, p95Ms: 2, maxLagMs: 4,
  before: snapshot(), after: snapshot(count === 600 ? 100 : 0),
  ...(count === 600 && {
    minuteBoundaries: Array.from({ length: 11 }, (_, i) => ({ second: i * 60, ...snapshot(i * 10) })),
  }),
});

test("a missed second, latency regression, OOM or malformed summary cannot pass", () => {
  const result = changes => verdict(phase(60), { ...phase(600), ...changes }, phase(30));
  assert.equal(result({}).withinBaseline, true);
  assert.deepEqual(result({}).minuteThrottleUsec, Array(10).fill(10));
  for (const bad of [{ count: 599 }, { failed: 1 }, { p95Ms: 2.001 }, { maxLagMs: 1001 }, { durationMs: 2000 },
    { p95Ms: Number.NaN }, { p95Ms: -1 }, { maxLagMs: -1 },
    { after: { ...snapshot(100), load: { throttledUsec: 100, oomKills: 1 } } }]) {
    assert.equal(result(bad).withinBaseline, false);
  }
  assert.equal(verdict(phase(60), undefined, phase(30)).withinBaseline, false);
});

test("throttle activity must advance in every minute with complete, matching boundaries", () => {
  const during = phase(600);
  const result = minuteBoundaries => verdict(phase(60), { ...during, minuteBoundaries }, phase(30));
  const firstMinuteOnly = during.minuteBoundaries.map((point, index) => ({ ...point, ...snapshot(index > 0 ? 100 : 0) }));
  assert.equal(result(firstMinuteOnly).busy, false);
  assert.equal(result(firstMinuteOnly).withinBaseline, false);
  assert.equal(result(during.minuteBoundaries.slice(0, -1)).withinBaseline, false);
  assert.equal(result(during.minuteBoundaries.with(1, { second: 59, ...snapshot(10) })).withinBaseline, false);
  assert.equal(result(during.minuteBoundaries.with(5, { second: 300, ...snapshot(101) })).withinBaseline, false);
  assert.equal(result(during.minuteBoundaries.with(10, { second: 600, ...snapshot(101) })).withinBaseline, false);
});

test("recovery latency and intermediate health OOM counters cannot be hidden by green endpoints", () => {
  const during = phase(600);
  const slowRecovery = verdict(phase(60), during, { ...phase(30), p95Ms: 3 });
  assert.equal(slowRecovery.withinBaseline, true);
  assert.equal(slowRecovery.recoveryWithinBaseline, false);
  const withKill = { ...during, minuteBoundaries: during.minuteBoundaries.with(1, { second: 60, ...snapshot(10, 1) }) };
  const result = verdict(phase(60), withKill, phase(30));
  assert.equal(result.noKills, false);
  assert.equal(result.withinBaseline, false);
  assert.equal(result.recoveryWithinBaseline, false);
  const dirtyBaseline = verdict({ ...phase(60), before: snapshot(0, 1) }, during, phase(30));
  assert.equal(dirtyBaseline.noKills, false);
});
