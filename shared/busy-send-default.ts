/** While a bot turn is busy, a person's send either joins the running turn
 * (`steer`) or waits in the steer-queue until the turn finishes (`queue`).
 * Steer-capable engines join in-process; others need a client interrupt when
 * the default is steer.  Each send may override the workspace default. */

export type BusySendDefault = "queue" | "steer";
export const BUSY_SEND_DEFAULTS = ["steer", "queue"] as const satisfies readonly BusySendDefault[];

/** Unset config steers the active turn (Dec 8, 2026 owner ruling): steer-capable
 * engines join in-process and other engines stop the current turn and run the
 * new message right away.  Queue stays available per-workspace and per-send
 * whenever waiting for the current reply to finish is preferred.  A workspace
 * that explicitly chose `queue` keeps it; only the unset default changed. */
export const DEFAULT_BUSY_SEND_DEFAULT: BusySendDefault = "steer";

/** Config and wire values before validation. */
export type BusySendDefaultInput = BusySendDefault | string | null | undefined;

export function isBusySendDefault(value: BusySendDefaultInput): value is BusySendDefault {
  return value === "queue" || value === "steer";
}

export function parseBusySendDefault(value: BusySendDefaultInput): BusySendDefault {
  return isBusySendDefault(value) ? value : DEFAULT_BUSY_SEND_DEFAULT;
}

export function parseBusyDeliveryOverride(value: BusySendDefaultInput): BusySendDefault | undefined {
  return isBusySendDefault(value) ? value : undefined;
}

/** Client-side: interrupt only when steer delivery needs to stop a non-steer-capable turn. */
export function shouldInterruptForBusySteer(
  busy: boolean,
  busyDelivery: BusySendDefault | undefined,
  canSteer: boolean,
): boolean {
  return busy && busyDelivery === "steer" && !canSteer;
}
