// The bot list order: the mode every surface reads, the manual order it
// carries, and the patch that carries both.
import { describe, expect, it } from "vitest";

import {
  botListOrderRequestSchema,
  botListOrderSchema,
  botListSortModeSchema,
  parseConfigPatch,
} from "./config.ts";

describe("botListSortModeSchema", () => {
  it("takes the two modes", () => {
    expect(botListSortModeSchema.safeParse("recent").success).toBe(true);
    expect(botListSortModeSchema.safeParse("manual").success).toBe(true);
  });

  it("refuses anything else", () => {
    expect(botListSortModeSchema.safeParse("alphabetical").success).toBe(false);
    expect(botListSortModeSchema.safeParse("").success).toBe(false);
    expect(botListSortModeSchema.safeParse(7).success).toBe(false);
  });
});

describe("botListOrderSchema", () => {
  it("takes bot ids in order", () => {
    const parsed = botListOrderSchema.safeParse(["bot-1", "bot-2"]);
    expect(parsed.success).toBe(true);
    if (parsed.success) expect(parsed.data).toEqual(["bot-1", "bot-2"]);
  });

  it("takes an empty list, which names no bot", () => {
    expect(botListOrderSchema.safeParse([]).success).toBe(true);
  });

  it("trims the ids, because the clients compare them exactly", () => {
    const parsed = botListOrderSchema.safeParse(["  bot-1 "]);
    expect(parsed.success).toBe(true);
    if (parsed.success) expect(parsed.data).toEqual(["bot-1"]);
  });

  it("refuses a blank id and anything that is not a list of ids", () => {
    expect(botListOrderSchema.safeParse(["   "]).success).toBe(false);
    expect(botListOrderSchema.safeParse("bot-1").success).toBe(false);
    expect(botListOrderSchema.safeParse([7]).success).toBe(false);
  });
});

describe("parseConfigPatch", () => {
  it("carries the mode and the manual order through the patch", () => {
    const parsed = parseConfigPatch({ botListSortMode: "manual", botListOrder: ["bot-1"] });
    expect(parsed.botListSortMode).toBe("manual");
    expect(parsed.botListOrder).toEqual(["bot-1"]);
  });

  it("refuses a patch whose mode is not a mode", () => {
    expect(() => parseConfigPatch({ botListSortMode: "alphabetical" })).toThrow();
  });
});


describe("botListOrderRequestSchema", () => {
  it("accepts either field alone or both", () => {
    expect(botListOrderRequestSchema.parse({ mode: "manual" })).toEqual({ mode: "manual" });
    expect(botListOrderRequestSchema.parse({ order: ["a"] })).toEqual({ order: ["a"] });
    expect(botListOrderRequestSchema.parse({ mode: "recent", order: [] })).toEqual({ mode: "recent", order: [] });
  });

  it("refuses unknown keys so the PATCH contract fails closed", () => {
    expect(botListOrderRequestSchema.safeParse({ mode: "manual", bogus: true }).success).toBe(false);
    expect(botListOrderRequestSchema.safeParse({ bots: ["a"] }).success).toBe(false);
  });
});
