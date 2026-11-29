# Single-Writer Cutover And `app.botfleet.server` Retirement Runbook (BF-2514)

Set `BF_TAILNET_URL` from the private deployment inventory in each server, Mac or client shell that runs a tailnet curl below.  Use the tailnet base URL with its port and omit the trailing slash.

The ordered steps that move the BotFleet control plane to a single writer and then retire the Mac's always-on harness.  Read [the single-writer contract](native-rewrite-single-writer-contract.md) first; it states the rule this runbook executes.  Every step here names the command, the expected output and what a failure means.

Nothing in this document has been executed.  As of Nov 2, 2026 the Mac's `app.botfleet.server` LaunchAgent is loaded and running and the server's `botfleet-server.service` is active, and both hosts run the same harness against their own store.

## The Gate

Three of these steps are not executable until another issue lands.  They are marked **(BF-2544)** and they are the server side of the cutover: making the server the writer, giving the Mac app a server to choose, and the ownership fence between a controller and its workers.  BF-2544 is held by another seat and is not finished.

| Step | Owner | Blocked on |
|---|---|---|
| 0 — Record the baseline | BF-2514 | nothing |
| 1 — Prove the server can be the writer | BF-2514 | BF-2544 for the tailnet reachability and the Mac app's host choice |
| 2 — Clear the shared surfaces off the Mac | BF-2514 | nothing |
| 3 — Point the Mac app at the server | **(BF-2544)** | BF-2544 |
| 4 — Prove the server in production | BF-2514 | Steps 1 to 3 |
| 5 — Retire the Mac's launch agent | BF-2514, run by the owner | Step 4 |
| 6 — Verify the retirement | BF-2514 | Step 5 |

Step 5 is the only step that stops a live process, and it is the owner's to run.  Steps 0 to 4 are read-only or scope-narrowing and are safe to run at any time.

## Step 0 — Record The Baseline

Run on both hosts before anything changes, and keep the output.  It is the comparison the later steps are judged against, and it is the record of what the Mac's store looked like at the moment it stopped being the writer.

**On the Mac:**

```bash
launchctl print gui/$(id -u)/app.botfleet.server | sed -n '1,12p'
```

Expected: a block that names `path = /Users/jay/Library/LaunchAgents/app.botfleet.server.plist`, `state = running`, a `pid =`, `runs =`, and `last exit code = 0`.

```bash
lsof -nP -iTCP -sTCP:LISTEN | grep -E ':(8799|8800)\b'
```

Expected: two lines, both `127.0.0.1`, owned by the same node pid — one on `8799` and one on `8800`.

```bash
curl -sf -m 5 http://127.0.0.1:8799/health | jq -c .
```

Expected: `{"app":"botfleet","pid":<n>,"static":…,"ready":true,"booting":false}`.

```bash
curl -sf -m 5 http://127.0.0.1:8799/api/routines \
  | jq -r '.routines[]|select(.enabled)|.id' | sort > /tmp/mac-routine-enabled.txt
curl -sf -m 5 http://127.0.0.1:8799/api/webhooks \
  | jq -r '.webhooks[]|select(.enabled)|.endpointId' | sort > /tmp/mac-webhook-enabled.txt
wc -l /tmp/mac-routine-enabled.txt /tmp/mac-webhook-enabled.txt
```

Expected on Nov 2, 2026: `16` enabled routines and `6` enabled webhooks.

```bash
cat ~/.botfleet/harness-owner.json | jq -c .
```

Expected: `{"version":1,"pid":<n>,"port":8799,"nonce":"<64 hex>"}`.  This record is the rollback handle for Step 5's first half; leave it alone.

**On the server:**

```bash
systemctl is-active botfleet-server.service
systemctl show botfleet-server.service -p MainPID
curl -sf -m 5 http://127.0.0.1:8799/health | jq -c .
```

Expected: `active`, a `MainPID`, and `{"app":"botfleet","pid":<n>,"static":true,"ready":true,"booting":false}`.

```bash
curl -sf -m 5 http://127.0.0.1:8799/api/routines \
  | jq -r '.routines[]|select(.enabled)|.id' | sort > /tmp/srv-routine-enabled.txt
curl -sf -m 5 http://127.0.0.1:8799/api/webhooks \
  | jq -r '.webhooks[]|select(.enabled)|.endpointId' | sort > /tmp/srv-webhook-enabled.txt
wc -l /tmp/srv-routine-enabled.txt /tmp/srv-webhook-enabled.txt
```

Expected on Nov 2, 2026: `1` enabled routine and `0` enabled webhooks.

Those two files are the server's own record, on the server.  The comparison below re-fetches them on the Mac, because `comm` can only compare two files on one host.  Every overlap check in this runbook has that shape:  it runs on the Mac (`Mac.Jays.Services`),  the server's list is fetched over the tailnet behind the owner gate,  the HTTP status is checked,  and only then are the two local lists compared.

**The overlap:**

```bash
# On the Mac (Mac.Jays.Services).  Both lists are produced here,  so comm compares
# two local files:  a list produced on the server (fleet-hetzner-nbg1) cannot be
# compared with one on the Mac,  and a missing file makes comm print an error and
# nothing on stdout,  which is what a passing check looks like.
# The server's list is fetched over the tailnet behind the owner gate,  and the
# HTTP status is checked before the comparison runs.
# The gate token travels in that pipe and never in a process's argv:  curl reads
# its own header from the configuration on standard input.
for kind in routines webhooks; do
  code="$(curl -s -o /tmp/srv-$kind.json -w '%{http_code}' -m 10 --config - \
    "$BF_TAILNET_URL/api/$kind" <<EOF
header = "x-botfleet-gate-token: $BF_GATE_TOKEN"
EOF
)"
  [ "$code" = "200" ] || { echo "FAIL: the server's $kind list answered $code"; exit 1; }
done
jq -r '.routines[]|select(.enabled)|.id' /tmp/srv-routines.json | sort > /tmp/srv-routine-enabled.txt
jq -r '.webhooks[]|select(.enabled)|.endpointId' /tmp/srv-webhooks.json | sort > /tmp/srv-webhook-enabled.txt
comm -12 /tmp/mac-routine-enabled.txt /tmp/srv-routine-enabled.txt
comm -12 /tmp/mac-webhook-enabled.txt /tmp/srv-webhook-enabled.txt
```

Expected on Nov 2, 2026: one routine id and nothing else.

```bash
# On the Mac (Mac.Jays.Services),  with the server's list fetched again over the
# tailnet behind the owner gate:  a comparison that reuses a list from an earlier
# step can compare a stale file and look like a pass.
code="$(curl -s -o /tmp/srv-routines.json -w '%{http_code}' -m 10 --config - \
  "$BF_TAILNET_URL/api/routines" <<EOF
header = "x-botfleet-gate-token: $BF_GATE_TOKEN"
EOF
)"
[ "$code" = "200" ] || { echo "FAIL: the server's routine list answered $code"; exit 1; }
jq -r '.routines[]|select(.enabled)|.id' /tmp/srv-routines.json | sort > /tmp/srv-routine-enabled.txt
comm -12 /tmp/mac-routine-enabled.txt /tmp/srv-routine-enabled.txt \
  | while read -r id; do
      curl -sf -m 5 http://127.0.0.1:8799/api/routines | jq -r --arg id "$id" '.routines[]|select(.id==$id)|.name'
    done
```

Expected: `Fleet RAG Nightly Ingest`.  That routine is enabled on both hosts with the same schedule and the same `nextRunAt`, so two schedulers own one occurrence, which is the one live double-write the inventory found.  Two schedulers owning one occurrence is the defect, whether or not both executions succeed.  On Nov 2 the server's run failed and the Mac's was missed, because the Mac was offline;  the next occurrence is the first in which two completed executions are possible.

**A failure here** — a routine id on both lists, or a webhook endpoint on both lists — is the double-write to clear in Step 2, not a reason to stop.

## Step 1 — Prove The Server Can Be The Writer

**(BF-2544)** for the first two checks.

```bash
# On the server, over the tailnet, behind the owner gate.
curl -sf -m 10 --config - "$BF_TAILNET_URL/health" <<EOF | jq -c .
header = "x-botfleet-gate-token: $BF_GATE_TOKEN"
EOF
```

Expected: the health object.  The token is read from Infisical (`fleet-secrets get`, never echoed) and is exported into the environment only for this command.  It never enters any process's argv:  curl reads the header from its own configuration on standard input,  so the value travels through a pipe and never through a command line that `ps` can show to another user.

```bash
# On the server: the harness's own vault is configured and live.
curl -sf -m 5 http://127.0.0.1:8799/api/infisical/status \
  | jq -r '.infisical | "configured=\(.configured) enabled=\(.enabled) source=\(.source) vaults=\(.vaultCount) lastError=\(.lastError)"'
```

Expected: `configured=true enabled=true source=env vaults=44 lastError=null`.  The vault count moves as the vault changes; the other three values do not.

```bash
# On the Mac, for comparison: the Mac's vault is off, which is why its Zulip bots are disabled.
curl -sf -m 5 http://127.0.0.1:8799/api/infisical/status \
  | jq -c '.infisical | {configured, enabled, source, vaultCount}'
```

Expected today: `{"configured":false,"enabled":false,"source":"none","vaultCount":0}`.  This is a separate gap from the cutover:  it is why the Mac cannot be a fallback Zulip writer, and the rollback section says so.

```bash
# On the server: the service comes back on its own.
systemctl is-enabled botfleet-server.service
```

Expected: `enabled`.

**A failure here** — the tailnet health check refused, or the vault status does not answer `configured=true` — means the server cannot yet be the writer.  Stop here; this is BF-2544's work, not a cutover failure.

## Step 2 — Clear The Shared Surfaces Off The Mac

The Mac is stepping aside, so every surface enabled on the Mac and also enabled on the server is disabled **on the Mac**, before the Mac's harness is stopped.  Disabling it after the stop would leave the server firing a routine nobody can see and the Mac firing the same one nobody has retired.

For the one routine the inventory found:

```bash
# On the Mac.
curl -sf -m 5 -X PATCH http://127.0.0.1:8799/api/routines/6d74f498-e2b1-4582-bbb9-3919886e012b \
  -H 'Content-Type: application/json' \
  -d '{"enabled":false}' | jq -r '.routine.enabled'
```

Expected: `false`.

```bash
curl -sf -m 5 http://127.0.0.1:8799/api/routines \
  | jq -r '.routines[]|select(.enabled)|.id' | sort > /tmp/mac-routine-enabled.txt
# On the Mac (Mac.Jays.Services).  Both lists are produced here,  so comm compares
# two local files:  a list produced on the server (fleet-hetzner-nbg1) cannot be
# compared with one on the Mac,  and a missing file makes comm print an error and
# nothing on stdout,  which is what a passing check looks like.
# The server's list is fetched over the tailnet behind the owner gate,  and the
# HTTP status is checked before the comparison runs.
# The gate token travels in that pipe and never in a process's argv:  curl reads
# its own header from the configuration on standard input.
for kind in routines webhooks; do
  code="$(curl -s -o /tmp/srv-$kind.json -w '%{http_code}' -m 10 --config - \
    "$BF_TAILNET_URL/api/$kind" <<EOF
header = "x-botfleet-gate-token: $BF_GATE_TOKEN"
EOF
)"
  [ "$code" = "200" ] || { echo "FAIL: the server's $kind list answered $code"; exit 1; }
done
jq -r '.routines[]|select(.enabled)|.id' /tmp/srv-routines.json | sort > /tmp/srv-routine-enabled.txt
jq -r '.webhooks[]|select(.enabled)|.endpointId' /tmp/srv-webhooks.json | sort > /tmp/srv-webhook-enabled.txt
comm -12 /tmp/mac-routine-enabled.txt /tmp/srv-routine-enabled.txt
```

Expected: **no output**.  That is the proof that the double-write is closed.

The same shape applies to a webhook endpoint that is ever enabled on both hosts:

```bash
curl -sf -m 5 -X PATCH http://127.0.0.1:8799/api/webhooks/<endpointId> \
  -H 'Content-Type: application/json' \
  -d '{"enabled":false}' | jq -r '.webhook.enabled'
```

Expected: `false`.

**Do not** disable the Mac's remaining fifteen enabled routines as part of this step.  They are Mac-side work with no server-side twin, and the Mac's store is not migrated by this cutover.  **They stop firing when the Mac's harness is stopped in Step 5, and the same is true of the six enabled webhooks whose ingress reaches this Mac through the tunnel.**  The inventory in Step 0 is the record of what they were, and before Step 5 runs,  every one of them has to be either migrated onto the server's writer or accepted as stopped by the owner.  The migration of a Mac-only routine is BF-2544's work,  because the Mac's store is not migrated by this cutover;  a webhook's ingress has to be re-pointed at the server before the Mac stops answering it.  A row that was neither migrated nor accepted is a surface that goes dark at Step 5,  so the list of those rows belongs in the BF-2514 issue as evidence,  next to the baseline.

**A failure here** — the `comm` output is not empty — means the double-write is still open.  Do not proceed to Step 5.

## Step 3 — Point The Mac App At The Server

**(BF-2544).**  The Mac app must read and write through the server, and the local `127.0.0.1:8799` must no longer be its target.  BF-2544 owns the saved-server list, the gate token and the handshake; this step is the check, not the implementation.

```bash
# On the Mac, after the app has been pointed at the server.
curl -sf -m 10 --config - "$BF_TAILNET_URL/health" <<EOF | jq -c .
header = "x-botfleet-gate-token: $BF_GATE_TOKEN"
EOF
```

Expected: the server's health object, carrying the **server's** pid and not the Mac's.  The two pids are different by construction, so this is the check that the app is talking to the writer rather than to a leftover local harness.

```bash
# On the Mac: the local harness is still up but is no longer the target.
curl -sf -m 5 http://127.0.0.1:8799/health | jq -c .
```

Expected: still a 200 at this point.  The local harness is stopped in Step 5, not here; until then it is a reader that nobody is using.

**A failure here** — the app still reaches `127.0.0.1:8799` — means the cutover would strand every Mac-side action on a harness that is about to be retired.

## Step 4 — Prove The Server In Production

One full day, with the Mac's harness running but unused, and the server serving every bot, routine, webhook, Zulip event and iOS push.

```bash
# On the server, repeatedly, across the day.
curl -sf -m 5 http://127.0.0.1:8799/health | jq -c .
journalctl -u botfleet-server.service --since "24 hours ago" | grep -c "inbound-message"
```

Expected: the health object on every call, and a non-zero `inbound-message` count with no gap across the day.

```bash
# On the server: the shared routine fires exactly once per day, from the server.
curl -sf -m 5 http://127.0.0.1:8799/api/routines \
  | jq -r '.runs[]|select(.routineId=="6d74f498-e2b1-4582-bbb9-3919886e012b")|.startedAt' | tail -3
```

Expected: one run per day, all from the server.

```bash
# On the Mac: the local harness is idle, and the shared routine does not fire there.
curl -sf -m 5 http://127.0.0.1:8799/api/routines \
  | jq -r '.runs[]|select(.routineId=="6d74f498-e2b1-4582-bbb9-3919886e012b")|.startedAt' | tail -3
```

Expected: no new run since Step 2 disabled it.

This is a soak of the **server** as the writer,  with the Mac's writer still loaded and unused;  call it `soak-24h-server-writer`.  It is not the `soak-24h-no-node` evidence,  because that evidence needs the Mac's Node harness stopped,  and the harness is stopped in Step 5.  The decommission runbook's Step 2 names `soak-24h-no-node` as the precondition for BF-2515,  so the order is:  this soak first,  then the retirement,  then BF-2515's no-node soak.  The contract's one-writer state is reached at the end of the retirement,  not before it.

## Step 5 — Retire The Mac's Launch Agent

**This step stops a live process and is the owner's to run.**  It is the last step, and the step before it belongs to BF-2544.

Run on the Mac.

```bash
# 0. Confirm the gate one more time, on the Mac, immediately before.
launchctl print gui/$(id -u)/app.botfleet.server | grep -E 'state = |pid = '
curl -sf -m 10 --config - "$BF_TAILNET_URL/health" <<EOF | jq -c .
header = "x-botfleet-gate-token: $BF_GATE_TOKEN"
EOF
```

Expected: the Mac job is `running`, and the server answers.  If either fails, stop and go back to Step 1.

```bash
# 1. Disable the job so a later login cannot re-register it.
launchctl disable gui/$(id -u)/app.botfleet.server
```

Expected: no output and exit 0.

```bash
# 2. Boot the job out.
launchctl bootout gui/$(id -u)/app.botfleet.server
```

Expected: no output.  Either exit is acceptable:  `launchctl bootout` exits nonzero while a teardown is still in progress and when the job was already gone,  so its exit status is never the proof that the retirement took.  The proof is step 3's `launchctl print` showing no job and step 4's listener check showing the port is free.

```bash
# 3. Verify the job is gone.
launchctl print gui/$(id -u)/app.botfleet.server
```

Expected: `Could not find service "app.botfleet.server"` and a non-zero exit.  This is the exact check the decommission runbook's Step 2 names.

```bash
# 4. Verify nothing is listening on the Mac's harness ports.
lsof -nP -iTCP -sTCP:LISTEN | grep -E ':(8799|8800)\b'
```

Expected: **no output**.  Anything else means a process still holds the port, and the cutover is not complete.

```bash
# 5. Verify the launchd disabled map holds.
launchctl print-disabled gui/$(id -u) | grep 'app.botfleet.server'
```

Expected: `"app.botfleet.server" => true`.

```bash
# 6. Keep a copy of the installed plist and the wrapper, then remove them.
#    The rollback restores these exact bytes, so they are saved before the removal.
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="$HOME/apps/_retired/bf-2514-harness-$STAMP"
mkdir -p "$BACKUP"
cp ~/Library/LaunchAgents/app.botfleet.server.plist "$BACKUP/app.botfleet.server.plist"
cp ~/apps/botfleet-server-start.sh "$BACKUP/botfleet-server-start.sh"
printf '%s\n' "$BACKUP" > ~/apps/_retired/bf-2514-harness-latest
rm ~/Library/LaunchAgents/app.botfleet.server.plist
rm ~/apps/botfleet-server-start.sh
```

Expected: both removed, and `$BACKUP` holds the two files that were installed.  **The tracked repository copies are not what the rollback restores:**  the installed plist and the installed wrapper differ from the tracked pair on this Mac today (measured Nov 3, 2026), so restoring from the tree would put back a different job than the one that was retired.  The tracked copies stay in the tree until BF-2515's Step 5 deletes them, because the Linux deployment's source closure is BF-2544's to settle.

**Then update the Mac's process inventory** at `/Users/jay/apps/MAC-LOCAL-PROCESSES.md`: the `app.botfleet.server` row and the `~/apps/botfleet-server-start.sh` row become retired, with the date and the reason, and the row states that the job is **always-on** while it existed.  Refresh the Apple Note `[BF, MM] Single-Writer Cutover` in the same change with `apple-notes-coding.sh --update`.

**The wording of those rows is checked.**  `scripts/emit-process-inventory-receipt.mjs` reads the rows Step 6 captures and earns the bundle's `inventory-updated` check from them, and it accepts a row only in this form.

-  The row's first cell names `app.botfleet.server` or `botfleet-server-start.sh`.  The inventory names the harness in more than one table, and every such row is rewritten, not only the first.  A row that names either one only in a later cell, filed under a port or under an older label such as `com.jay.botfleet-server`, is not checked: the producer lists each such captured row as a notice, by line number, so it can be read and brought up to date by hand.
-  A cell after the name opens with `Retired` and the date, bold or plain: `**Retired 2026-11-20**` or `Retired Nov 20, 2026`.  The reason follows in the same cell.  A cell that only mentions a retirement, such as a retirement plan, does not count, and neither does a date later than the UTC date of the capture, which is the date on the owner's clock or the day after it.
-  The row says what the job was and not what it is.  The words `running`, `loaded` and `always-on` are accepted only directly after `was`, `were`, `had been`, `formerly`, `previously`, `no longer`, `not` or `never`, with an article allowed between, so the always-on statement is written as "was always-on while it existed".  Each of those words needs its own lead: "was loaded and running" fails the check, and "was loaded and was running" passes it.  History that still describes a loaded or running job is removed from the row or rewritten in the past tense.

A pair of rows in the accepted form, with an example date:

```markdown
| `app.botfleet.server` | **Retired 2026-11-20** (owner, BF-2514: the server is the single writer) | Was always-on while it existed.  Was the BotFleet harness on `127.0.0.1:8799`; the installed plist and wrapper are saved under `~/apps/_retired/`. |
| `~/apps/botfleet-server-start.sh` | **Retired 2026-11-20** (owner, BF-2514).  Was the wrapper `app.botfleet.server` ran; removed with the job. |
```

## Step 6 — Verify The Retirement

**Every capture is filed under the profile it was made in.**  The placement recipes are separate keys, and a receipt from one of them is not evidence for another:  the Mac-only startup, the awake server-first run and the server-first run with the Mac asleep are three profiles, and the last one has its own key (`server-first-mac-asleep-iphone`) because nothing on the Linux server dispatches APNs notifications while the Mac listener is asleep.  A capture taken under one profile is never filed as another profile's evidence, and a reviewer who cannot see which profile a receipt belongs to does not count it.

```bash
# On the Mac.
launchctl print gui/$(id -u)/app.botfleet.server
lsof -nP -iTCP -sTCP:LISTEN | grep -E ':(8799|8800)\b'
ps -eo pid,command | grep -E 'server/index.ts' | grep -v grep
```

Expected: the service is not found, nothing is listening, and no harness process is running.

**The reboot check looks at more than those three commands, so its verdict does not pass on Step 5 alone.**  The commands above look at `app.botfleet.server`, ports 8799 and 8800 and the harness process.  `scripts/check-post-reboot-node.mjs` passes only when all of the following hold on the Mac.

-  None of the four launch agents is loaded: `app.botfleet.server`, `app.botfleet.companion`, `com.jay.botfleet-server` and `com.jay.botfleet-companion`.
-  Nothing whose command reads as Node, Electron or BotFleet listens on port 8799, 8800, 8810 or 8811.  As the check stands, the native app listening on one of those ports fails it.
-  No harness or companion Node process is running, and no Electron BotFleet app or helper is running.  A running BotFleet app passes only when the check positively identifies it as the native one.

Step 5 retires `app.botfleet.server` and nothing else.  No step of this runbook retires the companion agent: its source goes at the decommission runbook's Step 4, after BF-2510 and BF-2511, and disabling its installed launch agent is the owner's decision under BF-2537.  While `app.botfleet.companion` is still loaded, the verdict's `ok` is `false`, the producer reports `launchd` as failing, writes no receipt and exits 1.  That answer is the true one, and the `process-inventory` receipt cannot be earned until the companion is retired as well.

**Capture the evidence for the bundle.**  The commands above are for the person at the keyboard.  The bundle's `process-inventory` receipt is built from the reboot check's saved verdict and from the inventory rows Step 5 rewrote, so both are saved into the private capture directory the packet is prepared in.

```bash
# On the Mac, in the BotFleet checkout, after Step 5.  The capture directory is
# 0700 and its files are 0600, because the bundle's reader refuses anything else.
#
# Run this as the owner, logged in at the Mac's console, in a normal shell.
# Not under sudo:  root's launchd domain is not the one the launch agents live
# in, and a capture directory root owns is refused.  Not over SSH with nobody
# logged in:  the owner's launchd domain does not exist then, every agent reads
# as not loaded, and the producer refuses the verdict.
umask 077
CAPTURE="$HOME/private-captures/bf-2514"
mkdir -p "$CAPTURE"
# The check prints its verdict and exits 1 when the verdict is failing, so the
# file is written either way.  No --check-git:  before the Phase 6 deletion that
# flag always lists files.
node scripts/check-post-reboot-node.mjs --json > "$CAPTURE/post-reboot-verdict.json"
# Every inventory table row that mentions the job or its wrapper, in any cell.
# The producer judges the rows whose first cell names one of them, and lists
# the others as notices.
grep -E '^\|.*(app\.botfleet\.server|botfleet-server-start\.sh)' \
  /Users/jay/apps/MAC-LOCAL-PROCESSES.md > "$CAPTURE/inventory-rows.md"
# The instant of this capture, in UTC.  The producer judges the rows' retirement
# dates against it and records it as the receipt's instant, so take it here,
# right after the two files above, and pass it on.  The producer has no default
# for it:  the moment the producer runs is not the moment of the capture.
CAPTURED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
```

Expected: a verdict whose `platform` is `darwin`, whose `launchDomain` is the owner's own (`gui/501` or the like, never `gui/0`) with `observed` set to `true`, whose `launchProbes` list carries no skipped probe, and whose `ok` is `true`; and one captured row for each table that names the job or its wrapper, plus any other row that mentions them.

Then emit the receipt, with the packet's bundle request and a provenance record in the same directory:

```bash
node scripts/emit-process-inventory-receipt.mjs --capture "$CAPTURE" \
  --request "$CAPTURE/request.json" \
  --verdict "$CAPTURE/post-reboot-verdict.json" \
  --inventory-rows "$CAPTURE/inventory-rows.md" \
  --provenance-record "$CAPTURE/provenance.txt" \
  --provenance-source "$PROVENANCE_HTTPS_URL" --provenance-by "$RUNNER" \
  --provenance-at "$CAPTURED_AT"
```

The output carries a `receipts` object with the receipt's `path` and `sha256`.  Merge it into the `receipts` object of the same `request.json`:  the evidence collector reads only a receipt the request names by path and hash, and a packet whose request does not name it is blocked with `process-inventory: missing-receipt`.  When no receipt was written, the object is empty and there is nothing to merge.

Expected: exit 0, four checks with exit code 0 (`processes`, `launchd`, `listeners`, `inventory-updated`), and `process-inventory.receipt.json` in the capture directory.  Exit 1 means a check failed and the output names it: when the harness is still present no receipt is written, and when only the inventory rows fail the receipt is written with a failing code that the bundle refuses.  Exit 2 means nothing could be judged at all: the verdict was taken off the Mac, as root, or where the owner's launchd domain did not exist, or one of the cited files is a link or is readable by anyone but the owner.  The output's `notices` fail nothing: they name, by line number, the captured rows that mention the harness outside their first cell, and those rows are read and brought up to date by hand.  `docs/verification/native-final-evidence.md` says what the producer reads and what it cannot establish.

```bash
# On the server.
systemctl is-active botfleet-server.service
curl -sf -m 5 http://127.0.0.1:8799/health | jq -c .
```

Expected: `active`, and the health object.

```bash
# From a client, the app still works.
curl -sf -m 10 --config - "$BF_TAILNET_URL/health" <<EOF | jq -c .
header = "x-botfleet-gate-token: $BF_GATE_TOKEN"
EOF
```

Expected: the health object.

Then the functional set, once each: a bot answers a Zulip message, a routine fires on schedule, a GitHub webhook is received and acted on, a Linear round-trip completes, and a paired phone receives a push.

## Rollback

The rollback restores the old writer; it does not roll back code.

```bash
# On the Mac.  Restore the retired job's own files first:  Step 5 removed the
# installed plist and the wrapper, and a bootstrap without them fails with a
# file-not-found error.
# The restore comes from the backup Step 5 took before the removal,  and not from
# the tracked repository copies,  because the installed pair and the tracked pair
# are not the same files.
BACKUP="$(cat ~/apps/_retired/bf-2514-harness-latest)"
[ -d "$BACKUP" ] || { echo "FAIL: no retired-harness backup at $BACKUP"; exit 1; }
cp "$BACKUP/app.botfleet.server.plist" ~/Library/LaunchAgents/app.botfleet.server.plist
cp "$BACKUP/botfleet-server-start.sh" ~/apps/botfleet-server-start.sh
chmod +x ~/apps/botfleet-server-start.sh
ls -l ~/Library/LaunchAgents/app.botfleet.server.plist ~/apps/botfleet-server-start.sh

launchctl enable gui/$(id -u)/app.botfleet.server
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/app.botfleet.server.plist
launchctl kickstart -k gui/$(id -u)/app.botfleet.server
curl -sf -m 5 http://127.0.0.1:8799/health | jq -c .
```

Expected: the health object with the Mac's pid.  The restore has to come **before** the enable and the bootstrap,  and it has to come from the backup Step 5 took rather than from the tracked repository copies (`scripts/launchd/app.botfleet.server.plist` and `scripts/botfleet-server-start.sh`),  because the installed pair and the tracked pair are not the same files.  The `ls -l` line is the proof that both files are back in place before the bootstrap runs.

Two things have to be true before the Mac's harness resumes writing, or the double-write returns with a new name.

1.  The server must stop the surfaces the Mac is about to take back.  Re-disable `6d74f498` on the server, and any webhook endpoint enabled on both.
2.  The Mac's Zulip bridge needs a vault it does not have.  `GET /api/infisical/status` on the Mac answers `configured: false`, `enabled: false`, `source: "none"`, `vaultCount: 0`, so every scoped read is refused before a request is made and the Mac's Zulip bots stay disabled after a rollback.  Restoring the Mac's Zulip subscription means turning its Infisical configuration on and giving it a credential that can read the AI Fleet Coordinator `prod` `/zulip` folder, which is a change to a live harness's configuration and therefore its own approval.  A rollback that leaves the Mac's Zulip disabled and the server's enabled is a valid, honest rollback: the server stays the writer for Zulip, and the Mac is a local worker again.  The LaunchAgent's environment carries `HOME`, `PATH` and `BOTFLEET_SERVER_ROOT` and nothing else, so the Mac's Zulip bots stay disabled after a rollback.  Restoring the Mac's Zulip subscription means giving the LaunchAgent an Infisical project id and token, which is a change to a live launch agent's environment and therefore its own approval.  A rollback that leaves the Mac's Zulip disabled and the server's enabled is a valid, honest rollback: the server stays the writer for Zulip, and the Mac is a local worker again.

The Mac's store was never migrated by this cutover, so restoring the writer needs no data restore.  If a separate archive or re-import was performed, restore it the way BF-2515's Step 1 describes, before the harness is booted.

## Evidence To Record

When the cutover runs, the following belong in the BF-2514 issue, and BF-2515's `soak-24h-no-node` and `control-disposition` evidence depend on them.

-  The Step 0 baseline output from both hosts.
-  The Step 2 `comm` output showing no id enabled on both hosts.
-  The Step 4 `soak-24h-server-writer`: the dates, the inbound-message count, and the single daily run of the shared routine.
-  The decommission evidence bundle does not take that soak from an issue comment.  Its `server-writer-soak` receipt is made of logged coverage segments, and each segment's required fields (the interval, a hashed log, the selected writer host, the controller id and epoch, the Mac harness recorded as loaded but unused, the six surface outcomes, a nonzero inbound-message count and the shared routine run counts) are the `serverWriterSegment` schema in `scripts/decommission-evidence-bundle.mjs`.  [The final evidence bundle](verification/native-final-evidence.md#observation-intervals) says how they are checked.  This runbook does not define how those logs are captured, and no script on main produces them.
-  The Step 3 output showing the Mac app reaching the server's pid.
-  The Step 5 output showing `Could not find service "app.botfleet.server"` and an empty listener list.
-  The path of the backup directory Step 5 wrote, and the two files inside it.
-  The date of the Apple Note refresh and the inventory rows updated.
-  The Step 6 capture: the saved post-reboot verdict, the captured inventory rows, and the `process-inventory.receipt.json` the producer wrote from them.

## What This Runbook Does Not Cover

-  The native app's own composition, which is MC's lane.
-  The Node-removal validation and the decommission commit, which are BF-2515 (AG).
-  The Linux source closure, which is BF-2544 with `docs/native-rewrite-linux-source-retention.md`.
-  The epoch fence between a controller and its workers, which is the design in `docs/plans/2026-10-29-native-server-mode.md`.  Until it lands, the discovery method in the contract — exactly one of the two launch paths may be live — is the only answer a reader has.
