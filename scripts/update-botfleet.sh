#!/usr/bin/env bash
# Stable protocol-v1 entrypoint. No transaction policy or module list lives on
# the machine. Load its complete helper from immutable, fetched main objects.
# Initial migration from a pre-v1 machine copy is a separate rollout action.
set -euo pipefail
exec 3>&2
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
CHECKOUT="${BOTFLEET_CHECKOUT:-$HOME/apps/botfleet-server}"
CACHE="${BOTFLEET_HELPER_CACHE:-$HOME/Library/Caches/BotFleet/helper}"
NODE="$(command -v node || true)"
if [[ -z "$NODE" ]]; then echo 'BotFleet bootstrap: Node.js is missing.' >&2; exit 127; fi
TMP="$(mktemp -d "${TMPDIR:-/tmp}/botfleet-loader.XXXXXX")"
# The bootstrap log is size-capped (BF-2448).  One deterministic failure line
# repeated by a spewing child once filled 20.1 GB in 51 minutes, so stderr is
# drained through a bounded writer: it keeps the first LOG_MAX_BYTES, discards
# the rest while still draining, and appends one short truncation marker.  The
# log therefore never exceeds the cap plus that marker, however long the child
# runs or however much it writes.
LOG_MAX_BYTES="${BOTFLEET_BOOTSTRAP_LOG_MAX_BYTES:-1048576}"
# A deterministic bootstrap failure (a missing module is the filed example)
# can never heal by retrying, yet a keep-alive-on-failure harness resubmits a
# non-zero exit forever.  Consecutive failures are therefore counted in the
# persistent helper cache, and once MAX_ATTEMPTS is reached inside the retry
# window the loader fails fast — no fetch, no child run, one small log — until
# the window passes or a run succeeds and clears the count.
MAX_ATTEMPTS="${BOTFLEET_BOOTSTRAP_MAX_ATTEMPTS:-3}"
RETRY_WINDOW_MS="${BOTFLEET_BOOTSTRAP_RETRY_WINDOW_MS:-3600000}"
LEDGER="$CACHE/bootstrap-failures.json"
CAP_PID=""
CIRCUIT_OPEN=""
LEDGER_EXEMPT=""
COMMAND=update
case "${1:-}" in prepare|apply|unquiesce|update|status|recover) COMMAND="$1" ;; esac
PROGRESS=""; RUN_ID=""; EXPECT=""
for arg in "$@"; do
  if [[ "$EXPECT" == progress ]]; then PROGRESS="$arg"; EXPECT=""; continue; fi
  if [[ "$EXPECT" == run ]]; then RUN_ID="$arg"; EXPECT=""; continue; fi
  case "$arg" in --progress) EXPECT=progress ;; --run-id) EXPECT=run ;; esac
done
# Recovery and read-only commands are exempt from the ledger and the
# circuit: they are how a wedged updater is repaired or inspected, so a
# lockout must never block them, and their failures are not update attempts.
case "$COMMAND" in recover|unquiesce|status) LEDGER_EXEMPT=1 ;; esac
# Preserve a transaction's terminal record. If import/bootstrap failed before
# that writer existed, atomically report its actual stderr instead of making
# the harness infer "never started". The controller is a second fallback.
finish() {
  code=$?
  trap - EXIT
  # The capped writer owns error.log until the pipe drains.  Wait for it so
  # the log read below is complete, never a race against a flushing writer.
  if [[ -n "$CAP_PID" ]]; then touch "$TMP/error.done"; wait "$CAP_PID" 2>/dev/null || true; CAP_PID=""; fi
  [[ ! -f "$TMP/error.log" ]] || cat "$TMP/error.log" >&3
  if [[ "$code" != 0 && -n "$PROGRESS" && -n "$RUN_ID" ]]; then
    "$NODE" - "$PROGRESS" "$RUN_ID" "$TMP/error.log" "$COMMAND" 2>&3 <<'JS'
const fs = require('node:fs'), path = require('node:path');
const [file, runId, log, command] = process.argv.slice(2);
try {
 let old; try { old = JSON.parse(fs.readFileSync(file, 'utf8')); } catch {}
 if (!(old?.runId === runId && old.finishedAt && old.outcome)) {
  const now = new Date().toISOString();
  const tail = fs.existsSync(log) ? fs.readFileSync(log, 'utf8').slice(-4000) : '';
  const detail = tail.split('\n').find(line => /Error|failed|fatal:|refusing/i.test(line)) || tail.trim().split('\n').pop() || 'See the updater log.';
  fs.mkdirSync(path.dirname(file), {recursive:true, mode:0o700});
  const temporary = file+'.'+process.pid+'.tmp';
  fs.writeFileSync(temporary, JSON.stringify({schemaVersion:1,runId,command,pid:process.pid,startedAt:old?.startedAt || now,updatedAt:now,finishedAt:now,outcome:'failed',step:'bootstrap',message:'Updater bootstrap failed: '+detail.slice(0,800)})+'\n',{mode:0o600});
  fs.renameSync(temporary,file);
 }
} catch (error) { console.error('Could not record bootstrap failure: '+error.message); }
JS
  fi
  # Maintain the consecutive-failure ledger behind the circuit check below.
  # A success clears it; a circuit-open refusal is not a new attempt and does
  # not extend its own window.  Ledger trouble must never change the exit
  # path, so every failure here is swallowed.
  if [[ -z "$CIRCUIT_OPEN" && -z "$LEDGER_EXEMPT" ]]; then
    "$NODE" - "$LEDGER" "$TMP/error.log" "$code" 2>/dev/null <<'JS' || true
const fs = require('node:fs'), path = require('node:path');
const [ledger, log, code] = process.argv.slice(2);
try {
 if (code === '0') { fs.rmSync(ledger, {force:true}); process.exit(0); }
 let prior; try { prior = JSON.parse(fs.readFileSync(ledger, 'utf8')); } catch {}
 const tail = fs.existsSync(log) ? fs.readFileSync(log, 'utf8').slice(-500) : '';
 fs.mkdirSync(path.dirname(ledger), {recursive:true, mode:0o700});
 const temporary = ledger+'.'+process.pid+'.tmp';
 fs.writeFileSync(temporary, JSON.stringify({attempts:(prior?.attempts || 0)+1, lastFailureAt:new Date().toISOString(), lastError:tail})+'\n', {mode:0o600});
 fs.renameSync(temporary, ledger);
} catch {}
JS
  fi
  rm -rf "$TMP"
  # Old harnesses use launchctl submit with keep-alive-on-failure. A managed
  # run reports failure in its progress/log channel, never by retrying itself.
  if [[ -n "$PROGRESS" && -n "$RUN_ID" ]]; then exit 0; fi
  exit "$code"
}
trap finish EXIT
# Circuit check.  If the ledger already holds MAX_ATTEMPTS consecutive
# failures inside the retry window, print the stored terminal failure and
# refuse to run again yet: a resubmitting harness then costs one small,
# capped log per attempt instead of a full fetch-and-fail cycle, and a
# deterministic failure stops hammering its target.  The check prints
# nothing and exits 1 when the circuit is closed or disabled.
STORED_FAILURE=""
if [[ -z "$LEDGER_EXEMPT" ]]; then
STORED_FAILURE="$("$NODE" - "$LEDGER" "$MAX_ATTEMPTS" "$RETRY_WINDOW_MS" <<'JS'
const fs = require('node:fs');
const [ledger, maxText, windowText] = process.argv.slice(2);
const max = Number(maxText), windowMs = Number(windowText);
try {
 if (!Number.isFinite(max) || max < 1 || !Number.isFinite(windowMs) || windowMs < 1) process.exit(1);
 const prior = JSON.parse(fs.readFileSync(ledger, 'utf8'));
 const last = Date.parse(prior?.lastFailureAt || '');
 if (!prior || (prior.attempts || 0) < max || !Number.isFinite(last)) process.exit(1);
 const until = last + windowMs;
 if (Date.now() >= until) process.exit(1);
 process.stdout.write('BotFleet bootstrap: refusing to retry before '+new Date(until).toISOString()+' after '+(prior.attempts)+' consecutive bootstrap failures.  A deterministic failure cannot heal by resubmitting; the stored failure follows.\n'+(prior.lastError || ''));
 process.exit(0);
} catch { process.exit(1); }
JS
)" || true
fi
if [[ -n "$STORED_FAILURE" ]]; then
  CIRCUIT_OPEN=1
  printf '%s\n' "$STORED_FAILURE" > "$TMP/error.log"
  exit 1
fi
# Bounded stderr writer for the bootstrap block (see LOG_MAX_BYTES above).
# It must keep draining after the cap is reached: a writer that stops reading
# would only trade a full disk for a child blocked on a full pipe.
cat > "$TMP/cap-log.mjs" <<'JS'
import fs from 'node:fs';
const [out, maxText, done] = process.argv.slice(2);
const max = Math.max(1024, Number(maxText) || 1048576);
let kept = 0, truncated = false, ended = false;
const stream = fs.createWriteStream(out, {flags:'w', mode:0o600});
const finish = () => {
 if (ended) return; ended = true;
 // Exit explicitly once flushed: an inherited pipe handle held by a stray
 // grandchild would otherwise keep this process (and the loader's wait on
 // it) alive forever.
 stream.end(truncated ? '\n[BotFleet bootstrap: error log truncated at '+max+' bytes.  Further output was drained and discarded.]\n' : undefined, () => process.exit(0));
};
process.stdin.on('data', chunk => {
 if (truncated) return;
 const room = max - kept;
 if (chunk.length <= room) { stream.write(chunk); kept += chunk.length; }
 else { if (room > 0) { stream.write(chunk.subarray(0, room)); kept += room; } truncated = true; }
});
process.stdin.on('end', finish);
// EOF alone is not a reliable end signal: a detached grandchild (git's
// auto-gc is the known case) can inherit the pipe and hold it open long
// after the bootstrap block has exited.  The loader touches the done file
// when the block is over; a short grace lets in-flight pipe data land.
const timer = setInterval(() => {
 if (!fs.existsSync(done)) return;
 clearInterval(timer);
 setTimeout(finish, 50);
}, 25);
JS
mkfifo "$TMP/error.pipe"
"$NODE" "$TMP/cap-log.mjs" "$TMP/error.log" "$LOG_MAX_BYTES" "$TMP/error.done" < "$TMP/error.pipe" &
CAP_PID=$!
# No caller-controlled branch supplies loader code. Policy handles an explicit
# target after validating its ancestry independently, including prepared stages.
{
 git -C "$CHECKOUT" fetch --quiet origin main
 COMMIT="$(git -C "$CHECKOUT" rev-parse --verify 'origin/main^{commit}')"
 [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]]
 git -C "$CHECKOUT" merge-base --is-ancestor "$COMMIT" origin/main
 git -C "$CHECKOUT" show "$COMMIT:scripts/update-botfleet-bootstrap.mjs" > "$TMP/loader.mjs"
 "$NODE" "$TMP/loader.mjs" "$CHECKOUT" "$COMMIT" "$CACHE" "$@"
} 2> "$TMP/error.pipe"
