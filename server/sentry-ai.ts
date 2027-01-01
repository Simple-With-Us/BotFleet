// Sentry AI / agent observability for the BotFleet harness (Sentry Agents).
//
// Drivers speak CLI, ACP, or raw OpenAI-compatible HTTP — not the OpenAI,
// Anthropic, Vercel AI, or LangChain SDKs — so official auto-instrumentation
// has nothing to patch.  We emit the same gen_ai.* spans those integrations
// would: invoke_agent, execute_tool, gen_ai.chat.  Conversation id is the
// thread id (`setConversationId` + `gen_ai.conversation.id`).  Agent name is
// the bot title (`gen_ai.agent.name`) so Agents Dashboard rows are identifiable.
// `setUser` fills the Conversations User column from bot/room identity.
//
// Manual spans omit raw prompts, transcripts, and tool arguments by default
// (they can carry credentials).  Opt in with `SENTRY_AI_PROMPT_CAPTURE=1` —
// Jay approved prompts; values are redacted, then clipped, before they
// reach a span.  SDK `dataCollection.genAI` is ON by default for any
// future/auto integration path; kill with `SENTRY_AI_DATA_COLLECTION=0`.
//
// The gen_ai.* vocabulary here is SENTRY's, not Usage Monitor's.  `x_ai`,
// `gcp.gemini`, and `moonshot` are Sentry provider names; the Usage Monitor
// canon (`xai`, `google-ai`, …) lives in server/telemetry.ts.  The two must
// not be unified — they are different registries that happen to overlap.
import type { RuntimeEvent } from "./contracts.ts";
import { observability } from "./observability.ts";
import { classifyError } from "./drivers/retry.ts";
import { isMcodeLockContentionMessage } from "./mcode-lock-contention.ts";
import { estimateCatalogCost, isCatalogPricedModel } from "./gen-ai-cost.ts";
import { redactSecrets, redactSecretsInText } from "./redact.ts";
import { getSentry, isSentryActive, scrubWebhookSecrets } from "./sentry.ts";
import { exportFleetTurn } from "./sentry-fleet.ts";

export type SpanLike = {
  setAttribute(key: string, value: string | number | boolean): void;
  setStatus?(status: { code: number; message?: string }): void;
  end(): void;
};

/** Scope a single capture without touching the global Sentry scope. */
export type SentryCaptureContext = {
  tags?: Record<string, string>;
  /** Sentry's grouping key.  Every capture in this file happens at one of
   * two call sites, so the default stack-trace grouping would fold every
   * engine's failures into one Issue (BOTFLEET-M); an explicit fingerprint
   * splits them by driver kind and failure class instead.  The driver kind,
   * not the gen_ai provider name, because two engines share one provider
   * name (dshAgent and the DeepSeek HTTP driver are both "deepseek") and
   * fail for unrelated reasons.  Built only from bounded values — never the
   * raw free-text message. */
  fingerprint?: string[];
};

/** A non-exception capture: a condition worth an Issue at warning level,
 * such as an engine that is not installed, rather than a crash. */
export type SentryMessageContext = SentryCaptureContext & {
  level?: "info" | "warning" | "error";
};

export type SentryBreadcrumb = {
  category: string;
  message: string;
  level?: "info" | "warning" | "error";
  data?: Record<string, string | number | boolean>;
};

export type SentryAiSink = {
  setConversationId?: (id: string) => void;
  /** Conversations User column.  Pass null to clear. */
  setUser?: (user: { id?: string; username?: string; email?: string } | null) => void;
  startInactiveSpan: (opts: {
    op: string;
    name: string;
    attributes?: Record<string, string | number | boolean>;
    /** Nest the new span under this one.  Omitted (never `null`) when there
     *  is nothing to nest under: Sentry reads an explicit `null` as "this
     *  span has NO parent", which would force a chat round into its own
     *  trace root instead of letting it fall back to whatever span is
     *  active. */
    parentSpan?: SpanLike;
  }) => SpanLike;
  captureException: (error: Error, context?: SentryCaptureContext) => void;
  /** Optional so a stand-in sink with only captureException still works;
   * without it a setup failure falls back to captureException. */
  captureMessage?: (message: string, context?: SentryMessageContext) => void;
  addBreadcrumb?: (crumb: SentryBreadcrumb) => void;
};

/** Who ran this turn.  A driver only ever knows a thread id; the harness
 * store knows which bot, which engine instance, and which room that thread
 * belongs to, so the harness installs a resolver at boot and every span
 * picks the identity up from there. */
export interface TurnIdentity {
  botId?: string;
  botName?: string;
  instanceId?: string;
  model?: string;
  roomId?: string;
  roomName?: string;
}

type AgentTurn = {
  span: SpanLike;
  model?: string;
  provider: string;
  identity: TurnIdentity | null;
  tools: Map<string, SpanLike>;
  /** `Date.now()` at turn.started, for the turn-duration attribute. */
  startedAt: number;
  /** The per-task conversation id stamped on every span of this turn. */
  conversationId: string;
  /** Tool names opened this turn, in order, for the fleet summary export. */
  toolNames: string[];
  /** Opt-in prompt text (ACP composed prompt or HTTP last-user). */
  inputText?: string;
  /** Opt-in assistant output chunks accumulated from content.delta. */
  outputChunks: string[];
};

const turns = new Map<string, AgentTurn>();
// Diagnostics can be enabled after turn.started was emitted.  Keep the
// provider-error boundary independently from span state so a later failed
// completion still deduplicates against the captured runtime error.
const reportedProviderErrors = new Set<string>();
// An ACP "initialize timed out" is breadcrumbed as an expected condition,
// but the turn then finishes as a generic rpc_error.  Remember those turns
// so the completion breadcrumbs too instead of paging a second report.
const initTimeoutTurns = new Set<string>();
// A setup runtime.error ("`dsh` isn't installed") is breadcrumbed, and the
// turn then ends as a reasonless spawn_error.  Keep the setup text per turn
// so the completion reports what actually went wrong (BOTFLEET-13) instead
// of "bot turn failed: spawn_error".
const setupErrorTurns = new Map<string, string>();
// The chat-completions loop reports its own model-request timeout as
// runtime.error "the model did not answer within …" and then ends the turn
// with stopReason "timeout" — the same stop reason its wall-clock budget
// uses.  Only a turn that saw the request-timeout message may treat
// "timeout" as expected; a wall-clock stop still pages.
const modelTimeoutTurns = new Set<string>();

let identityResolver: ((threadId: string) => TurnIdentity | null) | null = null;

/** Install (or clear, with null) the harness's thread → identity lookup. */
export function configureTurnIdentity(
  resolver: ((threadId: string) => TurnIdentity | null) | null,
): void {
  identityResolver = resolver;
}

function identityFor(threadId: string): TurnIdentity | null {
  if (!identityResolver) return null;
  try {
    return identityResolver(threadId);
  } catch {
    // Telemetry must never take down a turn.  A resolver that throws —
    // a store lookup racing a deleted bot — degrades to no identity.
    return null;
  }
}

function clean(value: string | null | undefined): string | undefined {
  const trimmed = value?.trim() ?? "";
  return trimmed || undefined;
}

// ── redaction at the Sentry boundary ──────────────────────────────────
// Every string that leaves this module as TEXT goes through `sentryText`, and
// every Error goes through `redactErrorForSentry`.  The two call sites that
// O2 named (`captureException(new Error(event.message…))` and the
// `isExpectedNonCrash` breadcrumb) were the visible half of it: the same text
// was redacted for `errors.log` and redacted again inside `classifyMessage`,
// which is why the Issue fingerprint came out clean while the Issue body did
// not — the leak was visible only on installs carrying a Sentry DSN, and
// only for whatever a driver happened to echo, raw CLI stderr included.
//
// The ORDER is redact, THEN clip, and it is not a detail.  A secret cut in
// half upstream has lost the closing marker the patterns anchor on, so a clip
// first hands back the whole credential.  Redacting first is also why the
// fingerprint and the message can disagree in length and still be the same
// event: they are the same text, taken at two different widths.

/** Runtime text, bounded for Sentry, with credentials removed.
 *
 * `undefined` and `null` collapse to the empty string rather than to the
 * words "undefined"/"null": a caller that had nothing to say should produce
 * an empty message, and `String(null)` would be a fact about the code, not
 * about the run. */
function sentryText(value: string | null | undefined, maxChars: number): string {
  const text = value ?? "";
  if (!text) return "";
  return redactSecretsInText(text).slice(0, maxChars);
}

/** Every string value in a flat map, redacted, with the value types kept.
 *
 * This is `redactSecrets` rather than a hand-rolled second pass: it is the same
 * function the native log tee and `redactSecretsInText` already share, so a
 * pattern added there is redacted in a breadcrumb's `data` map for free instead
 * of by whoever remembers to come back here.
 *
 * `undefined` passes through as `undefined` rather than becoming an empty
 * object, because these maps are optional and an absent `data` means the
 * breadcrumb carried none — Sentry renders the two differently. */
function redactStringValues(
  values: Record<string, string | number | boolean> | undefined,
): Record<string, string | number | boolean> | undefined {
  if (!values) return undefined;
  // SAFETY: `redactSecrets` walks a value and returns the same structure with
  // its strings replaced, so a flat string map comes back as a flat string
  // map — the declared type is preserved, not widened.
  return redactSecrets(values) as Record<string, string | number | boolean>;
}

/** The same pass for the tag map, which is strings only.
 *
 * Separate from the breadcrumb pass rather than one function over a union, so
 * each keeps the exact type its caller declares: a tag map that could come
 * back holding numbers would no longer be a tag map. */
function redactTagValues(
  values: Record<string, string> | undefined,
): Record<string, string> | undefined {
  if (!values) return undefined;
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(values)) out[key] = redactSecretsInText(value);
  return out;
}

/** Rewrite a captured error's own text in place, keeping its frames.
 *
 * The MESSAGE is the obvious half.  The STACK HEADER is the half that is easy
 * to miss: V8 formats `<name>: <message>` when the stack is first read and
 * caches that string, so redacting only `error.message` leaves the original
 * text sitting in `error.stack` — which is the field Sentry's Issue view
 * actually shows.  The frames below the header are what an Issue is grouped
 * and read by, so they are left byte-for-byte alone and only the header is
 * rebuilt around the redacted message.
 *
 * In place rather than by constructing a new Error, because a new Error
 * starts a new stack and would replace the frames with this function's.
 * Never throws: a redaction that takes down the turn it was protecting is
 * worse than the capture it was protecting — the same reasoning as
 * `safeScrubHook` on the other side of the SDK. */
function redactErrorForSentry(error: Error): Error {
  try {
    const message = redactSecretsInText(error.message);
    if (message === error.message) return error;
    error.message = message;
    // `Error.stack` is `string | undefined` on V8, and a falsy check narrows
    // it to the string without a runtime type test.
    if (error.stack) {
      const newline = error.stack.indexOf("\n");
      const header = newline < 0 ? error.stack : error.stack.slice(0, newline);
      const frames = newline < 0 ? "" : error.stack.slice(newline);
      // A named Error's header is `Name: message`; an anonymous one is the
      // message alone, and an error carrying a custom name that its header
      // does not start with must not have the message spliced into the wrong
      // place.  Anything unrecognised keeps the redacted message on its own.
      const named = Boolean(error.name) && header.startsWith(`${error.name}:`);
      error.stack = `${named ? `${error.name}: ` : ""}${message}${frames}`;
    }
    return error;
  } catch {
    return error;
  }
}

/** The botfleet.* attributes one turn contributes to a span or a capture.
 * Every field is optional because a blank one is skipped outright: an
 * empty-string tag is worse than an absent one, since Sentry then groups
 * every unidentified turn under a single facet value. */
export type TurnIdentityAttributes = {
  "botfleet.bot.id"?: string;
  "botfleet.bot.name"?: string;
  "botfleet.instance.id"?: string;
  "botfleet.room.id"?: string;
  "botfleet.room.name"?: string;
};

/** Identity attributes plus `gen_ai.agent.name`, for the span shapes that
 * have no driver kind to fall back on. */
export type IdentifiedAgentAttributes = TurnIdentityAttributes & {
  "gen_ai.agent.name"?: string;
};

/** What a failed turn is tagged with in Sentry. */
export type TurnFailureTags = TurnIdentityAttributes & {
  "botfleet.provider": string;
  "botfleet.thread.id": string;
  "gen_ai.provider.name": string;
  "gen_ai.request.model"?: string;
  /** The completion's stop reason, so an Issue can be filtered by it. */
  "botfleet.stop_reason"?: string;
  /** "true" when the failure followed a setup runtime.error. */
  "botfleet.setup"?: string;
};

function identityAttributes(identity: TurnIdentity | null): TurnIdentityAttributes {
  const out: TurnIdentityAttributes = {};
  if (!identity) return out;
  const put = (key: keyof TurnIdentityAttributes, value: string | undefined) => {
    const text = clean(value);
    if (text) out[key] = text;
  };
  put("botfleet.bot.id", identity.botId);
  put("botfleet.bot.name", identity.botName);
  put("botfleet.instance.id", identity.instanceId);
  put("botfleet.room.id", identity.roomId);
  put("botfleet.room.name", identity.roomName);
  return out;
}

function identityWithAgentName(identity: TurnIdentity | null): IdentifiedAgentAttributes {
  const out: IdentifiedAgentAttributes = identityAttributes(identity);
  const botName = clean(identity?.botName);
  if (botName) out["gen_ai.agent.name"] = botName;
  return out;
}

function agentName(identity: TurnIdentity | null, fallback: string): string {
  return clean(identity?.botName) ?? fallback;
}

function turnKey(threadId: string, turnId?: string): string {
  return `${threadId}:${turnId ?? "_"}`;
}

/** The SDK's own start-span options, derived rather than imported:
 *  @sentry/node is loaded lazily through a createRequire in sentry.ts
 *  precisely so vitest never pays the Node SDK tax, and a top-level type
 *  import of it here would undo that arrangement's tidiness for one field. */
type SentryStartSpanOptions = Parameters<
  NonNullable<ReturnType<typeof getSentry>>["startInactiveSpan"]
>[0];

/** Only the scope fields a capture actually set, so an absent context stays
 * `undefined` rather than an empty object the SDK would merge. */
function captureScope(context: SentryCaptureContext | undefined): SentryCaptureContext | undefined {
  if (!context?.tags && !context?.fingerprint) return undefined;
  const scope: SentryCaptureContext = {};
  // Tags and fingerprints are built from bounded identity and stop-reason
  // values today, but a tag is a flat string map on a payload an operator
  // reads, and the whole point of doing this at the sink rather than only at
  // the two sites O2 named is that a future caller inherits the redaction
  // instead of having to remember it.
  if (context.tags) scope.tags = redactTagValues(context.tags);
  if (context.fingerprint) {
    scope.fingerprint = context.fingerprint.map((part) => sentryText(part, 200));
  }
  return scope;
}

/** Build the sink that talks to a Sentry client.
 *
 *  Exported and parameterised so the redaction below can be exercised against
 *  a recording double instead of the whole `./sentry.ts` module: a whole-module
 *  substitute is hoisted over every other test in a file that imports this
 *  one, and it would put a stub redactor under the real grouping logic.  The
 *  client is the only thing that varies, so it is the only thing injected. */
/** The client surface this sink uses, and no more.
 *
 *  Declared as the minimum this module actually calls rather than derived from
 *  the SDK's own type.  A `Pick<SentryNode, …>` demands a recording double
 *  implement every overload and every return contract of the real client, which
 *  is what makes people reach for a whole-module mock instead — and a
 *  whole-module mock is hoisted over every other test in a file that imports
 *  this one.  Method syntax, so the real client stays assignable to it.
 */
export interface SentryClientLike {
  setConversationId?: (id: string) => void;
  setUser(user: { id?: string; username?: string; email?: string } | null): void;
  startInactiveSpan(options: SentryStartSpanOptions): SpanLike;
  // `captureException` and `captureMessage` keep the SDK's own `unknown`
  // parameters: the exception really can be any value (a driver may hand the
  // sink a string or a plain object), and the capture context is a type this
  // file deliberately does not import, because @sentry/node is loaded lazily
  // through a createRequire in sentry.ts and a type import would undo that.
  // The redactors below are the boundary that turns either into something
  // safe to send, so a named type here would be narrower than the contract.
  // oxlint-disable-next-line anti-slop/no-unknown-parameters, anti-slop/no-unknown-returns
  captureException(error: unknown, hint?: unknown): unknown;
  // oxlint-disable-next-line anti-slop/no-unknown-parameters, anti-slop/no-unknown-returns
  captureMessage(message: string, context?: unknown): unknown;
  addBreadcrumb(crumb: {
    message?: string;
    category?: string;
    level?: string;
    data?: Record<string, string | number | boolean>;
  }): void;
}

export function createSentryAiSink(Sentry: SentryClientLike): SentryAiSink {
  return {
    setConversationId: (id) => {
      try {
        if (typeof Sentry.setConversationId === "function") {
          Sentry.setConversationId(id);
        }
      } catch {
        // Conversation tagging must never take down a turn.
      }
    },
    setUser: (user) => {
      Sentry.setUser(user);
    },
    startInactiveSpan: (opts) => {
      const spanOptions: SentryStartSpanOptions = {
        op: opts.op,
        name: opts.name,
        attributes: opts.attributes,
      };
      if (opts.parentSpan) {
        // SAFETY: the only SpanLike this sink is ever handed as a parent is
        // one it produced itself from Sentry.startInactiveSpan below — the
        // turn span, read back out of the `turns` map this same sink filled.
        // A test that swaps in a fake sink swaps in BOTH ends together.
        spanOptions.parentSpan = opts.parentSpan as SentryStartSpanOptions["parentSpan"];
      }
      const span = Sentry.startInactiveSpan(spanOptions);
      // SAFETY: Sentry v10 inactive spans expose setAttribute/end; setStatus is optional.
      return span as SpanLike;
    },
    captureException: (error, context) => {
      Sentry.captureException(redactErrorForSentry(error), captureScope(context));
      observability.noteCapture();
    },
    captureMessage: (message, context) => {
      Sentry.captureMessage(sentryText(message, 500), {
        ...captureScope(context),
        level: context?.level ?? "warning",
      });
      observability.noteCapture();
    },
    addBreadcrumb: (crumb) => {
      // Breadcrumbs are the weakest link in this file, and the reason is in
      // server/sentry.ts: the client registers `beforeSend`,
      // `beforeSendTransaction` and `beforeSendLog`, and NO `beforeBreadcrumb`
      // — so a breadcrumb attached to the scope reaches Sentry with whatever
      // text it was given, and the payload scrub never sees it.  Redacting
      // here, where the breadcrumb is built, is the only place left to do it.
      Sentry.addBreadcrumb({
        category: crumb.category,
        message: sentryText(crumb.message, 500),
        level: crumb.level ?? "info",
        data: redactStringValues(crumb.data),
      });
    },
  };
}

function liveSink(): SentryAiSink | null {
  if (!isSentryActive()) return null;
  const Sentry = getSentry();
  if (!Sentry) return null;
  return createSentryAiSink(Sentry);
}

/** `conversationId` is the per-TASK id (one invocation chain — see
 *  `taskConversationId`); `threadId` is the persistent room/thread the task
 *  ran on, used only to resolve identity for the Conversations User column.
 *  Kept as two separate arguments so a caller can never accidentally feed
 *  the thread id into `setConversationId`, which is the exact bug this
 *  split fixes: gen_ai.conversation.id must change every task, threadId
 *  never does. */
function applyConversation(
  sink: SentryAiSink,
  conversationId: string,
  threadId: string,
  identity?: TurnIdentity | null,
): void {
  try {
    sink.setConversationId?.(conversationId);
    if (!sink.setUser) return;
    const resolved = identity === undefined ? identityFor(threadId) : identity;
    const id = clean(resolved?.botId) ?? clean(resolved?.roomId) ?? threadId;
    const username = clean(resolved?.botName) ?? clean(resolved?.roomName);
    if (username) sink.setUser({ id, username });
    else sink.setUser({ id });
  } catch {
    /* conversation tagging must never take down a turn */
  }
}

/** The per-task conversation id: one value per agent invocation chain (one
 *  driver-generated turnId), never per persistent room/thread.  Sentry's
 *  Conversations view groups by `gen_ai.conversation.id`, and a threadId
 *  that lives for the bot's whole lifetime made every turn look like the
 *  same conversation — see the 2026-09-24 telemetry evaluation, "How it's
 *  working now" → "Data-quality gaps".  Falls back to the thread id only
 *  for the handful of infra events with no turn in flight (e.g. a
 *  synthetic runtime.error from the event-log writer). */
function taskConversationId(event: RuntimeEvent): string {
  return event.turnId ?? event.threadId;
}

/** The still-open `gen_ai.invoke_agent` span for a thread, so a span opened
 *  later in the same turn can be nested under it.
 *
 *  The lookup is by THREAD, not by turn key: a driver calls withChatSpan
 *  from inside its own round loop, where it knows the thread id it was
 *  handed and never the turn id observeRuntimeEvent keyed the span under.
 *  That is the same prefix scan `session.exited` already does.  A thread
 *  runs at most one turn at a time — every driver rejects a second
 *  concurrent sendTurn on a busy thread — so this matches at most one
 *  entry; taking the LAST match means that if a leak ever did leave an
 *  older turn open, the round is still nested under the newest one, which
 *  is the turn it actually belongs to. */
function openTurnSpan(threadId: string): SpanLike | undefined {
  const prefix = `${threadId}:`;
  let found: SpanLike | undefined;
  for (const [key, turn] of turns) {
    if (key.startsWith(prefix)) found = turn.span;
  }
  return found;
}

// Sentry's gen_ai.provider.name vocabulary, keyed by lowercased driver kind.
// A substring test used to answer "openai" for `openai-compat`, which put
// every OpenRouter and Groq span in the OpenAI provider bucket.
const GEN_AI_PROVIDERS = new Map<string, string>([
  ["codex", "openai"],
  ["openai", "openai"],
  ["openai-compat", "openai-compat"],
  ["claude", "anthropic"],
  ["claudeagent", "anthropic"],
  ["anthropic", "anthropic"],
  ["grok", "x_ai"],
  ["grokagent", "x_ai"],
  ["xai", "x_ai"],
  ["antigravity", "gcp.gemini"],
  ["antigravityagent", "gcp.gemini"],
  ["gemini", "gcp.gemini"],
  ["deepseek", "deepseek"],
  ["deepseekagent", "deepseek"],
  ["dsh", "deepseek"],
  ["dshagent", "deepseek"],
  ["kimi", "moonshot"],
  ["kimiagent", "moonshot"],
  ["cursor", "cursor"],
  ["cursoragent", "cursor"],
  ["minimax", "minimax"],
  ["minimaxagent", "minimax"],
  ["mcode", "minimax"],
  ["mcodeagent", "minimax"],
  ["boxagent", "box"],
  // The fleet's own provider token for the z.ai GLM Coding Plan engines
  // (server/telemetry.ts PROVIDER_BY_ENGINE reports "zcode" for both zcode
  // and zcodeAcp).  The headless kind has no row and keeps rendering its raw
  // kind, exactly as before.
  ["zcodeacp", "zcode"],
]);

/** Opt-in prompt/response capture for gen_ai spans.  Off by default:
 * `SENTRY_AI_PROMPT_CAPTURE=1` (also `true` / `yes` / `on`) stamps
 * `gen_ai.input.messages` / `gen_ai.output.messages` on chat and turn
 * spans.  Jay approved prompts; the flag keeps the default exactly as the
 * exclusion tests pin it until he turns it on.  Values are redacted, then
 * clipped, before they reach a span. */
export function isPromptCaptureEnabled(env: NodeJS.ProcessEnv = process.env): boolean {
  const raw = (env.SENTRY_AI_PROMPT_CAPTURE ?? "0").trim().toLowerCase();
  return raw === "1" || raw === "true" || raw === "yes" || raw === "on";
}

/** Clip an input/output message payload for a span attribute.  Sentry caps
 * span attribute strings well below what a full transcript costs, so this
 * stays a bounded prefix, never the whole turn. */
function clipSpanText(value: string, maxChars = 4000): string {
  return redactSecretsInText(value).slice(0, maxChars);
}

/** Map a BotFleet driver kind onto Sentry's provider vocabulary.  An engine
 * Sentry has no name for keeps its own kind rather than being folded into a
 * neighbour it does not belong to.
 *
 * `model` is the turn's model id when it is already known.  A multi-provider
 * engine (DSH serves both DeepSeek and MiniMax rows) reports its own driver
 * kind at turn.started, before any model is picked — the model wins once it
 * arrives, so a DSH turn running MiniMax-M3.1 reads `minimax`, not `deepseek`. */
export function genAiProvider(driverKind: string, model?: string | null): string {
  const fromModel = (model ?? "").trim().toLowerCase();
  if (fromModel.includes("minimax")) return "minimax";
  if (fromModel.includes("deepseek")) return "deepseek";
  const kind = (driverKind || "").trim().toLowerCase();
  return GEN_AI_PROVIDERS.get(kind) ?? (driverKind || "custom");
}

type StampedTurnCost = {
  cost?: number;
  source?: string;
};

function applyTurnCost(
  turn: AgentTurn,
  usage: { input?: number; output?: number; cachedInput?: number; cost?: number | null } | undefined,
  billingMode?: "actual" | "estimated",
): StampedTurnCost {
  const model = turn.model ?? turn.identity?.model;
  const reported = usage?.cost;
  const validReported = reported != null && Number.isFinite(reported) && reported >= 0;

  if (billingMode === "estimated" && validReported) {
    // A subscription-equivalent figure is an estimate, not a charge, so it
    // stays out of `gen_ai.usage.cost` for Claude / Codex / the rest of the
    // subscription fleet (Usage Monitor sums that attribute as spend) and
    // rides `botfleet.cost.estimated_usd`.  Catalog-priced MiniMax / mcode /
    // DeepSeek still need dollars on the Sentry facet — that is the gap
    // this fallback exists to close.
    turn.span.setAttribute("botfleet.cost.estimated_usd", reported);
    if (isCatalogPricedModel(model)) {
      turn.span.setAttribute("gen_ai.usage.cost", reported);
      turn.span.setAttribute("botfleet.cost.source", "catalog");
      return { cost: reported, source: "catalog" };
    }
    return { cost: reported, source: "estimated" };
  }

  if (validReported) {
    turn.span.setAttribute("gen_ai.usage.cost", reported);
    return { cost: reported };
  }

  const catalog = estimateCatalogCost(model, usage);
  if (catalog != null) {
    turn.span.setAttribute("gen_ai.usage.cost", catalog);
    turn.span.setAttribute("botfleet.cost.source", "catalog");
    return { cost: catalog, source: "catalog" };
  }
  return {};
}

/** Stop reasons that are never a crash on their own.  `host_control_policy`
 * is Antigravity refusing, fail-closed, to run a host-control turn under an
 * always-proceed tool policy — a verdict the person is shown, not a fault.
 * "timeout" is deliberately absent: see `modelTimeoutTurns`. */
const EXPECTED_TURN_STOPS = new Set(["auth_required", "cancelled", "interrupted", "host_control_policy"]);

/** Stop reasons a request-timeout turn can end with: the chat-completions
 * loop maps its `request_timeout` exit to "timeout", and "request_timeout"
 * is kept for a driver that reports the exit name itself. */
const MODEL_TIMEOUT_STOPS = new Set(["timeout", "request_timeout"]);

/** The leading words of `antigravityHostPolicyRefusal` in both of its
 * forms.  Matched as text rather than imported, so this module does not
 * pull the whole Antigravity driver in; sentry-ai.test.ts pins the match
 * against the function's real output. */
const ANTIGRAVITY_POLICY_REFUSAL = "Antigravity's tool execution policy";

/** A bounded failure class for a runtime.error, for the Issue fingerprint.
 * The retry classifier's reason when it recognizes the text, joined to the
 * message's shape with every variable part — numbers, ids, paths, quoted
 * values, URLs — folded to a placeholder, secrets redacted first.  Two
 * different failures keep two Issues; the same failure with a different
 * request id or duration stays one. */
export function classifyMessage(message: string): string {
  const { reason } = classifyError({ text: message });
  const template = scrubWebhookSecrets(redactSecretsInText(message))
    .toLowerCase()
    .replace(/[a-z][a-z0-9+.-]*:\/\/\S+/g, "<url>")
    .replace(/(["`])(?:(?!\1).){0,200}\1/g, "<q>")
    .replace(/(?:~|\.{1,2})?(?:\/[\w.@-]+){2,}/g, "<path>")
    .replace(/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b|\b[0-9a-f]{8,}\b/g, "<id>")
    .replace(/\d+(?:\.\d+)?/g, "<n>")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 120);
  return `${reason}: ${template || "empty"}`;
}

function endTurn(
  key: string,
  ok: boolean,
  usage?: { input?: number; output?: number; cachedInput?: number; cost?: number | null },
  billingMode?: "actual" | "estimated",
  expectedStop = false,
): void {
  const turn = turns.get(key);
  reportedProviderErrors.delete(key);
  if (!turn) return;
  for (const tool of turn.tools.values()) tool.end();
  turn.tools.clear();
  const durationMs = Math.max(0, Date.now() - turn.startedAt);
  turn.span.setAttribute("botfleet.turn.duration_ms", durationMs);
  if (usage?.input != null) turn.span.setAttribute("gen_ai.usage.input_tokens", usage.input);
  if (usage?.output != null) turn.span.setAttribute("gen_ai.usage.output_tokens", usage.output);
  if (usage?.cachedInput != null) turn.span.setAttribute("gen_ai.usage.input_tokens.cached", usage.cachedInput);
  const stamped = applyTurnCost(turn, usage, billingMode);
  if (isPromptCaptureEnabled()) {
    if (turn.inputText) turn.span.setAttribute("gen_ai.input.messages", clipSpanText(turn.inputText));
    if (turn.outputChunks.length > 0) {
      turn.span.setAttribute("gen_ai.output.messages", clipSpanText(turn.outputChunks.join("")));
    }
  }
  if (!ok && !expectedStop) turn.span.setStatus?.({ code: 2, message: "internal_error" });
  turn.span.end();
  const colon = key.lastIndexOf(":");
  const threadId = colon >= 0 ? key.slice(0, colon) : key;
  exportFleetTurn({
    conversationId: turn.conversationId,
    threadId,
    provider: turn.provider,
    model: turn.model,
    ok,
    durationMs,
    inputTokens: usage?.input,
    outputTokens: usage?.output,
    cachedInputTokens: usage?.cachedInput,
    cost: stamped.cost,
    costSource: stamped.source,
    toolNames: turn.toolNames,
    botId: turn.identity?.botId,
    botName: turn.identity?.botName,
  });
  turns.delete(key);
}

function failureTags(
  event: RuntimeEvent,
  provider: string,
  turn: AgentTurn | undefined,
  outcome: { stopReason?: string; setup?: boolean } = {},
): TurnFailureTags {
  const identity = turn?.identity ?? identityFor(event.threadId);
  const tags: TurnFailureTags = {
    "botfleet.provider": event.provider,
    "botfleet.thread.id": event.threadId,
    "gen_ai.provider.name": provider,
    ...identityAttributes(identity),
  };
  const model = clean(turn?.model) ?? clean(identity?.model);
  if (model) tags["gen_ai.request.model"] = model;
  if (outcome.stopReason) tags["botfleet.stop_reason"] = outcome.stopReason;
  if (outcome.setup) tags["botfleet.setup"] = "true";
  return tags;
}

/** Stamp the ACP prompt budget onto the open `gen_ai.invoke_agent` span.
 *  `before` is the composed prompt, `after` is what was sent, and `trimmed`
 *  is whether a volatile or history section was replaced.  No-op when the
 *  span was never opened.  Never throws: a telemetry failure must not fail
 *  the turn. */
export function annotatePromptBudget(
  threadId: string,
  turnId: string | undefined,
  stats: {
    before: { stable: number; volatile: number };
    after: { stable: number; volatile: number };
    trimmed: boolean;
  },
): void {
  try {
    const turn = turns.get(turnKey(threadId, turnId));
    if (!turn) return;
    const finite = (value: number) => (Number.isFinite(value) ? Math.max(0, Math.round(value)) : 0);
    turn.span.setAttribute("botfleet.prompt.stable_bytes_before", finite(stats.before.stable));
    turn.span.setAttribute("botfleet.prompt.volatile_bytes_before", finite(stats.before.volatile));
    turn.span.setAttribute("botfleet.prompt.stable_bytes_after", finite(stats.after.stable));
    turn.span.setAttribute("botfleet.prompt.volatile_bytes_after", finite(stats.after.volatile));
    turn.span.setAttribute("botfleet.prompt.trimmed", stats.trimmed);
  } catch {
    // The span is diagnostic.  A throw here would discard the turn the
    // budget was only trying to measure.
  }
}

/** Remember the prompt that was actually sent, for opt-in capture.
 *  No-op when the flag is off or the turn span was never opened. */
export function captureTurnPrompt(
  threadId: string,
  turnId: string | undefined,
  text: string | null | undefined,
): void {
  try {
    if (!isPromptCaptureEnabled()) return;
    const turn = turns.get(turnKey(threadId, turnId));
    if (!turn) return;
    const prompt = clean(text);
    if (prompt) turn.inputText = prompt;
  } catch {
    // Telemetry must never take down a turn.
  }
}

/** Flatten chat-completions messages for a span attribute.  Tool rows are
 *  dropped: they can carry paths, payloads, and credentials. */
export function formatGenAiMessages(
  messages: ReadonlyArray<{ role?: string; content?: string }>,
): string {
  const parts: string[] = [];
  for (const message of messages) {
    const role = message.role || "unknown";
    if (role === "tool") continue;
    const content = message.content;
    if (!content) continue;
    parts.push(`${role}: ${content}`);
  }
  return parts.join("\n\n");
}

/** Map a harness runtime event onto gen_ai spans.  No-op without a sink. */
export function observeRuntimeEvent(event: RuntimeEvent, sink: SentryAiSink | null = liveSink()): void {
  if (!sink) return;
  const key = turnKey(event.threadId, event.turnId);
  const eventIdentity = identityFor(event.threadId);
  const conversationId = taskConversationId(event);
  // The model hint comes from identity at turn.started (often unknown yet)
  // and from the event once a session names one — see session.started below.
  const provider = genAiProvider(event.provider, eventIdentity?.model);
  applyConversation(sink, conversationId, event.threadId, eventIdentity);

  switch (event.type) {
    case "turn.started": {
      reportedProviderErrors.delete(key);
      // A turn that never completed (a crashed driver) must not hand its
      // flags to the next turn on the same key.
      initTimeoutTurns.delete(key);
      modelTimeoutTurns.delete(key);
      setupErrorTurns.delete(key);
      const identity = eventIdentity;
      const named = agentName(identity, event.provider);
      const span = sink.startInactiveSpan({
        op: "gen_ai.invoke_agent",
        name: `invoke_agent ${named}`,
        attributes: {
          "gen_ai.operation.name": "invoke_agent",
          "gen_ai.agent.name": named,
          "gen_ai.provider.name": provider,
          "gen_ai.conversation.id": conversationId,
          "botfleet.room_id": event.threadId,
          "gen_ai.system": provider,
          ...identityAttributes(identity),
        },
      });
      const model = clean(identity?.model);
      if (model) span.setAttribute("gen_ai.request.model", model);
      turns.set(key, {
        span,
        provider,
        identity,
        model,
        tools: new Map(),
        startedAt: Date.now(),
        conversationId,
        toolNames: [],
        outputChunks: [],
      });
      break;
    }
    case "session.started": {
      const turn = turns.get(key);
      if (turn && event.model) {
        turn.model = event.model;
        turn.span.setAttribute("gen_ai.request.model", event.model);
        // A multi-provider engine names its driver kind at turn.started and
        // its model only now: correct the provider while the span is open.
        const corrected = genAiProvider(event.provider, event.model);
        if (corrected !== turn.provider) {
          turn.provider = corrected;
          turn.span.setAttribute("gen_ai.provider.name", corrected);
          turn.span.setAttribute("gen_ai.system", corrected);
          for (const tool of turn.tools.values()) tool.setAttribute("gen_ai.system", corrected);
        }
        for (const tool of turn.tools.values()) tool.setAttribute("gen_ai.request.model", event.model);
      }
      break;
    }
    case "session.exited": {
      // A session that dies mid-turn never sends turn.completed, so the
      // invoke_agent span would hang open until the process exits.
      const prefix = `${event.threadId}:`;
      for (const openKey of turns.keys()) {
        if (openKey.startsWith(prefix)) endTurn(openKey, false);
      }
      break;
    }
    case "item.started": {
      if (event.itemType !== "tool") break;
      const turn = turns.get(key);
      if (!turn) break;
      const toolName = (event.title ?? "tool").split(/\s/)[0] || "tool";
      const toolId = event.itemId ?? toolName;
      const toolModel = clean(turn.model) ?? clean(turn.identity?.model);
      const toolSpan = sink.startInactiveSpan({
        op: "gen_ai.execute_tool",
        name: `execute_tool ${toolName}`,
        attributes: {
          "gen_ai.operation.name": "execute_tool",
          "gen_ai.tool.name": toolName,
          "gen_ai.conversation.id": conversationId,
          "gen_ai.provider.name": turn.provider,
          "gen_ai.system": turn.provider,
          "botfleet.room_id": event.threadId,
          "gen_ai.agent.name": agentName(turn.identity, event.provider),
          ...identityAttributes(turn.identity),
        },
      });
      if (toolModel) toolSpan.setAttribute("gen_ai.request.model", toolModel);
      turn.tools.set(toolId, toolSpan);
      turn.toolNames.push(toolName);
      break;
    }
    case "item.completed": {
      if (event.itemType === "assistant_text") {
        if (isPromptCaptureEnabled()) {
          const turn = turns.get(key);
          const text = clean(event.text);
          if (turn && text) turn.outputChunks.push(text);
        }
        break;
      }
      if (event.itemType !== "tool") break;
      const turn = turns.get(key);
      if (!turn || !event.itemId) break;
      const toolSpan = turn.tools.get(event.itemId);
      if (!toolSpan) break;
      if (!event.ok) {
        toolSpan.setStatus?.({ code: 2, message: "internal_error" });
        // A failure's one-line detail is the whole reason the row is worth
        // reading.  Arguments stay off the wire; only the result line goes —
        // and it is real provider output (stdout/stderr/error text a driver
        // read back from the tool call).
        //
        // Every production driver has already redacted this in
        // `describeResult()`, before the 240-character clip that would have
        // cut a secret away from the closing marker its pattern needs.  This
        // pass is the belt to that braces: it costs one regex sweep over 240
        // characters, and it covers a `detail` that reached us some other way
        // — a driver that builds the string itself, a replayed event, a test.
        const detail = clean(event.detail);
        if (detail) toolSpan.setAttribute("gen_ai.tool.result.detail", redactSecretsInText(detail).slice(0, 200));
      }
      toolSpan.end();
      turn.tools.delete(event.itemId);
      break;
    }
    case "content.delta": {
      if (event.streamKind !== "assistant_text") break;
      if (!isPromptCaptureEnabled()) break;
      const turn = turns.get(key);
      if (!turn) break;
      const delta = event.delta;
      if (delta) turn.outputChunks.push(delta);
      break;
    }
    case "request.opened": {
      const turn = turns.get(key);
      if (!turn) break;
      const toolName = event.tool || "tool";
      const toolId = event.requestId ?? toolName;
      if (turn.tools.has(toolId)) break;
      const approvalModel = clean(turn.model) ?? clean(turn.identity?.model);
      const toolSpan = sink.startInactiveSpan({
        op: "gen_ai.execute_tool",
        name: `execute_tool ${toolName}`,
        attributes: {
          "gen_ai.operation.name": "execute_tool",
          "gen_ai.tool.name": toolName,
          "gen_ai.conversation.id": conversationId,
          "gen_ai.provider.name": turn.provider,
          "gen_ai.system": turn.provider,
          "botfleet.room_id": event.threadId,
          "gen_ai.agent.name": agentName(turn.identity, event.provider),
          ...identityAttributes(turn.identity),
        },
      });
      if (approvalModel) toolSpan.setAttribute("gen_ai.request.model", approvalModel);
      turn.tools.set(toolId, toolSpan);
      turn.toolNames.push(toolName);
      break;
    }
    case "request.resolved": {
      const turn = turns.get(key);
      if (!turn || !event.requestId) break;
      const toolSpan = turn.tools.get(event.requestId);
      if (!toolSpan) break;
      toolSpan.setAttribute("botfleet.approval.behavior", event.behavior);
      toolSpan.setAttribute("botfleet.approval.source", event.source);
      toolSpan.end();
      turn.tools.delete(event.requestId);
      break;
    }
    case "turn.retrying": {
      sink.addBreadcrumb?.({
        category: "botfleet.turn",
        message: `turn retrying: ${sentryText(event.reason, 200) || "unknown"}`,
        level: "warning",
        data: {
          attempt: event.attempt,
          delayMs: event.delayMs,
          provider: event.provider,
          threadId: event.threadId,
        },
      });
      break;
    }
    case "thread.token-usage.updated": {
      const turn = turns.get(key);
      if (!turn) break;
      turn.span.setAttribute("gen_ai.usage.input_tokens", event.input);
      // Optional: a driver that reports only a combined context-occupancy
      // figure (DSH's ACP `usage_update`) has no real output split to give —
      // see the `output?:` comment on RuntimeEvent's thread.token-usage.updated.
      if (event.output != null) turn.span.setAttribute("gen_ai.usage.output_tokens", event.output);
      if (event.cachedInput != null) {
        turn.span.setAttribute("gen_ai.usage.input_tokens.cached", event.cachedInput);
      }
      if (event.contextWindow != null) turn.span.setAttribute("gen_ai.request.context_window", event.contextWindow);
      break;
    }
    case "runtime.error": {
      // setup:true is "run grok login", not an unexpected crash.  BOTFLEET-A
      // was this message paged as an Issue while the CLI was signed in.
      // Expected operational conditions (session expired/could not resume, permission timeout,
      // provider timeout waiting for response) are recorded as warnings/breadcrumbs, not exceptions.
      const isExpectedNonCrash =
        event.setup ||
        event.message.includes("The saved ACP session could not be resumed") ||
        event.message.includes("nobody answered this permission request in time") ||
        event.message.includes("timeout waiting for response") ||
        event.message.includes("initialize timed out") ||
        event.message.includes("the model did not answer within") ||
        event.message.startsWith(ANTIGRAVITY_POLICY_REFUSAL) ||
        isMcodeLockContentionMessage(event.message);

      if (isExpectedNonCrash) {
        sink.addBreadcrumb?.({
          category: "botfleet.turn",
          message: sentryText(event.message, 500),
          level: "warning",
        });
        if (event.message.includes("initialize timed out")) initTimeoutTurns.add(key);
        if (event.message.includes("the model did not answer within")) modelTimeoutTurns.add(key);
        if (event.setup || event.permanent) setupErrorTurns.set(key, sentryText(event.message, 500));
        break;
      }
      const turn = turns.get(key);
      // EventBus reports canonical-log I/O separately from the provider
      // turn.  Capture that infrastructure failure, but do not let it consume
      // the provider turn's one-error boundary.
      const providerTurnFailure = event.raw?.source !== "botfleet.event-log";
      if (!providerTurnFailure || !reportedProviderErrors.has(key)) {
        sink.captureException(
          new Error(sentryText(event.message, 500)),
          {
            tags: failureTags(event, provider, turn),
            fingerprint: ["bot-runtime-error", event.provider, classifyMessage(event.message)],
          },
        );
        if (providerTurnFailure) reportedProviderErrors.add(key);
      }
      break;
    }
    case "turn.completed": {
      const runtimeErrorReported = reportedProviderErrors.has(key);
      // Redacted here, at the one definition, because this value reaches
      // Sentry twice — a breadcrumb and a captured Error — and a stop reason
      // is driver-reported free text, so it is a credential-shaped string
      // exactly as often as a runtime error message is.  `?? "unknown"`
      // survives: an empty stop reason is still "no reason", and the
      // membership tests below run against the same value either way.
      const stopReason = sentryText(event.stopReason, 200) || "unknown";
      const afterInitTimeout = initTimeoutTurns.delete(key);
      const afterModelTimeout = modelTimeoutTurns.delete(key);
      const setupMessage = setupErrorTurns.get(key);
      setupErrorTurns.delete(key);
      const expectedStop =
        !event.ok &&
        !runtimeErrorReported &&
        (EXPECTED_TURN_STOPS.has(stopReason) ||
          (afterInitTimeout && (stopReason === "rpc_error" || stopReason.startsWith("error:"))) ||
          (afterModelTimeout && MODEL_TIMEOUT_STOPS.has(stopReason)));
      if (!event.ok) {
        // A failed turn is the thing an operator wants an Issue for.  Most
        // drivers report the failure only here — they never emit
        // runtime.error — so without this a broken engine was invisible.
        // OpenAI-compatible, Grok, BoxAgent, and chat-completions drivers
        // report a user-initiated stop as "interrupted" rather than
        // "cancelled" — both are the expected, benign shape of a stop.
        // A model-request timeout ("the model did not answer within …",
        // then stopReason "timeout") and an ACP init timeout (then
        // rpc_error) were already breadcrumbed as expected operational
        // conditions, so their completions must not page an Issue either.
        if (expectedStop) {
          sink.addBreadcrumb?.({
            category: "botfleet.turn",
            message: `bot turn failed: ${stopReason}`,
            level: "warning",
            data: { provider: event.provider, threadId: event.threadId },
          });
        } else if (!runtimeErrorReported && setupMessage) {
          // The engine could not start for a reason the operator fixes
          // (install the CLI, sign in).  Report that reason, at warning
          // level, as one Issue per engine — not a reasonless crash.
          const turn = turns.get(key);
          const context: SentryMessageContext = {
            level: "warning",
            tags: failureTags(event, provider, turn, { stopReason, setup: true }),
            fingerprint: ["bot-setup", event.provider],
          };
          if (sink.captureMessage) sink.captureMessage(setupMessage, context);
          else sink.captureException(new Error(setupMessage), context);
        } else if (!runtimeErrorReported) {
          const turn = turns.get(key);
          sink.captureException(new Error(`bot turn failed: ${stopReason}`), {
            tags: failureTags(event, provider, turn, { stopReason }),
            fingerprint: ["bot-turn-failure", event.provider, stopReason],
          });
        }
      }
      endTurn(key, event.ok, { ...event.usage, cost: event.cost }, event.billingMode, expectedStop);
      break;
    }
    default:
      break;
  }
}

export function resetSentryAiForTests(): void {
  for (const turn of turns.values()) {
    for (const tool of turn.tools.values()) tool.end();
    turn.span.end();
  }
  turns.clear();
  reportedProviderErrors.clear();
  initTimeoutTurns.clear();
  setupErrorTurns.clear();
  modelTimeoutTurns.clear();
  identityResolver = null;
}

/** Record tool names from an API-backed driver that does not emit
 *  item.started/item.completed for its tool calls.
 *
 *  Do NOT call this from a driver whose tool calls already flow through
 *  item.started/item.completed (any driver running server/drivers/
 *  chat-completions/loop.ts, or any CLI/ACP driver) — those already become
 *  execute_tool spans generically, via observeRuntimeEvent, with a REAL
 *  outcome and REAL start/end timing.  Calling both for the same tool call
 *  produces two execute_tool spans instead of one. */
export function recordExecutedTools(
  conversationId: string,
  toolNames: string[],
  sink: SentryAiSink | null = liveSink(),
  /** The per-task id, when the caller has one (a turnId).  Defaults to
   *  `conversationId` — the thread — for a caller that does not, so this
   *  stays per-room rather than reporting nothing. */
  taskId: string = conversationId,
): void {
  if (!sink || toolNames.length === 0) return;
  applyConversation(sink, taskId, conversationId);
  const identity = identityFor(conversationId);
  const identityAttrs = identityWithAgentName(identity);
  const model = clean(identity?.model);
  const provider = model ? genAiProvider("custom", model) : undefined;
  for (const raw of toolNames) {
    const toolName = raw.trim() || "tool";
    const span = sink.startInactiveSpan({
      op: "gen_ai.execute_tool",
      name: `execute_tool ${toolName}`,
      attributes: {
        "gen_ai.operation.name": "execute_tool",
        "gen_ai.tool.name": toolName,
        "gen_ai.conversation.id": taskId,
        "botfleet.room_id": conversationId,
        ...identityAttrs,
      },
    });
    if (provider && provider !== "custom") {
      span.setAttribute("gen_ai.provider.name", provider);
      span.setAttribute("gen_ai.system", provider);
    }
    if (model) span.setAttribute("gen_ai.request.model", model);
    span.end();
  }
}

export type ChatSpanUsage = {
  input?: number;
  output?: number;
  cachedInput?: number;
};

export interface ChatSpanContext {
  recordUsage: (usage: ChatSpanUsage) => void;
  span: SpanLike;
}

/** Wrap one OpenAI-compatible chat completion.
 *
 *  Messages stay off the span unless `SENTRY_AI_PROMPT_CAPTURE` is on and
 *  the caller passed `input` (and/or the result carries `text`).
 *
 *  `conversationId` stays the THREAD id — `openTurnSpan` and `identityFor`
 *  both key off it, since that is what the harness's identity resolver and
 *  the `turns` map (keyed `threadId:turnId`) actually know about.  `taskId`
 *  is the per-task id (the driver's own turnId, when it has one in scope)
 *  and is what actually becomes `gen_ai.conversation.id`; a caller that
 *  omits it falls back to `conversationId`, so this stays per-room instead
 *  of reporting nothing. */
export async function withChatSpan<T extends { usage?: ChatSpanUsage | null; text?: string }>(
  opts: { model: string; conversationId: string; taskId?: string; provider?: string; input?: string },
  fn: (context: ChatSpanContext) => Promise<T>,
  sink: SentryAiSink | null = liveSink(),
): Promise<T> {
  const applyUsageToSpan = (spanTarget: SpanLike, u?: ChatSpanUsage | null) => {
    if (!u) return;
    if (u.input != null) spanTarget.setAttribute("gen_ai.usage.input_tokens", u.input);
    if (u.output != null) spanTarget.setAttribute("gen_ai.usage.output_tokens", u.output);
    if (u.cachedInput != null) spanTarget.setAttribute("gen_ai.usage.input_tokens.cached", u.cachedInput);
  };

  if (!sink) {
    const dummySpan: SpanLike = {
      setAttribute: () => {},
      end: () => {},
      setStatus: () => {},
    };
    return fn({ recordUsage: () => {}, span: dummySpan });
  }
  const provider = opts.provider ?? "openai";
  const taskId = opts.taskId ?? opts.conversationId;
  const identityAttrs = identityWithAgentName(identityFor(opts.conversationId));
  const span = sink.startInactiveSpan({
    op: "gen_ai.chat",
    name: `chat ${opts.model}`,
    // A real trace-tree child of the turn, not merely a sibling that shares
    // a gen_ai.conversation.id.  The turn's invoke_agent span is opened by
    // observeRuntimeEvent with startInactiveSpan and never entered as the
    // active span, so a span started here would otherwise attach to
    // whatever happened to be active — in a detached turn loop, nothing —
    // and Sentry's AI Agents view would show each round as its own root
    // rather than as a step inside the turn.  Undefined when this thread
    // has no open turn (generateText's title and summary rounds run
    // outside any turn at all), which leaves Sentry's own default parenting
    // in place instead of forcing a root.
    parentSpan: openTurnSpan(opts.conversationId),
    attributes: {
      "gen_ai.operation.name": "chat",
      "gen_ai.request.model": opts.model,
      "gen_ai.provider.name": provider,
      "gen_ai.system": provider,
      "gen_ai.conversation.id": taskId,
      "botfleet.room_id": opts.conversationId,
      ...identityAttrs,
    },
  });
  if (isPromptCaptureEnabled() && opts.input) {
    span.setAttribute("gen_ai.input.messages", clipSpanText(opts.input));
  }
  try {
    const result = await fn({
      recordUsage: (u) => applyUsageToSpan(span, u),
      span,
    });
    if (result?.usage) {
      applyUsageToSpan(span, result.usage);
    }
    if (isPromptCaptureEnabled()) {
      const text = result.text;
      if (text) span.setAttribute("gen_ai.output.messages", clipSpanText(text));
    }
    return result;
  } catch (error) {
    span.setStatus?.({ code: 2, message: "internal_error" });
    throw error;
  } finally {
    span.end();
  }
}
