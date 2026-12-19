/**
 * Live pixel recoloring for one-file animated WebP avatars (`recolorable: "shell" | "full"`).
 *
 * Ports the deterministic shell-mask + cyan-glyph-preservation algorithm from
 * `scripts/tv-face-build-color-skins.py` so uploaded shell-recolorable avatars
 * respond to the bot's Color swatch in real time without re-encoding on the server.
 */

import type { BotColor } from "@/lib/mascot";
import type { BotAvatarRecolorable } from "../../../shared/bot-avatar";

export interface RecolorSwatch {
  base: readonly [number, number, number];
  shadow: readonly [number, number, number];
  highlight: readonly [number, number, number];
  mouth: "cyan" | "red";
}

export const AVATAR_RECOLOR_SWATCHES: Readonly<Record<BotColor, RecolorSwatch>> = {
  orange: { base: [231, 133, 49], shadow: [120, 58, 12], highlight: [255, 198, 130], mouth: "cyan" },
  blue: { base: [55, 127, 230], shadow: [20, 50, 120], highlight: [150, 200, 255], mouth: "cyan" },
  green: { base: [0, 153, 87], shadow: [0, 70, 35], highlight: [120, 230, 170], mouth: "red" },
  red: { base: [217, 75, 82], shadow: [110, 20, 25], highlight: [255, 150, 155], mouth: "cyan" },
  purple: { base: [128, 87, 200], shadow: [55, 30, 100], highlight: [200, 170, 255], mouth: "cyan" },
  cyan: { base: [14, 165, 198], shadow: [5, 70, 90], highlight: [140, 235, 245], mouth: "cyan" },
  pink: { base: [216, 79, 139], shadow: [120, 25, 70], highlight: [255, 180, 210], mouth: "cyan" },
  yellow: { base: [216, 167, 41], shadow: [120, 90, 10], highlight: [255, 230, 130], mouth: "cyan" },
  teal: { base: [1, 164, 146], shadow: [0, 75, 65], highlight: [120, 230, 215], mouth: "cyan" },
  coral: { base: [229, 99, 78], shadow: [120, 40, 30], highlight: [255, 180, 160], mouth: "cyan" },
  white: { base: [232, 234, 237], shadow: [130, 136, 145], highlight: [255, 255, 255], mouth: "cyan" },
  black: { base: [45, 48, 54], shadow: [16, 18, 22], highlight: [108, 114, 126], mouth: "cyan" },
};

const RED_GLYPH_SHADOW = [120, 10, 20] as const;
const RED_GLYPH_BASE = [220, 40, 50] as const;
const RED_GLYPH_HIGHLIGHT = [255, 140, 150] as const;

function rgbToHsv(r: number, g: number, b: number): [number, number, number] {
  const rn = r / 255;
  const gn = g / 255;
  const bn = b / 255;
  const mx = Math.max(rn, gn, bn);
  const mn = Math.min(rn, gn, bn);
  const df = mx - mn;
  let h = 0;
  if (df > 1e-6) {
    if (mx === rn) h = ((gn - bn) / df) % 6;
    else if (mx === gn) h = (bn - rn) / df + 2;
    else h = (rn - gn) / df + 4;
    if (h < 0) h += 6;
    h /= 6;
  }
  const s = mx < 1e-6 ? 0 : df / mx;
  return [h, s, mx];
}

/** Matches warm orange/red shell pixels (TV-Face bezel) while skipping dark screen and transparent pixels. */
export function isShellPixel(r: number, g: number, b: number, a: number): boolean {
  if (a <= 20 || r <= 60 || r <= g || r <= b || r + g + b <= 90) return false;
  const [h, s, v] = rgbToHsv(r, g, b);
  return (h < 0.09 || h > 0.95) && s > 0.25 && v > 0.15 && v < 0.98;
}

/** Matches neon cyan visor glyphs (eyes/mouth) preserved on most skins and shifted to red on green. */
export function isCyanGlyphPixel(r: number, g: number, b: number, a: number): boolean {
  return a > 20 && b > 140 && g > 100 && b > r * 1.2 && g > r * 1.1 && (g + b) / 2 > r + 30;
}

function interpolateRamp(
  t: number,
  shadow: readonly [number, number, number],
  base: readonly [number, number, number],
  highlight: readonly [number, number, number],
): [number, number, number] {
  const clamped = Math.max(0, Math.min(1, t));
  if (clamped <= 0.5) {
    const k = clamped * 2;
    return [
      Math.round(shadow[0] * (1 - k) + base[0] * k),
      Math.round(shadow[1] * (1 - k) + base[1] * k),
      Math.round(shadow[2] * (1 - k) + base[2] * k),
    ];
  }
  const k = (clamped - 0.5) * 2;
  return [
    Math.round(base[0] * (1 - k) + highlight[0] * k),
    Math.round(base[1] * (1 - k) + highlight[1] * k),
    Math.round(base[2] * (1 - k) + highlight[2] * k),
  ];
}

/**
 * Recolor an RGBA pixel buffer in place according to `mode`.
 * Returns `true` if any pixel was modified.
 */
export function recolorRgbaPixels(
  data: Uint8ClampedArray,
  color: BotColor,
  mode: BotAvatarRecolorable,
): boolean {
  if (mode === "none") return false;
  const sw = AVATAR_RECOLOR_SWATCHES[color];
  if (!sw) return false;

  if (mode === "full") {
    let changed = false;
    for (let i = 0; i < data.length; i += 4) {
      const a = data[i + 3] ?? 0;
      if (a <= 20) continue;
      const r = data[i] ?? 0;
      const g = data[i + 1] ?? 0;
      const b = data[i + 2] ?? 0;
      const lum = (0.299 * r + 0.587 * g + 0.114 * b) / 255;
      const [nr, ng, nb] = interpolateRamp(lum, sw.shadow, sw.base, sw.highlight);
      data[i] = nr;
      data[i + 1] = ng;
      data[i + 2] = nb;
      changed = true;
    }
    return changed;
  }

  // `shell` mode: map warm shell pixels across their observed value range while keeping visor glyphs crisp.
  const shellIndices: number[] = [];
  const shellValues: number[] = [];
  const cyanIndices: number[] = [];
  const cyanLums: number[] = [];

  for (let i = 0; i < data.length; i += 4) {
    const r = data[i] ?? 0;
    const g = data[i + 1] ?? 0;
    const b = data[i + 2] ?? 0;
    const a = data[i + 3] ?? 0;
    if (isShellPixel(r, g, b, a)) {
      shellIndices.push(i);
      shellValues.push(Math.max(r, g, b) / 255);
    } else if (sw.mouth === "red" && isCyanGlyphPixel(r, g, b, a)) {
      cyanIndices.push(i);
      cyanLums.push((0.299 * r + 0.587 * g + 0.114 * b) / 255);
    }
  }

  let changed = false;
  if (shellIndices.length > 0) {
    const sorted = [...shellValues].sort((a, b) => a - b);
    const vMin = sorted[Math.floor((sorted.length - 1) * 0.05)] ?? 0;
    const vMax = sorted[Math.floor((sorted.length - 1) * 0.95)] ?? 1;
    const span = vMax - vMin + 1e-6;
    for (let k = 0; k < shellIndices.length; k++) {
      const idx = shellIndices[k]!;
      const t = ((shellValues[k] ?? 0.5) - vMin) / span;
      const [nr, ng, nb] = interpolateRamp(t, sw.shadow, sw.base, sw.highlight);
      data[idx] = nr;
      data[idx + 1] = ng;
      data[idx + 2] = nb;
    }
    changed = true;
  }

  if (cyanIndices.length > 0) {
    let minLum = 1;
    let maxLum = 0;
    for (const lum of cyanLums) {
      if (lum < minLum) minLum = lum;
      if (lum > maxLum) maxLum = lum;
    }
    const span = maxLum - minLum + 1e-6;
    for (let k = 0; k < cyanIndices.length; k++) {
      const idx = cyanIndices[k]!;
      const t = ((cyanLums[k] ?? 0.5) - minLum) / span;
      const [nr, ng, nb] = interpolateRamp(t, RED_GLYPH_SHADOW, RED_GLYPH_BASE, RED_GLYPH_HIGHLIGHT);
      data[idx] = nr;
      data[idx + 1] = ng;
      data[idx + 2] = nb;
    }
    changed = true;
  }

  return changed;
}
