import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { format } from "node:util";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type { ProviderInstance } from "../../contracts.ts";
import * as processes from "../../procs.ts";
import { removeTempDir, waitForExit } from "../../testing/cleanup.ts";
import { recordEvents } from "../../testing/events.ts";
import { createAcpDriver } from "./core.ts";

const FakeDriver = createAcpDriver({
  driverKind: "promptDeliveryTest",
  displayName: "ACP Prompt Delivery Test",
  models: { default: "test-model", options: [{ id: "test-model", label: "Test Model" }] },
  defaultCli: fileURLToPath(new URL("../../testing/fake-acp-cli.ts", import.meta.url)),
  nativeSource: "test.acp",
  loginNote: "Test authentication is disabled",
  spawnArgs: () => [],
  pickAuthMethod: () => null,
  authFailure: "continue",
  isAuthenticated: () => true,
});

const THREAD_ID = "acp-prompt-delivery";
const PROMPT_IDLE_MS = 10_000;
const COMPLETION_TIMEOUT_MS = 2_000;
const RAW_ERROR = "write EPIPE: private fixture transport detail";
type WriteCallback = (error?: Error | null) => void;

function writeFailure(): Error {
  return Object.assign(new Error(RAW_ERROR), { code: "EPIPE" });
}

describe("ACP prompt transport failures", () => {
  let scratch: string;
  let rpcLog: string;
  let instance: ProviderInstance | undefined;
  let recorder: ReturnType<typeof recordEvents> | undefined;
  let children: Array<ReturnType<typeof processes.spawnCli>>;
  let closedChildren: number;
  let promptWrites: number;

  beforeEach(() => {
    vi.stubEnv("FAKE_ACP_RETRY_SCALE", "0.001");
    scratch = mkdtempSync(join(tmpdir(), "omb-acp-prompt-delivery-"));
    rpcLog = join(scratch, "rpc.jsonl");
    writeFileSync(rpcLog, "");
    children = [];
    closedChildren = 0;
    promptWrites = 0;
  });

  afterEach(async () => {
    try {
      recorder?.stop();
      await instance?.dispose();
      await Promise.all(children.map((child) => waitForExit(child, { signal: "SIGTERM", graceMs: 500 })));
    } finally {
      vi.restoreAllMocks();
      vi.unstubAllEnvs();
      instance = undefined;
      recorder = undefined;
      await removeTempDir(scratch);
    }
  });

  function rpcMethods(): string[] {
    return readFileSync(rpcLog, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((line) => (JSON.parse(line) as { method: string }).method);
  }

  async function startTurn(mode: "hang" | "happy", onPromptWrite: (callback?: WriteCallback) => void, idleMs = PROMPT_IDLE_MS) {
    const spawn = processes.spawnCli;
    const spawnSpy = vi.spyOn(processes, "spawnCli").mockImplementation((...args) => {
      const child = spawn(...args);
      children.push(child);
      child.once("close", () => { closedChildren += 1; });

      const write = child.stdin.write.bind(child.stdin);
      vi.spyOn(child.stdin, "write").mockImplementation((
        chunk: unknown, encoding?: BufferEncoding | WriteCallback, callback?: WriteCallback,
      ) => {
        if (typeof chunk === "string" && JSON.parse(chunk).method === "session/prompt") {
          promptWrites += 1;
          onPromptWrite(typeof encoding === "function" ? encoding : callback);
          // Keep the real pipe open and forward the full prompt while the test
          // delivers the write callback independently of the OS callback.
          return write(chunk);
        }
        return typeof encoding === "string" ? write(chunk, encoding, callback) : write(chunk, encoding);
      });
      return child;
    });
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const error = vi.spyOn(console, "error").mockImplementation(() => {});
    instance = await FakeDriver.create({
      instanceId: THREAD_ID,
      displayName: "ACP Prompt Delivery Test",
      environment: {
        HOME: scratch,
        FAKE_ACP_MODE: mode,
        FAKE_ACP_RPC_APPEND_FILE: rpcLog,
      },
      enabled: true,
      config: { ...FakeDriver.defaultConfig(), promptIdleMs: idleMs },
    });
    const adapter = instance.adapter;
    const events = recordEvents(adapter);
    recorder = events;
    await adapter.sendTurn({ threadId: THREAD_ID, text: "fixture prompt", cwd: scratch });

    return {
      async expectCompletion(ok: boolean, stopReason: string | null, promptsReceived: number) {
        const done = await events.until((event) => event.type === "turn.completed", COMPLETION_TIMEOUT_MS);
        expect(done).toMatchObject({ ok, stopReason });
        await vi.waitFor(() => expect(closedChildren).toBe(1));

        expect(adapter.hasSession(THREAD_ID)).toBe(false);
        expect(spawnSpy).toHaveBeenCalledTimes(1);
        expect(promptWrites).toBe(1);
        expect(rpcMethods().filter((method) => method === "session/prompt")).toHaveLength(promptsReceived);
        expect(events.events.filter((event) => event.type === "turn.completed")).toHaveLength(1);
        expect(events.events.some((event) => event.type === "turn.retrying")).toBe(false);
        expect(JSON.stringify(events.events)).not.toContain(RAW_ERROR);
        expect([...warn.mock.calls, ...error.mock.calls].map((args) => format(...args)).join("\n")).not.toContain(RAW_ERROR);
      },
      events,
    };
  }

  it("settles once when writing the prompt throws synchronously", async () => {
    const turn = await startTurn("hang", () => { throw writeFailure(); });
    await turn.expectCompletion(false, "acp_prompt_delivery_unknown", 0);
  });

  it("settles without replay when an async EPIPE follows delivery of the prompt", async () => {
    let reportFailure: WriteCallback | undefined;
    const turn = await startTurn("hang", (callback) => { reportFailure = callback; });
    await vi.waitFor(() => expect(rpcMethods()).toContain("session/prompt"));
    expect(reportFailure).toBeTypeOf("function");
    reportFailure?.(writeFailure());
    await turn.expectCompletion(false, "acp_prompt_delivery_unknown", 1);
  });

  it("preserves a user stop that precedes a failed write callback", async () => {
    let reportFailure: WriteCallback | undefined;
    const turn = await startTurn("hang", (callback) => { reportFailure = callback; });
    await vi.waitFor(() => expect(rpcMethods()).toContain("session/prompt"));
    await instance!.adapter.interruptTurn(THREAD_ID);
    reportFailure?.(writeFailure());
    await turn.expectCompletion(false, "interrupted", 1);
    expect(turn.events.events.some((event) => event.type === "runtime.error")).toBe(false);
  });

  it("ignores buffered permission requests after an unconfirmed write", async () => {
    let reportFailure: WriteCallback | undefined;
    const turn = await startTurn("hang", (callback) => { reportFailure = callback; });
    await vi.waitFor(() => expect(rpcMethods()).toContain("session/prompt"));
    reportFailure?.(writeFailure());
    const before = turn.events.events.length;
    expect(turn.events.events.at(-1)?.type).toBe("turn.completed");
    const request = {
      jsonrpc: "2.0", method: "session/request_permission", id: 501,
      params: {
        toolCall: { toolCallId: "late", kind: "execute", title: "fixture" },
        options: [{ kind: "allow_once", optionId: "yes" }, { kind: "reject_once", optionId: "no" }],
      },
    };
    children[0]!.stdout.emit("data", JSON.stringify(request) + "\n");
    expect(turn.events.events).toHaveLength(before);
    await turn.expectCompletion(false, "acp_prompt_delivery_unknown", 1);
  });

  it("does not replay after the child exits before the write callback", async () => {
    let reportFailure: WriteCallback | undefined;
    const turn = await startTurn("hang", (callback) => { reportFailure = callback; });
    await vi.waitFor(() => expect(rpcMethods()).toContain("session/prompt"));
    children[0]!.kill("SIGTERM");
    await turn.expectCompletion(false, "acp_prompt_delivery_unknown", 1);
    reportFailure?.(writeFailure());
    expect(turn.events.events.filter((event) => event.type === "runtime.error")).toHaveLength(1);
  });

  it("fails closed at the idle deadline if the pipe never reports a result", async () => {
    const turn = await startTurn("hang", () => {}, 400);
    await turn.expectCompletion(false, "acp_prompt_delivery_unknown", 1);
  });

  it("preserves a successful result when the write callback reports a late failure", async () => {
    let reportFailure: WriteCallback | undefined;
    const turn = await startTurn("happy", (callback) => { reportFailure = callback; });
    await turn.events.until((event) => event.type === "turn.completed", COMPLETION_TIMEOUT_MS);
    expect(reportFailure).toBeTypeOf("function");
    reportFailure?.(writeFailure());
    await turn.expectCompletion(true, null, 1);
    expect(turn.events.events.some((event) => event.type === "runtime.error")).toBe(false);
  });
});
