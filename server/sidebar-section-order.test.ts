// The sidebar's section order:  the list every surface reads, the shape it
// accepts, and the patch that carries it.
import { describe, expect, it } from "vitest";

import {
  parseConfigPatch,
  SECTION_NAME_MAX_LENGTH,
  sidebarSectionOrderSchema,
} from "./config.ts";

describe("sidebarSectionOrderSchema", () => {
  it("takes the names of the sections in order", () => {
    const parsed = sidebarSectionOrderSchema.safeParse(["Work", "Home"]);
    expect(parsed.success).toBe(true);
    if (parsed.success) expect(parsed.data).toEqual(["Work", "Home"]);
  });

  it("takes an empty list, which is the same as no list", () => {
    expect(sidebarSectionOrderSchema.safeParse([]).success).toBe(true);
  });

  it("trims the names, because every surface compares them trimmed", () => {
    const parsed = sidebarSectionOrderSchema.safeParse(["  Work ", "Home\t"]);
    expect(parsed.success).toBe(true);
    if (parsed.success) expect(parsed.data).toEqual(["Work", "Home"]);
  });

  it("refuses a name that is blank once trimmed", () => {
    // A blank name names no section, so it could never match anything.
    expect(sidebarSectionOrderSchema.safeParse(["Work", "   "]).success).toBe(false);
    expect(sidebarSectionOrderSchema.safeParse([""]).success).toBe(false);
  });

  it("refuses a name the phone and the Mac would refuse", () => {
    const tooLong = "x".repeat(SECTION_NAME_MAX_LENGTH + 1);
    expect(sidebarSectionOrderSchema.safeParse([tooLong]).success).toBe(false);
    const atTheLimit = "x".repeat(SECTION_NAME_MAX_LENGTH);
    expect(sidebarSectionOrderSchema.safeParse([atTheLimit]).success).toBe(true);
  });

  it("refuses anything that is not a list of names", () => {
    expect(sidebarSectionOrderSchema.safeParse("Work").success).toBe(false);
    expect(sidebarSectionOrderSchema.safeParse([7]).success).toBe(false);
    expect(sidebarSectionOrderSchema.safeParse({ Work: true }).success).toBe(false);
  });
});

describe("parseConfigPatch", () => {
  it("carries the section order through the patch", () => {
    const parsed = parseConfigPatch({ sidebarSectionOrder: ["Work", "Home"] });
    expect(parsed.sidebarSectionOrder).toEqual(["Work", "Home"]);
  });

  it("refuses a patch whose section order is not a list of names", () => {
    expect(() => parseConfigPatch({ sidebarSectionOrder: "Work" })).toThrow();
  });
});
