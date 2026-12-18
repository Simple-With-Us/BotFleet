import { mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { z } from "zod";

import type { RuntimeEvent } from "./contracts.ts";
import type { BotDispatchState } from "../shared/bot-profile.ts";
import { BOT_OFF_SKIPPED } from "../shared/bot-power.ts";
import { ROUTINE_ATTENTION_STATUSES } from "../shared/routine-outcomes.ts";
import { wantsEphemeralDispatch } from "./ephemeral-dispatch.ts";
import { ROUTINE_RUN_TERMINAL_SAFETY_CAP } from "../shared/routine-retention.ts";
import { BUSY_DEFER_NOTE, DEFAULT_WEBHOOK_HOT_DEFER_MS, nextOccurrence, RoutineManager, type RoutineManagerOptions, type RoutineRunOn, type RoutineSchedule } from "./routines.ts";

/** routines.json as the manager wrote it, validated before a test reads a field. */
const routinesOnDiskSchema = z.object({
  routines: z.array(z.looseObject({ sentryMonitorSlug: z.string().optional() })),
});
function routinesOnDisk(file: string): z.infer<typeof routinesOnDiskSchema> {
  return routinesOnDiskSchema.parse(JSON.parse(readFileSync(file, "utf8")));
}
const routineRunsOnDiskSchema = z.object({
  runs: z.array(z.looseObject({ id: z.string().min(1) })),
});

type TurnCompletedEvent = Extract<RuntimeEvent, { type: "turn.completed" }>;

function turnCompletedFixture(
  threadId: string,
  partial: Partial<TurnCompletedEvent> = {},
): TurnCompletedEvent {
  return {
    eventId: "event",
    provider: "claude",
    providerInstanceId: "claude-fixture",
    threadId,
    createdAt: new Date().toISOString(),
    type: "turn.completed",
    ok: true,
    cost: 0,
    denials: [],
    ...partial,
  };
}

const dirs: string[] = [];

function tempFile() {
  const dir = mkdtempSync(join(tmpdir(), "omb-routines-"));
  dirs.push(dir);
  return join(dir, "routines.json");
}

function harness(start = new Date(2026, 7, 17, 8, 0, 0).getTime()) {
  let now = start;
  let bot: BotDispatchState = "ready";
  let task = 0;
  const threads = new Set<string>();
  const keys = new Map<string, string>();
  const started: Array<{ botId: string; threadId: string; prompt: string }> = [];
  const runOns: string[] = [];
  const triggerSources: string[] = [];
  const taskActivations: boolean[] = [];
  const taskTitles: string[] = [];
  const emitted: any[] = [];
  const failed: any[] = [];
  const checkInStarts: Array<{ run: any; routine: any }> = [];
  const checkInFinishes: Array<{ run: any; checkInId: string; ok: boolean; onSettled?: (delivered: boolean) => void }> = [];
  const releasedMonitors: string[] = [];
  const ephemeralFlags: boolean[] = [];
  const deliveredEphemeral: Array<{
    ownerThreadId: string;
    ephemeralThreadId: string;
    ok: boolean;
  }> = [];
  let checkInIdSeq = 0;
  let live = true;
  let admitting = true;
  let canStart = true;
  const options: RoutineManagerOptions = {
    file: tempFile(),
    now: () => now,
    emit: (payload) => emitted.push(payload),
    botState: () => bot,
    admit: () => admitting,
    canStart: () => canStart,
    turnLive: () => live,
    createTask: (_botId, title, activate = false, automationKey) => {
      taskActivations.push(activate);
      taskTitles.push(title);
      const threadId = `thread-${++task}`;
      threads.add(threadId);
      if (automationKey) keys.set(automationKey, threadId);
      return { threadId };
    },
    taskForKey: (_botId, automationKey) => keys.get(automationKey),
    stampKey: (_botId, threadId, automationKey) => {
      keys.set(automationKey, threadId);
    },
    taskExists: (_botId, threadId) => threads.has(threadId),
    startTurn: async (botId, threadId, prompt, runOn, triggerSource, _onError, turnOpts) => {
      started.push({ botId, threadId, prompt });
      runOns.push(runOn);
      triggerSources.push(triggerSource);
      ephemeralFlags.push(turnOpts?.ephemeralDispatch === true);
    },
    deliverEphemeralResult: (input) => {
      deliveredEphemeral.push(input);
    },
    onRunFailed: (run) => failed.push(run),
    checkInStart: (run, routine) => {
      checkInStarts.push({ run: { ...run }, routine: { ...routine } });
      return `check-in-${++checkInIdSeq}`;
    },
    checkInFinish: (run, checkInId, ok, onSettled) => {
      checkInFinishes.push({ run: { ...run }, checkInId, ok, onSettled });
    },
    releaseMonitor: (slug) => releasedMonitors.push(slug),
  };
  const manager = new RoutineManager(options);
  return {
    manager,
    options,
    emitted,
    started,
    taskTitles,
    runOns,
    triggerSources,
    taskActivations,
    failed,
    checkInStarts,
    checkInFinishes,
    releasedMonitors,
    ephemeralFlags,
    deliveredEphemeral,
    setNow: (value: number) => (now = value),
    setBot: (value: typeof bot) => (bot = value),
    setLive: (value: boolean) => (live = value),
    setAdmitting: (value: boolean) => (admitting = value),
    setCanStart: (value: boolean) => (canStart = value),
  };
}

afterEach(() => {
  vi.restoreAllMocks();
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

it("persists queued receipts while pruning terminal records past the safety cap", () => {
  const h = harness();
  h.setAdmitting(false);
  const anchor = new Date(2026, 7, 17, 8, 0, 0).getTime();
  const input = { runOn: "bot" as const, webhookId: "retention-hook", webhookName: "Retention", prompt: "Fixture", botId: "bot", receivedAt: anchor };
  const queued = h.manager.enqueueWebhook({ ...input, deliveryId: "queued" });
  h.manager.flushNow();
  const disk = JSON.parse(readFileSync(h.options.file!, "utf8"));
  const excess = ROUTINE_RUN_TERMINAL_SAFETY_CAP + 1;
  disk.runs = [
    queued,
    ...Array.from({ length: excess }, (_, i) => ({
      ...queued,
      id: `history-${i}`,
      deliveryId: `history-${i}`,
      status: "completed",
      createdAt: anchor - excess + i,
      finishedAt: anchor - excess + i + 1,
    })),
  ];
  writeFileSync(h.options.file!, JSON.stringify(disk));
  const reloaded = new RoutineManager(h.options);
  const second = reloaded.enqueueWebhook({ ...input, deliveryId: "new-queued" });
  reloaded.flushNow();
  const persisted = JSON.parse(readFileSync(h.options.file!, "utf8"));
  expect(persisted.runs).toHaveLength(ROUTINE_RUN_TERMINAL_SAFETY_CAP + 2);
  expect(persisted.runs.filter((run: { status: string }) => run.status === "queued").map((run: { id: string }) => run.id)).toEqual([queued.id, second.id]);
  expect(persisted.runs.some((run: { id: string }) => run.id === "history-0")).toBe(false);
});

it("bounds the prompt snapshot of settled runs older than the newest 100 when it saves", () => {
  const h = harness();
  h.setAdmitting(false);
  const anchor = new Date(2026, 7, 17, 8, 0, 0).getTime();
  const payload = "p".repeat(20_000);
  const prompt = ["Event: deploy.finished", "[UNTRUSTED WEBHOOK EVENT DATA]", payload, "[/UNTRUSTED WEBHOOK EVENT DATA]"].join("\n");
  const input = { runOn: "bot" as const, webhookId: "bound-hook", webhookName: "Bound", prompt, botId: "bot", receivedAt: anchor };
  const queued = h.manager.enqueueWebhook({ ...input, deliveryId: "queued" });
  h.manager.flushNow();
  const disk = JSON.parse(readFileSync(h.options.file!, "utf8"));
  disk.runs = [
    queued,
    ...Array.from({ length: 105 }, (_, i) => ({
      ...queued,
      id: `history-${i}`,
      deliveryId: `history-${i}`,
      status: "completed",
      createdAt: anchor - 105 + i,
      finishedAt: anchor - 105 + i + 1,
    })),
  ];
  writeFileSync(h.options.file!, JSON.stringify(disk));
  const reloaded = new RoutineManager(h.options);
  reloaded.enqueueWebhook({ ...input, deliveryId: "new-queued" });
  reloaded.flushNow();
  const persisted = JSON.parse(readFileSync(h.options.file!, "utf8"));
  const byId = new Map(persisted.runs.map((run: { id: string; prompt?: string }) => [run.id, run.prompt]));
  expect(byId.get(queued.id)).toBe(prompt);
  expect(byId.get("history-104")).toBe(prompt);
  expect(byId.get("history-5")).toBe(prompt);
  for (const stale of ["history-0", "history-4"]) {
    const bounded = byId.get(stale) as string;
    expect(bounded.length).toBeLessThan(700);
    expect(bounded.startsWith("Event: deploy.finished\n[UNTRUSTED WEBHOOK EVENT DATA]\n" + "p".repeat(500))).toBe(true);
    expect(bounded.endsWith("\n[/UNTRUSTED WEBHOOK EVENT DATA]")).toBe(true);
  }
});

it("retains the exact result of an unsettled run-now confirmation until its card settles", () => {
  const h = harness();
  h.setAdmitting(false);
  const anchor = new Date(2026, 7, 17, 8, 0, 0).getTime();
  const routine = h.manager.create({ name: "Fixture", prompt: "Check", botId: "bot", schedule: { type: "daily", time: "09:00", weekdays: [1] } });
  const request = { requestId: "retained-request", messageId: "message", botId: "bot", threadId: "thread", action: "run_now" as const, fingerprintVersion: 1 as const, fingerprint: "a".repeat(64) };
  const committed = h.manager.runNow(routine.id, request)!;
  h.manager.flushNow();
  const disk = JSON.parse(readFileSync(h.options.file!, "utf8"));
  const terminal = { ...committed, status: "completed", finishedAt: anchor - 1 };
  const history = 2001;
  disk.runs = [
    terminal,
    ...Array.from({ length: history }, (_, i) => ({
      ...terminal,
      id: `later-${i}`,
      createdAt: anchor - history + i,
      finishedAt: anchor - history + i + 1,
    })),
  ];
  writeFileSync(h.options.file!, JSON.stringify(disk));
  const reloaded = new RoutineManager(h.options);
  reloaded.update(routine.id, { name: "Prune history" });
  reloaded.flushNow();
  const afterPruning = new RoutineManager(h.options);
  expect(afterPruning.runNow(routine.id, request)).toMatchObject({ id: committed.id, status: "completed" });
  expect(afterPruning.listRuns()).toHaveLength(history + 1);
  afterPruning.forgetRoutineRequestReceipt(request);
  afterPruning.flushNow();
  const settled = new RoutineManager(h.options);
  expect(settled.listRuns()).toHaveLength(history + 1);
  expect(settled.listRuns().some((run) => run.id === committed.id)).toBe(true);
});

it("coalesces a burst of saves into one write, and stop() flushes a pending save", () => {
  const h = harness();
  // disableForBot goes through the plain debounced save() path, not
  // commitMutation (create/update/etc. carry confirmation receipts and stay
  // synchronous — see the "rolls back an uncommitted confirmation" test).
  for (const botId of ["bot-a", "bot-b", "bot-c"]) {
    h.manager.create({ name: `Fixture ${botId}`, prompt: "Check", botId, schedule: { type: "daily", time: "09:00", weekdays: [1] } });
  }
  h.manager.flushNow();
  const before = readFileSync(h.options.file!, "utf8");
  h.manager.disableForBot("bot-a");
  h.manager.disableForBot("bot-b");
  h.manager.disableForBot("bot-c");
  // The debounced save has not landed yet — proves this burst does not each
  // write synchronously the way the pre-fix save() did.
  expect(readFileSync(h.options.file!, "utf8")).toBe(before);

  h.manager.stop();

  const disk = JSON.parse(readFileSync(h.options.file!, "utf8"));
  expect(disk.routines.map((routine: { enabled: boolean }) => routine.enabled)).toEqual([false, false, false]);
});

it("saves through the atomic writer: unindented JSON and no stray temp file left behind", () => {
  const h = harness();
  h.manager.create({ name: "Fixture", prompt: "Check", botId: "maus-1", schedule: { type: "daily", time: "09:00", weekdays: [1] } });
  h.manager.flushNow();

  const raw = readFileSync(h.options.file!, "utf8");
  expect(raw).not.toContain("\n  ");
  expect(JSON.parse(raw).routines).toHaveLength(1);

  // atomic.test.ts covers writeFileAtomic's own fsync/unique-temp-name
  // guarantees directly; this just confirms routines.ts actually goes
  // through it rather than a raw writeFileSync/renameSync pair — the
  // observable difference is that no `.tmp` file is ever left behind, even
  // transiently, once a save lands.
  const leftovers = readdirSync(dirname(h.options.file!)).filter((name) => name.includes(".tmp"));
  expect(leftovers).toEqual([]);
});

describe("nextOccurrence", () => {
  it("finds the next selected weekday in local wall-clock time", () => {
    const monday = new Date(2026, 7, 17, 10, 0, 0).getTime();
    const next = nextOccurrence({ type: "daily", time: "09:30", weekdays: [1, 3] }, monday)!;
    const d = new Date(next);
    expect(d.getDay()).toBe(3);
    expect([d.getHours(), d.getMinutes()]).toEqual([9, 30]);
  });

  it("returns a one-off only while it is still in the future", () => {
    expect(nextOccurrence({ type: "once", at: 200 }, 100)).toBe(200);
    expect(nextOccurrence({ type: "once", at: 100 }, 100)).toBeNull();
  });

  it("uses an explicit IANA zone through Central DST gaps and folds", () => {
    expect(nextOccurrence(
      { type: "daily", time: "02:30", weekdays: [0], timeZone: "America/Chicago" },
      Date.parse("2026-03-08T06:00:00.000Z"),
    )).toBe(Date.parse("2026-03-08T08:30:00.000Z"));
    expect(nextOccurrence(
      { type: "daily", time: "01:30", weekdays: [0], timeZone: "America/Chicago" },
      Date.parse("2026-11-01T05:00:00.000Z"),
    )).toBe(Date.parse("2026-11-01T06:30:00.000Z"));
  });
});

describe("RoutineManager", () => {
  it("returns defensive copies only for unique active runs", async () => {
    const h = harness();
    h.setAdmitting(false);
    const queued = h.manager.enqueueWebhook({
      webhookId: "selected-run",
      webhookName: "Selected run",
      prompt: "Check the fixture",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "selected-queued",
      receivedAt: 1,
    });

    const queuedCopy = h.manager.selectedRun(queued.id);
    expect(queuedCopy).toMatchObject({ id: queued.id, status: "queued" });
    queuedCopy!.status = "failed";
    queuedCopy!.prompt = "caller mutation";
    expect(h.manager.selectedRun(queued.id)).toMatchObject({ status: "queued", prompt: "Check the fixture" });
    expect(h.manager.selectedRun("unknown-run")).toBeNull();

    h.setAdmitting(true);
    await h.manager.tick();
    const running = h.manager.selectedRun(queued.id)!;
    const eventTime = new Date(running.startedAt!).toISOString();
    expect(running.status).toBe("running");
    running.status = "cancelled";
    expect(h.manager.selectedRun(queued.id)?.status).toBe("running");

    h.manager.handleRuntimeEvent({
      eventId: "selected-request",
      provider: "claude",
      threadId: running.threadId!,
      createdAt: eventTime,
      type: "request.opened",
      requestType: "question",
      tool: "ask",
      summary: "Need one answer",
    });
    expect(h.manager.selectedRun(queued.id)?.status).toBe("waiting");
    h.manager.handleRuntimeEvent(turnCompletedFixture(running.threadId!, { createdAt: eventTime }));
    expect(h.manager.selectedRun(queued.id)).toBeNull();
  });

  it("commits an active cancellation only for its current thread and bot", async () => {
    const h = harness();
    h.setAdmitting(false);
    const queued = h.manager.enqueueWebhook({
      webhookId: "active-scope",
      webhookName: "Active selection",
      prompt: "Check active receipt",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "active-selection",
      receivedAt: 1,
    });
    h.setAdmitting(true);
    await h.manager.tick();
    const run = h.manager.selectedRun(queued.id)!;
    expect(run.status).toBe("running");
    expect(h.manager.cancelSelectedActiveRun(run.id, run.botId, "another-thread")).toBeNull();
    expect(h.manager.cancelSelectedActiveRun(run.id, "another-bot", run.threadId!)).toBeNull();
    expect(h.manager.selectedRun(queued.id)).toEqual(run);
    const receipt = h.manager.cancelSelectedActiveRun(run.id, run.botId, run.threadId!);
    expect(receipt).toMatchObject({ id: run.id, status: "cancelled" });
    expect(new RoutineManager(h.options).runStatus(run.id)).toBe("cancelled");
  });

  it("logs a rejected background tick after selected cancellation without exposing its message", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Rejected background tick",
      prompt: "Check the fixture",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const run = h.manager.listRuns()[0]!;
    const warning = vi.spyOn(console, "warn").mockImplementation(() => {});
    const sensitive = "fixture".repeat(4);
    vi.spyOn(h.manager, "tick").mockRejectedValue(new Error(`Authorization: Bearer ${sensitive}`));

    const receipt = h.manager.cancelSelectedActiveRun(run.id, run.botId, run.threadId!);
    expect(receipt).toMatchObject({ id: run.id, status: "cancelled" });
    await Promise.resolve();
    await Promise.resolve();

    expect(warning).toHaveBeenCalledOnce();
    expect(warning.mock.calls[0]?.[0]).toContain("routines: background tick failed:");
    expect(warning.mock.calls[0]?.[0]).not.toContain(sensitive);
  });

  it("rejects selection of coalesced parents and children", async () => {
    const h = harness();
    h.setAdmitting(false);
    for (const deliveryId of ["combined-a", "combined-b"]) {
      h.manager.enqueueWebhook({
        webhookId: "selected-combined",
        webhookName: "Combined selection",
        prompt: `Delivery ${deliveryId}`,
        botId: "maus-1",
        runOn: "bot",
        deliveryId,
        receivedAt: 1,
      });
    }
    h.setAdmitting(true);
    await h.manager.tick();

    const runs = h.manager.listRuns();
    const parent = runs.find((run) => !run.coalescedInto)!;
    const child = runs.find((run) => run.coalescedInto === parent.id)!;
    expect(parent.status).toBe("running");
    expect(child.status).toBe("running");
    expect(h.manager.selectedRun(parent.id)).toBeNull();
    expect(h.manager.selectedRun(child.id)).toBeNull();
    expect(h.manager.cancelSelectedActiveRun(parent.id, parent.botId, parent.threadId!)).toBeNull();
    expect(h.manager.cancelSelectedActiveRun(child.id, child.botId, child.threadId!)).toBeNull();
  });

  it("rejects duplicate active rows and passive selections", () => {
    const h = harness();
    h.setAdmitting(false);
    const queued = h.manager.enqueueWebhook({
      webhookId: "selected-duplicate",
      webhookName: "Duplicate selection",
      prompt: "Check the fixture",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "duplicate-active",
      receivedAt: 1,
    });
    h.manager.flushNow();

    const passiveManager = new RoutineManager({ ...h.options, passive: true });
    expect(passiveManager.selectedRun(queued.id)).toBeNull();
    expect(passiveManager.cancelSelectedQueuedRun(queued.id)).toBeNull();

    const persisted = routineRunsOnDiskSchema.parse(JSON.parse(readFileSync(h.options.file!, "utf8")));
    persisted.runs.push({ ...persisted.runs[0]! });
    writeFileSync(h.options.file!, JSON.stringify(persisted));
    const duplicateManager = new RoutineManager(h.options);
    expect(duplicateManager.selectedRun(queued.id)).toBeNull();
  });

  it("cancels only the selected queued run without interrupting or changing neighbors", () => {
    const h = harness();
    const interruptTurn = vi.fn(async () => {});
    h.options.interruptTurn = interruptTurn;
    h.setAdmitting(false);
    const selected = h.manager.enqueueWebhook({
      webhookId: "selected-cancel-a",
      webhookName: "Selected cancellation",
      prompt: "Cancel this queued run",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "queued-a",
      receivedAt: 1,
    });
    const neighbor = h.manager.enqueueWebhook({
      webhookId: "selected-cancel-b",
      webhookName: "Neighbor run",
      prompt: "Leave this queued run alone",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "queued-b",
      receivedAt: 2,
    });
    const neighborBefore = h.manager.listRuns().find((run) => run.id === neighbor.id)!;
    h.manager.flushNow();
    expect(new RoutineManager(h.options).runStatus(selected.id)).toBe("queued");

    const receipt = h.manager.cancelSelectedQueuedRun(selected.id);
    expect(receipt).toMatchObject({ id: selected.id, status: "cancelled", outcomeCode: "cancelled" });
    const restarted = new RoutineManager(h.options);
    expect(restarted.listRuns().find((run) => run.id === selected.id)).toEqual(receipt);
    expect(restarted.listRuns().find((run) => run.id === neighbor.id)).toEqual(neighborBefore);
    expect(interruptTurn).not.toHaveBeenCalled();
    expect(h.started).toEqual([]);
    expect(h.manager.listRuns().find((run) => run.id === selected.id)?.status).toBe("cancelled");
    expect(h.manager.listRuns().find((run) => run.id === neighbor.id)).toEqual(neighborBefore);
    receipt!.status = "failed";
    receipt!.error = "caller mutation";
    expect(h.manager.listRuns().find((run) => run.id === selected.id)).toMatchObject({
      status: "cancelled",
      outcomeCode: "cancelled",
    });
    expect(h.manager.selectedRun(selected.id)).toBeNull();
    expect(h.manager.cancelSelectedQueuedRun("unknown-run")).toBeNull();
  });

  it("keeps the queued run and emits no cancellation when the atomic write fails", async () => {
    const h = harness();
    h.options.hostHot = () => "Host is busy";
    const selected = h.manager.enqueueWebhook({
      webhookId: "selected-cancel-write-failure",
      webhookName: "Queued cancellation fixture",
      prompt: "Keep the run queued after a failed write",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "queued-write-failure",
      receivedAt: 1,
    });
    await h.manager.tick();
    h.manager.flushNow();
    const before = h.manager.selectedRun(selected.id);
    expect(before).toMatchObject({ status: "queued", holdReason: "Host is busy", hotDeferredAt: expect.any(Number) });
    const emittedBefore = [...h.emitted];
    const file = h.options.file!;
    const backup = `${file}.before-cancel`;
    renameSync(file, backup);
    mkdirSync(file);
    try {
      expect(() => h.manager.cancelSelectedQueuedRun(selected.id)).toThrow();
      expect(h.manager.selectedRun(selected.id)).toEqual(before);
      expect(h.emitted).toEqual(emittedBefore);
    } finally {
      rmSync(file, { recursive: true });
      renameSync(backup, file);
    }

    expect(new RoutineManager(h.options).selectedRun(selected.id)).toEqual(before);
    await h.manager.tick();
    expect(h.emitted).toEqual(emittedBefore);
    expect(h.manager.cancelSelectedQueuedRun(selected.id)).toMatchObject({ status: "cancelled" });
    expect(new RoutineManager(h.options).runStatus(selected.id)).toBe("cancelled");
  });

  it("refuses selected queued cancellation after the run has started", async () => {
    const h = harness();
    const interruptTurn = vi.fn(async () => {});
    h.options.interruptTurn = interruptTurn;
    h.setAdmitting(false);
    const queued = h.manager.enqueueWebhook({
      webhookId: "selected-cancel-transition",
      webhookName: "Transition selection",
      prompt: "Start before cancellation",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "transition-run",
      receivedAt: 1,
    });
    expect(h.manager.selectedRun(queued.id)?.status).toBe("queued");

    h.setAdmitting(true);
    await h.manager.tick();

    expect(h.manager.selectedRun(queued.id)?.status).toBe("running");
    expect(h.manager.cancelSelectedQueuedRun(queued.id)).toBeNull();
    expect(h.manager.listRuns().find((run) => run.id === queued.id)?.status).toBe("running");
    expect(interruptTurn).not.toHaveBeenCalled();
  });

  it("defers a queued webhook while the host is hot and still starts a resource wake", async () => {
    const h = harness();
    let hot = true;
    h.options.hostHot = () => (hot ? "Host is busy (load 4 per core, swap 90%)" : null);
    const webhook = h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "classify this",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "wh-1",
      receivedAt: 1,
    });
    h.manager.enqueueResource({
      triggerId: "disk",
      triggerName: "Housekeeper",
      prompt: "disk",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "rs-1",
      receivedAt: 2,
    });
    await h.manager.tick();
    expect(h.triggerSources).toEqual(["resource"]);
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.status).toBe("queued");
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.holdReason)
      .toBe("Host is busy (load 4 per core, swap 90%)");
    hot = false;
    await h.manager.tick();
    expect(h.triggerSources).toEqual(["resource", "webhook"]);
    const dispatched = h.manager.listRuns().find((run) => run.id === webhook.id);
    expect(dispatched?.status).toBe("running");
    expect(dispatched?.holdReason).toBeUndefined();
  });

  it("replaces a stale engine hold with the hot-host reason", async () => {
    // The engine may have recovered.  While the host is what is parking the
    // webhook, the receipt names the host, through the same hold-reason
    // field a dead CLI uses.
    const h = harness();
    let hot = false;
    const hostReason = "Host is busy (load 12 per core, swap 91%)";
    h.options.hostHot = () => (hot ? hostReason : null);
    h.setCanStart(false);
    h.options.dispatchHoldReason = () => "DeepSeek Harness could not start 3 times in a row";
    const webhook = h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "classify this",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "wh-hold",
      receivedAt: 1,
    });
    await h.manager.tick();
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.holdReason)
      .toBe("DeepSeek Harness could not start 3 times in a row");
    hot = true;
    h.setCanStart(true);
    await h.manager.tick();
    const deferred = h.manager.listRuns().find((run) => run.id === webhook.id);
    expect(deferred?.status).toBe("queued");
    expect(deferred?.holdReason).toBe(hostReason);
    expect(h.emitted.some((event) => event.run?.holdReason === hostReason)).toBe(true);
    expect(h.triggerSources).toEqual([]);
  });

  it("measures hot-host defer cap from the first hot tick, not enqueue time", async () => {
    const h = harness();
    const logs: string[] = [];
    const hostReason = "Host is busy (load 12 per core, swap 91%)";
    const capMs = 5 * 60_000;
    h.options.log = (line) => logs.push(line);
    h.options.webhookHotDeferMaxMs = () => capMs;
    h.options.hostHot = () => hostReason;
    let busy = true;
    h.options.botState = () => (busy ? "busy" : "ready");
    const t0 = h.options.now!();
    const webhook = h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "classify this",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "wh-hot-since",
      receivedAt: t0,
    });
    await h.manager.tick();
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.status).toBe("queued");
    expect(h.started).toHaveLength(0);

    const hotAt = t0 + 10 * 60_000;
    h.setNow(hotAt);
    busy = false;
    await h.manager.tick();
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.hotDeferredAt).toBe(hotAt);
    expect(h.started).toHaveLength(0);

    h.setNow(hotAt + capMs - 1);
    await h.manager.tick();
    expect(h.started).toHaveLength(0);

    h.setNow(hotAt + capMs);
    await h.manager.tick();
    expect(h.triggerSources).toEqual(["webhook"]);
    expect(logs).toHaveLength(1);
    expect(logs[0]).toContain("waited 5 min");
  });

  it("does not probe the host while no webhook is queued", async () => {
    const h = harness();
    let probeCalls = 0;
    h.options.hostHot = () => {
      probeCalls += 1;
      return "Host is busy (load 4 per core, swap 90%)";
    };
    await h.manager.tick();
    expect(probeCalls).toBe(0);
  });

  it("dispatches a hot-deferred webhook after the max age, logs once, and clears the reason", async () => {
    const h = harness();
    const logs: string[] = [];
    const hostReason = "Host is busy (load 12 per core, swap 91%)";
    const capMs = 5 * 60_000;
    h.options.log = (line) => logs.push(line);
    h.options.webhookHotDeferMaxMs = () => capMs;
    h.options.hostHot = () => hostReason;
    const queuedAt = h.options.now!();
    const webhook = h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "classify this",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "wh-age",
      receivedAt: queuedAt,
    });
    await h.manager.tick();
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.holdReason).toBe(hostReason);
    expect(h.started).toHaveLength(0);

    h.setNow(queuedAt + capMs - 1);
    await h.manager.tick();
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.status).toBe("queued");
    expect(h.manager.listRuns().find((run) => run.id === webhook.id)?.holdReason).toBe(hostReason);
    expect(logs).toEqual([]);

    h.setNow(queuedAt + capMs);
    await h.manager.tick();
    const dispatched = h.manager.listRuns().find((run) => run.id === webhook.id);
    expect(dispatched?.status).toBe("running");
    expect(dispatched?.holdReason).toBeUndefined();
    expect(h.triggerSources).toEqual(["webhook"]);
    expect(logs).toHaveLength(1);
    expect(logs[0]).toContain("waited 5 min");
    expect(logs[0]).toContain("dispatching anyway");
    expect(logs[0]).toContain(hostReason);
    expect(logs[0]).toContain(webhook.id);
    await h.manager.tick();
    expect(logs).toHaveLength(1);
  });

  it("uses the 20 minute default when no deferral cap is configured", async () => {
    const h = harness();
    h.options.log = () => {};
    h.options.hostHot = () => "Host is busy (load 8 per core, swap 99%)";
    const queuedAt = h.options.now!();
    h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "classify this",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "wh-default",
      receivedAt: queuedAt,
    });
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    h.setNow(queuedAt + DEFAULT_WEBHOOK_HOT_DEFER_MS - 1);
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    h.setNow(queuedAt + DEFAULT_WEBHOOK_HOT_DEFER_MS);
    await h.manager.tick();
    expect(h.triggerSources).toEqual(["webhook"]);
    expect(DEFAULT_WEBHOOK_HOT_DEFER_MS).toBe(20 * 60_000);
  });

  it("still starts a scheduled run while the host is hot", async () => {
    const h = harness();
    const logs: string[] = [];
    h.options.log = (line) => logs.push(line);
    h.options.hostHot = () => "Host is busy (load 40 per core, swap 99%)";
    const lateAt = new Date(2026, 7, 17, 7, 55, 0).getTime();
    h.manager.create({
      name: "Late check",
      prompt: "Do the late thing",
      botId: "maus-7",
      schedule: { type: "once", at: lateAt },
    });
    await h.manager.tick();
    expect(h.started).toHaveLength(1);
    expect(h.triggerSources).toEqual(["schedule"]);
    expect(h.manager.listRuns()[0]?.holdReason).toBeUndefined();
    expect(logs).toEqual([]);
  });

  it("does not cancel an in-flight webhook when the host turns hot", async () => {
    const h = harness();
    let hot = false;
    h.options.hostHot = () => (hot ? "Host is busy (load 4 per core, swap 90%)" : null);
    h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "classify this",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "wh-1",
      receivedAt: 1,
    });
    await h.manager.tick();
    expect(h.manager.listRuns()[0]?.status).toBe("running");
    hot = true;
    h.setBot("busy");
    await h.manager.tick();
    expect(h.manager.listRuns()[0]?.status).toBe("running");
    expect(h.started).toHaveLength(1);
  });

  it("enriches legacy client schedules with the host zone without rewriting their stored semantics", () => {
    const h = harness(Date.parse("2026-09-14T12:00:00.000Z"));
    h.options.timeZone = () => "Europe/Athens";
    const created = h.manager.create({
      name: "Legacy local",
      prompt: "Check",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });

    expect(created.schedule).toEqual({ type: "daily", time: "09:00", weekdays: [1] });
    expect(h.manager.listRoutines()[0].schedule).toEqual({
      type: "daily",
      time: "09:00",
      weekdays: [1],
      timeZone: "Europe/Athens",
    });
    expect(h.manager.listRoutines()[0].scheduleTimeZoneSource).toBe("host");
    expect(h.emitted.at(-1)?.routine.schedule.timeZone).toBe("Europe/Athens");
    expect(h.emitted.at(-1)?.routine.scheduleTimeZoneSource).toBe("host");
    h.manager.flushNow();
    const disk = JSON.parse(readFileSync(h.options.file!, "utf8"));
    expect(disk.routines[0].schedule.timeZone).toBeUndefined();

    const clientCopy = h.manager.listRoutines()[0];
    if (clientCopy.schedule.type !== "daily") throw new Error("Expected a daily routine");
    const echoed = h.manager.update(created.id, {
      ...clientCopy,
      schedule: { ...clientCopy.schedule, time: "10:15" },
    });
    expect(echoed?.schedule).toEqual({ type: "daily", time: "10:15", weekdays: [1] });
    expect(h.manager.storedRoutineTimeZone(created.id)).toBeUndefined();
  });

  it("persists an explicit schedule zone and rejects an invalid one", () => {
    const h = harness(Date.parse("2026-09-14T12:00:00.000Z"));
    const created = h.manager.create({
      name: "Central",
      prompt: "Check",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1], timeZone: "America/Chicago" },
    });
    expect(created.nextRunAt).toBe(Date.parse("2026-09-14T14:00:00.000Z"));
    h.manager.flushNow();
    const reloaded = new RoutineManager(h.options).listRoutines()[0];
    expect(reloaded.schedule).toMatchObject({ timeZone: "America/Chicago" });
    const recased = h.manager.create({
      name: "Recased",
      prompt: "Check",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1], timeZone: "america/chicago" },
    });
    expect(recased.schedule).toMatchObject({ timeZone: "America/Chicago" });
    expect(reloaded.scheduleTimeZoneSource).toBe("stored");
    const updated = h.manager.update(created.id, {
      schedule: { type: "daily", time: "10:30", weekdays: [2] },
    });
    expect(updated?.schedule).toEqual({
      type: "daily",
      time: "10:30",
      weekdays: [2],
      timeZone: "America/Chicago",
    });
    expect(() => h.manager.update(created.id, {
      schedule: { type: "daily", time: "09:00", weekdays: [1], timeZone: "Mars/Olympus" },
    })).toThrow("Choose a valid timezone");
  });

  it.each([true, false])("keeps combined receipts pending until their owning execution settles (ok=%s)", async (ok) => {
    const h = harness();
    // Fence admission so multiple same-key deliveries stay queued (busy would
    // coalesce them into one deferred slot at enqueue time).
    h.setAdmitting(false);
    for (let i = 0; i < 3; i++) h.manager.enqueueWebhook({ webhookId: "combined-fixture", webhookName: "Combined fixture",
      prompt: `Synthetic delivery ${i}`, botId: "maus-1", runOn: "bot", deliveryId: `delivery-${i}`, receivedAt: 1000 + i });
    expect(h.manager.listRuns()).toHaveLength(3);
    h.setAdmitting(true);
    await h.manager.tick();
    h.setBot("busy");
    const pending = h.manager.listRuns();
    expect(pending.map((run) => run.status)).toEqual(["running", "running", "running"]);
    expect(pending.every((run) => run.finishedAt === undefined)).toBe(true);
    const owner = pending.find((run) => !run.coalescedInto)!;
    expect(pending.filter((run) => run.coalescedInto === owner.id)).toHaveLength(2);
    const base = { eventId: "event", provider: "claude" as const, providerInstanceId: "claude-fixture", threadId: owner.threadId!, createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, type: "session.started", sessionId: "fixture", model: "fixture-model" });
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok, stopReason: ok ? "end_turn" : "prompt_timeout", cost: 0.02 });
    const finished = h.manager.listRuns();
    expect(finished.every((run) => run.status === (ok ? "completed" : "failed"))).toBe(true);
    expect(finished.every((run) => run.outcomeCode === (ok ? "completed" : "timeout"))).toBe(true);
    expect(finished.every((run) => run.engineId === "claude-fixture" && run.model === "fixture-model")).toBe(true);
    expect(finished.reduce((sum, run) => sum + (run.cost ?? 0), 0)).toBe(0.02);
    expect(h.failed).toHaveLength(ok ? 0 : 1);
    h.manager.flushNow();
    expect(new RoutineManager(h.options).listRuns()).toEqual(finished);
  });

  it("keeps a run open across a failover and receipts it on the fallback's completion (E5)", async () => {
    const h = harness();
    h.setBot("busy");
    h.manager.enqueueWebhook({ webhookId: "failover-fixture", webhookName: "Failover fixture",
      prompt: "Synthetic delivery", botId: "maus-1", runOn: "bot", deliveryId: "delivery-fo", receivedAt: 1000 });
    await h.manager.tick();
    h.setBot("ready");
    await h.manager.tick();
    const run = h.manager.listRuns().find((r) => r.status === "running")!;
    const base = { eventId: "event", provider: "claude" as const, providerInstanceId: "claude-fixture", threadId: run.threadId!, createdAt: new Date().toISOString() };
    // the first engine's turn failed, but the failover pick already launched
    // a fallback: the run must not receipt failed yet
    const open = h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: false, stopReason: "quota_exceeded" }, { fallingOver: true });
    expect(open?.status).toBe("running");
    expect(h.manager.listRuns().find((r) => r.id === run.id)!.status).toBe("running");
    expect(h.failed).toHaveLength(0);
    // the fallback's own completion on the same thread receipts the run
    h.manager.handleRuntimeEvent({ ...base, providerInstanceId: "codex-fixture", type: "turn.completed", ok: true, stopReason: "end_turn", cost: 0.01 });
    const settled = h.manager.listRuns().find((r) => r.id === run.id)!;
    expect(settled.status).toBe("completed");
    expect(settled.engineId).toBe("codex-fixture");
    expect(settled.cost).toBe(0.01);
  });

  it("cancels the owning execution and all combined deliveries when any combined receipt is cancelled", async () => {
    const h = harness();
    h.setAdmitting(false);
    for (let i = 0; i < 2; i++) h.manager.enqueueWebhook({ webhookId: "combined-cancel", webhookName: "Cancel fixture",
      prompt: "Synthetic delivery", botId: "maus-1", runOn: "bot", deliveryId: `cancel-${i}`, receivedAt: i });
    h.setAdmitting(true);
    await h.manager.tick();
    const child = h.manager.listRuns().find((run) => run.coalescedInto)!;
    await h.manager.cancelRun(child.id);
    expect(h.manager.listRuns().every((run) => run.status === "cancelled" && run.outcomeCode === "cancelled")).toBe(true);
    expect(h.failed).toHaveLength(0);
  });
  it("coalesces webhook deliveries into one deferred slot while the bot is busy", async () => {
    const h = harness();
    h.setBot("busy");
    const first = h.manager.enqueueWebhook({
      webhookId: "ui-pass",
      webhookName: "GitHub UI Pass",
      prompt: "Review PR #1",
      botId: "designer",
      runOn: "bot",
      deliveryId: "d0",
      receivedAt: 1000,
    });
    const second = h.manager.enqueueWebhook({
      webhookId: "ui-pass",
      webhookName: "GitHub UI Pass",
      prompt: "Review PR #2",
      botId: "designer",
      runOn: "bot",
      deliveryId: "d1",
      receivedAt: 1001,
    });
    const third = h.manager.enqueueWebhook({
      webhookId: "ui-pass",
      webhookName: "GitHub UI Pass",
      prompt: "Review PR #3",
      botId: "designer",
      runOn: "bot",
      deliveryId: "d2",
      receivedAt: 1002,
    });
    expect(second.id).toBe(first.id);
    expect(third.id).toBe(first.id);
    const queued = h.manager.listRuns();
    expect(queued).toHaveLength(1);
    expect(queued[0]).toMatchObject({
      id: first.id,
      status: "queued",
      deliveryId: "d2",
      scheduledFor: 1000,
    });
    expect(queued[0]!.prompt).toContain("Review PR #3");
    expect(queued[0]!.prompt).toContain(BUSY_DEFER_NOTE);
    expect(h.started).toHaveLength(0);
    // A different trigger still gets its own deferred slot.
    const other = h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "check_run failed",
      botId: "designer",
      runOn: "bot",
      deliveryId: "c0",
      receivedAt: 1003,
    });
    expect(other.id).not.toBe(first.id);
    expect(h.manager.listRuns()).toHaveLength(2);
  });

  it("flushes the busy-deferred webhook slot when the bot becomes idle", async () => {
    const h = harness();
    h.setBot("busy");
    h.manager.enqueueWebhook({
      webhookId: "ui-pass",
      webhookName: "GitHub UI Pass",
      prompt: "Review PR #1",
      botId: "designer",
      runOn: "bot",
      deliveryId: "d0",
      receivedAt: 1000,
    });
    h.manager.enqueueWebhook({
      webhookId: "ui-pass",
      webhookName: "GitHub UI Pass",
      prompt: "Review PR #9",
      botId: "designer",
      runOn: "bot",
      deliveryId: "d9",
      receivedAt: 1009,
    });
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    expect(h.manager.listRuns()).toHaveLength(1);

    h.setBot("ready");
    await h.manager.tick();
    expect(h.started).toHaveLength(1);
    expect(h.started[0]!.prompt).toContain("Review PR #9");
    expect(h.started[0]!.prompt).toContain(BUSY_DEFER_NOTE);
    expect(h.manager.listRuns()).toMatchObject([{ status: "running", deliveryId: "d9" }]);
  });

  it("coalesces resource-trigger deliveries the same way while busy", async () => {
    const h = harness();
    h.setBot("busy");
    const first = h.manager.enqueueResource({
      triggerId: "disk-pressure",
      triggerName: "Disk pressure",
      prompt: "Disk at 90%",
      botId: "housekeeper",
      runOn: "bot",
      deliveryId: "r0",
      receivedAt: 2000,
    });
    const second = h.manager.enqueueResource({
      triggerId: "disk-pressure",
      triggerName: "Disk pressure",
      prompt: "Disk at 95%",
      botId: "housekeeper",
      runOn: "bot",
      deliveryId: "r1",
      receivedAt: 2001,
    });
    expect(second.id).toBe(first.id);
    expect(h.manager.listRuns()).toHaveLength(1);
    expect(h.manager.listRuns()[0]!.prompt).toContain("Disk at 95%");
    h.setBot("ready");
    await h.manager.tick();
    expect(h.started).toHaveLength(1);
    expect(h.started[0]!.prompt).toContain("Disk at 95%");
  });



  it("preserves due work while scheduler admission is fenced", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Deferred update-boundary run",
      prompt: "Run after admission resumes",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    h.setAdmitting(false);
    await h.manager.tick();
    expect(h.manager.listRuns()).toHaveLength(0);
    expect(h.started).toHaveLength(0);

    h.setAdmitting(true);
    await h.manager.tick();
    expect(h.manager.listRuns()).toHaveLength(1);
    expect(h.started).toHaveLength(1);
  });

  it("keeps a due run queued until its selected engine prerequisite arrives", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Encrypted engine run",
      prompt: "Run after the key is restored",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    h.setCanStart(false);
    await h.manager.tick();
    expect(h.manager.listRuns()).toMatchObject([{ status: "queued" }]);
    expect(h.started).toHaveLength(0);
    expect(h.taskTitles).toHaveLength(0);

    h.setCanStart(true);
    await h.manager.tick();
    expect(h.manager.listRuns()).toMatchObject([{ status: "running" }]);
    expect(h.started).toHaveLength(1);
  });

  it("does not apply a local engine prerequisite to a cloud routine", async () => {
    const h = harness();
    const admittedTargets: string[] = [];
    h.options.canStart = (_botId, _threadId, runOn) => {
      admittedTargets.push(runOn);
      return runOn === "cloud";
    };
    const routine = h.manager.create({
      name: "Cloud run",
      prompt: "Run in the cloud",
      botId: "maus-1",
      runOn: "cloud",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    expect(admittedTargets).toContain("cloud");
    expect(h.manager.listRuns()).toMatchObject([{ status: "running", runOn: "cloud" }]);
    expect(h.started).toHaveLength(1);
  });

  it("persists definitions separately from permanent run receipts", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Morning brief",
      prompt: "Summarize what changed",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();

    const routineFile = h.options.file;
    if (!routineFile) throw new Error("test harness did not configure routine persistence");
    let failureWasPersistedBeforeCallback = false;
    h.options.onRunFailed = (run) => {
      h.failed.push(run);
      // routines.json is no longer pretty-printed (HS4) — no space after the colon.
      failureWasPersistedBeforeCallback = readFileSync(routineFile, "utf8").includes('"status":"failed"');
    };
    h.manager.flushNow();
    const reloaded = new RoutineManager(h.options);
    expect(reloaded.listRoutines()).toHaveLength(1);
    expect(reloaded.listRuns()).toMatchObject([
      { routineId: routine.id, routineName: "Morning brief", status: "failed", threadId: "thread-1" },
    ]);
    // Reload recovery truthfully marks an in-process run as interrupted.
    expect(reloaded.listRuns()[0]!.error).toContain("restarted");
    expect(failureWasPersistedBeforeCallback).toBe(true);
    expect(h.failed).toMatchObject([
      {
        routineId: routine.id,
        routineName: "Morning brief",
        status: "failed",
        threadId: "thread-1",
        error: "BotFleet restarted while this routine was running",
      },
    ]);
  });

  it("persists confirmation receipts with the scheduler mutation and removes them after settlement", () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Before",
      prompt: "Review the queue",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    const request = {
      requestId: "request-update-1",
      messageId: "message-1",
      botId: "maus-1",
      threadId: "thread-1",
      action: "update" as const,
      fingerprintVersion: 1 as const,
      fingerprint: "a".repeat(64),
    };
    h.manager.update(routine.id, { name: "After" }, request);
    h.manager.flushNow();

    const reloaded = new RoutineManager(h.options);
    expect(reloaded.routineRequestReceipt(request.requestId)).toMatchObject({
      ...request,
      resultId: routine.id,
    });
    expect(reloaded.routineRequestReceiptOwners()).toEqual([{
      requestId: request.requestId,
      messageId: request.messageId,
      botId: request.botId,
      threadId: request.threadId,
    }]);
    expect(() => reloaded.update(routine.id, { name: "Never applied" }, {
      ...request,
      fingerprint: "b".repeat(64),
    })).toThrow(/does not match/);
    expect(reloaded.listRoutines()[0]!.name).toBe("After");

    expect(reloaded.reconcileRoutineRequestReceipts([request])).toBe(0);
    expect(reloaded.forgetRoutineRequestReceipt(request)).toBe(true);
    reloaded.flushNow();
    expect(new RoutineManager(h.options).routineRequestReceipt(request.requestId)).toBeNull();
  });

  it("removes unreachable recovery receipts when their conversation is deleted", () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Cleanup",
      prompt: "Clean unreachable confirmations",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    const request = {
      requestId: "request-orphaned-thread",
      messageId: "message-orphaned-thread",
      botId: "maus-1",
      threadId: "thread-deleted",
      action: "pause" as const,
      fingerprintVersion: 1 as const,
      fingerprint: "d".repeat(64),
    };
    h.manager.update(routine.id, { enabled: false }, request);

    expect(h.manager.forgetRoutineRequestReceiptsForThread("another-thread")).toBe(0);
    expect(h.manager.forgetRoutineRequestReceiptsForThread("thread-deleted")).toBe(1);
    h.manager.flushNow();
    expect(new RoutineManager(h.options).routineRequestReceipt(request.requestId)).toBeNull();
  });

  it("rolls back an uncommitted confirmation when the atomic file write fails", () => {
    const h = harness();
    const file = h.options.file!;
    // A directory at the destination makes the final atomic rename fail
    // after the temporary file has been written.
    mkdirSync(file);
    const request = {
      requestId: "request-create-write-failure",
      messageId: "message-write-failure",
      botId: "maus-1",
      threadId: "thread-1",
      action: "create" as const,
      fingerprintVersion: 1 as const,
      fingerprint: "c".repeat(64),
    };
    const input = {
      name: "Retry safely",
      prompt: "Check the queue",
      botId: "maus-1",
      schedule: { type: "daily" as const, time: "09:00", weekdays: [1] },
    };

    expect(() => h.manager.create(input, request)).toThrow();
    expect(h.manager.listRoutines()).toEqual([]);
    expect(h.manager.routineRequestReceipt(request.requestId)).toBeNull();
    expect(h.emitted).toEqual([]);

    rmSync(file, { recursive: true, force: true });
    rmSync(`${file}.tmp`, { force: true });
    const routine = h.manager.create(input, request);
    expect(h.manager.listRoutines()).toHaveLength(1);
    expect(h.manager.routineRequestReceipt(request.requestId)).toMatchObject({
      ...request,
      resultId: routine.id,
    });
  });

  it("queues behind a busy bot, then dispatches into a detached task", async () => {
    const h = harness();
    h.setBot("busy");
    const routine = h.manager.create({
      name: "Review queue",
      prompt: "Review the queue",
      botId: "maus-2",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
      durationMinutes: 45,
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]!.status).toBe("queued");
    expect(h.started).toHaveLength(0);

    h.setBot("ready");
    await h.manager.tick();
    expect(h.started).toEqual([{ botId: "maus-2", threadId: "thread-1", prompt: "Review the queue" }]);
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "running", threadId: "thread-1" });
    expect(h.manager.activeRunForBot("maus-2")?.threadId).toBe("thread-1");
    expect(h.manager.isActiveThread("thread-1")).toBe(true);
    expect(h.taskActivations).toEqual([false]);
  });

  it("reuses the previous thread for a later scheduled run of the same routine", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Morning brief",
      prompt: "Summarize overnight",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1, 2, 3, 4, 5] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "thread-1",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    expect(h.started).toEqual([{ botId: "maus-1", threadId: "thread-1", prompt: "Summarize overnight" }]);

    const again = h.manager.listRoutines()[0]!;
    h.setNow(again.nextRunAt!);
    await h.manager.tick();
    expect(h.started).toEqual([
      { botId: "maus-1", threadId: "thread-1", prompt: "Summarize overnight" },
      { botId: "maus-1", threadId: "thread-1", prompt: "Summarize overnight" },
    ]);
    expect(h.taskActivations).toEqual([false]);
    expect(h.manager.listRuns().map((run) => run.threadId)).toEqual(["thread-1", "thread-1"]);
  });

  it("cancels queued work when a routine is paused", async () => {
    const h = harness();
    h.setBot("busy");
    const routine = h.manager.create({
      name: "Pauseable check",
      prompt: "Check later",
      botId: "maus-2",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();

    h.manager.update(routine.id, { enabled: false });
    h.setBot("ready");
    await h.manager.tick();

    expect(h.manager.listRuns()[0]).toMatchObject({ status: "cancelled" });
    expect(h.started).toHaveLength(0);
  });

  it("snapshots queued instructions so later edits do not rewrite a receipt", async () => {
    const h = harness();
    h.setBot("busy");
    const routine = h.manager.create({
      name: "Original brief",
      prompt: "Use the original instructions",
      botId: "maus-2",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    h.manager.update(routine.id, { name: "Edited brief", prompt: "Use the new instructions" });

    h.setBot("ready");
    await h.manager.tick();

    expect(h.started[0]?.prompt).toBe("Use the original instructions");
    expect(h.manager.listRuns()[0]).toMatchObject({
      routineName: "Original brief",
      prompt: "Use the original instructions",
    });
  });

  it("snapshots and dispatches the selected execution machine", async () => {
    const h = harness();
    h.setBot("busy");
    const routine = h.manager.create({
      name: "VM review",
      prompt: "Review the project on the virtual machine",
      botId: "maus-cloud",
      runOn: "cloud",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    h.manager.update(routine.id, { runOn: "bot" });

    h.setBot("ready");
    await h.manager.tick();

    expect(h.runOns).toEqual(["cloud"]);
    expect(h.manager.listRuns()[0]).toMatchObject({ runOn: "cloud" });
    expect(h.manager.listRoutines()[0]).toMatchObject({ runOn: "bot" });
  });

  it("opens webhook jobs in the assigned bot's live chat", async () => {
    const h = harness();
    const receivedAt = new Date(2026, 7, 17, 8, 2).getTime();
    const queued = h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "New ticket",
      prompt: "Handle ticket 42",
      botId: "maus-webhook",
      runOn: "cloud",
      deliveryId: "delivery-42",
      receivedAt,
    });
    await h.manager.tick();

    expect(queued).toMatchObject({
      routineId: "hook-1",
      webhookId: "hook-1",
      deliveryId: "delivery-42",
      triggerSource: "webhook",
      scheduledFor: receivedAt,
    });
    expect(queued).not.toHaveProperty("durationMinutes");
    expect(h.started).toEqual([{ botId: "maus-webhook", threadId: "thread-1", prompt: "Handle ticket 42" }]);
    expect(h.runOns).toEqual(["cloud"]);
    expect(h.triggerSources).toEqual(["webhook"]);
    expect(h.taskActivations).toEqual([true]);
  });

  it("dispatches one-shot webhooks on a fresh thread and posts back to the owner", async () => {
    const h = harness();
    h.options.conversationMode = () => "projects";
    h.options.oneShotWakeForRun = () => true;
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Designer classify",
      prompt: "Classify this UI pass",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d-one-shot",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    expect(h.started).toHaveLength(1);
    expect(h.started[0].threadId).toBe("thread-2");
    expect(h.ephemeralFlags).toEqual([true]);
    const run = h.manager.listRuns().find((candidate) => candidate.deliveryId === "d-one-shot");
    expect(run?.ownerThreadId).toBe("thread-1");
    h.manager.handleRuntimeEvent(turnCompletedFixture("thread-2"));
    expect(h.deliveredEphemeral).toEqual([
      expect.objectContaining({
        ownerThreadId: "thread-1",
        ephemeralThreadId: "thread-2",
        ok: true,
      }),
    ]);
  });

  it("posts a one-shot failure to the owner when dispatch fails", async () => {
    const h = harness();
    h.options.conversationMode = () => "projects";
    h.options.oneShotWakeForRun = () => true;
    h.options.startTurn = async () => {
      throw new Error("engine offline");
    };
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Designer classify",
      prompt: "Classify",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d-dispatch-fail",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    expect(h.deliveredEphemeral).toEqual([
      expect.objectContaining({
        ownerThreadId: "thread-1",
        ok: false,
        error: expect.stringContaining("engine offline"),
      }),
    ]);
  });

  it("reuses the keyed one-shot workspace across deliveries", async () => {
    const h = harness();
    h.options.conversationMode = () => "projects";
    h.options.oneShotWakeForRun = () => true;
    for (const deliveryId of ["d1", "d2"]) {
      h.manager.enqueueWebhook({
        webhookId: "hook-1",
        webhookName: "Designer classify",
        prompt: `Wake ${deliveryId}`,
        botId: "maus-webhook",
        runOn: "bot",
        deliveryId,
        receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
      });
      await h.manager.tick();
      h.manager.handleRuntimeEvent(turnCompletedFixture(h.started.at(-1)!.threadId));
    }
    expect(h.started.map((row) => row.threadId)).toEqual(["thread-2", "thread-2"]);
    expect(h.taskActivations.filter(Boolean)).toHaveLength(1);
  });

  it("classifies a UI-pass webhook as one-shot and leaves a payload mention on another webhook alone", async () => {
    const h = harness();
    h.options.conversationMode = () => "projects";
    h.options.oneShotWakeForRun = (run) => wantsEphemeralDispatch({
      triggerSource: run.triggerSource,
      name: run.routineName,
      id: run.webhookId,
    });
    h.manager.enqueueWebhook({
      webhookId: "ui-pass",
      webhookName: "GitHub UI Pass",
      prompt: "Review PR #4",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "ui-1",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    h.manager.handleRuntimeEvent(turnCompletedFixture(h.started.at(-1)!.threadId));

    h.manager.enqueueWebhook({
      webhookId: "compile-gates",
      webhookName: "Compile gates",
      prompt: "check failed on a commit titled UI pass",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "cg-1",
      receivedAt: new Date(2026, 7, 17, 8, 3).getTime(),
    });
    await h.manager.tick();

    expect(h.ephemeralFlags).toEqual([true, false]);
    expect(h.started[0]?.threadId).not.toBe(h.started[1]?.threadId);
  });

  it("keeps every delivery of ONE webhook on that webhook's own thread", async () => {
    // it used to mint a task per delivery — a real fleet ended up with 146
    // one-message tasks on a single bot, most of them uptime pings
    const h = harness();
    for (const deliveryId of ["d1", "d2", "d3"]) {
      h.manager.enqueueWebhook({
        webhookId: "hook-1",
        webhookName: "UptimeRobot alerts",
        prompt: `Handle ${deliveryId}`,
        botId: "maus-webhook",
        runOn: "bot",
        deliveryId,
        receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
      });
      await h.manager.tick();
      // SAFETY: the manager reads only these fields off a completion frame.
      h.manager.handleRuntimeEvent({
        type: "turn.completed",
        threadId: "thread-1",
        ok: true,
        cost: 0,
        denials: [],
      } as any);
    }
    expect(h.started.map((row) => row.threadId)).toEqual(["thread-1", "thread-1", "thread-1"]);
    // and only the first delivery had to mint a task
    expect(h.taskActivations).toEqual([true]);
  });


  it("rolls an oversized automation thread onto a fresh task under the same key", async () => {
    const h = harness();
    h.options.conversationMode = () => "projects";
    // First delivery mints thread-1 and stamps webhook:hook-1.
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Compile gates",
      prompt: "Handle check 1",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d1",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "thread-1",
      ok: true,
      cost: 0,
      denials: [],
    } as any);

    const sizes = new Map<string, { turns: number; messages: number }>([
      ["thread-1", { turns: 400, messages: 50 }],
    ]);
    const rolledFrom: string[] = [];
    h.options.automationThreadSize = (_botId, threadId) => sizes.get(threadId) ?? { turns: 0, messages: 0 };
    h.options.shouldRolloverAutomation = (_botId, _threadId, size) => size.turns >= 300;
    h.options.rolloverAutomationTask = (_botId, automationKey, title, activate) => {
      rolledFrom.push(automationKey);
      // Mimic store.rolloverAutomationTask: clear key, mint, restamp.
      const prev = (h.options.taskForKey as any)(_botId, automationKey) as string | undefined;
      if (prev) {
        // Clear by rewriting the harness key map through stamp on a new id.
      }
      const created = h.options.createTask(_botId, title, activate, undefined)!;
      // Re-bind the key to the new thread (createTask without key + stamp).
      h.options.stampKey!(_botId, created.threadId, automationKey);
      sizes.set(created.threadId, { turns: 0, messages: 1 });
      return created;
    };

    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Compile gates",
      prompt: "Handle check 2",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d2",
      receivedAt: new Date(2026, 7, 17, 8, 3).getTime(),
    });
    await h.manager.tick();

    expect(rolledFrom).toEqual(["webhook:hook-1"]);
    expect(h.started.map((row) => row.threadId)).toEqual(["thread-1", "thread-2"]);
    // Subsequent delivery without oversized size stays on the rolled task.
    sizes.set("thread-2", { turns: 1, messages: 2 });
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "thread-2",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Compile gates",
      prompt: "Handle check 3",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d3",
      receivedAt: new Date(2026, 7, 17, 8, 4).getTime(),
    });
    await h.manager.tick();
    expect(h.started.map((row) => row.threadId)).toEqual(["thread-1", "thread-2", "thread-2"]);
    expect(rolledFrom).toEqual(["webhook:hook-1"]);
  });

  it("does not rollover while thresholds are unmet", async () => {
    const h = harness();
    h.options.conversationMode = () => "projects";
    h.options.automationThreadSize = () => ({ turns: 10, messages: 20 });
    h.options.shouldRolloverAutomation = () => false;
    let rolled = 0;
    h.options.rolloverAutomationTask = () => {
      rolled += 1;
      return null;
    };
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Small",
      prompt: "ping",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d1",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "thread-1",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Small",
      prompt: "pong",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d2",
      receivedAt: new Date(2026, 7, 17, 8, 3).getTime(),
    });
    await h.manager.tick();
    expect(rolled).toBe(0);
    expect(h.started.map((row) => row.threadId)).toEqual(["thread-1", "thread-1"]);
  });

  it("gives two different webhooks two different threads", async () => {
    // an uptime alert and a Sentry incident are not the same conversation,
    // which a single shared "Triggers" lane could not express
    const h = harness();
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "UptimeRobot alerts",
      prompt: "Handle ticket 42",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d1",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "thread-1",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    h.manager.enqueueWebhook({
      webhookId: "hook-2",
      webhookName: "Sentry incidents",
      prompt: "Handle page",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d2",
      receivedAt: new Date(2026, 7, 17, 8, 3).getTime(),
    });
    await h.manager.tick();
    const threads = h.started.map((row) => row.threadId);
    expect(threads).toHaveLength(2);
    expect(new Set(threads).size).toBe(2);
  });

  it("names the thread after the routine, not after the lane", async () => {
    const h = harness();
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "UptimeRobot alerts",
      prompt: "Handle ticket 42",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d1",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    // the person recognises "UptimeRobot alerts", not "Webhooks"
    expect(h.taskTitles).toContain("UptimeRobot alerts");
  });

  it("writes every event into the bot's one conversation in simple mode", async () => {
    const h = harness();
    h.options.conversationMode = () => "simple";
    h.options.defaultThread = () => "chat-thread";
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "New ticket",
      prompt: "Handle ticket 42",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d-simple",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    expect(h.started).toEqual([{ botId: "maus-webhook", threadId: "chat-thread", prompt: "Handle ticket 42" }]);
    expect(h.taskActivations).toEqual([]);
  });

  it("keeps every tick of ONE routine on that routine's thread", async () => {
    // a daily routine used to leave a task behind on every run: five days of
    // "Fleet PR Health Sweep" was five separate one-message conversations
    const h = harness();
    const morning = h.manager.create({
      name: "Morning brief",
      prompt: "Morning",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1, 2, 3, 4, 5] },
    });
    for (let day = 0; day < 3; day++) {
      h.setNow(h.manager.listRoutines().find((r) => r.id === morning.id)!.nextRunAt!);
      await h.manager.tick();
      // SAFETY: the manager reads only these fields off a completion frame.
      h.manager.handleRuntimeEvent({
        type: "turn.completed",
        threadId: "thread-1",
        ok: true,
        cost: 0,
        denials: [],
      } as any);
    }
    expect(h.started.map((row) => row.threadId)).toEqual(["thread-1", "thread-1", "thread-1"]);
    expect(h.taskTitles).toEqual(["Morning brief"]);
  });

  it("reuses a stamped key when it is the Simple-mode designated conversation", async () => {
    const h = harness();
    h.options.conversationMode = () => "simple";
    h.options.defaultThread = () => "chat-thread";
    const morning = h.manager.create({
      name: "Morning brief",
      prompt: "Morning",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1, 2, 3, 4, 5] },
    });
    h.setNow(morning.nextRunAt!);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "chat-thread",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    h.setNow(h.manager.listRoutines().find((r) => r.id === morning.id)!.nextRunAt!);
    await h.manager.tick();
    expect(h.started.map((row) => row.threadId)).toEqual(["chat-thread", "chat-thread"]);
    expect(h.taskTitles).toEqual([]);
  });

  it("keeps Simple-mode automation on the designated conversation instead of a hidden extra", async () => {
    const h = harness();
    h.options.conversationMode = () => "simple";
    h.options.defaultThread = () => "chat-thread";
    const hidden = new Set(["hidden-projects-thread"]);
    h.options.taskForKey = () => "hidden-projects-thread";
    h.options.taskExists = (_botId, threadId) => hidden.has(threadId);
    const activations: string[] = [];
    h.options.activateTask = (_botId, threadId) => {
      activations.push(threadId);
    };
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Sentry incidents",
      prompt: "Handle page",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d-hidden",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    expect(h.started).toEqual([{ botId: "maus-webhook", threadId: "chat-thread", prompt: "Handle page" }]);
    expect(activations).toEqual(["chat-thread"]);
    expect(activations).not.toContain("hidden-projects-thread");
  });

  it("live server wiring: simple mode webhook wake reuses bot.threadId without minting", async () => {
    const h = harness();
    h.options.conversationMode = () => "simple";
    h.options.defaultThread = () => "primary-thread";
    h.manager.enqueueWebhook({
      webhookId: "hook-sentry",
      webhookName: "Sentry",
      prompt: "Handle issue",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d-live-1",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    expect(h.started).toEqual([{ botId: "maus-webhook", threadId: "primary-thread", prompt: "Handle issue" }]);
    expect(h.taskTitles).toEqual([]);
  });

  it("reuses the bot's existing thread instead of minting one when defaultThread is set", async () => {
    const h = harness();
    h.options.conversationMode = () => "projects";
    h.options.defaultThread = () => "primary-thread";
    h.manager.enqueueWebhook({
      webhookId: "hook-sentry",
      webhookName: "Sentry",
      prompt: "Handle issue",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d-primary",
      receivedAt: new Date(2026, 7, 17, 8, 2).getTime(),
    });
    await h.manager.tick();
    expect(h.started).toEqual([{ botId: "maus-webhook", threadId: "primary-thread", prompt: "Handle issue" }]);
    expect(h.taskTitles).toEqual([]);

    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "primary-thread",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    h.manager.enqueueWebhook({
      webhookId: "hook-pd",
      webhookName: "PagerDuty",
      prompt: "Handle page",
      botId: "maus-webhook",
      runOn: "bot",
      deliveryId: "d-primary-2",
      receivedAt: new Date(2026, 7, 17, 8, 3).getTime(),
    });
    await h.manager.tick();
    expect(h.started.map((row) => row.threadId)).toEqual(["primary-thread", "primary-thread"]);
    expect(h.taskTitles).toEqual([]);
  });

  it("reuses the same thread for a later scheduled run when defaultThread is the primary", async () => {
    const h = harness();
    h.options.conversationMode = () => "simple";
    h.options.defaultThread = () => "primary-thread";
    const morning = h.manager.create({
      name: "Morning brief",
      prompt: "Morning",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1, 2, 3, 4, 5] },
    });
    h.setNow(morning.nextRunAt!);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "primary-thread",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    h.setNow(h.manager.listRoutines().find((r) => r.id === morning.id)!.nextRunAt!);
    await h.manager.tick();
    expect(h.started.map((row) => row.threadId)).toEqual(["primary-thread", "primary-thread"]);
    expect(h.taskTitles).toEqual([]);
  });

  it("gives two different routines two different threads", async () => {
    const h = harness();
    const morning = h.manager.create({
      name: "Morning brief",
      prompt: "Morning",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1, 2, 3, 4, 5] },
    });
    h.setNow(morning.nextRunAt!);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      type: "turn.completed",
      threadId: "thread-1",
      ok: true,
      cost: 0,
      denials: [],
    } as any);
    const evening = h.manager.create({
      name: "Evening sweep",
      prompt: "Evening",
      botId: "maus-1",
      schedule: { type: "daily", time: "18:00", weekdays: [1, 2, 3, 4, 5] },
    });
    h.setNow(evening.nextRunAt!);
    await h.manager.tick();
    const threads = h.started.map((row) => row.threadId);
    expect(new Set(threads).size).toBe(2);
    expect(h.started.map((row) => row.prompt)).toEqual(["Morning", "Evening"]);
    expect(h.taskTitles).toEqual(["Morning brief", "Evening sweep"]);
  });

  it("folds provider lifecycle events into the calendar receipt", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Ship report",
      prompt: "Write the report",
      botId: "maus-3",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const base = {
      eventId: "event-1",
      provider: "fake",
      threadId: "thread-1",
      createdAt: new Date(h.manager.listRuns()[0]!.startedAt!).toISOString(),
    };
    h.manager.handleRuntimeEvent({ ...base, type: "request.opened", requestType: "question", tool: "ask", summary: "Need a date" });
    expect(h.manager.listRuns()[0]!.status).toBe("waiting");
    h.manager.handleRuntimeEvent({ ...base, type: "request.resolved", behavior: "answer", source: "user" });
    h.manager.handleRuntimeEvent({ ...base, type: "item.completed", itemType: "assistant_text", text: "Report shipped." });
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: true, cost: 0.02 });

    expect(h.manager.listRuns()[0]).toMatchObject({
      status: "completed",
      output: "Report shipped.",
      cost: 0.02,
    });
  });

  it("reports a failed run once with its detached thread", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Broken report",
      prompt: "Write the report",
      botId: "maus-failed",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();

    h.manager.handleRuntimeEvent({
      eventId: "failed",
      provider: "fake",
      threadId: "thread-1",
      createdAt: new Date().toISOString(),
      type: "turn.completed",
      ok: false,
      stopReason: "provider crashed",
    });

    expect(h.failed).toMatchObject([
      {
        routineName: "Broken report",
        botId: "maus-failed",
        threadId: "thread-1",
        status: "failed",
        error: "provider crashed",
      },
    ]);
    expect(h.manager.listRuns()[0]).toMatchObject({ threadId: "thread-1", status: "failed" });

    h.manager.markSeen(h.failed[0].id);
    expect(h.failed).toHaveLength(1);
  });

  it("keeps a structured runtime failure when the terminal event has no reason", async () => {
    const h = harness();
    const routine = h.manager.create({ name: "Quota", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: 1 } });
    await h.manager.runNow(routine.id);
    await h.manager.tick();
    const base = { provider: "fake", threadId: "thread-1", createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, eventId: "error", type: "runtime.error", message: "quota_exhausted" });
    h.manager.handleRuntimeEvent({ ...base, eventId: "done", type: "turn.completed", ok: false, stopReason: null });
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "failed", outcomeCode: "quota_exhausted", failurePhase: "execution" });
  });

  it.each(["throw", "callback"])("records a %s dispatch failure without parsing upstream text", async (failure) => {
    const h = harness();
    h.options.startTurn = async (_bot, _thread, _prompt, _runOn, _source, reject) => {
      if (failure === "throw") throw new Error("opaque upstream failure");
      reject("opaque upstream failure");
    };
    const routine = h.manager.create({ name: "Dispatch", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: 1 } });
    await h.manager.runNow(routine.id);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "failed", outcomeCode: "dispatch_failed", failurePhase: "dispatch" });
    expect(h.failed).toHaveLength(1);
  });

  it("settles a run the stall watchdog stopped, and a late turn.completed cannot reopen it", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Nightly sweep",
      prompt: "Sweep the workspace",
      botId: "maus-stall",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]!.status).toBe("running");

    // the harness stopped a wedged turn: the same settle path the dispatch
    // failure uses, called from the watchdog instead of a provider event
    h.manager.failThread("thread-1", "no activity for 20 minutes — the turn was stopped", "timeout");
    expect(h.manager.listRuns()[0]).toMatchObject({
      status: "failed",
      error: "no activity for 20 minutes — the turn was stopped",
      outcomeCode: "timeout", failurePhase: "execution",
    });
    // an interrupted provider usually answers with its own terminal event
    // afterwards; that must neither reopen the receipt nor report it twice
    h.manager.handleRuntimeEvent({
      eventId: "late",
      provider: "fake",
      threadId: "thread-1",
      createdAt: new Date().toISOString(),
      type: "turn.completed",
      ok: false,
      stopReason: "cancelled",
    });
    expect(h.manager.listRuns()[0]).toMatchObject({
      status: "failed",
      error: "no activity for 20 minutes — the turn was stopped",
      outcomeCode: "timeout", failurePhase: "execution",
    });
    expect(h.failed).toHaveLength(1);
  });

  it("fails a run whose turn is gone and frees the webhook's pending slot", async () => {
    const start = new Date(2026, 7, 17, 8, 0, 0).getTime();
    const h = harness(start);
    h.manager.enqueueWebhook({
      webhookId: "hook-1",
      webhookName: "Deploy",
      prompt: "Deploy the build",
      botId: "maus-hook",
      runOn: "bot",
      deliveryId: "delivery-1",
      receivedAt: start,
    });
    await h.manager.tick();
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "running", threadId: "thread-1" });
    expect(h.manager.activeWebhookRunCount("hook-1")).toBe(1);

    // the bot settled without a turn.completed (a crash, a reload, a stall
    // the watchdog missed) — inside the grace the sweep leaves it alone
    h.setLive(false);
    h.setNow(start + 5_000);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]!.status).toBe("running");

    h.setNow(start + 31_000);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]).toMatchObject({
      status: "failed",
      error: "The bot stopped before this run finished",
      finishedAt: start + 31_000,
    });
    expect(h.manager.activeWebhookRunCount("hook-1")).toBe(0);
    expect(h.failed).toHaveLength(1);
  });

  it("leaves a run waiting on a person alone while its turn is live", async () => {
    const start = new Date(2026, 7, 17, 8, 0, 0).getTime();
    const h = harness(start);
    const routine = h.manager.create({
      name: "Ask first",
      prompt: "Check with the user",
      botId: "maus-wait",
      schedule: { type: "once", at: start },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      eventId: "ask",
      provider: "fake",
      threadId: "thread-1",
      createdAt: new Date(start).toISOString(),
      type: "request.opened",
      requestType: "permission",
      tool: "shell",
      summary: "rm -rf build",
    });
    expect(h.manager.listRuns()[0]!.status).toBe("waiting");

    // a person may take an hour to answer; a live turn is never an orphan
    h.setNow(start + 60 * 60_000);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]!.status).toBe("waiting");
    expect(h.failed).toHaveLength(0);
  });

  it("keeps recurring history while advancing the definition", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Daily check",
      prompt: "Check it",
      botId: "maus-4",
      schedule: { type: "daily", time: "08:05", weekdays: [1, 2, 3, 4, 5] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({
      eventId: "done",
      provider: "fake",
      threadId: "thread-1",
      createdAt: new Date().toISOString(),
      type: "turn.completed",
      ok: true,
    });

    expect(h.manager.listRuns()).toHaveLength(1);
    expect(h.manager.listRoutines()[0]!.nextRunAt).toBeGreaterThan(routine.nextRunAt!);
  });

  it("records a missed receipt instead of launching very stale work", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Old check",
      prompt: "Do the old thing",
      botId: "maus-5",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 1).getTime() },
    });
    h.setNow(routine.nextRunAt! + 13 * 60 * 60_000);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "missed" });
    expect(h.started).toHaveLength(0);
  });

  it("records a missed receipt for a once routine created with a long-past time", async () => {
    const h = harness();
    const staleAt = new Date(2026, 7, 16, 6, 0, 0).getTime();
    const routine = h.manager.create({
      name: "Stale check",
      prompt: "Do the stale thing",
      botId: "maus-6",
      schedule: { type: "once", at: staleAt },
    });
    expect(routine.nextRunAt).toBe(staleAt);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "missed", scheduledFor: staleAt });
    expect(h.started).toHaveLength(0);
  });

  it("runs a once routine created slightly late and records the original scheduled time", async () => {
    const h = harness();
    const lateAt = new Date(2026, 7, 17, 7, 55, 0).getTime();
    const routine = h.manager.create({
      name: "Late check",
      prompt: "Do the late thing",
      botId: "maus-7",
      schedule: { type: "once", at: lateAt },
    });
    expect(routine.nextRunAt).toBe(lateAt);
    await h.manager.tick();
    expect(h.started).toHaveLength(1);
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "running", scheduledFor: lateAt });
  });

  describe("turn-scoped Stop and cancellation", () => {
    it("drops a legacy botSnoozes latch on upgrade: the file loads, the schedule runs, and the field is never written again", async () => {
      // Stop used to persist a bot-wide latch here.  The settled contract
      // (docs/decisions/2026-11-23-stop-is-this-turn.md) is that Stop latches
      // nothing, so an install carrying the old field must unlatch itself:
      // the saved entry is ignored and the next save drops it.
      const h = harness();
      const routine = h.manager.create({
        name: "Compiler check",
        prompt: "Check compiler status",
        botId: "compiler-bot",
        schedule: { type: "daily", time: "09:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
      });
      h.manager.flushNow();
      const legacy = JSON.parse(readFileSync(h.options.file!, "utf8"));
      legacy.botSnoozes = { "compiler-bot": null, "gone-bot": 9999999999999 };
      writeFileSync(h.options.file!, JSON.stringify(legacy));

      const upgraded = new RoutineManager(h.options);
      const due = routine.nextRunAt!;
      h.setNow(due + 1000);
      await upgraded.tick();
      // The latch the old build saved holds nothing: the schedule dispatches.
      expect(h.started).toHaveLength(1);
      expect(upgraded.listRuns()[0]).toMatchObject({ status: "running", scheduledFor: due });

      upgraded.flushNow();
      const saved = readFileSync(h.options.file!, "utf8");
      expect(saved).not.toContain("botSnoozes");
    });

    it("cancels all queued, running, and waiting runs for a bot", async () => {
      const h = harness();
      const r1 = h.manager.enqueueWebhook({
        webhookId: "wh-1",
        webhookName: "Hook 1",
        prompt: "Run 1",
        botId: "compiler-bot",
        runOn: "bot",
        deliveryId: "del-1",
        receivedAt: Date.now(),
      });
      const r2 = h.manager.enqueueWebhook({
        webhookId: "wh-2",
        webhookName: "Hook 2",
        prompt: "Run 2",
        botId: "compiler-bot",
        runOn: "bot",
        deliveryId: "del-2",
        receivedAt: Date.now(),
      });
      const rOther = h.manager.enqueueWebhook({
        webhookId: "wh-3",
        webhookName: "Hook 3",
        prompt: "Run Other",
        botId: "other-bot",
        runOn: "bot",
        deliveryId: "del-3",
        receivedAt: Date.now(),
      });

      expect(h.manager.listRuns().filter((r) => r.botId === "compiler-bot" && ["queued", "running"].includes(r.status))).toHaveLength(2);

      const cancelled = await h.manager.cancelAllRunsForBot("compiler-bot");
      expect(cancelled).toHaveLength(2);
      expect(cancelled.map((r) => r.id)).toEqual([r1.id, r2.id]);
      expect(h.manager.listRuns().find((r) => r.id === r1.id)?.status).toBe("cancelled");
      expect(h.manager.listRuns().find((r) => r.id === r2.id)?.status).toBe("cancelled");
      expect(h.manager.listRuns().find((r) => r.id === rOther.id)?.status).not.toBe("cancelled");
    });

    it("requeues cancelled runs after a manual runNow", async () => {
      const h = harness();
      const routine = h.manager.create({
        name: "Build",
        prompt: "Build",
        botId: "compiler-bot",
        schedule: { type: "daily", time: "09:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
      });

      const run = h.manager.runNow(routine.id);
      expect(run).not.toBeNull();

      const cancelled = await h.manager.cancelAllRunsForBot("compiler-bot");
      expect(cancelled).toHaveLength(1);
      expect(h.manager.listRuns()[0]?.status).toBe("cancelled");

      const requeued = h.manager.requeueRun(run!.id);
      expect(requeued).toBe(true);
      expect(h.manager.listRuns()[0]?.status).toBe("queued");
    });

    it("never requeues a run that is already running again", async () => {
      // An update's rollback requeues the runs its forced quiesce cancelled.
      // A run something else already restarted (a release that resumed it
      // first) is running, and queueing it again would run it twice.
      const h = harness();
      h.manager.enqueueWebhook({
        webhookId: "compile-gates",
        webhookName: "Compile gates",
        prompt: "classify this",
        botId: "maus-1",
        runOn: "bot",
        deliveryId: "wh-requeue",
        receivedAt: 1,
      });
      await h.manager.tick();
      const run = h.manager.listRuns()[0]!;
      expect(run.status).toBe("running");
      expect(h.manager.requeueRun(run.id)).toBe(false);
      expect(h.manager.listRuns()[0]?.status).toBe("running");
      expect(h.started).toHaveLength(1);

      await h.manager.cancelRun(run.id);
      expect(h.manager.requeueRun(run.id)).toBe(true);
      expect(h.manager.listRuns()[0]?.status).toBe("queued");
      // Queued is not cancelled either: a second requeue is a no-op.
      expect(h.manager.requeueRun(run.id)).toBe(false);
    });

  });
});

describe("Sentry Crons check-ins", () => {
  it("opens a check-in only for a genuine schedule-triggered dispatch, and closes it on success", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Housekeeper sweep",
      prompt: "check disk and RAM",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();

    expect(h.checkInStarts).toHaveLength(1);
    expect(h.checkInStarts[0].run.routineId).toBe(routine.id);
    expect(h.checkInStarts[0].routine.id).toBe(routine.id);
    const run = h.manager.listRuns()[0]!;
    expect(run.sentryCheckInId).toBe("check-in-1");

    const base = { eventId: "e", provider: "claude" as const, threadId: run.threadId!, createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: true, stopReason: "end_turn" });

    expect(h.checkInFinishes).toHaveLength(1);
    expect(h.checkInFinishes[0]).toMatchObject({ checkInId: "check-in-1", ok: true });
  });

  it("closes the check-in with ok:false when the turn fails", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Monitor sweep",
      prompt: "check uptime",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const run = h.manager.listRuns()[0]!;

    const base = { eventId: "e", provider: "claude" as const, threadId: run.threadId!, createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: false, stopReason: "prompt_timeout" });

    expect(h.checkInFinishes).toHaveLength(1);
    expect(h.checkInFinishes[0]).toMatchObject({ checkInId: "check-in-1", ok: false });
  });

  it("closes the check-in with ok:false for an orphaned run the stall sweep gives up on", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Deployer sweep",
      prompt: "ship it",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    h.setLive(false);
    h.setNow(h.options.now!() + 6 * 60_000);
    await h.manager.tick();

    expect(h.checkInFinishes).toHaveLength(1);
    expect(h.checkInFinishes[0]).toMatchObject({ checkInId: "check-in-1", ok: false });
  });

  it("closes the check-in with ok:false when a running scheduled run is cancelled", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Cancel sweep",
      prompt: "check disk",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const run = h.manager.listRuns()[0]!;

    await h.manager.cancelRun(run.id);
    const base = { eventId: "e", provider: "claude" as const, threadId: run.threadId!, createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: false, stopReason: "interrupted" });

    expect(h.checkInFinishes).toHaveLength(1);
    expect(h.checkInFinishes[0]).toMatchObject({ checkInId: "check-in-1", ok: false });
  });

  it("closes the check-in with ok:false for a run recovered after a restart", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Restart sweep",
      prompt: "check uptime",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    expect(h.manager.listRuns()[0]!.sentryCheckInId).toBe("check-in-1");
    h.manager.flushNow();

    const reloaded = new RoutineManager(h.options);

    expect(reloaded.listRuns()[0]).toMatchObject({ status: "failed", outcomeCode: "runtime_restart" });
    expect(h.checkInFinishes).toHaveLength(1);
    expect(h.checkInFinishes[0]).toMatchObject({ checkInId: "check-in-1", ok: false });
  });

  it("preserves interrupted scheduler evidence and check-ins in a passive placement bridge", async () => {
    const h = harness();
    const routine = h.manager.create({ name: "Held bridge", prompt: "never rerun", botId: "maus-1", schedule: { type: "daily", time: "09:00", weekdays: [1] } });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick(); h.manager.flushNow(); h.manager.stop();
    const before = readFileSync(h.options.file!);
    const started = h.started.length;
    const options = { ...h.options, passive: true };
    const bridge = new RoutineManager(options);
    options.passive = false;
    bridge.start(); await bridge.tick(); bridge.stop();
    expect(bridge.listRuns()[0]).toMatchObject({ status: "running", sentryCheckInId: "check-in-1" });
    expect(h.started).toHaveLength(started);
    expect(h.checkInFinishes).toHaveLength(0);
    expect(readFileSync(h.options.file!)).toEqual(before);
  });

  it("persists pendingClose until Sentry delivery confirmation, then deletes it", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Pending close test",
      prompt: "do work",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const run = h.manager.listRuns()[0]!;

    const base = { eventId: "e", provider: "claude" as const, threadId: run.threadId!, createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: true, stopReason: "end_turn" });

    // pendingClose is set on the completed run immediately
    const completedRun = h.manager.listRuns()[0]!;
    expect(completedRun.pendingClose).toEqual({
      status: "ok",
      attempts: 0,
      checkInId: "check-in-1",
    });

    // When delivery is confirmed, pendingClose is deleted
    expect(h.checkInFinishes).toHaveLength(1);
    h.checkInFinishes[0].onSettled?.(true);

    const deliveredRun = h.manager.listRuns()[0]!;
    expect(deliveredRun.pendingClose).toBeUndefined();
  });

  it("increments pendingClose attempt count when delivery fails", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Pending close retry test",
      prompt: "do work",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const run = h.manager.listRuns()[0]!;

    const base = { eventId: "e", provider: "claude" as const, threadId: run.threadId!, createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: true, stopReason: "end_turn" });

    expect(h.checkInFinishes).toHaveLength(1);
    // Notify failure
    h.checkInFinishes[0].onSettled?.(false);

    const failedRun = h.manager.listRuns()[0]!;
    expect(failedRun.pendingClose).toEqual({
      status: "ok",
      attempts: 1,
      checkInId: "check-in-1",
    });
  });

  it("reconciles unclosed check-ins on manager restart", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Reconcile test",
      prompt: "do work",
      botId: "maus-1",
      schedule: { type: "daily", time: "09:00", weekdays: [1] },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const run = h.manager.listRuns()[0]!;

    const base = { eventId: "e", provider: "claude" as const, threadId: run.threadId!, createdAt: new Date().toISOString() };
    h.manager.handleRuntimeEvent({ ...base, type: "turn.completed", ok: true, stopReason: "end_turn" });

    // Flush to disk with pendingClose still set (simulating a crash/restart before delivery settled)
    h.manager.flushNow();
    expect(h.checkInFinishes).toHaveLength(1);

    // Boot a new RoutineManager from the same disk state
    const reloadedFinishes: Array<{ run: any; checkInId: string; ok: boolean; onSettled?: (delivered: boolean) => void }> = [];
    const reloadedOptions = {
      ...h.options,
      checkInFinish: (r: any, checkInId: string, ok: boolean, onSettled?: (d: boolean) => void) => {
        reloadedFinishes.push({ run: { ...r }, checkInId, ok, onSettled });
      },
    };
    const reloaded = new RoutineManager(reloadedOptions);

    // Reconciled the completed run's pendingClose on boot!
    expect(reloadedFinishes).toHaveLength(1);
    expect(reloadedFinishes[0]).toMatchObject({
      checkInId: "check-in-1",
      ok: true,
    });

    // Settle delivery on the reloaded manager
    reloadedFinishes[0].onSettled?.(true);
    expect(reloaded.listRuns()[0]!.pendingClose).toBeUndefined();
  });

  it("never opens a check-in for a webhook, resource, or manual dispatch", async () => {
    const h = harness();
    h.manager.enqueueWebhook({
      webhookId: "wh-1",
      webhookName: "Fixture hook",
      prompt: "handle delivery",
      botId: "maus-1",
      runOn: "bot",
      deliveryId: "delivery-1",
      receivedAt: 1,
    });
    await h.manager.tick();
    expect(h.checkInStarts).toHaveLength(0);

    const routine = h.manager.create({
      name: "Manual-only routine",
      prompt: "run when asked",
      botId: "maus-1",
      schedule: { type: "once", at: h.options.now!() + 60_000 },
    });
    h.manager.runNow(routine.id);
    await h.manager.tick();
    expect(h.checkInStarts).toHaveLength(0);
  });

  it("hands the live routine (including its schedule) to checkInStart — whether a schedule is recurring enough to watch is the callback's call, not routines.ts's", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "One-time reminder",
      prompt: "do the thing once",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    expect(h.started).toHaveLength(1);
    expect(h.checkInStarts).toHaveLength(1);
    expect(h.checkInStarts[0].routine.schedule).toEqual({ type: "once", at: routine.nextRunAt });
  });
});

describe("setup-class failures", () => {
  async function dispatchOnce() {
    const h = harness();
    const routine = h.manager.create({
      name: "Compile gates",
      prompt: "Run the gate",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    return { h, run: h.manager.listRuns()[0] };
  }

  const base = (threadId: string) => ({
    eventId: "event",
    provider: "dshAgent" as const,
    providerInstanceId: "dsh-fixture",
    threadId,
    createdAt: new Date().toISOString(),
  });

  it("files a setup spawn failure as engine_unavailable, not a generic dispatch failure", async () => {
    // The signal used to be written as `outcomeCode: "auth_required"` and then
    // looked up through the failure-code table, where `spawn_error` won — so
    // the most common doomed-engine failure was receipted as a transient
    // dispatch error, which is exactly the thing a timer keeps retrying.
    const { h, run } = await dispatchOnce();
    h.manager.handleRuntimeEvent({ ...base(run.threadId!), type: "runtime.error", message: "spawn dsh-agent ENOENT", setup: true } as any);
    h.manager.handleRuntimeEvent({ ...base(run.threadId!), type: "turn.completed", ok: false, stopReason: "spawn_error", cost: null } as any);
    const [finished] = h.manager.listRuns();
    expect(finished.status).toBe("failed");
    expect(finished.outcomeCode).toBe("engine_unavailable");
    expect(finished.failurePhase).toBe("dispatch");
    expect(finished.setupFailed).toBe(true);
  });

  it("leaves a non-setup spawn failure as dispatch_failed", async () => {
    // Same stop reason, different fact: nothing here says the engine cannot
    // start, so it must not be read as a dead engine.
    const { h, run } = await dispatchOnce();
    h.manager.handleRuntimeEvent({ ...base(run.threadId!), type: "runtime.error", message: "spawn dsh-agent" } as any);
    h.manager.handleRuntimeEvent({ ...base(run.threadId!), type: "turn.completed", ok: false, stopReason: "spawn_error", cost: null } as any);
    const [finished] = h.manager.listRuns();
    expect(finished.outcomeCode).toBe("dispatch_failed");
    expect(finished.setupFailed).toBe(false);
  });

  it("files a spent round budget as budget_exhausted rather than a crash", async () => {
    const { h, run } = await dispatchOnce();
    h.manager.handleRuntimeEvent({ ...base(run.threadId!), type: "turn.completed", ok: false, stopReason: "tool_round_limit", cost: 0.01 } as any);
    const [finished] = h.manager.listRuns();
    expect(finished.outcomeCode).toBe("budget_exhausted");
    expect(finished.failurePhase).toBe("execution");
  });

  it("clears the setup mark on a successful turn so it cannot leak to the next run", async () => {
    const { h, run } = await dispatchOnce();
    h.manager.handleRuntimeEvent({ ...base(run.threadId!), type: "runtime.error", message: "flaky", setup: true } as any);
    h.manager.handleRuntimeEvent({ ...base(run.threadId!), type: "turn.completed", ok: true, stopReason: "end_turn", cost: 0.01 } as any);
    const [finished] = h.manager.listRuns();
    expect(finished.status).toBe("completed");
    expect(finished.setupFailed).toBe(false);
  });
});

describe("acknowledge the whole failure backlog", () => {
  /** One run per terminal status the badge can be counting, so the assertion
   *  is about which runs get cleared and not just about the happy path. */
  async function backlog() {
    const h = harness();
    const start = new Date(2026, 7, 17, 8, 0, 0).getTime();
    let now = start;
    const advance = (value: number) => { now = value; h.setNow(value); };
    const soon = () => now + 60_000;

    // Missed: a once-routine the computer slept through.
    h.manager.create({ name: "Offline brief", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: start } });
    advance(start + 20 * 3_600_000);
    await h.manager.tick();

    // Failed, and one already acknowledged by opening it in the calendar.
    const failing = h.manager.create({ name: "Broken report", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: soon() } });
    await h.manager.runNow(failing.id);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({ eventId: "e1", provider: "fake", threadId: "thread-1", createdAt: new Date().toISOString(), type: "turn.completed", ok: false, stopReason: "provider crashed" });
    const acknowledged = h.manager.create({ name: "Handled failure", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: soon() } });
    await h.manager.runNow(acknowledged.id);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({ eventId: "e2", provider: "fake", threadId: "thread-2", createdAt: new Date().toISOString(), type: "turn.completed", ok: false, stopReason: "provider crashed" });
    h.manager.markSeen(h.manager.listRuns().find((run) => run.threadId === "thread-2")!.id);

    // Completed, and one still in flight: neither is a failure.
    const working = h.manager.create({ name: "Fine report", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: soon() } });
    await h.manager.runNow(working.id);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({ eventId: "e3", provider: "fake", threadId: "thread-3", createdAt: new Date().toISOString(), type: "turn.completed", ok: true, cost: 0.01 });
    const inFlight = h.manager.create({ name: "Still going", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: soon() } });
    await h.manager.runNow(inFlight.id);
    await h.manager.tick();

    return { h, soon };
  }

  it("clears every unseen failure and nothing else", async () => {
    const { h } = await backlog();
    const before = h.manager.listRuns().filter((run) => ["failed", "missed"].includes(run.status));
    expect(before.filter((run) => !run.seenAt)).toHaveLength(2);

    const result = h.manager.markAllSeen();
    expect(result.acknowledged).toBe(2);
    expect(result.runs.map((run) => run.status).sort()).toEqual(["failed", "missed"]);
    expect(result.runs.every((run) => typeof run.seenAt === "number")).toBe(true);

    const after = new Map(h.manager.listRuns().map((run) => [run.id, run]));
    expect([...after.values()].filter((run) => ["failed", "missed"].includes(run.status) && !run.seenAt)).toHaveLength(0);
    expect([...after.values()].filter((run) => run.status === "completed")).toHaveLength(1);
    expect([...after.values()].filter((run) => ["running", "waiting"].includes(run.status))).toHaveLength(1);
  });

  it("keeps history: acknowledging stamps a time, it never deletes a run", async () => {
    const { h } = await backlog();
    const countBefore = h.manager.listRuns().length;
    h.manager.markAllSeen();
    expect(h.manager.listRuns()).toHaveLength(countBefore);
    const missed = h.manager.listRuns().find((run) => run.status === "missed")!;
    expect(missed.error).toContain("offline");
    expect(missed.seenAt).toBeGreaterThan(0);
  });

  it("is idempotent and raises nothing the second time", async () => {
    const { h } = await backlog();
    h.manager.markAllSeen();
    h.emitted.length = 0;
    expect(h.manager.markAllSeen().acknowledged).toBe(0);
    expect(h.emitted).toHaveLength(0);
  });

  it("leaves a later failure counting again", async () => {
    const { h, soon } = await backlog();
    h.manager.markAllSeen();
    const later = h.manager.create({ name: "New breakage", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: soon() } });
    await h.manager.runNow(later.id);
    await h.manager.tick();
    h.manager.handleRuntimeEvent({ eventId: "e4", provider: "fake", threadId: "thread-4", createdAt: new Date().toISOString(), type: "turn.completed", ok: false, stopReason: "provider crashed" });

    expect(h.manager.listRuns().filter((run) => ["failed", "missed"].includes(run.status) && !run.seenAt)).toHaveLength(1);
  });

  it("persists the acknowledgement across a reload", async () => {
    const { h } = await backlog();
    h.manager.markAllSeen();
    h.manager.flushNow();
    const reloaded = new RoutineManager(h.options);
    const acknowledged = reloaded.listRuns().filter((run) => ["failed", "missed"].includes(run.status) && run.seenAt);
    expect(acknowledged).toHaveLength(3);
    // The one run still in flight is a different story: boot recovery turns
    // it into a fresh runtime_restart failure, which has never been
    // acknowledged and must keep counting.  That is the "reappears on the
    // next error" half of the contract, arriving from the server rather than
    // from a trigger.
    const fresh = reloaded.listRuns().filter((run) => ["failed", "missed"].includes(run.status) && !run.seenAt);
    expect(fresh).toHaveLength(1);
    expect(fresh[0]).toMatchObject({ routineName: "Still going", outcomeCode: "runtime_restart" });
  });
});

describe("acknowledge one trigger without touching another", () => {
  /** Fail one delivery and return its run.  A webhook and a resource firing
   *  both carry their trigger's id in `webhookId`, so the sweep is only
   *  trustworthy if it is keyed on the same field the client groups by. */
  async function failDelivery(h: ReturnType<typeof harness>, deliveryId: string) {
    await h.manager.tick();
    const run = h.manager.listRuns().find((r) => r.deliveryId === deliveryId)!;
    expect(run.status).toBe("running");
    h.manager.handleRuntimeEvent({
      eventId: `e-${deliveryId}`, provider: "fake", threadId: run.threadId!,
      createdAt: new Date().toISOString(), type: "turn.completed", ok: false, stopReason: "provider crashed",
    });
    return run;
  }

  const unseenFor = (h: ReturnType<typeof harness>) =>
    h.manager.listRuns().filter((run) => ["failed", "missed"].includes(run.status) && !run.seenAt);

  it("clears only the named trigger", async () => {
    const h = harness();
    const hook = (id: string, name: string, deliveryId: string) => h.manager.enqueueWebhook({
      webhookId: id, webhookName: name, prompt: "Fixture", botId: "bot", runOn: "bot", deliveryId, receivedAt: 1,
    });

    hook("hook-a", "Hook A", "a1");
    await failDelivery(h, "a1");
    hook("hook-a", "Hook A", "a2");
    await failDelivery(h, "a2");
    hook("hook-b", "Hook B", "b1");
    await failDelivery(h, "b1");
    expect(unseenFor(h)).toHaveLength(3);

    const result = h.manager.markAllSeen({ triggerId: "hook-a" });
    expect(result.acknowledged).toBe(2);
    expect(result.runs.every((run) => run.webhookId === "hook-a")).toBe(true);
    expect(unseenFor(h).map((run) => run.deliveryId)).toEqual(["b1"]);
  });

  it("does not sweep a resource trigger with a webhook id", async () => {
    const h = harness();
    h.manager.enqueueWebhook({ webhookId: "shared-id", webhookName: "Hook", prompt: "Fixture", botId: "bot", runOn: "bot", deliveryId: "w1", receivedAt: 1 });
    await failDelivery(h, "w1");
    h.manager.enqueueResource({ triggerId: "shared-id", triggerName: "Disk Watch", prompt: "Fixture", botId: "bot", runOn: "bot", deliveryId: "r1", receivedAt: 1 });
    await failDelivery(h, "r1");
    expect(unseenFor(h)).toHaveLength(2);

    // Both kinds of run carry the trigger id in `webhookId`, so the badge the
    // Webhooks panel clears sends the source too.  Without it, acknowledging
    // one badge would silently clear the other's failures.
    const webhookSweep = h.manager.markAllSeen({ triggerId: "shared-id", triggerSource: "webhook" });
    expect(webhookSweep.acknowledged).toBe(1);
    expect(webhookSweep.runs[0]).toMatchObject({ deliveryId: "w1", triggerSource: "webhook" });
    expect(unseenFor(h).map((run) => run.deliveryId)).toEqual(["r1"]);

    expect(h.manager.markAllSeen({ triggerId: "shared-id", triggerSource: "resource" }).acknowledged).toBe(1);
    expect(unseenFor(h)).toHaveLength(0);
  });

  it("leaves a scheduled routine's failure alone", async () => {
    const h = harness();
    const routine = h.manager.create({ name: "Nightly", prompt: "Fixture", botId: "bot", schedule: { type: "once", at: 1 } });
    h.setNow(new Date(2026, 7, 17, 8, 0, 0).getTime() + 20 * 3_600_000);
    await h.manager.tick();
    const missed = h.manager.listRuns().find((run) => run.routineId === routine.id)!;
    expect(missed.status).toBe("missed");
    expect(missed.webhookId).toBeUndefined();

    h.manager.markAllSeen({ triggerId: "hook-a" });
    expect(unseenFor(h).map((run) => run.id)).toEqual([missed.id]);
  });

  it("is idempotent per trigger", async () => {
    const h = harness();
    h.manager.enqueueWebhook({ webhookId: "hook-a", webhookName: "Hook A", prompt: "Fixture", botId: "bot", runOn: "bot", deliveryId: "a1", receivedAt: 1 });
    await failDelivery(h, "a1");
    expect(h.manager.markAllSeen({ triggerId: "hook-a" }).acknowledged).toBe(1);
    h.emitted.length = 0;
    expect(h.manager.markAllSeen({ triggerId: "hook-a" }).acknowledged).toBe(0);
    expect(h.emitted).toHaveLength(0);
  });
});

describe("a held run explains itself", () => {
  /** A routine that is due, with canStart refusing and a reason to give.
   *  Accepts either a fixed string or the real three-argument signature, so a
   *  test can assert on the thread and destination it was handed. */
  async function held(
    reason?: string | RoutineManagerOptions["dispatchHoldReason"],
  ) {
    const h = harness();
    h.setCanStart(false);
    h.options.dispatchHoldReason = typeof reason === "function" ? reason : () => reason;
    const routine = h.manager.create({
      name: "Compile gates",
      prompt: "Run the gate",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    return h;
  }

  it("records WHY a run is queued instead of sitting there looking stuck", async () => {
    // The failure this fixes, end to end. A dead engine made canStart return
    // false, the scheduler did `continue`, and the run sat QUEUED with nothing
    // to read: the receipt said "queued", nothing said the engine was dead, and
    // the only symptom was automation that had stopped.
    const h = await held("DeepSeek Harness could not start 3 times in a row");
    const [run] = h.manager.listRuns();
    expect(run.status).toBe("queued");
    expect(run.holdReason).toBe("DeepSeek Harness could not start 3 times in a row");
    expect(h.started).toHaveLength(0);
    expect(h.failed).toHaveLength(0);
  });

  it("emits and persists the reason, so a client can read it", async () => {
    // A reason set in memory only is not a reason: on restart it is gone, and
    // the receipt a person opens never saw it.
    const h = await held("Grok is waiting on a credential");
    expect(h.emitted.some((event) => (event as { run?: { holdReason?: string } }).run?.holdReason))
      .toBe(true);
    h.manager.flushNow();
    expect(new RoutineManager(h.options).listRuns()[0].holdReason).toBe("Grok is waiting on a credential");
  });

  it("passes the run's own destination, so a cloud run is judged as cloud", async () => {
    // The P1 this replaced. botState has no runOn, so evaluating the hold there
    // hardcoded "bot" and put the local spend ceiling in front of CLOUD runs.
    const seen: string[] = [];
    const h = await held((_botId: string, _threadId: string | undefined, runOn: RoutineRunOn) => {
      seen.push(runOn);
      return `held for ${runOn}`;
    });
    expect(seen).toContain("bot");
    expect(h.manager.listRuns()[0].holdReason).toBe("held for bot");
  });

  it("keeps the reason current as the cause changes", async () => {
    // A stale reason is worse than none: it names an engine that is fine now
    // and sends the reader to reinstall a working CLI.
    const h = harness();
    const reasons = ["dsh-agent could not start 3 times in a row", "Grok is waiting on a credential"];
    let call = 0;
    h.setCanStart(false);
    h.options.dispatchHoldReason = () => reasons[Math.min(call++, reasons.length - 1)];
    const routine = h.manager.create({
      name: "Compile gates",
      prompt: "Run the gate",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    expect(h.manager.listRuns()[0].holdReason).toBe(reasons[0]);
    h.setNow(routine.nextRunAt! + 1_000);
    await h.manager.tick();
    expect(h.manager.listRuns()[0].holdReason).toBe(reasons[1]);
  });

  it("falls back to a plain statement when no reason is available", async () => {
    // A reason is better than silence, but it is not required to be present:
    // the option is optional, so the run must still read sensibly without it.
    const h = await held(undefined);
    const [run] = h.manager.listRuns();
    expect(run.status).toBe("queued");
    expect(run.holdReason).toMatch(/engine is not available/i);
  });

  it("clears the reason once the run finally dispatches", async () => {
    // Otherwise the first successful run carries the previous failure's
    // explanation forever.
    const h = await held("dsh-agent could not start");
    expect(h.manager.listRuns()[0].holdReason).toBeTruthy();
    h.setCanStart(true);
    h.setNow(h.manager.listRuns()[0].scheduledFor + 1_000);
    await h.manager.tick();
    const [run] = h.manager.listRuns();
    expect(run.status).toBe("running");
    expect(run.holdReason).toBeUndefined();
  });
});

describe("a sustained hold does not churn the state file", () => {
  it("saves and emits once, then stays quiet while the reason is unchanged", async () => {
    // The scheduler ticks every ten seconds. Persisting and emitting on every
    // tick wrote the whole state file and pushed duplicate SSE and replay
    // frames indefinitely — 8,640 no-op writes a day for one sustained hold,
    // scaling with queue depth.
    const h = harness();
    h.setCanStart(false);
    h.options.dispatchHoldReason = () => "DeepSeek Harness could not start 3 times in a row";
    const routine = h.manager.create({
      name: "Compile gates",
      prompt: "Run the gate",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const afterFirst = h.emitted.length;
    expect(h.manager.listRuns()[0].holdReason).toContain("DeepSeek Harness");

    for (let i = 1; i <= 5; i++) {
      h.setNow(routine.nextRunAt! + i * 10_000);
      await h.manager.tick();
    }
    expect(h.emitted.length).toBe(afterFirst);
    // The reason is still there — quiet, not forgotten.
    expect(h.manager.listRuns()[0].holdReason).toContain("DeepSeek Harness");
  });

  it("emits again when the cause changes, because a stale reason misleads", async () => {
    const h = harness();
    const reasons = ["dsh-agent could not start", "Grok is waiting on a credential"];
    let call = 0;
    h.setCanStart(false);
    h.options.dispatchHoldReason = () => reasons[Math.min(call++, reasons.length - 1)];
    const routine = h.manager.create({
      name: "Compile gates",
      prompt: "Run the gate",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const afterFirst = h.emitted.length;
    h.setNow(routine.nextRunAt! + 10_000);
    await h.manager.tick();
    expect(h.emitted.length).toBeGreaterThan(afterFirst);
    expect(h.manager.listRuns()[0].holdReason).toBe(reasons[1]);
  });

  it("clears the hold from a coalesced child so its receipt cannot claim to be held", async () => {
    // The child runs on the owner's turn, and copyCombinedOutcome does not
    // overwrite holdReason — so without this it ended up "completed" while
    // still carrying a hold reason.
    const h = harness();
    h.setCanStart(false);
    h.options.dispatchHoldReason = () => "held for now";
    for (let i = 0; i < 2; i++) {
      h.manager.enqueueWebhook({
        webhookId: "combined-fixture",
        webhookName: "Combined fixture",
        prompt: `Delivery ${i}`,
        botId: "maus-1",
        runOn: "bot",
        deliveryId: `delivery-${i}`,
        receivedAt: 1000 + i,
      });
    }
    h.setNow(Date.now());
    await h.manager.tick();
    expect(h.manager.listRuns().every((run) => run.holdReason === "held for now")).toBe(true);

    h.setCanStart(true);
    h.setNow(Date.now() + 10_000);
    await h.manager.tick();
    const runs = h.manager.listRuns();
    const owner = runs.find((run) => !run.coalescedInto)!;
    expect(runs.filter((run) => run.coalescedInto === owner.id)).toHaveLength(1);
    expect(runs.every((run) => run.holdReason === undefined)).toBe(true);
  });
});

describe("a terminal run stops claiming to be held", () => {
  it("clears the reason when a held run is cancelled", async () => {
    // A receipt reading "cancelled" AND "waiting because its engine is dead" at
    // the same time is worse than no reason at all: nothing in it tells the
    // reader which half is stale.
    const h = harness();
    h.setCanStart(false);
    h.options.dispatchHoldReason = () => "DeepSeek Harness could not start 3 times in a row";
    const routine = h.manager.create({
      name: "Compile gates",
      prompt: "Run the gate",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const queued = h.manager.listRuns()[0];
    expect(queued.status).toBe("queued");
    expect(queued.holdReason).toContain("DeepSeek Harness");

    await h.manager.cancelRun(queued.id);
    const [cancelled] = h.manager.listRuns();
    expect(cancelled.status).toBe("cancelled");
    expect(cancelled.holdReason).toBeUndefined();
  });

  it("clears the reason when the run is failed rather than dispatched", async () => {
    // `failRun` is the other terminal exit a held run can take — a deleted bot,
    // a vanished thread, a dispatch throw — and it has to clear the reason too.
    const h = harness();
    h.setCanStart(false);
    h.options.dispatchHoldReason = () => "held for now";
    const routine = h.manager.create({
      name: "Compile gates",
      prompt: "Run the gate",
      botId: "maus-1",
      schedule: { type: "once", at: new Date(2026, 7, 17, 8, 5).getTime() },
    });
    h.setNow(routine.nextRunAt!);
    await h.manager.tick();
    const queued = h.manager.listRuns()[0];
    expect(queued.holdReason).toBe("held for now");

    // A bot that vanishes takes the run to "missing" on the next tick.
    h.setBot("missing");
    h.setNow(routine.nextRunAt! + 10_000);
    await h.manager.tick();
    const [failed] = h.manager.listRuns();
    expect(failed.status).toBe("failed");
    expect(failed.holdReason).toBeUndefined();
  });
});

// The bot's On/Off switch (shared/bot-power.ts).  Every trigger that fires
// while the bot is Off is recorded as a skipped receipt and never dispatched,
// and none of those receipts count as needing attention.
describe("bot on/off switch", () => {
  const webhook = (botId = "sentry-bot", deliveryId = "del-1"): Parameters<RoutineManager["enqueueWebhook"]>[0] => ({
    webhookId: "wh-sentry",
    webhookName: "Sentry",
    prompt: "issue opened",
    botId,
    runOn: "bot",
    deliveryId,
    receivedAt: 1,
  });
  const daily: RoutineSchedule = { type: "daily", time: "09:00", weekdays: [0, 1, 2, 3, 4, 5, 6] };

  it("records an incoming webhook as skipped, with the reason, and never queues it", async () => {
    const h = harness();
    h.setBot("off");
    const run = h.manager.enqueueWebhook(webhook());
    expect(run).toMatchObject({ status: "cancelled", outcomeCode: "bot_off", error: BOT_OFF_SKIPPED, failurePhase: "lifecycle" });
    expect(run.finishedAt).toBeDefined();
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    // Turning the bot back on does not resurrect it: skipped means skipped.
    h.setBot("ready");
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    // BF-2462: skipped webhook is not persisted as a run.
    expect(h.manager.listRuns()).toHaveLength(0);
    expect(h.manager.skippedDeliveryCount()).toBe(1);
  });

  it("skips a webhook even while the bot is busy, instead of folding it into a deferred backlog", () => {
    const h = harness();
    h.setBot("busy");
    const first = h.manager.enqueueWebhook(webhook("sentry-bot", "busy-1"));
    expect(first.status).toBe("queued");
    h.setBot("off");
    const second = h.manager.enqueueWebhook(webhook("sentry-bot", "off-1"));
    expect(second.id).not.toBe(first.id);
    expect(second).toMatchObject({ status: "cancelled", outcomeCode: "bot_off" });
    // The earlier queued receipt was not rewritten by the second delivery.
    expect(h.manager.listRuns().find((run) => run.id === first.id)?.deliveryId).toBe("busy-1");
  });

  it("records a resource trigger as skipped", () => {
    const h = harness();
    h.setBot("off");
    const run = h.manager.enqueueResource({
      triggerId: "res-1", triggerName: "Disk", prompt: "disk hot", botId: "housekeeper", runOn: "bot", deliveryId: "d", receivedAt: 1,
    });
    expect(run).toMatchObject({ status: "cancelled", outcomeCode: "bot_off", error: BOT_OFF_SKIPPED });
  });

  it("skips a scheduled run, advances the schedule, and closes the Sentry check-in non-ok (BF-2476)", async () => {
    const h = harness();
    const routine = h.manager.create({ name: "Morning sweep", prompt: "sweep", botId: "sweeper", schedule: daily });
    const due = routine.nextRunAt!;
    h.setBot("off");
    h.setNow(due + 1000);
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    expect(h.manager.listRuns()).toHaveLength(1);
    expect(h.manager.listRuns()[0]).toMatchObject({
      status: "cancelled", outcomeCode: "bot_off", error: BOT_OFF_SKIPPED, scheduledFor: due,
    });
    // Advanced, so turning the bot on resumes at the NEXT occurrence rather
    // than replaying a backlog.
    expect(h.manager.listRoutines()[0]!.nextRunAt).toBeGreaterThan(due);
    // BF-2476: a bot that is off never ran, so the check-in opens and
    // closes non-ok — never `ok`, and never missing (Sentry would
    // synthesize `missed`).  The start payload carries the populated
    // `bot_off` outcome so the pause reads as deliberate in Sentry.
    expect(h.checkInStarts).toHaveLength(1);
    expect(h.checkInStarts[0].run).toMatchObject({ outcomeCode: "bot_off" });
    expect(h.checkInFinishes).toHaveLength(1);
    expect(h.checkInFinishes[0]).toMatchObject({ ok: false });
    expect(h.failed).toHaveLength(0);
  });

  it("reports an offline catch-up as an error check-in instead of leaving Sentry to invent missed", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Morning sweep",
      prompt: "sweep",
      botId: "sweeper",
      schedule: { type: "daily", time: "09:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
    });
    h.setNow(routine.nextRunAt! + 12 * 60 * 60_000 + 1000);
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    expect(h.manager.listRuns()[0]).toMatchObject({ outcomeCode: "missed_offline" });
    expect(h.checkInStarts).toHaveLength(1);
    expect(h.checkInStarts[0].run.sentryMonitorSlug).toBe(routine.sentryMonitorSlug);
    expect(h.checkInFinishes[0]).toMatchObject({ ok: false });
  });

  it("keeps one monitor slug when a daily routine is renamed", async () => {
    const h = harness();
    const routine = h.manager.create({
      name: "Mac Hetzner Health 21:00",
      prompt: "check the host",
      botId: "sweeper",
      schedule: { type: "daily", time: "21:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
    });
    const slug = routine.sentryMonitorSlug;
    expect(slug).toMatch(/^botfleet-[a-f0-9]+$/);
    h.setNow(routine.nextRunAt! + 1000);
    await h.manager.tick();
    const renamed = h.manager.update(routine.id, { name: "Mac Coolify Health 21:00" });
    expect(renamed?.sentryMonitorSlug).toBe(slug);
    expect(h.checkInStarts[0].run.sentryMonitorSlug).toBe(slug);
    expect(h.releasedMonitors).not.toContain(slug);
    expect(h.manager.listRoutines()[0]).not.toHaveProperty("sentryMonitorSlug");
  });

  it("freezes the existing monitor slug and retires only the previous name", () => {
    const h = harness();
    const id = "79c6c49d-1111-2222-3333-444444444444";
    writeFileSync(h.options.file!, JSON.stringify({
      routines: [{
        id,
        name: "Mac Coolify Health 21:00",
        prompt: "check the host",
        botId: "sweeper",
        runOn: "bot",
        enabled: true,
        schedule: { type: "daily", time: "21:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
        durationMinutes: 30,
        nextRunAt: 1,
        createdAt: 1,
        updatedAt: 1,
      }],
      runs: [{
        id: "old-run",
        routineId: id,
        routineName: "Mac Hetzner Health 21:00",
        botId: "sweeper",
        runOn: "bot",
        scheduledFor: 1,
        status: "completed",
        manual: false,
        triggerSource: "schedule",
        sentryCheckInId: "check-in-old",
        createdAt: 1,
      }],
    }));
    const released: string[] = [];
    const restarted = new RoutineManager({
      ...h.options,
      releaseMonitor: (slug) => released.push(slug),
    });
    restarted.flushNow();
    const disk = routinesOnDisk(h.options.file!);
    expect(disk.routines[0]?.sentryMonitorSlug).toBe("botfleet-mac-coolify-health-21-00-79c6c49d");
    expect(released).toEqual(["botfleet-mac-hetzner-health-21-00-79c6c49d"]);
    expect(restarted.listRoutines()[0]).not.toHaveProperty("sentryMonitorSlug");
  });

  it("loads a routine and run with no usable name instead of failing the monitor slug migration", () => {
    const h = harness();
    const id = "79c6c49d-1111-2222-3333-444444444444";
    writeFileSync(h.options.file!, JSON.stringify({
      routines: [{
        id,
        name: null,
        prompt: "check the host",
        botId: "sweeper",
        runOn: "bot",
        enabled: false,
        schedule: { type: "daily", time: "21:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
        durationMinutes: 30,
        nextRunAt: 1,
        createdAt: 1,
        updatedAt: 1,
      }],
      runs: [{
        id: "old-run",
        routineId: "gone-routine",
        botId: "sweeper",
        runOn: "bot",
        scheduledFor: 1,
        status: "completed",
        manual: false,
        triggerSource: "schedule",
        sentryCheckInId: "check-in-old",
        createdAt: 1,
      }],
    }));
    const released: string[] = [];
    const restarted = new RoutineManager({
      ...h.options,
      releaseMonitor: (slug) => released.push(slug),
    });
    restarted.flushNow();
    expect(routinesOnDisk(h.options.file!).routines[0]?.sentryMonitorSlug).toBe("botfleet-routine-79c6c49d");
    // The run has no routineName, so its legacy slug would be a guess no
    // check-in ever opened; nothing is released for it.
    expect(released).toEqual([]);
  });

  it("does not retire the placeholder botfleet-routine-0 for a run with no routineId", () => {
    const h = harness();
    writeFileSync(h.options.file!, JSON.stringify({
      routines: [],
      runs: [{
        id: "orphan-run",
        routineName: "Mac Hetzner Health 21:00",
        botId: "sweeper",
        runOn: "bot",
        scheduledFor: 1,
        status: "completed",
        manual: false,
        triggerSource: "schedule",
        sentryCheckInId: "check-in-old",
        createdAt: 1,
      }],
    }));
    const released: string[] = [];
    new RoutineManager({ ...h.options, releaseMonitor: (slug) => released.push(slug) }).flushNow();
    expect(released).toEqual([]);
  });

  it("starts a run queued before the freeze on the routine's frozen slug, not the retired name slug", async () => {
    const h = harness();
    const id = "79c6c49d-1111-2222-3333-444444444444";
    const now = h.options.now!();
    writeFileSync(h.options.file!, JSON.stringify({
      routines: [{
        id,
        name: "Mac Coolify Health 21:00",
        prompt: "check the host",
        botId: "sweeper",
        runOn: "bot",
        enabled: true,
        schedule: { type: "daily", time: "21:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
        durationMinutes: 30,
        nextRunAt: now + 86_400_000,
        createdAt: 1,
        updatedAt: 1,
      }],
      runs: [{
        id: "old-run",
        routineId: id,
        routineName: "Mac Hetzner Health 21:00",
        botId: "sweeper",
        runOn: "bot",
        scheduledFor: 1,
        status: "completed",
        manual: false,
        triggerSource: "schedule",
        sentryCheckInId: "check-in-old",
        createdAt: 1,
      }, {
        id: "queued-run",
        routineId: id,
        routineName: "Mac Hetzner Health 21:00",
        prompt: "check the host",
        durationMinutes: 30,
        botId: "sweeper",
        runOn: "bot",
        scheduledFor: now,
        status: "queued",
        manual: false,
        triggerSource: "schedule",
        createdAt: now,
      }],
    }));
    const released: string[] = [];
    const restarted = new RoutineManager({ ...h.options, releaseMonitor: (slug) => released.push(slug) });
    expect(released).toEqual(["botfleet-mac-hetzner-health-21-00-79c6c49d"]);
    const queued = restarted.listRuns().find((run) => run.id === "queued-run");
    expect(queued?.sentryMonitorSlug).toBe("botfleet-mac-coolify-health-21-00-79c6c49d");
    restarted.flushNow();
  });

  it("retires a deleted daily monitor only after a schedule check-in was opened", async () => {
    const h = harness();
    const untouched = h.manager.create({
      name: "Never ran",
      prompt: "idle",
      botId: "sweeper",
      schedule: { type: "daily", time: "09:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
    });
    h.manager.remove(untouched.id);
    expect(h.releasedMonitors).toEqual([]);
    const routine = h.manager.create({
      name: "Morning sweep",
      prompt: "sweep",
      botId: "sweeper",
      schedule: { type: "daily", time: "09:00", weekdays: [0, 1, 2, 3, 4, 5, 6] },
    });
    h.setNow(routine.nextRunAt! + 1000);
    await h.manager.tick();
    expect(h.checkInStarts).toHaveLength(1);
    h.manager.remove(routine.id);
    expect(h.releasedMonitors).toEqual([routine.sentryMonitorSlug]);
  });

  it("is never recorded as missed or failed, so it cannot light the attention badge", async () => {
    const h = harness();
    h.setBot("off");
    h.manager.enqueueWebhook(webhook());
    const routine = h.manager.create({ name: "Sweep", prompt: "sweep", botId: "sweeper", schedule: daily });
    h.setNow(routine.nextRunAt! + 1000);
    await h.manager.tick();
    // BF-2462: only the scheduled skipped run is persisted; the webhook is not.
    expect(h.manager.listRuns().length).toBeGreaterThanOrEqual(1);
    for (const run of h.manager.listRuns()) {
      expect(ROUTINE_ATTENTION_STATUSES.some((status) => status === run.status)).toBe(false);
    }
  });

  it("settles a receipt that was already queued when the bot went Off, on the next tick", async () => {
    const h = harness();
    h.setAdmitting(false);
    const queued = h.manager.enqueueWebhook(webhook());
    expect(queued.status).toBe("queued");
    h.setAdmitting(true);
    h.setBot("off");
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
    expect(h.manager.listRuns()[0]).toMatchObject({ status: "cancelled", outcomeCode: "bot_off", error: BOT_OFF_SKIPPED });
  });

  it("skipQueuedRunsForBot settles only that bot's queued receipts and leaves a running one alone", async () => {
    const h = harness();
    const running = h.manager.enqueueWebhook(webhook("sentry-bot", "run-1"));
    await h.manager.tick();
    expect(h.manager.listRuns().find((run) => run.id === running.id)?.status).toBe("running");
    h.setAdmitting(false);
    h.setBot("busy");
    const queued = h.manager.enqueueWebhook({ ...webhook("sentry-bot", "q-1"), webhookId: "wh-other" });
    const otherBot = h.manager.enqueueWebhook({ ...webhook("someone-else", "q-2"), webhookId: "wh-third" });
    const skipped = h.manager.skipQueuedRunsForBot("sentry-bot");
    expect(skipped.map((run) => run.id)).toEqual([queued.id]);
    const byId = new Map(h.manager.listRuns().map((run) => [run.id, run]));
    expect(byId.get(running.id)?.status).toBe("running");
    expect(byId.get(queued.id)).toMatchObject({ status: "cancelled", outcomeCode: "bot_off", error: BOT_OFF_SKIPPED });
    expect(byId.get(otherBot.id)?.status).toBe("queued");
  });

  it("refuses Run now: the run is recorded as skipped and nothing starts", async () => {
    const h = harness();
    const routine = h.manager.create({ name: "Build", prompt: "build", botId: "builder", schedule: daily });
    h.setBot("off");
    const run = h.manager.runNow(routine.id);
    expect(run).toMatchObject({ status: "cancelled", outcomeCode: "bot_off", error: BOT_OFF_SKIPPED, manual: true });
    await h.manager.tick();
    expect(h.started).toHaveLength(0);
  });

  it("dispatches normally again once the bot is on", async () => {
    const h = harness();
    h.setBot("off");
    h.manager.enqueueWebhook(webhook("sentry-bot", "while-off"));
    h.setBot("ready");
    const run = h.manager.enqueueWebhook(webhook("sentry-bot", "after-on"));
    expect(run.status).toBe("queued");
    await h.manager.tick();
    expect(h.started).toHaveLength(1);
  });
});
