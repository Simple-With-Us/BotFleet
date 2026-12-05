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
import { afterEach, expect, it } from "vitest";
import { z } from "zod";
import { WORKER_INTENTS } from "../shared/placement-worker-http.mjs";
import { PLACEMENT_WIRE_VERSION, type CapacitySample, type HostId } from "../shared/placement.ts";
import { PlacementLeaseService } from "./placement-leases.ts";
import { PlacementPayloadSpool } from "./placement-payloads.ts";
import { openPlacementStore, type PlacementStore } from "./placement-store.ts";
import { createWorkerRequestBoundary, type WorkerAuthorization } from "./placement-worker-auth.ts";
import { nodeHttpWorkerLink, PlacementWorkerClient } from "./placement-worker-client.ts";
import { createWorkerTransport } from "./placement-worker-routes.ts";

const controllerId: HostId = "server:11111111-1111-4111-8111-111111111111";
const workerId: HostId = "mac:22222222-2222-4222-8222-222222222222";
const sample: CapacitySample = { at: 1, cores: null, loadPerCore: null, ramTotalBytes: null, ramAvailableBytes: null, memoryPressure: null, memoryAvailablePercent: null, swapTotalBytes: null, swapUsedBytes: null, diskTotalBytes: null, diskFreeBytes: null, inodesTotal: null, inodesFree: null, dataVolume: null, rootDiskFreeBytes: null };
let store: PlacementStore | undefined; let server: Server | undefined; let dir = "";
afterEach(async () => {
  if (server) await new Promise((resolve) => { server?.close(resolve); });
  store?.close();
  if (dir) rmSync(dir, { recursive: true, force: true });
});

async function setup(link: typeof fetch) {
  dir = mkdtempSync(join(tmpdir(), "bf-contract-"));
  store = openPlacementStore(dir, controllerId);
  const service = new PlacementLeaseService({ hostId: controllerId, controller: { controllerId, epoch: 0 }, store, payloads: new PlacementPayloadSpool(dir) });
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
  await new Promise<void>((resolve) => server?.listen(0, "127.0.0.1", resolve));
  const { port } = z.object({ port: z.number() }).parse(server.address());
  const origin = `http://127.0.0.1:${port}`;
  const credential = { credentialId, secret };
  const client = new PlacementWorkerClient({ credential, workerHostId: workerId, audience: controllerId, controller: { controllerId, epoch: 0 }, baseUrl: origin, fetchImpl: link });
  return { service, client, origin, credential, refusals };
}

it("real client, real boundary, real lease service, over node:http", async () => {
  const { service, client } = await setup(nodeHttpWorkerLink());
  service.enqueue({ controllerId, epoch: 0, version: PLACEMENT_WIRE_VERSION, jobId: "job-1", botId: "b", threadId: "t", cwd: "/fixture", timeoutMs: 60_000, command: "printf ok" });
  expect(await client.register({ capabilities: ["shell"], sample })).toMatchObject({ outcome: "accepted" });
  expect(await client.heartbeat({ leases: [], admission: { admit: true }, sample })).toMatchObject({ outcome: "accepted" });
  const assigned = await client.assignment();
  expect(assigned).toMatchObject({ outcome: "accepted", reply: { accepted: true, lease: { jobId: "job-1", host: workerId } } });
  if (assigned.outcome !== "accepted" || !assigned.reply.accepted) throw new Error("no lease");
  const { leaseId } = assigned.reply.lease;
  const payload = await client.payload({ jobId: "job-1", leaseId });
  expect(payload).toMatchObject({ outcome: "accepted", reply: { command: "printf ok", cwd: "/fixture", timeoutMs: 60_000 } });
  expect(await client.stopReceipt({ jobId: "job-1", leaseId })).toMatchObject({ outcome: "accepted" });
  expect(await client.heartbeat({ leases: [leaseId], admission: { admit: true }, sample })).toMatchObject({ outcome: "accepted" });
  expect(await client.report({ jobId: "job-1", leaseId, status: "completed", exitCode: 0, signal: null, endedAt: 2000 })).toMatchObject({ outcome: "accepted" });
  // A report whose answer was lost is sent again and must not settle twice.
  expect(await client.report({ jobId: "job-1", leaseId, status: "completed", exitCode: 0, signal: null, endedAt: 2000 })).toMatchObject({ outcome: "accepted" });
  expect(service.job("job-1")?.status).toBe("completed");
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
      const diagnostic = error instanceof Error ? error.message.replaceAll(credential.secret, "[redacted]") : "Unknown test error";
      throw new Error(`Worker requests: ${observedIntents.join(", ") || "none"}. Redirect requests: ${redirectHits}. Refusals: ${refusals.join("; ") || "none"}.\n${diagnostic}`);
    } finally {
      await new Promise<void>((resolve) => redirector.close(() => resolve()));
    }
    expect(redirectHits).toBe(1);
    expect(service.job("swift-fixture-job")).toMatchObject({ status: "killed", host: workerId, placedReason: "needs xcodebuild" });
  },
  55_000,
);
