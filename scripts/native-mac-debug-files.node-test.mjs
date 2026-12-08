import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const helper = join(root, "scripts", "native-mac-debug-files.sh");
const workflow = join(root, ".github", "workflows", "native-mac-release.yml");

// Built in pieces so no credential-shaped literal ever lands in this file.
const TOKEN = ["unit", "test", "auth", "token"].join("-");
const ORG = "unit-test-org";
const PROJECT = "unit-test-project";

function fixture(t, { dsyms = true, fakes = {} } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "bf-dsym-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const archive = join(dir, "BotFleetMac.xcarchive");
  if (dsyms) mkdirSync(join(archive, "dSYMs", "BotFleet.app.dSYM"), { recursive: true });
  const bin = join(dir, "bin");
  mkdirSync(bin, { recursive: true });
  const calls = join(dir, "calls.log");
  for (const [name, body] of Object.entries(fakes)) {
    const path = join(bin, name);
    writeFileSync(path, body);
    chmodSync(path, 0o755);
  }
  return { dir, archive, bin, calls };
}

/** A fake sentry-cli that records argv and whether the token rode in env. */
function fakeSentryCli(calls, { fail = false } = {}) {
  const lines = [
    "#!/bin/bash",
    `printf '%s\\n' "$*" >> "${calls}"`,
    `printf 'token-in-env=%s\\n' "\${SENTRY_AUTH_TOKEN:+yes}" >> "${calls}"`,
    `printf 'org=%s project=%s\\n' "\${SENTRY_ORG:-}" "\${SENTRY_PROJECT:-}" >> "${calls}"`,
  ];
  if (fail) {
    // Echoes every shape the helper must redact, then fails the upload.
    lines.push(
      "printf 'upload failed for %s\\n' \"$SENTRY_AUTH_TOKEN\" >&2",
      "printf 'sntry%s_%s\\n' s AbC123xYz >&2",
      "printf 'Authorization: Bearer %s\\n' er-live-value >&2",
      "exit 3",
    );
  }
  return lines.join("\n") + "\n";
}

function run(f, extraEnv = {}) {
  return spawnSync("bash", [helper, f.archive], {
    encoding: "utf8",
    env: {
      PATH: `${f.bin}:/usr/bin:/bin`,
      TMPDIR: f.dir,
      HOME: f.dir,
      SENTRY_ORG: ORG,
      SENTRY_PROJECT: PROJECT,
      ...extraEnv,
    },
  });
}

test("uploads the archive dSYMs with the token in the environment only", (t) => {
  const f = fixture(t);
  writeFake(f, "sentry-cli", fakeSentryCli(f.calls));
  const result = run(f, { SENTRY_AUTH_TOKEN: TOKEN });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /ok: Mac debug files uploaded to Sentry \(unit-test-org\/unit-test-project\)/);
  const calls = readFileSync(f.calls, "utf8");
  assert.match(calls, new RegExp(`^debug-files upload --include-sources ${f.archive}/dSYMs$`, "m"));
  assert.match(calls, /^token-in-env=yes$/m);
  assert.match(calls, /^org=unit-test-org project=unit-test-project$/m);
  assert.ok(!calls.includes(TOKEN), "the token must never be a process argument");
  assert.ok(!(result.stdout + result.stderr).includes(TOKEN), "the token must never be printed");
});

test("skips without a token and never invokes the tool", (t) => {
  const f = fixture(t);
  writeFake(f, "sentry-cli", fakeSentryCli(f.calls));
  const result = run(f, {});
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /no SENTRY_AUTH_TOKEN resolved/);
  assert.equal(existsSync(f.calls), false);
});

test("skips without a configured Sentry organization or project", (t) => {
  for (const missing of [{ SENTRY_ORG: "" }, { SENTRY_PROJECT: "" }]) {
    const f = fixture(t);
    writeFake(f, "sentry-cli", fakeSentryCli(f.calls));
    const result = run(f, { SENTRY_AUTH_TOKEN: TOKEN, ...missing });
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, /SENTRY_ORG and SENTRY_PROJECT must be configured/);
    assert.equal(existsSync(f.calls), false);
  }
});

test("skips when the archive carries no dSYMs", (t) => {
  const f = fixture(t, { dsyms: false });
  const result = run(f, { SENTRY_AUTH_TOKEN: TOKEN });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /no dSYMs/);
});

test("a failed upload still exits 0 and prints only a redacted tail", (t) => {
  const f = fixture(t);
  writeFake(f, "sentry-cli", fakeSentryCli(f.calls, { fail: true }));
  const result = run(f, { SENTRY_AUTH_TOKEN: TOKEN });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const shown = result.stdout + result.stderr;
  assert.match(shown, /Sentry debug-files upload failed \(rc=3\); the release continues/);
  assert.match(shown, /\[redacted\]/);
  assert.ok(!shown.includes(TOKEN), "the live token must be redacted");
  assert.ok(!shown.includes("AbC123xYz"), "token shapes must be redacted");
  assert.ok(!shown.includes("er-live-value"), "bearer values must be redacted");
});

test("falls back to the pinned npx package when sentry-cli is absent", (t) => {
  const f = fixture(t);
  writeFake(f, "npx", fakeSentryCli(f.calls));
  const result = run(f, { SENTRY_AUTH_TOKEN: TOKEN });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const calls = readFileSync(f.calls, "utf8");
  assert.match(calls, /^--yes @sentry\/cli@2\.58\.6 debug-files upload --include-sources /m);
});

test("usage error without an archive argument", () => {
  const result = spawnSync("bash", [helper], { encoding: "utf8" });
  assert.equal(result.status, 64);
  assert.match(result.stderr, /usage: native-mac-debug-files\.sh/);
});

test("the release workflow loads the token optionally and uploads after archiving", () => {
  const yml = readFileSync(workflow, "utf8");
  const load = yml.indexOf("Load the Sentry DSN and auth token (optional)");
  const archive = yml.indexOf("Archive BotFleetMac");
  const upload = yml.indexOf("Upload Mac debug files to Sentry (best-effort)");
  assert.ok(load !== -1 && upload !== -1, "both steps must exist");
  assert.ok(load < upload && archive < upload, "the upload runs after the archive, with the token loaded");
  assert.match(yml, /names: SENTRY_DSN SENTRY_AUTH_TOKEN/);
  assert.match(yml, /GH_FALLBACK_SENTRY_AUTH_TOKEN:/);
  const uploadStep = yml.slice(upload, yml.indexOf("\n      - name:", upload));
  assert.match(uploadStep, /SENTRY_ORG: simple-with-us/);
  assert.match(uploadStep, /SENTRY_PROJECT: botfleet/);
  assert.match(yml, /bash scripts\/native-mac-debug-files\.sh "\$RUNNER_TEMP\/BotFleetMac\.xcarchive"/);
});

function writeFake(f, name, body) {
  const path = join(f.bin, name);
  writeFileSync(path, body);
  chmodSync(path, 0o755);
}
