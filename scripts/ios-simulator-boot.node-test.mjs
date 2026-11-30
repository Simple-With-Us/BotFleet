// Drives scripts/ios-simulator-boot.sh against a fake `xcrun`, so the boot
// retry, the refused-boot failure, the re-kick of a device that stays down
// and the bounded wait are proven on any host, with no Mac and no Simulator.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const SCRIPT = join(ROOT, "scripts/ios-simulator-boot.sh");
const SCREENSHOT = readFileSync(join(ROOT, "scripts/ios-tvface-screenshot.sh"), "utf8");

// The fake refuses a set number of boots, and the device reports Booted
// only after a set number of boot commands, which is what the hosted runner
// does: sometimes the boot command is refused, and sometimes it reports
// success while the device stays down.
const FAKE_XCRUN = `#!/usr/bin/env bash
set -u
DIR="\${FAKE_XCRUN_DIR:?}"
COUNT_FILE="$DIR/boot-count"
count=0
[[ -f "$COUNT_FILE" ]] && count="$(cat "$COUNT_FILE")"
case "\${1:-} \${2:-}" in
  "simctl boot")
    count=$((count + 1))
    echo "$count" > "$COUNT_FILE"
    if [[ "$count" -le "\${FAKE_XCRUN_BOOT_FAILURES:-0}" ]]; then
      echo "An error was encountered processing the command (domain=FakeError, code=1)" >&2
      exit 1
    fi
    exit 0
    ;;
  "simctl shutdown")
    exit 0
    ;;
  "simctl list")
    state="Shutdown"
    if [[ "$count" -ge "\${FAKE_XCRUN_BOOTS_BEFORE_BOOTED:-0}" ]]; then
      state="Booted"
    fi
    printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"udid":"FAKE-UDID","state":"%s","isAvailable":true}]}}\\n' "$state"
    exit 0
    ;;
esac
exit 0
`;

function runBoot({
  failures = 0,
  bootsBeforeBooted = null,
  timeout = "240",
  attempts = null,
  poll = "1",
  retryAfter = "1",
} = {}) {
  const dir = mkdtempSync(join(tmpdir(), "ios-sim-boot-"));
  try {
    writeFileSync(join(dir, "xcrun"), FAKE_XCRUN);
    chmodSync(join(dir, "xcrun"), 0o755);
    const env = {
      ...process.env,
      PATH: `${dir}:${process.env.PATH}`,
      FAKE_XCRUN_DIR: dir,
      FAKE_XCRUN_BOOT_FAILURES: String(failures),
      FAKE_XCRUN_BOOTS_BEFORE_BOOTED: String(
        bootsBeforeBooted === null ? failures + 1 : bootsBeforeBooted,
      ),
      IOS_SIM_BOOT_POLL_SECONDS: poll,
      IOS_SIM_BOOT_RETRY_AFTER: retryAfter,
      ...(attempts ? { IOS_SIM_BOOT_ATTEMPTS: String(attempts) } : {}),
    };
    const started = Date.now();
    const result = spawnSync("bash", [SCRIPT, "FAKE-UDID", timeout], { env, encoding: "utf8" });
    return { ...result, elapsedMs: Date.now() - started };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("a boot the runner refuses once is retried and the device still boots", () => {
  const r = runBoot({ failures: 1 });
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stderr, /simctl boot attempt 1 of 3 failed/);
  assert.doesNotMatch(r.stderr, /never started booting/);
});

test("a boot that keeps failing is named at once instead of waiting out the deadline", () => {
  const r = runBoot({ failures: 99, timeout: "240" });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /never started booting/);
  assert.match(r.stderr, /domain=FakeError/);
  // The old form polled a device that never began booting for the whole
  // deadline before calling it a timeout.  A refusal is now named on the
  // next poll, and this test shortens the retry window to a second, so the
  // failure arrives in seconds rather than in the production minutes.
  assert.ok(r.elapsedMs < 30_000, `took ${r.elapsedMs}ms`);
});

test("a device that stays down after a successful boot command is booted again", () => {
  // The boot command reports success every time, and the device only comes
  // up after the second boot command: the helper has to kick it again.
  const r = runBoot({ failures: 0, bootsBeforeBooted: 2 });
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stderr, /stayed Shutdown after a successful boot command; booting it again/);
});

test("a device that never reports Booted fails with its state and the deadline", () => {
  const r = runBoot({ failures: 0, bootsBeforeBooted: 999, timeout: "3", poll: "1" });
  assert.notEqual(r.status, 0);
  // The attempt count depends on where the deadline falls between two
  // whole-second timestamps, so the assertion takes either count.
  assert.match(r.stderr, /not Booted after 3s \(state: Shutdown; boot attempts: [23]; last boot error: none\)/);
});

test("the screenshot step boots through the helper and no longer swallows the boot error", () => {
  assert.match(SCREENSHOT, /bash "\$ROOT\/scripts\/ios-simulator-boot\.sh" "\$UDID" 480/);
  assert.doesNotMatch(SCREENSHOT, /simctl boot "\$UDID" 2>\/dev\/null/);
});
