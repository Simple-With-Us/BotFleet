// Cursor Agent CLI harness support — Anysphere's `cursor-agent acp` over ACP
// stdio, billed on the Cursor subscription (`cursor-agent login`,
// CURSOR_API_KEY, or CURSOR_AUTH_TOKEN). The generic protocol runtime lives in
// acp/core.ts; this file is only the per-harness quirks.
//
// Verified against the public CLI contract (cursor.com/docs/cli/acp,
// …/reference/parameters): `cursor-agent acp` speaks JSON-RPC on stdio, advertises
// `cursor_login`, and takes `--force` / `--model` as global flags before the
// `acp` subcommand. `session/set_model` is attempted when the CLI supports it;
// a missing method falls back to the argv `--model` pin.
import type { ModelCatalog, ProviderErrorCode } from "../../contracts.ts";
import { execCli, isProbeTimeout } from "../../procs.ts";
import { createAcpDriver, type AcpSupport } from "./core.ts";

/** Translate an argv `--model` slug into the id this ACP session will accept.
 *
 * Cursor keeps two model namespaces and they do not match. `cursor-agent
 * models` and the `--model` flag speak flat slugs (`auto`, `gpt-5.3-codex`).
 * The ACP session advertises parameterised ids instead
 * (`default[]`, `gpt-5.3-codex[reasoning=medium,fast=false]`), and
 * `session/set_model` accepts *only* those. Sending the argv slug earns
 * `-32602 Invalid params` for every model, not merely unknown ones — which
 * read as "this account cannot use that model" and sent people to check their
 * subscription over a pure id-format mismatch.
 *
 * Matching walks from most to least specific, and `auto` is special-cased
 * because Cursor calls that entry `default[]` while naming it "Auto".
 *
 * Returns null when nothing matches, including when the agent advertised no
 * models at all. The caller then falls back to sending the slug unchanged,
 * which is what older CLIs that ignore the model list still expect.
 */
export function resolveCursorAcpModelId(
  available: Array<{ modelId?: string; name?: string }>,
  wanted: string,
): string | null {
  return matchCursorAcpModel(available, wanted)?.modelId ?? null;
}

const EFFORT_SLUG = /^(.+)-(minimal|low|medium|high|xhigh|max)$/;

/** The `[key=value,...]` parameters of an ACP id, keys and values lowercased. */
function cursorAcpParams(id: string): Map<string, string> {
  const params = new Map<string, string>();
  const body = /\[(.*)\]\s*$/.exec(id)?.[1] ?? "";
  for (const pair of body.split(",")) {
    const [key, value] = pair.split("=").map((part) => part?.trim().toLowerCase());
    if (key && value !== undefined) params.set(key, value);
  }
  return params;
}

/** resolveCursorAcpModelId plus whether the id is the variant the slug names.
 * `exact` is false only when an effort slug (`grok-4.7-medium-fast`) had to
 * settle for another variant of its base, because the session advertises one
 * variant per base and set_model refuses any other parameters. */
export function matchCursorAcpModel(
  available: Array<{ modelId?: string; name?: string }>,
  wanted: string,
): { modelId: string; exact: boolean } | null {
  const want = wanted.trim().toLowerCase();
  if (!want) return null;
  const ids = available.filter((m) => typeof m?.modelId === "string" && m.modelId);
  if (!ids.length) return null;
  const base = (id: string) => id.split("[")[0].trim().toLowerCase();
  const found = (modelId: string, exact = true) => ({ modelId, exact });

  const exact = ids.find((m) => m.modelId!.toLowerCase() === want);
  if (exact) return found(exact.modelId!);

  const isFast = (id: string) => cursorAcpParams(id).get("fast") === "true";
  const sameBase = ids.filter((m) => base(m.modelId!) === want);
  const nonFast = sameBase.find((m) => !isFast(m.modelId!));
  if (nonFast) return found(nonFast.modelId!);
  const onlyFast = sameBase[0];
  if (onlyFast) return found(onlyFast.modelId!, false);

  const fastSlug = want.endsWith("-fast");
  const stem = fastSlug ? want.slice(0, -"-fast".length) : want;
  if (fastSlug) {
    const fast = ids.find((m) => base(m.modelId!) === stem && isFast(m.modelId!));
    if (fast) return found(fast.modelId!);
  }

  const effortSlug = EFFORT_SLUG.exec(stem);
  if (effortSlug) {
    const [, effortBase, effort] = effortSlug;
    const effortOf = (id: string) => {
      const params = cursorAcpParams(id);
      return params.get("reasoning_effort") ?? params.get("effort") ?? params.get("reasoning");
    };
    const variants = ids.filter((m) => base(m.modelId!) === effortBase && (!fastSlug || isFast(m.modelId!)));
    const sameEffort = variants.find((m) => effortOf(m.modelId!) === effort && isFast(m.modelId!) === fastSlug);
    if (sameEffort) return found(sameEffort.modelId!);
    const closest = variants.find((m) => isFast(m.modelId!) === fastSlug) ?? variants[0];
    if (closest) return found(closest.modelId!, false);
  }

  const byName = ids.find((m) => (m.name ?? "").trim().toLowerCase() === want);
  if (byName) return found(byName.modelId!);

  if (want === "auto" || want === "default") {
    const dflt = ids.find((m) => base(m.modelId!) === "default");
    if (dflt) return found(dflt.modelId!);
  }
  return null;
}

export const STATIC_CURSOR_MODELS: ModelCatalog = {
  default: "composer-2.5",
  options: [
    { id: "auto", label: "Auto" },
    { id: "composer-2.5", label: "Composer 2.5" },
    { id: "composer-2.5-fast", label: "Composer 2.5 Fast" },
    { id: "gemini-4-neon-high", label: "Gemini 4 Neon High" },
    { id: "gemini-4-hydrogen-high", label: "Gemini 4 Hydrogen High" },
    { id: "gemini-4-carbon-high", label: "Gemini 4 Carbon High" },
    { id: "claude-opus-5-6-high", label: "Claude Opus 5.6 High" },
    { id: "claude-sonnet-5-6-high", label: "Claude Sonnet 5.6 High" },
    { id: "grok-4.7-high", label: "Grok 4.7 High" },
    { id: "gpt-6.3-astra-high", label: "GPT-6.3 Astra High" },
    { id: "gpt-6.2-sol-high", label: "GPT-6.2 Sol High" },
    { id: "gpt-6-luna-high", label: "GPT-6 Luna High" },
    { id: "muse-spark-1.3-high", label: "Muse Spark 1.3 High" },
  ],
};

const SLUG = /^[a-z0-9][a-z0-9._:+-]*$/i;
const EXEC_TIMEOUT_MS = 8_000;

const nonBlank = (value: string | undefined): boolean => Boolean(value?.trim());

function firstJsonValue(text: string): unknown {
  const trimmed = text.trim();
  if (!trimmed) return null;
  try {
    return JSON.parse(trimmed);
  } catch {
    // CLIs sometimes print a banner before the payload. Take the first
    // {...} or [...] span that parses, rather than requiring a clean stdout.
  }
  const start = trimmed.search(/[{[]/);
  if (start < 0) return null;
  for (let end = trimmed.length; end > start + 1; end--) {
    const slice = trimmed.slice(start, end).trim();
    if (!slice.endsWith("}") && !slice.endsWith("]")) continue;
    try {
      return JSON.parse(slice);
    } catch {
      // keep shrinking
    }
  }
  return null;
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
}

function labelFor(id: string, explicit?: string): string {
  if (explicit?.trim()) return explicit.trim();
  return id
    .split(/[-_./]+/g)
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ");
}

function pushModel(
  options: ModelCatalog["options"],
  seen: Set<string>,
  id: string,
  label?: string,
  custom = false,
): void {
  if (!SLUG.test(id) || seen.has(id)) return;
  seen.add(id);
  options.push({ id, label: labelFor(id, label), ...(custom ? { custom: true as const } : {}) });
}

/** Turn `cursor-agent models` JSON (or a close cousin) into a picker catalog.
 *  Unknown shapes return null so the caller can try text / keep the fallback. */
export function decodeCursorModelCatalog(payload: unknown): ModelCatalog | null {
  const records: unknown[] = Array.isArray(payload)
    ? payload
    : Array.isArray(asRecord(payload)?.models)
      ? (asRecord(payload)!.models as unknown[])
      : Array.isArray(asRecord(payload)?.data)
        ? (asRecord(payload)!.data as unknown[])
        : Array.isArray(asRecord(payload)?.modelIds)
          ? (asRecord(payload)!.modelIds as unknown[])
          : [];
  if (!records.length) return null;

  const options: ModelCatalog["options"] = [];
  const seen = new Set<string>();
  for (const row of records) {
    if (typeof row === "string") {
      pushModel(options, seen, row);
      continue;
    }
    const rec = asRecord(row);
    if (!rec) continue;
    const id = rec.id ?? rec.modelId ?? rec.slug ?? rec.name;
    if (typeof id !== "string") continue;
    const label =
      (typeof rec.label === "string" && rec.label) ||
      (typeof rec.displayName === "string" && rec.displayName) ||
      (typeof rec.name === "string" && rec.name !== id ? rec.name : undefined);
    pushModel(options, seen, id, label || undefined);
  }
  if (!options.length) return null;

  const defaultId =
    (typeof asRecord(payload)?.default === "string" && seen.has(asRecord(payload)!.default as string)
      ? (asRecord(payload)!.default as string)
      : undefined) ??
    (seen.has(STATIC_CURSOR_MODELS.default) ? STATIC_CURSOR_MODELS.default : options[0]!.id);

  // Keep the static cloud set at the front (stable picker rail) and append
  // live ids the static list does not already name.
  const merged: ModelCatalog["options"] = STATIC_CURSOR_MODELS.options.map((option) => ({ ...option }));
  const mergedSeen = new Set(merged.map((option) => option.id));
  for (const option of options) {
    if (mergedSeen.has(option.id)) continue;
    mergedSeen.add(option.id);
    merged.push(option);
  }
  return { default: defaultId, options: merged };
}

function stripModelMarkers(label: string): { label: string; isDefault: boolean; isCurrent: boolean } {
  let cleaned = label.trim();
  let isDefault = false;
  let isCurrent = false;
  const defaultMatch = cleaned.match(/\s*\(default\)\s*$/i);
  if (defaultMatch) {
    isDefault = true;
    cleaned = cleaned.slice(0, defaultMatch.index).trim();
  }
  const currentMatch = cleaned.match(/\s*\(current\)\s*$/i);
  if (currentMatch) {
    isCurrent = true;
    cleaned = cleaned.slice(0, currentMatch.index).trim();
  }
  return { label: cleaned, isDefault, isCurrent };
}

/** Parse plain `cursor-agent models` text: one slug per line, optional `id - label`
 *  columns, and `(default)` / `(current)` markers on the label. */
export function decodeCursorModelText(text: string): ModelCatalog | null {
  const options: ModelCatalog["options"] = [];
  const seen = new Set<string>();
  let markedDefault: string | undefined;
  let markedCurrent: string | undefined;
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#") || /^available\s+models?\b/i.test(line) || /^models?\b/i.test(line)) continue;
    const stripped = line.replace(/^[\s*•\-]+\s*/, "");
    const parts = stripped.split(/\s+[—–|:]\s+|\s+-\s+|\s{2,}/);
    const id = (parts[0] ?? "").trim();
    const rawLabel = parts.slice(1).join(" ").trim();
    const { label, isDefault, isCurrent } = stripModelMarkers(rawLabel);
    pushModel(options, seen, id, label || undefined);
    if (isDefault) markedDefault = id;
    if (isCurrent) markedCurrent = id;
  }
  if (!options.length) return null;
  const merged: ModelCatalog["options"] = STATIC_CURSOR_MODELS.options.map((option) => ({ ...option }));
  const mergedSeen = new Set(merged.map((option) => option.id));
  for (const option of options) {
    if (mergedSeen.has(option.id)) continue;
    mergedSeen.add(option.id);
    merged.push(option);
  }
  const defaultId =
    (markedDefault && seen.has(markedDefault) ? markedDefault : undefined) ??
    (markedCurrent && seen.has(markedCurrent) ? markedCurrent : undefined) ??
    (seen.has(STATIC_CURSOR_MODELS.default) ? STATIC_CURSOR_MODELS.default : options[0]!.id);
  return { default: defaultId, options: merged };
}

function truthyAuthFlag(value: unknown): boolean | null {
  if (value === true) return true;
  if (value === false) return false;
  if (typeof value === "string") {
    const normalized = value.trim().toLowerCase();
    if (["true", "authenticated", "logged_in", "logged-in", "yes"].includes(normalized)) return true;
    if (["false", "unauthenticated", "logged_out", "logged-out", "no"].includes(normalized)) return false;
  }
  return null;
}

/** Read `cursor-agent status --format json`.
 *  Returns null when the payload does not actually answer the question. */
export function decodeCursorAuthStatus(payload: unknown): boolean | null {
  const rec = asRecord(payload);
  if (!rec) return null;
  const auth = asRecord(rec.auth);
  const candidates = [
    rec.isAuthenticated,
    rec.authenticated,
    rec.loggedIn,
    rec.logged_in,
    auth?.isAuthenticated,
    auth?.authenticated,
    rec.status,
    auth?.status,
  ];
  for (const candidate of candidates) {
    const flag = truthyAuthFlag(candidate);
    if (flag !== null) return flag;
  }
  return null;
}

/** Parse the documented human-readable `cursor-agent status` fallback. */
export function decodeCursorAuthText(text: string): boolean | null {
  const normalized = text.trim().toLowerCase();
  if (!normalized) return null;
  if (/not (?:logged|signed) in|not authenticated|unauthenticated|logged out/.test(normalized)) return false;
  if (/login successful|logged in|signed in|authenticated/.test(normalized)) return true;
  return null;
}

function execText(
  run: typeof execCli,
  cli: string,
  args: string[],
  env: Record<string, string | undefined>,
): Promise<string | null> {
  return new Promise((resolve) => {
    run(cli, args, { timeout: EXEC_TIMEOUT_MS, env: env as NodeJS.ProcessEnv }, (err, stdout) => {
      if (err) return resolve(null);
      resolve(String(stdout ?? ""));
    });
  });
}

/** Like execText, but keeps what the CLI printed even when it exits
 * non-zero: a signed-out `cursor-agent status` may say so AND exit 1, and
 * that answer is as definitive as a zero exit.  Null only when there is
 * nothing to read (a timeout, a kill, a spawn failure).  `timedOut` says the
 * probe ran out of time, so text it printed before that (a warning, half a
 * document) is only an answer if it actually decodes. */
function execAnswer(
  run: typeof execCli,
  cli: string,
  args: string[],
  env: Record<string, string | undefined>,
): Promise<{ text: string; timedOut: boolean } | null> {
  return new Promise((resolve) => {
    run(cli, args, { timeout: EXEC_TIMEOUT_MS, env: env as NodeJS.ProcessEnv }, (err, stdout, stderr) => {
      const text = `${String(stdout ?? "")}\n${String(stderr ?? "")}`.trim();
      if (err && !text) return resolve(null);
      resolve({ text, timedOut: isProbeTimeout(err) });
    });
  });
}

const CURSOR_PROBE_TTL_MS = 5 * 60 * 1000;

interface CacheEntry<T> {
  expiresAt: number;
  result: Promise<T>;
}

const authProbeCache = new Map<string, CacheEntry<boolean | undefined>>();
const modelProbeCache = new Map<string, CacheEntry<ModelCatalog>>();

export function resetCursorCache() {
  authProbeCache.clear();
  modelProbeCache.clear();
}

function cursorProbeCacheKey(cli: string, env: Record<string, string | undefined>): string {
  return [
    cli,
    env.HOME ?? "",
    env.XDG_CONFIG_HOME ?? "",
    env.CURSOR_CONFIG_DIR ?? "",
    env.CURSOR_API_KEY ?? "",
    env.CURSOR_AUTH_TOKEN ?? "",
    env.FAKE_ACP_AUTH ?? "",
  ].join("::");
}

/** Whether cursor-agent is signed in: true, false, or undefined when neither
 * status probe gave a readable answer (both timed out on a busy Mac).  Only
 * a decoded answer is cached; an undetermined one is asked again next time
 * instead of reading as "signed out" for five minutes. */
export async function probeCursorAuth(
  cli: string,
  env: Record<string, string | undefined>,
  run: typeof execCli = execCli,
): Promise<boolean | undefined> {
  if (nonBlank(env.CURSOR_API_KEY) || nonBlank(env.CURSOR_AUTH_TOKEN)) return true;
  const cacheKey = cursorProbeCacheKey(cli, env);
  const cached = authProbeCache.get(cacheKey);
  if (cached && cached.expiresAt > Date.now()) return cached.result;

  const entry = {
    expiresAt: Number.POSITIVE_INFINITY,
    result: (async (): Promise<boolean | undefined> => {
      let answered = false;
      for (const args of [["status", "--format", "json"], ["status"]] as const) {
        const reply = await execAnswer(run, cli, [...args], env);
        if (reply == null) continue;
        const decoded = decodeCursorAuthStatus(firstJsonValue(reply.text)) ?? decodeCursorAuthText(reply.text);
        if (decoded !== null) return decoded;
        // Undecodable words from a probe that ran out of time are not an
        // answer either — only a CLI that finished and said something
        // neither decoder knows counts as one.
        if (!reply.timedOut) answered = true;
      }
      // The CLI answered but in words neither decoder knows: keep failing
      // closed, as before.  No answer at all is undetermined.
      return answered ? false : undefined;
    })().then(
      (res) => {
        if (res === undefined) {
          if (authProbeCache.get(cacheKey) === entry) authProbeCache.delete(cacheKey);
        } else entry.expiresAt = Date.now() + CURSOR_PROBE_TTL_MS;
        return res;
      },
      (err) => {
        authProbeCache.delete(cacheKey);
        throw err;
      },
    ),
  };
  authProbeCache.set(cacheKey, entry);
  return entry.result;
}

export async function fetchCursorModels(
  cli: string,
  env: Record<string, string | undefined>,
  run: typeof execCli = execCli,
): Promise<ModelCatalog> {
  const cacheKey = cursorProbeCacheKey(cli, env);
  const cached = modelProbeCache.get(cacheKey);
  if (cached && cached.expiresAt > Date.now()) return cached.result;

  const entry = {
    expiresAt: Number.POSITIVE_INFINITY,
    result: (async () => {
      // Live CLI prints plain text (`slug - Label`); `--format json` is not supported yet.
      for (const args of [["models"], ["--list-models"]] as const) {
        const stdout = await execText(run, cli, [...args], env);
        if (stdout == null) continue;
        const fromText = decodeCursorModelText(stdout);
        if (fromText) return fromText;
        const fromJson = decodeCursorModelCatalog(firstJsonValue(stdout));
        if (fromJson) return fromJson;
      }
      return STATIC_CURSOR_MODELS;
    })().then(
      (res) => {
        entry.expiresAt = Date.now() + CURSOR_PROBE_TTL_MS;
        return res;
      },
      (err) => {
        modelProbeCache.delete(cacheKey);
        throw err;
      },
    ),
  };
  modelProbeCache.set(cacheKey, entry);
  return entry.result;
}

export function classifyCursorError(error: unknown): ProviderErrorCode | undefined {
  const message = error instanceof Error ? error.message : String(error ?? "");
  const code = error && typeof error === "object" ? (error as { code?: unknown }).code : undefined;
  const blob = `${code ?? ""} ${message}`.toLowerCase();
  if (
    code === -32000 ||
    /unauthoriz|unauthenticated|not signed in|not logged in|invalid api key|invalid_credentials|authentication required/.test(
      blob,
    )
  ) {
    return "invalid_credentials";
  }
  if (/inactive subscription|subscription.*(expired|inactive)|upgrade your (plan|subscription)/.test(blob)) {
    return "inactive_subscription";
  }
  return undefined;
}

const support = (run: typeof execCli): AcpSupport => ({
  driverKind: "cursorAgent",
  displayName: "Cursor / Grok Build",
  models: STATIC_CURSOR_MODELS,
  // Cursor and other coding agents can both install a generic `agent` shim.
  // Cursor's compatibility alias is unambiguous and ships with the same CLI.
  defaultCli: "cursor-agent",
  nativeSource: "cursor.acp",
  loginNote: "Cursor CLI is not signed in — run `cursor-agent login` in a terminal, or set CURSOR_API_KEY",

  install: {
    command: {
      darwin: "curl https://cursor.com/install -fsS | bash",
      linux: "curl https://cursor.com/install -fsS | bash",
      win32: "irm 'https://cursor.com/install?win32=true' | iex",
    },
    docsUrl: "https://cursor.com/docs/cli/installation",
    signInCommand: "cursor-agent login",
  },

  // Global flags must precede `acp` (cursor.com/docs/cli/reference/parameters).
  // `--force` is the documented auto-approve switch (`--yolo` is an alias);
  // ACP sessions use session/set_model below; keep argv for older CLIs.
  spawnArgs: (config, turn) => [
    ...(config.fullAuto ? ["--force"] : []),
    ...(turn.model ? ["--model", turn.model] : []),
    "acp",
  ],
  credentialEnv: ["CURSOR_API_KEY", "CURSOR_AUTH_TOKEN"],

  resolveModels: (environment, config) => fetchCursorModels(config.cli || "cursor-agent", environment, run),

  // Prefer the advertised ACP method. An already-signed-in CLI should accept
  // cursor_login without a browser; a missing method rides the ambient login
  // (CURSOR_API_KEY / `cursor-agent login`) instead of failing the turn.
  pickAuthMethod: (methods, env) =>
    nonBlank(env.CURSOR_API_KEY) || nonBlank(env.CURSOR_AUTH_TOKEN)
      ? null
      : methods.some((m) => m.id === "cursor_login")
        ? "cursor_login"
        : null,
  authFailure: "continue",
  isAuthenticated: (env, config) => probeCursorAuth(config.cli || "cursor-agent", env, run),
  classifyError: classifyCursorError,

  async configureSession({ request, sessionId, turn, sessionModels, currentModelId, notice }) {
    if (!turn.model) return;
    const match = matchCursorAcpModel(sessionModels ?? [], turn.model);
    const modelId = match?.modelId ?? turn.model;
    try {
      await request("session/set_model", { sessionId, modelId });
      if (match && !match.exact) {
        notice?.(
          `Cursor offers ${modelId} rather than ${turn.model} in this session, so this conversation uses ${modelId}.`,
        );
      }
    } catch (e) {
      const err = e as Error & { code?: unknown };
      if (err.code === -32601) return;
      if (err.code === -32602) {
        const current = sessionModels?.find((m) => m.modelId === currentModelId);
        const running = current?.name ?? currentModelId;
        notice?.(
          `Cursor did not accept ${turn.model} in this session, so it runs ${running ?? "its default model"}. ` +
            "Choose another model for this bot to stop seeing this.",
        );
        return;
      }
      throw new Error(
        `Cursor rejected model "${turn.model}" (sent as "${modelId}") via session/set_model: ${err.message}. ` +
          `Check that \`cursor-agent\` is current and that this account can use that model.`,
      );
    }
  },

  buildPromptText: (turn) => (turn.system ? `${turn.system}\n\n${turn.text}` : turn.text),
});

export function createCursorAgentDriver(run: typeof execCli = execCli) {
  return createAcpDriver(support(run));
}

export const CursorAgentDriver = createCursorAgentDriver();
