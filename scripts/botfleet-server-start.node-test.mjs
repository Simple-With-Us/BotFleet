// Exercises the tracked LaunchAgent entry point end to end with a fake
// checkout, a missing pnpm, and a stub node -- no real dependency install or
// harness boot.  The behavior under test: launchd (KeepAlive.SuccessfulExit
// false, ThrottleInterval 5) respawns this script every 5-7s on any non-zero
// exit, so a persistently broken checkout must eventually exit 0 to stop the
// storm, and a later genuine success must clear that ledger.  See
// scripts/botfleet-server-start.sh and docs/audits/2026-09-24-efficiency-audit.md OP10.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFileSync, chmodSync, existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const SCRIPT = join(ROOT, "scripts/botfleet-server-start.sh");

function makeFixture({ withDependencies = false } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "botfleet-server-start-test-"));
  const dataDir = join(dir, "data");
  mkdirSync(dataDir);
  writeFileSync(join(dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "local" }));
  mkdirSync(join(dir, "home"));
  const serverRoot = join(dir, "root");
  mkdirSync(join(serverRoot, "server"), { recursive: true });
  writeFileSync(join(serverRoot, "server", "index.ts"), "// fake entry\n");
  if (withDependencies) {
    mkdirSync(join(serverRoot, "node_modules", "yaml"), { recursive: true });
  }
  // Randomized per fixture: this Mac runs many concurrent agent harnesses
  // and test fixtures, and a fixed "obviously not the real 8799" port
  // (18799 was tried) collided with something else already listening on
  // it, making health() see a false positive and every test past it fail.
  const port = 20000 + Math.floor(Math.random() * 20000);
  const node = join(dir, "node-stub");
  writeFileSync(node, `#!/bin/sh\nif [ "$1" = "--input-type=module" ]; then exec ${JSON.stringify(process.execPath)} "$@"; fi\nprintf '%s\\n' "$*"\n`);
  chmodSync(node, 0o755);
  return { dir, dataDir, node, serverRoot, ledger: join(dir, "ledger"), marker: join(dir, "stopped.marker"), disabled: join(dir, "startup-disabled.marker"), enabled: join(dir, "startup-enabled.marker"), session: join(dir, "startup-session"), port };
}

// The environment the launcher runs with.
//
// Nothing is inherited from the machine that runs the suite.  The launcher
// finds its tools with PATH and keeps its own fixture home; every other
// value it reads is named by the caller.  A host credential must never reach
// the launcher through the environment, the startup answer belongs to the
// fixture, and an inherited XPC_SERVICE_NAME would even change whether the
// run looks like launchd.
//
// The Keychain reader is a fixture value too.  The launcher's own default is
// the real /usr/bin/security, and `security find-generic-password` resolves
// the login Keychain from the account rather than from HOME, so the real
// reader finds the desktop's enrollment item on the machine that runs the
// suite and answers remote where the fixture expects no enrollment at all.
// The reader therefore points at a path that does not exist, so the probe
// fails closed, and a fixture that wants to exercise the Keychain names a
// stub of its own.
function launcherEnv(fixture, { home = join(fixture.dir, "home") } = {}) {
  return {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: home,
    BOTFLEET_SECURITY_BIN: join(fixture.dir, "no-such-security-binary"),
  };
}

function run(fixture, { threshold = 20, windowSeconds = 3600, args = [], node = fixture.node, xpcServiceName = "" } = {}) {
  return spawnSync("bash", [SCRIPT, ...args], {
    encoding: "utf8",
    env: {
      ...launcherEnv(fixture),
      BOTFLEET_SERVER_ROOT: fixture.serverRoot,
      BOTFLEET_PORT: String(fixture.port),
      BOTFLEET_NODE: node,
      OMB_DATA_DIR: fixture.dataDir,
      BOTFLEET_PNPM: join(fixture.dir, "pnpm-does-not-exist"),
      BOTFLEET_HEAL_STAMP: join(fixture.serverRoot, ".botfleet-heal-stamp"),
      BOTFLEET_FAIL_LEDGER: fixture.ledger,
      BOTFLEET_FAIL_STORM_THRESHOLD: String(threshold),
      BOTFLEET_FAIL_WINDOW_SECONDS: String(windowSeconds),
      // Always a fixture-local marker, never the real ~/.botfleet one: a test
      // that could see the owner's actual shutdown sentinel would both read
      // his state and be able to clear it.
      BOTFLEET_SHUTDOWN_MARKER: fixture.marker,
      BOTFLEET_STARTUP_DISABLED_MARKER: fixture.disabled,
      BOTFLEET_STARTUP_ENABLED_MARKER: fixture.enabled,
      BOTFLEET_STARTUP_SESSION: fixture.session,
      BOTFLEET_BOOT_SESSION_OVERRIDE: "fixture-boot",
      // Explicit rather than inherited: every other test in this file models
      // a person or a generic launchd run, not this specific agent, and an
      // XPC_SERVICE_NAME leaking in from the shell would silently change which
      // branch they take.
      XPC_SERVICE_NAME: xpcServiceName,
    },
  });
}

test("bash -n accepts the script", () => {
  const result = spawnSync("bash", ["-n", SCRIPT], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
});

test("--help prints usage without touching the ledger", () => {
  const fixture = makeFixture();
  try {
    const result = run(fixture, { args: ["--help"] });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /Usage:/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("an ordinary failure below the storm threshold exits 1 and records the ledger", () => {
  const fixture = makeFixture();
  try {
    const result = run(fixture, { threshold: 20 });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /not on PATH; cannot self-heal/);
    assert.doesNotMatch(result.stderr, /giving up so launchd stops restarting/);
    const [count] = readFileSync(fixture.ledger, "utf8").trim().split(" ");
    assert.equal(count, "1");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("the storm threshold stops launchd's loop with exit 0 and names the fix", () => {
  const fixture = makeFixture();
  try {
    let last;
    for (let i = 0; i < 3; i += 1) {
      last = run(fixture, { threshold: 3 });
    }
    assert.equal(last.status, 0);
    assert.match(last.stderr, /failed 3 times in the last 60 minutes; giving up so launchd stops restarting it/);
    assert.match(last.stderr, /FIX: cd .* && .*pnpm-does-not-exist install --frozen-lockfile/);
    assert.match(last.stderr, /com\.jay\.mac-process-watch retries this job every 120s/);

    // Stays latched (still exits 0) on the very next attempt inside the same
    // window, so launchd never resumes rapid-firing on its own.
    const again = run(fixture, { threshold: 3 });
    assert.equal(again.status, 0);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a rolling window that has aged out starts counting over", () => {
  const fixture = makeFixture();
  try {
    // Seed a ledger whose window started at the Unix epoch -- however long
    // this test takes to run, that is well past a 5s window -- so the next
    // failure is treated as the start of a fresh burst, not a third.
    writeFileSync(fixture.ledger, "2 1\n");
    const result = run(fixture, { threshold: 3, windowSeconds: 5 });
    assert.equal(result.status, 1, "an aged-out window must not still be latched");
    const [count] = readFileSync(fixture.ledger, "utf8").trim().split(" ");
    assert.equal(count, "1");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a genuine success resets the ledger", () => {
  const fixture = makeFixture({ withDependencies: true });
  try {
    writeFileSync(fixture.ledger, "5 1\n");
    // /bin/echo stands in for node: the import probe (`node ... -e "..."`)
    // and the final `exec` both just echo their arguments and exit 0.
    const result = run(fixture, { threshold: 3 });
    assert.equal(result.status, 0);
    assert.throws(() => readFileSync(fixture.ledger, "utf8"), /ENOENT/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a live harness owner on another port exits 0 without exec'ing a second harness (BF-2465)", () => {
  const fixture = makeFixture({ withDependencies: true });
  try {
    // The desktop app owns the data dir from another port: the :PORT health
    // probe fails, but harness-owner.json names this test process, which is
    // alive for exactly as long as the launcher needs to check.
    writeFileSync(
      join(fixture.dataDir, "harness-owner.json"),
      JSON.stringify({ version: 1, pid: process.pid, port: 18799, nonce: "a".repeat(64) }),
    );
    const result = run(fixture, { threshold: 3 });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /another harness owns the data dir; not starting a second harness/);
    // The stub node's final exec would echo its arguments; it never ran.
    assert.doesNotMatch(result.stdout, /--experimental-strip-types/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a dead harness owner does not block startup (BF-2465)", () => {
  const fixture = makeFixture({ withDependencies: true });
  try {
    const deadPid = spawnSync("/bin/true", [], { encoding: "utf8" }).pid;
    writeFileSync(
      join(fixture.dataDir, "harness-owner.json"),
      JSON.stringify({ version: 1, pid: deadPid, port: 18799, nonce: "a".repeat(64) }),
    );
    const result = run(fixture, { threshold: 3 });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /--experimental-strip-types/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("an owner record from before this boot does not suppress startup (BF-2465)", () => {
  const fixture = makeFixture({ withDependencies: true });
  try {
    // A pid recycled after reboot: the record names this live test process,
    // but the file predates any real boot, so it cannot name a live owner.
    const ownerFile = join(fixture.dataDir, "harness-owner.json");
    writeFileSync(ownerFile, JSON.stringify({ version: 1, pid: process.pid, port: 18799, nonce: "a".repeat(64) }));
    const longAgo = new Date("2000-01-01T00:00:00Z");
    utimesSync(ownerFile, longAgo, longAgo);
    const result = run(fixture, { threshold: 3 });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /--experimental-strip-types/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a missing checkout is an ordinary preflight failure, not an unhandled crash", () => {
  const fixture = makeFixture();
  rmSync(join(fixture.serverRoot, "server", "index.ts"));
  try {
    const result = run(fixture, { threshold: 20 });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /missing .*server\/index\.ts/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

// --- Immutable releases ------------------------------------------------------
//
// The dependency self-heal used to run `pnpm install --frozen-lockfile` INSIDE
// $ROOT and record its "heal attempted" stamp there too.  Both break once $ROOT
// is a promoted release: the directory is read-only by construction and is
// supposed to stay byte-identical to the commit it names.  The failure is quiet
// either way — a permissions error that says nothing useful, or a successful
// reinstall that leaves a release matching nothing the updater verified.

const RELEASE_COMMIT = "abc123def4567890abcdef1234567890abcdef12";

function makeReleaseFixture() {
  const dir = mkdtempSync(join(tmpdir(), "botfleet-server-start-release-"));
  const serverRoot = join(dir, "releases", RELEASE_COMMIT);
  mkdirSync(join(serverRoot, "server"), { recursive: true });
  writeFileSync(join(serverRoot, "server", "index.ts"), "// fake entry\n");
  // No node_modules, which is what triggers the heal in the first place.
  writeFileSync(
    join(serverRoot, ".botfleet-release.json"),
    `${JSON.stringify({ schemaVersion: 1, commit: RELEASE_COMMIT, promotedAt: "2026-10-04T00:00:00.000Z" }, null, 2)}\n`,
  );
  const logFile = join(dir, "server.log");
  // A pnpm that records that it was called, so "did not reinstall" is
  // observable rather than inferred from a log line.
  const pnpmCalled = join(dir, "pnpm-was-called");
  const pnpmStub = join(dir, "pnpm-stub");
  writeFileSync(pnpmStub, `#!/bin/sh\ntouch "${pnpmCalled}"\nexit 0\n`);
  chmodSync(pnpmStub, 0o755);
  const port = 20000 + Math.floor(Math.random() * 20000);
  return { dir, serverRoot, logFile, pnpmCalled, pnpmStub, ledger: join(dir, "ledger"), port };
}

function runRelease(fixture) {
  return spawnSync("bash", [SCRIPT, "--heal-only"], {
    encoding: "utf8",
    env: {
      ...process.env,
      PATH: `${fixture.dir}:${process.env.PATH}`,
      HOME: fixture.dir,
      BOTFLEET_SERVER_ROOT: fixture.serverRoot,
      BOTFLEET_PORT: String(fixture.port),
      BOTFLEET_NODE: "/bin/echo",
      BOTFLEET_PNPM: fixture.pnpmStub,
      BOTFLEET_SERVER_LOG: fixture.logFile,
      BOTFLEET_FAIL_LEDGER: fixture.ledger,
      BOTFLEET_FAIL_STORM_THRESHOLD: "20",
      BOTFLEET_FAIL_WINDOW_SECONDS: "3600",
      BOTFLEET_SHUTDOWN_MARKER: join(fixture.dir, "stopped.marker"),
      BOTFLEET_STARTUP_DISABLED_MARKER: join(fixture.dir, "startup-disabled.marker"),
      BOTFLEET_STARTUP_ENABLED_MARKER: join(fixture.dir, "startup-enabled.marker"),
      BOTFLEET_STARTUP_SESSION: join(fixture.dir, "startup-session"),
      BOTFLEET_BOOT_SESSION_OVERRIDE: "fixture-boot",
    },
  });
}

test("a release with missing dependencies is not repaired in place", () => {
  const fixture = makeReleaseFixture();
  try {
    const result = runRelease(fixture);
    assert.equal(existsSync(fixture.pnpmCalled), false, "pnpm must not run against an immutable release");
    // log_err writes to stderr; the log file is only what launchd captures from
    // the harness process itself, which never starts here.
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /immutable release/);
    // A refusal with no alternative leaves the operator with nothing to do, so
    // the message has to name the commit and what to run instead.
    assert.match(said, new RegExp(RELEASE_COMMIT.slice(0, 12)), "the refusal must name the broken release");
    assert.match(said, /update-botfleet\.sh/, "the refusal must say what to run instead");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a mutable checkout is still repaired in place", () => {
  // The other direction matters just as much: the release store must not have
  // cost the fast repair for a half-deleted node_modules in an ordinary
  // checkout, which is a recurring failure on this machine.
  const dir = mkdtempSync(join(tmpdir(), "botfleet-heal-still-works-"));
  try {
    const serverRoot = join(dir, "root");
    mkdirSync(join(serverRoot, "server"), { recursive: true });
    writeFileSync(join(serverRoot, "server", "index.ts"), "// fake entry\n");
    const pnpmCalled = join(dir, "pnpm-was-called");
    const pnpmStub = join(dir, "pnpm-stub");
    writeFileSync(pnpmStub, `#!/bin/sh\ntouch "${pnpmCalled}"\nexit 0\n`);
    chmodSync(pnpmStub, 0o755);
    const fixture = {
      dir,
      serverRoot,
      pnpmCalled,
      pnpmStub,
      logFile: join(dir, "server.log"),
      ledger: join(dir, "ledger"),
      port: 20000 + Math.floor(Math.random() * 20000),
    };
    runRelease(fixture);
    assert.equal(existsSync(fixture.pnpmCalled), true, "a mutable checkout must still self-heal in place");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("the heal stamp's default is not inside the root", () => {
  // The stamp is mutable state.  Writing it into a read-only release fails on
  // exactly the code path whose job is to report a problem.
  const source = readFileSync(SCRIPT, "utf8");
  const stamp = source.match(/STAMP="\$\{BOTFLEET_HEAL_STAMP:(.+?)\}"/);
  assert.ok(stamp, "the stamp must keep an overridable default");
  assert.doesNotMatch(stamp[1], /\$ROOT/, "the default stamp must not live inside $ROOT");
});

test("the root is resolved physically so a pointer is not mistaken for a path", () => {
  // `current` is a symlink into releases/<commit>.  If the launcher keeps the
  // symlink, the server's working directory is the POINTER rather than the
  // release — and the updater's dependency fingerprint and bundle identity
  // checks both refuse a symlinked root, so the two halves would disagree about
  // which directory they are reasoning about.
  const source = readFileSync(SCRIPT, "utf8");
  assert.match(source, /cd -P "\$ROOT"/, "the root must be resolved with a physical cd");
});

// --- Infisical machine identity ----------------------------------------------
//
// launchd does not inherit a desktop session, so the only identity the harness
// can recover after a restart is the pair the scoped reader returns.  These
// tests use a private HOME with a fake reader at
// $HOME/apps/infisical-scoped/infisical-scoped.py (backed by a plain
// NAME=value file inside the fixture) and a node stub that records only
// fixture-prefixed values (anything else is reported as "other") so a real
// secret can never land in the assertion output.

function writeIdentityNode(dir) {
  const recorder = join(dir, "record-env.mjs");
  const stub = join(dir, "node-stub");
  const names = [
    "INFISICAL_CLIENT_ID",
    "INFISICAL_CLIENT_SECRET",
    "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID",
    "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET",
    "INFISICAL_TOKEN",
    "INFISICAL_WRITE_TOKEN",
  ];
  // The launcher execs `$NODE --experimental-strip-types -e ...` for the import
  // probe and `$NODE --experimental-strip-types server/index.ts` to boot.  The
  // probe must succeed without importing the fixture.  The boot must record
  // only fixture-prefixed identity values, never an arbitrary environment value.
  writeFileSync(
    recorder,
    [
      "import { writeFileSync } from 'node:fs';",
      "const args = process.argv.slice(2);",
      "if (args.includes('-e')) process.exit(0);",
      "const report = process.env.BOTFLEET_ENV_REPORT;",
      "if (!report) { console.error('BOTFLEET_ENV_REPORT missing'); process.exit(1); }",
      "const names = " + JSON.stringify(names) + ";",
      "const lines = names.map((name) => {",
      "  if (!Object.hasOwn(process.env, name)) return name + '=unset';",
      "  const value = process.env[name];",
      "  if (value === '') return name + '=empty';",
      "  if (value.startsWith('fixture-')) return name + '=' + value;",
      "  return name + '=other';",
      "});",
      "writeFileSync(report, lines.join('\\n') + '\\n');",
    ].join("\n"),
  );
  writeFileSync(stub, "#!/bin/sh\nif [ \"$1\" = \"--input-type=module\" ]; then exec " + JSON.stringify(process.execPath) + ' "$@"; fi\nexec ' + JSON.stringify(process.execPath) + " " + JSON.stringify(recorder) + ' "$@"\n');
  chmodSync(stub, 0o755);
  return stub;
}

function identityFixture() {
  const dir = mkdtempSync(join(tmpdir(), "botfleet-identity-"));
  const serverRoot = join(dir, "root");
  mkdirSync(join(serverRoot, "server"), { recursive: true });
  mkdirSync(join(serverRoot, "node_modules", "yaml"), { recursive: true });
  writeFileSync(join(serverRoot, "server", "index.ts"), "// fake entry\n");
  const home = join(dir, "home");
  mkdirSync(join(home, "apps", "infisical-scoped"), { recursive: true });
  const dataDir = join(home, ".botfleet");
  mkdirSync(dataDir);
  writeFileSync(join(dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "remote" }));
  return {
    dir,
    serverRoot,
    home,
    dataDir,
    keys: join(dir, "fake-store"),
    reader: join(home, "apps", "infisical-scoped", "infisical-scoped.py"),
    report: join(dir, "env-report"),
    node: writeIdentityNode(dir),
    ledger: join(dir, "ledger"),
    port: 20000 + Math.floor(Math.random() * 20000),
  };
}

// Installs a fake reader whose `get NAME` prints the value of the first
// NAME=value line in the fixture store (no quote stripping, like the real one)
// and exits 3 when the name is absent.
//
// The fake is a Python program because the helper runs a reader with
// `python3 -I`:  a shell script cannot stand in for one.
//
// The placeholder values in that store stay short on purpose: the relay's
// secret scan refuses a file whose fixture values are credential-shaped, and
// these strings are placeholders that never stand for a real credential.
function writeKeys(fixture, body) {
  writeFileSync(fixture.keys, body.endsWith("\n") ? body : `${body}\n`, { mode: 0o600 });
  installFakeReader(fixture, [
    'if not args or args[0] != "get":',
    "    sys.exit(2)",
    "name = args[1]",
    "try:",
    `    with open(${JSON.stringify(fixture.keys)}) as fh:`,
    "        for line in fh:",
    '            if line.startswith(name + "="):',
    '                sys.stdout.write(line.split("=", 1)[1].rstrip("\\n"))',
    "                sys.exit(0)",
    "except OSError:",
    "    pass",
    "sys.exit(3)",
  ].join("\n"));
}

// A stand-in for /usr/bin/security.  It answers the presence question the
// launcher asks, records the arguments it was given, and prints nothing at
// all: the real tool's output is discarded, and no value ever reaches a
// fixture.
function fakeSecurity(fixture, status) {
  const binary = join(fixture.dir, "fake-security");
  const args = join(fixture.dir, "fake-security-args");
  writeFileSync(binary, `#!/bin/sh\nprintf '%s\\n' "$@" > ${JSON.stringify(args)}\nexit ${status}\n`);
  chmodSync(binary, 0o755);
  return binary;
}

// Installs a fake reader:  a Python program the helper runs with `python3 -I`.
// The body is Python, and it is the only thing the fake needs beyond the
// argument list it was given.
function installFakeReader(fixture, body) {
  const source = ["import os, sys", "args = sys.argv[1:]", body].join("\n");
  writeFileSync(fixture.reader, `${source}\n`);
  chmodSync(fixture.reader, 0o755);
}

// A fake reader that records that it was reached and then refuses.  A test
// that installs this one proves the launcher never called it.
function installCalledReader(fixture, marker) {
  installFakeReader(fixture, [`open(${JSON.stringify(marker)}, "w").close()`, "sys.exit(4)"].join("\n"));
}

function runIdentity(fixture, extraEnv = {}, { dataDir = fixture.dataDir } = {}) {
  return spawnSync("bash", [SCRIPT], {
    encoding: "utf8",
    env: {
      ...launcherEnv(fixture, { home: fixture.home }),
      ...extraEnv,
      HOME: fixture.home,
      OMB_DATA_DIR: dataDir,
      BOTFLEET_ENV_REPORT: fixture.report,
      BOTFLEET_SERVER_ROOT: fixture.serverRoot,
      BOTFLEET_PORT: String(fixture.port),
      BOTFLEET_NODE: fixture.node,
      BOTFLEET_PNPM: join(fixture.dir, "pnpm-does-not-exist"),
      BOTFLEET_HEAL_STAMP: join(fixture.dir, "heal-stamp"),
      BOTFLEET_SERVER_LOG: join(fixture.dir, "server.log"),
      BOTFLEET_FAIL_LEDGER: fixture.ledger,
      BOTFLEET_FAIL_STORM_THRESHOLD: "20",
      BOTFLEET_FAIL_WINDOW_SECONDS: "3600",
      BOTFLEET_SHUTDOWN_MARKER: join(fixture.dir, "stopped.marker"),
      BOTFLEET_STARTUP_DISABLED_MARKER: join(fixture.dir, "startup-disabled.marker"),
      BOTFLEET_STARTUP_ENABLED_MARKER: join(fixture.dir, "startup-enabled.marker"),
      BOTFLEET_STARTUP_SESSION: join(fixture.dir, "startup-session"),
      BOTFLEET_BOOT_SESSION_OVERRIDE: "fixture-boot",
    },
  });
}

function identityReport(fixture, result) {
  assert.equal(result.status, 0, `launcher failed\nstdout=${result.stdout}\nstderr=${result.stderr}`);
  const said = `${result.stdout || ""}${result.stderr || ""}`;
  assert.doesNotMatch(said, /fixture-/, "the launcher must not print identity values");
  assert.equal(existsSync(fixture.report), true, "the node stub did not record the environment");
  return Object.fromEntries(
    readFileSync(fixture.report, "utf8")
      .trim()
      .split("\n")
      .map((line) => {
        const eq = line.indexOf("=");
        return [line.slice(0, eq), line.slice(eq + 1)];
      }),
  );
}

test("local startup bypasses the Infisical reader", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    writeFileSync(join(fixture.dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "local" }));
    installCalledReader(fixture, called);
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(existsSync(called), false);
    assert.equal(got.INFISICAL_TOKEN, "unset");
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a host with no identity source and no choice file starts this Mac and reads nothing", () => {
  const fixture = identityFixture();
  try {
    rmSync(join(fixture.dataDir, "startup-enrollment.json"));
    const result = runIdentity(fixture);
    assert.equal(result.status, 0);
    assert.match(result.stdout, /without Infisical bootstrap/);
    const got = identityReport(fixture, result);
    assert.equal(got.INFISICAL_TOKEN, "unset");
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a helper binary with no enrollment and no choice starts this Mac and reads nothing", () => {
  // The helper's PRESENCE was read as consent, so every fleet Mac -- the
  // helper is mandated there -- bootstrapped Infisical by default (BF-2636).
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    rmSync(join(fixture.dataDir, "startup-enrollment.json"));
    installCalledReader(fixture, called);
    const result = runIdentity(fixture);
    assert.equal(result.status, 0);
    assert.match(result.stdout, /without Infisical bootstrap/);
    assert.equal(existsSync(called), false, "the helper's presence must not be read as consent");
    const got = identityReport(fixture, result);
    assert.equal(got.INFISICAL_TOKEN, "unset");
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a saved remote enrollment answers remote and reads the helper", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    writeFileSync(join(fixture.dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "remote" }));
    installCalledReader(fixture, called);
    const result = runIdentity(fixture);
    assert.equal(result.status, 0);
    assert.match(result.stdout, /with the Infisical bootstrap/);
    assert.equal(existsSync(called), true);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("an explicit operator opt-in answers remote and reads the helper", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    rmSync(join(fixture.dataDir, "startup-enrollment.json"));
    installCalledReader(fixture, called);
    const result = runIdentity(fixture, { BOTFLEET_STARTUP_ENROLLMENT: "remote" });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /with the Infisical bootstrap/);
    assert.equal(existsSync(called), true);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("the operator opt-in marker file answers remote and reads the helper", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    rmSync(join(fixture.dataDir, "startup-enrollment.json"));
    writeFileSync(join(fixture.dataDir, "startup-infisical.opt-in"), "");
    installCalledReader(fixture, called);
    const result = runIdentity(fixture);
    assert.equal(result.status, 0);
    assert.match(result.stdout, /with the Infisical bootstrap/);
    assert.equal(existsSync(called), true);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a Mac holding the Keychain enrollment keeps remote startup", () => {
  // The same enrollment the Electron path accepts as a legacy enrollment
  // (electron/main.mjs asks hasLegacyEnrollment for that Keychain item).
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    rmSync(join(fixture.dataDir, "startup-enrollment.json"));
    installCalledReader(fixture, called);
    const result = runIdentity(fixture, { BOTFLEET_SECURITY_BIN: fakeSecurity(fixture, 0) });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /with the Infisical bootstrap/);
    assert.equal(existsSync(called), true);
    // The same Keychain item the Electron path reads (electron/server-target.mjs
    // names that service and account), asked for without ever printing a value.
    assert.deepEqual(readFileSync(join(fixture.dir, "fake-security-args"), "utf8").trim().split("\n"),
      ["find-generic-password", "-s", "BotFleet Infisical read token", "-a", "botfleet"]);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a Keychain that cannot be read fails closed to local", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    rmSync(join(fixture.dataDir, "startup-enrollment.json"));
    installCalledReader(fixture, called);
    const result = runIdentity(fixture, { BOTFLEET_SECURITY_BIN: fakeSecurity(fixture, 1) });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /without Infisical bootstrap/);
    assert.equal(existsSync(called), false);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a host already holding an Infisical identity keeps remote startup without a choice file", () => {
  for (const env of [{ INFISICAL_TOKEN: "st.legacy" }, { INFISICAL_CLIENT_ID: "id", INFISICAL_CLIENT_SECRET: "secret" }]) {
    const fixture = identityFixture();
    const called = join(fixture.dir, "helper-called");
    try {
      rmSync(join(fixture.dataDir, "startup-enrollment.json"));
      installCalledReader(fixture, called);
      const result = runIdentity(fixture, env);
      assert.equal(result.status, 0);
      assert.doesNotMatch(result.stdout, /startup setup is required/);
      assert.match(result.stdout, /with the Infisical bootstrap/);
      assert.equal(existsSync(called), true, "an environment identity still selects remote");
      assert.equal(existsSync(fixture.report), true);
    } finally {
      rmSync(fixture.dir, { recursive: true, force: true });
    }
  }
});

test("an explicit local choice wins over every legacy identity source", () => {
  const local = identityFixture();
  const called = join(local.dir, "helper-called");
  try {
    writeFileSync(join(local.dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "local" }));
    installCalledReader(local, called);
    const result = runIdentity(local, { INFISICAL_TOKEN: "st.legacy", BOTFLEET_SECURITY_BIN: fakeSecurity(local, 0) });
    assert.match(result.stdout, /without Infisical bootstrap/);
    assert.equal(existsSync(called), false);
  } finally {
    rmSync(local.dir, { recursive: true, force: true });
  }
});

test("an explicit operator opt-in overrides a saved local choice", () => {
  // The desktop writes the saved file after an ordinary "this Mac" choice,
  // so an opt-in consulted only when no file existed could never be
  // reached on a real Mac.
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    writeFileSync(join(fixture.dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "local" }));
    installCalledReader(fixture, called);
    const result = runIdentity(fixture, { BOTFLEET_STARTUP_ENROLLMENT: "remote" });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /with the Infisical bootstrap/);
    assert.equal(existsSync(called), true);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("an explicit local operator choice overrides a saved remote choice", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    writeFileSync(join(fixture.dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "remote" }));
    installCalledReader(fixture, called);
    const result = runIdentity(fixture, { BOTFLEET_STARTUP_ENROLLMENT: "local" });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /without Infisical bootstrap/);
    assert.equal(existsSync(called), false);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("the operator opt-in marker file overrides a saved local choice", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    writeFileSync(join(fixture.dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "local" }));
    writeFileSync(join(fixture.dataDir, "startup-infisical.opt-in"), "");
    installCalledReader(fixture, called);
    const result = runIdentity(fixture);
    assert.equal(result.status, 0);
    assert.match(result.stdout, /with the Infisical bootstrap/);
    assert.equal(existsSync(called), true);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("the fixture environment inherits nothing from the machine that runs the suite", () => {
  // A machine that holds the desktop's enrollment item, an operator answer
  // in the shell, or a credential in the environment must not be able to
  // change what this suite measures: the launcher runs with PATH, its own
  // fixture home, and nothing else.
  const fixture = identityFixture();
  try {
    const env = launcherEnv(fixture);
    assert.deepEqual(Object.keys(env).sort(), ["BOTFLEET_SECURITY_BIN", "HOME", "PATH"]);
    assert.equal(env.HOME, join(fixture.dir, "home"));
    assert.notEqual(env.HOME, process.env.HOME);
    assert.equal(env.BOTFLEET_SECURITY_BIN, join(fixture.dir, "no-such-security-binary"));
    assert.equal(env.INFISICAL_TOKEN, undefined);
    assert.equal(env.BOTFLEET_STARTUP_ENROLLMENT, undefined);
    assert.equal(env.BOTFLEET_KEYCHAIN_SERVICE, undefined);
    assert.equal(env.BOTFLEET_KEYCHAIN_ACCOUNT, undefined);
    assert.equal(env.XPC_SERVICE_NAME, undefined);
    // No credential-shaped name survives into the fixture environment,
    // whatever the host environment happened to hold when the suite ran.
    for (const key of Object.keys(env)) {
      assert.doesNotMatch(key, /^(INFISICAL_|AWS_|GH_)/);
      assert.doesNotMatch(key, /_(TOKEN|KEY|SECRET|PASSWORD)$/);
    }
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("an explicit local operator choice wins over the Keychain enrollment", () => {
  const local = identityFixture();
  const called = join(local.dir, "helper-called");
  try {
    rmSync(join(local.dataDir, "startup-enrollment.json"));
    installCalledReader(local, called);
    const result = runIdentity(local, { BOTFLEET_STARTUP_ENROLLMENT: "local", BOTFLEET_SECURITY_BIN: fakeSecurity(local, 0) });
    assert.match(result.stdout, /without Infisical bootstrap/);
    assert.equal(existsSync(called), false);
  } finally {
    rmSync(local.dir, { recursive: true, force: true });
  }
});

test("the launcher trims the data override like the desktop resolver", () => {
  const fixture = identityFixture();
  try {
    writeFileSync(join(fixture.dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "local" }));
    const got = identityReport(fixture, runIdentity(fixture, {}, { dataDir: `  ${fixture.dataDir}  ` }));
    assert.equal(got.INFISICAL_TOKEN, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("invalid startup preferences fail closed before helper access", () => {
  const fixture = identityFixture();
  const called = join(fixture.dir, "helper-called");
  try {
    installCalledReader(fixture, called);
    for (const body of ["{", "x".repeat(1025), "null", JSON.stringify({ version: 2, mode: "remote" }),
      JSON.stringify({ version: 1, mode: "remote", extra: true })]) {
      writeFileSync(join(fixture.dataDir, "startup-enrollment.json"), body);
      const result = runIdentity(fixture);
      assert.equal(result.status, 1);
      assert.match(result.stderr, /startup choice is invalid/);
      assert.equal(existsSync(called), false);
      assert.equal(existsSync(fixture.report), false);
    }
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("the Infisical identity banner is 7-bit ASCII", () => {
  const line = readFileSync(SCRIPT, "utf8")
    .split("\n")
    .find((row) => row.includes("the Infisical service tokens"));
  assert.ok(line, "the identity section banner is missing");
  assert.match(line, /^# --- the Infisical service tokens/);
  assert.equal([...line].some((ch) => ch.charCodeAt(0) > 127), false);
});

test("generic machine identity names are never fetched or exported", () => {
  const fixture = identityFixture();
  try {
    writeKeys(
      fixture,
      [
        "INFISICAL_CLIENT_ID=fixture-canonical-id",
        "INFISICAL_CLIENT_SECRET=fixture-secret",
        "UNRELATED_TOKEN=fixture-no-leak",
      ].join("\n"),
    );
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
    assert.equal(got.INFISICAL_UNIVERSAL_AUTH_CLIENT_ID, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("only dedicated service tokens are fetched, without a machine identity fallback", () => {
  const fixture = identityFixture();
  try {
    writeKeys(
      fixture,
      [
        "BOTFLEET_HARNESS_INFISICAL_READ_TOKEN=fixture-read",
        "BOTFLEET_HARNESS_INFISICAL_WRITE_TOKEN=fixture-write",
        "INFISICAL_CLIENT_ID=fixture-canonical-id",
        "INFISICAL_CLIENT_SECRET=fixture-secret",
      ].join("\n"),
    );
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_TOKEN, "fixture-read");
    assert.equal(got.INFISICAL_WRITE_TOKEN, "fixture-write");
    // Dedicated token bootstrap never requests or exports a machine identity.
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a token-only host still starts, with no machine identity to fall back to", () => {
  const fixture = identityFixture();
  try {
    writeKeys(
      fixture,
      [
        "BOTFLEET_HARNESS_INFISICAL_READ_TOKEN=fixture-read",
        "BOTFLEET_HARNESS_INFISICAL_WRITE_TOKEN=fixture-write",
      ].join("\n"),
    );
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_TOKEN, "fixture-read");
    assert.equal(got.INFISICAL_WRITE_TOKEN, "fixture-write");
    // Nothing to fetch means nothing is exported, and the missing
    // fallback is not a startup failure.
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("automation names cannot provision the managed launcher", () => {
  const fixture = identityFixture();
  try {
    writeKeys(
      fixture,
      ["INFISICAL_AUTOMATION_CLIENT_ID=fixture-auto-id", "INFISICAL_AUTOMATION_CLIENT_SECRET=fixture-auto"].join("\n"),
    );
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("neither generic nor automation names are consulted", () => {
  const fixture = identityFixture();
  try {
    writeKeys(
      fixture,
      [
        "INFISICAL_AUTOMATION_CLIENT_ID=fixture-auto-id",
        "INFISICAL_CLIENT_ID=fixture-canonical-id",
        "INFISICAL_AUTOMATION_CLIENT_SECRET=fixture-auto",
        "INFISICAL_CLIENT_SECRET=fixture-secret",
      ].join("\n"),
    );
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("blank generic names never activate automation fallback", () => {
  const fixture = identityFixture();
  try {
    writeKeys(
      fixture,
      [
        "INFISICAL_CLIENT_ID=",
        "INFISICAL_AUTOMATION_CLIENT_ID=fixture-auto-id",
        "INFISICAL_CLIENT_SECRET=",
        "INFISICAL_AUTOMATION_CLIENT_SECRET=fixture-auto",
      ].join("\n"),
    );
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a store with no identity does not export empty strings", () => {
  const fixture = identityFixture();
  try {
    writeKeys(fixture, "OTHER_TOKEN=fixture-none\n");
    const got = identityReport(fixture, runIdentity(fixture, {
      INFISICAL_UNIVERSAL_AUTH_CLIENT_ID: "fixture-alias-id",
      INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET: "fixture-alias-secret",
    }));
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
    assert.equal(got.INFISICAL_UNIVERSAL_AUTH_CLIENT_ID, "fixture-alias-id");
    assert.equal(got.INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET, "fixture-alias-secret");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a half pair from the scoped reader is not exported", () => {
  const fixture = identityFixture();
  try {
    writeKeys(fixture, "INFISICAL_CLIENT_ID=fixture-only-id\n");
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("an identity already in the environment is not replaced by the scoped reader", () => {
  const fixture = identityFixture();
  try {
    writeKeys(
      fixture,
      ["INFISICAL_CLIENT_ID=fixture-file-id", "INFISICAL_CLIENT_SECRET=fixture-file"].join("\n"),
    );
    const got = identityReport(fixture, runIdentity(fixture, {
      INFISICAL_CLIENT_ID: "fixture-env-id",
      INFISICAL_CLIENT_SECRET: "fixture-env-secret",
    }));
    assert.equal(got.INFISICAL_CLIENT_ID, "fixture-env-id");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "fixture-env-secret");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a missing reader still forwards an identity the environment already holds", () => {
  const fixture = identityFixture();
  try {
    const got = identityReport(fixture, runIdentity(fixture, {
      INFISICAL_CLIENT_ID: "fixture-env-id",
      INFISICAL_CLIENT_SECRET: "fixture-env-secret",
    }));
    assert.equal(got.INFISICAL_CLIENT_ID, "fixture-env-id");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "fixture-env-secret");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a failing reader does not stop the harness", () => {
  const fixture = identityFixture();
  try {
    installFakeReader(fixture, "sys.exit(4)");
    const got = identityReport(fixture, runIdentity(fixture));
    assert.equal(got.INFISICAL_CLIENT_ID, "unset");
    assert.equal(got.INFISICAL_CLIENT_SECRET, "unset");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

// --- the intentional-shutdown sentinel (BF-2489) --------------------------
//
// The behavior that matters: with StartInterval=300 and
// KeepAlive.SuccessfulExit=false, a harness that exits cleanly is still run
// again five minutes later, and a closed port reads as a crash.  So "shut it
// down" from inside the app cannot stick on its own — the wrapper has to know
// the stop was deliberate, and the only way it can know is a file.

test("a shutdown marker makes the launchd tick exit 0 without starting anything", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.marker, "stopped on purpose\n");
    const result = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout + result.stderr, /shut down on purpose/);
    // It must not have fallen through and tried to boot a harness.
    assert.doesNotMatch(result.stdout, /Starting server|exec .*node/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("the launchd tick leaves the marker in place", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.marker, "stopped on purpose\n");
    run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.ok(existsSync(fixture.marker), "the marker must survive the tick, or the next one would restart it");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("dependency preparation preserves a deliberate stop and boot policy", () => {
  const fixture = makeFixture({ withDependencies: true });
  try {
    writeFileSync(fixture.marker, "intentionally stopped\n");
    writeFileSync(fixture.disabled, "");
    writeFileSync(fixture.session, "previous-boot\n");
    const result = run(fixture, { args: ["--heal-only"] });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(readFileSync(fixture.marker, "utf8"), "intentionally stopped\n");
    assert.equal(readFileSync(fixture.session, "utf8"), "previous-boot\n");
    assert.equal(existsSync(fixture.disabled), true);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("login-disabled launchd run stays stopped until explicitly started this boot", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.disabled, "disabled\n");
    writeFileSync(fixture.marker, "stopped\n");
    const blocked = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.equal(blocked.status, 0);
    assert.match(blocked.stdout, /startup is disabled at login/);
    assert.ok(existsSync(fixture.marker));
    assert.ok(!existsSync(fixture.session));
    run(fixture);
    assert.equal(readFileSync(fixture.session, "utf8").trim(), "fixture-boot");
    assert.ok(!existsSync(fixture.marker));
    assert.ok(existsSync(fixture.disabled));
    const sameBoot = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.doesNotMatch(sameBoot.stdout, /startup is disabled at login/);
    writeFileSync(fixture.session, "previous-boot\n");
    const nextBoot = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.match(nextBoot.stdout, /startup is disabled at login/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("explicit login enablement starts on the next boot and clears an older stop", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.enabled, "enabled\n");
    writeFileSync(fixture.marker, "stopped\n");
    writeFileSync(fixture.session, "previous-boot\n");
    const result = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.match(result.stdout, /startup is enabled at login/);
    assert.ok(!existsSync(fixture.marker));
    assert.equal(readFileSync(fixture.session, "utf8").trim(), "fixture-boot");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a stop during the current boot remains stopped despite login enablement", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.enabled, "enabled\n");
    writeFileSync(fixture.marker, "stopped\n");
    writeFileSync(fixture.session, "fixture-boot\n");
    const result = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.match(result.stdout, /shut down on purpose/);
    assert.ok(existsSync(fixture.marker));
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("without explicit login enablement an older stop stays durable", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.marker, "stopped\n");
    writeFileSync(fixture.session, "previous-boot\n");
    const result = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.match(result.stdout, /shut down on purpose/);
    assert.ok(existsSync(fixture.marker));
    assert.equal(readFileSync(fixture.session, "utf8").trim(), "previous-boot");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("disabled login policy wins if both startup markers exist", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.enabled, "enabled\n");
    writeFileSync(fixture.disabled, "disabled\n");
    writeFileSync(fixture.marker, "stopped\n");
    writeFileSync(fixture.session, "previous-boot\n");
    const result = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.match(result.stdout, /startup is disabled at login/);
    assert.ok(existsSync(fixture.marker));
    assert.equal(readFileSync(fixture.session, "utf8").trim(), "previous-boot");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a manual run clears the marker and starts, which is the way back", () => {
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.marker, "stopped on purpose\n");
    const result = run(fixture, { xpcServiceName: "" });
    assert.ok(!existsSync(fixture.marker), "a person asking for the server must not be blocked by the sentinel");
    assert.match(result.stdout + result.stderr, /treating it as a deliberate start/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a shell that carries XPC_SERVICE_NAME=0 is still a person, not launchd", () => {
  // Terminal.app and the agents' command shells set XPC_SERVICE_NAME to the
  // string 0; launchd sets it to the job's label.  Treating any non-empty
  // value as launchd classed a manual start from such a shell as a tick, so
  // the sentinel was never cleared and the server stayed down with nothing
  // telling the owner why.
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.marker, "stopped on purpose\n");
    writeFileSync(fixture.disabled, "disabled\n");
    const result = run(fixture, { xpcServiceName: "0" });
    assert.ok(!existsSync(fixture.marker), "a person asking for the server must not be blocked by the sentinel");
    assert.match(result.stdout + result.stderr, /treating it as a deliberate start/);
    assert.doesNotMatch(result.stdout, /startup is disabled at login/);
    assert.equal(readFileSync(fixture.session, "utf8").trim(), "fixture-boot");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a shell inside a GUI app is still a person, not launchd", () => {
  // A shell inside VS Code or another GUI app inherits that app's own
  // launchd name, so "any value but 0" would class it as a tick too.  Only
  // the BotFleet Server's own job labels are launchd.
  const fixture = makeFixture();
  try {
    writeFileSync(fixture.marker, "stopped on purpose\n");
    const result = run(fixture, { xpcServiceName: "application.com.microsoft.VSCode.13961144.13961150" });
    assert.ok(!existsSync(fixture.marker), "a person asking for the server must not be blocked by the sentinel");
    assert.match(result.stdout + result.stderr, /treating it as a deliberate start/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("the job's own labels are launchd, current and legacy", () => {
  for (const label of ["app.botfleet.server", "com.jay.botfleet-server"]) {
    const fixture = makeFixture();
    try {
      writeFileSync(fixture.marker, "stopped on purpose\n");
      const result = run(fixture, { xpcServiceName: label });
      assert.equal(result.status, 0, result.stderr);
      assert.match(result.stdout + result.stderr, /shut down on purpose/);
      assert.ok(existsSync(fixture.marker), `${label}: the tick must leave a deliberate stop in place`);
    } finally {
      rmSync(fixture.dir, { recursive: true, force: true });
    }
  }
});

test("no marker means the tick behaves exactly as before", () => {
  const fixture = makeFixture();
  try {
    const result = run(fixture, { xpcServiceName: "app.botfleet.server" });
    assert.doesNotMatch(result.stdout + result.stderr, /shut down on purpose/);
    assert.ok(!existsSync(fixture.marker), "the script must not invent a marker");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

/**
 * A fake node that records the directory it ran in, by writing a marker
 * file into its own working directory.
 *
 * Comparing the reported path as a string is not good enough: the launcher
 * runs under the platform's shell, and on Windows that shell reports a path
 * in its own dialect (`/c/Users/...`) while Node reports the native one
 * (`C:\Users\...`).  Both name the same directory, and a suffix match over
 * either is loose enough to pass for a sibling checkout.
 *
 * So the marker is the assertion: wherever it LANDS is the directory the
 * harness actually ran in, whatever dialect the shell used to say so.
 */
function fakeNodeScript(markerName) {
  return `#!/bin/bash\ntouch "$PWD/${markerName}"\necho fake\n`;
}

// --- The store pointer is the runtime root ------------------------------------
//
// A checkout is a mutable working tree, and three separate failures came from
// it: an update rewrote it under a live server, a seat's branch deleted files
// the harness still imported, and the janitor removed its node_modules from
// under a serving process.  A promoted release is immutable, and the pointer
// at ~/.botfleet/current is the only thing that changes when the harness
// moves to a new version.
//
// The launcher must therefore prefer the store pointer when one exists, and
// must still fall back to the legacy checkout path on a machine that has
// never promoted a release, so a fresh install is not broken by this change.

test("the store pointer is the runtime root when it exists", () => {
  const dir = mkdtempSync(join(tmpdir(), "botfleet-server-start-pointer-"));
  const storeHome = join(dir, "home");
  const releaseDir = join(storeHome, ".botfleet", "releases", "a".repeat(40));
  mkdirSync(join(releaseDir, "server"), { recursive: true });
  writeFileSync(join(releaseDir, "server", "index.ts"), "// fake entry\n");
  mkdirSync(join(releaseDir, "node_modules", "yaml"), { recursive: true });
  const pointer = join(storeHome, ".botfleet", "current");
  symlinkSync(releaseDir, pointer);

  // The stub node writes a marker into its own working directory, so the
  // assertion is on the directory the harness actually ran in.
  const node = join(dir, "fake-node");
  writeFileSync(node, fakeNodeScript("ran-here.txt"));
  chmodSync(node, 0o755);

  const port = 20000 + Math.floor(Math.random() * 20000);
  const result = spawnSync("bash", [SCRIPT], {
    encoding: "utf8",
    env: {
      ...process.env,
      HOME: storeHome,
      // No BOTFLEET_SERVER_ROOT: the launcher must find the pointer itself.
      BOTFLEET_PORT: String(port),
      BOTFLEET_NODE: node,
      BOTFLEET_PNPM: join(dir, "pnpm-does-not-exist"),
      BOTFLEET_HEAL_STAMP: join(dir, "heal-stamp"),
      BOTFLEET_FAIL_LEDGER: join(dir, "ledger"),
      BOTFLEET_SHUTDOWN_MARKER: join(dir, "stopped.marker"),
      BOTFLEET_STARTUP_DISABLED_MARKER: join(dir, "startup-disabled.marker"),
      BOTFLEET_STARTUP_ENABLED_MARKER: join(dir, "startup-enabled.marker"),
      BOTFLEET_STARTUP_SESSION: join(dir, "startup-session"),
      BOTFLEET_BOOT_SESSION_OVERRIDE: "fixture-boot",
    },
  });
  assert.equal(result.status, 0, result.stderr);
  // The marker must have landed in the RELEASE, and nowhere else: not in the
  // store root, not beside the pointer, and not in the fixture root.
  assert.ok(existsSync(join(releaseDir, "ran-here.txt")), "the harness must run from the release directory");
  assert.equal(existsSync(join(storeHome, ".botfleet", "ran-here.txt")), false, "the harness must not run from the store root");
  assert.equal(existsSync(join(dir, "ran-here.txt")), false, "the harness must not run from the fixture root");
});

test("without a store pointer the legacy checkout path still works", () => {
  const dir = mkdtempSync(join(tmpdir(), "botfleet-server-start-nopointer-"));
  const serverRoot = join(dir, "root");
  mkdirSync(join(serverRoot, "server"), { recursive: true });
  writeFileSync(join(serverRoot, "server", "index.ts"), "// fake entry\n");
  mkdirSync(join(serverRoot, "node_modules", "yaml"), { recursive: true });
  const node = join(dir, "fake-node");
  writeFileSync(node, fakeNodeScript("ran-here.txt"));
  chmodSync(node, 0o755);

  const port = 20000 + Math.floor(Math.random() * 20000);
  const result = spawnSync("bash", [SCRIPT], {
    encoding: "utf8",
    env: {
      ...process.env,
      HOME: join(dir, "home"),
      BOTFLEET_SERVER_ROOT: serverRoot,
      BOTFLEET_PORT: String(port),
      BOTFLEET_NODE: node,
      BOTFLEET_PNPM: join(dir, "pnpm-does-not-exist"),
      BOTFLEET_HEAL_STAMP: join(dir, "heal-stamp"),
      BOTFLEET_FAIL_LEDGER: join(dir, "ledger"),
      BOTFLEET_SHUTDOWN_MARKER: join(dir, "stopped.marker"),
      BOTFLEET_STARTUP_DISABLED_MARKER: join(dir, "startup-disabled.marker"),
      BOTFLEET_STARTUP_ENABLED_MARKER: join(dir, "startup-enabled.marker"),
      BOTFLEET_STARTUP_SESSION: join(dir, "startup-session"),
      BOTFLEET_BOOT_SESSION_OVERRIDE: "fixture-boot",
    },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(existsSync(join(serverRoot, "ran-here.txt")), "the harness must still run from the legacy checkout path");
  assert.equal(existsSync(join(dir, "ran-here.txt")), false, "the harness must not run from the fixture root");
});
// --- The bound runtime -------------------------------------------------------
//
// A release ships its tree and its node_modules and nothing else, so the
// always-on harness would otherwise start under the MACHINE's node, and a
// node upgrade then changes the bytes under a proof that was written against
// them.  The store keeps the exact runtime bytes for a release and records
// which ones in a binding record beside the release; the launcher starts the
// release under those bytes when they are still usable.
//
// A binding that cannot be used must never stop the always-on service: the
// machine's node stays in place and the reason is logged.

const RUNTIME_COMMIT = "b".repeat(40);

// A node stub that answers --version and either echoes its arguments on
// stdout or records them in a file.
//
// The launcher asks a candidate runtime for its version before trusting it,
// and the arguments are how a test proves WHICH runtime the harness was
// started under: the configured node echoes them, while a bound runtime
// records them in a file of its own, so the two can never be confused.
function writeRuntimeStub(path, { version = "v22.14.0", record = null, executable = true } = {}) {
  const lines = [
    "#!/bin/sh",
    `if [ "$1" = "--input-type=module" ]; then exec ${JSON.stringify(process.execPath)} "$@"; fi`,
    `if [ "$1" = "--version" ]; then printf '%s\\n' ${JSON.stringify(version)}; exit 0; fi`,
  ];
  lines.push(record ? `printf '%s\\n' "$*" >> ${JSON.stringify(record)}` : `printf '%s\\n' "$*"`);
  lines.push("exit 0");
  writeFileSync(path, `${lines.join("\n")}\n`);
  chmodSync(path, executable ? 0o755 : 0o644);
  return path;
}

// A release in a store, with the configured node the launcher would otherwise
// start it under.
function makeRuntimeFixture() {
  // The launcher resolves the store path before checking the bound runtime.
  const dir = realpathSync(mkdtempSync(join(tmpdir(), "botfleet-server-start-runtime-")));
  const storeRoot = join(dir, "store");
  const serverRoot = join(storeRoot, "releases", RUNTIME_COMMIT);
  mkdirSync(join(serverRoot, "server"), { recursive: true });
  mkdirSync(join(serverRoot, "node_modules", "yaml"), { recursive: true });
  writeFileSync(join(serverRoot, "server", "index.ts"), "// fake entry\n");
  const dataDir = join(dir, "data");
  mkdirSync(dataDir);
  writeFileSync(join(dataDir, "startup-enrollment.json"), JSON.stringify({ version: 1, mode: "local" }));
  mkdirSync(join(dir, "home"));
  return {
    dir,
    storeRoot,
    serverRoot,
    dataDir,
    configured: writeRuntimeStub(join(dir, "configured-node"), { version: "v24.3.1" }),
    ledger: join(dir, "ledger"),
    port: 20000 + Math.floor(Math.random() * 20000),
  };
}

// The retained bytes of a runtime, where the store keeps them: under the
// store's own runtimes area, named by their digest.
function installBoundRuntime(fixture, { version = "v22.14.0", executable = true } = {}) {
  const dir = join(fixture.storeRoot, "runtimes");
  mkdirSync(dir, { recursive: true });
  const argsFile = join(fixture.dir, "bound-runtime-args");
  // The store names a kept runtime by the digest of its own bytes, so the
  // fixture has to do the same: the file's NAME is its digest.
  const staging = join(fixture.dir, "bound-runtime-staging");
  writeRuntimeStub(staging, { version, record: argsFile, executable });
  const digest = createHash("sha256").update(readFileSync(staging)).digest("hex");
  const path = join(dir, digest);
  renameSync(staging, path);
  return { path, argsFile, digest };
}

// The binding record the store writes beside a release.
function writeBinding(fixture, runtimePath, { commit = RUNTIME_COMMIT, sha256 } = {}) {
  const dir = join(fixture.storeRoot, "runtime-bindings");
  mkdirSync(dir, { recursive: true });
  const record = {
    schemaVersion: 1,
    commit,
    runtime: { path: runtimePath, sha256: sha256 ?? basename(runtimePath), bytes: 12345, format: "elf" },
    boundAt: "2026-11-25T12:00:00.000Z",
  };
  const path = join(dir, `${commit}.json`);
  writeFileSync(path, `${JSON.stringify(record, null, 2)}\n`);
  return path;
}

function runRuntime(fixture) {
  return spawnSync("bash", [SCRIPT], {
    encoding: "utf8",
    env: {
      ...launcherEnv(fixture),
      BOTFLEET_SERVER_ROOT: fixture.serverRoot,
      BOTFLEET_PORT: String(fixture.port),
      BOTFLEET_NODE: fixture.configured,
      OMB_DATA_DIR: fixture.dataDir,
      BOTFLEET_PNPM: join(fixture.dir, "pnpm-does-not-exist"),
      BOTFLEET_HEAL_STAMP: join(fixture.dir, "heal-stamp"),
      BOTFLEET_FAIL_LEDGER: fixture.ledger,
      BOTFLEET_FAIL_STORM_THRESHOLD: "20",
      BOTFLEET_FAIL_WINDOW_SECONDS: "3600",
      BOTFLEET_SHUTDOWN_MARKER: join(fixture.dir, "stopped.marker"),
      BOTFLEET_STARTUP_DISABLED_MARKER: join(fixture.dir, "startup-disabled.marker"),
      BOTFLEET_STARTUP_ENABLED_MARKER: join(fixture.dir, "startup-enabled.marker"),
      BOTFLEET_STARTUP_SESSION: join(fixture.dir, "startup-session"),
      BOTFLEET_BOOT_SESSION_OVERRIDE: "fixture-boot",
    },
  });
}

test("a release with no runtime binding starts under the configured node", () => {
  const fixture = makeRuntimeFixture();
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    // The configured node echoes the arguments the harness was started with.
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
    assert.doesNotMatch(result.stdout, /is bound to runtime/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a release with a usable binding starts under the bound runtime", () => {
  const fixture = makeRuntimeFixture();
  const bound = installBoundRuntime(fixture, { version: "v22.14.0" });
  writeBinding(fixture, bound.path);
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    // The log line names the runtime that was chosen.
    assert.ok(result.stdout.includes(bound.path), "the launcher must name the bound runtime");
    assert.match(result.stdout, /is bound to runtime/);
    // The harness ran under the bound runtime, and not under the configured one.
    assert.match(readFileSync(bound.argsFile, "utf8"), /server\/index\.ts/);
    assert.doesNotMatch(result.stdout, /--experimental-strip-types server\/index\.ts/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a binding whose runtime is missing falls back to the configured node", () => {
  const fixture = makeRuntimeFixture();
  const missing = join(fixture.storeRoot, "runtimes", "d".repeat(64));
  writeBinding(fixture, missing);
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    // The reason is a problem, so it is logged on stderr like every other
    // problem this script reports.
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /is missing at/);
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a binding whose runtime is too old falls back to the configured node", () => {
  const fixture = makeRuntimeFixture();
  const bound = installBoundRuntime(fixture, { version: "v20.11.0" });
  writeBinding(fixture, bound.path);
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /too old for --experimental-strip-types/);
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
    assert.equal(existsSync(bound.argsFile), false, "a too-old runtime must never run the harness");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a binding whose runtime is not executable falls back to the configured node", () => {
  const fixture = makeRuntimeFixture();
  const bound = installBoundRuntime(fixture, { executable: false });
  writeBinding(fixture, bound.path);
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /is not executable at/);
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a binding record that is not valid JSON falls back to the configured node", () => {
  const fixture = makeRuntimeFixture();
  const dir = join(fixture.storeRoot, "runtime-bindings");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, `${RUNTIME_COMMIT}.json`), "{ not json");
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /not valid JSON/);
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a binding that names a runtime outside the store's runtimes area is refused", () => {
  const fixture = makeRuntimeFixture();
  // A perfectly good executable, and not one the store keeps.
  const outside = join(fixture.dir, "outside-runtime");
  writeRuntimeStub(outside, { version: "v22.14.0" });
  writeBinding(fixture, outside, { sha256: "c".repeat(64) });
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /not in the store's runtimes area/);
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a kept runtime whose bytes no longer match the digest it is named by is refused", () => {
  const fixture = makeRuntimeFixture();
  const bound = installBoundRuntime(fixture);
  writeBinding(fixture, bound.path);
  // The file keeps its name, and its bytes change underneath it.
  appendFileSync(bound.path, "one changed byte\n");
  try {
    const result = runRuntime(fixture);
    assert.equal(result.status, 0, result.stderr);
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /hashes to [a-f0-9]{64}, not the digest it is named by/);
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
    assert.equal(existsSync(bound.argsFile), false, "a runtime that fails its digest must never run the harness");
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});

test("a bound runtime that cannot report its version falls back instead of stopping the service", () => {
  const fixture = makeRuntimeFixture();
  const dir = join(fixture.storeRoot, "runtimes");
  mkdirSync(dir, { recursive: true });
  const staging = join(fixture.dir, "broken-runtime");
  writeFileSync(staging, "#!/bin/sh\nexit 3\n");
  chmodSync(staging, 0o755);
  const digest = createHash("sha256").update(readFileSync(staging)).digest("hex");
  const path = join(dir, digest);
  renameSync(staging, path);
  writeBinding(fixture, path);
  try {
    const result = runRuntime(fixture);
    // The always-on service must not die because a probe failed.
    assert.equal(result.status, 0, result.stderr);
    const said = `${result.stdout || ""}${result.stderr || ""}`;
    assert.match(said, /too old for --experimental-strip-types/);
    assert.match(result.stdout, /--experimental-strip-types server\/index\.ts/);
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true });
  }
});
