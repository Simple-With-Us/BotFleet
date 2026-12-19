import { describe, expect, it } from "vitest";

import { isCyanGlyphPixel, isShellPixel, recolorRgbaPixels } from "./recolor.ts";

describe("avatar-file recolor", () => {
  it("classifies warm orange shell and neon cyan glyphs distinctly", () => {
    expect(isShellPixel(230, 120, 40, 255)).toBe(true);
    expect(isShellPixel(20, 230, 240, 255)).toBe(false);
    expect(isCyanGlyphPixel(20, 230, 240, 255)).toBe(true);
    expect(isCyanGlyphPixel(230, 120, 40, 255)).toBe(false);
    expect(isShellPixel(230, 120, 40, 0)).toBe(false);
  });

  it("leaves pixels unchanged when mode is none", () => {
    const px = new Uint8ClampedArray([230, 120, 40, 255, 20, 230, 240, 255]);
    const copy = new Uint8ClampedArray(px);
    expect(recolorRgbaPixels(px, "blue", "none")).toBe(false);
    expect(px).toEqual(copy);
  });

  it("recolors shell pixels to blue while preserving cyan visor glyphs", () => {
    const px = new Uint8ClampedArray([
      220, 110, 35, 255, // orange shell
      20, 230, 240, 255, // cyan glyph
      200, 90, 25, 0,    // transparent
    ]);
    expect(recolorRgbaPixels(px, "blue", "shell")).toBe(true);
    // Orange shifted strongly toward blue
    expect(px[2]!).toBeGreaterThan(px[0]!);
    // Cyan glyph preserved verbatim on blue skin
    expect(px[4]).toBe(20);
    expect(px[5]).toBe(230);
    expect(px[6]).toBe(240);
    // Transparent pixel untouched
    expect(px[8]).toBe(200);
    expect(px[11]).toBe(0);
  });

  it("remaps cyan glyphs to red on green skin", () => {
    const px = new Uint8ClampedArray([
      220, 110, 35, 255, // orange shell
      20, 230, 240, 255, // cyan glyph
    ]);
    expect(recolorRgbaPixels(px, "green", "shell")).toBe(true);
    // Shell shifted toward green
    expect(px[1]!).toBeGreaterThan(px[0]!);
    // Glyph shifted toward red
    expect(px[4]!).toBeGreaterThan(px[6]!);
  });

  it("tints all opaque pixels in full mode and leaves transparent pixels alone", () => {
    const px = new Uint8ClampedArray([
      128, 128, 128, 255,
      128, 128, 128, 0,
    ]);
    expect(recolorRgbaPixels(px, "red", "full")).toBe(true);
    expect(px[0]!).toBeGreaterThan(px[2]!);
    expect(px[4]).toBe(128);
    expect(px[7]).toBe(0);
  });
});
