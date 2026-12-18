import { describe, expect, it } from "vitest";
import {
  CONTEXT_POLICIES,
  CONTEXT_PRESETS,
  DEFAULT_CONTEXT_POLICY,
  DEFAULT_HYBRID_EXCHANGES,
  DEFAULT_HYBRID_WINDOW_SHARE,
} from "../shared/bot-profile.ts";
import { parseBotProfilePatch } from "./bot-profile.ts";
import { boundNativeTranscript, buildTurnContext, sliceTailExchanges } from "./turn-context.ts";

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
