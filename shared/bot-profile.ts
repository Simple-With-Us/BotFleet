/** Profile input limits shared by every web and server write surface. */
import { z } from "zod";

export const BOT_PROFILE_LIMITS = {
  name: 100,
  title: 200,
  description: 4000,
  voice: 200,
} as const;

/** Ceiling for per-bot HTTP tool-loop rounds (Designer 2026-09-25). */
export const MAX_TOOL_ROUNDS = 200;

/** Ceiling for a bot's replayed-history turn cap.  0 keeps none: every
 *  replayed turn is dropped and summarized. */
export const MAX_HISTORY_TURNS = 500;

/** Supported context compaction methods (BF-2444).
 *  - `hybrid`: keeps the last N complete exchanges verbatim and summarizes older history (default).
 *  - `summarize`: summarizes dropped history with the bot's model (falling back to extractive).
 *  - `cutoff`: drops older history past the budget without model summarization. */
export const CONTEXT_POLICIES = ["hybrid", "summarize", "cutoff"] as const;
export type ContextPolicy = (typeof CONTEXT_POLICIES)[number];
export const contextPolicySchema = z.enum(CONTEXT_POLICIES);
export const DEFAULT_CONTEXT_POLICY: ContextPolicy = "hybrid";

/** How a bot's context budget is measured (independent of retained history). */
export const CONTEXT_BUDGET_KINDS = ["off", "exchanges", "tokens"] as const;
export type ContextBudgetKind = (typeof CONTEXT_BUDGET_KINDS)[number];
export const contextBudgetKindSchema = z.enum(CONTEXT_BUDGET_KINDS);

/** Default verbatim exchange count for Hybrid presets (8 complete prompt/reply exchanges). */
export const DEFAULT_HYBRID_EXCHANGES = 8;

/** Target share of the model's context window for auto token-cap presets (~60%). */
export const DEFAULT_HYBRID_WINDOW_SHARE = 0.6;

/** Ceiling for token-based context budgets. */
export const MAX_CONTEXT_BUDGET_TOKENS = 10_000_000;
export const contextBudgetTokensSchema = z.number().int().min(1).max(MAX_CONTEXT_BUDGET_TOKENS);

/** Built-in 1-click context presets for bot settings UIs. */
export const CONTEXT_PRESETS = [
  { id: "off", label: "Off", kind: "off" as const, value: null, policy: "hybrid" as const },
  { id: "minimal", label: "Minimal (1)", kind: "exchanges" as const, value: 1, policy: "cutoff" as const },
  { id: "balanced", label: "Hybrid (8)", kind: "exchanges" as const, value: DEFAULT_HYBRID_EXCHANGES, policy: "hybrid" as const },
  { id: "deep", label: "Deep (25)", kind: "exchanges" as const, value: 25, policy: "hybrid" as const },
] as const;

/** The one history-turn-cap contract every surface shares: the bot API
 *  boundary (server/bot-profile.ts), the prompt-budget decoder
 *  (server/drivers/acp/prompt-budget.ts), the dispatch lanes
 *  (server/index.ts) and the web capability gates
 *  (src/lib/bot-settings-gates.ts).  A non-negative integer at most
 *  MAX_HISTORY_TURNS; anything else is ignored (treated as absent), never
 *  applied.  Declared once here so the TypeScript and runtime contracts
 *  cannot drift apart: derive the type with `MaxHistoryTurns`. */
export const maxHistoryTurnsSchema = z.number().int().min(0).max(MAX_HISTORY_TURNS);

/** A valid history-turn cap, as `maxHistoryTurnsSchema` accepts it. */
export type MaxHistoryTurns = z.infer<typeof maxHistoryTurnsSchema>;

/** The round budget an HTTP tool-loop turn gets when a bot sets none.
 *
 *  Twelve is the floor that keeps a runaway loop from burning a subscription,
 *  not a sensible budget for the work this fleet actually does: a compile
 *  gate, an incident investigation, or a multi-repo change routinely needs
 *  more than twelve model→tool hops, and these bots run unattended with
 *  auto-approve on, so a ceiling stops a half-finished change with nobody
 *  watching.  It stays deliberately low — a bot that loops should hit a wall
 *  — but it is no longer tight enough to end ordinary work.  Owners who want
 *  a different number set `maxToolRounds` per bot, up to MAX_TOOL_ROUNDS. */
export const DEFAULT_MAX_TOOL_ROUNDS = 40;

/** The owner-facing sentence for the Maximum Tool Rounds control, built from
 *  the constants instead of typed out.
 *
 *  This copy used to be a literal "Per turn.  Empty uses 12.  Cap is 200." in
 *  the desktop panel, the iOS profile view, AND the layout test that asserted
 *  the literal string — so the test pinned the wrong number and the three
 *  places agreed with each other while the bot was actually told a different
 *  budget than the one it was stopped at.  Deriving the sentence means the
 *  number a person reads is the number the loop enforces. */
export function toolRoundsCaption(): string {
  return `Per turn.  Empty uses ${DEFAULT_MAX_TOOL_ROUNDS}.  Cap is ${MAX_TOOL_ROUNDS}.`;
}

/** The owner-facing sentence for the Maximum History Turns control, built
 *  from the real cap. */
export function historyTurnsCaption(): string {
  // Rendered in HTML, where two typed spaces collapse:  the gap is U+00A0
  // plus a space, written as an escape so the source stays ASCII.
  return `Replayed turns kept per prompt.\u00A0 Empty keeps them all.\u00A0 Cap is ${MAX_HISTORY_TURNS}.`;
}

/** The budget a turn will actually run under, and whether the owner chose it.
 *
 *  Returns the effective number rather than `undefined` so callers stop
 *  re-deriving "12 because nothing said otherwise" in three separate places
 *  and disagreeing about it. */
/** Why the scheduler may not start a bot's work right now.
 *
 *  Only the values the loop actually branches on.  A value such as
 *  `"blocked"` (a breaker refusing work silently) was considered and
 *  rejected: the tick loop is `if (busy) continue; if (missing) failRun(...)`
 *  and then it dispatches, so any value that is not branched on
 *  reaches the dispatch attempt and is indistinguishable from `"ready"` at
 *  every call site.  Adding the value without a branch for it would have
 *  looked like a fix while changing nothing.  The loop must handle a new value
 *  explicitly (routines.ts `tick`) before it may be produced.
 *
 *  `"off"` is the one that has those branches: the bot's On/Off switch
 *  (shared/bot-power.ts).  Schedule ticks, webhook and resource enqueues and
 *  the queued-run loop all record a skipped receipt for it and never dispatch,
 *  and a queued run is settled, not left to wait for the bot to come back.
 *
 *  Declared once here rather than spelled out in `routines.ts`, `webhooks.ts`
 *  and `resource-triggers.ts`, where three independent copies of the union had
 *  already drifted apart once. */
export type BotDispatchState = "ready" | "busy" | "missing" | "off";

/** One reason a dispatch is being held, in words fit for a receipt.
 *
 *  `canStart` used to return a bare boolean, so a run that stayed queued for
 *  fifteen minutes gave nobody anything to read.  A reason is only useful if it
 *  names the ENGINE rather than the symptom, because the symptom ("waiting")
 *  is identical whether the CLI is missing, the account is capped, or the fleet
 *  is over its spend ceiling. */
export interface DispatchHold {
  reason: string;
  /** What the operator can do about it, when there is something. */
  hint?: string;
}

export function effectiveToolRounds(
  configured: number | undefined,
): { rounds: number; explicit: boolean } {
  if (typeof configured === "number" && Number.isInteger(configured) && configured >= 1 && configured <= MAX_TOOL_ROUNDS) {
    return { rounds: configured, explicit: true };
  }
  return { rounds: DEFAULT_MAX_TOOL_ROUNDS, explicit: false };
}

/** The one sentence that tells a model how many model→tool rounds it has.
 *
 *  A model that does not know its ceiling spends it badly — one call per
 *  round, no batching — and then discovers the limit on the last round, by
 *  which point the turn is already cut off mid-work.  Naming the number up
 *  front is what turns a hard stop into a plan: the model batches related
 *  calls into one round, reads before it writes, and finishes inside the
 *  budget instead of against it.
 *
 *  Lives beside `effectiveToolRounds` so the number in the prose and the
 *  number in the loop cannot drift apart. */
export function toolBudgetPrompt(budget: { rounds: number; explicit: boolean }): string {
  if (budget.rounds <= 1) return "";
  return (
    `\n\nThis turn has a budget of ${budget.rounds} model→tool rounds` +
    (budget.explicit ? " (set for this bot)." : " (the default for this bot).") +
    " Every round you call tools, you spend one. Batch related calls into a single" +
    " round, read before you write, and finish inside the budget — a turn that reaches" +
    " the limit stops with its remaining work undone and no one watching."
  );
}
