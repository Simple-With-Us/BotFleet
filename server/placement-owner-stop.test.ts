import { mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { PLACEMENT_WIRE_VERSION, type CapacitySample, type HostId } from "../shared/placement.ts";
import { PlacementLeaseService } from "./placement-leases.ts";
import { PlacementPayloadSpool } from "./placement-payloads.ts";
import { openPlacementStore, placementFingerprint, PlacementStoreError } from "./placement-store.ts";

const serverId: HostId = "server:11111111-1111-4111-8111-111111111111";
const macId: HostId = "mac:22222222-2222-4222-8222-222222222222";
const controller = { controllerId: serverId, epoch: 0 };
const fence = { ...controller, version: PLACEMENT_WIRE_VERSION };
const sample: CapacitySample = {
  at: 0, cores: null, loadPerCore: null, ramTotalBytes: null, ramAvailableBytes: null,
  memoryPressure: null, memoryAvailablePercent: null, swapTotalBytes: null, swapUsedBytes: null,
  diskTotalBytes: null, diskFreeBytes: null, inodesTotal: null, inodesFree: null, dataVolume: null, rootDiskFreeBytes: null,
};
const enqueue = {
  ...fence, jobId: "job-1", botId: "bot-1", threadId: "thread-1", command: "printf fixture", cwd: "/fixture", timeoutMs: 60_000,
};
const stop = { ...fence, jobId: enqueue.jobId, botId: enqueue.botId, threadId: enqueue.threadId, reason: "Stopped by owner" };
const killed = { status: "killed", exitCode: null, signal: null, endedAt: 1000, reason: stop.reason } as const;
const cleanup: Array<() => void> = [];
afterEach(() => { for (const close of cleanup.splice(0).reverse()) close(); });

function fixture() {
  const dir = mkdtempSync(join(tmpdir(), "bf-placement-owner-stop-"));
  cleanup.push(() => { rmSync(dir, { recursive: true, force: true }); });
  const payloadDir = join(dir, "placement-payloads", "pending-commands");
  function open(hostId: HostId = serverId) {
    const store = openPlacementStore(dir, serverId);
    cleanup.push(() => { store.close(); });
    const service = new PlacementLeaseService({
      hostId, controller, store, payloads: new PlacementPayloadSpool(dir), now: () => 1000,
    });
    function heartbeat(leases: string[] = []) {
      return service.heartbeat({ ...fence, hostId: macId, admission: { admit: true }, sample, leases });
    }
    function ready() {
      expect(service.register({ ...fence, hostId: macId, role: "worker", capabilities: ["shell"], sample }))
        .toMatchObject({ reply: { accepted: true } });
      expect(heartbeat()).toMatchObject({ ok: true });
    }
    return { store, service, heartbeat, ready };
  }
  return { open, payloadDir };
}

describe("owner stop in the placement lease service", () => {
  it("kills a queued job durably, clears its payload, and keeps its dedupe record on reopen", () => {
    const f = fixture();
    const current = f.open();
    expect(current.service.enqueue(enqueue)).toMatchObject({ reply: { accepted: true, status: "queued" } });
    const original = current.store.read().jobs[0];
    const published = readdirSync(f.payloadDir);
    expect(published).toHaveLength(1);
    expect(current.service.stopOwnedJob(stop)).toEqual({ ok: true, reply: { accepted: true, ...controller } });
    expect(current.store.read()).toMatchObject({
      jobs: [{ fingerprint: original?.fingerprint, status: "killed", stopReason: stop.reason, report: killed }],
      leases: [], pendingStops: [],
    });
    expect(readdirSync(f.payloadDir)).toEqual([]);
    current.store.close();

    const reopened = f.open();
    expect(reopened.service.job(enqueue.jobId)).toMatchObject({ command: "", status: "killed", report: killed });
    expect(readdirSync(f.payloadDir)).toEqual([]);
    reopened.ready();
    expect(reopened.service.assign({ ...fence, hostId: macId })).toMatchObject({ reply: { accepted: false } });
    expect(reopened.service.claim({ ...fence, hostId: macId, jobId: enqueue.jobId })).toMatchObject({ reply: { accepted: false } });
    expect(reopened.service.enqueue(enqueue)).toMatchObject({ reply: { accepted: true, duplicate: true, status: "killed" } });
    expect(reopened.service.stopOwnedJob(stop)).toMatchObject({ reply: { accepted: false, reason: expect.stringContaining("already killed") } });
    expect(() => reopened.store.transaction((state) => {
      const report = state.jobs[0]?.report;
      if (!report) throw new Error("fixture did not persist its terminal report");
      report.endedAt += 1;
    })).toThrow(PlacementStoreError);
  });

  it("keeps a leased job active and preserves the original pending stop until its worker reports", () => {
    const f = fixture();
    const current = f.open();
    expect(current.service.enqueue(enqueue)).toMatchObject({ reply: { accepted: true } });
    current.ready();
    const issued = current.service.assign({ ...fence, hostId: macId });
    if (!issued.ok || !issued.reply.accepted) throw new Error("fixture did not issue a lease");
    const leaseId = issued.reply.lease.leaseId;
    expect(current.heartbeat([leaseId])).toMatchObject({ reply: { pendingStops: [] } });
    expect(current.service.stopOwnedJob(stop)).toMatchObject({ reply: { accepted: true } });
    expect(current.service.stopOwnedJob({ ...stop, reason: "Later request" })).toMatchObject({ reply: { accepted: true } });
    expect(current.service.job(enqueue.jobId)).toMatchObject({ status: "running", stopReason: stop.reason });
    expect(readdirSync(f.payloadDir)).toHaveLength(1);
    current.store.close();

    const reopened = f.open();
    reopened.ready();
    expect(reopened.heartbeat([leaseId])).toMatchObject({ reply: { pendingStops: [leaseId] } });
    const held = { ...fence, hostId: macId, jobId: enqueue.jobId, leaseId };
    expect(reopened.service.stopReceipt(held)).toMatchObject({ reply: { accepted: true } });
    expect(reopened.heartbeat([leaseId])).toMatchObject({ reply: { pendingStops: [leaseId] } });
    expect(reopened.service.report({ ...held, ...killed })).toMatchObject({ reply: { accepted: true } });
    expect(reopened.heartbeat()).toMatchObject({ reply: { pendingStops: [] } });
    expect(reopened.service.job(enqueue.jobId)).toMatchObject({ status: "killed", stopReason: stop.reason, report: killed });
    expect(readdirSync(f.payloadDir)).toEqual([]);
  });

  it("refuses stale fences, the wrong local host, foreign owners, and hidden records", () => {
    const f = fixture();
    const current = f.open();
    expect(current.service.enqueue(enqueue)).toMatchObject({ reply: { accepted: true } });
    for (const request of [
      { ...stop, version: "wrong" }, { ...stop, epoch: 1 }, { ...stop, controllerId: macId },
      { ...stop, botId: "foreign-bot" }, { ...stop, threadId: "foreign-thread" },
    ]) {
      expect(current.service.stopOwnedJob(request)).toMatchObject({ reply: { accepted: false, ...controller } });
    }
    expect(f.open(macId).service.stopOwnedJob(stop)).toMatchObject({ reply: { accepted: false, ...controller } });
    expect(current.service.job(enqueue.jobId)).toMatchObject({ status: "queued" });
    expect(current.service.stopOwnedJob(stop)).toMatchObject({ reply: { accepted: true } });
    current.store.transaction((state) => {
      const job = state.jobs[0];
      if (!job) throw new Error("fixture did not persist its job");
      job.hidden = true;
    });
    expect(current.service.stopOwnedJob(stop)).toEqual(current.service.stopOwnedJob({ ...stop, jobId: "missing" }));
  });

  it("rejects malformed unleased terminal snapshots and new records that bypassed the queue", () => {
    const { store, service } = fixture().open();
    expect(service.enqueue(enqueue)).toMatchObject({ reply: { accepted: true } });
    const queued = store.read().jobs[0];
    if (!queued) throw new Error("fixture did not persist its queued job");
    const unleased = { ...queued, status: "killed" as const, queuedReason: undefined, stopReason: stop.reason, report: killed };
    for (const invalid of [
      { ...unleased, host: macId },
      { ...unleased, stopReason: undefined },
      { ...unleased, report: { ...killed, exitCode: 1 } },
      { ...unleased, report: { ...killed, signal: "SIGTERM" } },
      { ...unleased, report: { ...killed, reason: "different" } },
      { ...unleased, status: "lost" as const, report: { ...killed, status: "lost" as const } },
    ]) {
      expect(() => store.transaction((state) => { state.jobs = [invalid]; })).toThrow(PlacementStoreError);
    }
    const inserted = { ...unleased, jobId: "never-queued" };
    inserted.fingerprint = placementFingerprint(inserted);
    expect(() => store.transaction((state) => { state.jobs.push(inserted); })).toThrow(PlacementStoreError);
    expect(service.job(enqueue.jobId)).toMatchObject({ status: "queued" });
  });
});
