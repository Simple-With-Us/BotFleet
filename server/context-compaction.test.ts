import { describe, expect, it } from "vitest";
import {
  CONTEXT_POLICIES,
  CONTEXT_PRESETS,
  DEFAULT_CONTEXT_POLICY,
  DEFAULT_HYBRID_EXCHANGES,
  DEFAULT_HYBRID_WINDOW_SHARE,
} from "../shared/bot-profile.ts";
import { parseBotProfilePatch } from "./bot-profile.ts";
import { applyAcpPromptBudget, buildExtractiveHistoryNote } from "./drivers/acp/prompt-budget.ts";
import {
  boundNativeTranscript,
  buildTurnContext,
  compactionCoverageFor,
  compactionTargetThreadId,
  consumeContextRebuild,
  contextRebuildOrigin,
  cursorWriteIsCurrent,
  dropCoveredMessages,
  engineIsFresh,
  OMITTED_HISTORY,
  pendingContextRebuild,
  planBotCompaction,
  requestContextRebuild,
  resolveBotCompactionSettings,
  sliceTailExchanges,
  validateCompactionCoverage,
  windowTailMessages,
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

  // The Compact Now endpoint's write:  planBotCompaction, the function
  // applyBotCompaction performs — the plan resolves the bot's settings,
  // falls back to the hybrid default to construct the note, and returns
  // the watermark the endpoint persists.
  function compactNow() {
    const settings = { contextPolicy: "hybrid" as const, contextBudgetKind: "off" as const };
    const { contextPolicy, keepExchanges } = resolveBotCompactionSettings(settings);
    const plan = planBotCompaction({
      bot: { ...settings, threadId: "thread-1" },
      manual: true,
      activeMessages: () =>
        tenExchanges.map((m, i) => ({ id: `m${i + 1}`, role: m.role, kind: "text" as const, text: m.text })),
      buildNote: buildExtractiveHistoryNote,
      now: 0,
    });
    return { contextPolicy, keepExchanges, summary: plan.summary };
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

describe("BF-2444 watermark provenance, windowing order, cutoff coverage (Codex seq 683)", () => {
  interface Msg {
    id: string;
    role: "user" | "assistant";
    kind: "text";
    text: string;
    command?: boolean;
  }

  const msg = (id: string, role: "user" | "assistant", text: string): Msg => ({ id, role, kind: "text", text });

  function exchanges(prefix: string, count: number, start = 1): Msg[] {
    const out: Msg[] = [];
    for (let i = start; i < start + count; i++) {
      const n = String(i).padStart(2, "0");
      out.push(msg(`${prefix}u${n}`, "user", `question ${prefix}${n}\ndetail-${prefix}q${n}`));
      out.push(msg(`${prefix}a${n}`, "assistant", `answer ${prefix}${n}\ndetail-${prefix}a${n}`));
    }
    return out;
  }

  interface PersistedSummary {
    threadId: string;
    text?: string;
    coveredMessages: number;
    coveredMessageIds?: string[];
    coveredPrefixHash?: string;
    method: string;
    manual: boolean;
  }

  // The Compact Now endpoint's write (applyBotCompaction):  the plan
  // production performs, over this suite's fixed conversation — resolve,
  // slice the settled path, build the note (hybrid/summarize only), and
  // persist coverage — ids + fingerprint of the dropped prefix — for
  // every policy.
  function endpointCompactNow(messages: Msg[], bot: Parameters<typeof resolveBotCompactionSettings>[0]) {
    const plan = planBotCompaction({
      bot: { ...bot, threadId: "thread-1" },
      manual: true,
      activeMessages: () => messages,
      buildNote: buildExtractiveHistoryNote,
      now: 0,
    });
    return { compacted: plan.compacted, summary: plan.summary };
  }

  // The dispatch's payload construction (sendTurn), composed the same
  // way:  validate the stored coverage against this replay's own
  // post-exclusion prefix, then feed the builders the FULL mapped path
  // with the 40-message window applied inside, after compaction.
  function dispatchPayload(
    messages: Msg[],
    bot: Parameters<typeof resolveBotCompactionSettings>[0],
    summary: PersistedSummary | undefined,
    opts?: { rewound?: boolean; excludeMessageIds?: string[] },
  ) {
    const skipTranscript = new Set<string>(["<the-new-user-message>", ...(opts?.excludeMessageIds ?? [])]);
    const mappedEntries = messages
      .filter((m) => m.kind === "text" && m.text && !m.command && !skipTranscript.has(m.id))
      .map((m) => ({ id: m.id, rawText: m.text, role: m.role, text: m.text }));
    const mappedTranscript = mappedEntries.map(({ role, text }) => ({ role, text }));
    const compaction = resolveBotCompactionSettings(bot);
    const activeSummaryCovered = summary
      ? validateCompactionCoverage(
          summary,
          mappedEntries.map(({ id, rawText }) => ({ id, text: rawText })),
        )
      : undefined;
    const activeSummaryNote = activeSummaryCovered !== undefined ? summary?.text : undefined;
    const ctx = buildTurnContext({
      text: "latest",
      transcript: mappedTranscript,
      rewound: opts?.rewound ?? false,
      fresh: true,
      replaysNatively: false,
      keepExchanges: compaction.keepExchanges,
      contextPolicy: compaction.contextPolicy,
      summaryNote: activeSummaryNote,
      summaryCoveredMessages: activeSummaryCovered,
      windowMessages: 40,
    });
    const bounded = boundNativeTranscript(mappedTranscript, {
      keepExchanges: compaction.keepExchanges,
      policy: compaction.contextPolicy,
      summaryNote: activeSummaryNote,
      summaryCoveredMessages: activeSummaryCovered,
      windowMessages: 40,
    });
    return { ctx, bounded };
  }

  it("validateCompactionCoverage binds the watermark to the exact covered prefix", () => {
    const path = exchanges("V", 6);
    const covered = path.slice(0, 4).map((m) => ({ id: m.id, text: m.text }));
    const coverage = compactionCoverageFor(covered);
    const replay = path.map((m) => ({ id: m.id, text: m.text }));

    // The same prefix, with later messages appended, validates.
    expect(validateCompactionCoverage(coverage, replay)).toBe(4);
    // A different branch diverging inside the covered prefix does not.
    const branched = [...path.slice(0, 2), ...exchanges("W", 4, 3)].map((m) => ({ id: m.id, text: m.text }));
    expect(validateCompactionCoverage(coverage, branched)).toBeUndefined();
    // An edit to a covered message (same id, new text) does not.
    const edited = replay.map((m, i) => (i === 1 ? { ...m, text: "rewritten" } : m));
    expect(validateCompactionCoverage(coverage, edited)).toBeUndefined();
    // A replay too short to hold the covered prefix does not.
    expect(validateCompactionCoverage(coverage, replay.slice(0, 3))).toBeUndefined();
    // A summary persisted before provenance was recorded is not applied.
    // SAFETY: the missing provenance fields are the case under test;  the call only reads the value.
    expect(validateCompactionCoverage({ coveredMessages: 4 } as never, replay)).toBeUndefined();
    expect(validateCompactionCoverage(undefined, replay)).toBeUndefined();
  });

  it("windowTailMessages keeps whole exchanges at the cut", () => {
    const five = exchanges("T", 2).concat([msg("Tu03", "user", "question T03\ndetail-Tq03")]);
    expect(windowTailMessages(five, 40)).toEqual({ kept: five, droppedCount: 0 });
    // A cut landing on a reply backs off so the reply keeps its prompt.
    const windowed = windowTailMessages(five, 2);
    expect(windowed.droppedCount).toBe(2);
    expect(windowed.kept.map((m) => m.text)).toEqual(five.slice(2).map((m) => m.text));
  });

  it("branch switch: the old branch's summary no longer replaces the new branch's exchanges", () => {
    const shared = exchanges("S", 1);
    const branchA = [...shared, ...exchanges("A", 9, 2)];
    const branchB = [...shared, ...exchanges("B", 9, 2)];
    const bot = { contextPolicy: "hybrid" as const, contextBudgetKind: "off" as const };

    const { compacted, summary } = endpointCompactNow(branchA, bot);
    expect(compacted).toBe(true);
    if (!summary) throw new Error("expected a persisted summary");
    expect(summary.coveredMessages).toBe(4);
    expect(summary.coveredMessageIds).toEqual(["Su01", "Sa01", "Au02", "Aa02"]);

    // Control — same-path replay:  the watermark holds, as before.
    const samePath = dispatchPayload(branchA, bot, summary);
    expect(samePath.ctx.turnText).toContain("question A02");
    expect(samePath.ctx.turnText).not.toContain("detail-Aq02");
    expect(samePath.ctx.turnText).toContain("detail-Aq03");

    // Branch switch (sets rewound):  A's coverage does not validate
    // against B's prefix, so neither the count nor the note is applied —
    // B's own second exchange replays verbatim, in both payload shapes.
    const switched = dispatchPayload(branchB, bot, summary, { rewound: true });
    expect(switched.ctx.turnText).toContain("detail-Bq02");
    expect(switched.ctx.turnText).toContain("detail-Ba02");
    expect(switched.ctx.turnText).not.toContain("question A02");
    expect(switched.bounded.some((m) => m.text.includes("detail-Bq02"))).toBe(true);
    expect(switched.bounded.some((m) => m.text.includes("question A02"))).toBe(false);
    expect(switched.bounded).toHaveLength(20);
  });

  it("a replay exclusion that removes a covered message invalidates the watermark", () => {
    const path = exchanges("X", 10);
    const bot = { contextPolicy: "hybrid" as const, contextBudgetKind: "off" as const };
    const { summary } = endpointCompactNow(path, bot);
    if (!summary) throw new Error("expected a persisted summary");

    const excluded = dispatchPayload(path, bot, summary, { excludeMessageIds: ["Xu02"] });
    // Xu02 is inside the covered prefix; with it excluded from replay the
    // prefix no longer matches, so the note and count stay unapplied and
    // the surviving covered messages replay verbatim.
    expect(excluded.ctx.turnText).toContain("detail-Xq01");
    expect(excluded.ctx.turnText).not.toContain("earlier turns omitted");
  });

  it("deep history: compaction is applied before the window, and the note survives it", () => {
    const thirty = exchanges("E", 30);
    const bot = { contextPolicy: "hybrid" as const, contextBudgetKind: "exchanges" as const, contextBudgetValue: 25 };

    const { compacted, summary } = endpointCompactNow(thirty, bot);
    expect(compacted).toBe(true);
    if (!summary) throw new Error("expected a persisted summary");
    expect(summary.coveredMessages).toBe(10);

    const { ctx, bounded } = dispatchPayload(thirty, bot, summary);
    // The payload still begins at exchange 11 — the window's job — but
    // the summary note is presented, paired with the omission marker for
    // the window-dropped exchanges the note does not cover.
    expect(ctx.turnText).toContain("10 earlier turns omitted");
    expect(ctx.turnText).toContain(OMITTED_HISTORY);
    expect(ctx.turnText).toContain("detail-Eq11");
    expect(ctx.turnText).not.toContain("detail-Eq10");
    expect(bounded[0]?.text).toContain("10 earlier turns omitted");
    expect(bounded[0]?.text).toContain(OMITTED_HISTORY);
    expect(bounded.some((m) => m.text.includes("detail-Eq11"))).toBe(true);
    expect(bounded.some((m) => m.text.includes("detail-Eq10"))).toBe(false);

    // The Off variant:  a covered count larger than the window offset is
    // floored against the full path, not the windowed remainder.
    const offBot = { contextPolicy: "hybrid" as const, contextBudgetKind: "off" as const };
    const off = endpointCompactNow(thirty, offBot);
    if (!off.summary) throw new Error("expected a persisted summary");
    expect(off.summary.coveredMessages).toBe(44);
    const offPayload = dispatchPayload(thirty, offBot, off.summary);
    expect(offPayload.ctx.turnText).toContain("44 earlier turns omitted");
    expect(offPayload.ctx.turnText).toContain("detail-Eq23");
    expect(offPayload.ctx.turnText).not.toContain("detail-Eq22");
  });

  it("cutoff + Off: coverage persists without a note, and replay honors it until Revert", () => {
    const ten = exchanges("C", 10);
    const bot = { contextPolicy: "cutoff" as const, contextBudgetKind: "off" as const };

    const before = dispatchPayload(ten, bot, undefined);
    const { compacted, summary } = endpointCompactNow(ten, bot);
    expect(compacted).toBe(true);
    if (!summary) throw new Error("cutoff compaction must persist coverage");
    expect(summary.text).toBeUndefined();
    expect(summary.coveredMessages).toBe(4);
    expect(summary.coveredMessageIds).toEqual(["Cu01", "Ca01", "Cu02", "Ca02"]);

    const after = dispatchPayload(ten, bot, summary);
    // The covered prefix is gone from both shapes, replaced by the
    // omission marker — cutoff presents no note text — so the payloads
    // differ from the pre-compaction ones the success report describes.
    expect(after.ctx.turnText).not.toBe(before.ctx.turnText);
    expect(after.ctx.turnText).toContain(OMITTED_HISTORY);
    expect(after.ctx.turnText).not.toContain("earlier turns omitted");
    expect(after.ctx.turnText).not.toContain("detail-Cq01");
    expect(after.ctx.turnText).not.toContain("detail-Cq02");
    expect(after.ctx.turnText).toContain("detail-Cq03");
    expect(after.bounded[0]).toEqual({ role: "user", text: OMITTED_HISTORY });
    expect(after.bounded.some((m) => m.text.includes("detail-Cq02"))).toBe(false);
    expect(after.bounded.some((m) => m.text.includes("detail-Cq03"))).toBe(true);
    expect(after.bounded).toHaveLength(17);

    // Revert clears the summary and full replay returns.
    const reverted = dispatchPayload(ten, bot, undefined);
    expect(reverted.ctx.turnText).toBe(before.ctx.turnText);
    expect(reverted.bounded).toEqual(before.bounded);
  });
});

describe("BF-2444 session rebuild, ACP note protection, byte-loss marker (Codex seq 684)", () => {
  interface Msg {
    id: string;
    role: "user" | "assistant";
    kind: "text";
    text: string;
    command?: boolean;
  }

  const msg = (id: string, role: "user" | "assistant", text: string): Msg => ({ id, role, kind: "text", text });

  function exchanges(prefix: string, count: number, start = 1): Msg[] {
    const out: Msg[] = [];
    for (let i = start; i < start + count; i++) {
      const n = String(i).padStart(2, "0");
      out.push(msg(`${prefix}u${n}`, "user", `question ${prefix}${n}\ndetail-${prefix}q${n}`));
      out.push(msg(`${prefix}a${n}`, "assistant", `answer ${prefix}${n}\ndetail-${prefix}a${n}`));
    }
    return out;
  }

  interface PersistedSummary {
    threadId: string;
    text?: string;
    coveredMessages: number;
    coveredMessageIds?: string[];
    coveredPrefixHash?: string;
    method: string;
    manual: boolean;
  }

  interface BotState {
    contextPolicy?: "hybrid" | "summarize" | "cutoff";
    contextBudgetKind?: "exchanges" | "tokens" | "off";
    contextBudgetValue?: number;
    contextSummary?: PersistedSummary;
    contextRebuilds?: Record<string, number>;
    contextRebuildSeq?: number;
    resumeCursors?: Record<string, string>;
  }

  // applyBotCompaction's writes, performing the plan production
  // computes: the summary lands, and Store.requestContextRebuild
  // records the rebuild the thread now owes and invalidates the cursors
  // its task already holds — a compaction taking effect leaves every
  // live session on the thread holding the pre-compaction history, and
  // none of them may be resumed under the new state.
  function endpointCompactNow(messages: Msg[], bot: BotState, task?: TaskState) {
    const plan = planBotCompaction({
      bot: { ...bot, threadId: "thread-1" },
      manual: true,
      activeMessages: () => messages,
      buildNote: buildExtractiveHistoryNote,
      now: 0,
    });
    if (!plan.compacted || !plan.summary) return { compacted: false };
    bot.contextSummary = plan.summary;
    requestContextRebuild(bot, "thread-1");
    if (task) task.resumeCursors = {};
    bot.resumeCursors = {};
    return { compacted: true };
  }

  // POST /compact/clear's writes: the summary goes, and — because a
  // summary was in effect — a rebuild is requested for its thread under
  // a fresh revision, invalidating the cursors its task holds, so the
  // restored history reaches the driver instead of the compacted
  // session resuming.
  function endpointRevert(bot: BotState, task?: TaskState) {
    const hadSummary = bot.contextSummary !== undefined;
    bot.contextSummary = undefined;
    if (hadSummary) {
      requestContextRebuild(bot, "thread-1");
      if (task) task.resumeCursors = {};
      bot.resumeCursors = {};
    }
  }

  interface TaskState {
    lastInstanceId?: string;
    resumeCursors: Record<string, string>;
  }

  // sendTurn's driver input, composed from production's pieces in
  // production's order: freshness from the task's cursor state, the
  // rebuild marker forcing one fresh replay, coverage validation, then
  // the cursor the driver is handed.
  function driverInputFor(messages: Msg[], bot: BotState, task: TaskState, instanceId = "inst-1") {
    const mappedEntries = messages
      .filter((m) => m.kind === "text" && m.text && !m.command)
      .map((m) => ({ id: m.id, rawText: m.text, role: m.role, text: m.text }));
    const mappedTranscript = mappedEntries.map(({ role, text }) => ({ role, text }));
    const rewound = false;
    const rebuildRevision = pendingContextRebuild(bot, "thread-1");
    const contextRebuild = rebuildRevision !== undefined;
    const fresh = engineIsFresh({
      instanceId,
      lastInstanceId: task.lastInstanceId,
      resumeCursors: task.resumeCursors,
      transcript: mappedTranscript,
    });
    const compaction = resolveBotCompactionSettings(bot);
    const summary = bot.contextSummary?.threadId === "thread-1" ? bot.contextSummary : undefined;
    const activeSummaryCovered = summary
      ? validateCompactionCoverage(
          summary,
          mappedEntries.map(({ id, rawText }) => ({ id, text: rawText })),
        )
      : undefined;
    const activeSummaryNote = activeSummaryCovered !== undefined ? summary?.text : undefined;
    const { turnText, resume } = buildTurnContext({
      text: "send",
      transcript: mappedTranscript,
      rewound,
      fresh: fresh || contextRebuild,
      replaysNatively: false,
      keepExchanges: compaction.keepExchanges,
      contextPolicy: compaction.contextPolicy,
      summaryNote: activeSummaryNote,
      summaryCoveredMessages: activeSummaryCovered,
      windowMessages: 40,
    });
    const bounded = boundNativeTranscript(mappedTranscript, {
      keepExchanges: compaction.keepExchanges,
      policy: compaction.contextPolicy,
      summaryNote: activeSummaryNote,
      summaryCoveredMessages: activeSummaryCovered,
      windowMessages: 40,
    });
    return { turnText, bounded, resume, resumeCursor: resume ? task.resumeCursors[instanceId] : undefined, rebuildRevision };
  }

  // The dispatched-turn bookkeeping, in production's shape: the spend
  // consumes exactly the rebuild revision the dispatch captured (a
  // newer request survives it), the dispatch stamps the task's last
  // instance, and a rebuilt session that reported its start stores the
  // fresh cursor it produced.  No cursor map is cleared here —
  // requesting the rebuild already invalidated the old cursors, and
  // the fresh cursor is the one the next turn must resume.
  function completeDispatch(
    bot: BotState,
    task: TaskState,
    rebuildRevision: number | undefined,
    instanceId = "inst-1",
    newCursor?: string,
  ) {
    if (rebuildRevision !== undefined) consumeContextRebuild(bot, "thread-1", rebuildRevision);
    task.lastInstanceId = instanceId;
    if (newCursor !== undefined) task.resumeCursors[instanceId] = newCursor;
  }

  it("Compact and Revert each rebuild the live session once, then it resumes", () => {
    const ten = exchanges("R", 10);
    const bot: BotState = { contextPolicy: "hybrid", contextBudgetKind: "off", resumeCursors: { "inst-1": "cursor-old" } };
    const task: TaskState = { lastInstanceId: "inst-1", resumeCursors: { "inst-1": "cursor-old" } };

    // Before any compaction the same-engine send resumes as always.
    const before = driverInputFor(ten, bot, task);
    expect(before.resume).toBe(true);
    expect(before.resumeCursor).toBe("cursor-old");
    expect(before.turnText).toBe("send");

    expect(endpointCompactNow(ten, bot, task).compacted).toBe(true);
    expect(bot.contextSummary?.coveredMessages).toBe(4);

    // The next send does NOT resume the stale session: no cursor, and
    // the replay it carries holds the note in place of the covered
    // exchanges, in both payload shapes.
    const rebuilt = driverInputFor(ten, bot, task);
    expect(rebuilt.resume).toBe(false);
    expect(rebuilt.resumeCursor).toBeUndefined();
    expect(rebuilt.turnText).toContain("earlier turns omitted");
    expect(rebuilt.turnText).not.toContain("detail-Rq01");
    expect(rebuilt.turnText).toContain("detail-Rq03");
    expect(rebuilt.bounded[0]?.text).toContain("earlier turns omitted");
    expect(rebuilt.bounded.some((m) => m.text.includes("detail-Rq01"))).toBe(false);

    // The rebuild is spent once: the following send resumes the NEW
    // session's cursor.
    completeDispatch(bot, task, rebuilt.rebuildRevision, "inst-1", "cursor-new");
    const resumed = driverInputFor(ten, bot, task);
    expect(resumed.resume).toBe(true);
    expect(resumed.resumeCursor).toBe("cursor-new");
    expect(resumed.turnText).toBe("send");

    // Revert restores the full history, and the live session — built
    // under the compaction — does not hold it: one more rebuild, whose
    // replay carries everything again.
    endpointRevert(bot, task);
    const restored = driverInputFor(ten, bot, task);
    expect(restored.resume).toBe(false);
    expect(restored.resumeCursor).toBeUndefined();
    expect(restored.turnText).toContain("detail-Rq01");
    expect(restored.turnText).toContain("detail-Ra10");
    expect(restored.turnText).not.toContain("earlier turns omitted");

    completeDispatch(bot, task, restored.rebuildRevision, "inst-1", "cursor-new");
    const afterRevert = driverInputFor(ten, bot, task);
    expect(afterRevert.resume).toBe(true);
    expect(afterRevert.resumeCursor).toBe("cursor-new");
  });

  // The ACP driver's two budget passes, composed exactly as core.ts
  // composes them: pass 1 collects dropped text, the driver builds its
  // own note from it, pass 2 substitutes that note for the same number
  // of dropped turns.
  function acpFinalPrompt(composed: string, maxHistoryTurns: number) {
    const planned = applyAcpPromptBudget({
      composed,
      userText: composed,
      budgetBytes: null,
      maxHistoryTurns,
      collectDroppedText: true,
    });
    if (!planned.trimmed || planned.dropped.historyTurns === 0) return planned.text;
    const note = buildExtractiveHistoryNote(planned.dropped.historyTexts ?? [], planned.dropped.historyTurns);
    return applyAcpPromptBudget({
      composed,
      userText: composed,
      budgetBytes: null,
      maxHistoryTurns,
      historySummary: { text: note, coversTurns: planned.dropped.historyTurns },
    }).text;
  }

  it("the saved note's excerpts survive both ACP budget passes in the final prompt", () => {
    const ten = exchanges("R", 10);
    const bot: BotState = { contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 };
    expect(endpointCompactNow(ten, bot).compacted).toBe(true);
    const summary = bot.contextSummary;
    if (!summary?.text) throw new Error("expected a persisted note");
    expect(summary.text).toContain("question R01");
    expect(summary.text).toContain("answer R02");

    // A fresh replay (the rebuild): the note plus the 16 kept messages.
    const transcript = ten.map((m) => ({ role: m.role, text: m.text }));
    const { turnText } = buildTurnContext({
      text: "send",
      transcript,
      rewound: false,
      fresh: true,
      replaysNatively: false,
      keepExchanges: 8,
      contextPolicy: "hybrid",
      summaryNote: summary.text,
      summaryCoveredMessages: summary.coveredMessages,
    });
    expect(turnText).toContain("question R01");

    // The dispatch converts Hybrid (8) into the ACP turn cap: 16 turns.
    // The note is not one of them — it rides outside the count — so the
    // final prompt still carries all four excerpts it saved.
    const finalPrompt = acpFinalPrompt(turnText, 16);
    expect(finalPrompt).toContain("question R01");
    expect(finalPrompt).toContain("answer R01");
    expect(finalPrompt).toContain("question R02");
    expect(finalPrompt).toContain("answer R02");
    expect(finalPrompt).toContain("question R03");
    expect(finalPrompt).toContain("detail-Ra10");
  });

  it("byte-limit loss beyond the note's coverage is marked in both builders", () => {
    const big = "x".repeat(70 * 1024);
    const early = exchanges("B", 2);
    const transcript: Array<{ role: "user" | "assistant"; text: string }> = [
      ...early.map((m) => ({ role: m.role, text: m.text })),
      { role: "user", text: big },
      { role: "assistant", text: big },
    ];
    const note = buildExtractiveHistoryNote(
      early.map((m) => m.text),
      early.length,
    );

    const ctx = buildTurnContext({
      text: "send",
      transcript,
      rewound: false,
      fresh: true,
      replaysNatively: false,
      keepExchanges: undefined,
      contextPolicy: "hybrid",
      summaryNote: note,
      summaryCoveredMessages: 4,
    });
    // The reply survives the 128 KiB cap; its prompt does not — and the
    // notice says so instead of presenting the note as full coverage.
    expect(ctx.turnText.split(big).length - 1).toBe(1);
    expect(ctx.turnText).toContain("earlier turns omitted");
    expect(ctx.turnText).toContain(OMITTED_HISTORY);

    const bounded = boundNativeTranscript(transcript, {
      keepExchanges: undefined,
      policy: "hybrid",
      summaryNote: note,
      summaryCoveredMessages: 4,
    });
    expect(bounded.filter((m) => m.text === big)).toHaveLength(1);
    expect(bounded[0]?.text).toContain("earlier turns omitted");
    expect(bounded[0]?.text).toContain(OMITTED_HISTORY);

    // Control: the same note with everything fitting keeps the note
    // alone — the marker appears only for loss beyond the coverage.
    const small: Array<{ role: "user" | "assistant"; text: string }> = [
      ...early.map((m) => ({ role: m.role, text: m.text })),
      { role: "user", text: "small question" },
      { role: "assistant", text: "small answer" },
    ];
    const fitsCtx = buildTurnContext({
      text: "send",
      transcript: small,
      rewound: false,
      fresh: true,
      replaysNatively: false,
      keepExchanges: undefined,
      contextPolicy: "hybrid",
      summaryNote: note,
      summaryCoveredMessages: 4,
    });
    expect(fitsCtx.turnText).toContain("earlier turns omitted");
    expect(fitsCtx.turnText).not.toContain(OMITTED_HISTORY);
    const fitsBounded = boundNativeTranscript(small, {
      keepExchanges: undefined,
      policy: "hybrid",
      summaryNote: note,
      summaryCoveredMessages: 4,
    });
    expect(fitsBounded[0]?.text).toContain("earlier turns omitted");
    expect(fitsBounded[0]?.text).not.toContain(OMITTED_HISTORY);
  });
});

describe("BF-2444 rebuild revisions and cursor invalidation (Codex seq 685)", () => {
  interface Msg {
    id: string;
    role: "user" | "assistant";
    kind: "text";
    text: string;
    command?: boolean;
  }

  const msg = (id: string, role: "user" | "assistant", text: string): Msg => ({ id, role, kind: "text", text });

  function exchanges(prefix: string, count: number): Msg[] {
    const out: Msg[] = [];
    for (let i = 1; i <= count; i++) {
      const n = String(i).padStart(2, "0");
      out.push(msg(`${prefix}u${n}`, "user", `question ${prefix}${n}\ndetail-${prefix}q${n}`));
      out.push(msg(`${prefix}a${n}`, "assistant", `answer ${prefix}${n}\ndetail-${prefix}a${n}`));
    }
    return out;
  }

  interface BotState {
    threadId: string;
    contextPolicy?: "hybrid" | "summarize" | "cutoff";
    contextBudgetKind?: "exchanges" | "tokens" | "off";
    contextBudgetValue?: number;
    contextSummary?: {
      threadId: string;
      text?: string;
      coveredMessages: number;
      coveredMessageIds?: string[];
      coveredPrefixHash?: string;
      method: string;
      manual: boolean;
    };
    contextRebuilds?: Record<string, number>;
    contextRebuildSeq?: number;
    resumeCursors: Record<string, string>;
  }

  interface TaskState {
    lastInstanceId?: string;
    resumeCursors: Record<string, string>;
  }

  // Store.requestContextRebuild, composed as production runs it: the
  // request records the thread's rebuild revision and invalidates the
  // cursors that thread's task already holds (all instances), plus the
  // bot's legacy mirror when the thread is the visible one.
  function requestRebuild(bot: BotState, task: TaskState, threadId: string) {
    requestContextRebuild(bot, threadId);
    task.resumeCursors = {};
    if (bot.threadId === threadId) bot.resumeCursors = {};
  }

  // applyBotCompaction's writes: the plan's summary, then the rebuild
  // request for the plan's target.
  function endpointCompactNow(messages: Msg[], bot: BotState, task: TaskState) {
    const plan = planBotCompaction({
      bot,
      manual: true,
      activeMessages: () => messages,
      buildNote: buildExtractiveHistoryNote,
      now: 0,
    });
    if (!plan.compacted || !plan.summary) return { compacted: false };
    bot.contextSummary = plan.summary;
    requestRebuild(bot, task, plan.targetThreadId);
    return { compacted: true };
  }

  // POST /compact/clear's writes: the summary goes, and the rebuild is
  // requested for the summary's OWN thread — which is not necessarily
  // the thread on screen when the route runs.
  function endpointRevert(bot: BotState, taskFor: (threadId: string) => TaskState) {
    const summaryThreadId = bot.contextSummary?.threadId;
    bot.contextSummary = undefined;
    if (summaryThreadId !== undefined) requestRebuild(bot, taskFor(summaryThreadId), summaryThreadId);
  }

  // sendTurn's driver input for the bot's visible thread: the pending
  // rebuild revision is captured with the input, freshness comes from
  // the task's cursor state, and the cursor handed over is the task's.
  function driverInputFor(messages: Msg[], bot: BotState, task: TaskState, instanceId = "inst-1") {
    const threadId = bot.threadId;
    const mappedEntries = messages
      .filter((m) => m.kind === "text" && m.text && !m.command)
      .map((m) => ({ id: m.id, rawText: m.text, role: m.role, text: m.text }));
    const mappedTranscript = mappedEntries.map(({ role, text }) => ({ role, text }));
    const rebuildRevision = pendingContextRebuild(bot, threadId);
    const contextRebuild = rebuildRevision !== undefined;
    const fresh = engineIsFresh({
      instanceId,
      lastInstanceId: task.lastInstanceId,
      resumeCursors: task.resumeCursors,
      transcript: mappedTranscript,
    });
    const compaction = resolveBotCompactionSettings(bot);
    const summary = bot.contextSummary?.threadId === threadId ? bot.contextSummary : undefined;
    const covered = summary
      ? validateCompactionCoverage(
          summary,
          mappedEntries.map(({ id, rawText }) => ({ id, text: rawText })),
        )
      : undefined;
    const { turnText, resume } = buildTurnContext({
      text: "send",
      transcript: mappedTranscript,
      rewound: false,
      fresh: fresh || contextRebuild,
      replaysNatively: false,
      keepExchanges: compaction.keepExchanges,
      contextPolicy: compaction.contextPolicy,
      summaryNote: covered !== undefined ? summary?.text : undefined,
      summaryCoveredMessages: covered,
      windowMessages: 40,
    });
    return { turnText, resume, resumeCursor: resume ? task.resumeCursors[instanceId] : undefined, rebuildRevision };
  }

  // The dispatched turn's bookkeeping: spend exactly the captured
  // revision, stamp the task's last instance, and store the fresh
  // cursor only when the rebuilt session actually reported its start.
  function completeDispatch(
    bot: BotState,
    task: TaskState,
    rebuildRevision: number | undefined,
    instanceId = "inst-1",
    newCursor?: string,
  ) {
    if (rebuildRevision !== undefined) consumeContextRebuild(bot, bot.threadId, rebuildRevision);
    task.lastInstanceId = instanceId;
    if (newCursor !== undefined) task.resumeCursors[instanceId] = newCursor;
  }

  const freshBot = (): BotState => ({
    threadId: "thread-1",
    contextPolicy: "hybrid",
    contextBudgetKind: "off",
    resumeCursors: { "inst-1": "cursor-old" },
  });

  it("a retry after a rebuild that never reported a session start cannot resume the old session", () => {
    const ten = exchanges("R", 10);
    const bot = freshBot();
    const task: TaskState = { lastInstanceId: "inst-1", resumeCursors: { "inst-1": "cursor-old" } };
    expect(endpointCompactNow(ten, bot, task).compacted).toBe(true);

    const rebuilt = driverInputFor(ten, bot, task);
    expect(rebuilt.resume).toBe(false);
    // The rebuild is accepted and spent, but no replacement
    // session.started arrives, so no fresh cursor is saved.
    completeDispatch(bot, task, rebuilt.rebuildRevision);

    const retry = driverInputFor(ten, bot, task);
    expect(retry.resume).toBe(false);
    expect(retry.resumeCursor).toBeUndefined();
  });

  it("a sibling engine cannot resume its pre-compaction session after the rebuild", () => {
    const ten = exchanges("S", 10);
    const bot = freshBot();
    bot.resumeCursors = { "inst-1": "cursor-a", "inst-2": "cursor-b" };
    // inst-2 ran the last pre-compaction turn.
    const task: TaskState = {
      lastInstanceId: "inst-2",
      resumeCursors: { "inst-1": "cursor-a", "inst-2": "cursor-b" },
    };
    expect(endpointCompactNow(ten, bot, task).compacted).toBe(true);

    // The rebuild turn goes to inst-1 and is spent; no session.started.
    const rebuilt = driverInputFor(ten, bot, task, "inst-1");
    expect(rebuilt.resume).toBe(false);
    completeDispatch(bot, task, rebuilt.rebuildRevision, "inst-1");

    // The sibling's cursor was invalidated with the request, so its
    // next send rebuilds too instead of resuming the compacted session.
    const sibling = driverInputFor(ten, bot, task, "inst-2");
    expect(sibling.resume).toBe(false);
    expect(sibling.resumeCursor).toBeUndefined();
  });

  it("a second Clear before replay preserves the rebuild the first one owed", () => {
    const ten = exchanges("D", 10);
    const bot = freshBot();
    const task: TaskState = { lastInstanceId: "inst-1", resumeCursors: { "inst-1": "cursor-old" } };
    expect(endpointCompactNow(ten, bot, task).compacted).toBe(true);
    const rebuilt = driverInputFor(ten, bot, task);
    completeDispatch(bot, task, rebuilt.rebuildRevision, "inst-1", "cursor-compacted");

    endpointRevert(bot, () => task);
    endpointRevert(bot, () => task);
    // The second Clear found no summary in effect and requested
    // nothing; the first Clear's rebuild is still owed, so the
    // restored history reaches the driver via a fresh replay.
    const after = driverInputFor(ten, bot, task);
    expect(after.resume).toBe(false);
    expect(after.resumeCursor).toBeUndefined();
    expect(after.turnText).toContain("detail-Dq01");
  });

  it("a Clear on thread B after compacting thread A preserves A's rebuild", () => {
    const tenA = exchanges("A", 10);
    const bot = freshBot();
    const taskA: TaskState = { lastInstanceId: "inst-1", resumeCursors: { "inst-1": "cursor-old-a" } };
    const taskB: TaskState = { lastInstanceId: "inst-1", resumeCursors: { "inst-1": "cursor-old-b" } };
    expect(endpointCompactNow(tenA, bot, taskA).compacted).toBe(true);
    const rebuilt = driverInputFor(tenA, bot, taskA);
    completeDispatch(bot, taskA, rebuilt.rebuildRevision, "inst-1", "cursor-compacted-a");

    // Switch to thread B and Clear there: the summary being reverted
    // is A's, so the rebuild is requested for A — B's own state and
    // cursors are untouched.
    bot.threadId = "thread-2";
    endpointRevert(bot, (threadId) => (threadId === "thread-1" ? taskA : taskB));
    expect(pendingContextRebuild(bot, "thread-2")).toBeUndefined();
    expect(taskB.resumeCursors).toEqual({ "inst-1": "cursor-old-b" });

    // Back on A, the send rebuilds instead of resuming the session
    // that was built under the compaction.
    bot.threadId = "thread-1";
    const back = driverInputFor(tenA, bot, taskA);
    expect(back.resume).toBe(false);
    expect(back.resumeCursor).toBeUndefined();
  });

  it("a late dispatch spends only its captured revision, and the spend keeps the rebuilt session's fresh cursor", () => {
    const ten = exchanges("L", 10);
    const bot = freshBot();
    const task: TaskState = { lastInstanceId: "inst-1", resumeCursors: { "inst-1": "cursor-old" } };
    expect(endpointCompactNow(ten, bot, task).compacted).toBe(true);

    // A dispatch captures revision 1 and starts its rebuild…
    const first = driverInputFor(ten, bot, task);
    expect(first.rebuildRevision).toBe(1);
    // …but a second compaction lands before the first dispatch's spend
    // runs, issuing revision 2.
    expect(endpointCompactNow(ten, bot, task).compacted).toBe(true);
    expect(pendingContextRebuild(bot, "thread-1")).toBe(2);

    // The late spend of revision 1 must not consume revision 2's
    // rebuild: the next send still rebuilds.
    completeDispatch(bot, task, first.rebuildRevision);
    const second = driverInputFor(ten, bot, task);
    expect(second.resume).toBe(false);
    expect(second.rebuildRevision).toBe(2);

    // That rebuild's session reports its start and saves a fresh
    // cursor; spending revision 2 leaves the fresh cursor standing,
    // and the following send resumes it.
    completeDispatch(bot, task, second.rebuildRevision, "inst-1", "cursor-new");
    expect(task.resumeCursors).toEqual({ "inst-1": "cursor-new" });
    const resumed = driverInputFor(ten, bot, task);
    expect(resumed.resume).toBe(true);
    expect(resumed.resumeCursor).toBe("cursor-new");
  });
});

describe("BF-2444 cursor-write origins, displaced summaries, empty-session invalidation (Codex seq 686)", () => {
  interface Msg {
    id: string;
    role: "user" | "assistant";
    kind: "text";
    text: string;
    command?: boolean;
  }

  const msg = (id: string, role: "user" | "assistant", text: string): Msg => ({ id, role, kind: "text", text });

  function exchanges(prefix: string, count: number): Msg[] {
    const out: Msg[] = [];
    for (let i = 1; i <= count; i++) {
      const n = String(i).padStart(2, "0");
      out.push(msg(`${prefix}u${n}`, "user", `question ${prefix}${n}\ndetail-${prefix}q${n}`));
      out.push(msg(`${prefix}a${n}`, "assistant", `answer ${prefix}${n}\ndetail-${prefix}a${n}`));
    }
    return out;
  }

  interface BotState {
    threadId: string;
    contextPolicy?: "hybrid" | "summarize" | "cutoff";
    contextBudgetKind?: "exchanges" | "tokens" | "off";
    contextBudgetValue?: number;
    contextSummary?: {
      threadId: string;
      text?: string;
      coveredMessages: number;
      coveredMessageIds?: string[];
      coveredPrefixHash?: string;
      method: string;
      manual: boolean;
    };
    contextRebuilds?: Record<string, number>;
    contextRebuildSeq?: number;
    resumeCursors: Record<string, string>;
  }

  interface TaskState {
    threadId: string;
    lastInstanceId?: string;
    resumeCursors: Record<string, string>;
  }

  // Store.requestContextRebuild, composed as production runs it.
  function requestRebuild(bot: BotState, task: TaskState, threadId: string) {
    requestContextRebuild(bot, threadId);
    task.resumeCursors = {};
    if (bot.threadId === threadId) bot.resumeCursors = {};
  }

  // applyBotCompaction's writes: the plan's summary lands for the
  // plan's target and its rebuild is requested — and so is the rebuild
  // of a DIFFERENT thread whose summary the write displaces, since that
  // thread's sessions were built under a watermark that no longer
  // exists.
  function endpointCompactNow(messages: Msg[], bot: BotState, taskFor: (threadId: string) => TaskState) {
    const plan = planBotCompaction({
      bot,
      manual: true,
      activeMessages: () => messages,
      buildNote: buildExtractiveHistoryNote,
      now: 0,
    });
    if (!plan.compacted || !plan.summary) return { compacted: false };
    bot.contextSummary = plan.summary;
    requestRebuild(bot, taskFor(plan.targetThreadId), plan.targetThreadId);
    if (plan.displacedSummaryThreadId !== undefined) {
      requestRebuild(bot, taskFor(plan.displacedSummaryThreadId), plan.displacedSummaryThreadId);
    }
    return { compacted: true };
  }

  // POST /compact/clear's writes, as in the seq 685 suite.
  function endpointRevert(bot: BotState, taskFor: (threadId: string) => TaskState) {
    const summaryThreadId = bot.contextSummary?.threadId;
    bot.contextSummary = undefined;
    if (summaryThreadId !== undefined) requestRebuild(bot, taskFor(summaryThreadId), summaryThreadId);
  }

  // sendTurn's driver input for a named thread, as in the seq 685
  // suite, plus the rebuild origin the dispatch claims with: the
  // bot's rebuild sequence as it stands when the turn is claimed.
  function driverInputFor(messages: Msg[], bot: BotState, task: TaskState, threadId: string, instanceId = "inst-1") {
    const mappedEntries = messages
      .filter((m) => m.kind === "text" && m.text && !m.command)
      .map((m) => ({ id: m.id, rawText: m.text, role: m.role, text: m.text }));
    const mappedTranscript = mappedEntries.map(({ role, text }) => ({ role, text }));
    const rebuildRevision = threadId === bot.threadId ? pendingContextRebuild(bot, threadId) : undefined;
    const contextRebuild = rebuildRevision !== undefined;
    const fresh = engineIsFresh({
      instanceId,
      lastInstanceId: task.lastInstanceId,
      resumeCursors: task.resumeCursors,
      transcript: mappedTranscript,
    });
    const compaction = resolveBotCompactionSettings(bot);
    const summary = bot.contextSummary?.threadId === threadId ? bot.contextSummary : undefined;
    const covered = summary
      ? validateCompactionCoverage(
          summary,
          mappedEntries.map(({ id, rawText }) => ({ id, text: rawText })),
        )
      : undefined;
    const { turnText, resume } = buildTurnContext({
      text: "send",
      transcript: mappedTranscript,
      rewound: false,
      fresh: fresh || contextRebuild,
      replaysNatively: false,
      keepExchanges: compaction.keepExchanges,
      contextPolicy: compaction.contextPolicy,
      summaryNote: covered !== undefined ? summary?.text : undefined,
      summaryCoveredMessages: covered,
      windowMessages: 40,
    });
    return {
      turnText,
      resume,
      resumeCursor: resume ? task.resumeCursors[instanceId] : undefined,
      rebuildRevision,
      originSeq: contextRebuildOrigin(bot),
    };
  }

  // Store.setResumeCursor with the origin the session.started event
  // names: a write whose originating turn predates the newest rebuild
  // request is refused, so a delayed start cannot resurrect a cursor
  // the request invalidated.
  function sessionStarted(
    bot: BotState,
    task: TaskState,
    instanceId: string,
    cursor: string,
    threadId: string,
    originSeq?: number,
  ) {
    if (originSeq !== undefined && !cursorWriteIsCurrent(bot, originSeq)) return;
    task.resumeCursors[instanceId] = cursor;
    if (bot.threadId === threadId) bot.resumeCursors[instanceId] = cursor;
  }

  // The session.invalidated handler's write: Store.clearResumeCursor
  // drops the cursor only while it still equals the named one.
  function sessionInvalidated(bot: BotState, task: TaskState, instanceId: string, cursor: string, threadId: string) {
    if (task.resumeCursors[instanceId] === cursor) delete task.resumeCursors[instanceId];
    if (bot.threadId === threadId && bot.resumeCursors[instanceId] === cursor) delete bot.resumeCursors[instanceId];
  }

  function completeDispatch(bot: BotState, task: TaskState, threadId: string, rebuildRevision: number | undefined, instanceId = "inst-1") {
    if (rebuildRevision !== undefined) consumeContextRebuild(bot, threadId, rebuildRevision);
    task.lastInstanceId = instanceId;
  }

  it("a delayed session.started after Clear does not resurrect the compacted session's cursor", () => {
    const ten = exchanges("L", 10);
    const task: TaskState = { threadId: "thread-1", resumeCursors: { "inst-1": "cursor-old" }, lastInstanceId: "inst-1" };
    const bot: BotState = {
      threadId: "thread-1",
      contextPolicy: "hybrid",
      contextBudgetKind: "off",
      resumeCursors: { "inst-1": "cursor-old" },
    };
    const taskFor = () => task;

    // Compact: revision 1, cursors wiped, summary persisted.
    expect(endpointCompactNow(ten, bot, taskFor).compacted).toBe(true);
    expect(task.resumeCursors).toEqual({});

    // The rebuild turn is claimed at origin 1; its session starts and
    // the write is current, so the rebuilt cursor stands.
    const d1 = driverInputFor(ten, bot, task, "thread-1");
    expect(d1.rebuildRevision).toBe(1);
    expect(d1.originSeq).toBe(1);
    sessionStarted(bot, task, "inst-1", "sess-compacted", "thread-1", d1.originSeq);
    completeDispatch(bot, task, "thread-1", d1.rebuildRevision);
    expect(task.resumeCursors).toEqual({ "inst-1": "sess-compacted" });

    // Clear: the summary goes, revision 2 is requested, cursors wiped.
    endpointRevert(bot, taskFor);
    expect(bot.contextSummary).toBeUndefined();
    expect(task.resumeCursors).toEqual({});

    // The compacted turn's DELAYED session.started arrives now, still
    // naming origin 1: a rebuild was requested after its turn was
    // claimed, so the write is refused — nothing is resurrected.
    sessionStarted(bot, task, "inst-1", "sess-compacted", "thread-1", d1.originSeq);
    expect(task.resumeCursors).toEqual({});
    expect(bot.resumeCursors).toEqual({});

    // The rebuild the Clear owed dispatches (origin 2) but the driver
    // starts no replacement session; the revision is spent.
    const d2 = driverInputFor(ten, bot, task, "thread-1");
    expect(d2.rebuildRevision).toBe(2);
    expect(d2.originSeq).toBe(2);
    completeDispatch(bot, task, "thread-1", d2.rebuildRevision);

    // The retry has nothing stale to resume: it replays the full
    // history the revert restored.
    const retry = driverInputFor(ten, bot, task, "thread-1");
    expect(retry.resume).toBe(false);
    expect(retry.resumeCursor).toBeUndefined();
    expect(retry.turnText).toContain("detail-Lq01");

    // And the guard is not a blanket refusal: the next session that
    // starts under the current origin writes its cursor normally.
    sessionStarted(bot, task, "inst-1", "sess-rebuilt", "thread-1", retry.originSeq);
    expect(task.resumeCursors).toEqual({ "inst-1": "sess-rebuilt" });
    const resumed = driverInputFor(ten, bot, task, "thread-1");
    expect(resumed.resume).toBe(true);
    expect(resumed.resumeCursor).toBe("sess-rebuilt");
  });

  it("compacting thread B invalidates the cursor thread A rebuilt under its displaced summary", () => {
    const msgsA = exchanges("A", 10);
    const msgsB = exchanges("B", 10);
    const taskA: TaskState = { threadId: "thread-A", resumeCursors: { "inst-1": "cursor-A-old" }, lastInstanceId: "inst-1" };
    const taskB: TaskState = { threadId: "thread-B", resumeCursors: { "inst-1": "cursor-B-old" }, lastInstanceId: "inst-1" };
    const taskFor = (threadId: string) => (threadId === "thread-A" ? taskA : taskB);
    const bot: BotState = {
      threadId: "thread-A",
      contextPolicy: "hybrid",
      contextBudgetKind: "off",
      resumeCursors: { "inst-1": "cursor-A-old" },
    };

    // Compact A (visible), rebuild, and save A's rebuilt cursor.
    expect(endpointCompactNow(msgsA, bot, taskFor).compacted).toBe(true);
    const dA = driverInputFor(msgsA, bot, taskA, "thread-A");
    sessionStarted(bot, taskA, "inst-1", "sess-A-compacted", "thread-A", dA.originSeq);
    completeDispatch(bot, taskA, "thread-A", dA.rebuildRevision);
    expect(taskA.resumeCursors).toEqual({ "inst-1": "sess-A-compacted" });

    // Switch to B and compact B: B's summary displaces A's, and A's
    // task is invalidated along with B's — its rebuilt cursor was
    // built under a watermark that no longer exists.
    bot.threadId = "thread-B";
    bot.resumeCursors = { ...taskB.resumeCursors };
    expect(endpointCompactNow(msgsB, bot, taskFor).compacted).toBe(true);
    expect(bot.contextSummary?.threadId).toBe("thread-B");
    expect(taskB.resumeCursors).toEqual({});
    expect(taskA.resumeCursors).toEqual({});
    expect(pendingContextRebuild(bot, "thread-A")).toBeDefined();

    // Back on A, every engine agrees: no cursor to resume, no summary
    // to apply — the full retained history replays.
    bot.threadId = "thread-A";
    const onCursorEngine = driverInputFor(msgsA, bot, taskA, "thread-A", "inst-1");
    expect(onCursorEngine.resume).toBe(false);
    expect(onCursorEngine.resumeCursor).toBeUndefined();
    expect(onCursorEngine.turnText).toContain("detail-Aq01");
    const onFreshEngine = driverInputFor(msgsA, bot, taskA, "thread-A", "inst-2");
    expect(onFreshEngine.turnText).toContain("detail-Aq01");
  });

  it("a refused first turn's empty session is invalidated, so the next turn replays instead of resuming it", () => {
    const ten = exchanges("P", 10);
    const task: TaskState = { threadId: "thread-1", resumeCursors: {}, lastInstanceId: undefined };
    const bot: BotState = { threadId: "thread-1", contextPolicy: "hybrid", contextBudgetKind: "off", resumeCursors: {} };

    // The driver records the new session (session.started) and then
    // refuses the prompt locally, before anything was sent.
    sessionStarted(bot, task, "inst-1", "sess-empty", "thread-1");
    task.lastInstanceId = "inst-1";
    expect(task.resumeCursors).toEqual({ "inst-1": "sess-empty" });

    // The refusal invalidates that session: exactly its cursor goes.
    sessionInvalidated(bot, task, "inst-1", "sess-empty", "thread-1");
    expect(task.resumeCursors).toEqual({});
    expect(bot.resumeCursors).toEqual({});

    // The next turn owes — and gets — the replay the refused turn
    // never delivered.
    const next = driverInputFor(ten, bot, task, "thread-1");
    expect(next.resume).toBe(false);
    expect(next.turnText).toContain("detail-Pq01");

    // A stale invalidation never drops a newer session's cursor.
    sessionStarted(bot, task, "inst-1", "sess-newer", "thread-1");
    sessionInvalidated(bot, task, "inst-1", "sess-empty", "thread-1");
    expect(task.resumeCursors).toEqual({ "inst-1": "sess-newer" });
  });
});

describe("BF-2444 staged compaction targets its recorded conversation (Claude seq 701)", () => {
  interface Msg {
    id: string;
    role: "user" | "assistant";
    kind: "text";
    text: string;
    command?: boolean;
  }

  const msg = (id: string, role: "user" | "assistant", text: string): Msg => ({ id, role, kind: "text", text });

  function exchanges(prefix: string, count: number): Msg[] {
    const out: Msg[] = [];
    for (let i = 1; i <= count; i++) {
      const n = String(i).padStart(2, "0");
      out.push(msg(`${prefix}u${n}`, "user", `question ${prefix}${n}\ndetail-${prefix}q${n}`));
      out.push(msg(`${prefix}a${n}`, "assistant", `answer ${prefix}${n}\ndetail-${prefix}a${n}`));
    }
    return out;
  }

  interface BotState {
    threadId: string;
    contextPolicy?: "hybrid" | "summarize" | "cutoff";
    contextBudgetKind?: "exchanges" | "tokens" | "off";
    contextBudgetValue?: number;
    contextSummary?: {
      threadId: string;
      text?: string;
      coveredMessages: number;
      coveredMessageIds?: string[];
      coveredPrefixHash?: string;
      method: string;
      manual: boolean;
    };
    pendingManualCompaction?: boolean;
    pendingManualCompactionThreadId?: string;
    contextRebuilds?: Record<string, number>;
    contextRebuildSeq?: number;
    resumeCursors: Record<string, string>;
  }

  interface TaskState {
    threadId: string;
    lastInstanceId?: string;
    resumeCursors: Record<string, string>;
  }

  // Store.requestContextRebuild, composed as production runs it.
  function requestRebuild(bot: BotState, task: TaskState, threadId: string) {
    requestContextRebuild(bot, threadId);
    task.resumeCursors = {};
    if (bot.threadId === threadId) bot.resumeCursors = {};
  }

  // POST /compact's staging write, exactly as the route performs it
  // while the bot is working: the flag, and the conversation the press
  // was made on.
  function stageCompactNow(bot: BotState) {
    bot.pendingManualCompaction = true;
    bot.pendingManualCompactionThreadId = bot.threadId;
  }

  // A turn settle boundary performing applyBotCompaction: the real
  // plan over the bot's recorded state, then the plan's effects — the
  // summary persists, the staged request clears, and rebuilds are
  // requested for the target and for any summary it displaces.
  function settleCompaction(bot: BotState, paths: Record<string, Msg[]>, taskFor: (threadId: string) => TaskState) {
    const plan = planBotCompaction({
      bot,
      manual: true,
      activeMessages: (threadId) => paths[threadId] ?? [],
      buildNote: buildExtractiveHistoryNote,
      now: 0,
    });
    if (!plan.compacted || !plan.summary) {
      if (bot.pendingManualCompaction) {
        bot.pendingManualCompaction = undefined;
        bot.pendingManualCompactionThreadId = undefined;
      }
      return { compacted: false };
    }
    bot.contextSummary = plan.summary;
    bot.pendingManualCompaction = undefined;
    bot.pendingManualCompactionThreadId = undefined;
    requestRebuild(bot, taskFor(plan.targetThreadId), plan.targetThreadId);
    if (plan.displacedSummaryThreadId !== undefined) {
      requestRebuild(bot, taskFor(plan.displacedSummaryThreadId), plan.displacedSummaryThreadId);
    }
    return { compacted: true };
  }

  // sendTurn's driver input for a named thread, as in the seq 686
  // suite.
  function driverInputFor(messages: Msg[], bot: BotState, task: TaskState, threadId: string, instanceId = "inst-1") {
    const mappedEntries = messages
      .filter((m) => m.kind === "text" && m.text && !m.command)
      .map((m) => ({ id: m.id, rawText: m.text, role: m.role, text: m.text }));
    const mappedTranscript = mappedEntries.map(({ role, text }) => ({ role, text }));
    const rebuildRevision = threadId === bot.threadId ? pendingContextRebuild(bot, threadId) : undefined;
    const contextRebuild = rebuildRevision !== undefined;
    const fresh = engineIsFresh({
      instanceId,
      lastInstanceId: task.lastInstanceId,
      resumeCursors: task.resumeCursors,
      transcript: mappedTranscript,
    });
    const compaction = resolveBotCompactionSettings(bot);
    const summary = bot.contextSummary?.threadId === threadId ? bot.contextSummary : undefined;
    const covered = summary
      ? validateCompactionCoverage(
          summary,
          mappedEntries.map(({ id, rawText }) => ({ id, text: rawText })),
        )
      : undefined;
    const { turnText, resume } = buildTurnContext({
      text: "send",
      transcript: mappedTranscript,
      rewound: false,
      fresh: fresh || contextRebuild,
      replaysNatively: false,
      keepExchanges: compaction.keepExchanges,
      contextPolicy: compaction.contextPolicy,
      summaryNote: covered !== undefined ? summary?.text : undefined,
      summaryCoveredMessages: covered,
      windowMessages: 40,
    });
    return { turnText, resume, resumeCursor: resume ? task.resumeCursors[instanceId] : undefined, rebuildRevision };
  }

  it("compactionTargetThreadId follows the recorded target only for a staged manual request", () => {
    // An immediate compaction applies to the conversation on screen.
    expect(
      compactionTargetThreadId(
        { threadId: "thread-B", pendingManualCompaction: true, pendingManualCompactionThreadId: "thread-A" },
        false,
      ),
    ).toBe("thread-B");
    // A staged one applies to the conversation it was requested on.
    expect(
      compactionTargetThreadId(
        { threadId: "thread-B", pendingManualCompaction: true, pendingManualCompactionThreadId: "thread-A" },
        true,
      ),
    ).toBe("thread-A");
    // A staged request recorded before targets were kept falls back to
    // the conversation on screen.
    expect(compactionTargetThreadId({ threadId: "thread-B", pendingManualCompaction: true }, true)).toBe("thread-B");
    // A recorded target with no staged request is not a target at all.
    expect(compactionTargetThreadId({ threadId: "thread-B", pendingManualCompactionThreadId: "thread-A" }, true)).toBe(
      "thread-B",
    );
  });

  it("a staged Compact Now pressed on A still compacts A after the bot switches to B", () => {
    const msgsA = exchanges("A", 10);
    const msgsB = exchanges("B", 10);
    const paths = { "thread-A": msgsA, "thread-B": msgsB };
    const taskA: TaskState = { threadId: "thread-A", resumeCursors: { "inst-1": "cursor-A" }, lastInstanceId: "inst-1" };
    const taskB: TaskState = { threadId: "thread-B", resumeCursors: { "inst-1": "cursor-B" }, lastInstanceId: "inst-1" };
    const taskFor = (threadId: string) => (threadId === "thread-A" ? taskA : taskB);
    const bot: BotState = {
      threadId: "thread-A",
      contextPolicy: "hybrid",
      contextBudgetKind: "off",
      resumeCursors: { "inst-1": "cursor-A" },
    };

    // The press lands while the bot works on A; the bot then switches
    // to B before the turn settles.
    stageCompactNow(bot);
    expect(bot.pendingManualCompactionThreadId).toBe("thread-A");
    bot.threadId = "thread-B";
    bot.resumeCursors = { "inst-1": "cursor-B" };

    expect(settleCompaction(bot, paths, taskFor).compacted).toBe(true);

    // The summary is A's, covering A's oldest exchanges — before this
    // fix the same sequence persisted B's summary with B's coverage.
    expect(bot.contextSummary?.threadId).toBe("thread-A");
    expect(bot.contextSummary?.coveredMessageIds).toEqual(["Au01", "Aa01", "Au02", "Aa02"]);
    expect(bot.pendingManualCompaction).toBeUndefined();
    expect(bot.pendingManualCompactionThreadId).toBeUndefined();

    // The rebuild is owed by A alone: A's cursors are invalidated,
    // B's are untouched.
    expect(pendingContextRebuild(bot, "thread-A")).toBeDefined();
    expect(pendingContextRebuild(bot, "thread-B")).toBeUndefined();
    expect(taskA.resumeCursors).toEqual({});
    expect(taskB.resumeCursors).toEqual({ "inst-1": "cursor-B" });

    // B's next dispatch applies no summary and replays B in full.
    const onB = driverInputFor(msgsB, bot, taskB, "thread-B", "inst-2");
    expect(onB.turnText).toContain("detail-Bq01");
    expect(onB.turnText).not.toContain("earlier turns omitted");

    // A's next dispatch applies the summary: the covered exchanges are
    // replaced by the note, the kept tail replays.
    bot.threadId = "thread-A";
    const onA = driverInputFor(msgsA, bot, taskA, "thread-A", "inst-2");
    expect(onA.turnText).toContain("earlier turns omitted");
    expect(onA.turnText).not.toContain("detail-Aq01");
    expect(onA.turnText).toContain("detail-Aq03");
  });

  it("a staged compaction that settles on its target displaces the other conversation's summary", () => {
    const msgsA = exchanges("A", 10);
    const msgsB = exchanges("B", 10);
    const paths = { "thread-A": msgsA, "thread-B": msgsB };
    const taskA: TaskState = { threadId: "thread-A", resumeCursors: { "inst-1": "cursor-A" }, lastInstanceId: "inst-1" };
    const taskB: TaskState = { threadId: "thread-B", resumeCursors: { "inst-1": "cursor-B" }, lastInstanceId: "inst-1" };
    const taskFor = (threadId: string) => (threadId === "thread-A" ? taskA : taskB);
    const bot: BotState = {
      threadId: "thread-A",
      contextPolicy: "hybrid",
      contextBudgetKind: "off",
      resumeCursors: { "inst-1": "cursor-A" },
    };

    // Compact A immediately: the summary is A's, and A's task holds a
    // cursor again under it.
    expect(settleCompaction(bot, paths, taskFor).compacted).toBe(true);
    expect(bot.contextSummary?.threadId).toBe("thread-A");
    taskA.resumeCursors = { "inst-1": "cursor-A-rebuilt" };

    // Stage a compact on B, then switch back to A before the settle.
    bot.threadId = "thread-B";
    stageCompactNow(bot);
    bot.threadId = "thread-A";

    expect(settleCompaction(bot, paths, taskFor).compacted).toBe(true);

    // B is compacted, A's summary is displaced, and both conversations
    // owe a rebuild with their cursors invalidated.
    expect(bot.contextSummary?.threadId).toBe("thread-B");
    expect(bot.contextSummary?.coveredMessageIds).toEqual(["Bu01", "Ba01", "Bu02", "Ba02"]);
    expect(pendingContextRebuild(bot, "thread-B")).toBeDefined();
    expect(pendingContextRebuild(bot, "thread-A")).toBeDefined();
    expect(taskB.resumeCursors).toEqual({});
    expect(taskA.resumeCursors).toEqual({});
  });

  it("the coverage fingerprint is unchanged by the prefix-hash cleanup", () => {
    // Recorded against the head before the dead `hash ^= 0` step was
    // removed from compactionCoverageFor's mix: the cleanup must leave
    // every persisted fingerprint validating exactly as before.
    const coverage = compactionCoverageFor([
      { id: "Au01", text: "question A01\ndetail-Aq01" },
      { id: "Aa01", text: "answer A01\ndetail-Aa01" },
      { id: "Au02", text: "question A02\ndetail-Aq02" },
      { id: "Aa02", text: "answer A02\ndetail-Aa02" },
    ]);
    expect(coverage.coveredMessageIds).toEqual(["Au01", "Aa01", "Au02", "Aa02"]);
    expect(coverage.coveredPrefixHash).toBe("95be4c35");
  });
});
