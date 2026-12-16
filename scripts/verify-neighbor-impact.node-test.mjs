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

test("a missed second, latency regression, OOM or inactive fixture cannot pass", () => {
  const phase = count => ({
    count, durationMs: count * 1000, failed: 0, p95Ms: 2, maxLagMs: 4,
    before: { health: { oomKills: 0 }, load: { throttledUsec: 0, oomKills: 0 } },
    after: { health: { oomKills: 0 }, load: { throttledUsec: 90, oomKills: 0 } },
  });
  const result = changes => verdict(phase(60), { ...phase(600), ...changes }, phase(30)).withinBaseline;
  assert.equal(result({}), true);
  for (const bad of [{ count: 599 }, { failed: 1 }, { p95Ms: 2.001 }, { maxLagMs: 1001 }, { durationMs: 2000 },
    { after: { load: { throttledUsec: 90, oomKills: 1 } } }, { after: { load: { throttledUsec: 0, oomKills: 0 } } }]) {
    assert.equal(result(bad), false);
  }
});
