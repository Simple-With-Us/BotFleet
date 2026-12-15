// Run with:  node --test deploy/linux-server/verify-live-revision.node-test.mjs
import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const directory = dirname(fileURLToPath(import.meta.url));
const script = join(directory, "verify-live-revision.mjs");

const COMMIT_A = "a".repeat(40);
const COMMIT_B = "b".repeat(40);

// A stub harness that answers /api/health with a fixed payload.
async function stubHealth(payload, { status = 200, raw = null } = {}) {
  const server = createServer((req, res) => {
    if (req.url !== "/api/health") {
      res.writeHead(404).end();
      return;
    }
    res.writeHead(status, { "content-type": "application/json" });
    res.end(raw ?? JSON.stringify(payload));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return { baseUrl: `http://127.0.0.1:${port}`, close: () => new Promise((r) => server.close(r)) };
}

// Async on purpose: the stub health server lives in this process, so a
// blocking spawn would starve the very loop that has to answer the fetch.
function runVerify(args) {
  return new Promise((resolve) => {
    execFile(process.execPath, [script, ...args], { encoding: "utf8", timeout: 30_000 }, (error, stdout, stderr) => {
      resolve({ status: error ? (Number.isInteger(error.code) ? error.code : 1) : 0, stdout, stderr });
    });
  });
}

test("PASS when the live revision matches and the tree was clean", async (t) => {
  const stub = await stubHealth({ app: "botfleet", sourceCommit: COMMIT_A, sourceDirty: false });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", stub.baseUrl]);
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT PASS$/m);
});

test("NOT DEPLOYED when the live revision is a different commit", async (t) => {
  const stub = await stubHealth({ app: "botfleet", sourceCommit: COMMIT_B, sourceDirty: false });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", stub.baseUrl]);
  assert.equal(run.status, 1, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT NOT DEPLOYED$/m);
  assert.match(run.stdout, new RegExp(`live revision: ${COMMIT_B}`));
});

test("NOT DEPLOYED when the right commit booted from a dirty tree", async (t) => {
  const stub = await stubHealth({ app: "botfleet", sourceCommit: COMMIT_A, sourceDirty: true });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", stub.baseUrl]);
  assert.equal(run.status, 1, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT NOT DEPLOYED$/m);
  assert.match(run.stdout, /dirty tree/);
});

test("BLOCKED when the server cannot be reached", async () => {
  // Port 1 on loopback refuses: nothing in this suite listens there.
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", "http://127.0.0.1:1", "--timeout-ms", "2000"]);
  assert.equal(run.status, 2, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT BLOCKED$/m);
});

test("BLOCKED when the health answer is not JSON", async (t) => {
  const stub = await stubHealth(null, { raw: "this is not json" });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", stub.baseUrl]);
  assert.equal(run.status, 2, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT BLOCKED$/m);
});

test("BLOCKED when the payload predates the readback (no sourceCommit)", async (t) => {
  const stub = await stubHealth({ app: "botfleet", version: "1.0.31", ready: true });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", stub.baseUrl]);
  assert.equal(run.status, 2, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT BLOCKED$/m);
  assert.match(run.stdout, /predates the revision readback/);
});

test("BLOCKED when sourceCommit is not a string (malformed payloads never throw)", async (t) => {
  const stub = await stubHealth({ app: "botfleet", sourceCommit: 42, sourceDirty: false });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", stub.baseUrl]);
  assert.equal(run.status, 2, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT BLOCKED$/m);
});

test("a short --expect prefix is a usage error, never a PASS", async (t) => {
  const stub = await stubHealth({ app: "botfleet", sourceCommit: COMMIT_A, sourceDirty: false });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A.slice(0, 7), "--base-url", stub.baseUrl]);
  assert.equal(run.status, 2, run.stdout + run.stderr);
  assert.match(run.stderr, /full 40-character commit/);
});

test("BLOCKED when the server booted without a git identity (all zeros)", async (t) => {
  const stub = await stubHealth({ app: "botfleet", sourceCommit: "0".repeat(40), sourceDirty: true });
  t.after(stub.close);
  const run = await runVerify(["--expect", COMMIT_A, "--base-url", stub.baseUrl]);
  assert.equal(run.status, 2, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT BLOCKED$/m);
});

// A throwaway git history: A -> B on one line, A -> C on another.
function makeGitFixture() {
  const dir = mkdtempSync(join(tmpdir(), "botfleet-verify-ancestry-"));
  const env = {
    ...process.env,
    GIT_AUTHOR_NAME: "Verify Test", GIT_AUTHOR_EMAIL: "verify@example.invalid",
    GIT_COMMITTER_NAME: "Verify Test", GIT_COMMITTER_EMAIL: "verify@example.invalid",
  };
  const git = (...args) => execFileSync("git", ["-C", dir, ...args], { encoding: "utf8", env }).trim();
  git("init", "-q", "-b", "main");
  git("commit", "-q", "--allow-empty", "-m", "A");
  const a = git("rev-parse", "HEAD");
  git("commit", "-q", "--allow-empty", "-m", "B");
  const b = git("rev-parse", "HEAD");
  git("checkout", "-q", "-b", "side", a);
  git("commit", "-q", "--allow-empty", "-m", "C");
  const c = git("rev-parse", "HEAD");
  return { dir, a, b, c, cleanup: () => rmSync(dir, { recursive: true, force: true }) };
}

test("ancestor mode PASSes when the live revision descends from the expected commit", async (t) => {
  const fixture = makeGitFixture();
  t.after(fixture.cleanup);
  const stub = await stubHealth({ app: "botfleet", sourceCommit: fixture.b, sourceDirty: false });
  t.after(stub.close);
  const run = await runVerify(["--expect-ancestor", fixture.a, "--base-url", stub.baseUrl, "--checkout", fixture.dir]);
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT PASS$/m);
});

test("ancestor mode is NOT DEPLOYED for a live revision on a divergent line", async (t) => {
  const fixture = makeGitFixture();
  t.after(fixture.cleanup);
  const stub = await stubHealth({ app: "botfleet", sourceCommit: fixture.c, sourceDirty: false });
  t.after(stub.close);
  const run = await runVerify(["--expect-ancestor", fixture.b, "--base-url", stub.baseUrl, "--checkout", fixture.dir]);
  assert.equal(run.status, 1, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT NOT DEPLOYED$/m);
});

test("ancestor mode is BLOCKED when the checkout does not hold the commit", async (t) => {
  const fixture = makeGitFixture();
  t.after(fixture.cleanup);
  const stub = await stubHealth({ app: "botfleet", sourceCommit: fixture.b, sourceDirty: false });
  t.after(stub.close);
  const run = await runVerify(["--expect-ancestor", "f".repeat(40), "--base-url", stub.baseUrl, "--checkout", fixture.dir]);
  assert.equal(run.status, 2, run.stdout + run.stderr);
  assert.match(run.stdout, /^VERDICT BLOCKED$/m);
  assert.match(run.stdout, /not present in the checkout/);
});
