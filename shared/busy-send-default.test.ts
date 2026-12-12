import { describe, expect, it } from "vitest";
import {
  DEFAULT_BUSY_SEND_DEFAULT,
  parseBusyDeliveryOverride,
  parseBusySendDefault,
  shouldInterruptForBusySteer,
} from "./busy-send-default.ts";

describe("busy-send-default", () => {
  it("defaults unset values to steer per the Dec 8, 2026 owner ruling", () => {
    expect(DEFAULT_BUSY_SEND_DEFAULT).toBe("steer");
    expect(parseBusySendDefault(undefined)).toBe("steer");
    expect(parseBusySendDefault("nope")).toBe("steer");
  });

  it("keeps a workspace that explicitly chose queue on queue", () => {
    expect(parseBusySendDefault("queue")).toBe("queue");
  });

  it("accepts queue and steer", () => {
    expect(parseBusySendDefault("queue")).toBe("queue");
    expect(parseBusySendDefault("steer")).toBe("steer");
  });

  it("parses per-send overrides strictly", () => {
    expect(parseBusyDeliveryOverride("queue")).toBe("queue");
    expect(parseBusyDeliveryOverride("steer")).toBe("steer");
    expect(parseBusyDeliveryOverride(undefined)).toBeUndefined();
    expect(parseBusyDeliveryOverride("")).toBeUndefined();
    expect(parseBusyDeliveryOverride(1)).toBeUndefined();
    expect(parseBusyDeliveryOverride({})).toBeUndefined();
    expect(parseBusyDeliveryOverride(null)).toBeUndefined();
    expect(parseBusyDeliveryOverride(false)).toBeUndefined();
  });

  it("interrupts steer delivery only when the engine cannot mid-turn steer", () => {
    expect(shouldInterruptForBusySteer(true, "steer", true)).toBe(false);
    expect(shouldInterruptForBusySteer(true, "steer", false)).toBe(true);
    expect(shouldInterruptForBusySteer(true, "queue", false)).toBe(false);
    expect(shouldInterruptForBusySteer(false, "steer", false)).toBe(false);
  });
});
