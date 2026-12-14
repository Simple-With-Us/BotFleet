// Agent-to-agent comms MCP proxy — spawned as an MCP server inside a bot's
// agent process (via the "agents" integration). Exposes the fleet tools that
// let one bot talk to another, routed back through the harness so the
// harness stays the single owner of turns, permissions, and recursion
// limits:
//
//   list_bots()                          → the other bots in this section + their status
//   coordinate_bots(bot_ids, message, ...)  → record a durable handoff and return
//   assignment_status(id?)                  → read handoffs, change nothing
//                                          immediately, the peer runs after your
//                                          current turn finishes, the user sees
//                                          the peer's reply as its own turn
//   create_bot(name, role, instructions) → Chiefs can add a specialist to
//                                          their own section
//   request_credential(id, reason?)       → show a secure, allowlisted key card
//   request_sign_in(site, reason?)        → show a Sign in needed card; never a password
//   list_routines()                       → inspect this bot's scheduled work
//   propose_routine(...)                  → show a confirmation card for a new routine
//   propose_routine_action(...)           → show a confirmation card for a routine change
//
// Speaks raw JSON-RPC 2.0 over stdio (no MCP SDK — house style, matches
// computer-proxy / permission-proxy). All state comes from env, injected by
// the harness when it builds the integration:
//   OMB_HARNESS_URL  base URL of the harness (http://127.0.0.1:8799)
//   OMB_BOT_ID       the calling bot's id (excluded from list_bots; sender)
//   OMB_COMMS_TOKEN  shared secret for the localhost-only internal endpoints
//   OMB_TURN_DEPTH   this turn's comms depth (the harness refuses recursion)
import readline from "node:readline";

import { CREDENTIAL_TARGETS, isCredentialTargetId } from "../../shared/credential-request.ts";
import { inboundText } from "../../shared/sign-in-request.ts";
import { harnessTool, MAX_CREATED_BOTS_PER_TURN, mcpToolDefinitions, timeoutFor } from "../tools/registry.ts";
import { routineFields } from "../tools/schedule.ts";

const HARNESS = process.env.OMB_HARNESS_URL ?? "http://127.0.0.1:8799";
const BOT_ID = process.env.OMB_BOT_ID ?? "";
const THREAD_ID = process.env.OMB_THREAD_ID ?? "";
const TOKEN = process.env.OMB_COMMS_TOKEN ?? "";
const DEPTH = Number(process.env.OMB_TURN_DEPTH ?? "0") || 0;

/** The uniform per-call ceiling on this lane, matching the HTTP tool
 *  loop's uniform `toolTimeoutMs` (drivers/chat-completions/loop.ts).
 *  Every hop this proxy makes is awaited with nothing behind it: a harness
 *  endpoint that never answers — a host probe inside it that never
 *  returns — wedges the call, the bot's turn, and the session with it,
 *  indefinitely (BF-2782: a fleet-inspection call hung a live Director
 *  turn mid-step).  So each call carries its own deadline, set from the
 *  tool's registry ceiling and enforced by a timer in this process that
 *  aborts the in-flight hop: deterministic code in the call path, with
 *  nothing watching the call and nothing judging it.  A tool whose record
 *  declares an MCP-surface ceiling (job_output's longer wait) keeps that
 *  number; this is only the default.  OMB_TOOL_CALL_TIMEOUT_MS overrides
 *  the default so tests can run the same code against a ceiling they can
 *  wait out; the harness never sets it. */
const MCP_TOOL_CALL_TIMEOUT_MS = 90_000;
const TOOL_CALL_TIMEOUT_OVERRIDE_MS = Number(process.env.OMB_TOOL_CALL_TIMEOUT_MS ?? "") || undefined;

/** How long one tools/call may run before this proxy stops it: the
 *  tool's own MCP-surface ceiling from the registry when it declares
 *  one, else the uniform default. */
function toolCallTimeoutMs(name: string): number {
  const tool = harnessTool(name);
  const declared = tool ? timeoutFor(tool, "mcp") : undefined;
  return declared ?? TOOL_CALL_TIMEOUT_OVERRIDE_MS ?? MCP_TOOL_CALL_TIMEOUT_MS;
}
// This proxy is a bare child process, so it cannot share a JS closure with
// the harness the way `server/tools/agents.ts#createAgentTools` does for
// the HTTP lane — see `MAX_CREATED_BOTS_PER_TURN`'s own comment in
// registry.ts.  This process's own lifetime is this lane's turn scope, so a
// local counter is still the right mechanism here; only the NUMBER is
// shared now, so the two lanes cannot drift on it.
let createdThisTurn = 0;

/** Every tool's wire definition now comes from the registry — `list_bots`,
 *  `ask_bot` and `list_routines` since PR 4, the remaining five as of this
 *  PR.  This proxy renders them onto the MCP wire instead of keeping a
 *  second copy that can drift from the HTTP lane's; `callTool` below still
 *  owns EXECUTION for every one of them, because this process reaches the
 *  harness only over the loopback + COMMS_TOKEN hop and has no in-process
 *  host to hand the call to.
 *
 *  The gate is deliberately wide open: the harness decides whether to mount
 *  this proxy at all, and by the time the process exists the bot has peer
 *  comms.  Every guard that matters is enforced by the `/api/internal/`
 *  endpoint each tool calls, not by what `tools/list` advertises. */
const REGISTRY_TOOLS = mcpToolDefinitions({
  agents: true,
  commsDepth: 0,
  maxCommsDepth: 1,
  chiefOfStaff: true,
  // Jobs P2.  The harness sets OMB_JOBS=1 only on a turn it decided to mount
  // the job tools on, so this gate is the harness's own verdict and not a
  // second guess at it: no env, no job tools on this wire.  The settings it
  // reads are the same per-turn values the HTTP lane's tool host gets, so the
  // two lanes' descriptions cannot drift.
  jobs: process.env.OMB_JOBS === "1",
  // Zulip (docs/zulip.md).  Same shape as jobs: the harness sets OMB_ZULIP=1
  // only for a bot whose Zulip identity is connected, and the
  // `/api/internal/zulip` endpoints decide every target from this process's
  // comms grant, never from the arguments.
  zulip: process.env.OMB_ZULIP === "1",
});

// The publication order shipped CLI engines already see.  Spelled out so
// reordering the registry's own array cannot silently reorder this wire
// list too.
const MCP_TOOL_ORDER = [
  "list_bots",
  "coordinate_bots",
  "assignment_status",
  "create_bot",
  "request_credential",
  "request_sign_in",
  "list_routines",
  "propose_routine",
  "propose_routine_action",
  // Background jobs (jobs P2).  Listed after the fleet tools so a turn that
  // mounts them publishes its existing surface unchanged first.
  ...(process.env.OMB_JOBS === "1" ? ["job_start", "job_output", "job_list", "job_kill"] : []),
  // Zulip, last: a turn without it publishes the existing surface unchanged.
  ...(process.env.OMB_ZULIP === "1" ? ["zulip_reply", "zulip_post", "zulip_follow_topic"] : []),
];

const TOOLS_BY_NAME = new Map(REGISTRY_TOOLS.map((tool) => [tool.name, tool]));

const TOOLS = MCP_TOOL_ORDER.map((name) => {
  const tool = TOOLS_BY_NAME.get(name);
  if (!tool) throw new Error(`agents-proxy: no definition for ${name}`);
  return tool;
});

type Json = Record<string, unknown>;
type RoutineAction = "update" | "pause" | "resume" | "run_now" | "delete";

const send = (msg: Json) => process.stdout.write(JSON.stringify(msg) + "\n");
const ok = (id: unknown, result: unknown) => send({ jsonrpc: "2.0", id, result });
const rpcErr = (id: unknown, code: number, message: string) => send({ jsonrpc: "2.0", id, error: { code, message } });
const textResult = (id: unknown, text: string, isError = false) =>
  ok(id, { content: [{ type: "text", text }], isError });

async function api(path: string, init?: RequestInit, signal?: AbortSignal): Promise<Json> {
  const res = await fetch(HARNESS + path, {
    ...init,
    signal: signal ? (init?.signal ? AbortSignal.any([init.signal, signal]) : signal) : init?.signal,
    headers: { "content-type": "application/json", authorization: `Bearer ${TOKEN}`, ...init?.headers },
  });
  const body = (await res.json().catch(() => ({}))) as Json;
  if (!res.ok) throw new Error(String(body.error ?? `HTTP ${res.status}`));
  return body;
}

function jsonRecord(value: unknown): value is Json {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/** One background-job tool call (jobs P2).  A hop to the harness, which owns
 *  the registry, the fences, the refusals and the approval.  The token in
 * *this* process is the identity, so no bot or thread is ever named here;
 *  `isError` is carried straight back because a refused start (an unanswered
 *  card, a Windows host, an admission refusal) must read as a refusal to the
 *  model and not as a job that started. */
async function jobCall(
  action: "start" | "output" | "list" | "kill",
  args: Json,
  signal?: AbortSignal,
): Promise<{ text: string; isError?: boolean }> {
  const r = await api(
    action === "list" ? "/api/internal/jobs" : `/api/internal/jobs/${action}`,
    {
      method: "POST",
      body: JSON.stringify(args),
    },
    signal,
  );
  return { text: typeof r.text === "string" ? r.text : JSON.stringify(r), isError: r.isError === true };
}

function routineAction(value: unknown): RoutineAction | null {
  return value === "update" || value === "pause" || value === "resume" || value === "run_now" || value === "delete"
    ? value
    : null;
}

function confirmationResult(r: Json, fallback: string): { text: string } {
  const summary = typeof r.summary === "string" && r.summary.trim() ? `\n\n${r.summary.trim()}` : "";
  return {
    text: `A confirmation card is now visible to the user for ${fallback}.${summary}\n\nThis change has not been applied yet. End this turn and wait for the user to confirm or deny the card; do not claim the routine was created or changed before confirmation.`,
  };
}

async function callTool(
  name: string,
  args: Json,
  signal?: AbortSignal,
): Promise<{ text: string; isError?: boolean }> {
  // Every hop below runs under the caller's deadline: when it fires, the
  // in-flight fetch is aborted rather than awaited forever.
  const apiWithDeadline = (path: string, init?: RequestInit) => api(path, init, signal);
  if (name === "list_bots") {
    const r = await apiWithDeadline(`/api/internal/agents?self=${encodeURIComponent(BOT_ID)}`);
    const bots = (r.bots as Array<Json>) ?? [];
    if (!bots.length) return { text: "No other bots in this section yet." };
    const lines = bots.map((b) => {
      const role = b.title ? ` — ${b.title}` : "";
      const about = b.description ? ` (${String(b.description).slice(0, 120)})` : "";
      // `off` rides the row only for a bot that is switched Off, exactly as it
      // does on the HTTP lane, so a peer can tell before it tries a handoff.
      return `- ${b.name}${role}${about} [id: ${b.id}, model: ${b.model}${b.busy ? ", busy" : ""}${b.off === true ? ", off" : ""}]`;
    });
    return { text: `Other bots you can message with coordinate_bots:\n${lines.join("\n")}` };
  }
  if (name === "coordinate_bots") {
    const listed = Array.isArray(args.bot_ids) ? args.bot_ids : [];
    const single = args.bot_id;
    const botIds = listed.map((value) => String(value ?? "").trim()).filter(Boolean);
    if (single !== undefined && single !== null) {
      const extra = String(single).trim();
      if (extra) botIds.push(extra);
    }
    const message = String(args.message ?? "").trim();
    if (botIds.length === 0 || !message) return { text: "coordinate_bots needs bot_ids and message.", isError: true };
    const body: Record<string, unknown> = {
      fromBotId: BOT_ID,
      fromThreadId: THREAD_ID,
      botIds,
      message,
      depth: DEPTH,
    };
    if (typeof args.reason === "string" && args.reason.trim()) body.reason = args.reason.trim();
    if (args.rework === true) body.rework = true;
    if (args.thread === "standing" || args.thread === "new") body.thread = args.thread;
    if (args.reply === "resume" || args.reply === "none") body.reply = args.reply;
    if (args.consult === true) body.consult = true;
    if (args.done_when === String(args.done_when)) {
      const doneWhen = String(args.done_when).trim();
      if (doneWhen) body.doneWhen = doneWhen;
    }
    const r = await apiWithDeadline(`/api/internal/coordinate-bots`, { method: "POST", body: JSON.stringify(body) });
    if (r.error && !Array.isArray(r.assignments)) return { text: `Couldn't hand that off: ${r.error}`, isError: true };
    return { text: typeof r.message === "string" ? r.message : "Handed off." };
  }
  if (name === "assignment_status") {
    const id = args.id === String(args.id) ? String(args.id).trim() : "";
    const query = id ? `?id=${encodeURIComponent(id)}` : "";
    const r = await apiWithDeadline(`/api/internal/assignment-status${query}`, {
      method: "POST",
      body: JSON.stringify(id ? { fromBotId: BOT_ID, fromThreadId: THREAD_ID, id } : { fromBotId: BOT_ID, fromThreadId: THREAD_ID }),
    });
    if (r.error) return { text: `Couldn't read that assignment: ${r.error}`, isError: true };
    return { text: JSON.stringify(r) };
  }
  if (name === "create_bot") {
    const botName = String(args.name ?? "").trim();
    const role = String(args.role ?? "").trim();
    const instructions = String(args.instructions ?? "").trim();
    if (!botName || !role || !instructions) {
      return { text: "create_bot needs name, role, and instructions.", isError: true };
    }
    if (createdThisTurn >= MAX_CREATED_BOTS_PER_TURN) {
      return { text: `You can create at most ${MAX_CREATED_BOTS_PER_TURN} bots in one turn. Use the team you have before adding more.`, isError: true };
    }
    const r = await apiWithDeadline(`/api/internal/create-bot`, {
      method: "POST",
      body: JSON.stringify({
        fromBotId: BOT_ID,
        fromThreadId: THREAD_ID,
        name: botName,
        role,
        instructions,
      }),
    });
    createdThisTurn += 1;
    return {
      text: `Created @${r.name ?? botName} in ${r.section ?? "General"} [id: ${r.id}]. Assign work with coordinate_bots.`,
    };
  }
  if (name === "request_credential") {
    const credentialId = args.credential_id;
    if (!isCredentialTargetId(credentialId)) {
      return { text: "request_credential needs a supported credential_id.", isError: true };
    }
    const reason = typeof args.reason === "string" ? args.reason.trim().slice(0, 240) : "";
    const r = await apiWithDeadline("/api/internal/request-credential", {
      method: "POST",
      body: JSON.stringify({
        fromBotId: BOT_ID,
        fromThreadId: THREAD_ID,
        credentialId,
        ...(reason ? { reason } : {}),
      }),
    });
    if (r.alreadyConfigured) {
      return { text: `${r.label ?? CREDENTIAL_TARGETS[credentialId].label} is already configured. Continue the task.` };
    }
    return {
      text: `A secure ${r.label ?? CREDENTIAL_TARGETS[credentialId].label} card is now visible to the user. End this turn; BotFleet will resume the task after they save or decline. Never ask them to paste the key into chat.`,
    };
  }
  if (name === "request_sign_in") {
    const site = inboundText(args.site);
    if (!site) return { text: "request_sign_in needs a site, like example.com.", isError: true };
    const reason = inboundText(args.reason).slice(0, 280);
    const payload = {
      fromBotId: BOT_ID,
      fromThreadId: THREAD_ID,
      site,
      reason,
    };
    const r = await apiWithDeadline("/api/internal/request-sign-in", {
      method: "POST",
      body: JSON.stringify(payload),
    });
    const named = inboundText(r.site) || site;
    return {
      text: `A Sign in needed card for ${named} is now visible. End this turn. The person signs in on the computer where you work. Never ask them to paste a password or one-time code into chat.`,
    };
  }
  if (name === "list_routines") {
    const routineId = typeof args.routine_id === "string" ? args.routine_id.trim() : "";
    const query = new URLSearchParams({ fromBotId: BOT_ID, fromThreadId: THREAD_ID });
    if (routineId) query.set("routineId", routineId);
    const r = await apiWithDeadline(`/api/internal/routines?${query.toString()}`);
    const routines = Array.isArray(r.routines) ? r.routines : [];
    const now = typeof r.now === "string" ? r.now : new Date().toISOString();
    const timeZone = typeof r.timeZone === "string" && r.timeZone ? r.timeZone : "local computer timezone";
    if (r.routine) {
      return { text: JSON.stringify({ now, timeZone, routine: r.routine }) };
    }
    // A budget-trimmed list must say so: pass the omitted count through, and
    // never report "no routines" when rows were only cut for size.
    const routinesOmitted = typeof r.routinesOmitted === "number" && r.routinesOmitted > 0 ? r.routinesOmitted : 0;
    if (!routines.length && !routinesOmitted) {
      return { text: `This bot has no routines. Current time: ${now}. Timezone: ${timeZone}.` };
    }
    return {
      text: JSON.stringify({ now, timeZone, routines, ...(routinesOmitted ? { routinesOmitted } : {}) }),
    };
  }
  if (name === "propose_routine") {
    const { fields: routine, error: scheduleError } = routineFields(args);
    if (scheduleError) return { text: scheduleError, isError: true };
    if (!routine.name || !routine.instructions || !routine.schedule) {
      return { text: "propose_routine needs name, instructions, and schedule.", isError: true };
    }
    const r = await apiWithDeadline("/api/internal/routine-requests", {
      method: "POST",
      body: JSON.stringify({
        fromBotId: BOT_ID,
        fromThreadId: THREAD_ID,
        action: "create",
        routine,
      }),
    });
    return confirmationResult(r, `the new routine “${routine.name}”`);
  }
  if (name === "propose_routine_action") {
    const routineId = String(args.routine_id ?? "").trim();
    const action = routineAction(args.action);
    if (!routineId || !action) {
      return { text: "propose_routine_action needs a routine_id and supported action.", isError: true };
    }
    const body: Json = {
      fromBotId: BOT_ID,
      fromThreadId: THREAD_ID,
      action,
      routineId,
    };
    if (action === "update") {
      if (!jsonRecord(args.changes)) {
        return { text: "The update action needs at least one field in changes.", isError: true };
      }
      const { fields: changes, error: scheduleError } = routineFields(args.changes);
      if (scheduleError) return { text: scheduleError, isError: true };
      if (!Object.keys(changes).length) {
        return { text: "The update action needs at least one supported field in changes.", isError: true };
      }
      body.changes = changes;
    } else if (args.changes !== undefined) {
      return { text: `The ${action} action does not accept changes.`, isError: true };
    }
    const r = await apiWithDeadline("/api/internal/routine-requests", {
      method: "POST",
      body: JSON.stringify(body),
    });
    return confirmationResult(r, `${action.replace("_", " ")} on routine ${routineId}`);
  }
  // Background jobs (jobs P2).  Every one of these is a thin hop: the harness
  // owns the registry, the fences, the refusals and the approval, and decides
  // the caller's identity from this process's own comms token.  Nothing here
  // names a bot, a thread or a job the model did not name — the token does.
  if (name === "job_start") {
    return jobCall("start", args, signal);
  }
  if (name === "job_output") {
    return jobCall("output", args, signal);
  }
  if (name === "job_list") {
    return jobCall("list", args, signal);
  }
  if (name === "job_kill") {
    return jobCall("kill", args, signal);
  }
  // Zulip.  A thin hop like the job tools: the comms token is the identity,
  // and the harness answers a refusal as `isError` so the model reads it as
  // "not posted" rather than as a post that happened.
  if (name === "zulip_reply" || name === "zulip_post" || name === "zulip_follow_topic") {
    const route = name === "zulip_reply" ? "reply" : name === "zulip_post" ? "post" : "follow";
    const r = await apiWithDeadline(`/api/internal/zulip/${route}`, {
      method: "POST",
      body: JSON.stringify(args),
    });
    return { text: String(r.text ?? JSON.stringify(r)), isError: r.isError === true };
  }
  return { text: `Unknown tool: ${name}`, isError: true };
}

async function handle(msg: Json) {
  const id = msg.id;
  const method = msg.method as string | undefined;
  if (!method) return;
  const params = (msg.params ?? {}) as Json;
  switch (method) {
    case "initialize":
      ok(id, {
        protocolVersion: (params.protocolVersion as string) ?? "2024-11-05",
        capabilities: { tools: {} },
        serverInfo: { name: "opengrokbot-agents", version: "0.1.0" },
      });
      return;
    case "notifications/initialized":
    case "notifications/cancelled":
      return;
    case "ping":
      ok(id, {});
      return;
    case "tools/list":
      ok(id, { tools: TOOLS });
      return;
    case "tools/call": {
      const name = params.name as string;
      if (!TOOLS.some((t) => t.name === name)) return rpcErr(id, -32602, `Unknown tool: ${name}`);
      // The call carries its own deadline: a timer in this process, set
      // from the tool's registry ceiling, aborts the call when it fires.
      // An overrun comes back as a visible error in the same words the
      // HTTP tool loop uses — never as a result the tool did not
      // produce — and the proxy answers the next call normally, so the
      // bot's session survives the stop.
      const timeoutMs = toolCallTimeoutMs(name);
      const abort = new AbortController();
      const timer = setTimeout(() => abort.abort(), timeoutMs);
      timer.unref?.();
      try {
        const { text, isError } = await Promise.race([
          callTool(name, (params.arguments ?? {}) as Json, abort.signal),
          new Promise<never>((_, reject) => {
            abort.signal.addEventListener("abort", () => reject(new Error("tool call deadline exceeded")), { once: true });
          }),
        ]);
        textResult(id, text, isError);
      } catch (e) {
        if (abort.signal.aborted) {
          textResult(id, `Tool ${name} did not finish within ${Math.round(timeoutMs / 1000)}s and was stopped.`, true);
        } else {
          textResult(id, (e as Error).message, true);
        }
      } finally {
        clearTimeout(timer);
      }
      return;
    }
    default:
      if (id !== undefined) rpcErr(id, -32601, `Method not found: ${method}`);
  }
}

const rl = readline.createInterface({ input: process.stdin, terminal: false });
rl.on("line", (line) => {
  const t = line.trim();
  if (!t) return;
  let msg: Json;
  try {
    msg = JSON.parse(t) as Json;
  } catch {
    return;
  }
  void handle(msg).catch((e) => {
    if (msg.id !== undefined) rpcErr(msg.id, -32603, (e as Error).message);
  });
});
rl.on("close", () => process.exit(0));
