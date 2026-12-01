import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { buildMacFeed, macArtifactNames, regenerateMacFeed, resolveFeedVersion } from "./regenerate-mac-feed.mjs";
import { verifyReleaseAssets } from "./verify-release-assets.mjs";
import { verifyReleaseTag } from "./verify-release-tag.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const VERSION = "1.0.31";
const builderRequire = createRequire(createRequire(import.meta.url).resolve("electron-builder"));

function fixture() {
  const directory = mkdtempSync(join(tmpdir(), "botfleet-release-"));
  const files = [
    `BotFleet-${VERSION}-arm64.zip`,
    `BotFleet-${VERSION}-x64.zip`,
    `BotFleet-${VERSION}-arm64.dmg`,
    `BotFleet-${VERSION}-x64.dmg`,
  ];
  for (const file of files) writeFileSync(join(directory, file), `bytes:${file}`);
  for (const file of files) {
    execFileSync(process.platform === "win32" ? "python" : "python3", ["-c", `
import base64,gzip,hashlib,json,sys
from pathlib import Path
p=Path(sys.argv[1]); data=p.read_bytes()
blockmap={"version":"2","files":[{"name":"file","offset":0,"checksums":[base64.b64encode(hashlib.blake2b(data,digest_size=18).digest()).decode("ascii")],"sizes":[len(data)]}]}
Path(str(p)+".blockmap").write_bytes(gzip.compress(json.dumps(blockmap).encode()))
`, join(directory, file)]);
  }
  cpSync(join(directory, files[2]), join(directory, "BotFleet.dmg"));
  cpSync(join(directory, files[3]), join(directory, "BotFleet-intel.dmg"));
  writeFileSync(join(directory, "latest-mac.yml"), buildMacFeed(directory, VERSION, "2026-09-12T00:00:00.000Z"));
  return { directory, files };
}

test("the assembled release has exact feeds, hashes, blockmaps, packages, and stable downloads", () => {
  const { directory } = fixture();
  try {
    assert.doesNotThrow(() => verifyReleaseAssets(directory, VERSION));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("the verifier rejects stale feed bytes and stale stable downloads", () => {
  const staleFeed = fixture();
  const staleAlias = fixture();
  try {
    writeFileSync(join(staleFeed.directory, staleFeed.files[0]), "changed after feed generation");
    assert.throws(() => verifyReleaseAssets(staleFeed.directory, VERSION), /hash or size mismatch/);

    writeFileSync(join(staleAlias.directory, "BotFleet.dmg"), "stale alias");
    assert.throws(() => verifyReleaseAssets(staleAlias.directory, VERSION), /does not match/);
  } finally {
    rmSync(staleFeed.directory, { recursive: true, force: true });
    rmSync(staleAlias.directory, { recursive: true, force: true });
  }
});

test("mac feed regeneration replaces duplicate intermediate entries deterministically", () => {
  const { directory } = fixture();
  try {
    const feedPath = join(directory, "latest-mac.yml");
    writeFileSync(feedPath, "version: 0.0.0\nfiles:\n  - url: duplicate.zip\n");
    regenerateMacFeed({ feedPath, version: VERSION, releaseDate: "2026-09-12T00:00:00.000Z" });
    const text = readFileSync(feedPath, "utf8");
    assert.equal([...text.matchAll(/^\s{2}- url:/gm)].length, 4);
    assert.equal(new Set([...text.matchAll(/^\s{2}- url:\s+(\S+)/gm)].map((match) => match[1])).size, 4);
    assert.doesNotThrow(() => verifyReleaseAssets(directory, VERSION));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("the mac feed names the stamped release, not the package.json floor", () => {
  // package.json's version is the FLOOR of the stamp scheme, and it is also
  // the version already installed on the owner's Mac.  The first unified
  // release died regenerating the feed because the script fell back to it:
  // the run looked for BotFleet-1.0.31-arm64.zip while the build had made
  // BotFleet-1.0.2193-arm64.zip.
  assert.equal(resolveFeedVersion({ env: { BOTFLEET_BUILD_VERSION: " 1.0.2193 " } }), "1.0.2193");
  // An unset or blank stamp falls back to the floor, which is right for a
  // local build that never stamped one.
  assert.equal(resolveFeedVersion({ env: { BOTFLEET_BUILD_VERSION: "" } }), VERSION);
  assert.equal(resolveFeedVersion({ env: {} }), VERSION);

  // And the feed the release writes names the stamped version and its files.
  const pinned = "1.0.2193";
  const directory = mkdtempSync(join(tmpdir(), "botfleet-feed-"));
  try {
    for (const file of macArtifactNames(pinned)) {
      writeFileSync(join(directory, file), `bytes:${file}`);
    }
    const feedPath = join(directory, "latest-mac.yml");
    regenerateMacFeed({
      feedPath,
      version: resolveFeedVersion({ env: { BOTFLEET_BUILD_VERSION: pinned } }),
      releaseDate: "2026-10-24T00:00:00.000Z",
    });
    const feed = readFileSync(feedPath, "utf8");
    assert.match(feed, new RegExp(`^version: ${pinned}$`, "m"));
    for (const file of macArtifactNames(pinned)) {
      assert.ok(feed.includes(file), `the feed lists ${file}`);
    }
    assert.doesNotMatch(feed, new RegExp(`^version: ${VERSION}$`, "m"));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("a missing release artifact names the version instead of failing bare", () => {
  const directory = mkdtempSync(join(tmpdir(), "botfleet-feed-missing-"));
  try {
    assert.throws(
      () => buildMacFeed(directory, "1.0.2193"),
      /missing release artifact BotFleet-1\.0\.2193-arm64\.zip for version 1\.0\.2193/,
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("valid artifact feeds cannot hide a corrupt or stale installer blockmap", () => {
  const corrupt = fixture();
  const stale = fixture();
  try {
    writeFileSync(join(corrupt.directory, `${corrupt.files[0]}.blockmap`), "corrupt map");
    assert.throws(() => verifyReleaseAssets(corrupt.directory, VERSION), /invalid blockmap/);
    cpSync(join(stale.directory, `${stale.files[1]}.blockmap`), join(stale.directory, `${stale.files[0]}.blockmap`));
    assert.throws(() => verifyReleaseAssets(stale.directory, VERSION), /invalid blockmap/);
  } finally {
    rmSync(corrupt.directory, { recursive: true, force: true });
    rmSync(stale.directory, { recursive: true, force: true });
  }
});

test("validates multiple chunks produced by the installed Electron packager", async () => {
  const { directory, files } = fixture();
  try {
    const { buildBlockMap } = builderRequire("app-builder-lib/out/targets/blockmap/blockmap.js");
    const artifact = join(directory, files[0]);
    writeFileSync(artifact, Buffer.alloc(100_000, 91));
    await buildBlockMap(artifact, "gzip", `${artifact}.blockmap`);
    writeFileSync(join(directory, "latest-mac.yml"), buildMacFeed(directory, VERSION, "2026-09-12T00:00:00.000Z"));
    assert.doesNotThrow(() => verifyReleaseAssets(directory, VERSION));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("release tags must resolve to the pinned build, including nested annotated tags", async () => {
  const sha = "a".repeat(40);
  const annotation = "b".repeat(40);
  const nested = "c".repeat(40);
  const identity = { repo: "Simple-With-Us/BotFleet", tag: `v${VERSION}`, sha };
  const commit = (value) => ({ status: 200, body: { object: { type: "commit", sha: value } } });
  assert.deepEqual(await verifyReleaseTag({ ...identity, request: async () => commit(sha) }), { exists: true });
  await assert.rejects(verifyReleaseTag({ ...identity, request: async () => commit("d".repeat(40)) }), /different commit/);
  const calls = [];
  const request = async (path) => {
    calls.push(path);
    if (path.endsWith(`/tags/${nested}`)) return commit(sha);
    return { status: 200, body: { object: { type: "tag", sha: path.endsWith(`/tags/${annotation}`) ? nested : annotation } } };
  };
  assert.deepEqual(await verifyReleaseTag({ ...identity, request }), { exists: true });
  assert.deepEqual(calls, [
    `repos/${identity.repo}/git/ref/tags/${identity.tag}`,
    `repos/${identity.repo}/git/tags/${annotation}`,
    `repos/${identity.repo}/git/tags/${nested}`,
  ]);
});

test("native Mac is the only public desktop distribution", () => {
  for (const file of ["release.yml", "mac-commit-build.yml"]) {
    assert.throws(() => readFileSync(join(ROOT, ".github/workflows", file)), { code: "ENOENT" });
  }
  const pkg = JSON.parse(readFileSync(join(ROOT, "package.json"), "utf8"));
  assert.equal(pkg.scripts["package:mac:release"], undefined);
  assert.equal(pkg.scripts["package:mac:x64:release"], undefined);
  assert.equal(pkg.scripts["dev:desktop"], undefined);
  assert.ok(pkg.scripts["package:mac:local"], "retain internal compatibility gate until dependent tests migrate");
  const links = [
    readFileSync(join(ROOT, "README.md"), "utf8"),
    readFileSync(join(ROOT, "apps/docs/content/docs/getting-started/installation.mdx"), "utf8"),
    readFileSync(join(ROOT, "apps/site/features.json"), "utf8"),
  ];
  for (const text of links) {
    assert.match(text, /releases\/download\/v[^/]+-native\/BotFleetMac-[^/]+\.dmg/);
    assert.doesNotMatch(text, /releases\/latest\/download\/BotFleet(?:-intel)?\.dmg/);
  }
  assert.doesNotMatch(readFileSync(join(ROOT, "apps/site/template.html"), "utf8"), /MAC_DOWNLOAD_INTEL_URL/);
});

test("only a missing ref permits tag creation; failed queries and broken chains fail closed", async () => {
  const identity = { repo: "Simple-With-Us/BotFleet", tag: `v${VERSION}`, sha: "a".repeat(40) };
  assert.deepEqual(await verifyReleaseTag({ ...identity, request: async () => ({ status: 404 }) }), { exists: false });
  for (const status of [401, 403, 429, 500]) {
    await assert.rejects(verifyReleaseTag({ ...identity, request: async () => ({ status }) }), /Cannot verify release tag/);
  }
  let calls = 0;
  await assert.rejects(verifyReleaseTag({ ...identity, request: async () => ++calls === 1
    ? { status: 200, body: { object: { type: "tag", sha: "b".repeat(40) } } }
    : { status: 404 } }), /Cannot peel release tag/);
  await assert.rejects(verifyReleaseTag({ ...identity, request: async () => ({ status: 200, body: { object: { type: "tag", sha: "b".repeat(40) } } }) }), /Invalid release tag chain/);
});
