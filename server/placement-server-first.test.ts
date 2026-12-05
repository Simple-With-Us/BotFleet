import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { PLACEMENT_WIRE_VERSION, type AdmissionVerdict, type Capability, type CapacitySample, type HostId } from "../shared/placement.ts";
import { PlacementLeaseService } from "./placement-leases.ts";
import type { PlacementModeView } from "./placement-mode-store.ts";
import { PlacementPayloadSpool } from "./placement-payloads.ts";
import { openPlacementStore } from "./placement-store.ts";

const serverId: HostId = "server:11111111-1111-4111-8111-111111111111";
const macId: HostId = "mac:22222222-2222-4222-8222-222222222222";
const thirdId: HostId = "mac:33333333-3333-4333-8333-333333333333";
const controller = { controllerId: serverId, epoch: 0 };
const fence = { ...controller, version: PLACEMENT_WIRE_VERSION };
const sample: CapacitySample = {
  at: 0, cores: null, loadPerCore: null, ramTotalBytes: null, ramAvailableBytes: null,
  memoryPressure: null, memoryAvailablePercent: null, swapTotalBytes: null, swapUsedBytes: null,
  diskTotalBytes: null, diskFreeBytes: null, inodesTotal: null, inodesFree: null, dataVolume: null, rootDiskFreeBytes: null,
};
const cleanup: Array<() => void> = [];
afterEach(() => { for (const close of cleanup.splice(0)) close(); });
const windowMs = 30_000;

function fixture(allowOverflowToThisMac: boolean, hostId: HostId = serverId) {
  const dir = mkdtempSync(join(tmpdir(), "bf-server-first-"));
  const store = openPlacementStore(dir, serverId);
  cleanup.push(() => {
    store.close();
    rmSync(dir, { recursive: true, force: true });
  });
  const mode: PlacementModeView = {
    record: { mode: "serverFirst", ...controller, serverId, allowOverflowToThisMac },
    controller: { ...controller },
    acknowledged: true,
    appliedAt: 1000,
    reason: null,
  };
  const state = { now: 1000, mode };
  const service = new PlacementLeaseService({
    hostId, controller, store, payloads: new PlacementPayloadSpool(dir),
    now: () => state.now, unreachableAfterMs: () => windowMs,
    serverFirst: { readMode: () => state.mode, macWorkerId: macId },
  });
  let sampleAt = 0;
  function register(hostId: HostId, at = ++sampleAt, capabilities: Capability[] = ["shell", "macos"]) {
    const role = hostId === serverId ? "controller" : "worker";
    expect(service.register({ ...fence, hostId, role, capabilities, sample: { ...sample, at } }))
      .toMatchObject({ ok: true, reply: { accepted: true } });
  }
  function sendHeartbeat(hostId: HostId, admission: AdmissionVerdict, at: number, leases: string[] = []) {
    return service.heartbeat({ ...fence, hostId, admission, sample: { ...sample, at }, leases });
  }
  function heartbeat(hostId: HostId, admission: AdmissionVerdict = { admit: true }, at = ++sampleAt) {
    expect(sendHeartbeat(hostId, admission, at)).toMatchObject({ ok: true });
  }
  function ready(hostId: HostId, admission?: AdmissionVerdict) {
    register(hostId);
    heartbeat(hostId, admission);
  }
  function enqueue(command = "printf fixture") {
    const payload = { command, cwd: "/fixture", timeoutMs: 60_000 };
    expect(service.enqueue({ ...fence, jobId: "job-1", botId: "bot-1", threadId: "thread-1", ...payload }))
      .toMatchObject({ ok: true, reply: { accepted: true, status: "queued" } });
    return payload;
  }
  const assign = (hostId: HostId) => service.assign({ ...fence, hostId });
  const claim = (hostId: HostId) => service.claim({ ...fence, hostId, jobId: "job-1" });
  const job = () => service.job("job-1");
  return { service, state, heartbeat, sendHeartbeat, register, ready, enqueue, assign, claim, job };
}

describe("Server First placement through the controller lease book", () => {
  it("keeps portable work on the preferred server when the Mac polls first with overflow disabled", () => {
    const f = fixture(false);
    f.ready(macId);
    f.ready(serverId);
    f.enqueue();
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false, reason: expect.stringContaining("disabled") } });
    f.heartbeat(serverId, { admit: false, reason: "memory budget" });
    expect(f.claim(macId)).toMatchObject({ reply: { accepted: false } });
    expect(f.job()).toMatchObject({ status: "queued" });
    f.heartbeat(serverId);
    expect(f.assign(serverId)).toMatchObject({ reply: { accepted: true, lease: { host: serverId } } });
    expect(f.job()).toMatchObject({ status: "dispatching", placedReason: "preferred server" });
  });

  it("permits opted-in portable overflow only after the preferred server explicitly holds new work", () => {
    const f = fixture(true);
    f.ready(macId);
    f.ready(serverId);
    f.ready(thirdId);
    const payload = f.enqueue();
    const pushed = { ...fence, ...payload, lease: { ...controller, jobId: "job-1", leaseId: "pushed", host: macId } };
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false, reason: expect.stringContaining("preferred server") } });
    expect(f.service.dispatch(pushed)).toMatchObject({ reply: { accepted: false } });
    expect(f.job()).toMatchObject({ status: "queued" });
    f.heartbeat(serverId, { admit: false, reason: "memory budget" });
    expect(f.claim(thirdId)).toMatchObject({ reply: { accepted: false, reason: expect.stringContaining("pairing") } });
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: true, lease: { host: macId } } });
    expect(f.job()).toMatchObject({ status: "dispatching", placedReason: "server hold: memory budget" });
    expect(f.service.dispatch(pushed)).toMatchObject({ reply: { accepted: false } });
  });

  it("sends derived Mac-only effort only to the enrolled Mac with overflow disabled", () => {
    const f = fixture(false);
    f.ready(thirdId);
    f.ready(serverId); // Even an advertised macOS capability cannot change the pairing.
    f.ready(macId);
    f.enqueue("xcodebuild -version");
    expect(f.claim(thirdId)).toMatchObject({ reply: { accepted: false } });
    expect(f.claim(serverId)).toMatchObject({ reply: { accepted: false } });
    f.state.now += windowMs + 1;
    f.heartbeat(macId);
    expect(f.claim(macId)).toMatchObject({ reply: { accepted: true, lease: { host: macId } } });
    expect(f.job()).toMatchObject({ status: "dispatching", placedReason: "needs xcodebuild" });
  });

  it("leaves work queued when the paired Mac holds new work too", () => {
    const f = fixture(true);
    f.ready(serverId, { admit: false, reason: "memory budget" });
    f.ready(macId, { admit: false, reason: "disk budget" });
    f.enqueue();
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false, reason: "disk budget" } });
    expect(f.claim(serverId)).toMatchObject({ reply: { accepted: false, reason: "memory budget" } });
    expect(f.job()).toMatchObject({ status: "queued" });
  });

  it("cannot turn a missing, registration-only, stale, or superseded server heartbeat into overflow", () => {
    const f = fixture(true);
    f.ready(macId);
    f.enqueue();
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false } });
    f.register(serverId);
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false } });
    f.heartbeat(serverId, { admit: false });
    f.state.now += windowMs + 1;
    f.heartbeat(macId);
    expect(f.claim(macId)).toMatchObject({ reply: { accepted: false, reason: expect.stringContaining("fresh") } });
    f.heartbeat(serverId, { admit: false });
    f.register(serverId);
    expect(f.claim(macId)).toMatchObject({ reply: { accepted: false } });
    expect(f.job()).toMatchObject({ status: "queued" });
  });

  it("refuses delayed holds and never extends a hold using a duplicate sample", () => {
    const f = fixture(true);
    f.ready(macId);
    f.register(serverId, 1_000_000);
    f.heartbeat(serverId, { admit: true }, 1_000_020);
    f.enqueue();
    expect(f.sendHeartbeat(serverId, { admit: false }, 1_000_010)).toMatchObject({ ok: false });
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false, reason: expect.stringContaining("while it admits") } });
    f.heartbeat(serverId, { admit: false }, 1_000_030);
    f.state.now += windowMs - 1;
    expect(f.sendHeartbeat(serverId, { admit: false }, 1_000_030)).toMatchObject({ ok: false });
    f.state.now += 2;
    f.heartbeat(macId);
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false, reason: expect.stringContaining("fresh") } });
    expect(f.job()).toMatchObject({ status: "queued" });
  });

  it("refuses a duplicate heartbeat before folding its claimed leases", () => {
    const f = fixture(false);
    f.register(serverId, 100);
    f.heartbeat(serverId, { admit: true }, 100);
    f.enqueue();
    const issued = f.claim(serverId);
    if (!issued.ok || !issued.reply.accepted) throw new Error("fixture did not issue a lease");
    const held = [issued.reply.lease.leaseId];
    expect(f.sendHeartbeat(serverId, { admit: true }, 100, held)).toMatchObject({ ok: false });
    expect(f.job()).toMatchObject({ status: "dispatching" });
    expect(f.sendHeartbeat(serverId, { admit: true }, 101, held)).toMatchObject({ ok: true });
    expect(f.job()).toMatchObject({ status: "running" });
  });

  it("keeps both timestamp floors after same-epoch re-registration", () => {
    const f = fixture(true);
    f.ready(macId);
    f.register(serverId, 100);
    f.heartbeat(serverId, { admit: true }, 110);
    f.enqueue();
    f.register(serverId, 95);
    expect(f.sendHeartbeat(serverId, { admit: false }, 110)).toMatchObject({ ok: false });
    f.register(serverId, 120);
    expect(f.sendHeartbeat(serverId, { admit: false }, 115)).toMatchObject({ ok: false });
    f.register(serverId, 116);
    expect(f.sendHeartbeat(serverId, { admit: false }, 119)).toMatchObject({ ok: false });
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: false } });
    f.heartbeat(serverId, { admit: false }, 120);
    expect(f.assign(macId)).toMatchObject({ reply: { accepted: true, lease: { host: macId } } });
  });

  it("accepts a fresh sample stream at a higher controller epoch", () => {
    const f = fixture(false);
    f.register(serverId, 9000);
    f.heartbeat(serverId, { admit: true }, 9000);
    const nextFence = { ...fence, epoch: fence.epoch + 1 };
    expect(f.service.takeover({ ...nextFence, reconcile: false })).toMatchObject({ reply: { accepted: true } });
    const restartedSample = { ...sample, at: 1 };
    expect(f.service.register({ ...nextFence, hostId: serverId, role: "controller", capabilities: ["shell"], sample: restartedSample }))
      .toMatchObject({ reply: { accepted: true } });
    expect(f.service.heartbeat({ ...nextFence, hostId: serverId, leases: [], admission: { admit: true }, sample: restartedSample }))
      .toMatchObject({ ok: true });
    expect(f.service.heartbeat({ ...fence, hostId: serverId, leases: [], admission: { admit: false }, sample: { ...sample, at: 9999 } }))
      .toMatchObject({ ok: false });
  });

  it("fails closed on either stale mode fence or an unacknowledged view", () => {
    const f = fixture(true);
    const { record } = f.state.mode;
    f.ready(serverId);
    f.ready(macId);
    f.enqueue();
    f.state.mode.record = { ...record, epoch: record.epoch + 1 };
    expect(f.claim(serverId)).toMatchObject({ reply: { accepted: false } });
    f.state.mode.record = record;
    f.state.mode.controller = { ...controller, epoch: controller.epoch + 1 };
    expect(f.assign(serverId)).toMatchObject({ reply: { accepted: false } });
    f.state.mode.controller = controller;
    f.state.mode.acknowledged = false;
    expect(f.assign(serverId)).toMatchObject({ reply: { accepted: false } });
    expect(f.job()).toMatchObject({ status: "queued" });
  });

  it("fails closed when the service host is not the acknowledged server authority", () => {
    const f = fixture(true, thirdId);
    f.ready(serverId);
    f.enqueue();
    expect(f.claim(serverId)).toMatchObject({ reply: { accepted: false } });
    expect(f.job()).toMatchObject({ status: "queued" });
  });

  it("keeps exact dispatch replays valid after the mode changes", () => {
    const f = fixture(true);
    f.ready(serverId, { admit: false });
    f.ready(macId);
    const payload = f.enqueue();
    const pushed = { ...fence, ...payload, lease: { ...controller, jobId: "job-1", leaseId: "pushed", host: macId } };
    const issued = f.service.dispatch(pushed);
    expect(issued).toMatchObject({ reply: { accepted: true, leaseId: "pushed" } });
    f.heartbeat(serverId);
    f.state.mode.acknowledged = false;
    expect(f.service.dispatch(pushed)).toEqual(issued);
  });

  it("replays the original lease when server admission or the mode changes", () => {
    const f = fixture(true);
    f.ready(serverId, { admit: false });
    f.ready(macId);
    f.enqueue();
    const issued = f.claim(macId);
    expect(issued).toMatchObject({ reply: { accepted: true, lease: { host: macId } } });
    f.heartbeat(serverId);
    f.state.mode.acknowledged = false;
    expect(f.assign(macId)).toEqual(issued);
    expect(f.claim(serverId)).toMatchObject({ reply: { accepted: false } });
    expect(f.job()).toMatchObject({ status: "dispatching", host: macId });
  });
});
