// Contract test for the agent-to-agent comms MCP proxy (agents-proxy.ts):
// spawn it exactly the way a driver's mcpServers entry does (process.execPath
// + entry file + env) against a scripted stub of the harness's /api/internal
// endpoints, and drive the MCP stdio surface end to end. No shebang, no
// shell — plain node child, so this runs on every OS like index.test.ts.
import { spawn, type ChildProcess } from "node:child_process";
import { createServer, type Server } from "node:http";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

import { selectPeerBots, type AgentBot } from "../tools/agents.ts";

const PROXY = join(dirname(fileURLToPath(import.meta.url)), "agents-proxy.ts");
const TOKEN = "test-comms-token";

// scripted harness stub
let stub: Server;
let stubPort = 0;
let lastAuth: string | undefined;
let agentsResponse: unknown = { bots: [{ id: "bot-helper", name: "Helper", model: "fake-model", busy: false }] };
// When true, the stub's agents endpoint accepts the request and never
// answers — a wedged harness hop, the BF-2782 shape.
let stallAgents = false;
let lastAskBody: any = null;
let askStatus = 200;
let askResponse: unknown = { botName: "Helper", text: "hi from helper" };
let lastDelegateBody: any = null;
let delegateResponse: unknown = { queued: true, message: "Delegation queued." };
let lastCreateBody: any = null;
let lastCredentialBody: any = null;
let lastSignInBody: any = null;
let lastRoutineQuery = "";
let routinesResponse: unknown = {
  now: "2026-08-28T10:30:00.000Z",
  timeZone: "Asia/Kolkata",
  routines: [
    {
      id: "routine-1",
      name: "Morning brief",
      enabled: true,
      schedule: { type: "daily", time: "09:00", weekdays: [1, 2, 3, 4, 5] },
      nextRunAt: "2026-08-31T03:30:00.000Z",
    },
  ],
};
let lastRoutineRequestBody: any = null;

let child: ChildProcess;
const pending = new Map<number, (msg: any) => void>();
let nextId = 100;

function rpc(method: string, params?: unknown): Promise<any> {
  return new Promise((resolve, reject) => {
    const id = nextId++;
    pending.set(id, resolve);
    child.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    setTimeout(() => {
      if (pending.delete(id)) reject(new Error(`${method} timed out`));
    }, 10_000).unref?.();
  });
}
const callTool = (name: string, args: unknown) => rpc("tools/call", { name, arguments: args });

beforeAll(async () => {
  stub = createServer((req, res) => {
    lastAuth = req.headers.authorization;
    if (req.headers.authorization !== `Bearer ${TOKEN}`) {
      res.writeHead(401, { "content-type": "application/json" });
      return res.end(JSON.stringify({ error: "unauthorized" }));
    }
    if (req.method === "GET" && req.url?.startsWith("/api/internal/agents")) {
      if (stallAgents) return; // accepted, never answered
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify(agentsResponse));
    }
    if (req.method === "POST" && req.url === "/api/internal/coordinate-bots") {
      let data = "";
      req.on("data", (c) => (data += c));
      req.on("end", () => {
        lastAskBody = JSON.parse(data);
        res.writeHead(askStatus, { "content-type": "application/json" });
        res.end(JSON.stringify(askResponse));
      });
      return;
    }
    if (req.method === "POST" && req.url === "/api/internal/assignment-status") {
      let data = "";
      req.on("data", (c) => (data += c));
      req.on("end", () => {
        lastDelegateBody = JSON.parse(data);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(delegateResponse));
      });
      return;
    }
    if (req.method === "POST" && req.url === "/api/internal/create-bot") {
      let data = "";
      req.on("data", (c) => (data += c));
      req.on("end", () => {
        lastCreateBody = JSON.parse(data);
        res.writeHead(201, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: "bot-designer", name: "Pixel", section: "Work" }));
      });
      return;
    }
    if (req.method === "POST" && req.url === "/api/internal/request-sign-in") {
      let data = "";
      req.on("data", (c) => (data += c));
      req.on("end", () => {
        lastSignInBody = JSON.parse(data);
        res.writeHead(201, { "content-type": "application/json" });
        res.end(JSON.stringify({ messageId: "msg-sign", site: "example.com" }));
      });
      return;
    }
    if (req.method === "POST" && req.url === "/api/internal/request-credential") {
      let data = "";
      req.on("data", (c) => (data += c));
      req.on("end", () => {
        lastCredentialBody = JSON.parse(data);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ messageId: "msg-key", label: "OpenCode API key" }));
      });
      return;
    }
    if (req.method === "GET" && req.url?.startsWith("/api/internal/routines?")) {
      lastRoutineQuery = req.url;
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify(routinesResponse));
    }
    if (req.method === "POST" && req.url === "/api/internal/routine-requests") {
      let data = "";
      req.on("data", (c) => (data += c));
      req.on("end", () => {
        lastRoutineRequestBody = JSON.parse(data);
        res.writeHead(201, { "content-type": "application/json" });
        res.end(JSON.stringify({ requestId: "routine-request-1", summary: "Weekdays at 09:00 (Asia/Kolkata)" }));
      });
      return;
    }
    res.writeHead(404, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "unknown" }));
  });
  await new Promise<void>((r) => stub.listen(0, "127.0.0.1", r));
  stubPort = (stub.address() as { port: number }).port;

  child = spawn(process.execPath, [PROXY], {
    env: {
      ...process.env,
      OMB_HARNESS_URL: `http://127.0.0.1:${stubPort}`,
      OMB_BOT_ID: "bot-asker",
      OMB_THREAD_ID: "thread-asker-routine",
      OMB_COMMS_TOKEN: TOKEN,
      OMB_TURN_DEPTH: "0",
    },
    stdio: ["pipe", "pipe", "inherit"],
  });
  let buf = "";
  child.stdout!.on("data", (c) => {
    buf += c;
    let nl;
    while ((nl = buf.indexOf("\n")) !== -1) {
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 1);
      if (!line.trim()) continue;
      const msg = JSON.parse(line);
      pending.get(msg.id)?.(msg);
      pending.delete(msg.id);
    }
  });
});

afterAll(async () => {
  child?.kill();
  await new Promise<void>((r) => stub.close(() => r()));
});

describe("agents-proxy MCP surface", () => {
  it("answers the MCP handshake and lists all nine tools", async () => {
    const init = await rpc("initialize", { protocolVersion: "2024-11-05" });
    expect(init.result.serverInfo.name).toContain("agents");
    const list = await rpc("tools/list");
    expect(list.result.tools.map((t: { name: string }) => t.name)).toEqual([
      "list_bots",
      "coordinate_bots",
      "assignment_status",
      "create_bot",
      "request_credential",
      "request_sign_in",
      "list_routines",
      "propose_routine",
      "propose_routine_action",
    ]);
  });

  it("publishes a flat routine schedule schema that survives provider conversion", async () => {
    const list = await rpc("tools/list");
    const create = list.result.tools.find((t: { name: string }) => t.name === "propose_routine");
    expect(create.inputSchema.required).toEqual(["name", "instructions", "schedule"]);
    const schedule = create.inputSchema.properties.schedule;
    // No composition keywords anywhere in the tool surface: several agent
    // CLIs flatten or drop oneOf/anyOf/const when converting MCP tools for
    // their model API, and a model that never saw the branches guesses
    // shapes forever (the 0.1.38 field failure).
    expect(JSON.stringify(create.inputSchema)).not.toMatch(/"oneOf"|"anyOf"|"allOf"|"const"/);
    expect(schedule.type).toBe("object");
    expect(schedule.required).toEqual(["type"]);
    expect(schedule.properties.type.enum).toEqual(["once", "weekly", "daily"]);
    expect(schedule.properties.timeZone.description).toContain("IANA timezone");
    expect(schedule.properties.weekdays.items.enum).toEqual([
      "monday",
      "tuesday",
      "wednesday",
      "thursday",
      "friday",
      "saturday",
      "sunday",
    ]);
    expect(create.description).toContain("does NOT enable");
  });

  it("list_bots renders the roster and authenticates with the shared token", async () => {
    const res = await callTool("list_bots", {});
    const text = res.result.content[0].text;
    expect(text).toContain("Helper");
    expect(text).toContain("bot-helper");
    expect(lastAuth).toBe(`Bearer ${TOKEN}`);
  });

  it("list_bots says which peers are switched off, from the rows the harness really serves", async () => {
    // The rows come out of the same filter the HTTP lane serves
    // (`selectPeerBots`), so this renders what a live harness sends the proxy,
    // and not a hand-written guess at it.
    const peer = (id: string, name: string, extra: Partial<AgentBot> = {}): AgentBot => ({
      id,
      name,
      section: "",
      modelSelection: { model: "fake-model" },
      ...extra,
    });
    const rows = selectPeerBots("bot-asker", [
      peer("bot-asker", "Asker"),
      peer("bot-awake", "Awake"),
      peer("bot-sleepy", "Sleepy", { off: true }),
      peer("bot-busy-off", "Tired", { off: true, busy: true }),
      peer("bot-busy", "Busy", { busy: true }),
    ])!;
    agentsResponse = JSON.parse(JSON.stringify({ section: "", bots: rows }));
    try {
      const res = await callTool("list_bots", {});
      const lines: string[] = res.result.content[0].text.split("\n");
      expect(lines).toContain("- Awake [id: bot-awake, model: fake-model]");
      expect(lines).toContain("- Sleepy [id: bot-sleepy, model: fake-model, off]");
      expect(lines).toContain("- Tired [id: bot-busy-off, model: fake-model, busy, off]");
      expect(lines).toContain("- Busy [id: bot-busy, model: fake-model, busy]");
      // an On bot carries nothing about Off
      expect(lines.filter((line) => /\boff\b/.test(line)).map((line) => line.split(" ")[1])).toEqual(["Sleepy", "Tired"]);
    } finally {
      agentsResponse = { bots: [{ id: "bot-helper", name: "Helper", model: "fake-model", busy: false }] };
    }
  });

  it("coordinate_bots forwards sender, depth and bot ids", async () => {
    askResponse = { message: "Handed to @Helper.  The result comes back on this conversation when the work finishes.", assignments: [{ id: "asg-1" }] };
    const res = await callTool("coordinate_bots", { bot_ids: ["bot-helper"], message: "ping" });
    expect(res.result.content[0].text).toContain("Handed to @Helper");
    expect(lastAskBody).toMatchObject({
      fromBotId: "bot-asker",
      fromThreadId: "thread-asker-routine",
      botIds: ["bot-helper"],
      message: "ping",
      depth: 0,
    });
  });

  it("assignment_status reads without changing work", async () => {
    delegateResponse = { assignments: [] };
    const res = await callTool("assignment_status", {});
    expect(res.result.isError).toBeFalsy();
    expect(res.result.content[0].text).toContain("assignments");
    expect(lastDelegateBody).toMatchObject({ fromBotId: "bot-asker", fromThreadId: "thread-asker-routine" });
  });

  it("surfaces the harness's depth refusal as a tool error", async () => {
    askResponse = { error: "delegation chains are limited to one hop — do this one yourself" };
    const res = await callTool("coordinate_bots", { bot_ids: ["bot-helper"], message: "ping" });
    expect(res.result.isError).toBe(true);
    expect(res.result.content[0].text).toContain("one hop");
  });

  it("names every bot that refused when none of them took the work", async () => {
    askResponse = { error: "Sleepy is switched off; Archived is hidden; no such bot: Ghost" };
    const res = await callTool("coordinate_bots", { bot_ids: ["bot-sleepy", "Archived", "Ghost"], message: "ping" });
    expect(res.result.isError).toBe(true);
    expect(res.result.content[0].text).toBe(
      "Couldn't hand that off: Sleepy is switched off; Archived is hidden; no such bot: Ghost",
    );
  });

  it("shows which bots were not handed the work when only some took it", async () => {
    // The harness puts the refusals in the message, because this is all the
    // model is shown.  The proxy must hand it over whole.
    askResponse = {
      message:
        "Handed to @Helper.  The result comes back on this conversation when the work finishes.  Not handed off: Sleepy is switched off; no such bot: Ghost.",
      assignments: [{ id: "asg-3" }],
      errors: ["Sleepy is switched off", "no such bot: Ghost"],
    };
    const res = await callTool("coordinate_bots", { bot_ids: ["bot-helper", "bot-sleepy", "Ghost"], message: "split it" });
    expect(res.result.isError).toBeFalsy();
    expect(res.result.content[0].text).toContain("Handed to @Helper.");
    expect(res.result.content[0].text).toContain("Not handed off: Sleepy is switched off; no such bot: Ghost.");
  });

  it("passes the harness's refusal of an Off bot through, naming the bot", async () => {
    // The harness answers 403 for a request that names an Off bot, before it
    // records anything.  The proxy turns that into a tool error with its text.
    askStatus = 403;
    askResponse = { error: "Sleepy is switched off" };
    try {
      const res = await callTool("coordinate_bots", { bot_ids: ["bot-sleepy"], message: "wake up" });
      expect(res.result.isError).toBe(true);
      expect(res.result.content[0].text).toBe("Sleepy is switched off");
    } finally {
      askStatus = 200;
    }
  });

  it("forwards the reason when recording a handoff", async () => {
    askResponse = { message: "Handed to @Helper.", assignments: [{ id: "asg-2" }] };
    const res = await callTool("coordinate_bots", {
      bot_ids: ["bot-helper"],
      message: "take this",
      reason: "follow-up",
    });
    expect(res.result.content[0].text).toContain("Handed to @Helper");
    expect(lastAskBody).toMatchObject({
      fromBotId: "bot-asker",
      botIds: ["bot-helper"],
      message: "take this",
      reason: "follow-up",
      depth: 0,
    });
  });

  it("returns queue refusal guidance to the agent as a tool error", async () => {
    askResponse = { error: "delegation chains are limited to one hop — do this one yourself" };
    const res = await callTool("coordinate_bots", { bot_ids: ["bot-helper"], message: "take this" });
    expect(res.result.isError).toBe(true);
    expect(res.result.content[0].text).toContain("do this one yourself");
  });

  it("lets a Chief create a bounded specialist through the harness", async () => {
    const res = await callTool("create_bot", {
      name: "Pixel",
      role: "Product designer",
      instructions: "Design and review the user experience.",
    });
    expect(res.result.content[0].text).toContain("Created @Pixel in Work");
    expect(lastCreateBody).toEqual({
      fromBotId: "bot-asker",
      fromThreadId: "thread-asker-routine",
      name: "Pixel",
      role: "Product designer",
      instructions: "Design and review the user experience.",
    });
  });

  it("requests an allowlisted credential without putting a secret in the request", async () => {
    const res = await callTool("request_credential", {
      credential_id: "opencodeGoApiKey",
      reason: "The selected model needs it.",
    });
    expect(res.result.content[0].text).toContain("secure OpenCode API key card");
    expect(res.result.content[0].text).toContain("End this turn");
    expect(lastCredentialBody).toEqual({
      fromBotId: "bot-asker",
      fromThreadId: "thread-asker-routine",
      credentialId: "opencodeGoApiKey",
      reason: "The selected model needs it.",
    });
    expect(JSON.stringify(lastCredentialBody)).not.toContain("secret");
  });

  it("asks for a site sign-in without sending a password", async () => {
    lastSignInBody = null;
    const res = await callTool("request_sign_in", {
      site: "example.com",
      reason: "the inbox",
      password: "hunter2",
    });
    expect(res.result.isError).toBe(false);
    expect(res.result.content[0].text).toContain("Sign in needed");
    expect(res.result.content[0].text).toContain("Never ask them to paste a password");
    expect(lastSignInBody).toEqual({
      fromBotId: "bot-asker",
      fromThreadId: "thread-asker-routine",
      site: "example.com",
      reason: "the inbox",
    });
    expect(JSON.stringify(lastSignInBody)).not.toContain("hunter2");
  });

  it("rejects credential ids outside the fixed allowlist locally", async () => {
    lastCredentialBody = null;
    const res = await callTool("request_credential", { credential_id: "arbitrary.config.path" });
    expect(res.result.isError).toBe(true);
    expect(lastCredentialBody).toBeNull();
  });

  it("lists only the current bot's routines with authoritative time context", async () => {
    routinesResponse = {
      now: "2026-08-28T10:30:00.000Z",
      timeZone: "Asia/Kolkata",
      routines: [{ id: "routine-1", name: "Morning brief", enabled: true }],
    };
    const res = await callTool("list_routines", {});
    expect(res.result.content[0].text).toContain("routine-1");
    expect(res.result.content[0].text).toContain("Asia/Kolkata");
    const query = new URL(lastRoutineQuery, "http://localhost").searchParams;
    expect(query.get("fromBotId")).toBe("bot-asker");
    expect(query.get("fromThreadId")).toBe("thread-asker-routine");
    expect(lastAuth).toBe(`Bearer ${TOKEN}`);
  });

  it("passes the omitted-routine count through, and never calls a fully trimmed list empty", async () => {
    routinesResponse = {
      now: "2026-08-28T10:30:00.000Z",
      timeZone: "Asia/Kolkata",
      routines: [{ id: "routine-1", name: "Morning brief", enabled: true }],
      routinesOmitted: 3,
    };
    const partial = await callTool("list_routines", {});
    expect(JSON.parse(partial.result.content[0].text).routinesOmitted).toBe(3);
    routinesResponse = { now: "2026-08-28T10:30:00.000Z", timeZone: "Asia/Kolkata", routines: [], routinesOmitted: 100 };
    const allCut = await callTool("list_routines", {});
    expect(allCut.result.content[0].text).not.toContain("no routines");
    expect(JSON.parse(allCut.result.content[0].text)).toMatchObject({ routines: [], routinesOmitted: 100 });
    routinesResponse = { now: "2026-08-28T10:30:00.000Z", timeZone: "Asia/Kolkata", routines: [] };
    expect((await callTool("list_routines", {})).result.content[0].text).toContain("no routines");
  });

  it("requests full instructions by routine id while keeping the caller identity fixed", async () => {
    routinesResponse = {
      now: "2026-08-28T10:30:00.000Z",
      timeZone: "Asia/Kolkata",
      routine: { id: "routine-1", instructions: "Full redacted instructions" },
    };
    const res = await callTool("list_routines", { routine_id: "routine-1", fromBotId: "bot-other" });
    expect(res.result.content[0].text).toContain("Full redacted instructions");
    const query = new URL(lastRoutineQuery, "http://localhost").searchParams;
    expect(query.get("routineId")).toBe("routine-1");
    expect(query.get("fromBotId")).toBe("bot-asker");
    expect(query.get("fromThreadId")).toBe("thread-asker-routine");
  });

  it("proposes a weekly routine through a confirmation-only request", async () => {
    lastRoutineRequestBody = null;
    const res = await callTool("propose_routine", {
      name: "Morning brief",
      instructions: "Summarize today's priorities.",
      schedule: { type: "weekly", time: "09:00", weekdays: ["monday", "friday"], timeZone: "America/Chicago" },
      run_on: "maus",
      duration_minutes: 45,
    });
    expect(lastRoutineRequestBody).toEqual({
      fromBotId: "bot-asker",
      fromThreadId: "thread-asker-routine",
      action: "create",
      routine: {
        name: "Morning brief",
        instructions: "Summarize today's priorities.",
        schedule: { type: "weekly", time: "09:00", weekdays: ["monday", "friday"], timeZone: "America/Chicago" },
        runOn: "bot",
        durationMinutes: 45,
      },
    });
    expect(res.result.content[0].text).toContain("confirmation card");
    expect(res.result.content[0].text).toContain("has not been applied");
    expect(res.result.content[0].text).toContain("do not claim");
    expect(res.result.isError).toBeFalsy();
  });

  it("proposes a one-time routine with the explicit-offset timestamp intact", async () => {
    await callTool("propose_routine", {
      name: "Send follow-up",
      instructions: "Draft the follow-up for review.",
      schedule: { type: "once", at: "2026-09-01T09:00:00+05:30" },
    });
    expect(lastRoutineRequestBody.routine.schedule).toEqual({
      type: "once",
      at: "2026-09-01T09:00:00+05:30",
    });
  });

  it("proposes routine updates and destructive actions without applying them", async () => {
    const update = await callTool("propose_routine_action", {
      routine_id: "routine-1",
      action: "update",
      changes: { name: "Weekday brief", duration_minutes: 60 },
    });
    expect(lastRoutineRequestBody).toEqual({
      fromBotId: "bot-asker",
      fromThreadId: "thread-asker-routine",
      action: "update",
      routineId: "routine-1",
      changes: { name: "Weekday brief", durationMinutes: 60 },
    });
    expect(update.result.content[0].text).toContain("has not been applied");

    await callTool("propose_routine_action", { routine_id: "routine-1", action: "delete" });
    expect(lastRoutineRequestBody).toEqual({
      fromBotId: "bot-asker",
      fromThreadId: "thread-asker-routine",
      action: "delete",
      routineId: "routine-1",
    });
  });

  it("coerces the schedule shapes models actually send", async () => {
    // "daily" is the natural word for every-day; it becomes weekly on all
    // seven days on the wire, so the harness dialect stays unchanged.
    await callTool("propose_routine", {
      name: "Daily check",
      instructions: "Check things.",
      schedule: { type: "daily", time: "09:00" },
    });
    expect(lastRoutineRequestBody.routine.schedule).toEqual({
      type: "weekly",
      time: "09:00",
      weekdays: ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"],
    });

    // Capitalized and short weekday names have one obvious meaning.
    await callTool("propose_routine", {
      name: "Caps",
      instructions: "x.",
      schedule: { type: "weekly", time: "09:00", weekdays: ["Monday", "FRI"] },
    });
    expect(lastRoutineRequestBody.routine.schedule.weekdays).toEqual(["monday", "friday"]);

    // Models routinely deliver nested objects as JSON strings.
    await callTool("propose_routine", {
      name: "Str",
      instructions: "x.",
      schedule: JSON.stringify({ type: "weekly", time: "09:00", weekdays: ["monday"] }),
    });
    expect(lastRoutineRequestBody.routine.schedule).toEqual({ type: "weekly", time: "09:00", weekdays: ["monday"] });
  });

  it("answers unsupported schedules with instructions, before calling the harness", async () => {
    lastRoutineRequestBody = null;
    const interval = await callTool("propose_routine", {
      name: "Interval",
      instructions: "x.",
      schedule: { type: "interval", minutes: 30 },
    });
    expect(interval.result.isError).toBe(true);
    expect(interval.result.content[0].text).toContain("sub-day intervals");
    expect(interval.result.content[0].text).toContain('"type":"daily"');

    const noDays = await callTool("propose_routine", {
      name: "NoDays",
      instructions: "x.",
      schedule: { type: "weekly", time: "09:00" },
    });
    expect(noDays.result.isError).toBe(true);
    expect(noDays.result.content[0].text).toContain("weekdays");
    expect(noDays.result.content[0].text).toContain("daily");

    const unknown = await callTool("propose_routine_action", {
      routine_id: "routine-1",
      action: "update",
      changes: { schedule: { type: "fortnightly", time: "09:00" } },
    });
    expect(unknown.result.isError).toBe(true);
    expect(unknown.result.content[0].text).toContain("Unknown schedule type");
    expect(lastRoutineRequestBody).toBeNull();
  });

  it("rejects malformed routine proposals before calling the harness", async () => {
    lastRoutineRequestBody = null;
    const missing = await callTool("propose_routine", {
      name: "No schedule",
      instructions: "This cannot be scheduled yet.",
    });
    expect(missing.result.isError).toBe(true);
    expect(lastRoutineRequestBody).toBeNull();

    const badUpdate = await callTool("propose_routine_action", {
      routine_id: "routine-1",
      action: "update",
      changes: {},
    });
    expect(badUpdate.result.isError).toBe(true);
    expect(lastRoutineRequestBody).toBeNull();
  });

  it("rejects unknown tools with -32602", async () => {
    const res = await rpc("tools/call", { name: "made_up", arguments: {} });
    expect(res.error.code).toBe(-32602);
  });

  it("requires bot_id and message", async () => {
    const res = await callTool("coordinate_bots", { bot_ids: [], message: "" });
    expect(res.result.isError).toBe(true);
  });
});

describe("agents-proxy per-call deadline (BF-2782)", () => {
  let deadlineChild: ChildProcess;
  const deadlinePending = new Map<number, (msg: any) => void>();
  let deadlineNextId = 500;
  const deadlineRpc = (method: string, params?: unknown): Promise<any> =>
    new Promise((resolve, reject) => {
      const id = deadlineNextId++;
      deadlinePending.set(id, resolve);
      deadlineChild.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
      setTimeout(() => {
        if (deadlinePending.delete(id)) reject(new Error(`${method} timed out`));
      }, 15_000).unref?.();
    });

  beforeAll(async () => {
    deadlineChild = spawn(process.execPath, [PROXY], {
      env: {
        ...process.env,
        OMB_HARNESS_URL: `http://127.0.0.1:${stubPort}`,
        OMB_BOT_ID: "bot-asker",
        OMB_THREAD_ID: "thread-deadline",
        OMB_COMMS_TOKEN: TOKEN,
        OMB_TURN_DEPTH: "0",
        // The same deadline code the fleet runs, against a ceiling this
        // test can wait out: 1.5 s in place of the uniform 90.
        OMB_TOOL_CALL_TIMEOUT_MS: "1500",
      },
      stdio: ["pipe", "pipe", "inherit"],
    });
    let buf = "";
    deadlineChild.stdout!.on("data", (c) => {
      buf += c;
      let nl;
      while ((nl = buf.indexOf("\n")) !== -1) {
        const line = buf.slice(0, nl);
        buf = buf.slice(nl + 1);
        if (!line.trim()) continue;
        const msg = JSON.parse(line);
        deadlinePending.get(msg.id)?.(msg);
        deadlinePending.delete(msg.id);
      }
    });
  });

  afterAll(async () => {
    stallAgents = false;
    deadlineChild?.kill();
  });

  it("stops a call whose harness hop never answers, visibly, within the bound", async () => {
    stallAgents = true;
    const started = Date.now();
    const res = await deadlineRpc("tools/call", { name: "list_bots", arguments: {} });
    const elapsed = Date.now() - started;
    // The failure is an error the model reads, in the HTTP loop's own
    // words — never a roster the tool did not produce.
    expect(res.result.isError).toBe(true);
    expect(res.result.content[0].text).toBe("Tool list_bots did not finish within 2s and was stopped.");
    // The call's own clock stopped it: not before the deadline, and not
    // on this test's patience either.
    expect(elapsed).toBeGreaterThanOrEqual(1_200);
    expect(elapsed).toBeLessThan(8_000);
  });

  it("answers the next call normally after a stop — the session survives", async () => {
    stallAgents = false;
    const res = await deadlineRpc("tools/call", { name: "list_bots", arguments: {} });
    expect(res.result.isError).toBeFalsy();
    expect(res.result.content[0].text).toContain("Helper");
  });
});
