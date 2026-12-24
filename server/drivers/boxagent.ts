// Box agent driver — the purest form of the idea: the turn runs ON the
// bot's own cloud computer (box.ascii.dev), not on this machine. Uses the
// Box substrate's native agent facility:
//   POST /boxes/{id}/prompt   {provider: codex|claude-code, model, prompt}
//   GET  /boxes/{id}/prompts/{promptId}    run status
//   GET  /boxes/{id}/events                work events (polled)
//   POST /boxes/{id}/interrupt             stop running work
// The agent has the box's full desktop (Chrome, shell, disk) — the server
// separately polls screenshots so the chat shows the bot's screen live.
//
// The event payload shapes are tolerated liberally and teed verbatim to
// the native log — the same protocol-drift armor as every other driver.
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
import { appendNative } from "./native.ts";
import { toolFields } from "../tool-fields.ts";
import { captureInput } from "../../shared/item-io.ts";
import { isFiniteJsonNumber, isJsonObject, type JsonObject, type JsonValue } from "../schema.ts";
import { fetchProvider, PROVIDER_COMPLETION_MAX_BYTES, PROVIDER_ERROR_MAX_BYTES, readProviderJson } from "./provider-http.ts";

const DRIVER_KIND = "boxAgent";
const BOX_API = "https://ascii.dev/api/box/v1";

const MODELS = {
  default: "claude-opus-5-6",
  options: [
    { id: "claude-fable-5-2", label: "Claude Fable 5.2 · on the box" },
    { id: "claude-opus-5-6", label: "Claude Opus 5.6 · on the box" },
    { id: "claude-sonnet-5-6", label: "Claude Sonnet 5.6 · on the box" },
    { id: "gpt-6.2-sol", label: "GPT-6.2 Sol (Codex) · on the box" },
  ],
};

const providerFor = (model: string) => (model.startsWith("gpt") ? "codex" : "claude-code");

export interface BoxAgentConfig {
  pollMs: number;
}

function decodeConfig(raw: unknown): BoxAgentConfig {
  const parsed = raw as JsonValue;
  const o: JsonObject = isJsonObject(parsed) ? parsed : {};
  return { pollMs: isFiniteJsonNumber(o.pollMs) ? o.pollMs : 2500 };
}

export const BoxAgentDriver: ProviderDriver<BoxAgentConfig> = {
  driverKind: DRIVER_KIND,
  metadata: {
    displayName: "ASCII.dev Box",
    supportsMultipleInstances: false,
    // The instance's `capabilities` block declares no MCP channel and no image
    // input at all — it is a remote sandbox reached over its own API, not a
    // CLI BotFleet can hand channels to.  Mirrored here so the capability
    // matrix can say so with a citation instead of a shrug.
    channelWiring: { agentsMcp: false, computerMcp: false, composioMcp: false, localComputerMcp: false, images: false },
  },
  models: MODELS,
  decodeConfig,
  defaultConfig: () => decodeConfig({}),

  async create(input: DriverCreateInput<BoxAgentConfig>): Promise<ProviderInstance> {
    const { instanceId, config } = input;
    const token = input.environment.BOX_TOKEN ?? process.env.BOX_TOKEN ?? "";
    const listeners = new Set<RuntimeEventListener>();
    const active = new Map<string, { cancel: () => void; turnId: string; boxId: string }>();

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

    const api = async (path: string, opts: RequestInit = {}) => {
      const signal = opts.signal ?? AbortSignal.timeout(30_000);
      const res = await fetchProvider(`${BOX_API}${path}`, {
        ...opts,
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json", ...opts.headers },
        signal,
      });
      const body: any = await readProviderJson(res, res.ok ? PROVIDER_COMPLETION_MAX_BYTES : PROVIDER_ERROR_MAX_BYTES).catch((error) => {
        signal.throwIfAborted();
        if (error instanceof SyntaxError || !res.ok) return null;
        throw error;
      });
      if (!res.ok || body?.ok === false) {
        throw new Error(body?.code ?? body?.error ?? `box HTTP ${res.status}`);
      }
      return body;
    };

    const sendTurn = async (turn: SendTurnInput) => {
      const { threadId } = turn;
      const computer = turn.integrations?.computer;
      const boxId = computer && (!computer.kind || computer.kind === "box") ? computer.boxId : undefined;
      if (!token) throw new Error('box not configured — add {"box":{"token":"…"}} to ~/.botfleet/config.json');
      if (!boxId) {
        throw new Error("this bot has no computer yet — open the Computer panel and provision one");
      }
      if (active.has(threadId)) throw new Error("a turn is already running on this thread");
      const turnId = newId();
      const model = turn.model || MODELS.default;

      const prompt = [
        turn.system,
        "You are working on your own cloud computer — its desktop, Chrome, and shell are yours.",
        "",
        turn.text,
      ]
        .filter((s) => s !== undefined)
        .join("\n");

      const started: any = await api(`/boxes/${boxId}/prompt`, {
        method: "POST",
        body: JSON.stringify({ provider: providerFor(model), model, prompt }),
      });
      appendNative(threadId, { dir: "out", source: "box.prompt", msg: { model, prompt, response: started } });
      // real shape (2026-08): {type:"prompt.queued", promptId, promptRun:{id,…},
      // id:<box id>} — never fall back to the bare id, it's the box's
      const promptId = started?.promptRun?.id ?? started?.prompt?.id ?? started?.promptId ?? null;

      let cancelled = false;
      active.set(threadId, {
        turnId,
        boxId,
        cancel: () => {
          cancelled = true;
          void api(`/boxes/${boxId}/interrupt`, { method: "POST" }).catch(() => {});
        },
      });
      emit({ ...base(threadId, turnId), type: "turn.started" });
      emit({ ...base(threadId, turnId), type: "session.started", sessionId: promptId, model });

      // poll events + run status until the prompt settles
      (async () => {
        const seen = new Set<string>();
        const startedAt = Date.now();
        let lastText = "";
        let pendingText = "";
        /** Emit unflushed deltas as assistant_text and reset pendingText. */
        const flushAssistantText = () => {
          const text = pendingText;
          pendingText = "";
          if (!text.trim()) return;
          emit({ ...base(threadId, turnId), type: "item.completed", itemType: "assistant_text", text });
        };
        /** Stream a full-text snapshot as a delta and accumulate it for flush. */
        const ingest = (text: string) => {
          const delta = text.startsWith(lastText) ? text.slice(lastText.length) : text;
          lastText = text;
          if (!delta) return;
          pendingText += delta;
          emit({ ...base(threadId, turnId), type: "content.delta", streamKind: "assistant_text", delta });
        };
        /** Box tool steps that have opened but not settled.  Box announces a
         * step and usually never a matching result, so a step settles when the
         * next one opens or when the turn ends.  Without this every Box tool
         * row — and every Sentry execute_tool span — stretched to the end of
         * the turn no matter how briefly the tool actually ran. */
        const openTools = new Set<string>();
        /** One bounded line of what went wrong.  Never the payload. */
        const failureDetail = (ev: any): string | undefined => {
          const raw = ev?.error?.message ?? ev?.error ?? ev?.data?.error;
          const text = raw === undefined || raw === null ? "" : String(raw).trim();
          // A payload object stringifies to nothing a reader can use.
          return text && text !== "[object Object]" ? text.slice(0, 200) : undefined;
        };
        const settleOpenTools = (ok: boolean, detail?: string) => {
          for (const toolId of openTools) {
            openTools.delete(toolId);
            emit({
              ...base(threadId, turnId),
              type: "item.completed",
              itemType: "tool",
              itemId: toolId,
              ok,
              detail,
            });
          }
        };
        try {
          for (;;) {
            if (cancelled) break;
            await new Promise((r) => setTimeout(r, config.pollMs));
            const events: any = await api(`/boxes/${boxId}/events`).catch(() => null);
            const list: any[] = events?.events ?? events?.items ?? [];
            for (const ev of list) {
              const id = String(ev.id ?? ev.eventId ?? JSON.stringify(ev).slice(0, 120));
              if (seen.has(id)) continue;
              seen.add(id);
              appendNative(threadId, { dir: "in", source: "box.events", msg: ev });
              const kind = String(ev.type ?? ev.kind ?? "");
              // "response" events carry the agent's text at data.content —
              // the FULL text so far, not a chunk. Clients accumulate
              // deltas, so forward only the growth; a drifted (non-prefix)
              // event re-sends whole and the settled message replaces the
              // stream anyway.
              const text = ev.text ?? ev.message ?? ev.data?.text ?? ev.data?.content ?? null;
              if (/assistant|message|output|response/i.test(kind) && typeof text === "string" && text.trim()) {
                ingest(text);
              } else if (/tool|command|exec|browse/i.test(kind)) {
                flushAssistantText();
                const toolFailed = /fail|error/i.test(kind) || Boolean(ev.error ?? ev.data?.error);
                if (/result|output|complete|finish|done|fail|error/i.test(kind) && openTools.size > 0) {
                  // This event IS the result of the step already open, so it
                  // settles that row rather than opening a second one for the
                  // same tool call.
                  settleOpenTools(!toolFailed, toolFailed ? failureDetail(ev) : undefined);
                } else {
                  settleOpenTools(true);
                  openTools.add(id);
                  emit({
                    ...base(threadId, turnId),
                    type: "item.started",
                    itemType: "tool",
                    itemId: id,
                    title: String(ev.title ?? ev.command ?? kind).slice(0, 80),
                    ...toolFields(ev.title ?? kind, ev.command ?? ev.input ?? ev.args),
                    ...captureInput(ev.command ?? ev.input ?? ev.args),
                  });
                }
              }
              // shape-drift backstop: without a promptId the status poll
              // below can never see a terminal state, so settle off the
              // events themselves instead of hanging to the 30-min ceiling
              if (!promptId && /complete|finish|done|success|fail|error/i.test(kind)) {
                active.delete(threadId);
                flushAssistantText();
                const failed = /fail|error/i.test(kind);
                settleOpenTools(!failed);
                emit({ ...base(threadId, turnId), type: "turn.completed", ok: !failed, stopReason: failed ? kind : null, cost: null });
                return;
              }
            }
            if (promptId) {
              const status: any = await api(`/boxes/${boxId}/prompts/${promptId}`).catch(() => null);
              appendNative(threadId, { dir: "in", source: "box.prompt.status", msg: status });
              // real shape (2026-08): {promptRun:{status:"finished",…}} —
              // flat fallbacks kept for drift
              const run: any = status?.promptRun ?? status?.prompt ?? status ?? {};
              const state = String(run?.status ?? "");
              if (/completed|succeeded|done|finished/i.test(state)) {
                const result = run?.result ?? run?.output ?? lastText;
                if (typeof result === "string" && result.trim() && result !== lastText) {
                  ingest(result);
                }
                if (!pendingText.trim() && !lastText.trim()) pendingText = "(finished)";
                flushAssistantText();
                settleOpenTools(true);
                active.delete(threadId);
                emit({ ...base(threadId, turnId), type: "turn.completed", ok: true, stopReason: null, cost: null });
                return;
              }
              if (/failed|error|cancelled|interrupted/i.test(state)) {
                flushAssistantText();
                settleOpenTools(false);
                active.delete(threadId);
                emit({ ...base(threadId, turnId), type: "turn.completed", ok: false, stopReason: state, cost: null });
                return;
              }
            }
            if (Date.now() - startedAt > 30 * 60_000) {
              throw new Error("box run exceeded 30 minutes — interrupted");
            }
          }
          // cancelled
          flushAssistantText();
          settleOpenTools(false);
          active.delete(threadId);
          emit({ ...base(threadId, turnId), type: "turn.completed", ok: false, stopReason: "interrupted", cost: null });
        } catch (e) {
          flushAssistantText();
          // SAFETY: everything thrown on this path is an Error — the fetch
          // client, the JSON parse, and the abort all reject with one — and
          // the same assertion already reads it two lines below.
          settleOpenTools(false, (e as Error).message.slice(0, 200));
          active.delete(threadId);
          emit({ ...base(threadId, turnId), type: "runtime.error", message: (e as Error).message });
          emit({ ...base(threadId, turnId), type: "turn.completed", ok: false, stopReason: "error", cost: null });
        }
      })();

      return { turnId };
    };

    const snapshot = async (): Promise<ProviderSnapshot> => {
      if (!token) {
        // Never set up: stay registered (a token added later just works) but
        // out of every engine list until then.
        return {
          state: "unavailable",
          hidden: true,
          reason: 'no Box token — add {"box":{"token":"…"}} to ~/.botfleet/config.json',
        };
      }
      try {
        await api("/me");
        return { state: "available", authenticated: true, version: null };
      } catch (e) {
        return { state: "unavailable", reason: `box API unreachable: ${(e as Error).message}` };
      }
    };

    return {
      instanceId,
      driverKind: DRIVER_KIND,
      displayName: input.displayName,
      enabled: input.enabled,
      models: MODELS,
      snapshot,
      adapter: {
        provider: DRIVER_KIND,
        // Jobs matrix: remote, opaque and without MCP — neither jobs nor
        // helpers reach this engine.
        // The agent runs on the box and asks nothing here, but its work
        // events arrive as tool steps, so auto-review can watch them.
        capabilities: { sessionModelSwitch: "in-session", backgroundJobs: "none", helpers: "none", reviewHook: "after" },
        sendTurn,
        interruptTurn: async (threadId) => active.get(threadId)?.cancel(),
        respondToRequest: async () => "unavailable" as const, // this engine has no asks to answer
        hasSession: (threadId) => active.has(threadId),
        stopAll: async () => {
          for (const { cancel } of active.values()) cancel();
        },
        onEvent: (listener) => {
          listeners.add(listener);
          return () => listeners.delete(listener);
        },
      },
      dispose: async () => {
        for (const { cancel } of active.values()) cancel();
        listeners.clear();
      },
    };
  },
};
