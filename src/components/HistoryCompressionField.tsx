// The History Compression controls, on their own.
//
// Split out of SettingsPanel.tsx so it can be rendered in a test without
// mounting the store, the way MaxToolRoundsField is.  It takes its whole
// decision — visible, editable, and the line of copy — as a
// `HistorySummaryGate` prop, so nothing here re-derives whether this engine
// honors the settings.  That derivation lives in `@/lib/bot-settings-gates`
// and is tested there.
//
// The values are NOT hidden when the engine in force ignores them: the card
// renders read-only, with the reason, so settings saved while the bot was on
// an engine that budgets its prompt can still be seen and cleared.
import { cn } from "@/lib/cn";
import {
  CONTEXT_POLICIES,
  CONTEXT_PRESETS,
  DEFAULT_CONTEXT_POLICY,
  MAX_HISTORY_TURNS,
  type ContextBudgetKind,
  type ContextPolicy,
} from "../../shared/bot-profile";
import type { HistorySummaryGate } from "@/lib/bot-settings-gates";

const inputCls =
  "w-full rounded-lg border border-hairline/40 bg-inset px-3 py-2.5 text-[15px] text-ink placeholder:text-ink-secondary focus:outline-none focus:border-hairline";

const POLICY_LABELS = {
  hybrid: {
    title: "Hybrid",
    hint: "Keeps recent complete exchanges verbatim and summarizes older history.",
  },
  summarize: {
    title: "Summarize",
    hint: "Rolls dropped turns into a compact model summary.",
  },
  cutoff: {
    title: "Cutoff",
    hint: "Drops older turns past the budget without summarization.",
  },
} satisfies Record<ContextPolicy, { title: string; hint: string }>;

export function HistoryCompressionField({
  maxHistoryTurns,
  historySummaryModel,
  contextPolicy,
  contextBudgetKind,
  contextBudgetValue,
  contextSummary,
  pendingManualCompaction,
  busy,
  onMaxHistoryTurns,
  onHistorySummaryModel,
  onContextConfig,
  onCompactNow,
  onRevertCompaction,
  gate,
}: {
  maxHistoryTurns: number | null | undefined;
  historySummaryModel: boolean | undefined;
  contextPolicy?: ContextPolicy | null;
  contextBudgetKind?: ContextBudgetKind | null;
  contextBudgetValue?: number | null;
  contextSummary?: {
    text: string;
    coveredMessages: number;
    method: ContextPolicy;
    updatedAt: number;
    manual: boolean;
  } | null;
  pendingManualCompaction?: boolean;
  busy?: boolean;
  onMaxHistoryTurns: (next: number | null) => void;
  onHistorySummaryModel: (next: boolean) => void;
  onContextConfig?: (patch: {
    contextPolicy?: ContextPolicy;
    contextBudgetKind?: ContextBudgetKind;
    contextBudgetValue?: number | null;
    maxHistoryTurns?: number | null;
    historySummaryModel?: boolean;
  }) => void;
  onCompactNow?: () => void;
  onRevertCompaction?: () => void;
  gate: HistorySummaryGate;
}) {
  const effectivePolicy: ContextPolicy = contextPolicy ?? DEFAULT_CONTEXT_POLICY;
  const effectiveExchanges =
    contextBudgetKind === "exchanges" && contextBudgetValue != null
      ? contextBudgetValue
      : maxHistoryTurns;
  const shown = effectiveExchanges == null ? "" : String(effectiveExchanges);
  return (
    <div className="rounded-xl bg-card p-4">
      <div className="flex items-center justify-between gap-2">
        <div className="text-[15px] font-medium text-ink">Context &amp; Compaction</div>
        {onCompactNow && (
          <div className="flex items-center gap-2">
            {contextSummary && onRevertCompaction && (
              <button
                type="button"
                onClick={onRevertCompaction}
                className="rounded-md border border-hairline/40 px-2.5 py-1 text-[12px] text-ink-secondary hover:text-ink"
              >
                Revert
              </button>
            )}
            <button
              type="button"
              onClick={onCompactNow}
              disabled={!gate.editable || pendingManualCompaction === true}
              className="rounded-md bg-ink/10 px-2.5 py-1 text-[12px] font-medium text-ink hover:bg-ink/15 disabled:opacity-50"
            >
              {pendingManualCompaction ? "Compacting after turn…" : busy ? "Stage Compact Now" : "Compact Now"}
            </button>
          </div>
        )}
      </div>
      <div className="mt-0.5 text-[13px] text-ink-secondary">{gate.caption}</div>
      {gate.note && <div className="mt-2 text-[12.5px] text-ink-secondary">{gate.note}</div>}

      {onContextConfig && (
        <div className="mt-3 flex flex-wrap gap-1.5" role="group" aria-label="Context Presets">
          {CONTEXT_PRESETS.map((preset) => {
            const active =
              (preset.kind === "off" && (contextBudgetKind === "off" || (contextBudgetKind == null && effectiveExchanges == null))) ||
              (preset.kind === "exchanges" &&
                contextBudgetKind === "exchanges" &&
                effectiveExchanges === preset.value &&
                effectivePolicy === preset.policy);
            return (
              <button
                key={preset.id}
                type="button"
                disabled={!gate.editable}
                onClick={() =>
                  onContextConfig({
                    contextPolicy: preset.policy,
                    contextBudgetKind: preset.kind,
                    contextBudgetValue: preset.value,
                    maxHistoryTurns: preset.value == null ? null : preset.value * 2,
                    historySummaryModel: preset.policy !== "cutoff",
                  })
                }
                className={cn(
                  "rounded-md border px-2.5 py-1 text-[12px] font-medium transition-colors",
                  active
                    ? "border-accent bg-accent/15 text-ink"
                    : "border-hairline/40 text-ink-secondary hover:text-ink",
                )}
              >
                {preset.label}
              </button>
            );
          })}
        </div>
      )}

      {onContextConfig && (
        <div className="mt-3 flex overflow-hidden rounded-lg border border-hairline/40" role="group" aria-label="Compaction Method">
          {CONTEXT_POLICIES.map((method) => {
            const selected = effectivePolicy === method;
            return (
              <button
                key={method}
                type="button"
                disabled={!gate.editable}
                onClick={() =>
                  onContextConfig({
                    contextPolicy: method,
                    historySummaryModel: method !== "cutoff",
                  })
                }
                className={cn(
                  "flex-1 px-2.5 py-1.5 text-[12.5px] font-medium transition-colors",
                  selected ? "bg-ink text-card" : "text-ink-secondary hover:text-ink",
                )}
              >
                {POLICY_LABELS[method].title}
              </button>
            );
          })}
        </div>
      )}
      {onContextConfig && (
        <div className="mt-1.5 text-[12px] text-ink-secondary">{POLICY_LABELS[effectivePolicy].hint}</div>
      )}

      <div className="mt-3 flex items-center gap-3">
        <input
          type="text"
          inputMode="numeric"
          pattern="[0-9]*"
          maxLength={String(MAX_HISTORY_TURNS).length}
          aria-label="Maximum History Turns"
          placeholder="All"
          value={shown}
          disabled={!gate.editable}
          onChange={(event) => {
            const raw = event.target.value.trim();
            const revert = () => {
              event.target.value = shown;
            };
            if (raw === "") {
              if (effectiveExchanges != null || maxHistoryTurns != null) {
                if (onContextConfig) {
                  onContextConfig({ contextBudgetKind: "off", contextBudgetValue: null, maxHistoryTurns: null });
                } else {
                  onMaxHistoryTurns(null);
                }
              } else {
                revert();
              }
              return;
            }
            if (!/^\d+$/.test(raw)) {
              revert();
              return;
            }
            const next = Number(raw);
            if (next < 0 || next > MAX_HISTORY_TURNS) {
              revert();
              return;
            }
            if (next === effectiveExchanges) {
              revert();
              return;
            }
            if (onContextConfig) {
              onContextConfig({
                contextBudgetKind: "exchanges",
                contextBudgetValue: next,
                maxHistoryTurns: next * 2,
              });
            } else {
              onMaxHistoryTurns(next);
            }
          }}
          className={cn(inputCls, "w-28 tabular-nums", !gate.editable && "opacity-60")}
        />
        <span className="text-[12.5px] text-ink-secondary">
          Complete prompt/reply exchanges kept verbatim (retained history is never deleted).
        </span>
      </div>

      <label className={cn("mt-4 flex items-start gap-2.5", !gate.editable && "opacity-60")}>
        <input
          type="checkbox"
          aria-label="Model-Written Summary"
          checked={historySummaryModel === true}
          disabled={!gate.editable}
          onChange={(event) => onHistorySummaryModel(event.target.checked)}
          className="mt-0.5"
        />
        <span>
          <span className="text-[13px] font-medium text-ink">Model-Written Summary</span>
          <span className="mt-0.5 block text-[12.5px] text-ink-secondary">
            When older turns are dropped, the bot&apos;s model writes a short brief of them instead of one excerpt line
            each.{"\u00A0 "}The summary is cached and rolls forward as more turns drop, and falls back to excerpts if the
            model cannot write one.
          </span>
        </span>
      </label>

      {contextSummary && (
        <div className="mt-3 rounded-lg border border-hairline/30 bg-inset px-3 py-2 text-[12px] text-ink-secondary">
          Compacted {contextSummary.coveredMessages} earlier messages ({contextSummary.method}
          {contextSummary.manual ? ", manual" : ", auto"}) — reversible without losing history.
        </div>
      )}
    </div>
  );
}
