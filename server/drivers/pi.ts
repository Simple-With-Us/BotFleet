// pi — the pi coding agent (@earendil-works/pi-coding-agent) as a native engine.
//
// pi exposes a JSON-RPC mode over stdio (`pi --mode rpc --no-session`) rather
// than ACP, so — like the Claude Code and Codex CLIs — it gets a native driver
// that speaks its own protocol and emits canonical RuntimeEvents. pi is a
// BYOK agent: credentials live in ~/.pi/agent/auth.json and are injected by
// the pi binary itself, so this driver holds no API key and needs no sign-in.
//
// Conversation continuity: the first turn sends `new_session` and remembers
// the returned `sessionFile`; later turns send `switch_session` with that
// path (the way Claude Code resumes by session id). `sessionFile` is the
// resumeCursor the harness persists per thread.
//
// Model ids in the picker are `provider/modelId` composites (e.g.
// `ollama-cloud/glm-5.2`); `set_model` splits that into pi's separate
// `{provider, modelId}` fields. Live local hosts (oMLX / Ollama / EXO /
// LM Studio / Unsloth) land as `host::model` inject ids the same way the
// other engines do: mergeLocalInject lists them in Custom, and a pick
// upserts ~/.pi/agent/models.json so pi can reach the host. The live
// catalog is probed from `get_available_models` and every entry is flagged
// `custom` because pi is a custom-only (BYOK) engine — the model picker's
// Local pane only lists `custom` options for custom-only engines.
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

import { PROVIDER_CREDENTIAL_ENV, stripWorkspaceCredentialEnv } from "../config.ts";
import { computerProxyEnv } from "../container-computer.ts";
import { hostToolPrefix, turnComputerMounts } from "../computer-grants.ts";
import { augmentedPath } from "../env-path.ts";
import { toolFields } from "../tool-fields.ts";
import { describeResult } from "../../shared/tool-activity.ts";
import { captureInput, captureOutput } from "../../shared/item-io.ts";
import {
  classifyVersionProbeFailure,
  describeSpawnFailure,
  killCliTree,
  LastKnownAnswer,
  logProbeFailure,
  spawnCli,
} from "../procs.ts";
import { mcpStdioServer } from "../mcp-gate-config.ts";
import { SPAWNED_PROXIES } from "../proxy-paths.ts";
import { STDERR_EXCERPT_HEAD, STDERR_EXCERPT_TAIL, stderrExcerpt } from "../stderr-excerpt.ts";
import { readHostLoad, resolveInitDeadline } from "./acp/init-deadline.ts";

import type {
  DriverCreateInput,
  EffortLevel,
  ModelCatalog,
  ProviderDriver,
  ProviderInstance,
  ProviderSnapshot,
  RuntimeEvent,
  RuntimeEventListener,
  SendTurnInput,
} from "../contracts.ts";
import { EFFORT_LEVELS, newEventId, newId } from "../contracts.ts";
import { awaitSeatCredentials, launchedChildCredentials, primeSeatCredentials, seatCredentialsReady } from "../child-credentials.ts";
import {
  decodeInjectId,
  encodeInjectId,
  hostApiKey,
  localHost,
  mergeLocalInject,
} from "./local-inject.ts";
import { appendNative } from "./native.ts";
import { planSessionPrompt, recordSessionPromptDelivered } from "./prompt-split.ts";

const DRIVER_KIND = "piAgent";
const PI_ARGS = ["--mode", "rpc", "--no-session"];
const NODE_ENV_FLAG = { ELECTRON_RUN_AS_NODE: "1" };

/** Harness effort → pi thinking level (`set_thinking_level`). The sets match
 * one-for-one except for the name of the lowest rung: the harness calls it
 * "none", pi calls it "off". Exported for the test. */
export function piThinkingLevel(effort: EffortLevel): (typeof EFFORT_LEVELS)[number] | "off" {
  return effort === "none" ? "off" : effort;
}

/** Mirror of the Claude driver's integration → stdio MCP mount: every entry is
 * a JSON-RPC 2.0 stdio server the pi-mcp-extension consumes. Returns null when
 * there is nothing to mount (the common case). */
export function buildMcpServers(turn: SendTurnInput): Record<string, unknown> | null {
  const servers: Record<string, unknown> = {};
  if (turn.integrations?.composio) servers.composio = { ...turn.integrations.composio };
  // Every computer the bot was granted, each under its own server name. This
  // was an if/else if, so a bot holding both a remote desktop and this machine
  // only ever received one of them — whichever the harness happened to set.
  for (const mount of turnComputerMounts(turn.integrations)) {
    if (mount.box) {
      servers[mount.name] = {
        command: process.execPath,
        args: [SPAWNED_PROXIES.computer],
        env: { ...NODE_ENV_FLAG, ...computerProxyEnv(mount.box) },
      };
    } else if (mount.stdio) {
      const local = mount.stdio;
      servers[mount.name] = {
        command: local.command,
        args: local.args,
        env: local.env,
        // Host control carries scope so the extension gates every call behind
        // a permission card; isolated computers deliberately omit it.
        ...(local.scope ? { scope: local.scope } : {}),
      };
    }
  }
  if (turn.integrations?.agents) servers.agents = { ...turn.integrations.agents };
  if (turn.integrations?.phone) servers.phone = { ...turn.integrations.phone };
  // The shared-memory (recall) proxy rides the same stdio path every other
  // integration here does; it was simply never added, so pi bots had no
  // corpus at all while twelve other engines did.
  if (turn.integrations?.qdrant) servers.qdrant = { ...turn.integrations.qdrant };
  if (turn.integrations?.dweb) {
    servers.dweb = {
      command: process.execPath,
      args: [SPAWNED_PROXIES.dweb],
      env: { ...NODE_ENV_FLAG, DWEB_URL: turn.integrations.dweb.url },
    };
  }
  // The person's own MCP servers:  the ones the workspace shares and the
  // ones this bot owns.  A URL server rides BotFleet's remote proxy, so it
  // reaches the engine over stdio the same way every other server here
  // does, and a credential in its headers travels in the 0600 mcp.json
  // rather than on argv.
  for (const [name, server] of Object.entries(turn.integrations?.custom ?? {})) {
    if (servers[name]) continue;
    const stdio = mcpStdioServer(server, { nodeEnv: { ELECTRON_RUN_AS_NODE: "1" } });
    if (!stdio) continue;
    servers[name] = { command: stdio.command, args: stdio.args ?? [], env: stdio.env ?? {} };
  }
  return Object.keys(servers).length ? servers : null;
}

/** A pi `get_available_models` response payload, parsed at its I/O boundary. */
interface PiModelEntry {
  provider: string;
  id: string;
  name?: string;
}
interface PiModelsResponse {
  type: "response";
  command: "get_available_models";
  success: boolean;
  data?: { models?: PiModelEntry[] };
}

/** Pure parser: turn a `get_available_models` stdout blob into a catalog.
 *  Every option is `custom` (pi is BYOK) and id is the `provider/modelId`
 *  composite the picker and `set_model` both use. Exported for the test. */
export function parsePiCatalog(stdout: string, fallbackDefault = ""): ModelCatalog {
  const options: Array<{ id: string; label: string; custom: true }> = [];
  let def = fallbackDefault;
  for (const line of stdout.split("\n")) {
    if (!line.trim()) continue;
    let msg: unknown;
    try {
      msg = JSON.parse(line);
    } catch {
      continue;
    }
    const res = msg as PiModelsResponse;
    if (res?.type !== "response" || res.command !== "get_available_models" || !res.success) continue;
    for (const m of res.data?.models ?? []) {
      if (!m?.provider || !m?.id) continue;
      const id = `${m.provider}/${m.id}`;
      options.push({ id, label: m.name ?? m.id, custom: true });
    }
    break;
  }
  if (!def && options.length) def = options[0]!.id;
  return { default: def, options };
}

/** Split a picker id into pi's `{provider, modelId}`. Accepts both the
 *  native `provider/modelId` composite and a live-host `host::model`
 *  inject id. */
export function splitPiModel(id: string): { provider: string; modelId: string } | null {
  const inject = decodeInjectId(id);
  if (inject) return { provider: inject.host, modelId: inject.model };
  if (!id.includes("/")) return null;
  const [provider, ...rest] = id.split("/");
  if (!provider || !rest.length) return null;
  return { provider, modelId: rest.join("/") };
}

/** Prefer live `host::model` inject rows over the same model already
 *  listed as `host/model` from ~/.pi/agent/models.json, so Custom does
 *  not show duplicates. */
export function preferPiInjectRows(catalog: ModelCatalog): ModelCatalog {
  const injectIds = new Set(
    catalog.options.filter((option) => decodeInjectId(option.id)).map((option) => option.id),
  );
  if (!injectIds.size) return catalog;
  const options = catalog.options.filter((option) => {
    if (decodeInjectId(option.id)) return true;
    const slash = option.id.indexOf("/");
    if (slash <= 0) return true;
    return !injectIds.has(encodeInjectId(option.id.slice(0, slash), option.id.slice(slash + 1)));
  });
  let def = catalog.default;
  if (def && !options.some((option) => option.id === def)) {
    const slash = def.indexOf("/");
    const mapped = slash > 0 ? encodeInjectId(def.slice(0, slash), def.slice(slash + 1)) : "";
    def = injectIds.has(mapped) ? mapped : (options[0]?.id ?? "");
  }
  return { default: def, options };
}

export async function applyPiLocalCatalog(
  catalog: ModelCatalog,
  env: Record<string, string | undefined> = process.env,
  fetchImpl: typeof fetch = fetch,
): Promise<ModelCatalog> {
  return preferPiInjectRows(await mergeLocalInject(catalog, env, fetchImpl));
}

function piAgentDir(env: Record<string, string | undefined>): string {
  return join(env.HOME || env.USERPROFILE || homedir(), ".pi", "agent");
}

/** Has pi been signed in, or does it have a key to work with?
 *
 * Env-aware on purpose: an instance can carry its own HOME, and probing the
 * server process's home instead would report another account's login. */
function piAuthenticated(env: Record<string, string | undefined>): boolean {
  if (env.PI_API_KEY?.trim()) return true;
  return existsSync(join(piAgentDir(env), "auth.json"));
}

/** Upsert a live local host into ~/.pi/agent/models.json so `set_model`
 *  can reach it. Existing providers and models are kept. Returns the
 *  `{provider, modelId}` pair pi's RPC expects, or null when the picker
 *  id is not a model at all. */
export function ensurePiInjectModel(
  modelId: string,
  env: Record<string, string | undefined> = process.env,
): { provider: string; modelId: string } | null {
  const split = splitPiModel(modelId);
  if (!split) return null;
  const inject = decodeInjectId(modelId);
  if (!inject) return split;
  const host = localHost(inject.host);
  if (!host) return split;

  const dir = piAgentDir(env);
  mkdirSync(dir, { recursive: true });
  const path = join(dir, "models.json");
  let root: Record<string, unknown> = { providers: {} };
  if (existsSync(path)) {
    try {
      const parsed = JSON.parse(readFileSync(path, "utf8")) as unknown;
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        root = parsed as Record<string, unknown>;
      } else {
        // Malformed — do not destroy the file; still return the split so
        // set_model can try.
        return split;
      }
    } catch {
      return split;
    }
  }

  const providers =
    root.providers && typeof root.providers === "object" && !Array.isArray(root.providers)
      ? { ...(root.providers as Record<string, unknown>) }
      : {};
  const previous = providers[inject.host];
  const existing: Record<string, unknown> =
    previous && typeof previous === "object" && !Array.isArray(previous)
      ? { ...(previous as Record<string, unknown>) }
      : {
          baseUrl: host.baseUrl,
          api: "openai-completions",
          apiKey: hostApiKey(host, env),
          compat: { supportsDeveloperRole: false, supportsReasoningEffort: true },
          models: [] as Array<Record<string, unknown>>,
        };
  existing.baseUrl = host.baseUrl;
  existing.api = typeof existing.api === "string" && existing.api ? existing.api : "openai-completions";
  existing.apiKey = hostApiKey(host, env);
  if (!existing.compat) {
    existing.compat = { supportsDeveloperRole: false, supportsReasoningEffort: true };
  }
  const models: Array<Record<string, unknown>> = Array.isArray(existing.models)
    ? existing.models.filter(
        (row): row is Record<string, unknown> => Boolean(row) && typeof row === "object" && !Array.isArray(row),
      )
    : [];
  if (!models.some((row) => row.id === inject.model)) {
    models.push({
      id: inject.model,
      name: inject.model,
      reasoning: true,
      input: ["text"],
      contextWindow: 131072,
      maxTokens: 16384,
    });
  }
  existing.models = models;
  providers[inject.host] = existing;
  root.providers = providers;
  writeFileSync(path, `${JSON.stringify(root, null, 2)}\n`, { mode: 0o600 });
  try {
    chmodSync(path, 0o600);
  } catch {
    // Windows ignores POSIX modes; keep the inject even if chmod is unsupported.
  }
  return split;
}

/** The pi-side default model, read from ~/.pi/agent/settings.json so the
 *  catalog's `default` matches what `pi` would actually run. Missing file →
 *  empty string, and the first option is used instead. */
function readPiDefaultModel(env: Record<string, string | undefined>): string {
  const home = env.HOME || env.USERPROFILE || homedir();
  try {
    const s = JSON.parse(readFileSync(`${home}/.pi/agent/settings.json`, "utf8")) as {
      defaultProvider?: string;
      defaultModel?: string;
    };
    return s.defaultProvider && s.defaultModel ? `${s.defaultProvider}/${s.defaultModel}` : "";
  } catch {
    return "";
  }
}

/** Probe the live catalog by spawning `pi --mode rpc --no-session`, sending
 *  `get_available_models`, and parsing the response. A failed probe resolves
 *  with an empty catalog — the instance reports unavailable via snapshot. */
export async function fetchPiModels(
  cli: string,
  env: Record<string, string | undefined>,
): Promise<ModelCatalog> {
  const child = spawnCli(cli, PI_ARGS, { stdio: ["pipe", "pipe", "pipe"], env });
  // nothing reads the probe's stderr; drain it so a chatty pi cannot fill
  // the pipe and block before it answers
  child.stderr?.resume();
  return new Promise((resolve) => {
    let buf = "";
    let done = false;
    const fallbackDefault = readPiDefaultModel(env);
    const finish = (catalog: ModelCatalog) => {
      if (done) return;
      done = true;
      try {
        killCliTree(child);
      } catch {
        /* already gone */
      }
      resolve(catalog);
    };
    const timer = setTimeout(() => finish({ default: "", options: [] }), 15_000);
    timer.unref?.();
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk: string) => {
      buf += chunk;
      let nl: number;
      while ((nl = buf.indexOf("\n")) !== -1) {
        const line = buf.slice(0, nl);
        buf = buf.slice(nl + 1);
        if (!line.trim()) continue;
        const parsed = parsePiCatalog(line + "\n", fallbackDefault);
        if (parsed.options.length || line.includes('"get_available_models"')) {
          clearTimeout(timer);
          finish(parsed);
          return;
        }
      }
    });
    child.on("error", () => finish({ default: "", options: [] }));
    child.on("close", () => finish({ default: "", options: [] }));
    try {
      child.stdin.write(JSON.stringify({ id: "catalog", type: "get_available_models" }) + "\n");
    } catch {
      finish({ default: "", options: [] });
    }
  });
}

/** How much of a turn child's stderr is kept at each end.  The middle of a
 *  long log is dropped as it arrives; only its length is counted. */
const PI_STDERR_KEEP = 4_096;

/** A readable excerpt of a child's stderr from its kept head and tail and
 *  the total length seen, in the same head … omitted … tail shape as
 *  `stderrExcerpt`, with the omitted count taken from the real total. */
export function summarizeStderr(head: string, tail: string, total: number): string {
  if (total <= head.length + tail.length) return stderrExcerpt(head + tail);
  const start = head.trimStart().slice(0, STDERR_EXCERPT_HEAD);
  const end = tail.trimEnd().slice(-STDERR_EXCERPT_TAIL);
  return `${start}\n… ${Math.max(0, total - start.length - end.length)} characters omitted …\n${end}`;
}

/** pi-ai's terminal stop reason → the harness vocabulary.  `length` is a
 *  reply cut off by the output-token limit, which reads as a finished turn
 *  unless it is named. */
export function piStopReason(stopReason: string | undefined): string {
  if (stopReason === "cancelled" || stopReason === "aborted") return "cancelled";
  if (stopReason === "length") return "max_tokens";
  return "end_turn";
}

export interface PiConfig {
  cli: string;
  /** Full-auto: never ask before an action. Host control is unavailable in
   * this mode — the same knob as Claude's `bypassPermissions` and the ACP
   * engines' `fullAuto`. */
  fullAuto: boolean;
}

function decodeConfig(raw: unknown): PiConfig {
  if (raw === null || raw === undefined) return { cli: "pi", fullAuto: false };
  if (typeof raw !== "object") throw new Error("pi config must be an object");
  const obj = raw as { cli?: unknown; fullAuto?: unknown };
  if (obj.cli !== undefined && typeof obj.cli !== "string") throw new Error("pi config `cli` must be a string");
  if (obj.fullAuto !== undefined && typeof obj.fullAuto !== "boolean") throw new Error("pi config `fullAuto` must be a boolean");
  return {
    cli: obj.cli && obj.cli.trim() ? obj.cli.trim() : "pi",
    fullAuto: obj.fullAuto === true,
  };
}

const EMPTY: ModelCatalog = { default: "", options: [] };

/** The parsed pi RPC event we branch on — only the fields this driver reads. */
interface PiEvent {
  type: string;
  // response
  command?: string;
  success?: boolean;
  data?: unknown;
  // message_update
  assistantMessageEvent?: { type?: string; delta?: string };
  // tool_execution_*
  toolCallId?: string;
  toolName?: string;
  isError?: boolean;
  /** the step's payload and its result — pi names these inconsistently
   * across versions, so the transcript row reads whichever arrived */
  args?: unknown;
  input?: unknown;
  arguments?: unknown;
  result?: unknown;
  output?: unknown;
  content?: unknown;
  error?: unknown;
  // turn_end / message_end
  message?: { stopReason?: string; errorMessage?: string; usage?: { input?: number; output?: number } };
  usage?: { input?: number; output?: number };
  // extension_ui_request
  id?: string;
  method?: string;
  options?: unknown[];
  title?: string;
}

function piEnvironment(source: Record<string, string | undefined>): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...source, PATH: augmentedPath() };
  // pi is BYOK and reads provider keys straight from its environment: an
  // inherited key would silently flip billing onto one the user never granted
  // pi, and workspace credentials are the harness's secrets, not pi's. The
  // keys pi may use live in its own settings file, so the child inherits
  // neither list.
  stripWorkspaceCredentialEnv(env);
  for (const key of PROVIDER_CREDENTIAL_ENV) delete env[key];
  return env;
}

export const PiDriver: ProviderDriver<PiConfig> = {
  driverKind: DRIVER_KIND,
  metadata: {
    displayName: "pi",
    supportsMultipleInstances: true,
    access: "custom",
    // Mirrors the `capabilities` block in `create` below.
    channelWiring: { agentsMcp: true, computerMcp: true, composioMcp: true, localComputerMcp: true, images: true },
  },
  install: {
    command: {
      darwin: "npm install -g @earendil-works/pi-coding-agent",
      linux: "npm install -g @earendil-works/pi-coding-agent",
      win32: "npm install -g @earendil-works/pi-coding-agent",
    },
    needsNode: true,
    docsUrl: "https://pi.dev",
  },
  models: EMPTY,
  decodeConfig,
  defaultConfig: () => decodeConfig({}),

  async create(input: DriverCreateInput<PiConfig>): Promise<ProviderInstance> {
    const { instanceId, config } = input;
    const catalogEnv = piEnvironment({ ...process.env, ...input.environment });
    let models = EMPTY;
    const refreshModels = async () => {
      let base = models;
      try {
        const resolved = await fetchPiModels(config.cli, catalogEnv);
        if (resolved.options.length) base = resolved;
      } catch {
        // Keep the last usable catalog when the probe fails.
      }
      try {
        const next = await applyPiLocalCatalog(base, catalogEnv);
        if (next.options.length) models = next;
      } catch {
        if (base.options.length) models = base;
      }
    };
    await refreshModels();

    const listeners = new Set<RuntimeEventListener>();
    // one active turn per thread
    const active = new Map<string, {
      stop: () => void;
      turnId: string;
      pending: Map<string, (decision: { behavior: "allow" | "deny" | "answer"; message?: string }) => void>;
      child?: { stdin: { write: (s: string) => void } };
    }>();

    const emit = (event: RuntimeEvent) => {
      for (const l of [...listeners]) l(event);
    };
    const base = (threadId: string, turnId: string) => ({
      eventId: newEventId(),
      provider: DRIVER_KIND,
      providerInstanceId: instanceId,
      threadId,
      turnId,
      createdAt: new Date().toISOString(),
    });

    const sendTurn = async (turn: SendTurnInput) => {
      const { threadId } = turn;
      // The seat's CLI login is read in the BACKGROUND, and the read is started
      // here, before the guard:  the guard and the registration that follows it
      // have to stay free of `await`, or a second turn on this thread would walk
      // through the guard the first one already passed.
      primeSeatCredentials(turn.launchIdentity?.seat);
      // The seat's credential read is started here, before the guard, so
      // it may still be in flight.  Waiting for it before the guard
      // keeps the slot free while the vault answers and leaves the
      // guard and the registration that follows it atomic.
      if (!seatCredentialsReady(turn.launchIdentity?.seat)) await awaitSeatCredentials(turn.launchIdentity?.seat);
      if (active.has(threadId)) throw new Error("a turn is already running on this thread");
      // Host control always routes through the permission card: the
      // pi-mcp-extension gates every `local-computer` scoped call behind
      // ctx.ui.confirm, which reaches the harness as request.opened whatever
      // the instance's fullAuto says — so a full-auto bot can mount the
      // desktop and the bot's Auto policy still decides each action.
      const controlsHost = hostToolPrefix(turnComputerMounts(turn.integrations)) !== null;
      const turnId = newId();
      const pending = new Map<string, (decision: { behavior: "allow" | "deny" | "answer"; message?: string }) => void>();
      let settled = false;

      // Write ~/.pi/agent/models.json before creating any credential-bearing
      // MCP temp files. If model setup fails, there is nothing sensitive to
      // clean up yet.
      if (typeof turn.model === "string" && turn.model) {
        ensurePiInjectModel(turn.model, { ...process.env, ...input.environment });
      }

      // integrations → stdio MCP servers for the pi-mcp-extension. The config
      // carries credentials (box token, composio key, comms token), so it goes
      // into a 0600 temp file removed when the turn settles — never on argv.
      const mcpServers = buildMcpServers(turn);
      let mcpTempDir: string | null = null;
      if (mcpServers) {
        mcpTempDir = mkdtempSync(join(tmpdir(), "omb-pi-mcp-"));
        try {
          writeFileSync(join(mcpTempDir, "mcp.json"), JSON.stringify({ mcpServers }), { mode: 0o600 });
        } catch (err) {
          // A failed write must not leave the temp dir behind — a partial file
          // could still hold the box token / composio key / comms token.
          try {
            rmSync(mcpTempDir, { recursive: true, force: true });
          } catch {
            /* best effort */
          }
          throw err;
        }
      }
      const childArgs = mcpServers ? [...PI_ARGS, "-e", SPAWNED_PROXIES.piMcpExtension] : PI_ARGS;

      // spawnCli can throw synchronously (unresolvable CLI); if it does, the
      // 0600 temp file with the box token / composio key / comms token must
      // not be left on disk — settle() never runs because no child existed.
      // The IIFE is async because the seat's CLI login is read before the
      // spawn; the try still covers the spawn itself.
      const child = await (async () => {
        try {
          return spawnCli(config.cli, childArgs, {
            stdio: ["pipe", "pipe", "pipe"],
            cwd: turn.cwd,
            env: launchedChildCredentials(
              piEnvironment({
                ...process.env,
                ...input.environment,
                ...(mcpServers && mcpTempDir ? { OMB_MCP_CONFIG: join(mcpTempDir, "mcp.json") } : {}),
              }),
              turn.launchIdentity,
              turn.launchIdentity?.seat,
            ),
          });
        } catch (err) {
          if (mcpTempDir) {
            try {
              rmSync(mcpTempDir, { recursive: true, force: true });
            } catch {
              /* best effort */
            }
          }
          throw err;
        }
      })();
      let buf = "";
      let assistantText = "";
      // Drain stderr into a bounded head + tail.  Nothing read stderr before,
      // so a pi that logged more than a pipe buffer (64 KB) blocked on its
      // own write and never exited: the turn hung until the harness's
      // 20-minute stall watchdog, and a crash said nothing about why.
      let stderrHead = "";
      let stderrTail = "";
      let stderrTotal = 0;
      child.stderr?.setEncoding("utf8");
      child.stderr?.on("data", (chunk: string) => {
        stderrTotal += chunk.length;
        if (stderrHead.length < PI_STDERR_KEEP) {
          const room = PI_STDERR_KEEP - stderrHead.length;
          stderrHead += chunk.slice(0, room);
          chunk = chunk.slice(room);
        }
        if (chunk) stderrTail = (stderrTail + chunk).slice(-PI_STDERR_KEEP);
      });
      const stderrSummary = () => summarizeStderr(stderrHead, stderrTail, stderrTotal);
      // true once the child is gone, so a later RPC fails at once instead of
      // waiting out its whole response timeout on a dead pipe
      let exited = false;
      // resolve one-shot RPC responses (new_session / switch_session / set_model)
      const responseWaiters = new Map<string, { resolve: (data: unknown) => void; reject: (err: Error) => void; timer: NodeJS.Timeout }>();
      const rejectWaiters = (err: Error) => {
        for (const waiter of responseWaiters.values()) {
          clearTimeout(waiter.timer);
          waiter.reject(err);
        }
        responseWaiters.clear();
      };
      const awaitResponse = (command: string, timeoutMs = 20_000) => {
        const response = new Promise<unknown>((resolve, reject) => {
          if (exited) {
            reject(new Error("pi process exited before replying"));
            return;
          }
          const timer = setTimeout(() => {
            responseWaiters.delete(command);
            reject(new Error(`pi ${command} timed out`));
          }, timeoutMs);
          timer.unref?.();
          responseWaiters.set(command, { resolve, reject, timer });
        });
        // Each waiter is created before its request is sent.  If the send
        // throws, the turn fails through the catch below and nothing awaits
        // this promise; mark it handled so its later rejection cannot crash
        // the harness as an unhandled rejection.  Awaiting it still throws.
        response.catch(() => undefined);
        return response;
      };
      child.stdin.on("error", () => rejectWaiters(new Error("pi stdin closed")));
      const send = (obj: Record<string, unknown>) => {
        appendNative(threadId, { dir: "out", source: "pi.rpc", msg: obj });
        child.stdin.write(JSON.stringify(obj) + "\n");
      };

      /** Emit buffered assistant text as its own item, then clear it. */
      const flushAssistantText = () => {
        const text = assistantText;
        assistantText = "";
        if (!text.trim()) return;
        emit({ ...base(threadId, turnId), type: "item.completed", itemType: "assistant_text", text });
      };

      const settle = (ok: boolean, stopReason?: string | null, usage?: { input?: number; output?: number }) => {
        if (settled) return;
        settled = true;
        flushAssistantText();
        emit({
          ...base(threadId, turnId),
          type: "turn.completed",
          ok,
          stopReason: stopReason ?? (ok ? "end_turn" : "failed"),
          ...(usage ? { usage: { input: usage.input ?? 0, output: usage.output ?? 0 } } : {}),
        });
        try {
          child.stdin.end();
        } catch {
          /* already closed */
        }
        try {
          killCliTree(child);
        } catch {
          /* already gone */
        }
        if (mcpTempDir) {
          try {
            rmSync(mcpTempDir, { recursive: true, force: true });
          } catch {
            /* best effort */
          }
        }
        active.delete(threadId);
      };

      /** Fail the turn with a reason the person can read.  Once the turn is
       *  in `active`, every failure goes through here rather than a throw:
       *  the harness's sendTurn catch never calls interruptTurn, so a throw
       *  left the entry behind and every later turn on the thread answered
       *  "a turn is already running". */
      const fail = (stopReason: string, message: string) => {
        if (settled) return;
        emit({ ...base(threadId, turnId), type: "runtime.error", message: message.slice(0, 2_000) });
        settle(false, stopReason);
      };

      const stop = () => {
        try {
          send({ type: "abort" });
        } catch {
          /* ignore */
        }
        try {
          killCliTree(child);
        } catch {
          /* ignore */
        }
        // A person stopped this turn: interrupted, not a success (audit
        // E6, #647 convention).
        settle(false, "interrupted");
      };
      active.set(threadId, { stop, turnId, pending, child });

      const onEvent = (evt: PiEvent) => {
        appendNative(threadId, { dir: "in", source: "pi.rpc", msg: evt });
        switch (evt.type) {
          case "response": {
            if (evt.command && responseWaiters.has(evt.command)) {
              const waiter = responseWaiters.get(evt.command)!;
              responseWaiters.delete(evt.command);
              clearTimeout(waiter.timer);
              if (evt.success) waiter.resolve(evt.data);
              else {
                const detail = typeof evt.error === "string" && evt.error.trim() ? `: ${evt.error.trim().slice(0, 500)}` : "";
                waiter.reject(new Error(`pi ${evt.command} failed${detail}`));
              }
            }
            return;
          }
          case "message_update": {
            const e = evt.assistantMessageEvent;
            if (!e) return;
            if (e.type === "text_delta" && typeof e.delta === "string") {
              assistantText += e.delta;
              emit({ ...base(threadId, turnId), type: "content.delta", streamKind: "assistant_text", delta: e.delta });
            } else if (e.type === "thinking_delta" && typeof e.delta === "string") {
              emit({ ...base(threadId, turnId), type: "content.delta", streamKind: "reasoning_text", delta: e.delta });
            }
            return;
          }
          case "tool_execution_start": {
            flushAssistantText();
            emit({
              ...base(threadId, turnId),
              type: "item.started",
              itemType: "tool",
              itemId: evt.toolCallId,
              title: String(evt.toolName ?? "tool").slice(0, 80),
              ...toolFields(evt.toolName, evt.args ?? evt.input ?? evt.arguments),
              ...captureInput(evt.args ?? evt.input ?? evt.arguments),
            });
            return;
          }
          case "tool_execution_end": {
            emit({
              ...base(threadId, turnId),
              type: "item.completed",
              itemType: "tool",
              itemId: evt.toolCallId,
              ok: !evt.isError,
              detail: describeResult(evt.result ?? evt.output ?? evt.content ?? evt.error),
              ...captureOutput(evt.result ?? evt.output ?? evt.content ?? evt.error),
            });
            return;
          }
          case "extension_ui_request": {
            // pi floods setWidget/setStatus for TUI bookkeeping; only
            // select/confirm/input are questions that wait for an answer.
            if (evt.method === "select" || evt.method === "confirm" || evt.method === "input") {
              flushAssistantText();
              const reqId = evt.id ?? newId();
              const isQuestion = evt.method === "input";
              // Register BEFORE emitting: the harness may auto-approve from
              // inside its synchronous request.opened listener. Emitting first
              // made respondToRequest see no pending ask, return unavailable,
              // then fall back to a human card on every "Always allow" call.
              pending.set(reqId, (decision) => {
                if (decision.behavior === "deny") send({ type: "extension_ui_response", id: reqId, cancelled: true });
                else if (isQuestion) send({ type: "extension_ui_response", id: reqId, value: decision.message ?? "" });
                else send({ type: "extension_ui_response", id: reqId, confirmed: true });
              });
              emit({
                ...base(threadId, turnId),
                requestId: reqId,
                type: "request.opened",
                requestType: isQuestion ? "question" : "permission",
                textReply: isQuestion ? true : undefined,
                tool: String(evt.title ?? "pi"),
                summary: String(evt.title ?? "pi wants confirmation"),
                approvalScope: controlsHost ? "local-computer" : undefined,
              });
            }
            return;
          }
          case "turn_end":
          case "agent_end": {
            const sr = evt.message?.stopReason;
            // toolUse means pi ran a tool and auto-continues next turn to
            // answer — settling now would drop the final reply.
            if (sr === "toolUse" || sr === "tool_use" || sr === "tool_calls") return;
            const usage = evt.usage ?? evt.message?.usage;
            if (sr === "error" || sr === "failed") {
              emit({
                ...base(threadId, turnId),
                type: "runtime.error",
                message: String(evt.message?.errorMessage ?? "pi turn failed").slice(0, 2_000),
              });
              settle(false, "failed", usage);
              return;
            }
            settle(true, piStopReason(sr), usage);
            return;
          }
          default:
            return;
        }
      };

      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (chunk: string) => {
        buf += chunk;
        let nl: number;
        while ((nl = buf.indexOf("\n")) !== -1) {
          const line = buf.slice(0, nl);
          buf = buf.slice(nl + 1);
          if (!line.trim()) continue;
          try {
            onEvent(JSON.parse(line) as PiEvent);
          } catch {
            /* skip non-JSON line */
          }
        }
      });
      child.on("error", (err) => {
        exited = true;
        const spawnFailure = describeSpawnFailure(err as NodeJS.ErrnoException, config.cli);
        rejectWaiters(new Error(spawnFailure.message));
        if (settled) return;
        emit({ ...base(threadId, turnId), type: "runtime.error", message: spawnFailure.message, setup: spawnFailure.setup });
        settle(false);
      });
      child.on("close", (code, signal) => {
        exited = true;
        // a close without a terminal event is a failed turn, never a hang;
        // "close" fires after stderr has drained, so the excerpt is whole
        rejectWaiters(new Error("pi process exited before replying"));
        const excerpt = stderrSummary();
        fail("exit_before_result", `pi exited ${code ?? signal ?? "unexpectedly"} before agent_end${excerpt ? `: ${excerpt}` : ""}`);
      });

      emit({ ...base(threadId, turnId), type: "turn.started" });

      try {
        // handshake: resume the remembered session or start a fresh one. The
        // harness persists session.started.sessionId as the resumeCursor and
        // hands it back next turn, so that id IS the resume handle — pi's
        // sessionFile, which switch_session expects as `sessionPath`.
        const sessionPath = typeof turn.resumeCursor === "string" ? turn.resumeCursor : null;
        let sessionFile = sessionPath;
        try {
          // Loading a saved session reads its whole file, which stretches
          // with host load the way a cold boot does; scale the deadline the
          // same way the ACP initialize deadline is scaled.
          const hsPromise = sessionPath
            ? awaitResponse("switch_session", resolveInitDeadline({ engineBaseMs: 20_000, load: readHostLoad() }).timeoutMs)
            : awaitResponse("new_session");
          send(sessionPath ? { type: "switch_session", sessionPath } : { type: "new_session" });
          const hs = (await hsPromise) as { sessionFile?: string; sessionId?: string } | undefined;
          if (hs?.sessionFile) sessionFile = hs.sessionFile;
          emit({
            ...base(threadId, turnId),
            type: "session.started",
            sessionId: sessionFile ?? hs?.sessionId ?? null,
            model: turn.model ?? null,
          });
        } catch (error) {
          if (settled) return { turnId };
          if (sessionPath) {
            // Prompting now would run on the empty --no-session context: the
            // bot answers with no memory of the thread while the person
            // believes it has one.  Fail instead; resume_failed tells the
            // harness to drop the dead cursor so the next turn starts fresh.
            fail(
              "resume_failed",
              `The saved pi session could not be resumed: ${error instanceof Error ? error.message : String(error)}`,
            );
            return { turnId };
          }
          // a fresh turn without a session can still try a bare prompt; pi
          // --no-session accepts a prompt without an explicit session.
        }
        if (settled) return { turnId };

        // Pin the chosen model (composite id or host::model inject → provider +
        // modelId), and FAIL the turn if the pin does not take.
        //
        // This used to swallow the rejection and keep going on whatever model
        // pi had, while session.started had already told the UI and the usage
        // ledger which model was running.  A turn billed to one model and
        // reported as another is worse than a turn that refuses: the person
        // reads an answer believing a model they did not get produced it.
        // Same rule the ACP core states for session/set_model.
        const chosen = typeof turn.model === "string" ? splitPiModel(turn.model) : null;
        if (chosen) {
          const modelPromise = awaitResponse("set_model");
          send({ type: "set_model", provider: chosen.provider, modelId: chosen.modelId });
          try {
            await modelPromise;
          } catch (error) {
            fail(
              "model_refused",
              `pi refused the model ${chosen.provider}/${chosen.modelId}: ${
                error instanceof Error ? error.message : String(error)
              }`,
            );
            return { turnId };
          }
        }

        // pin reasoning effort after the model (the supported level set is
        // model-dependent); a rejection keeps the engine default
        if (turn.effort) {
          try {
            const levelPromise = awaitResponse("set_thinking_level");
            send({ type: "set_thinking_level", level: piThinkingLevel(turn.effort) });
            await levelPromise;
          } catch {
            /* keep going on the engine default */
          }
        }
        if (settled) return { turnId };

        // BF-1411: a resumed session already carries the system prompt
        // from its first turn.  Plan against the receipt this session last
        // carried — the full prompt rides only until a receipt exists, and
        // after that only a changed volatile half rides, as a labelled
        // note.  A fresh session keeps the full composition and records its
        // receipt, so its own resumes can plan against it.
        const receiptKey = sessionFile ?? sessionPath;
        const promptPlan = sessionPath && receiptKey ? planSessionPrompt("pi", receiptKey, turn) : null;
        const message = promptPlan ? promptPlan.text : turn.system ? `${turn.system}\n\n${turn.text}` : turn.text;
        send({ type: "prompt", message });
        if (promptPlan) promptPlan.commit();
        else if (!sessionPath && receiptKey) recordSessionPromptDelivered("pi", receiptKey, turn);
      } catch (error) {
        fail("failed", `pi turn setup failed: ${error instanceof Error ? error.message : String(error)}`);
      }

      return { turnId };
    };

    // Last good `--version`, so one probe that runs out of time on a busy
    // Mac does not flip a working pi to "not installed".
    const lastKnownVersion = new LastKnownAnswer<string>();
    const snapshot = async (): Promise<ProviderSnapshot> => {
      // Its place among overlapping probes: taken before the process starts,
      // so a slow older probe cannot replace what a newer one remembered.
      const versionOrder = lastKnownVersion.begin();
      const startedAt = Date.now();
      const probed = await new Promise<{ version: string | null; error: Error | null }>((resolve) => {
        let child: ReturnType<typeof spawnCli>;
        try {
          child = spawnCli(config.cli, ["--version"], {
            stdio: ["ignore", "pipe", "pipe"],
            env: piEnvironment({ ...process.env, ...input.environment }),
          });
        } catch (error) {
          resolve({ version: null, error: error as Error });
          return;
        }
        let out = "";
        let settled = false;
        const settle = (value: { version: string | null; error: Error | null }) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          resolve(value);
        };
        child.stdout?.setEncoding("utf8");
        child.stdout?.on("data", (c: string) => (out += c));
        child.stderr?.resume();
        const timer = setTimeout(() => {
          try {
            killCliTree(child);
          } catch {
            /* ignore */
          }
          settle({
            version: null,
            error: Object.assign(new Error(`\`${config.cli}\` did not exit within 20000ms`), { timedOut: true }),
          });
        }, 20000);
        timer.unref?.();
        child.on("error", (error) => settle({ version: null, error }));
        child.on("close", (code) =>
          settle({
            version: out.trim() || null,
            error: out.trim() ? null : Object.assign(new Error(`exit ${code}`), { code }),
          }),
        );
      });
      let version = probed.version;
      if (version) {
        lastKnownVersion.record(version, versionOrder);
      } else {
        const elapsed = Date.now() - startedAt;
        logProbeFailure(instanceId, `${config.cli} --version`, probed.error, elapsed);
        const failure = classifyVersionProbeFailure(probed.error, config.cli, input.displayName || "pi", elapsed, 20000);
        const remembered = failure.kind === "transient" ? lastKnownVersion.get() : null;
        if (remembered) {
          // Only a probe that gave no answer may stand on the last good
          // version.  A missing or broken binary is a verdict.
          version = remembered;
        } else {
          if (failure.kind !== "transient") lastKnownVersion.forget(versionOrder);
          return failure.kind === "transient"
            ? { state: "unavailable", transient: true, reason: failure.reason }
            : { state: "unavailable", reason: failure.reason };
        }
      }
      // pi keeps its credentials in its own data root; there is no sign-in
      // subcommand to probe, so read the file it writes.  Reporting a
      // hardcoded `true` meant an installed-but-unauthenticated pi looked
      // ready and the setup affordance never appeared — the user found out
      // when a turn failed instead.
      return {
        state: "available",
        version,
        authenticated: piAuthenticated({ ...process.env, ...input.environment }),
      };
    };

    return {
      instanceId,
      driverKind: DRIVER_KIND,
      displayName: input.displayName,
      enabled: input.enabled,
      get models() {
        return models;
      },
      refreshModels,
      snapshot,
      adapter: {
        provider: DRIVER_KIND,
        capabilities: {
          // model is set per turn via set_model before prompt
          sessionModelSwitch: "in-session",
          // Integrations arrive as stdio MCP servers mounted by the
          // pi-mcp-extension (pi core has no MCP client of its own).
          agentsMcp: true,
          computerMcp: true,
          composioMcp: true,
          phoneMcp: true,
          // Shared memory (recall) mounts through the same extension, so the
          // dispatcher may hand this engine the proxy.
          qdrantMcp: true,
          customMcp: true,
          // Host control (the user's real Mac) rides the pi-native permission
          // card (`ctx.ui.confirm` → extension_ui_request) gated in the
          // extension regardless of fullAuto, so it is offered in every mode
          // like the other brokered engines.
          localComputerMcp: true,
          // Images ride the ordinary prompt as <attached-image path> refs the
          // agent opens with its read tool — no native image blocks needed,
          // same as every other CLI engine.
          images: true,
          // Reasoning effort pins pi's thinking level per turn (none → off).
          // xhigh/max only land on models that expose them; pi rejects an
          // unsupported level and the turn keeps the engine default.
          effortLevels: EFFORT_LEVELS,
          // pi core runs its own bash/edit/write without asking, in every
          // mode (fullAuto changes nothing here); only host-control MCP calls
          // reach a card, and auto-review never answers those.  Its steps do
          // arrive as tool_execution_start, so review can watch them.
          reviewHook: "after",
          // Jobs matrix: BotFleet's own job tools arrive through the same
          // pi-mcp-extension that already carries ask_bot, and the chain is
          // proven end to end in server/drivers/pi-jobs.test.ts — the real
          // extension, the real agents-proxy, jobs mounted, reaching the
          // harness.  Helpers are still unverified and stay `none`.
          backgroundJobs: "emulated",
          helpers: "none",
        },
        sendTurn,
        interruptTurn: async (threadId) => active.get(threadId)?.stop(),
        respondToRequest: async (threadId, requestId, decision) => {
          const entry = active.get(threadId);
          const answer = entry?.pending.get(requestId);
          if (!entry || !answer) return "unavailable";
          entry.pending.delete(requestId);
          answer({ behavior: decision.behavior, message: decision.message });
          emit({
            ...base(threadId, entry.turnId),
            requestId,
            type: "request.resolved",
            behavior: decision.behavior,
            source: "user",
          });
          return decision.behavior === "allow" ? "allowed-once" : decision.behavior === "answer" ? "answered" : "rejected";
        },
        hasSession: (threadId) => active.has(threadId),
        stopAll: async () => {
          for (const { stop } of active.values()) stop();
        },
        onEvent: (listener) => {
          listeners.add(listener);
          return () => listeners.delete(listener);
        },
      },
      dispose: async () => {
        for (const { stop } of active.values()) stop();
        listeners.clear();
      },
    };
  },
};
