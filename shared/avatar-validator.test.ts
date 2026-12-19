import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

import { embedAvatarManifest, type AvatarManifest } from "./avatar-manifest.ts";
import { AVATAR_MAX_BYTES, validateAvatarPackBytes } from "./avatar-validator.ts";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "..");

function makeExtendedWebp(chunkData: Uint8Array | null = null): Buffer {
  const vp8xPayload = Buffer.alloc(10, 0);
  vp8xPayload[0] = 0x02; // animation flag
  const chunks: Array<[string, Buffer]> = [["VP8X", vp8xPayload]];
  if (chunkData) chunks.push(["AVAT", Buffer.from(chunkData)]);
  chunks.push(["ANIM", Buffer.alloc(6, 0)]);

  let payloadSize = 4; // WEBP
  for (const [, data] of chunks) {
    payloadSize += 8 + data.length + (data.length % 2);
  }
  const out = Buffer.alloc(8 + payloadSize);
  out.write("RIFF", 0, "latin1");
  out.writeUInt32LE(payloadSize, 4);
  out.write("WEBP", 8, "latin1");
  let offset = 12;
  for (const [fourcc, data] of chunks) {
    out.write(fourcc, offset, "latin1");
    out.writeUInt32LE(data.length, offset + 4);
    data.copy(out, offset + 8);
    offset += 8 + data.length + (data.length % 2);
  }
  return out;
}

describe("validateAvatarPackBytes", () => {
  it("passes on the shipped tvface-default.webp pack", () => {
    const bytes = readFileSync(join(ROOT, "public/tv-face/packs/tvface-default.webp"));
    const report = validateAvatarPackBytes(new Uint8Array(bytes), "tvface-default.webp");
    expect(report.isWebP).toBe(true);
    expect(report.isExtendedWebP).toBe(true);
    expect(report.hasManifestChunk).toBe(true);
    expect(report.manifest).not.toBeNull();
    expect(report.hasWildcard).toBe(true);
    expect(report.rangesValid).toBe(true);
    expect(report.byteCount).toBeLessThan(AVATAR_MAX_BYTES);
    expect(report.ok).toBe(true);
  });

  it("flags a non-WebP buffer as failing", () => {
    const report = validateAvatarPackBytes(new Uint8Array([1, 2, 3, 4]), "bad.png");
    expect(report.isWebP).toBe(false);
    expect(report.ok).toBe(false);
    expect(report.checks.find((c) => c.id === "container")?.status).toBe("fail");
  });

  it("flags an extended WebP without an AVAT chunk", () => {
    const report = validateAvatarPackBytes(new Uint8Array(makeExtendedWebp()), "plain.webp");
    expect(report.isExtendedWebP).toBe(true);
    expect(report.hasManifestChunk).toBe(false);
    expect(report.ok).toBe(false);
    expect(report.checks.find((c) => c.id === "manifest-chunk")?.status).toBe("fail");
  });

  it("detects out-of-bounds state ranges and unknown state names", () => {
    const manifest: AvatarManifest = {
      formatVersion: 1,
      name: "demo-avatar",
      frame: { width: 256, height: 256, count: 20, delayMs: 83 },
      restingFrame: 0,
      states: {
        working: { hold: { from: 0, to: 25 } },
        nonexistent_mood: { hold: { from: 0, to: 5 } },
      },
    };
    const packed = embedAvatarManifest(makeExtendedWebp(), manifest);
    const report = validateAvatarPackBytes(new Uint8Array(packed), "demo.webp");
    expect(report.ok).toBe(false);
    expect(report.rangesValid).toBe(false);
    expect(report.hasWildcard).toBe(false);
    expect(report.unknownStates).toEqual(["nonexistent_mood"]);
    expect(report.checks.find((c) => c.id === "ranges")?.status).toBe("fail");
    expect(report.checks.find((c) => c.id === "wildcard")?.status).toBe("warn");
    expect(report.checks.find((c) => c.id === "vocabulary")?.status).toBe("warn");
  });

  it("warns cleanly on non-256 square packs and passes valid three-part packs", () => {
    const manifest: AvatarManifest = {
      formatVersion: 1,
      name: "robot-buddy",
      frame: { width: 128, height: 128, count: 40, delayMs: 83 },
      restingFrame: 0,
      states: {
        "*": { hold: { from: 0, to: 9 } },
        working: {
          enter: { from: 10, to: 19 },
          hold: { from: 20, to: 29 },
          return: { from: 30, to: 39 },
        },
      },
    };
    const packed = embedAvatarManifest(makeExtendedWebp(), manifest);
    const report = validateAvatarPackBytes(new Uint8Array(packed), "robot-buddy.webp");
    expect(report.ok).toBe(true);
    expect(report.hasThreePartState).toBe(true);
    expect(report.coveredCoreStates).toEqual(["working"]);
    expect(report.checks.find((c) => c.id === "dimensions")?.status).toBe("warn");
  });
});
