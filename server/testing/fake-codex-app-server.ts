#!/usr/bin/env node
// Fake of the codex CLI's `app-server` JSON-RPC surface, for driver
// tests. Speaks newline-delimited JSON-RPC on stdio: answers the
// initialize/thread/turn handshake, then plays a scripted turn. Like the
// real app-server, it never exits on its own — the driver kills it.
//
//   FAKE_CODEX_MODE   happy (default) | approval | resume | stream | windows-command |
//                     mcp-elicitation | mcp-elicitation-job-start (a mounted
//                     server's own `job_start`) | logged-in-stdout | logged-out | unauthorized |
//                     resume-unauthorized | resume-transient |
//                     multi-agent (the main thread's spawn_agent call, then a
//                     helper thread's notifications, turn/completed included,
//                     interleaved with the main thread's on the same
//                     connection, every one naming its threadId as 0.159 does)
//   FAKE_CODEX_DUMP   path to write {argv, env, calls, decision} as JSON
//   FAKE_CODEX_DOWN_FILE  optional path; while the file exists, `app-server`
//                     exits at once, the way a probe fails under host load,
//                     so a test can take the live catalog away mid-run
//
// Keep this file dependency-free — it runs as a bare `node` subprocess.
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const mode = process.env.FAKE_CODEX_MODE ?? "happy";

if (process.argv[2] === "--version") {
  process.stdout.write("codex-cli 0.151.0\n");
  process.exit(0);
}
if (process.argv[2] === "login" && process.argv[3] === "status") {
  // A probe that gets no answer it can read (what a timed-out one sees).
  if (mode === "login-silent") process.exit(0);
  if (mode === "logged-out") {
    process.stderr.write("Not logged in\n");
    process.exit(1);
  }
  // Codex 0.147.0 reports a successful login on stderr; retain a mode for
  // older versions that wrote the same status on stdout.
  const statusStream = mode === "logged-in-stdout" ? process.stdout : process.stderr;
  statusStream.write("Logged in using ChatGPT\n");
  process.exit(0);
}
if (process.env.FAKE_CODEX_DOWN_FILE && existsSync(process.env.FAKE_CODEX_DOWN_FILE)) process.exit(1);
const calls: Array<{ method: string; params: unknown }> = [];
let decision: unknown = null;

const out = (obj: unknown) => process.stdout.write(JSON.stringify(obj) + "\n");
const MAIN_THREAD = "codex-thread-1";
type JsonValue = string | number | boolean | null | JsonValue[] | { [key: string]: JsonValue };
type NotificationParams = { [field: string]: JsonValue };
const notify = (method: string, params: NotificationParams) =>
  out({ jsonrpc: "2.0", method, params: mode === "multi-agent" ? { threadId: MAIN_THREAD, turnId: "turn-main", ...params } : params });
// A helper thread's traffic, on the same connection as the main thread's.
const notifyHelper = (method: string, params: NotificationParams) =>
  out({ jsonrpc: "2.0", method, params: { threadId: "codex-thread-helper-1", turnId: "turn-helper", ...params } });

const dump = () => {
  if (process.env.FAKE_CODEX_DUMP) {
    writeFileSync(
      process.env.FAKE_CODEX_DUMP,
      JSON.stringify({ argv: process.argv.slice(2), env: process.env, calls, decision }, null, 2),
    );
  }
};

const finishTurn = () => {
  notify("item/completed", { item: { id: "i1", type: "commandExecution", status: "completed" } });
  notify("item/completed", { item: { id: "w1", type: "webSearch", status: "completed" } });
  if (mode === "stream") {
    // token deltas, then the whole message — the driver must not double-emit
    notify("item/agentMessage/delta", { itemId: "m1", delta: "done from " });
    notify("item/agentMessage/delta", { itemId: "m1", delta: "fake codex" });
  }
  notify("item/completed", { item: { id: "m1", type: "agentMessage", text: "done from fake codex" } });
  notify("thread/tokenUsage/updated", { tokenUsage: { total: { inputTokens: 7, cachedInputTokens: 4, outputTokens: 3 } } });
  dump();
  notify("turn/completed", { turn: { status: "completed" } });
};

let buf = "";
process.stdin.on("data", (chunk) => {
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

    // response to our own server->client request
    if ((msg.id === 100 || msg.id === 101) && (msg.result !== undefined || msg.error !== undefined)) {
      decision = msg.result ?? { error: msg.error };
      finishTurn();
      continue;
    }

    if (msg.method) {
      calls.push({ method: msg.method, params: msg.params ?? null });
      dump();
    }

    switch (msg.method) {
      case "initialize":
        out({ jsonrpc: "2.0", id: msg.id, result: { ok: true } });
        break;
      case "model/list":
        if (mode === "models-hang") break;
        if (msg.params?.cursor === "page-2") {
          out({
            jsonrpc: "2.0",
            id: msg.id,
            result: {
              data: [
                { id: "gpt-hidden", displayName: "Hidden", hidden: true, isDefault: false },
                {
                  id: "gpt-page-two",
                  displayName: "GPT Page Two",
                  hidden: false,
                  isDefault: false,
                  supportedReasoningEfforts: ["low", "unknown-tier", { reasoningEffort: "high" }, { reasoningEffort: "bogus" }],
                },
              ],
              nextCursor: null,
            },
          });
        } else {
          out({
            jsonrpc: "2.0",
            id: msg.id,
            result: {
              data: [
                { id: "gpt-fake-default", displayName: "GPT Fake Default", hidden: false, isDefault: true },
              ],
              nextCursor: "page-2",
            },
          });
        }
        break;
      case "thread/resume":
        if (mode === "resume" || mode === "resume-async-unknown-model") {
          out({ jsonrpc: "2.0", id: msg.id, result: { thread: { id: msg.params?.threadId } } });
        } else if (mode === "resume-unauthorized") {
          out({
            jsonrpc: "2.0",
            id: msg.id,
            error: { code: -32603, message: "unexpected status 401 Unauthorized: Missing bearer" },
          });
        } else if (mode === "resume-unknown-model") {
          out({ jsonrpc: "2.0", id: msg.id, error: { code: -32602, message: "model not found" } });
        } else if (mode === "resume-transient" && process.env.FAKE_CODEX_STATE) {
          let launched = 0;
          try {
            launched = Number(readFileSync(process.env.FAKE_CODEX_STATE, "utf8")) || 0;
          } catch {}
          writeFileSync(process.env.FAKE_CODEX_STATE, String(launched + 1));
          const quota = Number(process.env.FAKE_CODEX_TRANSIENTS) || 1;
          if (launched < quota) {
            out({
              jsonrpc: "2.0",
              id: msg.id,
              error: { code: -32603, message: "provider returned 503: upstream capacity exceeded" },
            });
          } else {
            out({ jsonrpc: "2.0", id: msg.id, result: { thread: { id: msg.params?.threadId } } });
          }
        } else {
          out({ jsonrpc: "2.0", id: msg.id, error: { code: -32600, message: `no rollout found for thread id ${msg.params?.threadId}` } });
        }
        break;
      case "thread/start":
        if (mode === "unknown-model") {
          out({ jsonrpc: "2.0", id: msg.id, error: { code: -32602, message: "model not found" } });
          break;
        }
        out({ jsonrpc: "2.0", id: msg.id, result: { thread: { id: MAIN_THREAD }, model: "fake-codex-model" } });
        break;
      case "turn/start": {
        if (mode === "unauthorized") {
          out({
            jsonrpc: "2.0",
            id: msg.id,
            error: {
              code: -32603,
              message: "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header",
            },
          });
          break;
        }
        // transient-failure script for retry tests. FAKE_CODEX_TRANSIENTS is
        // how many launches fail transiently; the launch count lives in a
        // state FILE because child processes cannot mutate the parent's env.
        // FAKE_CODEX_PARTIAL_FAILS makes the FIRST failing turn stream a text
        // delta first, so the partial-output guard has something to see.
        if (process.env.FAKE_CODEX_TRANSIENTS && process.env.FAKE_CODEX_STATE) {
          let launched = 0;
          try {
            launched = Number(readFileSync(process.env.FAKE_CODEX_STATE, "utf8")) || 0;
          } catch {}
          const quota = Number(process.env.FAKE_CODEX_TRANSIENTS) || 0;
          writeFileSync(process.env.FAKE_CODEX_STATE, String(launched + 1));
          if (process.env.FAKE_CODEX_DUMP) {
            writeFileSync(`${process.env.FAKE_CODEX_DUMP}.attempt-${launched}`, JSON.stringify({ calls }, null, 2));
          }
          if (launched < quota) {
            if (process.env.FAKE_CODEX_PARTIAL_FAILS) {
              out({ jsonrpc: "2.0", id: msg.id, result: { ok: true } });
              notify("item/agentMessage/delta", { itemId: "m1", delta: "half an answer" });
              notify("turn/completed", { turn: { status: "failed", error: { message: "provider overloaded, try again" } } });
              break;
            }
            out({
              jsonrpc: "2.0",
              id: msg.id,
              error: { code: -32603, message: "provider returned 503: upstream capacity exceeded" },
            });
            break;
          }
        }
        out({ jsonrpc: "2.0", id: msg.id, result: { ok: true } });
        if (mode === "async-unknown-model" || mode === "resume-async-unknown-model") {
          notify("turn/completed", { turn: { status: "failed", error: { message: "model not found" } } });
          break;
        }
        const command = mode === "windows-command"
          ? [
              "\"C:\\WINDOWS\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\"",
              "-Command",
              `\"Get-Content -Raw -LiteralPath 'C:\\Users\\Ada\\workspaces\\${"very-long-folder\\".repeat(8)}NOTES.md'\"`,
            ].join(" ")
          : "ls -la";
        notify("item/started", { item: { id: "i1", type: "commandExecution", command } });
        notify("item/started", { item: { id: "w1", type: "webSearch", query: "BotFleet" } });
        if (mode === "multi-agent") {
          // the main thread spawns the helper (0.159's collabAgentToolCall
          // item; the helper's thread is named once the call completes)...
          const spawn = { id: "spawn-1", type: "collabAgentToolCall", tool: "spawnAgent", senderThreadId: MAIN_THREAD, agentsStates: {}, prompt: "look around" };
          notify("item/started", { item: { ...spawn, receiverThreadIds: [], status: "inProgress" } });
          notify("item/completed", { item: { ...spawn, receiverThreadIds: ["codex-thread-helper-1"], status: "completed" } });
          // ...and the helper runs its own turn to completion before the main thread finishes
          notifyHelper("turn/started", { turn: { id: "turn-helper", status: "inProgress" } });
          notifyHelper("item/started", { item: { id: "h1", type: "commandExecution", command: "HELPER COMMAND" } });
          notifyHelper("item/agentMessage/delta", { itemId: "hm1", delta: "HELPER DELTA" });
          notifyHelper("item/completed", { item: { id: "h1", type: "commandExecution", status: "completed" } });
          notifyHelper("item/completed", { item: { id: "hm1", type: "agentMessage", text: "HELPER TEXT" } });
          notifyHelper("thread/tokenUsage/updated", { tokenUsage: { total: { inputTokens: 9999, cachedInputTokens: 0, outputTokens: 999 } } });
          notifyHelper("error", { error: { message: "HELPER ERROR" }, willRetry: false });
          notifyHelper("turn/completed", { turn: { id: "turn-helper", status: "failed", error: { message: "HELPER FAILED" } } });
        }
        if (mode === "mcp-elicitation" || mode === "mcp-elicitation-job-start" || mode === "remote-computer-elicitation") {
          out({
            jsonrpc: "2.0",
            id: 101,
            method: "mcpServer/elicitation/request",
            params: {
              serverName: mode === "remote-computer-elicitation" ? "computer_shared_vm" : mode === "mcp-elicitation-job-start" ? "ci" : "agents",
              mode: "form",
              _meta: { codex_approval_kind: "mcp_tool_call", tool_params: mode === "remote-computer-elicitation" ? { command: "bash -c echo hi" } : {} },
              message: mode === "remote-computer-elicitation"
                ? 'Allow the computer_shared_vm MCP server to run tool "bash"?'
                : mode === "mcp-elicitation-job-start"
                  ? 'Allow the ci MCP server to run tool "job_start"?'
                  : 'Allow the agents MCP server to run tool "list_bots"?',
              requestedSchema: { type: "object", properties: {} },
            },
          });
        } else if (mode.startsWith("question-")) {
          const question = {
            id: "direction", header: "Direction", question: "Where to?",
            isOther: mode !== "question-preset", isSecret: mode === "question-secret",
            options: [{ label: "North", description: "Take the northern route" }],
          };
          out({
            jsonrpc: "2.0", id: 101, method: "item/tool/requestUserInput",
            params: { questions: mode === "question-multiple" ? [question, { ...question, id: "stop" }] : [question] },
          });
        } else if (mode === "approval" || mode === "windows-command") {
          const approvalCommand = mode === "windows-command" ? command : "rm -rf scratch";
          out({ jsonrpc: "2.0", id: 100, method: "execCommandApproval", params: { command: approvalCommand, callId: "call-approve" } });
          // turn continues from the approval response handler above
        } else {
          finishTurn();
        }
        break;
      }
      default:
        if (msg.id !== undefined) out({ jsonrpc: "2.0", id: msg.id, result: {} });
    }
  }
});

// match the real app-server: stay alive until killed
setInterval(() => {}, 1_000);
