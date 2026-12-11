import { mkdtempSync, rmSync } from "node:fs";
import { request } from "node:http";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

import type { JsonValue } from "./schema.ts";
import { listenWebhookIngress, MAX_WEBHOOK_BODY_BYTES, webhookCredential, type WebhookIngress } from "./webhook-ingress.ts";
import { WebhookManager, type WebhookSecretVault } from "./webhooks.ts";

let dir: string;
let ingress: WebhookIngress;
let endpointId: string;
let secret: string;
let manager: WebhookManager;
const queued: Array<Record<string, unknown>> = [];
/** The fake vault behind the manager.  It keeps what the manager wrote so a
 *  test can deliver with it, and it never prints a value. */
const vaultValues = new Map<string, string>();

function fakeVault(): WebhookSecretVault {
  return {
    available: () => true,
    write: async (name, value) => {
      vaultValues.set(name, value);
    },
    location: (name) => ({
      provider: "infisical",
      projectId: "test-project",
      environment: "prod",
      path: "/botfleet",
      name,
    }),
  };
}

/** A created webhook plus the secret the vault holds for it.  The manager
 *  never hands the secret back, so a test reads it from the vault. */
async function createWebhook(manager: WebhookManager, input: JsonValue) {
  const result = await manager.create(input);
  return { ...result, secret: vaultValues.get(result.secretLocation.name) ?? "" };
}

/** The capability URL a sender that cannot set a header uses.  The secret
 *  still travels in the path; only the management API stopped handing it out. */
function capabilityUrl(baseUrl: string, endpointId: string, secret: string) {
  return `${baseUrl.replace(/\/$/, "")}/hooks/${endpointId}/${encodeURIComponent(secret)}`;
}
let admitting = true;
let activeAdmissions = 0;

beforeAll(async () => {
  dir = mkdtempSync(join(tmpdir(), "omb-webhook-ingress-"));
  manager = new WebhookManager({
    file: join(dir, "webhooks.json"),
    botState: () => "ready",
    secretVault: fakeVault(),
    enqueue: (input) => {
      queued.push(input);
      return { id: `run-${queued.length}` };
    },
  });
  const created = await createWebhook(manager, { name: "Build event", prompt: "Review the build", botId: "maus-1" });
  endpointId = created.webhook.endpointId;
  secret = created.secret;
  ingress = await listenWebhookIngress(manager, {
    port: 0,
    beginAdmission: () => {
      if (!admitting) return null;
      activeAdmissions += 1;
      return () => { activeAdmissions -= 1; };
    },
  });
});

afterAll(async () => {
  await new Promise<void>((resolve) => ingress.server.close(() => resolve()));
  rmSync(dir, { recursive: true, force: true });
});

/** A request line `fetch` would refuse to build, sent straight down the socket. */
async function rawPost(url: string): Promise<{ status: number }> {
  const { hostname, port, pathname } = new URL(url);
  return new Promise((resolve, reject) => {
    const req = request(
      { host: hostname, port: Number(port), path: pathname, method: "POST" },
      (res) => {
        res.resume();
        res.on("end", () => resolve({ status: res.statusCode ?? 0 }));
      },
    );
    req.on("error", reject);
    req.end("{}");
  });
}

/** Rejected rows recorded against the endpoint this suite created. */
function rejectedAttemptCount(): number {
  const id = manager.list().find((webhook) => webhook.endpointId === endpointId)?.id;
  return manager.listAttempts().filter((attempt) => attempt.webhookId === id && attempt.outcome === "rejected").length;
}

describe("webhook-only ingress", () => {
  it("returns 400 for a malformed doubled-slash URL without killing the receiver", async () => {
    const malformed = await fetch(`${ingress.baseUrl}//`);
    expect(malformed.status).toBe(400);
    expect((await fetch(`${ingress.baseUrl}/health`)).status).toBe(200);
  });

  it("exposes health but nothing from the main BotFleet API", async () => {
    const health = await fetch(`${ingress.baseUrl}/health`);
    expect(health.status).toBe(200);
    expect(await health.json()).toEqual({
      app: "botfleet-webhooks",
      ready: true,
      payloadDedupeSkips: manager.payloadDedupeSkipCount(),
    });
    expect((await fetch(`${ingress.baseUrl}/api/bots`)).status).toBe(404);
  });

  it("hands out an endpoint and a vault location, never a secret", () => {
    const credential = webhookCredential(ingress.baseUrl, endpointId, {
      provider: "infisical",
      projectId: "test-project",
      environment: "prod",
      path: "/botfleet",
      name: "WEBHOOK_SECRET_550E8400_E29B_41D4_A716_446655440000_V1",
    });
    expect(credential.endpointUrl).toBe(`${ingress.baseUrl}/hooks/${endpointId}`);
    expect(credential).not.toHaveProperty("secret");
    expect(credential).not.toHaveProperty("url");
  });

  it("accepts capability URLs and deduplicates retries", async () => {
    const url = capabilityUrl(ingress.baseUrl, endpointId, secret);
    const send = () => fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json", "idempotency-key": "delivery-1", "x-github-event": "push" },
      body: JSON.stringify({ ref: "main", id: "event-in-body" }),
    });
    const first = await send();
    expect(first.status).toBe(202);
    expect(await first.json()).toMatchObject({ accepted: true, duplicate: false, runId: "run-1" });
    const retry = await send();
    expect(retry.status).toBe(202);
    expect(await retry.json()).toMatchObject({ accepted: true, duplicate: true, runId: "run-1" });
    expect(queued).toHaveLength(1);
    expect(queued[0]?.prompt).toContain("Event: push");
    expect(activeAdmissions).toBe(0);
  });

  it("also accepts a bearer secret without putting it in the URL", async () => {
    const response = await fetch(`${ingress.baseUrl}/hooks/${endpointId}`, {
      method: "POST",
      headers: { authorization: `Bearer ${secret}`, "content-type": "application/x-www-form-urlencoded" },
      body: "ticket=42&priority=high",
    });
    expect(response.status).toBe(202);
    expect(queued.at(-1)?.prompt).toMatch(/"ticket"\s*:\s*"42"/);
  });

  it("refuses new deliveries while the runtime admission fence is held", async () => {
    admitting = false;
    try {
      const before = queued.length;
      const response = await fetch(capabilityUrl(ingress.baseUrl, endpointId, secret), {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ task: "must wait" }),
      });
      expect(response.status).toBe(503);
      expect(queued).toHaveLength(before);
      expect(activeAdmissions).toBe(0);
    } finally {
      admitting = true;
    }
  });

  it("deduplicates configured Sentry issue Request-ID deliveries while preserving distinct actions", async () => {
    const url = capabilityUrl(ingress.baseUrl, endpointId, secret);
    const before = queued.length;
    // Header names and Request-ID shape were verified in the configured
    // internal app's failed-delivery log.  IDs and payload below are synthetic.
    const send = (requestId: string, action: string, issueId = "fixture-issue") => fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json", "request-id": requestId, "sentry-hook-resource": "issue" },
      body: JSON.stringify({ action, data: { issue: { id: issueId } } }),
    });
    const first = await send("a".repeat(32), "resolved");
    expect(await first.json()).toMatchObject({ accepted: true, duplicate: false });
    expect(await (await send("a".repeat(32), "resolved")).json()).toMatchObject({ accepted: true, duplicate: true });
    expect(await (await send("b".repeat(32), "unresolved")).json()).toMatchObject({ accepted: true, duplicate: false });
    expect(await (await send("c".repeat(32), "resolved")).json()).toMatchObject({ accepted: true, duplicate: true });
    expect(await (await send("d".repeat(32), "resolved", "other-issue")).json()).toMatchObject({ accepted: true, duplicate: false });
    expect(queued).toHaveLength(before + 3);
  });

  it("retains PagerDuty x-webhook-id precedence and does not treat generic request IDs as deliveries", async () => {
    const url = capabilityUrl(ingress.baseUrl, endpointId, secret);
    const before = queued.length;
    const send = (headers: Record<string, string>, eventId: string) => fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json", ...headers },
      body: JSON.stringify({ event: { id: eventId } }),
    });
    expect(await (await send({ "x-webhook-id": "pd-delivery", "request-id": "d".repeat(32) }, "pd-1")).json()).toMatchObject({ duplicate: false });
    expect(await (await send({ "x-webhook-id": "pd-delivery", "request-id": "e".repeat(32) }, "pd-2")).json()).toMatchObject({ duplicate: true });
    expect(await (await send({ "request-id": "f".repeat(32) }, "pd-3")).json()).toMatchObject({ duplicate: false });
    expect(await (await send({ "request-id": "f".repeat(32) }, "pd-4")).json()).toMatchObject({ duplicate: false });
    expect(queued).toHaveLength(before + 3);
  });

  it("keeps distinct events that share a generic payload id and drops a normalized duplicate", async () => {
    const url = capabilityUrl(ingress.baseUrl, endpointId, secret);
    const before = queued.length;
    const skipsBefore = manager.payloadDedupeSkipCount();
    const send = (task: string) => fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ id: "shared-record", task }),
    });
    expect((await send("Handle this update")).status).toBe(202);
    expect((await send("Handle the other update")).status).toBe(202);
    const duplicate = await send("Handle this update");
    expect(duplicate.status).toBe(202);
    expect(await duplicate.json()).toMatchObject({ duplicate: true, runId: expect.any(String) });
    expect(queued).toHaveLength(before + 2);
    expect(manager.payloadDedupeSkipCount()).toBe(skipsBefore + 1);
    const health = await fetch(`${ingress.baseUrl}/health`);
    expect(await health.json()).toMatchObject({
      app: "botfleet-webhooks",
      ready: true,
      payloadDedupeSkips: manager.payloadDedupeSkipCount(),
    });
  });

  it("captures a verification event without queueing work", async () => {
    const created = await createWebhook(manager, { name: "Verify", prompt: "", botId: "maus-1", enabled: false, verificationPending: true });
    const before = queued.length;
    const response = await fetch(capabilityUrl(ingress.baseUrl, created.webhook.endpointId, created.secret), {
      method: "POST",
      headers: { "content-type": "application/json", "x-webhook-event": "support.created" },
      body: JSON.stringify({ task: "Triage ticket 42" }),
    });
    expect(response.status).toBe(202);
    expect(await response.json()).toMatchObject({ accepted: true, captured: true });
    expect(queued).toHaveLength(before);
    expect(manager.list().find((webhook) => webhook.id === created.webhook.id)).toMatchObject({ verificationPending: false, enabled: false });
  });

  it("rejects invalid credentials, malformed JSON and oversized bodies", async () => {
    const unauthorized = await fetch(`${ingress.baseUrl}/hooks/${endpointId}/wrong`, { method: "POST", body: "{}" });
    expect(unauthorized.status).toBe(401);

    const malformed = await fetch(`${ingress.baseUrl}/hooks/${endpointId}/${secret}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: "{",
    });
    expect(malformed.status).toBe(400);

    const oversized = await fetch(`${ingress.baseUrl}/hooks/${endpointId}/${secret}`, {
      method: "POST",
      headers: { "content-type": "text/plain" },
      body: "x".repeat(MAX_WEBHOOK_BODY_BYTES + 1),
    });
    expect(oversized.status).toBe(413);
    expect(manager.listAttempts().filter((attempt) => attempt.webhookId === manager.list().find((webhook) => webhook.endpointId === endpointId)?.id && attempt.outcome === "rejected").length).toBeGreaterThanOrEqual(3);
  });

  it("keeps multi-byte UTF-8 intact when the body splits across TCP chunks", async () => {
    // A raw socket is the only way to control TCP chunk boundaries; fetch
    // and http.request both coalesce small writes. A fresh endpoint keeps a
    // fresh rate bucket: the shared one is spent by the earlier tests.
    const own = await createWebhook(manager, { name: "UTF-8 probe", prompt: "Report the note", botId: "maus-1" });
    const url = new URL(capabilityUrl(ingress.baseUrl, own.webhook.endpointId, own.secret));
    const text = "héllo 🙂 wörld";
    const payload = Buffer.from(JSON.stringify({ note: text }), "utf8");
    const emojiAt = payload.indexOf(0xf0); // first byte of the 4-byte emoji
    expect(emojiAt).toBeGreaterThan(0);
    const first = payload.subarray(0, emojiAt + 2);
    const second = payload.subarray(emojiAt + 2);
    const raw = await new Promise<string>((resolve, reject) => {
      const socket = connect(Number(url.port), url.hostname);
      let response = "";
      socket.setEncoding("utf8");
      socket.on("data", (chunk) => (response += chunk));
      socket.on("end", () => resolve(response));
      socket.on("error", reject);
      socket.on("connect", () => {
        socket.write(
          `POST ${url.pathname} HTTP/1.1\r\nHost: ${url.host}\r\nContent-Type: application/json\r\nContent-Length: ${payload.length}\r\nConnection: close\r\n\r\n`,
        );
        socket.write(first);
        setTimeout(() => {
          socket.write(second);
          socket.end();
        }, 25);
      });
    });
    expect(raw.startsWith("HTTP/1.1 202")).toBe(true);
    const prompt = queued.at(-1)?.prompt as string;
    expect(prompt).toContain(text);
    expect(prompt).not.toContain("\uFFFD");
  });

  it("answers malformed percent-encoding in the path as a 4xx and never raises", async () => {
    // The raw path is what a real attacker sends; `fetch` would normalize a
    // well-formed escape, so this has to go out as a literal request line.
    const response = await rawPost(`${ingress.baseUrl}/hooks/${endpointId}/%E0%A4%A`);
    expect(response.status).toBeGreaterThanOrEqual(400);
    expect(response.status).toBeLessThan(500);
    expect(response.status).not.toBe(500);
  });

  it("throttles unauthenticated rejection rows so a bad-secret flood cannot flush the log", async () => {
    const before = rejectedAttemptCount();
    // 25 bad secrets, well past the 10-per-minute cap.
    for (let i = 0; i < 25; i += 1) {
      const response = await fetch(`${ingress.baseUrl}/hooks/${endpointId}/wrong-secret-${i}`, { method: "POST", body: "{}" });
      expect(response.status).toBe(401);
    }
    const recorded = rejectedAttemptCount() - before;
    expect(recorded).toBeLessThanOrEqual(10);
    expect(recorded).toBeGreaterThan(0);
  });

  // BF-2459: the Compiler's GitHub hook sends the event name in X-GitHub-Event.
  it("answers 202 and starts no run for GitHub deliveries a merged-pull-requests-only webhook filters", async () => {
    const compiler = await createWebhook(manager, {
      name: "Compiler",
      prompt: "Verify the merge.",
      botId: "maus-1",
      mergedPullRequestsOnly: true,
    });
    const url = capabilityUrl(ingress.baseUrl, compiler.webhook.endpointId, compiler.secret);
    const repository = { full_name: "Simple-With-Us/BotFleet", name: "BotFleet" };
    const send = (event: string, deliveryId: string, body: string) =>
      fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json", "x-github-event": event, "x-github-delivery": deliveryId },
        body,
      });
    const before = queued.length;

    const checkRun = await send(
      "check_run",
      "gh-check-run",
      JSON.stringify({ repository, action: "completed", check_run: { status: "completed", conclusion: "failure" } }),
    );
    expect(checkRun.status).toBe(202);
    expect(await checkRun.json()).toEqual({ accepted: true, deliveryId: "gh-check-run", duplicate: false, ignored: true });

    const unmerged = await send(
      "pull_request",
      "gh-pr-unmerged",
      JSON.stringify({ repository, action: "closed", pull_request: { number: 7, merged: false, merged_at: null } }),
    );
    expect(unmerged.status).toBe(202);
    expect(await unmerged.json()).toMatchObject({ accepted: true, ignored: true });
    expect(queued).toHaveLength(before);

    const mergedPr = await send(
      "pull_request",
      "gh-pr-merged",
      JSON.stringify({
        repository,
        action: "closed",
        pull_request: { number: 7, merged: true, merged_at: "2026-10-18T21:00:00Z" },
      }),
    );
    expect(mergedPr.status).toBe(202);
    const body = await mergedPr.json();
    expect(body).toMatchObject({ accepted: true, duplicate: false, deliveryId: "gh-pr-merged", runId: expect.any(String) });
    expect(body).not.toHaveProperty("ignored");
    expect(queued).toHaveLength(before + 1);
    expect(queued.at(-1)?.prompt).toContain("Event: pull_request");
    expect(manager.list().find((webhook) => webhook.id === compiler.webhook.id)).toMatchObject({
      deliveryCount: 1,
      ignoredCount: 2,
    });
  });
});

describe("webhook-only ingress fixed routes", () => {
  it("serves a mounted partner route (Linq) on the ingress listener, POST only, behind admission", async () => {
    const seen: string[] = [];
    let admit = true;
    const routed = await listenWebhookIngress(manager, {
      port: 0,
      beginAdmission: () => (admit ? () => {} : null),
      routes: {
        "/api/webhooks/linq": async (req, res) => {
          seen.push(req.method ?? "");
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify({ ok: true }));
        },
      },
    });
    try {
      const ok = await fetch(`${routed.baseUrl}/api/webhooks/linq`, { method: "POST", body: "{}" });
      expect(ok.status).toBe(200);
      expect(await ok.json()).toEqual({ ok: true });
      expect((await fetch(`${routed.baseUrl}/api/webhooks/linq`)).status).toBe(405);
      admit = false;
      expect((await fetch(`${routed.baseUrl}/api/webhooks/linq`, { method: "POST", body: "{}" })).status).toBe(503);
      expect(seen).toEqual(["POST"]);
      // Mounting a route does not open the rest of the app API.
      expect((await fetch(`${routed.baseUrl}/api/bots`)).status).toBe(404);
    } finally {
      await new Promise<void>((resolve) => routed.server.close(() => resolve()));
    }
  });
});
