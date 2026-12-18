// The placement contract:  the real worker client, through the real HTTP boundary,
// to the real lease service on a real SQLite store.  On macOS the same
// boundary can serve a separate Swift XCTest process.  Production passes no
// worker transport until T9.
import { execFile } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { tmpdir } from "node:os";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { afterEach, expect, it, vi } from "vitest";
import { z } from "zod";
import type { JobsFrame } from "../shared/jobs.ts";
import { WORKER_INTENTS } from "../shared/placement-worker-http.mjs";
import { PLACEMENT_WIRE_VERSION, type Capability, type CapacitySample, type HostId } from "../shared/placement.ts";
import type { TurnToolRuntime } from "./contracts.ts";
import { DEFAULT_JOBS_SETTINGS, JobRegistry } from "./jobs/registry.ts";
import { PlacementControllerBridge } from "./placement-controller-bridge.ts";
import { PlacementLeaseService, type PlacementLeaseDeps } from "./placement-leases.ts";
import { PlacementPayloadSpool } from "./placement-payloads.ts";
import { openPlacementStore, type PlacementStore } from "./placement-store.ts";
import { createWorkerRequestBoundary, type WorkerAuthorization } from "./placement-worker-auth.ts";
import { nodeHttpWorkerLink, PlacementWorkerClient } from "./placement-worker-client.ts";
import { createWorkerTransport } from "./placement-worker-routes.ts";
import { redactSecretsInText } from "./redact.ts";
import { createTurnToolHost, type TurnToolHostDeps } from "./tools/host.ts";

const controllerId: HostId = "server:11111111-1111-4111-8111-111111111111";
const workerId: HostId = "mac:22222222-2222-4222-8222-222222222222";
const sample: CapacitySample = { at: 1, cores: null, loadPerCore: null, ramTotalBytes: null, ramAvailableBytes: null, memoryPressure: null, memoryAvailablePercent: null, swapTotalBytes: null, swapUsedBytes: null, diskTotalBytes: null, diskFreeBytes: null, inodesTotal: null, inodesFree: null, dataVolume: null, rootDiskFreeBytes: null };
let store: PlacementStore | undefined;
let server: Server | undefined;
let registry: JobRegistry | undefined;
let dir = "";
afterEach(async () => {
  registry?.dispose();
  registry = undefined;
  if (server) await new Promise<void>((resolve) => { server?.close(() => resolve()); });
  server = undefined;
  store?.close();
  store = undefined;
  if (dir) rmSync(dir, { recursive: true, force: true });
  dir = "";
});

async function setup(
  link: typeof fetch,
  options: boolean | Pick<PlacementLeaseDeps, "serverFirst" | "onOwnerJobsChanged"> = false,
) {
  dir = mkdtempSync(join(tmpdir(), "bf-contract-"));
  store = openPlacementStore(dir, controllerId);
  const controller = { controllerId, epoch: 0 };
  const deps: PlacementLeaseDeps = {
    hostId: controllerId, controller, store, payloads: new PlacementPayloadSpool(dir),
  };
  if (options === true) {
    deps.serverFirst = {
      macWorkerId: workerId,
      readMode: () => ({
        controller, acknowledged: true, appliedAt: 1, reason: null,
        record: { ...controller, mode: "serverFirst", serverId: controllerId, allowOverflowToThisMac: false },
      }),
    };
  } else if (options) {
    if (options.serverFirst) deps.serverFirst = options.serverFirst;
    if (options.onOwnerJobsChanged) deps.onOwnerJobsChanged = options.onOwnerJobsChanged;
  }
  const service = new PlacementLeaseService(deps);
  const credentialId = randomUUID();
  const secret = randomBytes(32).toString("hex");
  const record: WorkerAuthorization = { format: "botfleet-placement-worker", version: 1, credentialId, revision: 1, hostId: workerId, audience: controllerId, role: "execution-worker", secretSha256: createHash("sha256").update(secret).digest("hex"), revoked: false, expiresAt: null };
  const workerTransport = createWorkerTransport(service);
  const refusals: string[] = [];
  const boundary = createWorkerRequestBoundary({
    audience: controllerId,
    source: { read: () => record },
    transport: {
      handle(hostId, intent, message) {
        const result = workerTransport.handle(hostId, intent, message);
        if (result.status !== 200) refusals.push(`${intent}: ${result.body.error}`);
        return result;
      },
    },
    readBody: (req) => new Promise((resolve, reject) => {
      const parts: Buffer[] = [];
      req.on("data", (part: Buffer) => parts.push(part));
      req.on("end", () => { try { resolve(JSON.parse(Buffer.concat(parts).toString("utf8"))); } catch (error) { reject(error); } });
    }),
  });
  server = createServer((req, res) => {
    void boundary(req, res).catch(() => { res.destroy(); });
  });
  const listener = server;
  await new Promise<void>((resolve, reject) => {
    listener.once("error", reject);
    listener.listen(0, "127.0.0.1", resolve);
  });
  const { port } = z.object({ port: z.number() }).parse(listener.address());
  const origin = `http://127.0.0.1:${port}`;
  const credential = { credentialId, secret };
  const client = new PlacementWorkerClient({ credential, workerHostId: workerId, audience: controllerId, controller: { controllerId, epoch: 0 }, baseUrl: origin, fetchImpl: link });
  return { service, client, origin, credential, refusals, stored: store, cwd: dir };
}

/** Register the preferred server and record its capacity hold with the negotiated order. */
function registerPreferredServerCapacityHold(
  service: PlacementLeaseService,
  wire: { controllerId: HostId; epoch: number; version: typeof PLACEMENT_WIRE_VERSION },
): void {
  const registered = service.register({
    ...wire, hostId: controllerId, role: "controller", capabilities: ["shell"], sample,
  });
  expect(registered).toMatchObject({ ok: true, reply: { accepted: true, registrationId: expect.any(String) } });
  if (!registered.ok || !registered.reply.accepted || !registered.reply.registrationId) {
    throw new Error("preferred server registration omitted its heartbeat order receipt");
  }
  const registrationId = registered.reply.registrationId;
  expect(service.heartbeat({
    ...wire, hostId: controllerId, leases: [], sample: { ...sample, at: sample.at + 1 },
    admission: { admit: false, reason: "fixture capacity hold" },
    order: { registrationId: randomUUID(), sequence: 1 },
  })).toMatchObject({ ok: false, reason: "A current worker registration is required" });
  expect(service.heartbeat({
    ...wire, hostId: controllerId, leases: [], sample: { ...sample, at: sample.at + 1 },
    admission: { admit: false, reason: "fixture capacity hold" },
    order: { registrationId, sequence: 1 },
  })).toMatchObject({ ok: true });
}

it("real client, real boundary, real lease service, over node:http", async () => {
  const { service, client } = await setup(nodeHttpWorkerLink());
  service.enqueue({ controllerId, epoch: 0, version: PLACEMENT_WIRE_VERSION, jobId: "job-1", botId: "b", threadId: "t", cwd: "/fixture", timeoutMs: 60_000, command: "printf ok" });
  expect(await client.register({ capabilities: ["shell"], sample }))
    .toEqual({ outcome: "accepted", reply: { accepted: true, controllerId, epoch: 0 } });
  expect(await client.heartbeat({ leases: [], admission: { admit: true }, sample })).toMatchObject({ outcome: "accepted" });
  const assigned = await client.assignment();
  expect(assigned).toMatchObject({ outcome: "accepted", reply: { accepted: true, lease: { jobId: "job-1", host: workerId } } });
  if (assigned.outcome !== "accepted" || !assigned.reply.accepted) throw new Error("no lease");
  const { leaseId } = assigned.reply.lease;
  const payload = await client.payload({ jobId: "job-1", leaseId });
  expect(payload).toMatchObject({ outcome: "accepted", reply: { command: "printf ok", cwd: "/fixture", timeoutMs: 60_000, reportOutput: true } });
  expect(await client.stopReceipt({ jobId: "job-1", leaseId })).toMatchObject({ outcome: "accepted" });
  expect(await client.heartbeat({ leases: [leaseId], admission: { admit: true }, sample })).toMatchObject({ outcome: "accepted" });
  expect(await client.report({ jobId: "job-1", leaseId, status: "completed", exitCode: 0, signal: null, endedAt: 2000 })).toMatchObject({ outcome: "accepted" });
  // A report whose answer was lost is sent again and must not settle twice.
  expect(await client.report({ jobId: "job-1", leaseId, status: "completed", exitCode: 0, signal: null, endedAt: 2000 })).toMatchObject({ outcome: "accepted" });
  expect(service.job("job-1")?.status).toBe("completed");
});

it("negotiates opt-in heartbeat ordering across the authenticated worker route", async () => {
  const { client, service } = await setup(nodeHttpWorkerLink(), true);
  const capabilities: Capability[] = ["shell"];
  expect(await client.register({ capabilities, sample: { ...sample, at: 100 } }))
    .toMatchObject({ outcome: "accepted", reply: { registrationId: expect.any(String) } });
  const heartbeat = { leases: [], admission: { admit: true }, sample: { ...sample, at: 90 } };
  expect(await client.heartbeat(heartbeat)).toEqual({ outcome: "accepted", reply: { controllerId, epoch: 0, pendingStops: [] } });

  // A new registration for the same host supersedes this client's receipt.
  expect(service.register({
    controllerId, epoch: 0, version: PLACEMENT_WIRE_VERSION, role: "worker", hostId: workerId,
    capabilities, sample,
  })).toMatchObject({ ok: true, reply: { accepted: true } });
  expect(await client.heartbeat(heartbeat)).toMatchObject({ outcome: "refused", status: 409, registrationRequired: true });
  expect(await client.register({ capabilities, sample })).toMatchObject({ outcome: "accepted" });
  expect(await client.heartbeat({ ...heartbeat, sample })).toMatchObject({ outcome: "accepted" });
});

it("applies a preferred-server capacity hold only after the current ordered heartbeat", async () => {
  const controller = { controllerId, epoch: 0 };
  const wire = { ...controller, version: PLACEMENT_WIRE_VERSION } as const;
  const { service } = await setup(nodeHttpWorkerLink(), {
    serverFirst: {
      macWorkerId: workerId,
      readMode: () => ({
        controller, acknowledged: true, appliedAt: 1, reason: null,
        record: { ...controller, mode: "serverFirst", serverId: controllerId, allowOverflowToThisMac: true },
      }),
    },
  });
  service.enqueue({ ...wire, jobId: "capacity-hold-job", botId: "fixture-bot", threadId: "fixture-thread", cwd: "/fixture", timeoutMs: 60_000, command: "printf portable" });

  registerPreferredServerCapacityHold(service, wire);
  const worker = service.register({
    ...wire, hostId: workerId, role: "worker", capabilities: ["shell"], sample,
  });
  expect(worker).toMatchObject({ ok: true, reply: { accepted: true, registrationId: expect.any(String) } });
  if (!worker.ok || !worker.reply.accepted || !worker.reply.registrationId) throw new Error("Mac worker registration omitted its heartbeat order receipt");
  expect(service.heartbeat({
    ...wire, hostId: workerId, leases: [], sample: { ...sample, at: sample.at + 1 }, admission: { admit: true },
    order: { registrationId: worker.reply.registrationId, sequence: 1 },
  })).toMatchObject({ ok: true });
  expect(service.assign({ ...wire, hostId: workerId })).toMatchObject({
    ok: true, reply: { accepted: true, lease: { jobId: "capacity-hold-job", host: workerId } },
  });
  expect(service.job("capacity-hold-job")?.placedReason).toBe("server hold: fixture capacity hold");
});

// Node's fetch adds sec-fetch-mode, which the boundary treats as a browser.
it("real fetch is refused by the boundary", async () => {
  const { client } = await setup(fetch);
  const answer = await client.register({ capabilities: ["shell"], sample });
  expect(answer).toMatchObject({ outcome: "refused", status: 403 });
});

// Set BOTFLEET_SWIFT_WORKER_TEST_BUNDLE to the absolute path to the built
// CompanionCore XCTest bundle to exercise Apple's real HTTP stack.
const swiftWorkerTestBundle = process.env.BOTFLEET_SWIFT_WORKER_TEST_BUNDLE;

function workerDiagnostic(details: string, credential: { secret: string; credentialId: string }): Error {
  return new Error(redactSecretsInText(details.replaceAll(credential.secret, "[redacted]").replaceAll(credential.credentialId, "[redacted]")));
}
it.runIf(process.platform === "darwin" && swiftWorkerTestBundle !== undefined)(
  "native Swift client registers, receives, stops and settles a loopback lease",
  async () => {
    if (!swiftWorkerTestBundle || !isAbsolute(swiftWorkerTestBundle)) {
      throw new Error("Use the absolute path to the built CompanionCore XCTest bundle");
    }
    const controller = { controllerId, epoch: 0 };
    const { service, origin, credential, refusals } = await setup(nodeHttpWorkerLink());
    service.enqueue({
      ...controller, version: PLACEMENT_WIRE_VERSION, jobId: "swift-fixture-job",
      botId: "fixture-bot", threadId: "fixture-thread", cwd: "/fixture", timeoutMs: 60_000, command: "xcodebuild -version",
    });

    const observedIntents: string[] = [];
    server?.prependListener("request", (request) => {
      const intent = WORKER_INTENTS.find((name) => request.url === `/api/placement/worker/${name}`);
      if (intent) observedIntents.push(intent);
      if (intent !== "heartbeat") return;
      const job = service.job("swift-fixture-job");
      if (job?.status === "dispatching" && job.leaseId) {
        service.stop({
          controllerId, epoch: 0, version: PLACEMENT_WIRE_VERSION, jobId: job.jobId,
          leaseId: job.leaseId, reason: "stop the fixture lease",
        });
      }
    });

    let redirectHits = 0;
    const redirector = createServer((request, response) => {
      redirectHits += 1;
      if (request.url === "/api/placement/worker/register") {
        response.writeHead(307, { location: "/redirected", "content-type": "application/json" });
        response.end("{}");
      } else {
        response.writeHead(403).end();
      }
    });
    try {
      await new Promise<void>((resolve, reject) => {
        redirector.once("error", reject);
        redirector.listen(0, "127.0.0.1", resolve);
      });
      const { port: redirectPort } = z.object({ port: z.number() }).parse(redirector.address());
      // Scope the child environment to this fixture.  In particular the test
      // runner must never inherit the shell's credentials.
      await promisify(execFile)("/usr/bin/xcrun", [
        "xctest", "-XCTest", "CompanionCoreTests.PlacementWorkerClientTests/testControllerLoopback",
        swiftWorkerTestBundle,
      ], {
        timeout: 45_000,
        env: {
          PATH: "/usr/bin:/bin",
          TMPDIR: dir,
          CFFIXED_USER_HOME: dir,
          DEVELOPER_DIR: process.env.DEVELOPER_DIR || undefined,
          BOTFLEET_SWIFT_WORKER_FIXTURE_ORIGIN: origin,
          BOTFLEET_SWIFT_WORKER_FIXTURE_REDIRECT_ORIGIN: `http://127.0.0.1:${redirectPort}`,
          BOTFLEET_SWIFT_WORKER_FIXTURE_CREDENTIAL: credential.credentialId,
          BOTFLEET_SWIFT_WORKER_FIXTURE_SECRET: credential.secret,
        },
      });
    } catch (error) {
      const diagnostic = error instanceof Error ? error.message : "Unknown test error";
      throw workerDiagnostic(`Worker requests: ${observedIntents.join(", ") || "none"}. Redirect requests: ${redirectHits}. Refusals: ${refusals.join("; ") || "none"}.\n${diagnostic}`, credential);
    } finally {
      await new Promise<void>((resolve) => redirector.close(() => resolve()));
    }
    expect(redirectHits).toBe(1);
    expect(service.job("swift-fixture-job")).toMatchObject({ status: "killed", host: workerId, placedReason: "needs xcodebuild" });
  },
  55_000,
);

const nativeWorkCases = [
  { workKind: "xcode", command: "xcodebuild -version", overflow: false, placedReason: "needs xcodebuild" },
  { workKind: "portable", command: "printf '%s\\n' placement-overflow && printf '%s\\n' placement-stderr >&2", overflow: true, placedReason: "server hold: fixture capacity hold" },
] as const;

it.runIf(process.platform === "darwin" && swiftWorkerTestBundle !== undefined).each(nativeWorkCases)(
  "native Swift coordinator executes approved $workKind work on the paired Mac",
  async ({ workKind, command, overflow, placedReason }) => {
    if (!swiftWorkerTestBundle || !isAbsolute(swiftWorkerTestBundle)) {
      throw new Error("Use the absolute path to the built CompanionCore XCTest bundle");
    }
    const controller = { controllerId, epoch: 0 };
    const wire = { ...controller, version: PLACEMENT_WIRE_VERSION } as const;
    const { service, stored, cwd, origin, credential, refusals } = await setup(nodeHttpWorkerLink(), {
      serverFirst: {
        macWorkerId: workerId,
        readMode: () => ({
          controller, acknowledged: true, appliedAt: 1, reason: null,
          record: { ...controller, mode: "serverFirst", serverId: controllerId, allowOverflowToThisMac: overflow },
        }),
      },
      onOwnerJobsChanged: (threads) => registry?.placementJobsChanged(threads),
    });
    const bridge = new PlacementControllerBridge({
      hostId: controllerId,
      view: () => ({ ...service.controller(), mode: "serverFirst", acknowledged: true }),
      enqueue: (message) => service.enqueue(message),
      queuedReason: (jobId) => service.job(jobId)?.queuedReason,
      sweepUnreachable: () => service.sweepUnreachable(),
      jobs: service,
    });
    const frames: JobsFrame[] = [];
    const spawn = vi.fn((): never => { throw new Error("The controller must never spawn the fixture job"); });
    let conversationDeleted = false;
    const jobs = new JobRegistry({
      dir: join(cwd, "jobs"), dataDir: cwd, platform: "linux",
      stopReason: () => conversationDeleted ? { reason: "fixture conversation was deleted", forget: true } : null,
      placementBridge: bridge, placementMode: () => bridge.mode(), placementActiveJobs: () => service.activeJobs(),
      settings: () => DEFAULT_JOBS_SETTINGS, spendBlocked: () => false, spawn, listProcesses: async () => [],
      probe: { swapUsedPercent: () => null, freeDiskBytes: () => null },
      frameDebounceMs: 0, broadcast: (frame) => { frames.push(frame); },
    });
    registry = jobs;
    const botId = "fixture-bot";
    const threadId = "fixture-thread";
    const makeHost = (ownerBotId: string, ownerThreadId: string) => createTurnToolHost({
      botId: ownerBotId, threadId: ownerThreadId, cwd, commsDepth: 0, localComputer: true,
      // SAFETY: This fixture calls only job tools, whose executors never read these agent dependencies.
      deps: {} as TurnToolHostDeps,
      jobs: { registry: jobs, onComplete: "notice", maxWaitSeconds: 30 },
    });
    const host = makeHost(botId, threadId);
    const call = { id: "fixture-call", name: "job_start", arguments: { command, timeout_minutes: 1 } };
    const signal = new AbortController().signal;
    const deny = vi.fn<TurnToolRuntime["requestApproval"]>(async () => "rejected");
    expect(await host.execute(call, { signal, requestApproval: deny })).toMatchObject({ kind: "error", detail: "denied" });
    expect(deny).toHaveBeenCalledExactlyOnceWith({ tool: "job_start", approvalScope: "local-computer", summary: expect.stringContaining(command) });
    expect(stored.read()).toMatchObject({ jobs: [], leases: [] });
    expect(jobs.list()).toEqual([]);
    expect(frames).toEqual([]);

    const approve = vi.fn<TurnToolRuntime["requestApproval"]>(async () => {
      expect(stored.read()).toMatchObject({ jobs: [], leases: [] });
      return "allowed-once";
    });
    const started = await host.execute(call, { signal, requestApproval: approve });
    expect(approve).toHaveBeenCalledExactlyOnceWith({ tool: "job_start", approvalScope: "local-computer", summary: expect.stringContaining(command) });
    const [jobId] = /job_\w+/.exec(started.content) ?? [];
    expect(started).toMatchObject({ kind: "result" });
    if (!jobId) throw new Error("Job tool omitted the approved job ID");
    expect(started.content.split("\n")[0]).toContain(`Queued ${jobId}`);
    expect(started.content).toContain("Use job_list to check its status");
    expect(started.content).not.toContain("You will be told when it ends");
    const initial = { id: jobId, botId, threadId, cwd, timeoutMs: 60_000, status: "queued", controllerHostId: controllerId, epoch: 0 };
    expect(jobs.get(jobId)).toMatchObject(initial);
    expect(jobs.frameJobs(threadId)).toMatchObject([initial]);
    await vi.waitFor(() => expect(frames.at(-1)).toMatchObject({ kind: "jobs", threadId, jobs: [initial] }));

    if (overflow) {
      registerPreferredServerCapacityHold(service, wire);
    }

    const observedIntents: string[] = [];
    server?.prependListener("request", (request) => {
      const intent = WORKER_INTENTS.find((name) => request.url === `/api/placement/worker/${name}`);
      if (intent) observedIntents.push(intent);
    });
    const readOutput = { id: "fixture-output", name: "job_output", arguments: { job_id: jobId } };
    expect((await host.execute(readOutput, { signal, requestApproval: deny })).content).toContain("(no new output)");
    expect(jobs.readForOwner(jobId, { limit: 4096 })?.text ?? "").toBe("");
    const observeOutput = vi.fn();
    const terminalOutput = host.execute({
      ...readOutput, arguments: { ...readOutput.arguments, wait_seconds: 30 },
    }, { signal, requestApproval: deny }).then((result) => {
      observeOutput(result);
      return result;
    });
    await Promise.resolve();
    expect(observeOutput).not.toHaveBeenCalled();
    try {
      await promisify(execFile)("/usr/bin/xcrun", [
        "xctest", "-XCTest", "CompanionCoreTests.PlacementWorkerClientTests/testNativeCoordinatorRunsFixedMacJobOnLoopback",
        swiftWorkerTestBundle,
      ], {
        timeout: 45_000,
        env: {
          PATH: "/usr/bin:/bin",
          TMPDIR: cwd,
          CFFIXED_USER_HOME: cwd,
          DEVELOPER_DIR: process.env.DEVELOPER_DIR || undefined,
          BOTFLEET_SWIFT_WORKER_RUN_XCODE_FIXTURE: "1",
          BOTFLEET_SWIFT_WORKER_FIXTURE_ORIGIN: origin,
          BOTFLEET_SWIFT_WORKER_FIXTURE_CREDENTIAL: credential.credentialId,
          BOTFLEET_SWIFT_WORKER_FIXTURE_SECRET: credential.secret,
          BOTFLEET_SWIFT_WORKER_FIXTURE_JOB_ID: jobId,
          BOTFLEET_SWIFT_WORKER_FIXTURE_CWD: cwd,
          BOTFLEET_SWIFT_WORKER_FIXTURE_WORK_KIND: workKind,
        },
      });
    } catch (error) {
      const diagnostic = error instanceof Error ? error.message : "Unknown test error";
      const details = `Worker requests: ${observedIntents.join(", ") || "none"}. Refusals: ${refusals.join("; ") || "none"}.\n${diagnostic}`;
      throw workerDiagnostic(details, credential);
    }

    expect(refusals).toEqual([]);
    expect(observedIntents).toEqual(expect.arrayContaining(["register", "heartbeat", "assignment", "payload", "report"]));
    expect(observedIntents.filter((intent) => intent === "report")).toHaveLength(1);
    const durable = stored.read();
    expect(durable.jobs).toMatchObject([{
      jobId, botId, threadId, cwd, timeoutMs: 60_000, status: "completed",
      host: workerId, leaseId: expect.any(String), placedReason,
      report: { status: "completed", exitCode: 0, signal: null },
    }]);
    const leaseId = durable.jobs[0]?.leaseId;
    expect(durable.leases).toMatchObject([{ ...controller, jobId, host: workerId, leaseId, state: "settled" }]);
    const terminal = { ...initial, status: "completed", host: workerId, leaseId, placedReason, exitCode: 0, signal: null };
    expect(jobs.get(jobId)).toMatchObject(terminal);
    expect(jobs.frameJobs(threadId)).toMatchObject([terminal]);
    await vi.waitFor(() => expect(frames.at(-1)).toMatchObject({ kind: "jobs", threadId, jobs: [terminal] }));
    await vi.waitFor(() => expect(observeOutput).toHaveBeenCalledOnce());
    const output = await terminalOutput;
    expect(output).toMatchObject({ kind: "result", content: expect.stringContaining("status: completed, exit code: 0") });
    const ownerOutput = jobs.readForOwner(jobId, { limit: 4096 });
    const ownerText = ownerOutput?.text ?? "";
    if (workKind === "xcode") {
      expect(ownerText).toMatch(/^Xcode /m);
      expect(ownerText).toMatch(/^Build version /m);
    } else {
      expect(ownerText).toBe("placement-overflow\nplacement-stderr\n");
    }
    expect(output.content).toContain(`[UNTRUSTED JOB OUTPUT ${jobId}:`);
    expect(output.content).toContain(`\n${ownerText.trimEnd()}\n[/UNTRUSTED JOB OUTPUT]`);
    expect((await host.execute(readOutput, { signal, requestApproval: deny })).content).toContain("(no new output)");
    expect(jobs.readForOwner(jobId, { limit: 4096 })?.text).toBe(ownerText);
    const refused = await makeHost("another-bot", threadId).execute(readOutput, { signal, requestApproval: deny });
    expect(refused.kind).toBe("error");
    expect(refused.content).not.toContain(ownerText.trimEnd());
    conversationDeleted = true;
    expect(jobs.readForOwner(jobId, { limit: 4096 })).toBeNull();
    expect(jobs.readForModel(jobId, 4096)).toBeNull();
    expect(spawn).not.toHaveBeenCalled();
  },
  55_000,
);
