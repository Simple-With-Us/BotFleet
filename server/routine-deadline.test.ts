import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { RoutineManager } from "./routines.ts";

describe("Routine durationMinutes hard deadline", () => {
  const dirs: string[] = [];

  afterEach(() => {
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  it("interrupts and fails a running routine that exceeds durationMinutes", async () => {
    const dir = mkdtempSync(join(tmpdir(), "bf-routine-deadline-"));
    dirs.push(dir);

    let now = 1_000_000;
    const interruptTurn = vi.fn(async () => {});
    const mgr = new RoutineManager({
      file: join(dir, "routines.json"),
      now: () => now,
      interruptTurn,
      botState: () => "ready",
      createTask: () => ({ id: "task-1", threadId: "t-1" }),
      startTurn: async () => {},
      canStart: () => true,
      turnLive: () => true,
    });
    const created = mgr.create({
      name: "Bounded Job",
      prompt: "do work",
      botId: "bot-1",
      runOn: "bot",
      durationMinutes: 15,
      schedule: { type: "once", at: now + 60_000 },
    });
    const routineId = created.id;
    const nextRunAt = created.nextRunAt!;
    now = nextRunAt;
    await mgr.tick();

    const runs = mgr.listRuns();
    expect(runs.length, JSON.stringify(runs)).toBeGreaterThan(0);
    const running = runs.find((r) => r.routineId === routineId && r.status === "running");
    expect(running, JSON.stringify(runs)).toBeDefined();

    // Still within 15 minutes -> stays running
    now += 14 * 60_000;
    expect(mgr.enforceDurationDeadlines(now)).toHaveLength(0);
    expect(interruptTurn).not.toHaveBeenCalled();

    // Past 15 minutes -> interrupted and failed with timeout
    now += 2 * 60_000;
    const expired = mgr.enforceDurationDeadlines(now);
    expect(expired).toHaveLength(1);
    expect(expired[0].status).toBe("failed");
    expect(expired[0].outcomeCode).toBe("timeout");
    expect(expired[0].error).toContain("15-minute duration limit");
    expect(interruptTurn).toHaveBeenCalledTimes(1);
  });
  it("fails a waiting routine past its deadline only once its turn is no longer live", async () => {
    const dir = mkdtempSync(join(tmpdir(), "bf-routine-deadline-waiting-"));
    dirs.push(dir);

    let now = 2_000_000;
    let live = true;
    const interruptTurn = vi.fn(async () => {});
    const mgr = new RoutineManager({
      file: join(dir, "routines.json"),
      now: () => now,
      interruptTurn,
      botState: () => "ready",
      createTask: () => ({ id: "task-1", threadId: "t-1" }),
      startTurn: async () => {},
      canStart: () => true,
      turnLive: () => live,
    });
    const created = mgr.create({
      name: "Ask First",
      prompt: "check with the user",
      botId: "bot-1",
      runOn: "bot",
      durationMinutes: 15,
      schedule: { type: "once", at: now + 60_000 },
    });
    now = created.nextRunAt!;
    await mgr.tick();
    const run = mgr.listRuns().find((r) => r.routineId === created.id);
    expect(run?.status).toBe("running");
    mgr.handleRuntimeEvent({
      eventId: "ask",
      provider: "fake",
      threadId: "t-1",
      createdAt: new Date(now).toISOString(),
      type: "request.opened",
      requestType: "permission",
      tool: "shell",
      summary: "rm -rf build",
    });
    expect(mgr.listRuns().find((r) => r.routineId === created.id)?.status).toBe("waiting");

    // Past the deadline but parked on a person with a live turn: left alone.
    now += 60 * 60_000;
    expect(mgr.enforceDurationDeadlines(now)).toHaveLength(0);
    expect(interruptTurn).not.toHaveBeenCalled();

    // The turn is gone, so the waiting run can no longer be answered: the
    // deadline fails it instead of leaving it waiting indefinitely.
    live = false;
    const expired = mgr.enforceDurationDeadlines(now);
    expect(expired).toHaveLength(1);
    expect(expired[0].status).toBe("failed");
    expect(expired[0].outcomeCode).toBe("timeout");
    expect(interruptTurn).toHaveBeenCalledTimes(1);
  });
});
