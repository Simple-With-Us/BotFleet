# Placement And Ownership Evidence

Refs BF-2559, BF-2596, BF-2544, BF-2514 and BF-2515.  The source design is [Native Server Mode](../plans/2026-10-29-native-server-mode.md).  This foundation adds contracts and local identity; Server First routing, queues, leases and the mode picker are later slices.  No recipe below is asserted by the foundation alone.

## Contract Check Available Now

From an owned lane:

```sh
pnpm exec vitest run server/host-id.test.ts shared/placement.test.ts server/jobs/registry.test.ts shared/jobs.test.ts
node --test scripts/placement-evidence.node-test.mjs scripts/decommission-gates.node-test.mjs
swift test --package-path ios --filter JobsTests
```

Expected: passing tests, one stable private `host-id` across concurrent first starts and restarts, both ids recorded before each local spawn, and old jobs decoding with absent placement metadata.  The same `ios/Tests/CompanionCoreTests/Fixtures/jobs-placement.json` bytes pass through the persisted TypeScript schema and snapshots and Swift's SSE decoder.  `queued`, `dispatching` and `worker-unreachable` stay active; legacy local process recovery cannot settle a remote placement record.  A Mac run is required for the Swift command when Swift is unavailable on the working host.

Host identity is `<data dir>/host-id`, mode 0600, `mac:<uuid>` or `server:<uuid>`.  Existing invalid or unreadable identity fails startup rather than minting a replacement.  Preserve this file with the data directory during update and rollback; do not copy one running host's identity to another host.  Old job records remain unchanged until saved and do not acquire invented historical ownership.

## Fixture Rules

Use temporary data directories, free ports, `BOTFLEET_DISABLE_CONTAINER_RUNTIME=1`, fake spawn counters, injected resource probes and an injectable disconnected link.  Never use port 8799 or user data.  Two-host recipes run two isolated harness processes with a controller and worker; a nonce-writing job proves execution counts.  Capture commands, source commit, output and artifact paths with every run.  The cases below are acceptance requirements for later slices, not executable behavior shipped by this contract change.

## Placement Recipes

| Key | Fixture And Action | Required Result |
| --- | --- | --- |
| `fresh-mac-only-install` | Empty Mac store, one harness, no server or vault; complete a nonce-writing job and inspect the native settings model. | `localOnly`, local controller and worker ids, "Running on this Mac", no requests off loopback; both server modes disabled with "Add a server to use this mode." |
| `server-first-placement` | Two harnesses in `serverFirst`; submit automatic, Mac-pinned and `xcodebuild` jobs. | Automatic runs on the server with "preferred server"; pinned runs on Mac with "pinned to this Mac"; `xcodebuild` runs on Mac with "needs xcodebuild"; only the controller has job records. |
| `server-saturation-overflow` | Server reports swap 99 percent or free disk 100 MB; overflow is on. | One Mac start with "server at its memory budget"; zero server starts. |
| `both-hosts-pressure-queue` | Both probes refuse; enqueue several jobs for one bot, then clear one probe. | Both host reasons are shown while queued; oldest starts first; each job has exactly one nonce. |
| `disconnect-no-duplicate` | Cut a running Mac worker's link; finish while disconnected; reconnect and replay the dispatch and report; also lose the dispatch acknowledgement. | Controller shows `worker-unreachable` within the configured window; report spool applies once; same lease acknowledgement is idempotent; a different lease for the same job is refused; one spawn and nonce throughout. |
| `mode-change-fence` | Attempt `serverFirst` with one local active job; finish it and retry; send dispatch and report from a pre-switch worker at epoch N. | First switch refuses with "Finish or stop 1 job running on this Mac first"; successful switch writes N+1 on both hosts; stale messages receive current controller and N+1; zero stale spawns. |
| `forced-takeover-and-return` | Disconnect a `serverFirst` controller with a running job and held routine; explicitly take over on Mac and choose Drop for the held run; reconnect. | Mac writes N+1, `localOnly` and reconciliation flag; server demotes, refuses new admission and reports its old job; post-cut work is visibly identified; flag clears; no rerun of job or dropped routine. |
| `rollback-keeps-epoch` | After takeover and release at N+1, restart older code with the same data; then test below-minimum protocol version and a restored epoch-N data backup. | Same data retains N+1; old protocol fails before acting; restored data converges to N+1 on heartbeat; stale queues spawn nothing on either host. |
| `connect-and-revert-clean` | Complete two local jobs, add and test a server, complete a server-first job, cleanly return to `localOnly`, remove the server. | Old records and logs unchanged; N+1 on Mac; server released; swap/disk gates still refuse correctly; no address outside Settings or requests off loopback. |
| `server-first-mac-asleep-iphone` | Direct iOS-to-server connection via `botfleet-companion-bridge.service` (Tailscale Serve `:8800`) while the Mac is asleep; submit a turn from iOS and verify server dispatch + direct APNs push delivery. | The Linux server dispatches the turn and delivers direct server-side APNs push via `botfleet-companion-bridge.service` without routing through the Mac.  (Updated Dec 8, 2026: `botfleet-companion-bridge.service` now runs live on the Linux server with APNs key material loaded and Tailscale Serve `:8800` published.) |

The Mac-asleep iPhone profile is a separate recipe, not a variant of the awake server-first one.  With `botfleet-companion-bridge.service` live on the Linux server and holding APNs push credentials, iOS connects directly to the server over Tailscale without depending on an awake Mac.  A receipt from `server-first-placement` never stands in for it, and the Mac-only startup never stands in for it either:  the two startup profiles are captured separately, and neither one is proof of the other.

## Retired Recipes And Owner Rulings (Dec 1 & Dec 8, 2026)

The topology ruling of Nov 26 puts the server first with the native Mac app and iOS as clients, and BF-2514 retired the Mac's Node harness.  The Mac therefore does not become a worker for the server, and the recipes that need a Node harness on a Mac are retired with that ruling.

**The retired recipes** are the twelve no seat has run:  `fresh-mac-only-install`, `server-first-placement`, `server-saturation-overflow`, `both-hosts-pressure-queue`, `disconnect-no-duplicate`, `mode-change-fence`, `forced-takeover-and-return`, `settings-saved-vs-applied`, `headroom-enforced-mac`, `rollback-keeps-epoch`, `connect-and-revert-clean` and `mac-high-cpu-accepted`.  Each of them starts a Node harness on the Mac and that harness no longer exists;  nine of them start a second one on the server as well, and `fresh-mac-only-install` starts only the Mac's.

**Autonomous verification replaces owner hand runs (Dec 8, 2026 ruling):** Jay directed that zero manual owner hand runs are required — agents execute the remaining active server verification recipes (`storage-guard-ok`, `mount-loss-root-fallback`, `headroom-enforced-server`, `other-apps-unchanged`, and `server-first-mac-asleep-iphone`) autonomously in isolated throwaway units/stores without asking the owner to run commands by hand.  `scripts/check-placement-evidence.mjs` aligns its required keys to those five active recipes while keeping the twelve retired keys schema-valid optional booleans for historical packets.

BF-2559 closes on what shipped: the Mac-only default, the server's storage guard and the two inventories.  Mac-only work stays with the native app's own engine, and the Mac window reaches the server's bots as a client (BF-2721), not as a worker.

The seven remaining keys are specified in [Headroom Evidence](headroom.md).  Together these are the plan's seventeen recipes; none may be replaced by a successful typecheck or a review decision.

## Candidate Packet Before Hand Runs

1. Pin the candidate before any hand run:  the 40-character source SHA, the 12-digit shared build number and the 64-character signed artifact SHA-256, the three values `scripts/check-decommission-gates.mjs` takes on its command line.  Record the prior retained build and the `scripts/placement-rollback-probe.mjs` result as separate records, because the probe's own fixture evidence is a generated-fixture pass and never a shipped-artifact pass, as [Placement Rollback Bridge Source Fixture](../plans/2026-11-03-placement-rollback-bridge.md) records.
2. Record the distinct Mac and server host identities, their roles and the placement mode, the other values a bundle pins beside the candidate.  The server host inventory already ran on Nov 17 and Nov 18, 2026 and its two artifacts are on that host in a private report directory;  the Mac collection has not run and is assigned to a Mac seat.  The run's evidence state needs both an `inventory.server` path and an `inventory.mac` path, and the checker requires both before any numeric default is proposed.  Use isolated stores and ports for source fixtures;  never use a real store as a fixture.
3. For each selected recipe, capture the exact commands and the expected refusal or success, the relevant before and after state, the counts where the recipe requires them and the runner's timestamp.  Mark a blocked or unrun recipe false, even when a related source test is green.  Where a recipe needs the native mode captions and the applied state, read them on the actual Mac candidate:  the caption strings live in `ios/Sources/CompanionCore/PlacementModeAvailability.swift`, which no installed view wires yet, so that inspection needs a Mac seat's build and not a source read.
4. Save the redacted artifacts in the private packet and bind them to that candidate in [Native Final Evidence Bundle](native-final-evidence.md).  Review the packet before asserting a gate.  T5 and T6b fixture results, the T7 Swift acknowledgement and an emitted receipt are separate from T9 permission to activate, which stays with the owner;  see [Placement T9 Activation Scope](../plans/2026-11-22-placement-t9-activation-scope.md).

## Recording And Checking Evidence

Start from [placement-evidence.json](placement-evidence.json), whose assertions intentionally remain false.  Copy it into a run's evidence directory and copy the inventory/log artifacts into that same bundle or its child directories.  Record only relative child paths; absolute paths, escapes, symbolic links and hard links are refused.  Set a key true only after its complete recipe passes.  Hand runs require `at` in America/Chicago written as `2026-10-30 3:15 PM`, `by` naming the runner, and `log` naming the captured output.  Machine timestamps within raw logs may remain machine timestamps.

```sh
node scripts/check-placement-evidence.mjs /absolute/run/placement-evidence.json
```

Expected while unfinished: exit 1 with `Placement evidence is BLOCKED` and each unasserted key.  Unknown keys, truthy strings or malformed records produce exit 2.  The checker requires all seventeen true assertions, both inventory artifact paths and every hand-run record; every supplied artifact must be a readable, single-link file contained in this bundle, with the opened handle checked against the current listed inode.  Containment limits file-read authority and makes the bundle portable; it does not prove that a copied file is relevant or that a recipe passed, so the reviewer must still inspect the output and approval for each recipe.

Only after that review may a human assert `placement-evidence` in the decommission state.  The decommission state builder defaults it to false, even when every Linear issue is Done.  Recipes 11, 12 and 13 require Jay's recipe-specific go-ahead on the server with Jay present.  The foundation does not grant that approval, run inventory, choose numeric defaults, install anything or change a live host.

Run the checker on a reviewer-controlled bundle whose parent directories are not concurrently writable by an adversary.  Path and opened-inode rechecks detect observed replacements but do not pin the directory tree or create an operating-system sandbox against arbitrary concurrent parent renames.  The explicitly configured application data directory likewise follows the existing ownership fence's canonicalization rules; file validation does not replace that directory's ownership boundary.
