/**
 * Cross-platform validation for one-file animated WebP avatar packs.
 *
 * Mirrors `ios/Sources/CompanionCore/AvatarPackValidator.swift` and evaluates
 * a candidate pack against the checklist in `docs/AVATAR-SECOND-AVATAR-CHECKLIST.md`.
 * Uses plain `Uint8Array` / `DataView` / `TextDecoder` so it runs identically
 * in browsers, Electron, and Node tests without relying on Node's `Buffer`.
 */

import {
  AVATAR_ANY_STATE,
  AVATAR_MANIFEST_CHUNK,
  AVATAR_MANIFEST_MAX_BYTES,
  parseAvatarManifest,
  type AvatarManifest,
} from "./avatar-manifest.ts";

/** Hard file-size ceiling for shipped one-file packs (2 MiB). */
export const AVATAR_MAX_BYTES = 2 * 1024 * 1024;

/** Recommended square frame dimension in pixels. */
export const AVATAR_RECOMMENDED_SIZE = 256;

/** Recommended frame delay range in milliseconds (2 to 60 fps). */
export const AVATAR_MIN_DELAY_MS = 16;
export const AVATAR_MAX_DELAY_MS = 500;

/** Known BotState names from `src/lib/mascot.ts` (kept here so `shared/` has no UI import). */
export const KNOWN_BOT_STATES: ReadonlySet<string> = new Set([
  // Lifecycle
  "sleeping", "waking", "idle", "listening", "thinking", "searching", "working",
  // Reactions
  "excited", "surprised", "suspicious", "angry", "drowsy", "happy", "curious",
  "confused", "bored", "proud", "shy", "sad", "laughing", "scared", "playful", "celebrate",
  // Bot morphs
  "orbit", "radar", "progress",
  // Product cycle
  "spawning", "humming", "loading", "dictating", "writing", "sending", "receiving",
  "uploading", "notifying", "alerting", "dragging", "bouncing", "powering-down",
  // Actions
  "fleet", "crash", "memory", "tools", "routine", "screen", "git", "webhook",
  "computer", "typing", "speaking", "sneaking",
]);

/** High-traffic states highlighted on the Studio coverage card. */
export const CORE_AVATAR_STATES: readonly string[] = [
  "thinking",
  "working",
  "speaking",
  "listening",
  "tools",
  "computer",
  "memory",
];

export type AvatarCheckStatus = "pass" | "warn" | "fail";

export interface AvatarChecklistRow {
  id: string;
  label: string;
  status: AvatarCheckStatus;
  detail: string;
}

export interface AvatarValidationReport {
  fileName: string | null;
  byteCount: number;
  isWebP: boolean;
  isExtendedWebP: boolean;
  hasManifestChunk: boolean;
  manifestBytes: number;
  manifest: AvatarManifest | null;
  coveredCoreStates: string[];
  missingCoreStates: string[];
  unknownStates: string[];
  hasWildcard: boolean;
  hasThreePartState: boolean;
  rangesValid: boolean;
  checks: AvatarChecklistRow[];
  ok: boolean;
}

function readFourcc(bytes: Uint8Array, offset: number): string {
  return (
    String.fromCharCode(bytes[offset] ?? 0) +
    String.fromCharCode(bytes[offset + 1] ?? 0) +
    String.fromCharCode(bytes[offset + 2] ?? 0) +
    String.fromCharCode(bytes[offset + 3] ?? 0)
  );
}

function readUint32LE(bytes: Uint8Array, offset: number): number {
  const b0 = bytes[offset] ?? 0;
  const b1 = bytes[offset + 1] ?? 0;
  const b2 = bytes[offset + 2] ?? 0;
  const b3 = bytes[offset + 3] ?? 0;
  return b0 + (b1 << 8) + (b2 << 16) + b3 * 0x1000000;
}

interface RiffChunkSlice {
  fourcc: string;
  start: number;
  size: number;
}

function scanWebpChunks(bytes: Uint8Array): RiffChunkSlice[] | null {
  if (bytes.length < 12) return null;
  if (readFourcc(bytes, 0) !== "RIFF" || readFourcc(bytes, 8) !== "WEBP") return null;
  const chunks: RiffChunkSlice[] = [];
  let at = 12;
  while (at + 8 <= bytes.length) {
    const fourcc = readFourcc(bytes, at);
    const size = readUint32LE(bytes, at + 4);
    const start = at + 8;
    if (start + size > bytes.length) return null;
    chunks.push({ fourcc, start, size });
    at = start + size + (size % 2);
  }
  return chunks;
}

function formatBytes(byteCount: number): string {
  if (byteCount >= 1024 * 1024) {
    return `${(byteCount / (1024 * 1024)).toFixed(2)} MiB`;
  }
  return `${Math.max(1, Math.round(byteCount / 1024))} KiB`;
}

/**
 * Inspect raw WebP bytes and return a structured validation report mapped to
 * the BotFleet second-avatar checklist.
 */
export function validateAvatarPackBytes(
  bytes: Uint8Array,
  fileName: string | null = null,
): AvatarValidationReport {
  const byteCount = bytes.length;
  const chunks = scanWebpChunks(bytes);
  const isWebP = chunks !== null;
  const vp8xChunk = chunks?.find((chunk) => chunk.fourcc === "VP8X") ?? null;
  const isExtendedWebP = vp8xChunk !== null;
  const hasAnimationChunks = Boolean(chunks?.some((chunk) => chunk.fourcc === "ANIM" || chunk.fourcc === "ANMF"));
  const avatChunk = chunks?.find((chunk) => chunk.fourcc === AVATAR_MANIFEST_CHUNK) ?? null;
  const hasManifestChunk = avatChunk !== null;
  const manifestBytes = avatChunk?.size ?? 0;

  let manifest: AvatarManifest | null = null;
  if (avatChunk && avatChunk.size <= AVATAR_MANIFEST_MAX_BYTES) {
    try {
      const slice = bytes.subarray(avatChunk.start, avatChunk.start + avatChunk.size);
      const text = new TextDecoder("utf-8", { fatal: false }).decode(slice);
      manifest = parseAvatarManifest(text);
    } catch {
      manifest = null;
    }
  }

  const checks: AvatarChecklistRow[] = [];

  // 1. Container format
  checks.push({
    id: "container",
    label: "Extended WebP container",
    status: !isWebP ? "fail" : isExtendedWebP ? "pass" : "fail",
    detail: !isWebP
      ? "Expected a RIFF/WEBP container."
      : isExtendedWebP
        ? hasAnimationChunks
          ? "Extended WebP (VP8X) with animation chunks."
          : "Extended WebP (VP8X) detected."
        : "Simple WebP lacks a VP8X chunk.\u00a0 Export an animated WebP so an AVAT manifest can be embedded.",
  });

  // 2. File size budget (< 2 MiB)
  checks.push({
    id: "size-budget",
    label: "File size under 2 MiB",
    status: byteCount === 0 ? "fail" : byteCount < AVATAR_MAX_BYTES ? "pass" : "fail",
    detail:
      byteCount === 0
        ? "File is empty."
        : byteCount < AVATAR_MAX_BYTES
          ? `${formatBytes(byteCount)} of 2.00 MiB budget.`
          : `${formatBytes(byteCount)} exceeds the 2.00 MiB budget.`,
  });

  // 3. Embedded AVAT manifest
  checks.push({
    id: "manifest-chunk",
    label: "Embedded AVAT manifest",
    status:
      !hasManifestChunk
        ? "fail"
        : manifestBytes > AVATAR_MANIFEST_MAX_BYTES
          ? "fail"
          : manifest
            ? "pass"
            : "fail",
    detail: !hasManifestChunk
      ? "No AVAT chunk found.\u00a0 File plays as a plain looping image until built with scripts/avatar-build.ts."
      : manifestBytes > AVATAR_MANIFEST_MAX_BYTES
        ? `AVAT chunk is ${formatBytes(manifestBytes)}, exceeding the 64 KiB cap.`
        : manifest
          ? `${manifest.name} · v${manifest.formatVersion} (${formatBytes(manifestBytes)}).`
          : "AVAT chunk is present but failed manifest schema validation.",
  });

  let hasWildcard = false;
  let hasThreePartState = false;
  let rangesValid = false;
  let coveredCoreStates: string[] = [];
  let missingCoreStates: string[] = [...CORE_AVATAR_STATES];
  let unknownStates: string[] = [];

  if (manifest) {
    const { width, height, count, delayMs } = manifest.frame;
    const isRecommended = width === AVATAR_RECOMMENDED_SIZE && height === AVATAR_RECOMMENDED_SIZE;
    const isSquare = width === height;

    // 4. Frame geometry
    checks.push({
      id: "dimensions",
      label: "Frame dimensions (256×256)",
      status: isRecommended ? "pass" : isSquare && width <= 512 ? "warn" : "fail",
      detail: isRecommended
        ? "256×256 pixels."
        : isSquare && width <= 512
          ? `${width}×${height} pixels.\u00a0 Recommended size is 256×256.`
          : `${width}×${height} pixels.\u00a0 Use a square 256×256 canvas.`,
    });

    // 5. Frame timing
    const delayOk = delayMs >= AVATAR_MIN_DELAY_MS && delayMs <= AVATAR_MAX_DELAY_MS;
    const fps = Math.round(1000 / delayMs);
    checks.push({
      id: "timing",
      label: "Frame rate & delay",
      status: delayOk ? "pass" : "warn",
      detail: delayOk
        ? `${count} frames at ${delayMs} ms (~${fps} fps).`
        : `${count} frames at ${delayMs} ms (~${fps} fps).\u00a0 Typical packs use 83 ms (~12 fps).`,
    });

    // 6. Resting frame
    const restingOk = manifest.restingFrame >= 0 && manifest.restingFrame < count;
    checks.push({
      id: "resting-frame",
      label: "Resting frame in bounds",
      status: restingOk ? "pass" : "fail",
      detail: restingOk
        ? `Frame ${manifest.restingFrame} of 0…${count - 1}.`
        : `restingFrame ${manifest.restingFrame} is outside 0…${count - 1}.`,
    });

    // 7. Wildcard state
    const stateEntries = Object.entries(manifest.states);
    hasWildcard = Object.prototype.hasOwnProperty.call(manifest.states, AVATAR_ANY_STATE);
    checks.push({
      id: "wildcard",
      label: "Wildcard fallback state (*)",
      status: hasWildcard ? "pass" : "warn",
      detail: hasWildcard
        ? "Unnamed bot states fall back cleanly to \"*\"."
        : "Add a \"*\" entry so unnamed bot states keep resting smoothly.",
    });

    // 8. Frame ranges
    const invalidRanges: string[] = [];
    for (const [stateName, entry] of stateEntries) {
      if (entry.enter && entry.hold && entry.return) {
        hasThreePartState = true;
      }
      for (const part of ["enter", "hold", "return"] as const) {
        const range = entry[part];
        if (!range) continue;
        if (range.from < 0 || range.to < range.from || range.to >= count) {
          invalidRanges.push(`${stateName}.${part} (${range.from}…${range.to})`);
        }
      }
    }
    rangesValid = invalidRanges.length === 0;
    checks.push({
      id: "ranges",
      label: "State frame ranges valid",
      status: rangesValid ? "pass" : "fail",
      detail: rangesValid
        ? `Checked ${stateEntries.length} state definition(s) within 0…${count - 1}.`
        : `Out-of-bounds range(s): ${invalidRanges.join(", ")}.`,
    });

    // 9. Enter / hold / return choreography
    checks.push({
      id: "choreography",
      label: "Transition choreography",
      status: hasThreePartState ? "pass" : "warn",
      detail: hasThreePartState
        ? "Includes enter/hold/return ranges for smooth transitions."
        : "Hold-only pack.\u00a0 Adding enter and return ranges smooths state changes.",
    });

    // 10. BotState vocabulary alignment
    const namedStates = stateEntries.map(([key]) => key).filter((key) => key !== AVATAR_ANY_STATE);
    unknownStates = namedStates.filter((key) => !KNOWN_BOT_STATES.has(key));
    coveredCoreStates = CORE_AVATAR_STATES.filter((key) => Object.prototype.hasOwnProperty.call(manifest.states, key));
    missingCoreStates = CORE_AVATAR_STATES.filter((key) => !Object.prototype.hasOwnProperty.call(manifest.states, key));
    checks.push({
      id: "vocabulary",
      label: "BotState vocabulary & coverage",
      status: unknownStates.length > 0 ? "warn" : "pass",
      detail:
        unknownStates.length > 0
          ? `Unknown state name(s): ${unknownStates.join(", ")}.\u00a0 Core covered: ${coveredCoreStates.length}/${CORE_AVATAR_STATES.length}.`
          : `All ${namedStates.length} named state(s) match BotState.\u00a0 Core covered: ${coveredCoreStates.length}/${CORE_AVATAR_STATES.length}.`,
    });
  }

  const ok = checks.every((row) => row.status !== "fail");

  return {
    fileName,
    byteCount,
    isWebP,
    isExtendedWebP,
    hasManifestChunk,
    manifestBytes,
    manifest,
    coveredCoreStates,
    missingCoreStates,
    unknownStates,
    hasWildcard,
    hasThreePartState,
    rangesValid,
    checks,
    ok,
  };
}
