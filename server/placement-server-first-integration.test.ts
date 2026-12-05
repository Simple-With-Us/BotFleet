import { createHash, randomBytes, randomUUID } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { z } from "zod";
import type { JobsFrame, JobSnapshot } from "../shared/jobs.ts";
import { PLACEMENT_WIRE_VERSION, type AdmissionVerdict, type CapacitySample, type Capability, type HostId } from "../shared/placement.ts";
import { DEFAULT_JOBS_SETTINGS, JobRegistry } from "./jobs/registry.ts";
import { PlacementControllerBridge } from "./placement-controller-bridge.ts";
import { PlacementLeaseService } from "./placement-leases.ts";
import { PlacementModeStore } from "./placement-mode-store.ts";
import { PlacementPayloadSpool } from "./placement-payloads.ts";
import { openPlacementStore } from "./placement-store.ts";
import { createWorkerRequestBoundary, type WorkerAuthorization } from "./placement-worker-auth.ts";
import { nodeHttpWorkerLink, PlacementWorkerClient } from "./placement-worker-client.ts";
import { createWorkerTransport } from "./placement-worker-routes.ts";
import { createJobTools } from "./tools/jobs.ts";

const serverId: HostId = "server:11111111-1111-4111-8111-111111111111";
const macId: HostId = "mac:22222222-2222-4222-8222-222222222222";
const initial = { controllerId: serverId, epoch: 0 };
const sample: CapacitySample = {
  at: 0, cores: null, loadPerCore: null, ramTotalBytes: null, ramAvailableBytes: null,
  memoryPressure: null, memoryAvailablePercent: null, swapTotalBytes: null, swapUsedBytes: null,
  diskTotalBytes: null, diskFreeBytes: null, inodesTotal: null, inodesFree: null, dataVolume: null, rootDiskFreeBytes: null,
};
const cleanups: Array<() => void | Promise<void>> = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

function credentialFor(hostId: HostId) {
  const credential = { credentialId: randomUUID(), secret: randomBytes(32).toString("hex") };
  const record: WorkerAuthorization = {
    format: "botfleet-placement-worker", version: 1, credentialId: credential.credentialId,
    revision: 1, hostId, audience: serverId, role: "execution-worker", revoked: false, expiresAt: null,
    secretSha256: createHash("sha256").update(credential.secret).digest("hex"),
  };
  return { credential, record };
}

async function workers(leases: PlacementLeaseService) {
  const local = credentialFor(serverId);
  const remote = credentialFor(macId);
  const records = new Map([local, remote].map(({ record }) => [record.credentialId, record]));
  const boundary = createWorkerRequestBoundary({
    audience: serverId,
    source: { read: (id) => {
      const record = records.get(id);
      if (!record) throw new Error("Unknown fixture identity");
      return record;
    } },
    transport: createWorkerTransport(leases),
    readBody: async (req) => {
      const body: Buffer[] = [];
      for await (const chunk of req) body.push(Buffer.from(chunk));
      return JSON.parse(Buffer.concat(body).toString("utf8"));
    },
  });
  const http = createServer((req, res) => {
    void boundary(req, res).then((handled) => {
      if (!handled) res.writeHead(404).end();
    }).catch(() => { res.destroy(); });
  });
  cleanups.push(() => new Promise((resolve) => { http.close(() => resolve()); }));
  await new Promise<void>((resolve, reject) => {
    http.once("error", reject);
    http.listen(0, "127.0.0.1", resolve);
  });
  const { port } = z.object({ port: z.number() }).parse(http.address());

  function client(host: ReturnType<typeof credentialFor>, capabilities: Capability[]) {
    const worker = new PlacementWorkerClient({
      credential: host.credential, workerHostId: host.record.hostId, audience: serverId, controller: initial,
      baseUrl: `http://127.0.0.1:${port}/`, fetchImpl: nodeHttpWorkerLink(),
    });
    let at = 0;
    const nextSample = () => ({ ...sample, at: ++at });
    function heartbeat(leases: string[] = [], admission: AdmissionVerdict = { admit: true }) {
      return worker.heartbeat({ leases, admission, sample: nextSample() });
    }
    async function ready() {
      expect(await worker.register({ capabilities, sample: nextSample() })).toMatchObject({ outcome: "accepted" });
      expect(await heartbeat()).toMatchObject({ outcome: "accepted" });
    }
    async function claim(jobId: string) {
      const outcome = await worker.assignment();
      if (outcome.outcome !== "accepted" || !outcome.reply.accepted) throw new Error("Fixture did not issue its expected lease");
      expect(outcome.reply.lease).toMatchObject({ jobId, host: host.record.hostId });
      return outcome.reply.lease;
    }
    return { worker, ready, claim, heartbeat };
  }
  return { mac: client(remote, ["shell", "macos"]), server: client(local, ["shell"]) };
}

async function fixture() {
  const root = mkdtempSync(join(tmpdir(), "bf-server-first-integration-"));
  cleanups.push(() => rmSync(root, { recursive: true, force: true }));
  const stored = openPlacementStore(root, serverId);
  cleanups.push(() => { stored.close(); });
  const now = () => 1_700_000_000_000;
  const mode = new PlacementModeStore(join(root, "jobs"), { hostId: serverId, controller: () => leases.controller(), now });
  const onOwnerJobsChanged = vi.fn((threadIds: readonly string[]) => registry.placementJobsChanged(threadIds));
  const leases: PlacementLeaseService = new PlacementLeaseService({
    hostId: serverId, controller: initial, store: stored, payloads: new PlacementPayloadSpool(root), now,
    serverFirst: { readMode: () => mode.read(), macWorkerId: macId }, onOwnerJobsChanged,
  });
  function setOverflow(allowOverflowToThisMac: boolean) {
    expect(mode.apply({
      ...leases.controller(), mode: "serverFirst", serverId, allowOverflowToThisMac,
    })).toMatchObject({ ok: true, view: { acknowledged: true } });
  }
  setOverflow(false);

  const bridge = new PlacementControllerBridge({
    hostId: serverId,
    view: () => {
      const view = mode.read();
      return { ...view.controller, mode: view.record.mode, acknowledged: view.acknowledged };
    },
    enqueue: (message) => leases.enqueue(message),
    queuedReason: (jobId) => leases.job(jobId)?.queuedReason,
    sweepUnreachable: () => leases.sweepUnreachable(),
    jobs: leases,
  });
  const frames: JobsFrame[] = [];
  const spawn = vi.fn((): never => { throw new Error("Fixture never starts a process"); });
  const registry = new JobRegistry({
    dir: join(root, "jobs"), dataDir: root, now, platform: "linux", placementBridge: bridge,
    placementMode: () => bridge.mode(), placementActiveJobs: () => leases.activeJobs(),
    settings: () => DEFAULT_JOBS_SETTINGS, spendBlocked: () => false, spawn, listProcesses: async () => [],
    probe: { swapUsedPercent: () => 0, freeDiskBytes: () => 100 * 1024 ** 3 },
    frameDebounceMs: 0, broadcast: (frame) => { frames.push(frame); },
  });
  cleanups.push(() => registry.dispose());
  const hosts = await workers(leases);

  function start(command: string, threadId: string) {
    const started = registry.start({ botId: "fixture-bot", threadId, command, cwd: root, onComplete: "notice" });
    if (!started.ok) throw new Error(started.error);
    expect(started.job.status).toBe("queued");
    return started.job;
  }
  async function waitForFrame(job: JobSnapshot, status: JobSnapshot["status"]) {
    await vi.waitFor(() => {
      const frame = frames.findLast((entry) => entry.threadId === job.threadId);
      expect(frame).toMatchObject({ kind: "jobs", jobs: [{ id: job.id, status }] });
    });
  }
  return { ...hosts, frames, leases, onOwnerJobsChanged, registry, setOverflow, spawn, start, waitForFrame };
}

describe("Server First with registry and authenticated worker intents", () => {
  it("runs a Mac-required lease with overflow off and publishes worker-driven job frames", async () => {
    const f = await fixture();
    await f.server.ready();
    await f.mac.ready();

    const job = f.start("xcodebuild -version", "mac-only");
    await f.waitForFrame(job, "queued");
    const finished = vi.fn();
    const settle = f.registry.waitForEnd(job.id, 10_000).then(finished);
    await Promise.resolve();
    expect(finished).not.toHaveBeenCalled();
    expect(await f.server.worker.assignment()).toMatchObject({ outcome: "refused", status: 200, reason: expect.stringContaining("needs xcodebuild") });
    const lease = await f.mac.claim(job.id);
    await f.waitForFrame(job, "dispatching");

    expect(await f.mac.heartbeat([lease.leaseId])).toMatchObject({ outcome: "accepted" });
    await f.waitForFrame(job, "running");
    expect(f.registry.get(job.id)).toMatchObject({ host: macId, leaseId: lease.leaseId });
    const runningUpdates = f.onOwnerJobsChanged.mock.calls.length;
    expect(await f.mac.heartbeat([lease.leaseId])).toMatchObject({ outcome: "accepted" });
    expect(f.leases.stopOwnedJob({
      ...initial, epoch: initial.epoch + 1, version: PLACEMENT_WIRE_VERSION,
      jobId: job.id, botId: job.botId, threadId: job.threadId, reason: "Stale fixture stop",
    })).toMatchObject({ reply: { accepted: false, epoch: initial.epoch } });
    expect(f.onOwnerJobsChanged).toHaveBeenCalledTimes(runningUpdates);
    expect(f.registry.get(job.id)).toMatchObject({ status: "running" });
    expect(finished).not.toHaveBeenCalled();

    const terminal = { jobId: job.id, leaseId: lease.leaseId, status: "completed", exitCode: 0, signal: null, endedAt: 1_700_000_000_001 } as const;
    expect(await f.mac.worker.report(terminal)).toMatchObject({ outcome: "accepted", reply: { accepted: true } });
    await f.waitForFrame(job, "completed");
    await vi.waitFor(() => expect(finished).toHaveBeenCalledOnce());
    await settle;
    const frameCount = f.frames.length;
    const updateCount = f.onOwnerJobsChanged.mock.calls.length;
    expect(await f.mac.worker.report(terminal)).toMatchObject({ outcome: "accepted", reply: { accepted: true } });
    expect(f.onOwnerJobsChanged).toHaveBeenCalledTimes(updateCount);
    expect(f.frames).toHaveLength(frameCount);
    expect(f.spawn).not.toHaveBeenCalled();
  });

  it("keeps a tool-requested stop pending until the paired worker reports", async () => {
    const f = await fixture();
    await f.mac.ready();
    const job = f.start("xcodebuild -version", "stop-proof");
    const lease = await f.mac.claim(job.id);
    expect(await f.mac.heartbeat([lease.leaseId])).toMatchObject({ outcome: "accepted" });

    const commands = createJobTools({
      registry: f.registry, botId: job.botId, threadId: job.threadId,
      cwd: job.cwd, onComplete: "notice", maxWaitSeconds: 1,
    });
    const stop = await commands.job_kill(
      { id: "stop-fixture", name: "job_kill", arguments: { job_id: job.id } },
      { botId: job.botId, threadId: job.threadId, commsDepth: 0 },
      { signal: new AbortController().signal, requestApproval: async () => "unavailable" },
    );
    expect(stop).toMatchObject({ kind: "result", content: expect.stringContaining(`Stop requested for ${job.id}`) });
    await f.waitForFrame(job, "stopping");
    const held = { jobId: job.id, leaseId: lease.leaseId };
    expect(await f.mac.heartbeat([lease.leaseId])).toMatchObject({ outcome: "accepted", reply: { pendingStops: [lease.leaseId] } });
    expect(await f.mac.worker.stopReceipt(held)).toMatchObject({ outcome: "accepted" });
    expect(f.registry.get(job.id)).toMatchObject({ status: "stopping" });
    expect(await f.mac.worker.report({ ...held, status: "killed", exitCode: null, signal: null, endedAt: 1_700_000_000_001 }))
      .toMatchObject({ outcome: "accepted", reply: { accepted: true } });
    await f.waitForFrame(job, "killed");
  });

  it("routes portable work to the admitting server until it explicitly holds and overflow is on", async () => {
    const f = await fixture();
    f.setOverflow(true);
    await f.server.ready();
    await f.mac.ready();

    const portable = f.start("printf portable", "portable");
    expect(await f.mac.worker.assignment()).toMatchObject({ outcome: "refused", status: 200, reason: expect.stringContaining("while it admits") });
    const preferred = await f.server.claim(portable.id);
    expect(await f.server.heartbeat([preferred.leaseId])).toMatchObject({ outcome: "accepted" });

    f.setOverflow(false);
    const overflow = f.start("printf overflow", "overflow");
    expect(await f.server.heartbeat([preferred.leaseId], { admit: false, reason: "memory budget" })).toMatchObject({ outcome: "accepted" });
    expect(await f.mac.worker.assignment()).toMatchObject({ outcome: "refused", status: 200, reason: expect.stringContaining("disabled") });
    f.setOverflow(true);
    const leased = await f.mac.claim(overflow.id);
    expect(f.registry.get(overflow.id)).toMatchObject({ leaseId: leased.leaseId, status: "dispatching", host: macId, placedReason: "server hold: memory budget" });
    expect(f.spawn).not.toHaveBeenCalled();
  });
});
