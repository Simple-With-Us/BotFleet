/**
 * Static gate: avatar framework docs + TV-Face pack registry stay aligned.
 * Run: node --test scripts/avatar-framework-checklist.mjs
 * (also pulled into vitest via naming *.test.mjs if desired)
 */
import { test } from "vitest";
import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";

const root = process.cwd();

test("framework docs exist and cross-link", () => {
  for (const rel of [
    "docs/AVATAR-FRAMEWORK.md",
    "docs/AVATAR-AUTHORING.md",
    "docs/AVATAR-PACKAGING-GUIDELINES.md",
    "docs/AVATAR-SECOND-AVATAR-CHECKLIST.md",
    "docs/TVFACE-ONE-FILE-CONVERSION.md",
  ]) {
    assert.ok(existsSync(join(root, rel)), rel);
  }
  const framework = readFileSync(join(root, "docs/AVATAR-FRAMEWORK.md"), "utf8");
  assert.match(framework, /AVATAR-AUTHORING/);
  assert.match(framework, /tvface/);
  assert.match(framework, /AnimatedFileAvatar/);
  assert.match(framework, /MULTI_GIF_ONLY|multiGifOnly|fleet/);
  const packaging = readFileSync(join(root, "docs/AVATAR-PACKAGING-GUIDELINES.md"), "utf8");
  assert.match(packaging, /Primary path for new avatars/);
  assert.match(packaging, /AVATAR-FRAMEWORK/);
});

test("web and Swift multiGifOnly sets match", () => {
  const packs = readFileSync(join(root, "src/components/tv-face/packs.ts"), "utf8");
  const swift = readFileSync(
    join(root, "ios/Sources/CompanionCore/TVFaceOneFilePacks.swift"),
    "utf8",
  );
  const webStates = [...packs.matchAll(/"(fleet|routine|screen|git|webhook)"/g)].map((m) => m[1]);
  const unique = [...new Set(webStates)];
  for (const s of ["fleet", "routine", "screen", "git", "webhook"]) {
    assert.ok(unique.includes(s), `web packs.ts missing ${s}`);
    assert.ok(swift.includes(`"${s}"`) || swift.includes(s), `Swift missing ${s}`);
  }
});

test("shipped one-file packs exist and stay under 2 MiB", () => {
  const dir = join(root, "public/tv-face/packs");
  const files = readdirSync(dir).filter((n) => n.endsWith(".webp"));
  assert.ok(files.length >= 12, `expected many packs, got ${files.length}`);
  const max = 2 * 1024 * 1024;
  for (const name of files) {
    const size = statSync(join(dir, name)).size;
    assert.ok(size < max, `${name} is ${size} bytes (>= 2 MiB)`);
    assert.ok(size > 10_000, `${name} looks empty (${size})`);
  }
});

test("bot-avatar crops include tvface and animated", () => {
  const src = readFileSync(join(root, "shared/bot-avatar.ts"), "utf8");
  for (const crop of ["mascot", "tvface", "animated", "circle"]) {
    assert.ok(src.includes(`"${crop}"`), crop);
  }
  assert.ok(src.includes("shell") && src.includes("recolorable"));
});
