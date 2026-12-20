import { describe, expect, it } from "vitest";
import {
  CONTEXT_POLICIES,
  CONTEXT_PRESETS,
  DEFAULT_CONTEXT_POLICY,
  DEFAULT_HYBRID_EXCHANGES,
  DEFAULT_HYBRID_WINDOW_SHARE,
} from "../shared/bot-profile.ts";
import { parseBotProfilePatch } from "./bot-profile.ts";
import { buildExtractiveHistoryNote } from "./drivers/acp/prompt-budget.ts";
import {
  boundNativeTranscript,
  buildTurnContext,
  dropCoveredMessages,
  resolveBotCompactionSettings,
  sliceTailExchanges,
} from "./turn-context.ts";

describe("BF-2444 Hybrid Context Compaction", () => {
  it("exposes Hybrid default constants and presets", () => {
    expect(DEFAULT_CONTEXT_POLICY).toBe("hybrid");
    expect(DEFAULT_HYBRID_EXCHANGES).toBe(8);
    expect(DEFAULT_HYBRID_WINDOW_SHARE).toBe(0.6);
    expect(CONTEXT_POLICIES).toEqual(["hybrid", "summarize", "cutoff"]);
    expect(CONTEXT_PRESETS.some((p) => p.id === "balanced" && p.policy === "hybrid")).toBe(true);
  });

  it("parses contextPolicy, contextBudgetKind, and contextBudgetValue in parseBotProfilePatch", () => {
    const ok = parseBotProfilePatch(
      { contextPolicy: "summarize", contextBudgetKind: "exchanges", contextBudgetValue: 12 },
      true,
    );
    expect(ok).toEqual({
      ok: true,
      patch: { contextPolicy: "summarize", contextBudgetKind: "exchanges", contextBudgetValue: 12 },
    });

    const cleared = parseBotProfilePatch({ contextBudgetKind: "off", contextBudgetValue: null }, true);
    expect(cleared).toEqual({
      ok: true,
      patch: { contextBudgetKind: "off", contextBudgetValue: undefined },
    });

    const badPolicy = parseBotProfilePatch({ contextPolicy: "bogus" }, true);
    expect(badPolicy.ok).toBe(false);
  });

  it("sliceTailExchanges keeps complete prompt/reply exchanges without splitting pairs", () => {
    const transcript = [
      { role: "user" as const, text: "u1" },
      { role: "assistant" as const, text: "a1" },
      { role: "user" as const, text: "u2" },
      { role: "assistant" as const, text: "a2" },
      { role: "user" as const, text: "u3" },
      { role: "assistant" as const, text: "a3" },
    ];
    const { kept, dropped } = sliceTailExchanges(transcript, 2);
    expect(kept).toEqual([
      { role: "user", text: "u2" },
      { role: "assistant", text: "a2" },
      { role: "user", text: "u3" },
      { role: "assistant", text: "a3" },
    ]);
    expect(dropped).toEqual([
      { role: "user", text: "u1" },
      { role: "assistant", text: "a1" },
    ]);
  });

  it("boundNativeTranscript respects keepExchanges without deleting history", () => {
    const transcript = [
      { role: "user" as const, text: "u1" },
      { role: "assistant" as const, text: "a1" },
      { role: "user" as const, text: "u2" },
      { role: "assistant" as const, text: "a2" },
    ];
    const bounded = boundNativeTranscript(transcript, { keepExchanges: 1 });
    expect(bounded.slice(-2)).toEqual([
      { role: "user", text: "u2" },
      { role: "assistant", text: "a2" },
    ]);
    expect(bounded[0]?.role).toBe("user");
  });

  it("buildTurnContext injects summaryNote for hybrid/summarize and omits it for cutoff", () => {
    const transcript = [
      { role: "user" as const, text: "u1" },
      { role: "assistant" as const, text: "a1" },
      { role: "user" as const, text: "u2" },
      { role: "assistant" as const, text: "a2" },
    ];
    const hybrid = buildTurnContext({
      text: "latest",
      transcript,
      rewound: true,
      fresh: false,
      replaysNatively: false,
      keepExchanges: 1,
      contextPolicy: "hybrid",
      summaryNote: "Summary of archived-topic",
    });
    expect(hybrid.turnText).toContain("Summary of archived-topic");
    expect(hybrid.turnText).toContain("u2");
    expect(hybrid.turnText).not.toContain("u1");

    const cutoff = buildTurnContext({
      text: "latest",
      transcript,
      rewound: true,
      fresh: false,
      replaysNatively: false,
      keepExchanges: 1,
      contextPolicy: "cutoff",
      summaryNote: "Summary of archived-topic",
    });
    expect(cutoff.turnText).not.toContain("Summary of archived-topic");
    expect(cutoff.turnText).toContain("u2");
  });

  it("marks history the summary does not cover when more was dropped than the summary holds", () => {
    const transcript = [
      { role: "user" as const, text: "u1" },
      { role: "assistant" as const, text: "a1" },
      { role: "user" as const, text: "u2" },
      { role: "assistant" as const, text: "a2" },
      { role: "user" as const, text: "u3" },
      { role: "assistant" as const, text: "a3" },
    ];
    const stale = buildTurnContext({
      text: "latest",
      transcript,
      rewound: true,
      fresh: false,
      replaysNatively: false,
      keepExchanges: 1,
      contextPolicy: "hybrid",
      summaryNote: "Summary of archived-topic",
      summaryCoveredMessages: 2,
    });
    expect(stale.turnText).toContain("Summary of archived-topic");
    expect(stale.turnText).toContain("[Earlier conversation omitted for length]");

    const covered = buildTurnContext({
      text: "latest",
      transcript,
      rewound: true,
      fresh: false,
      replaysNatively: false,
      keepExchanges: 1,
      contextPolicy: "hybrid",
      summaryNote: "Summary of archived-topic",
      summaryCoveredMessages: 4,
    });
    expect(covered.turnText).toContain("Summary of archived-topic");
    expect(covered.turnText).not.toContain("[Earlier conversation omitted for length]");

    const bounded = boundNativeTranscript(transcript, {
      keepExchanges: 1,
      summaryNote: "Summary of archived-topic",
      summaryCoveredMessages: 2,
    });
    expect(bounded[0]?.text).toContain("Summary of archived-topic");
    expect(bounded[0]?.text).toContain("[Earlier conversation omitted for length]");
  });
});

describe("BF-2444 manual compaction watermark (Hybrid + Off)", () => {
  // Ten short settled exchanges.  Each message's second line is a detail
  // token the extractive note never quotes (it keeps first lines only), so
  // a test can tell a verbatim replay from the note standing in for it.
  const tenExchanges = Array.from({ length: 10 }, (_, i) => {
    const n = String(i + 1).padStart(2, "0");
    return [
      { role: "user" as const, text: `question ${n}\ndetail-q${n}` },
      { role: "assistant" as const, text: `answer ${n}\ndetail-a${n}` },
    ];
  }).flat();

  it("resolves an Off budget to no exchange limit", () => {
    expect(resolveBotCompactionSettings({ contextPolicy: "hybrid", contextBudgetKind: "off" })).toEqual({
      contextPolicy: "hybrid",
      keepExchanges: undefined,
    });
    expect(resolveBotCompactionSettings({ contextBudgetKind: "exchanges", contextBudgetValue: 3 }).keepExchanges).toBe(3);
    expect(resolveBotCompactionSettings({ contextBudgetKind: "exchanges" }).keepExchanges).toBe(DEFAULT_HYBRID_EXCHANGES);
    expect(resolveBotCompactionSettings({ contextBudgetKind: "tokens", maxHistoryTurns: 7 }).keepExchanges).toBe(4);
    expect(resolveBotCompactionSettings({ maxHistoryTurns: 5 }).keepExchanges).toBe(3);
    expect(resolveBotCompactionSettings({}).keepExchanges).toBeUndefined();
    expect(resolveBotCompactionSettings({}).contextPolicy).toBe(DEFAULT_CONTEXT_POLICY);
  });

  it("dropCoveredMessages never splits an exchange", () => {
    const three = tenExchanges.slice(0, 6);
    expect(dropCoveredMessages(three, 4)).toEqual({ kept: three.slice(4), droppedCount: 4 });
    // A count landing mid-exchange backs off to that exchange's start.
    expect(dropCoveredMessages(three, 3)).toEqual({ kept: three.slice(2), droppedCount: 2 });
    expect(dropCoveredMessages(three, 0)).toEqual({ kept: three, droppedCount: 0 });
    expect(dropCoveredMessages(three, 99)).toEqual({ kept: [], droppedCount: 6 });
  });

  // The Compact Now endpoint's write, composed from the same pieces
  // applyBotCompaction uses:  resolve the bot's settings, fall back to the
  // hybrid default to construct the note, persist the watermark.
  function compactNow() {
    const { contextPolicy, keepExchanges } = resolveBotCompactionSettings({
      contextPolicy: "hybrid",
      contextBudgetKind: "off",
    });
    const keep = keepExchanges ?? DEFAULT_HYBRID_EXCHANGES;
    const { dropped } = sliceTailExchanges(tenExchanges, keep);
    return {
      contextPolicy,
      keepExchanges,
      summary:
        dropped.length === 0
          ? undefined
          : {
              text: buildExtractiveHistoryNote(
                dropped.map((m) => m.text),
                dropped.length,
              ),
              coveredMessages: dropped.length,
            },
    };
  }

  it("Compact Now under Off holds at the next constructed payload until Revert", () => {
    const { contextPolicy, keepExchanges, summary } = compactNow();
    // The endpoint reports success:  with ten exchanges and the default
    // eight kept, the note covers the oldest two exchanges.
    if (!summary) throw new Error("expected the manual compaction to persist a summary");
    expect(summary.coveredMessages).toBe(4);

    // The next dispatch, on a fresh engine, builds its payload from the
    // resolved settings — no exchange limit under Off — plus the persisted
    // summary:  exactly the inputs the dispatch site passes.
    const ctx = buildTurnContext({
      text: "latest",
      transcript: tenExchanges,
      rewound: false,
      fresh: true,
      replaysNatively: false,
      keepExchanges,
      contextPolicy,
      summaryNote: summary.text,
      summaryCoveredMessages: summary.coveredMessages,
    });
    expect(ctx.turnText).toContain("earlier turns omitted");
    // The covered exchanges are not replayed verbatim:  their detail
    // lines, which the note never quotes, are gone.
    expect(ctx.turnText).not.toContain("detail-q01");
    expect(ctx.turnText).not.toContain("detail-a01");
    expect(ctx.turnText).not.toContain("detail-q02");
    expect(ctx.turnText).not.toContain("detail-a02");
    // The kept tail is all there.
    expect(ctx.turnText).toContain("detail-q03");
    expect(ctx.turnText).toContain("detail-a10");

    // Same for a transcript-replay driver's history.
    const bounded = boundNativeTranscript(tenExchanges, {
      keepExchanges,
      policy: contextPolicy,
      summaryNote: summary.text,
      summaryCoveredMessages: summary.coveredMessages,
    });
    expect(bounded[0]?.text).toContain("earlier turns omitted");
    expect(bounded.some((m) => m.text.includes("detail-q01"))).toBe(false);
    expect(bounded.some((m) => m.text.includes("detail-a02"))).toBe(false);
    expect(bounded.some((m) => m.text.includes("detail-q03"))).toBe(true);
    expect(bounded).toHaveLength(17);

    // Revert (POST /compact/clear) drops the summary, and the same
    // dispatch inputs without it replay everything again.
    const reverted = buildTurnContext({
      text: "latest",
      transcript: tenExchanges,
      rewound: false,
      fresh: true,
      replaysNatively: false,
      keepExchanges,
      contextPolicy,
    });
    expect(reverted.turnText).toContain("detail-q01");
    expect(reverted.turnText).toContain("detail-a10");
    expect(reverted.turnText).not.toContain("earlier turns omitted");
  });

  it("the watermark holds even if the budget is loosened after compacting", () => {
    const { contextPolicy, summary } = compactNow();
    if (!summary) throw new Error("expected the manual compaction to persist a summary");
    const ctx = buildTurnContext({
      text: "latest",
      transcript: tenExchanges,
      rewound: false,
      fresh: true,
      replaysNatively: false,
      keepExchanges: 50,
      contextPolicy,
      summaryNote: summary.text,
      summaryCoveredMessages: summary.coveredMessages,
    });
    expect(ctx.turnText).not.toContain("detail-q01");
    expect(ctx.turnText).toContain("detail-q03");
  });
});
