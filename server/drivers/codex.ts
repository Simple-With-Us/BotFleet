// Codex driver — upstream CodexDriver skeleton over agentcal's
// drivers/codex.js runtime: the official `codex` CLI headless over its
// app-server JSON-RPC protocol (newline-delimited JSON on stdio).
// Completion is a real `turn/completed` notification; approval requests
// arrive as in-process server→client JSON-RPC requests and surface as
// canonical request.opened events (answered via respondToRequest — no MCP
// proxy or unix socket needed, unlike claude). Verified against
// codex-cli 0.144.4 by agentcal.
//
// resumeCursor is the codex thread id; a later turn tries thread/resume and
// fails visibly when the native session cannot be restored.
import { homedir } from "node:os";

import { z } from "zod";

import { stripWorkspaceCredentialEnv } from "../config.ts";
import { computerProxyEnv } from "../container-computer.ts";
import { hostToolPrefix, turnComputerMounts } from "../computer-grants.ts";
import {
  classifyVersionProbeFailure,
  describeSpawnFailure,
  execCli,
  killCliTree,
  LastKnownAnswer,
  logProbeFailure,
  spawnCli,
} from "../procs.ts";
import { mcpStdioServer } from "../mcp-gate-config.ts";
import { SPAWNED_PROXIES } from "../proxy-paths.ts";

import type {
  DriverCreateInput,
  ProviderDriver,
  ProviderInstance,
  ProviderSnapshot,
  RuntimeEvent,
  RuntimeEventListener,
  SendTurnInput,
} from "../contracts.ts";
import { newEventId, newId } from "../contracts.ts";
import { awaitSeatCredentials, launchedChildCredentials, primeSeatCredentials, seatCredentialsReady } from "../child-credentials.ts";
import { codexShellPolicyArgs } from "../launch-identity.ts";
import {
  decodeCodexSelection,
  readCodexModelCatalogDetailed,
  STATIC_CODEX_MODELS,
  type CodexCatalogMemory,
  type CodexProbeFailure,
} from "./codex-catalog.ts";
import { codexLocalProviderArgs } from "./local-inject.ts";
import { augmentedPath } from "../env-path.ts";
import { toolFields } from "../tool-fields.ts";
import { describeResult } from "../../shared/tool-activity.ts";
import { captureInput, captureOutput } from "../../shared/item-io.ts";
import { classifyError, computeBackoff, RETRY_MAX_ATTEMPTS } from "./retry.ts";
import { classifyResumeFailure, mayReplay, recoveryPromptFor } from "../resume-recovery.ts";
import { appendNative } from "./native.ts";
import { planSessionPrompt, recordSessionPromptDelivered, type SessionPromptPlan } from "./prompt-split.ts";

export { decodeCodexSelection, readCodexModelCatalog, STATIC_CODEX_MODELS } from "./codex-catalog.ts";

const DRIVER_KIND = "codex";
const codexNonemptyString = z.string().min(1);
const codexTextReplyQuestions = z.tuple([
  z.object({ id: codexNonemptyString, isOther: z.literal(true), isSecret: z.literal(false) }),
]);

/** The part of a Codex item that is the step's INPUT: the command, the files
 * it changes, the tool and its arguments, the search.  The item also carries
 * its own outcome (status, output, exit code), which belongs to OUT, and its
 * id, which is the key. */
const CODEX_ITEM_OUTCOME_FIELDS = new Set([
  "id",
  "status",
  "aggregatedOutput",
  "output",
  "result",
  "error",
  "exitCode",
  "durationMs",
]);

function codexItemInput(item: Record<string, unknown>): Record<string, unknown> {
  const input: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(item)) {
    if (!CODEX_ITEM_OUTCOME_FIELDS.has(key)) input[key] = value;
  }
  return input;
}

// A resumed thread keeps the model it was started with, so changing the bot's
// model cannot fix a retired one there — only a fresh thread or a rewind can.
function unknownModelMessage(resumed: boolean): string {
  return resumed
    ? "This conversation's Codex model isn't available.  Start a new thread or rewind."
    : "This Codex model isn't available.  Pick another model in Settings.";
}

class CodexResumeError extends Error {
  constructor(options?: { cause?: unknown }) {
    super(
      "The saved Codex session could not be resumed.  Start a fresh task or rewind this conversation to replay its visible history.",
      options,
    );
    this.name = "CodexResumeError";
  }
}

class CodexRpcError extends Error {
  code: unknown;

  constructor(error: { code?: unknown; message?: string }) {
    super(error.message ?? JSON.stringify(error));
    this.code = error.code;
  }
}

function missingNativeCodexThread(error: unknown, cursor: string): boolean {
  // Codex's local thread/resume rejection, verified with an empty native home.
  // A generic 404, auth error, timeout or prose mentioning a missing thread is
  // not evidence that the native history was lost. Unknown versions fail closed.
  return error instanceof CodexRpcError && error.code === -32600 &&
    error.message === `no rollout found for thread id ${cursor}`;
}


export interface CodexConfig {
  cli: string;
  fullAuto: boolean;
}

function decodeConfig(raw: unknown): CodexConfig {
  const o = (raw ?? {}) as Record<string, unknown>;
  return {
    cli: typeof o.cli === "string" ? o.cli : "codex",
    fullAuto: o.fullAuto === true,
  };
}

const QUESTION_TIMEOUT_NOTE = "No answer was given — use your best judgment.";
const DENY_TIMEOUT_NOTE =
  "BotFleet: nobody answered this permission request in time. Skip this action and finish what you can without it.";

type StdioMcpServer = { command: string; args: string[]; env: Record<string, string> };

function mountMcpServer(
  appServerArgs: string[],
  env: Record<string, string | undefined>,
  name: string,
  server: StdioMcpServer,
  mounted?: Set<string>,
): void {
  mounted?.add(name);
  Object.assign(env, server.env);
  const prefix = `mcp_servers.${name}`;
  appServerArgs.push(
    "-c", `${prefix}.command=${JSON.stringify(server.command)}`,
    "-c", `${prefix}.args=${JSON.stringify(server.args)}`,
    // Values stay in the child environment; argv contains names only so
    // credentials never appear in process listings or diagnostics.
    "-c", `${prefix}.env_vars=${JSON.stringify(Object.keys(server.env))}`,
    "-c", `${prefix}.default_tools_approval_mode="auto"`,
  );
}

/** What `codex login status` said, or undefined when it said nothing
 * recognizable.  A signed-out CLI exits 1 with "Not logged in" on stderr, so
 * the text decides regardless of the exit code; a probe that timed out or
 * printed nothing is inconclusive, never a sign-out. */
export function codexLoginAnswer(output: string): boolean | undefined {
  if (/\bnot logged in\b/i.test(output)) return false;
  if (/^logged in\b/im.test(output)) return true;
  return undefined;
}

export const CodexDriver: ProviderDriver<CodexConfig> = {
  driverKind: DRIVER_KIND,
  metadata: {
    displayName: "Codex",
    supportsMultipleInstances: true,
    // Mirrors the `capabilities` block in `create` below.
    channelWiring: { agentsMcp: true, computerMcp: true, composioMcp: true, localComputerMcp: true, images: true },
  },
  install: {
    command: {
      darwin: "npm install -g @openai/codex",
      linux: "npm install -g @openai/codex",
      win32: "npm install -g @openai/codex",
    },
    needsNode: true,
    docsUrl: "https://github.com/openai/codex",
    signInCommand: "codex login",
  },
  models: STATIC_CODEX_MODELS,
  decodeConfig,
  defaultConfig: () => decodeConfig({}),

  async create(input: DriverCreateInput<CodexConfig>): Promise<ProviderInstance> {
    const { instanceId, config } = input;
    const childEnv = (): Record<string, string | undefined> => {
      const env: Record<string, string | undefined> = {
        ...process.env,
        ...input.environment,
        PATH: augmentedPath(),
        NPM_CONFIG_LOGLEVEL: "error",
      };
      // The CLI owns its own ChatGPT login; a leaked API key silently flips
      // billing to pay-as-you-go (agentcal).
      delete env.OPENAI_API_KEY;
      // The harness process may hold workspace credentials (xai/box/voice
      // keys, env-injected at boot); none of them are this CLI's to see.
      stripWorkspaceCredentialEnv(env);
      return env;
    };
    const catalogEnv = childEnv();
    let models = STATIC_CODEX_MODELS;
    // Whether `models` ever held rows Codex itself answered with.  Once it
    // has, a failed probe must not swap those for BotFleet's own fallback.
    let modelsConfirmed = false;
    const catalogMemory: CodexCatalogMemory = {};
    let lastProbeFailure: CodexProbeFailure | null = null;
    const refreshModels = async () => {
      try {
        const { catalog, source } = await readCodexModelCatalogDetailed(catalogEnv, fetch, config.cli, {
          memory: catalogMemory,
          // 8 s by default.  A host under heavy load can need longer to spawn
          // the app-server; the list served meanwhile is the last good one,
          // so raising this only delays the refresh, never the picker.
          probeTimeoutMs: Number(process.env.OMB_CODEX_CATALOG_PROBE_MS) || undefined,
          // The probe used to fail silently, so a timeout under host load
          // looked the same as a CLI that answered with nothing.  Logged on a
          // change only: describe runs often and one line per pass is noise.
          onProbeFailure: (reason) => {
            if (reason === lastProbeFailure) return;
            lastProbeFailure = reason;
            console.warn(`[codex:${instanceId}] model catalog probe failed (${reason})`);
          },
        });
        if (!catalog.options.length) return;
        if (source === "static" && modelsConfirmed) return;
        if (source === "live") lastProbeFailure = null;
        models = catalog;
        modelsConfirmed = source !== "static";
      } catch {
        // Keep the last usable catalog when a local provider is down.
      }
    };
    await refreshModels();
    const listeners = new Set<RuntimeEventListener>();
    interface Turn {
      stop: () => void;
      turnId: string;
      asks: Map<string, (behavior: "allow" | "deny" | "answer", message?: string, source?: "user" | "timeout" | "system") => void>;
    }
    const active = new Map<string, Turn>();
    // codex thread ids this instance started in asking mode.  See the resume
    // decision in `sendTurn`: a sandbox is fixed at thread/start, so a later
    // host-control turn can only reuse a thread it knows was started brokered.
    const brokeredThreads = new Set<string>();
    // codex thread ids whose model was rejected (unknown_model).  A thread
    // keeps its start model, and the harness has already saved it as the
    // resume cursor, so resuming it after the user picks another model would
    // fail the same way.  A cursor in this set is never resumed; the next
    // turn starts a fresh thread on the newly selected model.
    const modelRejectedThreads = new Set<string>();

    const emit = (event: RuntimeEvent) => {
      for (const l of [...listeners]) l(event);
    };
    const base = (threadId: string, turnId: string) => ({
      eventId: newEventId(),
      provider: DRIVER_KIND,
      threadId,
      turnId,
      createdAt: new Date().toISOString(),
    });

    const sendTurn = async (turn: SendTurnInput) => {
      // One driver instance serves many threads. Interrupt state belongs to
      // this turn so activity elsewhere cannot cancel or revive its retry.
      let stopRequested = false;
      const { threadId } = turn;
      // The seat's CLI login is read in the BACKGROUND, and the read is
      // started here, before the guard:  the guard and the registration
      // that follows it have to stay free of `await`, or a second turn on
      // this thread would walk through the guard the first one already
      // passed.
      primeSeatCredentials(turn.launchIdentity?.seat);
      // The seat's credential read is started here, before the guard, so
      // it may still be in flight.  Waiting for it before the guard
      // keeps the slot free while the vault answers and leaves the
      // guard and the registration that follows it atomic.
      if (!seatCredentialsReady(turn.launchIdentity?.seat)) await awaitSeatCredentials(turn.launchIdentity?.seat);
      if (active.has(threadId)) throw new Error("a turn is already running on this thread");
      const turnId = newId();
      // Host control means the user's real desktop — the Local VM and a VPS
      // also arrive as stdio mounts, but they are isolated and carry no
      // scope.  A full-auto instance keeps its yolo switch for everything
      // else, but a turn that can click on this computer runs brokered: the
      // app-server is started on-request inside workspace-write, and every
      // approval reaches the harness, where the bot's Auto policy and the
      // destructive, sensitive and unattended guards decide.  That is what
      // `localComputerMcp: true` promises in server/contracts.ts, and what
      // lets a full-auto bot mount this computer at all.  The ACP core and
      // claude drivers already do exactly this; codex computed
      // `controlsHost` and spent it only on tagging the card's scope.
      //
      // Reached from a room as well as a 1:1 chat since the room lane started
      // resolving computers, so a full-auto Codex bot with This Computer now
      // asks in BOTH lanes.
      const computerMounts = turnComputerMounts(turn.integrations);
      const hostPrefix = hostToolPrefix(computerMounts);
      const controlsHost = hostPrefix !== null;
      // A turn the harness holds for auto-review (`holdForReview`) is
      // brokered for the same reason: the reviewer can only hold an ask the
      // app-server actually sends.  It runs inside workspace-write on-request
      // and resumes only a thread started brokered, exactly like a host turn.
      const brokered = (controlsHost || turn.holdForReview === true) && config.fullAuto;
      const turnFullAuto = config.fullAuto && !brokered;
      // a retry relaunches the whole app-server; the backoff is scaled down in
      // tests so a fake's transient failures don't stall real seconds
      const retryScale = Number(process.env.FAKE_CODEX_RETRY_SCALE ?? "1");
      // A missing native session is established before any prompt is sent.
      // Keep its rebuilt prompt across app-server relaunches: a fresh process
      // has no native history, and recomputing from turn.text loses it.
      let recoveredMissingSession = false;
      let rebuiltFromReplay = false;
      let promptText = turn.system ? `${turn.system}\n\n${turn.text}` : turn.text;

      const launchAttempt = async (attempt: number): Promise<void> => {
        // `childEnv()` is the instance's; the launch identity is this bot's
        // and this turn's, so it goes on last (a relaunch rebuilds it).
        const env = launchedChildCredentials(childEnv(), turn.launchIdentity, turn.launchIdentity?.seat);
        // The names this turn has already mounted.  A custom server of the
        // same name must not redirect one of the harness's own proxies, so
        // the custom set skips a name that is already taken.
        const mountedMcpNames = new Set<string>();
        const appServerArgs = [
          "app-server",
          ...codexLocalProviderArgs(env, turn.model),
          // The model's shell commands run under Codex's own environment
          // policy, which a user config can narrow to an allowlist.
          ...codexShellPolicyArgs(turn.launchIdentity),
        ];
        if (turn.integrations?.composio) {
          mountMcpServer(appServerArgs, env, "botfleet_connectors", turn.integrations.composio, mountedMcpNames);
        }
        if (turn.integrations?.agents) {
          mountMcpServer(appServerArgs, env, "agents", turn.integrations.agents, mountedMcpNames);
        }
        // One server per granted computer. This was an if/else if, which
        // handed a bot holding two desktops exactly one of them.
        for (const mount of turnComputerMounts(turn.integrations)) {
          if (mount.box) {
            const proxyEnv = computerProxyEnv(mount.box);
            mountMcpServer(appServerArgs, env, mount.name, {
              command: process.execPath,
              args: [SPAWNED_PROXIES.computer],
              env: {
                ELECTRON_RUN_AS_NODE: "1",
                OGB_BOX_ID: proxyEnv.OGB_BOX_ID ?? "",
                OGB_BOX_API: proxyEnv.OGB_BOX_API ?? "",
                OGB_BOX_TOKEN: proxyEnv.OGB_BOX_TOKEN ?? "",
                // who-is-driving endpoint, so a person taking the wheel in the
                // panel pauses this bot's hands mid-turn
                OMB_CONTROL_URL: proxyEnv.OMB_CONTROL_URL ?? "",
                OMB_CONTROL_TOKEN: proxyEnv.OMB_CONTROL_TOKEN ?? "",
              },
            }, mountedMcpNames);
          } else if (mount.stdio) {
            // The host daemon, the isolated Local VM, and a VPS desktop all
            // arrive as a direct CUA Driver stdio MCP server.
            mountMcpServer(appServerArgs, env, mount.name, mount.stdio, mountedMcpNames);
          }
        }
        if (turn.integrations?.phone) {
          const bridge = turn.integrations.phone;
          Object.assign(env, bridge.env);
          const prefix = "mcp_servers.botfleet_phone";
          appServerArgs.push(
            "-c", `${prefix}.command=${JSON.stringify(bridge.command)}`,
            "-c", `${prefix}.args=${JSON.stringify(bridge.args)}`,
            "-c", `${prefix}.env_vars=${JSON.stringify(Object.keys(bridge.env))}`,
            "-c", `${prefix}.default_tools_approval_mode="auto"`,
          );
        }
        if (turn.integrations?.qdrant) {
          mountMcpServer(appServerArgs, env, "qdrant", turn.integrations.qdrant, mountedMcpNames);
        }
        // The person's own MCP servers:  the ones the workspace shares and
        // the ones this bot owns.  A URL server rides BotFleet's remote
        // proxy, so it reaches the engine over stdio the same way every
        // other server here does, and a credential in its headers stays in
        // the child environment rather than on argv.
        for (const [name, server] of Object.entries(turn.integrations?.custom ?? {})) {
          // A name the harness already mounted keeps the harness's mount:
          // a custom server of the same name must not redirect one of the
          // harness's own proxies.
          if (mountedMcpNames.has(name)) continue;
          const stdio = mcpStdioServer(server, { nodeEnv: { ELECTRON_RUN_AS_NODE: "1" } });
          if (!stdio) continue;
          mountMcpServer(appServerArgs, env, name, {
            command: stdio.command,
            args: stdio.args ?? [],
            env: stdio.env ?? {},
          }, mountedMcpNames);
        }

        const child = spawnCli(config.cli, appServerArgs, {
          cwd: turn.cwd ?? homedir(),
          env,
          stdio: ["pipe", "pipe", "pipe"],
        });

      let abandoned = false;
      const state = {
        settled: false,
        lastText: "",
        sawStreamDelta: false,
        // this attempt continues a saved codex thread (thread/resume succeeded)
        resumed: false,
        // the codex thread this attempt resumed or started, once known
        codexThreadId: null as string | null,
        // codex reports token usage as a running THREAD total; the harness
        // wants this turn's figure, so the last report is banked on settle
        usage: undefined as { input: number; output: number; cachedInput?: number } | undefined,
        // helper-thread notifications kept out of this turn (see handleNotification)
        foreignThreadNotifications: 0,
        // helper thread id -> the spawn_agent item that started it
        helperParents: new Map<string, string>(),
      };

      const asks = new Map<string, (behavior: "allow" | "deny" | "answer", message?: string, source?: "user" | "timeout" | "system") => void>();
      let nextId = 1;
      const rpcPending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();

      const send = (obj: unknown) => {
        try {
          child.stdin.write(JSON.stringify(obj) + "\n");
        } catch {}
        appendNative(threadId, { dir: "out", source: "codex.app-server", msg: obj });
      };
      const request = (method: string, params: unknown, timeoutMs = 60_000) =>
        new Promise<any>((resolve, reject) => {
          const id = nextId++;
          // a wedged app-server can accept stdin and never reply; without this
          // the handshake await hangs forever and the bot stays busy for good
          const timer = setTimeout(() => {
            if (rpcPending.delete(id)) reject(new Error(`codex ${method} timed out after ${timeoutMs}ms`));
          }, timeoutMs);
          if (typeof timer.unref === "function") timer.unref();
          rpcPending.set(id, {
            resolve: (v) => {
              clearTimeout(timer);
              resolve(v);
            },
            reject: (e) => {
              clearTimeout(timer);
              reject(e);
            },
          });
          send({ jsonrpc: "2.0", id, method, params });
        });

      const stop = () => {
        stopRequested = true;
        killCliTree(child);
      };

      const settle = (ok: boolean, stopReason: string | null) => {
        if (state.settled) return;
        state.settled = true;
        if (state.foreignThreadNotifications > 0) {
          console.warn(`[codex] kept ${state.foreignThreadNotifications} helper-thread notification(s) out of this turn`);
        }
        for (const finish of [...asks.values()]) finish("deny", "BotFleet: the turn ended", "system");
        for (const p of rpcPending.values()) p.reject(new Error("turn settled"));
        rpcPending.clear();
        active.delete(threadId);
        emit({ ...base(threadId, turnId), type: "turn.completed", ok, stopReason, cost: null, ...(state.usage ? { usage: state.usage } : {}) });
        stop(); // the app-server never exits on its own
      };

      // server→client approval request → canonical request.opened
      // Native shell/file asks can run on the host, even with a remote
      // computer mounted. Only an MCP elicitation explicitly naming a
      // different granted computer may use that computer's coarse grants.
      // Host-scope tagging mirrors claude.ts: when this turn mounts the real
      // Mac (not a VM), every card carries approvalScope so the harness's
      // local-computer-block backstop applies to remembered always-allows.
      // Never resume this thread again: remembered here for this process,
      // and announced so the harness drops the saved cursor durably.
      const rejectThreadModel = (codexThreadId: string) => {
        modelRejectedThreads.add(codexThreadId);
        emit({ ...base(threadId, turnId), type: "session.invalidated", sessionId: codexThreadId, reason: "unknown_model" });
      };
      const handleServerRequest = (msg: any) => {
        const method = msg.method as string;
        const params = msg.params ?? {};
        const legacy = method === "execCommandApproval" || method === "applyPatchApproval";
        const isMcpElicitation =
          method === "mcpServer/elicitation/request" &&
          params?._meta?.codex_approval_kind === "mcp_tool_call";
        const isQuestion = method === "item/tool/requestUserInput";
        const mcpTool = isMcpElicitation
          ? String(params.message ?? "").match(/tool \"([^\"]+)\"/)?.[1]
          : undefined;
        let tool =
          isMcpElicitation
            ? (mcpTool ?? "mcp")
            : method === "item/fileChange/requestApproval" || method === "applyPatchApproval"
            ? "edit"
            : isQuestion
              ? "ask_user"
              : "shell";
        if (turnFullAuto && !isQuestion) {
          return send({
            jsonrpc: "2.0",
            id: msg.id,
            result: isMcpElicitation
              ? { action: "accept", content: {} }
              : { decision: legacy ? "approved" : "accept" },
          });
        }
        const requestId = newId();
        const remoteComputerAsk = isMcpElicitation && computerMounts.some((mount) =>
          mount.kind !== "local" && params.serverName === mount.name &&
          codexNonemptyString.safeParse(mcpTool).success,
        );
        if (remoteComputerAsk) tool = `mcp__${params.serverName}__${mcpTool}`;
        const approvalScope = remoteComputerAsk && params.serverName === "computer" ? "disposable-computer"
          : controlsHost && !remoteComputerAsk ? "local-computer" : undefined;
        const remoteShellCommand = codexNonemptyString.safeParse(
          remoteComputerAsk ? params._meta?.tool_params?.command : undefined,
        );
        const summary =
          remoteShellCommand.success
            ? remoteShellCommand.data
            : remoteComputerAsk
              ? mcpTool!
              : isMcpElicitation && typeof params.message === "string"
                ? params.message
            : typeof params.command === "string"
            ? params.command
            : Array.isArray(params.questions)
              ? params.questions.map((q: any) => q.question ?? q.header).filter(Boolean).join(" · ")
              : typeof params.reason === "string"
                ? params.reason
                : tool;
        const choices = isQuestion
          ? (params.questions?.[0]?.options ?? []).map((o: any) => o.label).slice(0, 5)
          : undefined;
        const finish = (behavior: "allow" | "deny" | "answer", message?: string, source: "user" | "timeout" | "system" = "user") => {
          if (!asks.delete(requestId)) return;
          clearTimeout(timer);
          if (isQuestion) {
            const answers: Record<string, { answers: string[] }> = {};
            for (const q of Array.isArray(params.questions) ? params.questions : []) {
              answers[q.id] = { answers: [message || QUESTION_TIMEOUT_NOTE] };
            }
            send({ jsonrpc: "2.0", id: msg.id, result: { answers } });
          } else {
            send({
              jsonrpc: "2.0",
              id: msg.id,
              result: isMcpElicitation
                ? behavior === "allow"
                  ? { action: "accept", content: {} }
                  : { action: "decline" }
                : { decision: behavior === "allow" ? (legacy ? "approved" : "accept") : legacy ? "denied" : "decline" },
            });
          }
          emit({ ...base(threadId, turnId), type: "request.resolved", requestId, behavior, source });
        };
        const timer = setTimeout(
          () => (isQuestion ? finish("answer", QUESTION_TIMEOUT_NOTE, "timeout") : finish("deny", DENY_TIMEOUT_NOTE, "timeout")),
          15 * 60_000,
        );
        timer.unref?.();
        asks.set(requestId, finish);
        // The step this ask is about (v2 `itemId`, legacy `callId`), the
        // same id its item.started carries, so the auto-review step watch
        // leaves it to the card.
        const askedItem = codexNonemptyString.safeParse(params.itemId ?? params.callId);
        emit({
          ...base(threadId, turnId),
          type: "request.opened",
          requestId,
          itemId: askedItem.success ? askedItem.data : undefined,
          requestType: isQuestion ? "question" : "permission",
          // One banner has one answer. A preset-only or secret question
          // stays in chat, as does a request that combines several questions.
          textReply: isQuestion && codexTextReplyQuestions.safeParse(params.questions).success ? true : undefined,
          tool,
          summary,
          choices,
          approvalScope,
        });
      };

      /** A tool step's title, or null for an item that is not a step. */
      const toolTitle = (item: any): string | null =>
        item.type === "commandExecution"
          ? String(item.command ?? "shell")
          : item.type === "fileChange"
            ? "edit"
            : item.type === "mcpToolCall"
              ? (item.tool ?? item.name ?? "mcp")
              : item.type === "webSearch"
                ? "web_search"
                : item.type === "collabAgentToolCall" && item.tool === "spawnAgent"
                  ? "spawn_agent"
                  : null;
      const emitToolStarted = (item: any, parentItemId?: string) => {
        const title = toolTitle(item);
        if (!title) return;
        // the app-server names the file it changed and the query it
        // searched; a row that says only "edit" makes the reader open
        // the diff to learn which file
        emit({
          ...base(threadId, turnId),
          type: "item.started",
          itemType: "tool",
          itemId: item.id,
          title,
          ...(parentItemId === undefined ? {} : { parentItemId, subagentId: parentItemId }),
          ...toolFields(title, item, { cwd: turn.cwd }),
          ...captureInput(codexItemInput(item)),
        });
      };
      const emitToolCompleted = (item: any) => {
        if (!toolTitle(item)) return;
        emit({
          ...base(threadId, turnId),
          type: "item.completed",
          itemType: "tool",
          itemId: item.id,
          ok: item.status !== "failed" && item.status !== "declined",
          detail: describeResult(item.aggregatedOutput ?? item.output ?? item.result ?? item.error),
          ...captureOutput(item.aggregatedOutput ?? item.output ?? item.result ?? item.error),
        });
      };
      /** The main thread's spawn_agent call: which helper thread it started,
       *  so that helper's steps nest under its row. */
      const noteHelperSpawn = (item: any) => {
        if (item?.type !== "collabAgentToolCall" || item.tool !== "spawnAgent" || !Array.isArray(item.receiverThreadIds)) return;
        for (const receiver of item.receiverThreadIds) {
          const helperThread = codexNonemptyString.safeParse(receiver);
          if (helperThread.success && typeof item.id === "string") state.helperParents.set(helperThread.data, item.id);
        }
      };

      const handleNotification = (msg: any) => {
        const p = msg.params ?? {};
        // Codex runs its helpers (multi_agent) as threads of their own on
        // this same app-server connection, and every v2 notification names
        // its thread (required by the 0.159 schema).  Only this turn's
        // thread may speak for it: a helper's text is not the bot's reply,
        // its usage is not the bot's context, and its turn/completed would
        // otherwise settle this turn the moment the helper finished.  A
        // notification with no threadId (an older app-server) predates
        // helpers and passes, as does anything before thread/start answers.
        const notifiedThread = codexNonemptyString.safeParse(p.threadId);
        if (notifiedThread.success && state.codexThreadId !== null && notifiedThread.data !== state.codexThreadId) {
          // A helper's own steps still reach the transcript: in a full-auto
          // bot its host commands are approved without a card, and a row is
          // the only record that they ran.  Each nests under the spawn_agent
          // row that started the helper (or, before that row names the
          // helper's thread, under the thread itself, which the chat marks
          // as a helper's step either way).
          const item = p.item ?? {};
          if ((msg.method === "item/started" || msg.method === "item/completed") && toolTitle(item)) {
            if (msg.method === "item/started") {
              emitToolStarted(item, state.helperParents.get(notifiedThread.data) ?? notifiedThread.data);
            } else {
              emitToolCompleted(item);
            }
            return;
          }
          state.foreignThreadNotifications++;
          return;
        }
        switch (msg.method) {
          // token-level chat text; the item/completed frame follows with the
          // whole message, so its delta is only a fallback when none streamed
          case "item/agentMessage/delta": {
            const delta = typeof p.delta === "string" ? p.delta : "";
            if (delta) {
              state.sawStreamDelta = true;
              emit({ ...base(threadId, turnId), type: "content.delta", streamKind: "assistant_text", delta });
            }
            break;
          }
          case "item/reasoning/textDelta":
          case "item/reasoning/summaryTextDelta": {
            const delta = typeof p.delta === "string" ? p.delta : "";
            if (delta) emit({ ...base(threadId, turnId), type: "content.delta", streamKind: "reasoning_text", delta });
            break;
          }
          case "item/started": {
            const item = p.item ?? {};
            noteHelperSpawn(item);
            emitToolStarted(item);
            break;
          }
          case "item/completed": {
            const item = p.item ?? {};
            if (item.type === "agentMessage") {
              if (item.text?.trim()) {
                state.lastText = item.text;
                if (!state.sawStreamDelta) {
                  emit({ ...base(threadId, turnId), type: "content.delta", streamKind: "assistant_text", delta: item.text });
                }
                state.sawStreamDelta = false;
                emit({ ...base(threadId, turnId), type: "item.completed", itemType: "assistant_text", text: item.text });
              }
            } else if (toolTitle(item)) {
              // a spawn_agent call names the helper's thread by the time it completes
              noteHelperSpawn(item);
              emitToolCompleted(item);
            } else if (item.type === "reasoning") {
              emit({ ...base(threadId, turnId), type: "item.updated", itemType: "reasoning", tokens: null });
            }
            break;
          }
          case "thread/tokenUsage/updated": {
            // `last` is the most recent turn when the server sends it;
            // `total` is the thread so far — a fresh app-server per turn
            // makes that this turn's figure too
            const turnUsage = p.tokenUsage?.last ?? p.tokenUsage?.total;
            // codex's inputTokens already includes cachedInputTokens; the
            // cached share is carried alongside so the UI can say how much
            // of a turn was context re-read rather than new text
            if (turnUsage) {
              state.usage = {
                input: turnUsage.inputTokens ?? 0,
                output: turnUsage.outputTokens ?? 0,
                ...(typeof turnUsage.cachedInputTokens === "number"
                  ? { cachedInput: turnUsage.cachedInputTokens }
                  : {}),
              };
            }
            const t = p.tokenUsage?.total;
            if (t) {
              emit({
                ...base(threadId, turnId),
                type: "thread.token-usage.updated",
                input: t.inputTokens ?? 0,
                output: t.outputTokens ?? 0,
                ...(typeof t.cachedInputTokens === "number"
                  ? { cachedInput: t.cachedInputTokens }
                  : {}),
              });
            }
            break;
          }
          case "turn/completed": {
            const t = p.turn ?? {};
            const reason = t.error?.message ?? t.status ?? "failed";
            const unavailable = classifyError({ text: String(reason) }).reason === "unknown_model";
            const failureMessage = unavailable ? unknownModelMessage(state.resumed) : reason;
            if (t.status !== "completed" && unavailable && state.codexThreadId) rejectThreadModel(state.codexThreadId);
            if (t.status !== "completed" && unavailable) {
              emit({ ...base(threadId, turnId), type: "runtime.error", message: failureMessage });
            }
            settle(t.status === "completed", t.status === "completed" ? null : failureMessage);
            break;
          }
          case "error":
            // shape drift: 0.144 sends {message}, 0.139 nests it under
            // {error:{message}} — surface either (agentcal armor)
            {
              const message = p.message ?? p.error?.message;
              if (message) emit({ ...base(threadId, turnId), type: "runtime.error", message: String(message).slice(0, 400) });
            }
            break;
        }
      };

      let buf = "";
      // decode as UTF-8 across chunk boundaries — a raw `buf += chunk` splits
      // multibyte characters that straddle two reads and corrupts the text
      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (chunk) => {
        buf += chunk;
        let nl;
        while ((nl = buf.indexOf("\n")) !== -1) {
          const line = buf.slice(0, nl);
          buf = buf.slice(nl + 1);
          if (!line.trim()) continue;
          let msg: any;
          try {
            msg = JSON.parse(line);
          } catch {
            continue;
          }
          appendNative(threadId, { dir: "in", source: "codex.app-server", msg });
          if (msg.id !== undefined && (msg.result !== undefined || msg.error !== undefined)) {
            const pend = rpcPending.get(msg.id);
            if (pend) {
              rpcPending.delete(msg.id);
              msg.error ? pend.reject(new CodexRpcError(msg.error)) : pend.resolve(msg.result);
            }
          } else if (msg.id !== undefined && msg.method) {
            handleServerRequest(msg);
          } else if (msg.method) {
            handleNotification(msg);
          }
        }
      });

      let stderr = "";
      child.stderr.on("data", (c) => {
        stderr += c;
        if (stderr.length > 8192) stderr = stderr.slice(-8192);
      });
      child.on("error", (e) => {
        if (abandoned) return;
        emit({
          ...base(threadId, turnId),
          type: "runtime.error",
          ...describeSpawnFailure(e, config.cli, turn.cwd ?? homedir())
        });
        settle(false, "spawn_error");
      });
      child.on("close", (code) => {
        if (abandoned) return;
        if (!state.settled) {
          emit({
            ...base(threadId, turnId),
            type: "runtime.error",
            message: `codex exited ${code} before turn/completed${stderr ? `: ${stderr.trim().slice(-300)}` : ""}`,
          });
          settle(false, "exit_before_result");
        }
      });

      active.set(threadId, { stop, turnId, asks });
      // Relaunching the app-server is still the same logical turn. Keep the
      // active process current on every attempt, but announce the turn once.
      if (attempt === 0) emit({ ...base(threadId, turnId), type: "turn.started" });

      let promptSubmitted = false;
      let promptAccepted = false;
      // handshake + kickoff; a transient failure (5xx/overloaded/reset) gets
      // one relaunch of the whole app-server after backoff — but only when
      // nothing streamed yet, and never for auth/shape errors or interrupts
      try {
        await request("initialize", { clientInfo: { name: "botfleet", version: "2" } });
        send({ jsonrpc: "2.0", method: "initialized", params: {} });
        const resumeCursor = typeof turn.resumeCursor === "string" ? turn.resumeCursor : null;
        // `thread/resume` keeps the sandbox and approval policy the thread was
        // STARTED with, so resuming a thread that was started full-auto would
        // quietly hand this host-control turn danger-full-access and
        // approvalPolicy "never" — no cards at all, the exact hole the
        // brokered path closes.  A brokered turn therefore resumes only a
        // thread this instance is known to have started brokered, and
        // otherwise starts a fresh one.  The cost is one lost codex-side
        // continuation per instance restart, for full-auto bots that also
        // hold this computer; the alternative is an unbrokered host turn.
        //
        // The same rule runs the other way for an UNATTENDED full-auto turn.
        // A thread started brokered (a host turn, or a turn held for
        // auto-review) keeps asking when resumed, and an unattended turn's
        // ask waits on a card nobody is there to answer.  Such a turn starts
        // fresh instead, so a webhook on a full-auto bot runs the way its
        // instance is configured.
        const unattendedFullAuto = turnFullAuto && turn.unattended === true;
        const cursor =
          (brokered && !(resumeCursor && brokeredThreads.has(resumeCursor))) ||
          (unattendedFullAuto && resumeCursor !== null && brokeredThreads.has(resumeCursor)) ||
          (resumeCursor !== null && modelRejectedThreads.has(resumeCursor))
            ? null
            : resumeCursor;
        let codexThreadId: string | null = null;
        let startedModel: string | null = null;
        if (cursor && !recoveredMissingSession) {
          try {
            const resumed = await request("thread/resume", { threadId: cursor });
            codexThreadId = resumed?.thread?.id ?? cursor;
            state.resumed = true;
          } catch (error) {
            const failure = classifyResumeFailure({
              attempted: true,
              rejected: error instanceof CodexRpcError,
              promptSubmitted,
              producedOutput: state.sawStreamDelta,
            });
            // Protocol-state gate (mayReplay) — never an error-text regex — decides
            // whether this turn may be sent again on a fresh native thread.
            if (
              recoveredMissingSession ||
              stopRequested ||
              state.settled ||
              !turn.recoveryText?.trim() ||
              !missingNativeCodexThread(error, cursor) ||
              !mayReplay(failure)
            ) {
              throw new CodexResumeError({ cause: error });
            }
            recoveredMissingSession = true;
            const rebuild = recoveryPromptFor({
              recoveryText: turn.recoveryText,
              currentText: turn.text,
              failure,
            });
            rebuiltFromReplay = rebuild.replayed;
            if (rebuild.replayed) {
              // the replay is in the prompt now; let the harness say so
              try {
                turn.onReplayRecovered?.();
              } catch (error) {
                console.error("codex: onReplayRecovered threw", error);
              }
            }
            promptText = turn.system ? `${turn.system}\n\n${rebuild.text}` : rebuild.text;
          }
        }
        if (!codexThreadId) {
          const selection = decodeCodexSelection(turn.model);
          const started = await request("thread/start", {
            cwd: turn.cwd ?? homedir(),
            model: selection.model,
            ...(selection.modelProvider ? { modelProvider: selection.modelProvider } : {}),
            sandbox: turnFullAuto ? "danger-full-access" : "workspace-write",
            approvalPolicy: turnFullAuto ? "never" : "on-request",
            ephemeral: false,
          });
          codexThreadId = started?.thread?.id ?? null;
          startedModel = started?.model ?? null;
          // Remember which threads are safe for a later brokered turn to
          // resume.  Only a brokered start is recorded, so an unknown cursor
          // (a restart, or a thread started before this fix) is treated as
          // full-auto and replaced rather than trusted.
          if (brokered && codexThreadId) brokeredThreads.add(codexThreadId);
        }
        state.codexThreadId = codexThreadId;
        emit({
          ...base(threadId, turnId),
          type: "session.started",
          sessionId: codexThreadId,
          model: startedModel ?? turn.model ?? null,
          ...(rebuiltFromReplay ? { rebuilt: true } : {}),
        });
        // BF-1411: a resumed thread already carries the system prompt from
        // its first turn, so re-inlining it every turn is pure token waste.
        // Plan the turn against the receipt this thread last carried: the
        // full prompt rides only until a receipt exists, and after that
        // only a changed volatile half rides, as a labelled note.  A fresh
        // thread keeps the full composition and records its receipt once
        // the turn is accepted, so its own resumes can plan against it.
        let promptPlan: SessionPromptPlan | null = null;
        if (state.resumed && codexThreadId) {
          promptPlan = planSessionPrompt("codex", codexThreadId, turn);
          if (promptPlan) promptText = promptPlan.text;
        }
        promptSubmitted = true;
        await request("turn/start", {
          threadId: codexThreadId,
          input: [{ type: "text", text: promptText }],
          // Spread, not `effort: turn.effort ?? null`. Probed against
          // codex-cli 0.146.0: null is indistinguishable from an absent key
          // — both leave the thread's current effort alone, emitting no
          // thread/settings/updated, and thread/resume reads the old value
          // back. The app-server offers no way to clear a level either:
          // "" is rejected outright and thread/start takes no effort at
          // all. So a thread keeps the last level it was sent until it is
          // sent another, and choosing Default lands on the bot's next new
          // thread rather than the current one.
          ...(turn.effort ? { effort: turn.effort } : {}),
        });
        promptAccepted = true;
        if (promptPlan) promptPlan.commit();
        else if (!state.resumed && codexThreadId) recordSessionPromptDelivered("codex", codexThreadId, turn);
      } catch (e) {
        const resumeFailure = e instanceof CodexResumeError;
        const failure = resumeFailure && e.cause !== undefined
          ? e.cause instanceof Error
            ? e.cause
            : { text: String(e.cause) }
          : e instanceof Error
            ? e
            : { text: String(e) };
        const failureMessage = failure instanceof Error
          ? failure.message
          : "text" in failure
            ? failure.text
            : String(failure);
        const needsAuth = /(?:\b401\b|unauthorized|missing bearer|authentication required)/i.test(failureMessage);
        const verdict = classifyError(failure);
        if (verdict.reason === "unknown_model" && !resumeFailure && state.codexThreadId) {
          rejectThreadModel(state.codexThreadId);
        }
        const message = resumeFailure
          ? failureMessage !== e.message ? `${e.message}  ${failureMessage}` : e.message
          : verdict.reason === "unknown_model"
            ? unknownModelMessage(state.resumed)
            : failureMessage;
        // A rejected RPC proves turn/start did not accept the prompt. A
        // timeout, connection loss or error after acceptance cannot prove
        // that; never replay a possibly acted-on turn in those cases.
        const safeToRelaunch = !promptAccepted && (!promptSubmitted || e instanceof CodexRpcError);
        if (!state.settled && !needsAuth && verdict.transient && safeToRelaunch && attempt < RETRY_MAX_ATTEMPTS - 1 && state.sawStreamDelta === false) {
          const delayMs = computeBackoff(attempt);
          attempt++;
          emit({
            ...base(threadId, turnId),
            type: "turn.retrying",
            attempt,
            delayMs,
            reason: verdict.reason,
          });
          // This app-server never exits by itself. Retire the failed attempt
          // and silence its late handlers before the replacement launches.
          abandoned = true;
          killCliTree(child);
          await new Promise<void>((resolve) => {
            const timer = setTimeout(resolve, Math.max(1, Math.round(delayMs * retryScale)));
            timer.unref?.();
          });
          if (!stopRequested) {
            void launchAttempt(attempt).catch(() => {});
          } else {
            settle(false, "interrupted");
          }
          return;
        }
        if (!state.settled) {
          emit({
            ...base(threadId, turnId),
            type: "runtime.error",
            message,
            ...(needsAuth ? { setup: true } : {}),
          });
          settle(false, needsAuth ? "auth_required" : resumeFailure ? "resume_failed" : "rpc_error");
        }
      }
    };

    void launchAttempt(0).catch(() => {});
    return { turnId };
  };

  // Last definitive answers: one probe that runs out of time on a busy Mac
  // must not flip a working, signed-in Codex to "not installed" or
  // "sign-in required".
  const lastKnownVersion = new LastKnownAnswer<string>();
  const lastKnownAuth = new LastKnownAnswer<boolean>();
  const engineLabel = input.displayName || "Codex";
  const snapshot = async (): Promise<ProviderSnapshot> => {
    const env = childEnv();
    // Its place among overlapping probes: taken before the process starts,
    // so a slow older probe cannot replace what a newer one remembered.
    const versionOrder = lastKnownVersion.begin();
    const startedAt = Date.now();
    const probed = await new Promise<{ version: string | null; error: Error | null }>((resolve) => {
      execCli(config.cli, ["--version"], { timeout: 20000, env }, (err, stdout) => {
        resolve({ version: err ? null : stdout.trim() || null, error: err });
      });
    });
    let version = probed.version;
    if (version) {
      lastKnownVersion.record(version, versionOrder);
    } else {
      const elapsed = Date.now() - startedAt;
      logProbeFailure(instanceId, `${config.cli} --version`, probed.error, elapsed);
      const failure = classifyVersionProbeFailure(probed.error, config.cli, engineLabel, elapsed, 20000);
      const remembered = failure.kind === "transient" ? lastKnownVersion.get() : null;
      if (remembered) {
        // Only a probe that gave no answer may stand on the last good
        // version.  A missing or crashing binary is a verdict.
        version = remembered;
      } else {
        if (failure.kind !== "transient") lastKnownVersion.forget(versionOrder);
        return failure.kind === "transient"
          ? { state: "unavailable", transient: true, reason: failure.reason }
          : { state: "unavailable", reason: failure.reason };
      }
    }
    const match = version.match(/(\d+)\.(\d+)\.(\d+)/);
    if (match && (parseInt(match[1]) === 0 && parseInt(match[2]) < 151)) {
      return { state: "unavailable", reason: `Codex CLI is out of date (needs 0.151.0+). Run \`npm install -g @openai/codex\`` };
    }
    const authOrder = lastKnownAuth.begin();
    const authStartedAt = Date.now();
    const probedAuth = await new Promise<boolean | undefined>((resolve) => {
      execCli(config.cli, ["login", "status"], { timeout: 20000, env }, (err, stdout, stderr) => {
        const answer = codexLoginAnswer(`${stdout ?? ""}\n${stderr ?? ""}`);
        if (answer === undefined) logProbeFailure(instanceId, `${config.cli} login status`, err, Date.now() - authStartedAt);
        resolve(answer);
      });
    });
    if (probedAuth !== undefined) lastKnownAuth.record(probedAuth, authOrder);
    // childEnv drops OPENAI_API_KEY on purpose — turns run on the ChatGPT login
    return { state: "available", version, authenticated: probedAuth ?? lastKnownAuth.get() ?? undefined, billing: "subscription" };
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
        sessionModelSwitch: "unsupported",
        computerMcp: true,
        localComputerMcp: true,
        composioMcp: true,
        agentsMcp: true,
        phoneMcp: true,
        qdrantMcp: true,
        customMcp: true,
        images: true,
        effortLevels: ["low", "medium", "high", "xhigh", "max"],
        // Jobs matrix (docs/plans/2026-10-01-background-jobs-and-subagents-decision.md):
        // BotFleet's own job tools reach Codex over the MCP
        // server it already mounts.  Truthful about containment: the job
        // process is spawned by the HARNESS, not by Codex, so it is not
        // inside the codex sandbox.  The approval card is what stands between
        // a Codex bot and a job, and a full-auto Codex bot is under the
        // owner's full-auto ruling (b) instead — which is exactly the trade
        // the decision doc records for Codex.
        backgroundJobs: "emulated",
        // Typed: a helper's steps name the spawn_agent call that started
        // them, and the chat draws that call as a helper card (jobs P3).
        helpers: "typed",
        // on-request approvals arrive as request.opened; a full-auto
        // instance (approvalPolicy "never") asks nothing unless held
        reviewHook: config.fullAuto ? "after" : "before",
        asksWhenHeld: true,
      },
      sendTurn,
      interruptTurn: async (threadId) => active.get(threadId)?.stop(),
      respondToRequest: async (threadId, requestId, decision) => {
        const turn = active.get(threadId);
        const finish = turn?.asks.get(requestId);
        if (!finish) return "unavailable"; // settled, timed out, or turn gone
        finish(decision.behavior, decision.message, "user");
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
