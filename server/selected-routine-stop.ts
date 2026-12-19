import type { RoutineRun } from "./routines.ts";

export interface SelectedStopReceipt {
  run: RoutineRun;
  interruption: "prevented" | "requested" | "unconfirmed";
}

/** The scheduler owns its receipt. A provider can publish a terminal event
 * synchronously during interruption, or reject after the cancellation is durable.
 * Neither case can undo that receipt or authorize stopping a replacement turn. */
export async function stopSelectedDispatch(actions: {
  current: () => boolean;
  commit: () => RoutineRun | null;
  latch: () => void;
  releaseHandoffs: () => void;
  interrupt?: () => Promise<void>;
}): Promise<SelectedStopReceipt | null> {
  if (!actions.current()) return null;
  const run = actions.commit();
  if (!run) return null;
  const uncertain: SelectedStopReceipt = { run, interruption: "unconfirmed" };
  try {
    if (!actions.current()) return uncertain;
    actions.latch();
    let released = true;
    try {
      actions.releaseHandoffs();
    } catch {
      // A failure in assignment storage must not skip the provider stop.
      released = false;
    }
    if (!actions.interrupt) return released ? { run, interruption: "prevented" } : uncertain;
    if (!actions.current()) return uncertain;
    await actions.interrupt();
    return released ? { run, interruption: "requested" } : uncertain;
  } catch {
    return uncertain;
  }
}
