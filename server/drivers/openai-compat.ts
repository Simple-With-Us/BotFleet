// OpenAI-compatible driver — any endpoint that speaks the OpenAI
// chat-completions shape (OpenRouter, Groq, Together, a local llama.cpp,
// …). This is the "free models" entry point: point it at OpenRouter's
// free tier or Groq's open-model endpoints and a bot runs without a
// paid Claude/Codex/Grok subscription.
//
// Transcript-replay like grok.ts: the harness folds thread history and
// hands it back each turn (SendTurnInput.transcript); we emit true
// token-level content.delta events and supply generateText.
import type {
  DriverCreateInput,
  ModelCatalog,
  ProviderDriver,
  ProviderInstance,
  ProviderSnapshot,
  RuntimeEvent,
  RuntimeEventListener,
  SendTurnInput,
} from "../contracts.ts";
import { isIP } from "node:net";
import { Agent, fetch as undiciFetch, type RequestInit as UndiciRequestInit } from "undici";
import { z } from "zod";
import { newEventId, newId } from "../contracts.ts";
import type { ReviewPrompt } from "../../shared/auto-review.ts";
import { appendNative } from "./native.ts";
import { splitChatPrompt } from "./prompt-split.ts";
import { formatGenAiMessages, withChatSpan } from "../sentry-ai.ts";
import {
  DEFAULT_TURN_LOOP_BUDGET,
  runTurnLoop,
  type ChatMessage,
  type ChatToolCall,
  type TurnLoopBudget,
  type TurnLoopDeps,
  type TurnUsage,
} from "./chat-completions/loop.ts";

import { httpErrorFor } from "./chat-completions/errors.ts";
import { toTurnUsage } from "./chat-completions/usage.ts";
import { capReplayedTranscript } from "./chat-completions/replay-cap.ts";
import { readCompletionSse, type CompletionSseFrame } from "./chat-completions/sse.ts";
import { fetchLmStudioContextWindows, LmStudioContextLengthSchema } from "./lm-studio-context.ts";
import { fetchProviderModels } from "./model-discovery.ts";
import {
  cancelProviderBody,
  fetchProvider,
  PROVIDER_COMPLETION_MAX_BYTES,
  PROVIDER_ERROR_MAX_BYTES,
  ProviderRedirectError,
  readProviderJson,
  readProviderText,
  requireDirectProviderResponse,
} from "./provider-http.ts";

const DRIVER_KIND = "openai-compat";
// How long a request may go without a byte before it is abandoned.  This was
// the whole-request ceiling, which cut off a slow-but-live stream at 120s;
// it is now the turn loop's IDLE clock (see `requestIdleMs` in
// chat-completions/loop.ts), so a stream still delivering bytes runs to the
// loop's hard ceiling instead.  generateText, which has no loop around it,
// still uses it as a plain ceiling.
const REQUEST_TIMEOUT_MS = 120_000;
const DEFAULT_LOCAL_REPLY_WAIT_MS = 180_000;
const NODE_FETCH_NO_BYTE_TIMEOUT_MS = 300_000;

export const MAX_REPLY_WAIT_MINUTES = 60;
export const ReplyWaitMinutesSchema = z.number().int().min(5).max(MAX_REPLY_WAIT_MINUTES);
export type ReplyWaitMinutes = z.infer<typeof ReplyWaitMinutesSchema>;
export const REPLY_WAIT_RANGE_MESSAGE = `replyWaitMinutes must be a whole number from 5 to ${MAX_REPLY_WAIT_MINUTES}`;

// Only the fields read before building a Response; extra fields pass through.
const UpstreamResponseSchema = z.object({
  status: z.number().int().min(200).max(599),
  statusText: z.string(),
});
const DiscoveredModelSchema = z.object({
  id: z.string().min(1),
  name: z.string().optional().catch(undefined),
  max_context_length: LmStudioContextLengthSchema,
});

// Vendors add fields to these envelopes, including to usage and tool deltas.
// Validate the fields we use and retain metadata we do not interpret.
const CompletionToolDeltaSchema = z.looseObject({
  index: z.number().int().nonnegative().nullish(),
  id: z.string().nullish(),
  type: z.literal("function").nullish(),
  function: z.looseObject({
    name: z.string().nullish(),
    arguments: z.string().nullish(),
  }).nullish(),
});
const CompletionMessageSchema = z.looseObject({
  content: z.string().nullish(),
  reasoning_content: z.string().nullish(),
  tool_calls: z.array(CompletionToolDeltaSchema).nullish(),
});
const CompletionErrorSchema = z.looseObject({
  code: z.union([z.string(), z.number()]).nullish(),
  status: z.union([z.string(), z.number()]).nullish(),
});
const CompletionFrameSchema = z.looseObject({
  choices: z.array(z.looseObject({
    delta: CompletionMessageSchema.nullish(),
    message: CompletionMessageSchema.nullish(),
  }).nullable()).nullish(),
  usage: z.looseObject({
    prompt_tokens: z.number().nullish(),
    completion_tokens: z.number().nullish(),
    prompt_cache_hit_tokens: z.number().nullish(),
    prompt_tokens_details: z.looseObject({ cached_tokens: z.number().nullish() }).nullish(),
    completion_tokens_details: z.looseObject({
      reasoning_tokens: z.union([z.number(), z.string()]).nullish(),
    }).nullish(),
  }).nullish(),
  error: z.union([z.string(), CompletionErrorSchema]).nullish(),
});
const ProviderHttpStatusSchema = z.number().int().min(400).max(599);
// Each registered tool owns its argument names. Require an object before
// dispatch, so malformed or truncated JSON cannot become an empty tool call.
const CompletionToolArgumentsSchema = z.looseObject({});

function throwCompletionError(error: NonNullable<z.infer<typeof CompletionFrameSchema>["error"]>): never {
  const parsed = CompletionErrorSchema.safeParse(error);
  if (parsed.success) {
    const code = ProviderHttpStatusSchema.safeParse(parsed.data.code);
    if (code.success) throw httpErrorFor(code.data, "");
    const status = ProviderHttpStatusSchema.safeParse(parsed.data.status);
    if (status.success) throw httpErrorFor(status.data, "");
  }
  // Error frames can include private request material.
  throw new Error("upstream reported a completion error");
}

function hasCompleteToolArguments(raw: string): boolean {
  try {
    return CompletionToolArgumentsSchema.safeParse(JSON.parse(raw)).success;
  } catch {
    return false;
  }
}
const LOCAL_MODEL_PROBE_INTERVAL_MS = 30_000;
const LOCAL_MODEL_PROBE_TIMEOUT_MS = 5_000;
const LOCAL_MODEL_PROBE_MISSES = 3;
const LOCAL_REPLY_REQUEST_HEADROOM_MS = 300_000;
const LOCAL_REPLY_TURN_HEADROOM_MS = 900_000;
let noByteTimeoutAgent: Agent | undefined;

/** OpenAI-compatible servers on this machine or a private network. */
export function isLocalModelEndpoint(url: string): boolean {
  let host: string;
  try {
    host = new URL(url).hostname.replace(/^\[|\]$/g, "").toLowerCase();
  } catch {
    return false;
  }
  if (host === "localhost" || host.endsWith(".localhost") || host.endsWith(".local") || host === "::1") return true;
  const mappedIPv4 = host.match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/i);
  const ipv4 = isIP(host) === 4
    ? host
    : mappedIPv4
      ? (() => {
          const high = Number.parseInt(mappedIPv4[1]!, 16);
          const low = Number.parseInt(mappedIPv4[2]!, 16);
          return `${high >>> 8}.${high & 0xff}.${low >>> 8}.${low & 0xff}`;
        })()
      : null;
  if (ipv4) {
    const [a, b] = ipv4.split(".").map(Number);
    return a === 10 || a === 127 || a === 192 && b === 168 || a === 172 && b >= 16 && b <= 31 || a === 169 && b === 254;
  }
  return /^f[cd][0-9a-f]{2}:/i.test(host) || /^fe[89ab][0-9a-f]:/i.test(host);
}

export function replyWaitTimeoutMs(url: string, replyWaitMinutes?: number): number {
  if (!isLocalModelEndpoint(url)) return REQUEST_TIMEOUT_MS;
  return replyWaitMinutes === undefined ? DEFAULT_LOCAL_REPLY_WAIT_MS : replyWaitMinutes * 60_000;
}

export function replyWaitTurnBudget(url: string, replyWaitMinutes?: number): Partial<TurnLoopBudget> {
  const requestIdleMs = replyWaitTimeoutMs(url, replyWaitMinutes);
  const budget: Partial<TurnLoopBudget> = { requestIdleMs };
  if (isLocalModelEndpoint(url) && replyWaitMinutes !== undefined) {
    budget.requestTimeoutMs = Math.max(
      DEFAULT_TURN_LOOP_BUDGET.requestTimeoutMs,
      requestIdleMs + LOCAL_REPLY_REQUEST_HEADROOM_MS,
    );
    budget.wallClockMs = Math.max(
      DEFAULT_TURN_LOOP_BUDGET.wallClockMs,
      requestIdleMs + LOCAL_REPLY_TURN_HEADROOM_MS,
    );
  }
  return budget;
}

export const NODE_FETCH_NO_BYTE_LIMIT_MS = NODE_FETCH_NO_BYTE_TIMEOUT_MS;

export function usesUnboundedFetchForReplyWait(url: string, waitMs: number): boolean {
  return isLocalModelEndpoint(url) && waitMs >= NODE_FETCH_NO_BYTE_TIMEOUT_MS;
}

function fetchWithoutNodeNoByteTimeout(url: string, init: RequestInit): Promise<Response> {
  noByteTimeoutAgent ??= new Agent({ headersTimeout: 0, bodyTimeout: 0 });
  const requestHeaders: Array<[string, string]> = [];
  new Headers(init.headers).forEach((value, key) => requestHeaders.push([key, value]));
  const options: UndiciRequestInit = {
    method: init.method,
    headers: requestHeaders,
    body: z.string().optional().parse(init.body ?? undefined),
    signal: init.signal,
    redirect: "manual",
    dispatcher: noByteTimeoutAgent,
  };
  return undiciFetch(url, options).then((upstream) => {
    requireDirectProviderResponse(upstream);
    const meta = UpstreamResponseSchema.parse(upstream);
    const headers = new Headers();
    upstream.headers.forEach((value, key) => headers.append(key, value));
    // SAFETY: Undici's response body is a Node stream type for the same WHATWG
    // ReadableStream consumed by this driver; only its ambient declarations differ.
    const body = upstream.body as ConstructorParameters<typeof Response>[0];
    return new Response(body, {
      status: meta.status,
      statusText: meta.statusText,
      headers,
    });
  });
}

export function watchLocalModelServer(
  url: string,
  apiKey: string,
  stop: AbortController,
  intervalMs = LOCAL_MODEL_PROBE_INTERVAL_MS,
  /** When the last response byte arrived.  A probe is only needed once the
   *  stream has been silent for a whole interval; bytes already prove life. */
  lastByteAt?: () => number,
  /** Called whenever the server is proven alive (bytes or an HTTP answer). */
  onAlive?: () => void,
): () => void {
  if (!isLocalModelEndpoint(url)) return () => undefined;
  let misses = 0;
  let checking = false;
  let stopped = false;
  let activeProbe: AbortController | undefined;
  let probeTimeout: ReturnType<typeof setTimeout> | undefined;
  const abortProbe = () => activeProbe?.abort(stop.signal.reason);
  const timer = setInterval(() => {
    if (checking || stopped || stop.signal.aborted) return;
    if (lastByteAt && Date.now() - lastByteAt() < intervalMs) {
      misses = 0;
      onAlive?.();
      return;
    }
    checking = true;
    const probe = new AbortController();
    activeProbe = probe;
    let timedOut = false;
    probeTimeout = setTimeout(() => {
      timedOut = true;
      probe.abort(new DOMException("Local model liveness probe timed out", "TimeoutError"));
    }, Math.min(intervalMs / 2, LOCAL_MODEL_PROBE_TIMEOUT_MS));
    (async () => {
      try {
        const headers = new Headers();
        if (apiKey) headers.set("authorization", `Bearer ${apiKey}`);
        const response = await fetchProvider(`${url}/models`, {
          headers,
          signal: probe.signal,
        });
        // Any HTTP response proves the server is alive; auth and model-list
        // status are unrelated to whether its chat endpoint is progressing.
        misses = 0;
        onAlive?.();
        cancelProviderBody(response);
      } catch (error) {
        if (error instanceof ProviderRedirectError) {
          misses = 0;
          onAlive?.();
          return;
        }
        // A slow probe says nothing about an active generation.  Only
        // connection-level failures count toward the dead-server threshold.
        if (!stopped && !stop.signal.aborted && !timedOut && error instanceof Error && isDefinitiveLocalProbeFailure(error) && ++misses >= LOCAL_MODEL_PROBE_MISSES) {
          let host = "the local server";
          try { host = new URL(url).host; } catch { /* URL was validated before driver creation. */ }
          stop.abort(new Error(`The model server at ${host} stopped answering, so the reply was stopped.`));
        }
      } finally {
        if (probeTimeout) clearTimeout(probeTimeout);
        probeTimeout = undefined;
        if (activeProbe === probe) activeProbe = undefined;
        checking = false;
      }
    })().catch((error) => {
      // Backstop so a probe can never raise an unhandled rejection.  Only the
      // error name is logged: no key, URL or payload.
      console.warn(`[openai-compat] local liveness probe failed (${error instanceof Error ? error.name : "unknown"})`);
    });
  }, intervalMs);
  stop.signal.addEventListener("abort", abortProbe);
  timer.unref?.();
  return () => {
    stopped = true;
    clearInterval(timer);
    if (probeTimeout) clearTimeout(probeTimeout);
    stop.signal.removeEventListener("abort", abortProbe);
    activeProbe?.abort(new DOMException("Local model liveness watcher stopped", "AbortError"));
    activeProbe = undefined;
  };
}

function isDefinitiveLocalProbeFailure(error: Error): boolean {
  return error instanceof TypeError;
}

// Default catalog — overwritten by /models when the endpoint answers.
// Free-tier-friendly defaults so the picker is never empty.
const DEFAULT_MODELS: ModelCatalog = {
  default: "meta-llama/llama-3.3-70b-instruct",
  options: [
    { id: "meta-llama/llama-3.3-70b-instruct", label: "Llama 3.3 70B (OpenRouter)" },
    { id: "llama-3.3-70b-versatile", label: "Llama 3.3 70B (Groq)" },
  ],
};

export interface OpenAICompatConfig {
  /** Base URL, no trailing /v1 assumed — we append /chat/completions. */
  url: string;
  /** Env var (instance environment or process.env) carrying the API key. */
  apiKeyEnv: string;
  /** Direct API key if configured */
  key?: string;
  /** Custom configured models list (IDs or objects) */
  models?: Array<string | { id: string; label?: string }>;
  /** Custom icon URL or data URL (SVG, PNG, etc.) */
  iconUrl?: string;
  /** Per-server idle wait, in whole minutes. Absent keeps the local default. */
  replyWaitMinutes?: ReplyWaitMinutes;
}

// Sentry's gen_ai.provider.name for whoever is actually answering.  Every
// endpoint here speaks the OpenAI wire shape, so the URL is the only thing
// that says whether a span belongs to OpenAI, OpenRouter, or Groq — calling
// them all "openai" put four vendors in one Sentry bucket.
export function sentryProviderForUrl(url: string): string {
  let host = "";
  try {
    host = new URL(url).hostname.toLowerCase();
  } catch {
    return "openai-compat";
  }
  const hostMatches = (domain: string) => host === domain || host.endsWith(`.${domain}`);
  if (hostMatches("openrouter.ai")) return "openrouter";
  if (hostMatches("groq.com")) return "groq";
  if (hostMatches("api.openai.com")) return "openai";
  return "openai-compat";
}

/** The output-limit field a KNOWN endpoint documents, or null when the
 *  endpoint is unrecognized and no field may be sent (a generic
 *  OpenAI-compatible server is under no obligation to accept either name).
 *
 *  Sources (fetched 2026-10-21):
 *   - OpenAI: `max_completion_tokens`; `max_tokens` deprecated
 *     (openai-node completions.ts, mirroring platform.openai.com docs).
 *   - Groq: `max_completion_tokens`; `max_tokens` deprecated
 *     (https://console.groq.com/docs/api-reference#chat-create).
 *   - OpenRouter: `max_tokens`
 *     (https://openrouter.ai/docs/api-reference/chat-completion).
 */
export function maxOutputParamForUrl(url: string): "max_tokens" | "max_completion_tokens" | null {
  const provider = sentryProviderForUrl(url);
  if (provider === "openai" || provider === "groq") return "max_completion_tokens";
  if (provider === "openrouter") return "max_tokens";
  return null;
}

function decodeConfig(raw: unknown): OpenAICompatConfig {
  const o = (raw ?? {}) as Record<string, unknown>;
  const parsedReplyWait = ReplyWaitMinutesSchema.optional().safeParse(o.replyWaitMinutes);
  if (!parsedReplyWait.success) {
    throw new Error(REPLY_WAIT_RANGE_MESSAGE);
  }
  const envUrl = process.env.OPENAI_COMPAT_URL;
  const rawModels = Array.isArray(o.models) ? o.models : undefined;
  const models: Array<string | { id: string; label?: string }> = [];
  if (rawModels) {
    for (const m of rawModels) {
      if (typeof m === "string" && m.trim()) {
        models.push(m.trim());
      } else if (typeof m === "object" && m !== null && typeof (m as any).id === "string" && (m as any).id.trim()) {
        const id = String((m as any).id).trim();
        const label = typeof (m as any).label === "string" && (m as any).label.trim() ? String((m as any).label).trim() : undefined;
        models.push(label ? { id, label } : { id });
      }
      if (models.length >= 15) break;
    }
  }

  const decoded: OpenAICompatConfig = {
    url:
      typeof o.url === "string" && o.url
        ? o.url.replace(/\/+$/, "")
        : envUrl
          ? envUrl.replace(/\/+$/, "")
          : "https://openrouter.ai/api/v1",
    apiKeyEnv: typeof o.apiKeyEnv === "string" && o.apiKeyEnv ? o.apiKeyEnv : "OPENAI_COMPAT_API_KEY",
    key: typeof o.key === "string" && o.key ? o.key : undefined,
    models: models && models.length > 0 ? models : undefined,
    iconUrl: typeof o.iconUrl === "string" && o.iconUrl.trim() ? o.iconUrl.trim() : undefined,
  };
  if (parsedReplyWait.data !== undefined) decoded.replyWaitMinutes = parsedReplyWait.data;
  return decoded;
}

export const OpenAICompatDriver: ProviderDriver<OpenAICompatConfig> = {
  driverKind: DRIVER_KIND,
  metadata: {
    displayName: "OpenAI-compatible (OpenRouter / Groq)",
    supportsMultipleInstances: true,
    access: "custom",
    // Mirrors the `capabilities` block in `create` below: agents and this
    // computer, with no Composio, screen channel, or image input.
    channelWiring: { agentsMcp: true, computerMcp: false, composioMcp: false, localComputerMcp: true, images: false },
  },
  models: DEFAULT_MODELS,
  // No CLI to install — the "install" is getting a free API key.
  install: {
    docsUrl: "https://openrouter.ai/keys",
    apiKeyOnly: true,
    signInCommand:
      "add {\"openaiCompat\":{\"key\":\"sk-or-v1-…\"}} to ~/.botfleet/config.json (or set OPENAI_COMPAT_API_KEY)",
    command: {
      darwin:
        "Get a free key at https://openrouter.ai/keys (or https://console.groq.com) then add it to ~/.botfleet/config.json under openaiCompat.key",
      linux:
        "Get a free key at https://openrouter.ai/keys (or https://console.groq.com) then add it to ~/.botfleet/config.json under openaiCompat.key",
      win32:
        "Get a free key at https://openrouter.ai/keys (or https://console.groq.com) then add it to %USERPROFILE%\\.botfleet\\config.json under openaiCompat.key",
    },
  },
  decodeConfig,
  defaultConfig: () => decodeConfig({}),

  async create(input: DriverCreateInput<OpenAICompatConfig>): Promise<ProviderInstance> {
    const { instanceId, config } = input;
    const localEndpoint = isLocalModelEndpoint(config.url);
    const effectiveReplyWaitMs = replyWaitTimeoutMs(config.url, config.replyWaitMinutes);
    // process.env is process-wide, not per-instance: syncCredentialEnv copies
    // the workspace's openaiCompat.key into process.env.OPENAI_COMPAT_API_KEY
    // (and config.apiKeyEnv usually resolves to that same var) the moment it
    // is saved, so every openai-compat instance's process.env lookup would
    // otherwise see it — including a custom instance pointed at an arbitrary
    // keyless endpoint. Only the single reserved `openaiCompat` instance may
    // fall back to process.env; a user-added custom instance gets a key only
    // via its own config.key or its isolated instance environment (matching
    // injectedEnvironment()'s instance-id gate in config.ts).
    const isCustomInstance = instanceId !== "openaiCompat";
    const apiKey =
      config.key ??
      input.environment[config.apiKeyEnv] ??
      input.environment["OPENAI_COMPAT_API_KEY"] ??
      (isCustomInstance
        ? undefined
        : (process.env[config.apiKeyEnv] ?? process.env["OPENAI_COMPAT_API_KEY"])) ??
      "";
    const listeners = new Set<RuntimeEventListener>();
    const active = new Map<string, { abort: AbortController; turnId: string; startedAt: number; aliveAt: number; maxMs: number }>();
    // The output-limit field is endpoint-level for the providers above, so
    // every option of a recognized endpoint carries supportsMaxOutput; an
    // unrecognized endpoint's catalog stays unmarked and the picker hides
    // the control.
    const maxOutputParam = maxOutputParamForUrl(config.url);
    const stampMaxOutput = (c: ModelCatalog): ModelCatalog =>
      maxOutputParam === null ? c : { ...c, options: c.options.map((option) => ({ ...option, supportsMaxOutput: true })) };
    let catalog = stampMaxOutput(DEFAULT_MODELS);
    if (config.models && config.models.length > 0) {
      const options: ModelCatalog["options"] = config.models.map((m) => {
        const id = typeof m === "string" ? m : m.id;
        const label = typeof m === "object" && m.label ? m.label : id;
        return { id, label, custom: true };
      });
      catalog = stampMaxOutput({ default: options[0].id, options });
    }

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

    const complete = async (
      messages: Array<any>,
      model: string,
      opts: {
        stream: boolean;
        signal?: AbortSignal;
        tools?: any[];
        onChunk?: () => void;
        /** The local server answered a liveness probe or sent bytes. */
        onAlive?: () => void;
        onDelta?: (d: string, streamKind?: "assistant_text" | "reasoning_text") => void;
        onUsage?: (usage: TurnUsage) => void;
        /** The bot's optional output limit, sent under the field this
         *  endpoint documents (maxOutputParamForUrl).  Absent sends nothing. */
        maxOutputTokens?: number;
      },
    ): Promise<{
      text: string;
      reasoning: string;
      tool_calls?: ChatToolCall[];
      usage: TurnUsage | null;
    }> => {
      const bodyPayload: any = { model, messages, stream: opts.stream, ...(opts.stream ? { stream_options: { include_usage: true } } : {}) };
      if (opts.tools && opts.tools.length > 0) {
        bodyPayload.tools = opts.tools;
      }
      if (maxOutputParam !== null && opts.maxOutputTokens !== undefined) {
        bodyPayload[maxOutputParam] = opts.maxOutputTokens;
      }
      const headers: Record<string, string> = {
        "content-type": "application/json",
      };
      if (apiKey) {
        headers.authorization = `Bearer ${apiKey}`;
      }
      if (sentryProviderForUrl(config.url) === "openrouter") {
        headers["HTTP-Referer"] = "https://botfleet.app";
        headers["X-OpenRouter-Title"] = "BotFleet";
        headers["X-OpenRouter-App-Visibility"] = "hidden";
        headers["X-OpenRouter-Trace-Feature"] = "agent-turn";
      }
      const requestSignal = opts.signal ?? AbortSignal.timeout(REQUEST_TIMEOUT_MS);
      const livenessAbort = new AbortController();
      let lastByteAt = Date.now();
      const noteByte = () => {
        lastByteAt = Date.now();
        opts.onAlive?.();
        opts.onChunk?.();
      };
      const stopWatching = localEndpoint && opts.stream
        ? watchLocalModelServer(config.url, apiKey, livenessAbort, LOCAL_MODEL_PROBE_INTERVAL_MS, () => lastByteAt, opts.onAlive)
        : () => undefined;
      try {
      const signal = localEndpoint && opts.stream
        ? AbortSignal.any([requestSignal, livenessAbort.signal])
        : requestSignal;
      const send = opts.stream && usesUnboundedFetchForReplyWait(config.url, effectiveReplyWaitMs)
        ? fetchWithoutNodeNoByteTimeout
        : fetchProvider;
      const request = () => send(`${config.url}/chat/completions`, {
        method: "POST",
        headers,
        body: JSON.stringify(bodyPayload),
        signal,
      });
      let res = await request();
      if (!res.ok && opts.stream && (res.status === 400 || res.status === 422)) {
        // Some compatible endpoints reject these optional OpenAI fields.
        // Retry only an explicit validation rejection, before any stream or
        // tools can run, and keep the original cancellation/deadline budget.
        const unsupportedField =
          /unsupported|not supported|does not support|doesn't support|do not support|cannot support|can't support|not permitted|unrecognized|unknown|unexpected|extra_forbidden/i;
        const readRejection = async () => {
          const text = await readProviderText(res, PROVIDER_ERROR_MAX_BYTES).catch(() => "");
          signal.throwIfAborted();
          return text;
        };
        let rejection = await readRejection();
        // One recovery per optional field, in either order: whichever field
        // the endpoint names first, the retry can surface the other one, so
        // each recovery re-reads the rejection for the next check.
        const dropUnsupportedField = async (field: RegExp, strip: () => void): Promise<boolean> => {
          if (!field.test(rejection) || !unsupportedField.test(rejection)) return false;
          strip();
          res = await request();
          rejection = !res.ok && (res.status === 400 || res.status === 422) ? await readRejection() : "";
          return true;
        };
        // Providers phrase the same 400 differently, so the wording check has to
        // cover active voice ("does not support") as well as the adjective and
        // passive forms ("unsupported", "not supported").  Matching only the
        // latter left a plain "This endpoint does not support stream_options"
        // rejection with no retry at all.
        await dropUnsupportedField(/stream_options/i, () => {
          delete bodyPayload.stream_options;
        });
        // The output-limit field this driver sends is optional too: an
        // endpoint that rejects max_tokens/max_completion_tokens gets the
        // same recovery instead of failing the whole turn.
        if (maxOutputParam !== null && bodyPayload[maxOutputParam] !== undefined) {
          // The stream_options pass below runs only after a max-output
          // retry actually fired, so a persistent single-field rejection
          // still costs exactly one retry.
          if (
            await dropUnsupportedField(/max_(completion_)?tokens/i, () => {
              delete bodyPayload[maxOutputParam];
            })
          ) {
            // The max-output retry can surface a stream_options rejection
            // the first pass never saw, when the endpoint names the fields
            // one at a time.  The recovery order must not depend on which
            // field it reports first.
            await dropUnsupportedField(/stream_options/i, () => {
              delete bodyPayload.stream_options;
            });
          }
        }
      }
      if (!res.ok) {
        // Provider bodies can echo prompts or credentials.  Only the status
        // and its typed classification are safe to surface in diagnostics.
        cancelProviderBody(res);
        throw httpErrorFor(res.status, "");
      }
      // headers are progress too: the socket answered
      noteByte();
      if (!opts.stream) {
        const jsonBody = await readProviderJson(res, PROVIDER_COMPLETION_MAX_BYTES).catch((error: Error) => {
          if (error instanceof SyntaxError) throw new Error("upstream returned an invalid completion");
          throw error;
        });
        const parsed = CompletionFrameSchema.safeParse(jsonBody);
        if (!parsed.success) throw new Error("upstream returned an invalid completion");
        const json = parsed.data;
        if (json.error != null) throwCompletionError(json.error);
        const msg = json.choices?.[0]?.message;
        return {
          text: msg?.content ?? "",
          reasoning: msg?.reasoning_content ?? "",
          usage: json.usage ? toTurnUsage(json.usage) : null,
        };
      }
      let text = "";
      let reasoning = "";
      let usage: TurnUsage | null = null;
      let discardedFrame = false;
      const streamToolCalls = new Map<number, ChatToolCall>();
      const takeFrame = (frame: CompletionSseFrame) => {
        const parsed = CompletionFrameSchema.safeParse(frame);
        if (!parsed.success) throw new Error("upstream returned an invalid completion frame");
        const chunk = parsed.data;
        const delta = chunk.choices?.[0]?.delta;
        const contentDelta = delta?.content;
        const reasoningDelta = delta?.reasoning_content;
        const toolCallsDelta = delta?.tool_calls;

        if (reasoningDelta) {
          reasoning += reasoningDelta;
          opts.onDelta?.(reasoningDelta, "reasoning_text");
        }
        if (contentDelta) {
          text += contentDelta;
          opts.onDelta?.(contentDelta, "assistant_text");
        }
        if (toolCallsDelta) {
          for (const tc of toolCallsDelta) {
            const tcIndex = tc.index ?? 0;
            const call: ChatToolCall = streamToolCalls.get(tcIndex)
              ?? { id: "", type: "function", function: { name: "", arguments: "" } };
            // Only the arguments stream in fragments.  A provider that
            // repeats the id and the name on every chunk — several do — used
            // to accumulate `call_acall_acall_a` and `bashbashbash`, so the
            // settled call could never be matched to the step it opened.
            const name = tc.function?.name;
            if ((tc.id && call.id && tc.id !== call.id) || (name && call.function.name && name !== call.function.name)) {
              throw new Error("upstream returned conflicting tool call fragments");
            }
            if (tc.id) call.id = tc.id;
            if (name) call.function.name = name;
            if (tc.function?.arguments) call.function.arguments += tc.function.arguments;
            streamToolCalls.set(tcIndex, call);
          }
        }
        if (chunk.usage) {
          usage = toTurnUsage(chunk.usage);
          opts.onUsage?.(usage);
        }
        if (chunk.error != null) throwCompletionError(chunk.error);
      };
      if (!res.body) throw new Error("upstream returned no streaming response");
      await readCompletionSse(res.body, {
        signal, onBytes: noteByte, onFrame: takeFrame,
        onInvalidFrame: () => { discardedFrame = true; },
      });
      // Text streams can recover from stray data, but a discarded object could
      // have supplied tool arguments. Never dispatch from that partial stream.
      if (discardedFrame && streamToolCalls.size) throw new Error("upstream returned malformed data during a tool call");
      const toolCalls = [...streamToolCalls.entries()].sort(([a], [b]) => a - b).map(([, call]) => call);
      const ids = new Set<string>();
      for (const call of toolCalls) {
        if (!call.id.trim() || !call.function.name.trim() || ids.has(call.id)
            || !hasCompleteToolArguments(call.function.arguments)) {
          throw new Error("upstream returned an incomplete or invalid tool call");
        }
        ids.add(call.id);
      }
      return { text, reasoning, usage, tool_calls: toolCalls.length > 0 ? toolCalls : undefined };
      } finally {
        stopWatching();
      }
    };

    const fetchModels = async (): Promise<void> => {
      if (config.models && config.models.length > 0) return;
      if (!apiKey && !isCustomInstance) return;
      // The configured /models endpoint may already supply native v0 data.
      // On the standard local LM Studio listener, also ask for the loaded
      // instance settings. Arbitrary compatible hosts get only their /models read.
      const localUrl = localEndpoint ? new URL(config.url) : undefined;
      const isStandardLmStudio = localUrl?.port === "1234" && localUrl.pathname === "/v1" &&
        /^https?:$/.test(localUrl.protocol) && !localUrl.username && !localUrl.password && !localUrl.search && !localUrl.hash;
      const metadataSignal = isStandardLmStudio ? AbortSignal.timeout(8_000) : undefined;
      const compatible = await fetchProviderModels({ baseUrl: config.url, apiKey });
      if (!compatible.ok || !compatible.rows?.length) return;
      const native = isStandardLmStudio && metadataSignal && !metadataSignal.aborted
        ? await fetchLmStudioContextWindows(localUrl, apiKey, metadataSignal)
        : undefined;
      const previous = new Map(catalog.options.map((option) => [option.id, option.contextWindow]));
      const seen = new Set<string>();
      const options: ModelCatalog["options"] = [];
      for (const candidate of compatible.rows) {
        const row = DiscoveredModelSchema.safeParse(candidate).data;
        if (!row || seen.has(row.id)) continue;
        const { id } = row;
        seen.add(id);
        const option: ModelCatalog["options"][number] = { id, label: row.name?.trim() ? row.name : id };
        const contextWindow = native?.get(id) ?? row.max_context_length ?? previous.get(id);
        if (contextWindow !== undefined) option.contextWindow = contextWindow;
        options.push(option);
      }
      if (options.length) catalog = stampMaxOutput({ default: options[0].id, options });
    };
    if (apiKey || isCustomInstance) {
      void fetchModels().catch(() => {
        // Keep the existing catalog and avoid logging provider request material.
        console.warn("[openai-compat] Initial model discovery failed.");
      });
    }

    const sendTurn = async (turn: SendTurnInput) => {
      const { threadId } = turn;
      // Validation rejects sendTurn before the loop exists, so startTurn's
      // catch settles the dispatch exactly as it does
      // for a CLI driver — error chip, watchdog settled, bot idle, all three
      // queue drains.  A rejection here must never become a resolved turn
      // that nothing ever settles.
      if (!apiKey && !isCustomInstance) {
        throw new Error(
          `no API key — set ${config.apiKeyEnv} or add it to the instance config`,
        );
      }
      if (active.has(threadId)) {
        throw new Error("a turn is already running on this thread");
      }
      const turnId = newId();
      const abort = new AbortController();
      const turnBudget = { ...DEFAULT_TURN_LOOP_BUDGET, ...replyWaitTurnBudget(config.url, config.replyWaitMinutes) };
      active.set(threadId, { abort, turnId, startedAt: Date.now(), aliveAt: 0, maxMs: turnBudget.wallClockMs });

      const openAiTools = turn.tools && turn.tools.length > 0
        ? turn.tools.map((t) => ({
            type: "function",
            function: {
              name: t.name,
              description: t.description,
              parameters: t.parameters ?? { type: "object", properties: {}, required: [] },
            },
          }))
        : undefined;

      const model = turn.model || catalog.default;
      // Round 1's prefix.  The loop owns this array from here and only ever
      // APPENDS to it, so rounds 2..N re-send a byte-identical prefix and the
      // endpoint's prompt cache stays reachable.  The transcript is byte- and
      // entry-count-capped first so a long thread cannot grow past the
      // model's prompt window or the provider's per-request size — see
      // chat-completions/replay-cap.ts.
      const cappedTranscript = capReplayedTranscript(turn.transcript);
      // Only the stable half of the prompt heads the request; the volatile
      // half rides the newest user message, every request, so the resent
      // prefix stays byte-identical across a memory write (see
      // prompt-split.ts splitChatPrompt).
      const chat = splitChatPrompt(turn);
      const messages: ChatMessage[] = [
        ...(chat.system ? [{ role: "system" as const, content: chat.system }] : []),
        ...cappedTranscript.flatMap((m): ChatMessage[] => {
          const res: ChatMessage[] = [];
          if (m.role === "assistant") {
            const assistantMsg: ChatMessage = { role: "assistant", content: m.text || "" };
            if (m.toolCalls && m.toolCalls.length > 0) {
              assistantMsg.tool_calls = m.toolCalls.map((tc) => ({
                id: tc.id,
                type: "function" as const,
                function: { name: tc.name, arguments: tc.arguments },
              }));
            }
            res.push(assistantMsg);
          } else {
            if (m.toolResults && m.toolResults.length > 0) {
              for (const tr of m.toolResults) {
                res.push({ role: "tool", tool_call_id: tr.id, content: tr.result });
              }
            } else {
              res.push({ role: "user", content: m.text });
            }
          }
          return res;
        }),
        ...(chat.text ? [{ role: "user" as const, content: chat.text }] : []),
      ];

      emit({ ...base(threadId, turnId), type: "turn.started" });
      emit({
        ...base(threadId, turnId),
        type: "session.started",
        sessionId: null,
        model,
      });

      const runRound: TurnLoopDeps["runRound"] = async (roundMessages, opts) => {
        appendNative(threadId, {
          dir: "out",
          source: "openai-compat.chat.completions",
          // Native logs are diagnostic artifacts users commonly attach to
          // issues. Keep routing metadata, not prompts or transcript content.
          msg: { model, messageCount: roundMessages.length, round: opts.round },
        });
        const { text, reasoning, tool_calls, usage } = await withChatSpan(
          {
            model,
            conversationId: threadId,
            taskId: turnId,
            provider: sentryProviderForUrl(config.url),
            input: formatGenAiMessages(roundMessages),
          },
          ({ recordUsage }) =>
            complete(roundMessages, model, {
              stream: true,
              signal: opts.signal,
              tools: openAiTools,
              maxOutputTokens: turn.maxOutputTokens,
              onChunk: opts.onChunk,
              onAlive: () => {
                const entry = active.get(threadId);
                if (entry) entry.aliveAt = Date.now();
              },
              // `onPublished` before the emit: from here this round can
              // never be retried, because a replay would show the person
              // text they already read.  It also feeds the idle clock.
              onDelta: (delta, streamKind = "assistant_text") => {
                opts.onPublished?.();
                emit({
                  ...base(threadId, turnId),
                  type: "content.delta",
                  streamKind,
                  delta,
                });
              },
              // Forwarded straight to the loop's own live channel, so a
              // round that errors mid-stream after several chunks still gets
              // its usage folded into the terminal event instead of
              // reporting zero.
              onUsage: (u) => {
                recordUsage(u);
                opts.onUsage?.(u);
              },
            }),
        );
        appendNative(threadId, {
          dir: "in",
          source: "openai-compat.chat.completions",
          msg: { textLength: text.length, reasoningLength: reasoning.length, toolCallsLength: tool_calls?.length ?? 0, usage, round: opts.round },
        });
        // A reply that is entirely reasoning (no assistant text) still needs
        // to render as something — fall back to the reasoning text rather
        // than settling a silently empty turn.  The loop is what turns a
        // non-empty `text` into the `item.completed` event and into the next
        // round's assistant-message prefix, so folding the fallback in here
        // is what makes both of those honour it too.
        const replyText = text.trim() ? text : reasoning;
        return { text: replyText, usage, toolCalls: tool_calls };
      };

      // Detached, exactly as every CLI driver runs its turn: sendTurn
      // resolves at DISPATCH so markTaskDispatched and the rewind clear are
      // not deferred to the end of the loop.  runTurnLoop never rejects — it
      // emits one turn.completed on every exit and resolves with which one.
      void runTurnLoop({
        base: () => base(threadId, turnId),
        emit,
        runRound,
        messages,
        // Only `timeoutMs` is read from this; the provider payload is built
        // separately above from name/description/parameters.
        tools: turn.tools,
        toolResultHistoryChars: turn.toolResultHistoryChars,
        toolHost: turn.toolHost,
        requestApproval: turn.toolHost?.requestApproval
          ? (ask) => turn.toolHost!.requestApproval!(ask)
          : undefined,
        signal: abort.signal,
        // 120s of SILENCE ends a request, as it always has for this driver;
        // a stream that keeps delivering bytes now runs to the loop's hard
        // ceiling instead of being cut off at 120s mid-answer.
        budget: replyWaitTurnBudget(config.url, config.replyWaitMinutes),
        onSettled: () => active.delete(threadId),
      });

      return { turnId };
    };

    const snapshot = async (): Promise<ProviderSnapshot> => {
      if (!apiKey && !isCustomInstance) {
        return {
          state: "unavailable",
          reason: `no API key — set ${config.apiKeyEnv} or add it to the instance config`,
        };
      }
      return {
        state: "available",
        authenticated: Boolean(apiKey || isCustomInstance),
        version: null,
        ...(apiKey ? { billing: "metered" as const } : {}),
      };
    };

    return {
      instanceId,
      driverKind: DRIVER_KIND,
      displayName: input.displayName,
      enabled: input.enabled,
      iconUrl: config.iconUrl,
      get models() {
        return catalog;
      },
      refreshModels: fetchModels,
      snapshot,
      adapter: {
        provider: DRIVER_KIND,
        // no MCP server is mounted in this file and respondToRequest answers
        // The driver owns both transcript replay and model-to-tool rounds.
        // localComputerMcp runs host computer tools through the toolLoop host.
        // Jobs matrix: BotFleet's job tools join this loop in P1; helpers
        // stay `delegate_bot`.
        capabilities: {
          sessionModelSwitch: "in-session",
          agentsMcp: true,
          toolLoop: true,
          localComputerMcp: true,
          replaysTranscript: true,
          // BotFleet's own job tools run in this loop (jobs P1).
          backgroundJobs: "emulated",
          helpers: "none",
          // Every tool with an `ask` policy opens a card on the in-process
          // permission broker (server/tools/approvals.ts) before it runs.
          reviewHook: "before",
        },
        sendTurn,
        interruptTurn: async (threadId) => active.get(threadId)?.abort.abort(),
        sweepStuckTurns: async (olderThanMs: number) => {
          const cutoff = Date.now() - olderThanMs;
          const stuck: string[] = [];
          for (const [threadId, entry] of active) {
            if (entry.startedAt > cutoff) continue;
            // A configured local wait owns its own wall clock; the loop ends
            // the turn there.  Only sweep it once that has clearly passed.
            if (Date.now() - entry.startedAt < entry.maxMs + 60_000) continue;
            stuck.push(threadId);
            entry.abort.abort();
          }
          return stuck;
        },
        liveTurnThreadIds: () => {
          const now = Date.now();
          return [...active].filter(([, entry]) => now - entry.aliveAt < 2 * LOCAL_MODEL_PROBE_INTERVAL_MS).map(([threadId]) => threadId);
        },
        respondToRequest: async () => "unavailable" as const,
        hasSession: (threadId) => active.has(threadId),
        stopAll: async () => {
          for (const { abort } of active.values()) abort.abort();
        },
        onEvent: (listener) => {
          listeners.add(listener);
          return () => listeners.delete(listener);
        },
      },
      generateText: async (prompt: string) => {
        const { text, reasoning } = await complete(
          [{ role: "user", content: prompt }],
          catalog.default,
          { stream: false },
        );
        return text.trim() ? text : reasoning;
      },
      // Auto-review on this same endpoint: one chat-completions call with no
      // `tools`, the brief as the system message and the action as the user
      // message (never argv), cancelled by the reviewer's own deadline.  Only the answer text is returned, never
      // the reasoning: a verdict has to be the model's actual reply.
      reviewPermission: async (prompt: ReviewPrompt, signal?: AbortSignal) => {
        const { text } = await complete(
          [
            { role: "system", content: prompt.system },
            { role: "user", content: prompt.data },
          ],
          catalog.default,
          { stream: false, signal },
        );
        return text;
      },
      dispose: async () => {
        for (const { abort } of active.values()) abort.abort();
        listeners.clear();
      },
    };
  },
};
