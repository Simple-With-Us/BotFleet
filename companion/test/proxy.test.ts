// The sidecar in front of a real harness.
//
// These boot the actual server and talk to it through the actual proxy,
// because every bug this design can have lives in the seam between them and
// none of them are visible to a unit test. In particular: SSE arriving but
// never terminating an event, a resume cursor being dropped on the way
// through, and the harness's loopback gate rejecting a proxied request.
import { spawn, type ChildProcess } from "node:child_process";
import { createServer, request, type IncomingMessage, type Server } from "node:http";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

import { createProxyHandler } from "../src/proxy.ts";
import { createConnectedDeviceTracker } from "../src/connected-devices.ts";
import { isJsonObject, isJsonString } from "../src/json.ts";
import type { CompanionEndpoint } from "../src/endpoints.ts";
import { harnessReady } from "../../server/testing/harness-ready.ts";

const HERE = dirname(fileURLToPath(import.meta.url));

/** What the stand-in harness saw of the phone's audio request. */
interface SeenAudioRequest {
  method?: string;
  url?: string;
  contentType?: string;
  body: string;
}
const ROOT = join(HERE, "..", "..");

/** Ports nothing is listening on.
 *
 * Two requirements here pull against each other. The port has to be
 * *verified* free — picking at random and hoping fails whenever something
 * else is on it, and the failure reads as a bug in the code under test rather
 * than as bad luck. And it must not come from the operating system's own
 * ephemeral range, because a port the kernel hands out is a port the kernel
 * hands out again: anything opening an outbound socket between this probe
 * closing and the harness binding can take it.
 *
 * `listen(0)` — the obvious way to ask for a free port — gives exactly the
 * wrong half of that. It lands at 49152+ on macOS and Windows, which is that
 * churn, and it turned a rare collision into a reliable one. Only Linux
 * survived, its range starting higher up and quieter.
 *
 * So: candidates from a fixed range below every platform's dynamic range,
 * each verified by binding it, retried when taken. `span` reserves that many
 * consecutive ports — the harness opens a webhook receiver one above itself. */
const freePorts = async (span = 1): Promise<number> => {
  const hold = (port: number): Promise<Server> =>
    new Promise((resolve, reject) => {
      const server = createServer();
      server.once("error", reject);
      server.listen(port, "127.0.0.1", () => resolve(server));
    });

  for (let attempt = 0; attempt < 40; attempt++) {
    const candidate = 20_000 + Math.floor(Math.random() * 9_000);
    const held: Server[] = [];
    let free = true;
    for (let i = 0; i < span; i++) {
      try {
        held.push(await hold(candidate + i));
      } catch {
        free = false; // taken — somewhere else, then
        break;
      }
    }
    for (const server of held) await new Promise<void>((r) => server.close(() => r()));
    if (free) return candidate;
  }
  throw new Error(`could not find ${span} free consecutive ports`);
};

let HARNESS_PORT = 0;
let SIDECAR_PORT = 0;
let HARNESS = "";
let SIDECAR = "";

const TOKEN = "omb_test_token";
let harness: ChildProcess;
let sidecar: Server;
let home: string;
let stderr = "";
const connectedDevices = createConnectedDeviceTracker();

/** a request as a device makes it: a token, and a Host that is not loopback */
const device = async (
  method: string,
  path: string,
  opts: { token?: string | null; body?: unknown; headers?: Record<string, string> } = {},
): Promise<{ status: number; body: any; headers: Headers }> => {
  const token = opts.token === undefined ? TOKEN : opts.token;
  const res = await fetch(`${SIDECAR}${path}`, {
    method,
    headers: {
      ...(opts.body ? { "content-type": "application/json" } : {}),
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...opts.headers,
    },
    body: opts.body ? JSON.stringify(opts.body) : undefined,
  });
  const text = await res.text();
  let body: any = text;
  try {
    body = JSON.parse(text);
  } catch {
    /* not JSON */
  }
  return { status: res.status, body, headers: res.headers };
};

/** A bot made straight on the harness, the way the computer's own route makes
 * one, and its id.  `Response.json()` is `unknown` under the server tsconfig
 * (no DOM lib), so the shape is stated once here. */
const createHarnessBot = async (): Promise<string> => {
  const created = await fetch(`${HARNESS}/api/bots`, { method: "POST" });
  const made: { bot: { id: string } } = JSON.parse(await created.text());
  return made.bot.id;
};

/** raw request with a chosen Host header — fetch will not let us set one */
const withHost = (port: number, host: string, path = "/api/health", headers: Record<string, string> = {}) =>
  new Promise<number>((resolve, reject) => {
    const r = request({ hostname: "127.0.0.1", port, path, headers: { host, ...headers } }, (res) => {
      res.resume();
      resolve(res.statusCode ?? 0);
    });
    r.on("error", reject);
    r.end();
  });

beforeAll(async () => {
  // Three in a row, from one call: the harness, its webhook receiver one
  // above it, and the sidecar above that.
  //
  // One call rather than two, because two are not independent the way they
  // look. Each verifies its ports by binding and then releases them for the
  // real thing to take, so by the time a second call runs, the first call's
  // ports are free again — and free is exactly what it goes looking for. It
  // can hand back a port already spoken for, which is the collision this
  // helper exists to rule out.
  const base = await freePorts(3);
  HARNESS_PORT = base;
  SIDECAR_PORT = base + 2;
  HARNESS = `http://127.0.0.1:${HARNESS_PORT}`;
  SIDECAR = `http://127.0.0.1:${SIDECAR_PORT}`;

  home = mkdtempSync(join(tmpdir(), "companion-test-"));
  mkdirSync(join(home, ".botfleet"), { recursive: true });
  writeFileSync(
    join(home, ".botfleet", "config.json"),
    JSON.stringify({ instances: { ghost: { driver: "not-a-real-driver", displayName: "Ghost" } } }),
  );

  harness = spawn(process.execPath, [join(ROOT, "server", "index.ts")], {
    cwd: ROOT,
    env: {
      ...(process.env.PATH ? { PATH: process.env.PATH } : {}),
      ...(process.env.SystemRoot ? { SystemRoot: process.env.SystemRoot } : {}),
      HOME: home,
      USERPROFILE: home,
      OMB_PORT: String(HARNESS_PORT),
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  harness.stderr!.on("data", (c) => (stderr += c));

  // Generous, because a cold Windows or macOS runner is much slower than a
  // laptop at starting a Node process that strips types as it loads.
  const deadline = Date.now() + 45_000;
  for (;;) {
    try {
      // With a deadline of its own. A bare fetch to a port where something
      // accepts but never answers hangs forever, and the loop below never
      // gets to notice its own deadline — which is how a boot failure ends up
      // reported as "hook timed out" with nothing else to go on.
      if (await harnessReady(HARNESS, 2_000)) break;
    } catch {
      /* not up yet */
    }
    if (Date.now() > deadline) throw new Error(`harness never came up:\n${stderr}`);
    if (harness.exitCode !== null) throw new Error(`harness exited ${harness.exitCode}:\n${stderr}`);
    await new Promise((r) => setTimeout(r, 150));
  }

  sidecar = createServer(
    createProxyHandler({
      harnessPort: HARNESS_PORT,
      authenticate: (t) => (t === TOKEN ? { id: "d1", cloudDesktopAccess: true } : null),
      redeem: (code, deviceName) =>
        code === "424242"
          ? { token: TOKEN, device: { id: "d1", name: String(deviceName) } }
          : { error: "that code is not right" },
      serverName: () => "Test computer",
      connected: connectedDevices.open,
    }),
  );
  // Not `listen(port, host, resolve)` alone: a bind failure emits `error` and
  // never calls back, so the hook would sit there until the runner's timeout
  // and report nothing about why.
  await new Promise<void>((resolve, reject) => {
    sidecar.once("error", reject);
    sidecar.listen(SIDECAR_PORT, "127.0.0.1", () => resolve());
  });
}, 90_000);

afterAll(async () => {
  await new Promise<void>((r) => (sidecar ? sidecar.close(() => r()) : r()));
  harness?.kill("SIGTERM");
  await new Promise<void>((resolve) => {
    if (!harness || harness.exitCode !== null) return resolve();
    harness.on("close", () => resolve());
    // SIGKILL, then keep waiting for `close`. Resolving in the same tick as
    // the signal — which is what this did — starts deleting the home
    // directory out from under a process that has not died yet, and the
    // delete is what fails. A loaded CI runner loses that race; a laptop
    // wins it every time, which is why it reads as a phantom.
    setTimeout(() => harness.kill("SIGKILL"), 5_000).unref?.();
    // and a floor, so a process that somehow survives SIGKILL cannot hang
    // the suite instead
    setTimeout(resolve, 10_000).unref?.();
  });
  rmSync(home, { recursive: true, force: true });
});

describe("the sidecar in front of an unmodified harness", () => {
  it("reaches the harness with a Host the harness itself would refuse", async () => {
    // The premise of the whole design. Current upstream rejects a
    // non-loopback Host outright (DNS rebinding); a phone's Host is a LAN
    // address or a tailnet name and can never satisfy that. The sidecar
    // speaks to loopback as itself, so the device's Host never travels.
    //
    // Written so it passes against an older harness too: what is being
    // asserted is that the *sidecar* answers, whatever the harness's own
    // policy happens to be.
    expect(await withHost(SIDECAR_PORT, "macbook.tail1234.ts.net:8800", "/api/bots", {
      authorization: `Bearer ${TOKEN}`,
    })).toBe(200);
    expect(await withHost(SIDECAR_PORT, "192.168.1.42:8800", "/api/bots", {
      authorization: `Bearer ${TOKEN}`,
    })).toBe(200);
  });

  it("refuses anything carrying an Origin, before looking at the token", async () => {
    const { status } = await device("GET", "/api/bots", { headers: { origin: "https://evil.example" } });
    expect(status).toBe(403);
    // even a loopback origin, which the harness itself would allow
    const local = await device("GET", "/api/bots", { headers: { origin: `http://127.0.0.1:${HARNESS_PORT}` } });
    expect(local.status).toBe(403);
  });

  it("rejects an event stream revoked while upstream headers are pending", async () => {
    let valid = true;
    let sendHeaders = () => {};
    let signalUpstream = () => {};
    const upstreamReached = new Promise<void>((resolve) => {
      signalUpstream = resolve;
    });
    const delayedHarness = createServer((_req, res) => {
      sendHeaders = () => {
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.write("data: {}\n\n");
      };
      signalUpstream();
    });
    await new Promise<void>((resolve) => delayedHarness.listen(0, "127.0.0.1", resolve));
    const delayedHarnessPort = (delayedHarness.address() as { port: number }).port;
    const connections = createConnectedDeviceTracker();
    const delayedProxy = createServer(createProxyHandler({
      harnessPort: delayedHarnessPort,
      authenticate: () => valid ? { id: "phone-delayed", cloudDesktopAccess: false } : null,
      redeem: () => ({ error: "not pairing" }),
      serverName: () => "Test computer",
      connected: connections.open,
    }));
    await new Promise<void>((resolve) => delayedProxy.listen(0, "127.0.0.1", resolve));
    const delayedProxyPort = (delayedProxy.address() as { port: number }).port;

    try {
      const responsePending = fetch(`http://127.0.0.1:${delayedProxyPort}/api/events`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      await upstreamReached;
      valid = false;
      connections.disconnect("phone-delayed");
      sendHeaders();

      const response = await responsePending;
      expect(response.status).toBe(401);
      expect(connections.ids()).toEqual([]);
    } finally {
      await new Promise<void>((resolve) => delayedProxy.close(() => resolve()));
      await new Promise<void>((resolve) => delayedHarness.close(() => resolve()));
    }
  });

  it("requires a paired token", async () => {
    const unauthenticated = await device("GET", "/api/bots", { token: null });
    expect(unauthenticated.status).toBe(401);
    expect(unauthenticated.headers.get("cache-control")).toContain("no-store");
    expect(unauthenticated.headers.get("cloudflare-cdn-cache-control")).toBe("no-store");
    expect((await device("GET", "/api/bots", { token: "omb_wrong" })).status).toBe(401);
    expect((await device("GET", "/api/bots")).status).toBe(200);
  });

  it("serves a minimal, non-cacheable companion health identity", async () => {
    const health = await device("GET", "/api/health", { token: null });
    expect(health.status).toBe(200);
    // Readiness crosses the tunnel because the harness answers health before
    // it finishes booting; nothing else about the computer does.
    expect(health.body).toEqual({ app: "botfleet", ready: true });
    expect(health.headers.get("cache-control")).toBe("private, no-store");
    expect(health.headers.get("cdn-cache-control")).toBe("no-store");
    expect(JSON.stringify(health.body)).not.toContain("pid");
    expect(JSON.stringify(health.body)).not.toContain("static");
  });

  it("refuses what a device has no business doing, by default", async () => {
    // settings and credentials stay on the machine
    expect((await device("PUT", "/api/config", { body: { xai: { apiKey: "x" } } })).status).toBe(403);
    expect((await device("GET", "/api/devices")).status).toBe(403);
    expect((await device("GET", "/api/companion")).status).toBe(403);
    expect((await device("POST", "/api/local-computer/pull")).status).toBe(403);
    expect((await device("POST", "/api/local-computer/mode")).status).toBe(403);
    // the internal peer-comms API does not exist off-machine
    expect((await device("GET", "/api/internal/peers")).status).toBe(404);
    // nor does the desktop UI
    expect((await device("GET", "/")).status).toBe(404);
    // but reading config is fine — it is booleans, not keys
    expect((await device("GET", "/api/config")).status).toBe(200);
    // reading Local VM status scrubs viewer_url for companion clients, and mac-ssh can be toggled narrowly
    const vmStatus = await device("GET", "/api/local-computer");
    expect(vmStatus.status).toBe(200);
    expect(vmStatus.body.viewer_url ?? "").toBe("");
    const toggled = await device("PATCH", "/api/local-computer/mac-ssh", { body: { allowMacSsh: true, macSshAlias: "mac" } });
    expect(toggled.status).toBe(200);
    expect(toggled.body.localVm?.allowMacSsh).toBe(true);
    expect(toggled.body.localVm?.macSshAlias).toBe("mac");
    await device("PATCH", "/api/local-computer/mac-ssh", { body: { allowMacSsh: false } });

    // General-purpose PATCH routes can change execution policy, connected
    // apps, working directories and computer targets. The phone gets narrow
    // verbs instead, so a stolen device token cannot smuggle those fields.
    const { body } = await device("GET", "/api/bots");
    const botId = body.bots[0].id;
    // The bot PATCH is open only for roster organization (see
    // companion/test/bot-organize.test.ts), so an execution-policy field on
    // it is refused by the sidecar itself, before the harness sees it.
    const policy = await device("PATCH", `/api/bots/${botId}`, { body: { autoApprove: true } });
    expect(policy.status).toBe(403);
    expect(policy.body.error).toBe("autoApprove can only be changed in BotFleet on your computer");
    expect((await device("PATCH", `/api/groups/not-a-room`, { body: { unread: false } })).status).toBe(404);
  });

  it("enforces the paired profile field boundary before forwarding", async () => {
    const fleet = await device("GET", "/api/bots");
    const botId = fleet.body.bots[0].id;

    const safe = await device("PATCH", `/api/bots/${botId}/profile`, {
      body: { title: "Paired title", notifications: false },
    });
    expect(safe.status).toBe(200);
    expect(safe.body.bot).toMatchObject({ title: "Paired title", notifications: false });

    for (const field of ["composio", "userNotes"]) {
      const denied = await device("PATCH", `/api/bots/${botId}/profile`, {
        body: { title: "must not apply", [field]: true },
      });
      expect(denied.status, field).toBe(403);
      expect(denied.body.error, field).toContain("on your computer");
    }

    const unchanged = await device("GET", "/api/bots");
    expect(unchanged.body.bots.find((bot: { id: string }) => bot.id === botId).title).toBe("Paired title");
  });

  it("lets the phone switch cloud and Local VM, and leaves This Mac to the computer", async () => {
    const botId = await createHarnessBot();
    const profile = (body: Record<string, unknown>) => device("PATCH", `/api/bots/${botId}/profile`, { body });
    const botNow = async () =>
      (await device("GET", "/api/bots")).body.bots.find((bot: { id: string }) => bot.id === botId);
    const thisMacRefusal = "This Mac can only be turned on or off in BotFleet on your computer";
    try {
      // A new bot is on Auto (no list stored).  The phone cannot hand it This
      // Mac from there either.
      expect((await botNow()).computers ?? null).toBeNull();
      const fromAuto = await profile({ computers: ["local"] });
      expect(fromAuto.status).toBe(403);
      expect(fromAuto.body.error).toBe(thisMacRefusal);

      // Cloud and Local VM are the phone's to switch, through the same
      // validation the desktop gets, and the stored bot carries the result.
      const switched = await profile({ computers: ["cloud", "vm"] });
      expect(switched.status).toBe(200);
      expect(switched.body.bot.computers).toEqual(["cloud", "vm"]);
      expect((await profile({ computers: ["vm", "vm"] })).body.bot.computers).toEqual(["vm"]);
      expect((await profile({ computers: [] })).body.bot.computers).toEqual([]);
      expect((await profile({ computers: ["laptop"] })).status).toBe(400);

      // Handing a bot the person's real desktop is not.  Refused with the
      // harness's own sentence, and nothing is written, including the
      // unguarded field that rode along in the same request.
      const added = await profile({ title: "must not apply", computers: ["vm", "local"] });
      expect(added.status).toBe(403);
      expect(added.body.error).toBe(thisMacRefusal);
      const afterRefusal = await botNow();
      expect(afterRefusal.computers).toEqual([]);
      expect(afterRefusal.title).not.toBe("must not apply");

      // The Mac grants it (through the desktop's own route), and from then
      // on the phone keeps it while it switches the rest.  Taking it away is
      // refused the same way.
      const granted = await fetch(`${HARNESS}/api/bots/${botId}`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ computers: ["vm", "local"] }),
      });
      expect(granted.status).toBe(200);
      const kept = await profile({ computers: ["cloud", "vm", "local"] });
      expect(kept.status).toBe(200);
      expect(kept.body.bot.computers).toEqual(["cloud", "vm", "local"]);
      const dropped = await profile({ computers: ["cloud", "vm"] });
      expect(dropped.status).toBe(403);
      expect(dropped.body.error).toBe(thisMacRefusal);
      expect((await botNow()).computers).toEqual(["cloud", "vm", "local"]);
    } finally {
      await fetch(`${HARNESS}/api/bots/${botId}`, { method: "DELETE" });
    }
  });

  it("lets the phone set Auto Mode, Auto Review, peer-contact approval and Bypass Permissions, but not put a bot that can use This Mac in Auto Mode", async () => {
    // Owner ruling 2026-10-09: bots get bypass permissions from the phone too.
    // Host control stays the computer's: Auto Mode is the one switch that lets
    // a click on the real desktop go unasked, and the warning dialog for that
    // pair is the Mac's.  Bypass never answers a host-control request
    // (server/auto-approve.ts), so it is the phone's on every bot.
    const botId = await createHarnessBot();
    const profile = (body: Record<string, unknown>) => device("PATCH", `/api/bots/${botId}/profile`, { body });
    const botNow = async () =>
      (await device("GET", "/api/bots")).body.bots.find((bot: { id: string }) => bot.id === botId);
    const loopback = (body: Record<string, unknown>) =>
      fetch(`${HARNESS}/api/bots/${botId}`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
      });
    const autoOnThisMac =
      "Auto Mode can only be turned on in BotFleet on your computer for a bot that can use This Mac";
    try {
      // A new bot is on Auto, which on a Mac may reach the desktop.  Name its
      // sandboxed computers so the answer does not depend on the machine
      // running this test.
      expect((await profile({ computers: ["cloud", "vm"] })).status).toBe(200);

      const set = await profile({
        autoApprove: true,
        autoReview: "enforce",
        approvePeerComms: true,
        bypassPermissions: true,
      });
      expect(set.status).toBe(200);
      expect(set.body.bot).toMatchObject({
        autoApprove: true,
        autoReview: "enforce",
        approvePeerComms: true,
        bypassPermissions: true,
      });
      expect(await botNow()).toMatchObject({ autoApprove: true, bypassPermissions: true, autoReview: "enforce" });

      // The values are the harness's to validate, and a bad one writes nothing.
      for (const bad of [{ autoApprove: "yes" }, { bypassPermissions: 1 }, { autoReview: "always" }, { approvePeerComms: null }]) {
        const refused = await profile({ title: "must not apply", ...bad });
        expect(refused.status, JSON.stringify(bad)).toBe(400);
      }
      expect((await botNow()).title).not.toBe("must not apply");

      // Off is always the phone's to do.
      const off = await profile({ autoApprove: false, bypassPermissions: false, autoReview: "off", approvePeerComms: false });
      expect(off.status).toBe(200);
      expect(await botNow()).toMatchObject({ autoApprove: false, bypassPermissions: false, autoReview: "off" });

      // The computer hands the bot This Mac.  The phone still cannot put it in
      // Auto Mode, and nothing in the same save is written.
      expect((await loopback({ computers: ["vm", "local"] })).status).toBe(200);
      const refused = await profile({ title: "must not apply", autoApprove: true, bypassPermissions: true });
      expect(refused.status).toBe(403);
      expect(refused.body.error).toBe(autoOnThisMac);
      const afterRefusal = await botNow();
      expect(afterRefusal.title).not.toBe("must not apply");
      expect(afterRefusal.autoApprove).not.toBe(true);
      expect(afterRefusal.bypassPermissions).not.toBe(true);
      // Bypass, review mode and peer-contact approval do not let a click on
      // the desktop go unasked, so they stay the phone's on this bot too.
      const others = await profile({ bypassPermissions: true, autoReview: "shadow", approvePeerComms: true });
      expect(others.status).toBe(200);
      expect(others.body.bot).toMatchObject({ bypassPermissions: true, autoReview: "shadow", approvePeerComms: true });
      // Bypass is not a stand-in for the Mac's warning: a bot in bypass is not
      // "already in Auto Mode", so Auto Mode is still refused.
      const stillRefused = await profile({ autoApprove: true });
      expect(stillRefused.status).toBe(403);
      expect(stillRefused.body.error).toBe(autoOnThisMac);
      // Taking This Mac away is still refused, as before.
      const dropped = await profile({ computers: ["vm"], bypassPermissions: false });
      expect(dropped.status).toBe(403);
      expect(dropped.body.error).toBe("This Mac can only be turned on or off in BotFleet on your computer");
      expect((await botNow()).bypassPermissions).toBe(true);

      // The phone-set bypass is not a stand-in on the computer's own route
      // either: Auto Mode without the acknowledgement is refused there too,
      // and the dialog's request, which carries it, is accepted.
      const unacknowledged = await loopback({ autoApprove: true });
      expect(unacknowledged.status).toBe(400);
      expect(JSON.parse(await unacknowledged.text())).toEqual({
        error: "Auto mode on this computer requires confirming the warning first (acknowledgeLocalAuto)",
      });
      expect((await botNow()).autoApprove).not.toBe(true);
      // A rename or re-save that does not turn Auto Mode on is left alone.
      expect((await loopback({ title: "renamed on the computer" })).status).toBe(200);

      // The computer answers its own warning.  A bot it put in Auto Mode on
      // This Mac keeps the phone's switches: re-saving is not a new pair.
      const acknowledged = await loopback({ autoApprove: true, acknowledgeLocalAuto: true });
      expect(acknowledged.status).toBe(200);
      expect((await profile({ autoApprove: true })).status).toBe(200);
      expect((await profile({ autoApprove: false, bypassPermissions: false })).status).toBe(200);
      // Off, then on again, is a new pair: the Mac's dialog again.
      const again = await profile({ autoApprove: true });
      expect(again.status).toBe(403);
      expect(again.body.error).toBe(autoOnThisMac);
      expect((await profile({ bypassPermissions: true })).status).toBe(200);
    } finally {
      await fetch(`${HARNESS}/api/bots/${botId}`, { method: "DELETE" });
    }
  });

  it("lets the phone point a bot at a folder the computer already shares, and no other", async () => {
    const shared = join(home, "projects", "shared");
    const other = join(home, "projects", "other");
    mkdirSync(join(shared, "sub"), { recursive: true });
    mkdirSync(other, { recursive: true });
    const made = createHarnessBot;
    const lead = await made();
    const botId = await made();
    const profile = (body: Record<string, unknown>) => device("PATCH", `/api/bots/${botId}/profile`, { body });
    const botNow = async () =>
      (await device("GET", "/api/bots")).body.bots.find((bot: { id: string }) => bot.id === botId);
    try {
      // The computer (straight to the harness, no phone stamp) grants a folder.
      const granted = await fetch(`${HARNESS}/api/bots/${lead}`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ cwd: shared }),
      });
      expect(granted.status).toBe(200);

      // The phone may reuse it, or narrow to something inside it.
      expect((await profile({ cwd: shared })).body.bot.cwd).toBe(shared);
      expect((await profile({ cwd: join(shared, "sub") })).body.bot.cwd).toBe(join(shared, "sub"));

      // It may not introduce a folder.  The 403 names the folder and where to
      // choose it, and nothing rides through, including the field that was
      // fine on its own.
      const refused = await profile({ name: "must not apply", cwd: other });
      expect(refused.status).toBe(403);
      expect(refused.body.error).toContain(other);
      expect(refused.body.error).toContain("pick it in BotFleet on your computer");
      expect((await botNow()).cwd).toBe(join(shared, "sub"));
      expect((await botNow()).name).not.toBe("must not apply");

      // A folder that is not there is the same 400 the desktop gets, and
      // clearing is always allowed.
      expect((await profile({ cwd: join(home, "projects", "missing") })).status).toBe(400);
      expect((await profile({ cwd: shared + "/../other" })).status).toBe(403);
      const cleared = await profile({ cwd: "" });
      expect(cleared.status).toBe(200);
      expect((await botNow()).cwd ?? null).toBeNull();

      // The desktop is at the keyboard, so the same route unconfined from
      // loopback accepts a folder no bot holds yet.
      const unconfined = await fetch(`${HARNESS}/api/bots/${botId}/profile`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ cwd: other }),
      });
      expect(unconfined.status).toBe(200);
    } finally {
      await fetch(`${HARNESS}/api/bots/${botId}`, { method: "DELETE" });
      await fetch(`${HARNESS}/api/bots/${lead}`, { method: "DELETE" });
    }
  });

  it("makes a room with its folder, bulletin and responder in one request, or makes nothing", async () => {
    const shared = join(home, "projects", "room-shared");
    const other = join(home, "projects", "room-other");
    mkdirSync(shared, { recursive: true });
    mkdirSync(other, { recursive: true });
    const botId = await createHarnessBot();
    const roomCount = async () => Number((await device("GET", "/api/bots")).body.groups.length);
    let roomId: string | undefined;
    try {
      const grant = await fetch(`${HARNESS}/api/bots/${botId}`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ cwd: shared }),
      });
      expect(grant.status).toBe(200);
      const before = await roomCount();

      // Each refusal leaves the fleet as it was: no half-made room.
      const outside = await device("POST", "/api/groups", {
        body: { memberIds: [botId], name: "Refused", cwd: other, bulletin: "Ship it" },
      });
      expect(outside.status).toBe(403);
      expect(outside.body.error).toContain("pick it in BotFleet on your computer");
      const badResponder = await device("POST", "/api/groups", {
        body: { memberIds: [botId], defaultResponder: { kind: "member", botId: "not-a-bot" } },
      });
      expect(badResponder.status).toBe(400);
      const longBulletin = await device("POST", "/api/groups", {
        body: { memberIds: [botId], bulletin: "x".repeat(12_001) },
      });
      expect(longBulletin.status).toBe(400);
      const missing = await device("POST", "/api/groups", {
        body: { memberIds: [botId], cwd: join(home, "projects", "missing") },
      });
      expect(missing.status).toBe(400);
      // The shapes are parsed at the boundary: a wrong type is a 400 that
      // names the field, never a half-made room or a coerced value.
      const badInputs: Array<{ body: Record<string, unknown>; error: string }> = [
        { body: { bulletin: 7 }, error: "bulletin must be a string" },
        { body: { bulletin: "x".repeat(12_001) }, error: "bulletin must be at most 12000 characters" },
        { body: { defaultResponder: "everyone" }, error: "invalid default responder" },
        { body: { defaultResponder: { kind: "somebody" } }, error: "invalid default responder" },
        { body: { defaultResponder: { kind: "member" } }, error: "invalid default responder" },
        { body: { cwd: 7 }, error: "cwd must be a string" },
      ];
      for (const wrong of badInputs) {
        const refused = await device("POST", "/api/groups", { body: { memberIds: [botId], ...wrong.body } });
        expect(refused.status, JSON.stringify(wrong.body)).toBe(400);
        expect(refused.body.error, JSON.stringify(wrong.body)).toBe(wrong.error);
      }
      expect(await roomCount()).toBe(before);

      const made = await device("POST", "/api/groups", {
        body: {
          memberIds: [botId],
          name: "Planning",
          cwd: shared,
          bulletin: "Ship it",
          defaultResponder: { kind: "mentions" },
        },
      });
      expect(made.status).toBe(201);
      roomId = made.body.group.id;
      expect(made.body.group).toMatchObject({
        name: "Planning",
        cwd: shared,
        bulletin: "Ship it",
        defaultResponder: { kind: "mentions" },
      });
      expect(await roomCount()).toBe(before + 1);

      // A room made with none of that is the room it always was.
      const plain = await device("POST", "/api/groups", { body: { memberIds: [botId] } });
      expect(plain.status).toBe(201);
      expect(plain.body.group.cwd ?? null).toBeNull();
      await fetch(`${HARNESS}/api/groups/${plain.body.group.id}`, { method: "DELETE" });
    } finally {
      if (roomId) await fetch(`${HARNESS}/api/groups/${roomId}`, { method: "DELETE" });
      await fetch(`${HARNESS}/api/bots/${botId}`, { method: "DELETE" });
    }
  });

  it("lets the phone set the tool-round budget", async () => {
    const botId = await createHarnessBot();
    try {
      const set = await device("PATCH", `/api/bots/${botId}/profile`, { body: { maxToolRounds: 40 } });
      expect(set.status).toBe(200);
      expect(set.body.bot.maxToolRounds).toBe(40);
      const cleared = await device("PATCH", `/api/bots/${botId}/profile`, { body: { maxToolRounds: null } });
      expect(cleared.status).toBe(200);
      expect(cleared.body.bot.maxToolRounds ?? null).toBeNull();
    } finally {
      await fetch(`${HARNESS}/api/bots/${botId}`, { method: "DELETE" });
    }
  });

  it("lets the phone set its own voice without wiping the Mac's", async () => {
    const fleet = await device("GET", "/api/bots");
    const botId = fleet.body.bots[0].id;
    try {
      // The Mac (straight to the harness) picks a Personal Voice for itself.
      const mac = await fetch(`${HARNESS}/api/bots/${botId}/profile`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ voices: { mac: "personal:mac-voice" } }),
      });
      expect(mac.status).toBe(200);

      // The phone sets only its own device through the sidecar.
      const phone = await device("PATCH", `/api/bots/${botId}/profile`, {
        body: { voices: { iphone: "English_Graceful_Lady" } },
      });
      expect(phone.status).toBe(200);
      expect(phone.body.bot.voices).toEqual({ mac: "personal:mac-voice", iphone: "English_Graceful_Lady" });

      const malformed = await device("PATCH", `/api/bots/${botId}/profile`, { body: { voices: { watch: "vx" } } });
      expect(malformed.status).toBe(400);
      expect(malformed.body.error).toBe("voices only accepts mac and iphone, not watch");

      const cleared = await device("PATCH", `/api/bots/${botId}/profile`, { body: { voices: null } });
      expect(cleared.status).toBe(200);
      // null on the wire, so a client merging bot frames drops its stale copy
      expect(cleared.body.bot.voices).toBeNull();
    } finally {
      await device("PATCH", `/api/bots/${botId}/profile`, { body: { voices: null } });
    }
  });

  it("carries a clip that is not ready yet back to the phone as retryable", async () => {
    let seenUrl = "";
    const clipHarness = createServer((req, res) => {
      seenUrl = req.url ?? "";
      res.writeHead(425, { "content-type": "application/json", "retry-after": "1", "cache-control": "no-store" });
      res.end(JSON.stringify({ error: "This voice clip is still being prepared.", retryable: true, ready: 1, total: 3 }));
    });
    await new Promise<void>((resolve) => clipHarness.listen(0, "127.0.0.1", resolve));
    // SAFETY: a server listening on a TCP port reports an AddressInfo, not a pipe name.
    const clipHarnessPort = (clipHarness.address() as { port: number }).port;
    const clipProxy = createServer(createProxyHandler({
      harnessPort: clipHarnessPort,
      authenticate: () => ({ id: "phone-clip", cloudDesktopAccess: false }),
      redeem: () => ({ error: "not pairing" }),
      serverName: () => "Test computer",
    }));
    await new Promise<void>((resolve) => clipProxy.listen(0, "127.0.0.1", resolve));
    // SAFETY: a server listening on a TCP port reports an AddressInfo, not a pipe name.
    const clipProxyPort = (clipProxy.address() as { port: number }).port;
    try {
      const response = await fetch(`http://127.0.0.1:${clipProxyPort}/api/threads/th_1/messages/msg_1/audio/1?device=iphone`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      expect(response.status).toBe(425);
      expect(response.headers.get("retry-after")).toBe("1");
      expect(await response.json()).toMatchObject({ retryable: true, ready: 1, total: 3 });
      // The device query reaches the harness intact.
      expect(seenUrl).toBe("/api/threads/th_1/messages/msg_1/audio/1?device=iphone");
    } finally {
      await new Promise<void>((resolve) => clipProxy.close(() => resolve()));
      await new Promise<void>((resolve) => clipHarness.close(() => resolve()));
    }
  });

  it("carries the phone's audio request body to the harness intact", async () => {
    // The iPhone names its device and asks for progressive clips in the
    // POST body.  Dropped on the way, the harness would read `{}`, speak the
    // shared voice, and block on every clip again, with nothing failing.
    let seen: SeenAudioRequest = { body: "" };
    const audioHarness = createServer((req, res) => {
      const chunks: Buffer[] = [];
      req.on("data", (chunk: Buffer) => chunks.push(chunk));
      req.on("end", () => {
        seen = {
          method: req.method,
          url: req.url,
          contentType: req.headers["content-type"],
          body: Buffer.concat(chunks).toString("utf8"),
        };
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ audio: [], voiceText: "Hi.", utterances: ["Hi."], total: 1, complete: false, voice: "vx" }));
      });
    });
    await new Promise<void>((resolve) => audioHarness.listen(0, "127.0.0.1", resolve));
    // SAFETY: a server listening on a TCP port reports an AddressInfo, not a pipe name.
    const audioHarnessPort = (audioHarness.address() as { port: number }).port;
    const audioProxy = createServer(createProxyHandler({
      harnessPort: audioHarnessPort,
      authenticate: () => ({ id: "phone-audio", cloudDesktopAccess: false }),
      redeem: () => ({ error: "not pairing" }),
      serverName: () => "Test computer",
    }));
    await new Promise<void>((resolve) => audioProxy.listen(0, "127.0.0.1", resolve));
    // SAFETY: a server listening on a TCP port reports an AddressInfo, not a pipe name.
    const audioProxyPort = (audioProxy.address() as { port: number }).port;
    try {
      const response = await fetch(`http://127.0.0.1:${audioProxyPort}/api/threads/th_1/messages/msg_1/audio`, {
        method: "POST",
        headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" },
        body: JSON.stringify({ device: "iphone", progressive: true }),
      });
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({ total: 1, complete: false, voice: "vx" });
      expect(seen.method).toBe("POST");
      expect(seen.url).toBe("/api/threads/th_1/messages/msg_1/audio");
      // The harness 415s a JSON body without its content type.
      expect(seen.contentType).toBe("application/json");
      expect(JSON.parse(seen.body)).toEqual({ device: "iphone", progressive: true });
    } finally {
      await new Promise<void>((resolve) => audioProxy.close(() => resolve()));
      await new Promise<void>((resolve) => audioHarness.close(() => resolve()));
    }
  });

  it("rejects non-object profile bodies at the sidecar boundary", async () => {
    const fleet = await device("GET", "/api/bots");
    const botId = fleet.body.bots[0].id;

    for (const body of ["title", ["title"]]) {
      const denied = await device("PATCH", `/api/bots/${botId}/profile`, { body });
      expect(denied.status).toBe(400);
      expect(denied.body.error).toContain("JSON object");
    }
  });

  it("lets a device answer an approval, and manage its own chats", async () => {
    // The approval path is the product: a card raised on the computer,
    // answered on the phone, and the bot carries on. What is checked here is
    // that the allowlist carries these routes to the harness at all — the
    // harness's own "no such pending request" is proof it arrived, and is a
    // far better signal than a 403 from the sidecar would be.
    //
    // Worth pinning separately from sending a message, because these are the
    // routes a default-deny allowlist is most likely to omit by accident.
    const { body } = await device("GET", "/api/bots");
    const bot = body.bots[0];

    for (const [method, path, payload] of [
      ["POST", `/api/threads/${bot.threadId}/respond`, { requestId: "nope", behavior: "allow" }],
      ["POST", `/api/bots/${bot.id}/messages`, { text: "hello from a test" }],
      ["POST", `/api/bots/${bot.id}/interrupt`, undefined],
      ["POST", `/api/bots/${bot.id}/read`, undefined],
    ] as const) {
      const res = await device(method, path, payload ? { body: payload } : {});
      // whatever the harness decides, the sidecar must not be the one saying no
      expect(res.status, `${method} ${path} was blocked by the sidecar`).not.toBe(403);
      expect(res.status, `${method} ${path} never reached the harness`).not.toBe(404);
    }
  });

  it("carries a room interrupt task guard through the sidecar", async () => {
    const fleet = await device("GET", "/api/bots");
    const bot = fleet.body.bots[0];
    const created = await device("POST", "/api/groups", {
      body: { name: "Interrupt safety", memberIds: [bot.id] },
    });
    expect(created.status).toBe(201);
    const room = created.body.group;

    const stale = await device("POST", `/api/groups/${room.id}/interrupt`, {
      body: { threadId: "stale-room-task" },
    });
    expect(stale.status).toBe(409);
    expect(stale.body.error).toContain("switched tasks");

    const exact = await device("POST", `/api/groups/${room.id}/interrupt`, {
      body: { threadId: room.threadId },
    });
    expect(exact.status).toBe(200);
  });

  it("does not let a phone widen Auto, but does carry a connector authorize to the harness", async () => {
    const { body } = await device("GET", "/api/bots");
    const bot = body.bots[0];
    const alwaysAllow = await device("POST", `/api/bots/${bot.id}/always-allow`, {
      body: { allowKey: "Bash" },
    });
    expect(alwaysAllow.status).toBe(404);
    expect(alwaysAllow.body.error).toMatch(/no route/);

    // Connected apps have phone parity now (routes.ts explains why).  As with
    // the reachability cases above, what matters is that the sidecar is not
    // the one saying no: whatever this unconfigured fake harness answers, it
    // must have been the harness that answered.
    const authorize = await device("POST", "/api/connectors/slack/authorize", {
      body: {},
    });
    expect(authorize.status).not.toBe(403);
    expect(authorize.status).not.toBe(404);

    // Detaching one account rides the same allowlist; removing a whole
    // connected app is still the computer's job.
    const detach = await device("DELETE", "/api/connectors/slack/accounts/ca_123");
    expect(detach.status).not.toBe(403);
    expect(detach.status).not.toBe(404);

    const removeApp = await device("DELETE", "/api/connectors/slack");
    expect(removeApp.status).toBe(403);
    expect(removeApp.body.error).toMatch(/on your computer/);
  });

  it("never passes the provider session cursors through", async () => {
    const listed = await device("GET", "/api/bots");
    expect(listed.status).toBe(200);
    expect(JSON.stringify(listed.body)).not.toContain("resumeCursors");
    for (const bot of listed.body.bots) {
      expect(bot).not.toHaveProperty("resumeCursors");
      for (const task of bot.tasks ?? []) expect(task).not.toHaveProperty("resumeCursors");
    }

    // Whether the harness sent any is deliberately NOT asserted: some
    // versions leak them, some do not, and the sidecar scrubs either way.
    // Asserting on the harness's behaviour here would make this test pass
    // or fail on which harness happens to be checked out. That the scrubber
    // is not a no-op is pinned in wire.test.ts, against a payload built to
    // contain them.
  });

  it("streams events through, terminated and scrubbed, keeping the resume cursor", async () => {
    const controller = new AbortController();
    const res = await fetch(`${SIDECAR}/api/events`, {
      headers: { accept: "text/event-stream", authorization: `Bearer ${TOKEN}` },
      signal: controller.signal,
    });
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toContain("text/event-stream");
    expect(res.headers.get("cache-control")).toContain("no-store");
    expect(connectedDevices.ids()).toEqual(["d1"]);

    const reader = res.body!.getReader();
    const decoder = new TextDecoder();
    let buffered = "";
    /** read until `want` finds a complete event, or give up */
    const nextEvent = async (want: (event: string) => boolean): Promise<string | null> => {
      const deadline = Date.now() + 10_000;
      for (;;) {
        let boundary = buffered.indexOf("\n\n");
        while (boundary >= 0) {
          const event = buffered.slice(0, boundary);
          buffered = buffered.slice(boundary + 2);
          if (want(event)) return event;
          boundary = buffered.indexOf("\n\n");
        }
        if (Date.now() > deadline) return null;
        const { value, done } = await reader.read();
        if (done) return null;
        buffered += decoder.decode(value, { stream: true });
      }
    };

    try {
      // The blank-line terminator is the thing worth asserting: an SSE
      // transform that normalises whitespace produces a stream that parses
      // to nothing while looking perfectly healthy at both ends.
      const hello = await nextEvent((e) => e.includes('"kind":"hello"'));
      expect(hello).not.toBeNull();
      expect(JSON.parse(hello!.replace(/^data:\s*/, ""))).toMatchObject({ kind: "hello" });

      // A broadcast frame, which is the one that carries `id:` — the resume
      // cursor. Rewriting the payload must not disturb it.
      const { body } = await device("GET", "/api/bots");
      const botId = body.bots[0].id;
      await device("POST", `/api/bots/${botId}/read`);

      const frame = await nextEvent((e) => e.startsWith("id: "));
      expect(frame).not.toBeNull();
      expect(frame).toMatch(/^id: [0-9a-f]+:\d+\n/);
      expect(frame).not.toContain("resumeCursors");
    } finally {
      controller.abort();
      const cleanupDeadline = Date.now() + 2_000;
      while (connectedDevices.ids().length && Date.now() < cleanupDeadline) {
        await new Promise((resolve) => setTimeout(resolve, 10));
      }
      expect(connectedDevices.ids()).toEqual([]);
    }
  });

  it("says the harness is down rather than hanging, when it is", async () => {
    const orphan = createServer(
      createProxyHandler({
        harnessPort: 1,
        authenticate: () => ({ cloudDesktopAccess: true }),
        redeem: () => ({ error: "no" }),
        serverName: () => "Test computer",
      }),
    );
    await new Promise<void>((r) => orphan.listen(0, "127.0.0.1", r));
    const port = (orphan.address() as { port: number }).port;
    try {
      const res = await fetch(`http://127.0.0.1:${port}/api/bots`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      expect(res.status).toBe(502);
      expect(((await res.json()) as { error: string }).error).toContain("not running");
    } finally {
      await new Promise<void>((r) => orphan.close(() => r()));
    }
  });

  // A harness that is *down* is the easy case — the connection is refused and
  // the phone hears about it immediately. A harness that accepts the socket
  // and then says nothing is the case with no natural end: `http.request` has
  // no deadline for the headers phase, so without one the phone waits on a
  // spinner until the person kills the app.
  it("gives up on a harness that accepts a connection and then goes quiet", async () => {
    const mute = createServer(() => {
      /* accepted, and deliberately never answered */
    });
    await new Promise<void>((r) => mute.listen(0, "127.0.0.1", r));
    const mutePort = (mute.address() as { port: number }).port;
    const stalled = createServer(
      createProxyHandler({
        harnessPort: mutePort,
        authenticate: () => ({ cloudDesktopAccess: true }),
        redeem: () => ({ error: "no" }),
        serverName: () => "Test computer",
        // the shipped value is 30s; the behaviour under test is the same one
        headersTimeoutMs: 300,
      }),
    );
    await new Promise<void>((r) => stalled.listen(0, "127.0.0.1", r));
    const port = (stalled.address() as { port: number }).port;
    try {
      const started = Date.now();
      const res = await fetch(`http://127.0.0.1:${port}/api/bots`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      expect(res.status).toBe(504);
      expect(((await res.json()) as { error: string }).error).toContain("did not respond");
      expect(Date.now() - started).toBeLessThan(5_000);
    } finally {
      mute.closeAllConnections?.();
      await new Promise<void>((r) => mute.close(() => r()));
      await new Promise<void>((r) => stalled.close(() => r()));
    }
  });

  // A phone that walks out of range mid-download leaves the harness talking
  // to nobody. The SSE path already hung up on the upstream; these two did
  // not, so a large response kept being produced — and, on the JSON path,
  // kept being buffered.
  it("hangs up on the harness when the device disappears", async () => {
    let upstreamClosed: () => void;
    let upstreamReached: () => void;
    const closed = new Promise<void>((r) => (upstreamClosed = r));
    // The disconnect only means anything once the request has actually
    // arrived upstream. Waiting a fixed 250ms for that is a bet on how fast
    // the machine is, and this file has already lost one of those.
    const reached = new Promise<void>((r) => (upstreamReached = r));
    const slow = createServer((_req, res) => {
      res.on("error", () => {
        /* the sidecar hanging up is the pass condition */
      });
      res.on("close", () => upstreamClosed());
      res.writeHead(200, { "content-type": "application/json" });
      res.write('{"bots":[');
      // and then keeps the response open, as a slow endpoint does
      upstreamReached();
    });
    await new Promise<void>((r) => slow.listen(0, "127.0.0.1", r));
    const slowPort = (slow.address() as { port: number }).port;
    const relay = createServer(
      createProxyHandler({
        harnessPort: slowPort,
        authenticate: () => ({ cloudDesktopAccess: true }),
        redeem: () => ({ error: "no" }),
        serverName: () => "Test computer",
      }),
    );
    await new Promise<void>((r) => relay.listen(0, "127.0.0.1", r));
    const port = (relay.address() as { port: number }).port;
    const abort = new AbortController();
    try {
      // Not awaited: a JSON response is buffered whole before any of it
      // reaches the device, so this request has no headers to resolve until
      // the stub ends — and the stub never ends. The disconnect under test
      // is one that happens while the request is still in flight.
      const pending = fetch(`http://127.0.0.1:${port}/api/bots`, {
        headers: { authorization: `Bearer ${TOKEN}` },
        signal: abort.signal,
      }).catch(() => {
        /* aborted on purpose */
      });
      await reached;
      abort.abort();
      // the upstream response closes because the sidecar dropped it, not
      // because the stub finished — it never finishes
      await closed;
      await pending;
    } finally {
      abort.abort();
      slow.closeAllConnections?.();
      await new Promise<void>((r) => slow.close(() => r()));
      await new Promise<void>((r) => relay.close(() => r()));
    }
  }, 20_000);

  // The scrubber holds a partial event until its terminator arrives, which is
  // correct and bounded by nothing. An upstream that opens a `data:` line and
  // never closes it would otherwise be a memory leak with a straight face.
  it("ends a stream whose event never terminates, rather than buffering it", async () => {
    const TWO_MIB = 2 * 1024 * 1024;
    const flood = createServer((_req, res) => {
      res.on("error", () => {
        /* the sidecar hangs up on us — that is the pass condition */
      });
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write("data: ");
      const blob = "x".repeat(64 * 1024);
      let sent = 0;
      const pump = () => {
        while (sent < TWO_MIB) {
          sent += blob.length;
          if (!res.write(blob)) return void res.once("drain", pump);
        }
      };
      pump();
    });
    await new Promise<void>((r) => flood.listen(0, "127.0.0.1", r));
    const floodPort = (flood.address() as { port: number }).port;
    const relay = createServer(
      createProxyHandler({
        harnessPort: floodPort,
        authenticate: () => ({ cloudDesktopAccess: true }),
        redeem: () => ({ error: "no" }),
        serverName: () => "Test computer",
      }),
    );
    await new Promise<void>((r) => relay.listen(0, "127.0.0.1", r));
    const port = (relay.address() as { port: number }).port;
    try {
      const res = await fetch(`http://127.0.0.1:${port}/api/events`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      expect(res.status).toBe(200);
      // Terminates, and forwards nothing: half an event cannot go out
      // scrubbed, and must not go out unscrubbed.
      const text = await res.text();
      expect(text).toBe("");
    } finally {
      flood.closeAllConnections?.();
      await new Promise<void>((r) => flood.close(() => r()));
      await new Promise<void>((r) => relay.close(() => r()));
    }
  }, 20_000);
});

describe("live companion endpoint refresh", () => {
  it("requires a valid paired bearer and reflects hosted add/remove without restart", async () => {
    let endpoints: Array<CompanionEndpoint & { internal?: string }> = [
      {
        kind: "lan",
        priority: 200,
        url: "http://192.168.1.42:8810",
        internal: "must never cross the boundary",
      },
    ];
    const endpointServer = createServer(
      createProxyHandler({
        // A successful response with no harness on this port also proves the
        // sidecar terminated the route locally.
        harnessPort: 1,
        authenticate: (token) => token === TOKEN ? { id: "endpoint-pairing", cloudDesktopAccess: false } : null,
        redeem: () => ({ error: "not used" }),
        serverName: () => "Test computer",
        endpoints: () => endpoints,
      }),
    );
    await new Promise<void>((resolve) => endpointServer.listen(0, "127.0.0.1", resolve));
    // SAFETY: an IP server that has completed listen() has an AddressInfo
    // object with a numeric port.
    const port = (endpointServer.address() as { port: number }).port;
    const load = (token?: string) =>
      fetch(`http://127.0.0.1:${port}/api/companion/endpoints`, {
        headers: token ? { authorization: `Bearer ${token}` } : {},
      });

    try {
      expect((await load()).status).toBe(401);
      expect((await load("wrong-token")).status).toBe(401);

      const direct = await load(TOKEN);
      expect(direct.status).toBe(200);
      expect(await direct.json()).toEqual({
        serverName: "Test computer",
        approvalPairingId: "endpoint-pairing",
        endpoints: [{ kind: "lan", priority: 200, url: "http://192.168.1.42:8810" }],
      });
      expect(direct.headers.get("cache-control")).toBe("private, no-store");

      endpoints = [
        { kind: "hosted", priority: 0, url: "https://c-opaque.botfleet.test" },
        { kind: "lan", priority: 200, url: "http://192.168.1.42:8810" },
      ];
      expect(await (await load(TOKEN)).json()).toEqual({
        serverName: "Test computer",
        approvalPairingId: "endpoint-pairing",
        endpoints,
      });

      endpoints = [{ kind: "lan", priority: 200, url: "http://192.168.1.42:8810" }];
      expect(await (await load(TOKEN)).json()).toEqual({
        serverName: "Test computer",
        approvalPairingId: "endpoint-pairing",
        endpoints,
      });

      endpoints = Array.from({ length: 12 }, (_unused, index) => ({
        kind: "lan" as const,
        priority: 200 + index,
        url: `http://192.168.1.${index + 1}:8810`,
        internal: `private-${index}`,
      }));
      // SAFETY: the endpoint route has just returned 200 JSON and this shape
      // is asserted immediately below; the cast grants no runtime behavior.
      const bounded = await (await load(TOKEN)).json() as {
        endpoints: CompanionEndpoint[];
        serverName: string;
      };
      expect(bounded.endpoints).toHaveLength(8);
      expect(
        bounded.endpoints.every(
          (endpoint) => Object.keys(endpoint).sort().join(",") === "kind,priority,url",
        ),
      ).toBe(true);
      expect(JSON.stringify(bounded)).not.toContain("private-");
    } finally {
      await new Promise<void>((resolve) => endpointServer.close(() => resolve()));
    }
  });
});

describe("APNs token registration", () => {
  it("stores a hex token locally and never forwards it to the harness", async () => {
    const stored: { id?: string; token?: string } = {};
    const pushServer = createServer(
      createProxyHandler({
        harnessPort: 1,
        authenticate: (token) => (token === TOKEN ? { id: "d1", cloudDesktopAccess: false } : null),
        redeem: () => ({ error: "not used" }),
        serverName: () => "Test computer",
        setPushToken: (id, token) => {
          if (!/^[0-9a-f]{64,}$/.test(token)) return false;
          stored.id = id;
          stored.token = token;
          return true;
        },
      }),
    );
    await new Promise<void>((resolve) => pushServer.listen(0, "127.0.0.1", resolve));
    const port = (pushServer.address() as { port: number }).port;
    const hex = "ab".repeat(32);
    try {
      const denied = await fetch(`http://127.0.0.1:${port}/api/companion/push-token`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ token: hex }),
      });
      expect(denied.status).toBe(401);

      const ok = await fetch(`http://127.0.0.1:${port}/api/companion/push-token`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${TOKEN}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({ token: hex }),
      });
      expect(ok.status).toBe(200);
      expect(await ok.json()).toEqual({ ok: true });
      expect(stored).toEqual({ id: "d1", token: hex });
    } finally {
      await new Promise<void>((resolve) => pushServer.close(() => resolve()));
    }
  });

  it("stores a Live Activity token locally, beside the alert token", async () => {
    const stored: string[] = [];
    const liveServer = createServer(
      createProxyHandler({
        harnessPort: 1,
        authenticate: (token) => (token === TOKEN ? { id: "d1", cloudDesktopAccess: false } : null),
        redeem: () => ({ error: "not used" }),
        serverName: () => "Test computer",
        setLiveActivityToken: (id, token) => {
          if (!/^[0-9a-f]{64,}$/.test(token)) return false;
          stored.push(`${id}:${token}`);
          return true;
        },
      }),
    );
    await new Promise<void>((resolve) => liveServer.listen(0, "127.0.0.1", resolve));
    const port = (liveServer.address() as { port: number }).port;
    const hex = "cd".repeat(32);
    try {
      const denied = await fetch(`http://127.0.0.1:${port}/api/companion/live-activity-token`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ token: hex }),
      });
      expect(denied.status).toBe(401);

      const unusable = await fetch(`http://127.0.0.1:${port}/api/companion/live-activity-token`, {
        method: "POST",
        headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" },
        body: JSON.stringify({ token: "not-hex" }),
      });
      expect(unusable.status).toBe(400);

      // The body is checked before the field is read.  `String(body.token)`
      // would have turned each of these into a string the registry rejects
      // for the wrong reason, and `{ token: 12 }` into "12" — a 400 that
      // blames the token rather than the request.
      for (const [label, body] of [
        ["a non-string token", { token: 12 }],
        ["an array token", { token: [1, 2] }],
        ["a null token", { token: null }],
        ["a missing token", {}],
        ["an extra field", { token: hex, environment: "production" }],
        ["an unsupported update kind", { token: hex, kind: "update" }],
        ["a non-string kind", { token: hex, kind: 42 }],
      ] as const) {
        const rejected = await fetch(`http://127.0.0.1:${port}/api/companion/live-activity-token`, {
          method: "POST",
          headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" },
          body: JSON.stringify(body),
        });
        expect(rejected.status, label).toBe(400);
        // Narrowed at runtime rather than cast: a wire shape that stopped
        // being `{ error: string }` should fail this assertion saying so,
        // not throw on `parsed.error.length` of something else.  The
        // companion declares no dependencies, so this is the package's own
        // json.ts guard, not a schema library.
        const payload: unknown = await rejected.json();
        expect(isJsonObject(payload), `${label}: a JSON object`).toBe(true);
        const error = isJsonObject(payload) ? payload.error : undefined;
        expect(isJsonString(error), `${label}: a string error`).toBe(true);
        expect(typeof error === "string" && error.length > 0, label).toBe(true);
      }
      // None of those reached the registry.
      expect(stored).toEqual([]);

      const ok = await fetch(`http://127.0.0.1:${port}/api/companion/live-activity-token`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${TOKEN}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({ token: hex, kind: "push-to-start" }),
      });
      expect(ok.status).toBe(200);
      expect(await ok.json()).toEqual({ ok: true });
      expect(stored).toEqual([`d1:${hex}`]);
    } finally {
      await new Promise<void>((resolve) => liveServer.close(() => resolve()));
    }
  });
});

// The whole loop, with the real registry rather than a stub: open a pairing
// window on the control surface, redeem its QR credential the way the phone
// does, and
// use the token that comes back. This is the path that has no unit-test
// equivalent — every piece is real except the phone.
describe("pairing, end to end", () => {
  it("turns a QR credential into a working device token", async () => {
    const { DeviceRegistry } = await import("../src/devices.ts");
    const { createControlServer } = await import("../src/control.ts");

    const registry = new DeviceRegistry();
    const connections = createConnectedDeviceTracker();
    const paired = createServer(
      createProxyHandler({
        harnessPort: HARNESS_PORT,
        authenticate: (t) => registry.authenticate(t ?? undefined),
        redeem: (code, deviceName, pairRequestId) => registry.redeem(code, deviceName, pairRequestId),
        serverName: () => "Ada's computer",
        hosts: () => ["macbook.tail1234.ts.net", "192.168.1.42", "botfleet-abcd1234.local"],
        endpoints: () => [
          { url: "https://device-123.companion.example", kind: "hosted", priority: 0 },
          { url: "http://192.168.1.42:8810", kind: "lan", priority: 200 },
        ],
        connected: connections.open,
      }),
    );
    await new Promise<void>((r) => paired.listen(0, "127.0.0.1", r));
    const port = (paired.address() as { port: number }).port;
    const control = createControlServer({
      devices: registry,
      companionPort: port,
      discovery: () => ({ advertising: false, name: "BotFleet" }),
      connectedDeviceIds: connections.ids,
      disconnectDevice: connections.disconnect,
    });
    await new Promise<void>((r) => control.listen(0, "127.0.0.1", r));
    // SAFETY: address() is AddressInfo — an object with a port — for any
    // IP server that is listening, which the awaited listen guarantees.
    const controlPort = (control.address() as { port: number }).port;
    const base = `http://127.0.0.1:${port}`;
    const ctl = `http://127.0.0.1:${controlPort}`;

    try {
      // before pairing, the phone gets nowhere
      expect((await fetch(`${base}/api/bots`)).status).toBe(401);

      // the person clicks "Start pairing" on the computer
      // SAFETY: POST /pairing is this sidecar's own API and always answers
      // with both credentials; the matches below fail if the shape drifts.
      const opened = (await (await fetch(`${ctl}/pairing`, { method: "POST" })).json()) as {
        code: string;
        token: string;
      };
      expect(opened.code).toMatch(/^\d{6}$/);
      expect(opened.token).toMatch(/^omb_pair_[A-Za-z0-9_-]{43}$/);

      // a wrong code is refused, and does not burn the window
      const wrong = await fetch(`${base}/api/pair`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ code: "000000", deviceName: "Impostor" }),
      });
      expect(wrong.status).toBe(401);

      // The QR token is redeemed exactly once and never forwarded upstream.
      const pairRequestId = "4c825d5b-cf40-4db7-aac5-2455f805a8ec";
      const pairBody = JSON.stringify({
        credential: opened.token,
        deviceName: "Ada's iPhone",
        pairRequestId,
      });
      const res = await fetch(`${base}/api/pair`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: pairBody,
      });
      expect(res.status).toBe(201);
      // SAFETY: a 201 from /api/pair carries exactly this shape — the
      // sidecar's own contract, pinned by the expects that follow.
      const body = (await res.json()) as {
        token: string;
        serverName: string;
        hosts: string[];
        endpoints: Array<{ url: string; kind: string; priority: number }>;
      };
      expect(body.serverName).toBe("Ada's computer");
      expect(body.token).toMatch(/^omb_/);
      // The fallback list rides on the redeem response so a phone that paired
      // by typed address learns the other ways to reach this computer too.
      expect(body.hosts).toEqual(["macbook.tail1234.ts.net", "192.168.1.42", "botfleet-abcd1234.local"]);
      expect(body.endpoints).toEqual([
        { url: "https://device-123.companion.example", kind: "hosted", priority: 0 },
        { url: "http://192.168.1.42:8810", kind: "lan", priority: 200 },
      ]);

      // Losing the first response after it reached the Mac must not strand an
      // orphan device. The same logical request can arrive through a fallback
      // address and receives the exact token already committed to disk.
      const replay = await fetch(`${base}/api/pair`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: pairBody,
      });
      expect(replay.status).toBe(201);
      expect((await replay.json() as { token: string }).token).toBe(body.token);

      // and the token works on the real API, through the real proxy
      const bots = await fetch(`${base}/api/bots`, { headers: { authorization: `Bearer ${body.token}` } });
      expect(bots.status).toBe(200);
      expect(await bots.text()).not.toContain("resumeCursors");

      const eventStream = await new Promise<IncomingMessage>((resolve, reject) => {
        const streamRequest = request(`${base}/api/events`, {
          headers: {
            accept: "text/event-stream",
            authorization: `Bearer ${body.token}`,
          },
        }, resolve);
        streamRequest.on("error", reject);
        streamRequest.end();
      });
      eventStream.resume();
      const eventStreamClosed = new Promise<void>((resolve) => eventStream.once("close", resolve));

      // the computer can see the phone, and take it away again
      // SAFETY: /state's shape is this sidecar's own API, asserted by the
      // control-server tests above; a drifted shape fails the expects below.
      const state = (await (await fetch(`${ctl}/state`)).json()) as {
        devices: Array<{ id: string; name: string }>;
        connectedDeviceIds: string[];
      };
      expect(state.devices.map((d) => d.name)).toContain("Ada's iPhone");
      // By name, not by index: `devices[0]` is whichever record the registry
      // happens to have loaded first, and revoking the wrong one would leave
      // this test passing for the wrong reason.
      const ada = state.devices.find((d) => d.name === "Ada's iPhone")!;
      expect(state.connectedDeviceIds).toContain(ada.id);
      const revoked = await fetch(`${ctl}/devices/${ada.id}`, { method: "DELETE" });
      expect(revoked.status).toBe(200);
      expect((await revoked.json() as { connectedDeviceIds: string[] }).connectedDeviceIds).not.toContain(ada.id);
      await eventStreamClosed;
      expect((await fetch(`${base}/api/bots`, { headers: { authorization: `Bearer ${body.token}` } })).status).toBe(401);
    } finally {
      await new Promise<void>((r) => paired.close(() => r()));
      await new Promise<void>((r) => control.close(() => r()));
    }
  });

  it("keeps the control surface off the network", async () => {
    const { DeviceRegistry } = await import("../src/devices.ts");
    const { createControlServer } = await import("../src/control.ts");
    const control = createControlServer({
      devices: new DeviceRegistry(),
      companionPort: 8800,
      discovery: () => ({ advertising: false, name: "BotFleet" }),
    });
    await new Promise<void>((r) => control.listen(0, "127.0.0.1", r));
    // SAFETY: address() is AddressInfo — an object with a port — for any
    // IP server that is listening, which the awaited listen guarantees.
    const port = (control.address() as { port: number }).port;
    try {
      // pairing and revocation are exactly what a phone must never reach
      expect(await withHost(port, "macbook.tail1234.ts.net:8801", "/state")).toBe(403);
      expect(await withHost(port, `127.0.0.1:${port}`, "/state")).toBe(200);
    } finally {
      await new Promise<void>((r) => control.close(() => r()));
    }
  });

  // A browser handed `http://[::1]:8811` sends `Host: [::1]:8811`, and the
  // colons in the literal are not the port separator. Splitting on the first
  // one refuses the address the person was told to use.
  it("understands an IPv6 loopback Host", async () => {
    const { DeviceRegistry } = await import("../src/devices.ts");
    const { createControlServer, hostOf } = await import("../src/control.ts");

    expect(hostOf("[::1]:8811")).toBe("::1");
    expect(hostOf("127.0.0.1:8811")).toBe("127.0.0.1");
    expect(hostOf("localhost")).toBe("localhost");
    // a malformed authority fails the allowlist rather than skipping it
    expect(hostOf("[::1")).toBe("[::1");

    const control = createControlServer({
      devices: new DeviceRegistry(),
      companionPort: 8800,
      discovery: () => ({ advertising: false, name: "BotFleet" }),
    });
    await new Promise<void>((r) => control.listen(0, "127.0.0.1", r));
    // SAFETY: address() is AddressInfo — an object with a port — for any
    // IP server that is listening, which the awaited listen guarantees.
    const port = (control.address() as { port: number }).port;
    try {
      expect(await withHost(port, `[::1]:${port}`, "/state")).toBe(200);
      // and the bracket parsing did not open a door: a real name is still out
      expect(await withHost(port, "[::1].evil.example", "/state")).toBe(403);

      // An authority the parser cannot make sense of is refused, not waved
      // through. Both of these are malformed — an IPv6 literal has to be
      // bracketed, and a port needs a host in front of it — and both used to
      // parse to the empty string, which the check then skipped.
      expect(await withHost(port, "::1", "/state")).toBe(403);
      expect(await withHost(port, ":8811", "/state")).toBe(403);
      expect(await withHost(port, "[]:8811", "/state")).toBe(403);
    } finally {
      await new Promise<void>((r) => control.close(() => r()));
    }
  });

  // Loopback is not a boundary a browser respects: any page the person is
  // reading can POST to 127.0.0.1 with a correct Host, unpreflighted, and
  // CORS only stops it reading the answer. It does not need the answer —
  // opening a pairing window and revoking a phone both land on the way in.
  it("refuses a write from a page the person happened to be reading", async () => {
    const { DeviceRegistry } = await import("../src/devices.ts");
    const { createControlServer } = await import("../src/control.ts");
    const registry = new DeviceRegistry();
    const control = createControlServer({
      devices: registry,
      companionPort: 8800,
      discovery: () => ({ advertising: false, name: "BotFleet" }),
    });
    await new Promise<void>((r) => control.listen(0, "127.0.0.1", r));
    // SAFETY: address() is AddressInfo — an object with a port — for any
    // IP server that is listening, which the awaited listen guarantees.
    const port = (control.address() as { port: number }).port;
    const base = `http://127.0.0.1:${port}`;
    try {
      const evil = await fetch(`${base}/pairing`, {
        method: "POST",
        headers: { origin: "https://evil.example" },
      });
      expect(evil.status).toBe(403);
      // and no window opened on the way to being refused
      expect(registry.pairing()).toBe(null);

      // A same-origin write is the control page itself, and must still work:
      // the browser sends Origin on any method that is not GET or HEAD, so a
      // blanket refusal would break the one legitimate browser there is.
      const ours = await fetch(`${base}/pairing`, {
        method: "POST",
        headers: { origin: base },
      });
      expect(ours.status).toBe(201);
      expect(registry.pairing()).not.toBe(null);

      // Revocation is the other write worth stealing.
      const stolen = await fetch(`${base}/devices/whatever`, {
        method: "DELETE",
        headers: { origin: "https://evil.example" },
      });
      expect(stolen.status).toBe(403);
    } finally {
      await new Promise<void>((r) => control.close(() => r()));
    }
  });

  // The Host check above is not enough on its own. A page anywhere can POST
  // to 127.0.0.1 without a preflight — it is a simple request — and it
  // arrives with a loopback Host like everything else. It cannot read the
  // reply, but opening a pairing window is already the damage: the code is
  // then on screen for whoever asked for it.
  it("refuses a cross-origin request even though its Host is loopback", async () => {
    const { DeviceRegistry } = await import("../src/devices.ts");
    const { createControlServer } = await import("../src/control.ts");
    const registry = new DeviceRegistry();
    const control = createControlServer({
      devices: registry,
      companionPort: 8800,
      discovery: () => ({ advertising: false, name: "BotFleet" }),
    });
    await new Promise<void>((r) => control.listen(0, "127.0.0.1", r));
    // SAFETY: address() is AddressInfo — an object with a port — for any
    // IP server that is listening, which the awaited listen guarantees.
    const port = (control.address() as { port: number }).port;
    const host = `127.0.0.1:${port}`;
    try {
      for (const origin of ["https://evil.example", "http://127.0.0.1.evil.example", "null"]) {
        expect(await withHost(port, host, "/state", { origin })).toBe(403);
      }
      // no pairing window was opened by any of that
      expect(registry.pairing()).toBeNull();

      // A loopback origin is not enough either, which is the rule that got
      // stricter: `http://localhost:<port>` reaches the same socket by the
      // same route, and is still some other program's page rather than the
      // one this server serves. Only the exact authority the request was
      // addressed to passes, because the alternative is putting a name
      // resolver inside a CSRF check.
      expect(await withHost(port, host, "/state", { origin: `http://localhost:${port}` })).toBe(403);

      // the control page itself is same-origin, and a native client sends
      // no Origin at all — both keep working
      expect(await withHost(port, host, "/state", { origin: `http://${host}` })).toBe(200);
      expect(await withHost(port, host, "/state")).toBe(200);
    } finally {
      await new Promise<void>((r) => control.close(() => r()));
    }
  });
  it("answers push health locally, to a paired device only", async () => {
    const TOKEN = "push-health-token";
    const healthServer = createServer(
      createProxyHandler({
        // No harness on this port: a 200 proves the sidecar terminated the
        // route itself rather than forwarding it.
        harnessPort: 1,
        authenticate: (token) => (token === TOKEN ? { cloudDesktopAccess: false } : null),
        redeem: () => ({ error: "not used" }),
        serverName: () => "Test computer",
        pushHealth: () => ({
          configured: true,
          production: true,
          tokensRegistered: 2,
          sent: 5,
          failed: 1,
          lastSentAt: 1_700_000_000_000,
          lastErrorAt: 1_700_000_001_000,
          lastError: "403 ExpiredProviderToken",
          keyRejected: null,
          dropped: 0,
          circuitDropped: 0,
          failureKind: "expired_token",
          consecutiveTransportFailures: 0,
          lastErrorCode: null,
          circuitOpenUntil: null,
          devices: [],
          pushesOff: false,
          pushesOffReason: null,
        }),
      }),
    );
    await new Promise<void>((resolve) => healthServer.listen(0, "127.0.0.1", resolve));
    // SAFETY: an IP server that has completed listen() has an AddressInfo
    // object with a numeric port.
    const port = (healthServer.address() as { port: number }).port;
    const load = (token?: string) =>
      fetch(`http://127.0.0.1:${port}/api/companion/push-health`, {
        headers: token ? { authorization: `Bearer ${token}` } : {},
      });

    try {
      expect((await load()).status).toBe(401);
      expect((await load("wrong-token")).status).toBe(401);

      const answer = await load(TOKEN);
      expect(answer.status).toBe(200);
      const body = await answer.text();
      expect(JSON.parse(body)).toEqual({
        configured: true,
        production: true,
        tokensRegistered: 2,
        sent: 5,
        failed: 1,
        lastSentAt: 1_700_000_000_000,
        lastErrorAt: 1_700_000_001_000,
        lastError: "403 ExpiredProviderToken",
        keyRejected: null,
        dropped: 0,
        circuitDropped: 0,
        failureKind: "expired_token",
        consecutiveTransportFailures: 0,
        lastErrorCode: null,
        circuitOpenUntil: null,
        devices: [],
        pushesOff: false,
        pushesOffReason: null,
      });
      // Nothing about the signing key may cross this boundary.
      expect(body).not.toMatch(/PRIVATE KEY|keyId|teamId|p8/i);
    } finally {
      await new Promise<void>((r) => healthServer.close(() => r()));
    }
  });
});
