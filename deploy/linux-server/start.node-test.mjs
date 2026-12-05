// Run with:  node --test deploy/linux-server/start.node-test.mjs
import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const directory = dirname(fileURLToPath(import.meta.url));
const startSh = join(directory, "start.sh");
const commonSh = join(directory, "common.sh");

// A fake node that records every invocation's argv and no-ops, so the
// check-storage preflight passes and the server exec is observable.
function makeFixture() {
  const root = mkdtempSync(join(tmpdir(), "botfleet-start-heap-"));
  const runtime = join(root, "runtime");
  const code = join(root, "code");
  mkdirSync(join(runtime, "bin"), { recursive: true });
  mkdirSync(join(runtime, "data"), { recursive: true });
  mkdirSync(join(runtime, "logs"), { recursive: true });
  mkdirSync(join(code, "server"), { recursive: true });
  writeFileSync(join(runtime, "bin", "check-storage.mjs"), "// fixture\n");
  writeFileSync(join(code, "server", "index.ts"), "// fixture\n");
  const fakeNode = join(root, "node");
  writeFileSync(fakeNode, "#!/bin/sh\n{ printf 'call\\n'; printf '%s\\n' \"$@\"; printf 'end\\n'; } >>\"$FAKE_NODE_CALLS\"\nexit 0\n");
  chmodSync(fakeNode, 0o755);
  return { root, runtime, code, fakeNode, callsFile: join(root, "calls.log") };
}

function runStart(fixture, heapValue) {
  const env = { ...process.env, FAKE_NODE_CALLS: fixture.callsFile };
  if (heapValue === undefined) delete env.BF_NODE_HEAP_MB;
  else env.BF_NODE_HEAP_MB = heapValue;
  const result = spawnSync("sh", [startSh, fixture.runtime, fixture.code, fixture.fakeNode], { encoding: "utf8", env });
  assert.equal(result.error, undefined);
  return result;
}

function readCalls(callsFile) {
  if (!existsSync(callsFile)) return [];
  const calls = [];
  let current = null;
  for (const line of readFileSync(callsFile, "utf8").split("\n")) {
    if (line === "call") current = [];
    else if (line === "end") {
      calls.push(current);
      current = null;
    } else if (current !== null) current.push(line);
  }
  return calls;
}

function withFixture(fn) {
  return () => {
    const fixture = makeFixture();
    try {
      fn(fixture);
    } finally {
      rmSync(fixture.root, { recursive: true, force: true });
    }
  };
}

const hasHeapFlag = (call) => call.some((arg) => arg.startsWith("--max-old-space-size="));

test("start.sh pins the default V8 heap on the server exec only", { skip: process.platform === "win32" }, withFixture((fixture) => {
  const result = runStart(fixture);
  assert.equal(result.status, 0, result.stderr);
  const calls = readCalls(fixture.callsFile);
  assert.equal(calls.length, 2);
  assert.ok(calls[0].some((arg) => arg.endsWith("check-storage.mjs")));
  assert.equal(hasHeapFlag(calls[0]), false);
  assert.ok(calls[1].includes("--max-old-space-size=6144"));
  assert.ok(calls[1].includes("--experimental-strip-types"));
  assert.ok(calls[1].includes(join(fixture.code, "server", "index.ts")));
  assert.ok(calls[1].includes("--require-data-volume"));
  assert.equal(existsSync(join(fixture.runtime, "logs", "server.log")), true);
}));

test("start.sh honors BF_NODE_HEAP_MB including its bounds", { skip: process.platform === "win32" }, withFixture((fixture) => {
  for (const value of ["512", "3072", "65536", "006144"]) {
    rmSync(fixture.callsFile, { force: true });
    const result = runStart(fixture, value);
    assert.equal(result.status, 0, result.stderr);
    const calls = readCalls(fixture.callsFile);
    assert.equal(calls.length, 2);
    const expected = `--max-old-space-size=${Number.parseInt(value, 10)}`;
    assert.ok(calls[1].includes(expected), `expected ${expected} in ${JSON.stringify(calls[1])}`);
  }
}));

test("start.sh rejects a bad heap with exit 2 before reaching the server", { skip: process.platform === "win32" }, withFixture((fixture) => {
  for (const value of ["abc", "0", "511", "65537", "1G", "3072 ", " 3072", "3.5", "-1024", "99999999999999999999999", "6144\n--evil"]) {
    rmSync(fixture.callsFile, { force: true });
    const result = runStart(fixture, value);
    assert.equal(result.status, 2, `BF_NODE_HEAP_MB=${JSON.stringify(value)}`);
    assert.match(result.stderr, /BF_NODE_HEAP_MB must be an integer 512\.\.65536/);
    for (const call of readCalls(fixture.callsFile)) {
      assert.equal(call.some((arg) => arg.endsWith("server/index.ts")), false);
    }
  }
}));

function runBash(args, options = {}) {
  return new Promise((resolve, reject) => {
    execFile("bash", args, { timeout: 45_000, ...options }, (error, stdout, stderr) => {
      if (error && !Number.isInteger(error.code)) return reject(error);
      resolve({ status: error?.code ?? 0, stdout, stderr });
    });
  });
}

async function probeHealth(t, responses, { elapsedPerSleep = 61, parser = "node", readinessTimeout = "" } = {}) {
  const root = mkdtempSync(join(tmpdir(), "botfleet-health-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const bin = join(root, "node", "bin");
  mkdirSync(bin, { recursive: true });
  if (parser === "node") {
    symlinkSync(process.execPath, join(bin, "node"));
  } else if (parser === "broken") {
    writeFileSync(join(bin, "node"), "#!/bin/sh\nexit 127\n", { mode: 0o755 });
  } else if (parser === "rejecting") {
    writeFileSync(join(bin, "node"), `#!/bin/sh\ncase "$2" in 'require("node:fs")') exit 0 ;; esac\nexit 1\n`, { mode: 0o755 });
  }

  const requests = [];
  const server = createServer((req, res) => {
    requests.push([req.method, req.url]);
    const { status = 200, delay = 0, body } = responses[Math.min(requests.length - 1, responses.length - 1)];
    const reply = () => {
      res.writeHead(status, { "Content-Type": "application/json", Connection: "close" });
      res.end(body);
    };
    if (delay > 0) setTimeout(reply, delay);
    else reply();
  });
  t.after(() => new Promise((resolve) => server.close(resolve)));
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });

  // Advance Bash's deadline clock without wall-clock sleeps between requests.
  const script = `
    set -euo pipefail
    BF_ROOT="$2"
    . "$1"
    as_user() { "$@"; }
    elapsed_per_sleep="$4"
    unset SECONDS
    SECONDS=0
    sleep() { SECONDS=$((SECONDS + elapsed_per_sleep)); }
    curl() {
      printf '%s\\n' "$@" >>"$BF_ROOT/curl-args"
      command curl "$@"
    }
    wait_for_health "$3"
  `;
  const result = await runBash(
    ["-c", script, "health-fixture", commonSh, root, String(server.address().port), String(elapsedPerSleep)],
    { env: { ...process.env, HARNESS_READY_TIMEOUT_SECONDS: readinessTimeout } },
  );
  const argsPath = join(root, "curl-args");
  const curlArgs = existsSync(argsPath) ? readFileSync(argsPath, "utf8").trimEnd().split("\n") : [];
  const timeouts = curlArgs.flatMap((arg, index) => arg === "--max-time" ? [Number(curlArgs[index + 1])] : []);
  return { ...result, requests, timeouts };
}

const readyHealth = '{"app":"botfleet","ready":true,"degraded":false}';
const bootingHealth = '{"app":"botfleet","ready":false,"booting":true}';
const healthRequest = ["GET", "/api/health"];

test("Linux readiness keeps polling past 60 seconds and rejects a degraded harness", { skip: process.platform === "win32" }, async (t) => {
  const result = await probeHealth(t, [
    { body: bootingHealth },
    { body: '{"app":"botfleet","ready":true,"degraded":true}' },
    { body: readyHealth },
  ]);
  assert.equal(result.status, 0);
  assert.deepEqual(result.requests, [healthRequest, healthRequest, healthRequest]);
});

test("Linux readiness accepts a slow response", { skip: process.platform === "win32" }, async (t) => {
  const result = await probeHealth(t, [{ delay: 2_200, body: readyHealth }]);
  assert.equal(result.status, 0);
  assert.deepEqual(result.requests, [healthRequest]);
  assert.deepEqual(result.timeouts, [10]);
});

test("Linux readiness caps the final probe to the deadline", { skip: process.platform === "win32" }, async (t) => {
  const result = await probeHealth(t, [{ body: bootingHealth }], { elapsedPerSleep: 175 });
  assert.equal(result.status, 1);
  assert.deepEqual(result.requests, [healthRequest, healthRequest]);
  assert.deepEqual(result.timeouts, [10, 5]);
});

test("Linux readiness honors a configured deadline and refuses invalid values before probing", { skip: process.platform === "win32" }, async (t) => {
  const extended = await probeHealth(t, [{ body: bootingHealth }, { body: readyHealth }], {
    elapsedPerSleep: 210, readinessTimeout: "240",
  });
  assert.equal(extended.status, 0);
  assert.deepEqual(extended.requests, [healthRequest, healthRequest]);
  for (const readinessTimeout of ["0", "1+9", "3601"]) {
    const invalid = await probeHealth(t, [{ body: readyHealth }], { readinessTimeout });
    assert.equal(invalid.status, 2);
    assert.deepEqual(invalid.requests, []);
    assert.match(invalid.stderr, /HARNESS_READY_TIMEOUT_SECONDS must be a whole number from 1 to 3600/);
  }
});

test("Linux health wait times out on unsuitable responses", { skip: process.platform === "win32" }, async (t) => {
  for (const [name, response] of Object.entries({
    malformed: { body: '{"app":"botfleet",' },
    "wrong app": { body: '{"app":"another-app","ready":true}' },
    "still booting": { body: bootingHealth },
    "non-boolean readiness": { body: '{"app":"botfleet","ready":"true"}' },
    degraded: { body: '{"app":"botfleet","ready":true,"degraded":true}' },
    "HTTP failure": { status: 503, body: readyHealth },
  })) {
    await t.test(name, async (subtest) => {
      const result = await probeHealth(subtest, [response]);
      assert.equal(result.status, 1);
      assert.deepEqual(result.requests, [healthRequest, healthRequest, healthRequest]);
      assert.equal(result.stderr, "");
    });
  }
});

test("Linux readiness fails before probing when the bundled parser is unavailable", { skip: process.platform === "win32" }, async (t) => {
  for (const parser of ["missing", "broken"]) {
    await t.test(parser, async (subtest) => {
      const result = await probeHealth(subtest, [{ body: readyHealth }], { parser });
      assert.equal(result.status, 2);
      assert.deepEqual(result.requests, []);
      assert.match(result.stderr, /cannot start readiness parser .*node\/bin\/node/);
    });
  }
});

test("Linux readiness stops after a terminal parser error", { skip: process.platform === "win32" }, async (t) => {
  const result = await probeHealth(t, [{ body: readyHealth }], { parser: "rejecting" });
  assert.equal(result.status, 2);
  assert.deepEqual(result.requests, [healthRequest]);
  assert.match(result.stderr, /readiness parser .* failed with exit status 1/);
});

async function runDeployFixture(t, scriptName, args, { readinessTimeout = "", blockAfterPreflight = false } = {}) {
  const root = mkdtempSync(join(tmpdir(), "botfleet-deploy-preflight-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const code = join(root, "code");
  mkdirSync(join(code, ".git"), { recursive: true });
  const script = join(root, scriptName);
  copyFileSync(join(directory, scriptName), script);
  writeFileSync(join(root, "common.sh"), `
    . "$COMMON_UNDER_TEST"
    require_root() {
      if [ "$BLOCK_AFTER_PREFLIGHT" = 1 ]; then
        echo "unexpected deployment after preflight" >&2
        exit 97
      fi
    }
    require_under_volume() { :; }
    as_user() { :; }
    systemctl() { [ "$1" = is-active ]; }
    wait_for_health() { echo "unexpected health probe" >&2; return 2; }
  `);
  return runBash([script, ...args], {
    env: {
      PATH: process.env.PATH,
      COMMON_UNDER_TEST: commonSh,
      BF_ROOT: root,
      BF_CODE: code,
      HARNESS_PORT: "47001",
      HARNESS_READY_TIMEOUT_SECONDS: readinessTimeout,
      BLOCK_AFTER_PREFLIGHT: blockAfterPreflight ? "1" : "0",
    },
  });
}

test("Linux deployment rejects an invalid readiness timeout before host actions", { skip: process.platform === "win32" }, async (t) => {
  for (const scriptName of ["install.sh", "update.sh"]) {
    for (const args of [[], ["--dry-run"]]) {
      await t.test([scriptName, ...args].join(" "), async (subtest) => {
        const result = await runDeployFixture(subtest, scriptName, args, {
          readinessTimeout: "180s",
          blockAfterPreflight: true,
        });
        assert.equal(result.status, 2, result.stderr);
        assert.equal(result.stdout, "");
        assert.equal(result.stderr, "error: HARNESS_READY_TIMEOUT_SECONDS must be a whole number from 1 to 3600\n");
      });
    }
  }
});

test("Linux updater dry run describes readiness without probing", { skip: process.platform === "win32" }, async (t) => {
  const result = await runDeployFixture(t, "update.sh", ["--dry-run"]);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /would wait for http:\/\/127\.0\.0\.1:47001\/api\/health to report ready/);
  assert.equal(result.stderr, "");
});
