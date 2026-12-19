import { describe, expect, it, vi } from "vitest";
import type { RoutineRun } from "./routines.ts";
import { stopSelectedDispatch } from "./selected-routine-stop.ts";

function fixture() {
  const run: RoutineRun = {
    id: "run", routineId: "routine", routineName: "Routine", botId: "bot", threadId: "thread",
    manual: true, runOn: "bot", createdAt: 1, scheduledFor: 2, startedAt: 3, finishedAt: 4, status: "cancelled",
  };
  const actions = {
    current: vi.fn(() => true),
    commit: vi.fn((): RoutineRun | null => run),
    latch: vi.fn(),
    releaseHandoffs: vi.fn(),
    interrupt: vi.fn(async () => {}),
  };
  return { actions, run };
}

describe("selected routine cancellation", () => {
  it("makes no changes when the dispatch changed or the scheduler refuses the write", async () => {
    const { actions } = fixture();
    actions.current.mockReturnValueOnce(false);
    expect(await stopSelectedDispatch(actions)).toBeNull();
    expect(actions.commit).not.toHaveBeenCalled();
    actions.commit.mockReturnValueOnce(null);
    expect(await stopSelectedDispatch(actions)).toBeNull();
    actions.commit.mockImplementationOnce(() => { throw new Error("storage"); });
    await expect(stopSelectedDispatch(actions)).rejects.toThrow("storage");
    expect(actions.latch).not.toHaveBeenCalled();
    expect(actions.releaseHandoffs).not.toHaveBeenCalled();
    expect(actions.interrupt).not.toHaveBeenCalled();
  });

  it("preserves the committed receipt if the adapter refuses or the dispatch changes", async () => {
    for (const reason of ["refusal", "replacement", "handoffs"]) {
      const { actions, run } = fixture();
      if (reason === "refusal") actions.interrupt.mockRejectedValueOnce(new Error("provider"));
      if (reason === "replacement") actions.latch.mockImplementationOnce(() => { actions.current.mockReturnValue(false); });
      if (reason === "handoffs") actions.releaseHandoffs.mockImplementationOnce(() => { throw new Error("storage"); });
      expect(await stopSelectedDispatch(actions)).toEqual({ run, interruption: "unconfirmed" });
      expect(actions.commit).toHaveBeenCalledTimes(1);
      expect(actions.releaseHandoffs).toHaveBeenCalledTimes(1);
      expect(actions.interrupt).toHaveBeenCalledTimes(reason === "replacement" ? 0 : 1);
    }
  });

  it("holds the original receipt through synchronous terminal delivery", async () => {
    const { actions, run } = fixture();
    actions.interrupt.mockImplementationOnce(async () => {
      expect(actions.commit).toHaveBeenCalledTimes(1);
      expect(actions.latch).toHaveBeenCalledTimes(1);
      expect(actions.releaseHandoffs).toHaveBeenCalledTimes(1);
      actions.current.mockReturnValue(false);
    });
    expect(await stopSelectedDispatch(actions)).toEqual({ run, interruption: "requested" });
    expect(actions.interrupt).toHaveBeenCalledTimes(1);
  });

  it("releases the selected root before launch without expecting a terminal event", async () => {
    const { actions, run } = fixture();
    expect(await stopSelectedDispatch({ ...actions, interrupt: undefined })).toEqual({ run, interruption: "prevented" });
    expect(actions.releaseHandoffs).toHaveBeenCalledTimes(1);
    expect(actions.latch).toHaveBeenCalledTimes(1);
    expect(actions.interrupt).not.toHaveBeenCalled();
  });
});
