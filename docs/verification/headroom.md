# Headroom And Storage Evidence

Refs BF-2559, BF-2596 and BF-2544.  These are the seven resource recipes from [Native Server Mode](../plans/2026-10-29-native-server-mode.md), paired with the nine [placement recipes](placement.md).  They define required results for later slices; this foundation provides neither resource routing nor enforced budgets.  No numeric defaults are selected here.

BF-2598 adds the harness's read-only `GET /api/host/resources` report and its injected enforcement/probe tests; see [Host Resource Report Rollout](../rollouts/2026-10-30-host-resources.md).  It does not assert any complete placement recipe or authorize a live host measurement.

BF-2600 and BF-2601 provide the [Linux storage scaffold](../rollouts/2026-10-30-linux-storage-scaffold.md) and [bounded inventory collector](host-inventory.md), with isolated device/inode, rendering and measurement fixtures.  Volume pinning, temporary paths, journal use and log rotation still need the authorized live recipe, and the collector needs authorization for each host measurement.  These source changes set no budgets and change none of the assertions below.

## Required Recipes

| Key | Fixture And Action | Required Result |
| --- | --- | --- |
| `mac-high-cpu-accepted` | In `serverFirst`, server refuses on memory; Mac load is four times cores, swap is 50 percent and reserved CPU equals detected cores.  Then set Mac swap to 98 percent with low load, also in `localOnly`. | High CPU still admits on Mac; no refusal path mentions load; unsafe swap queues with "Mac: swap 98%" in both modes.  Mac hand run: three `yes > /dev/null` jobs continue while a reserved-RAM memory hog stops with "stopped: memory budget". |
| `settings-saved-vs-applied` | Stub failed apply; save a reservation at/above detected capacity; test unset and negative values with Swift models and server config tests. | Failed apply retains prior applied state with "Not applied: <reason>"; no-capacity setting is accepted with a waiting explanation; unset shows "Not set" and built-in gates; negative is refused without changing applied state. |
| `headroom-enforced-mac` | Inject aggregate resident-memory samples above budget for a job tree; also run the Mac hand recipe. | Newest over-budget group receives SIGTERM then SIGKILL after grace; `killed`, `killedBy: limit`, "Over the RAM budget (<n> GB of <budget>)"; `stopWhenOver` badge, never `kernelCap`. |
| `headroom-enforced-server` | Linux fixture with systemd/cgroup v2; fork children past per-job `memory.max`; spin past `cpu.max`; then perform the authorized server hand run described below. | `memory.events oom_kill` increments inside the job cgroup, harness survives and job says "memory limit"; CPU throttling is measured.  Runtime API reports cgroup read-back, not saved configuration. |
| `mount-loss-root-fallback` | Check rendered unit mount requirements and no drop-in without configured limits; start with root-device data; inject mount loss and zero inodes; perform the authorized throwaway-unit hand run. | Missing mount prevents start with named cause; root-device check refuses; runtime jobs park with "Server storage offline"; zero inodes refuses with "short on inodes"; write attempts are recorded. |
| `other-apps-unchanged` | Authorized throwaway server service, separate root and saturating job; neighboring HTTP health every second for ten minutes; sample CPU throttling and OOM counters before/during/after. | Neighbor p95 stays within its measured baseline; logs show counter deltas and harness survival.  CI simulation is insufficient. |
| `inventory-recorded` | Authorized read-only inventory on Mac and server, capacity plus other-app baseline and peak demand; attach both artifacts before committing defaults. | Both host outputs carry measurement window, units, source commit and owner-clock run time; Mac output includes OrbStack's reservation and Local VM inside it; numeric defaults remain unset until reviewed. |

## Inventory Before Numbers

The inventory collector is slice 4, after the resources route.  Its absence in the foundation is not permission to substitute guessed capacity.  Once that collector lands, use its documented invocation on each authorized host and capture cores, RAM, swap, volume size, free bytes, inodes, I/O and data-volume mount identity beside root-disk free.  Capture ordinary demand, other services' baseline and the seven-day resource-watch peak, with the chosen sampling window recorded.  The Mac artifact must record existing OrbStack CPU/RAM reservations and that the Local VM uses the same reservation.

Run only after Jay authorizes the read-only inventory on both hosts.  Attach outputs to BF-2559 and record their paths under `inventory.server` and `inventory.mac` in the run's placement evidence.  The checker requires both paths even before a new default is proposed.  A later numeric default or drop-in must cite that inventory and the owner's resulting choice; no inventory run changes settings.

## Mac Hand Runs

Run isolated job processes and temporary data on a Mac with the relevant watchdog slice installed in the fixture.  Record `mac-high-cpu-accepted` and `headroom-enforced-mac` separately, with commands, resident-memory samples, signals, grace interval, final status and the other jobs continuing.  The Mac CPU row remains `priorityOnly`; it never gains a load cutoff.  A memory sampler earns `stopWhenOver` only while active, and never proves a kernel memory cap.

## Isolated Server Measurements

The [December 8 decision](placement.md) allows autonomous verification in disposable units and stores.  Keep the live controller, mounts, service settings and other applications untouched.  The measurements below use an unprivileged Linux user manager with cgroup v2, Node 24, Python 3 and a private scratch directory.  Run the unit tests in ordinary development.  The two explicit field exercises stay outside CI.

```sh
node --test scripts/verify-job-headroom.node-test.mjs scripts/verify-neighbor-impact.node-test.mjs
```

Set `evidence` to a new directory on the approved scratch volume.  Keep its output private.  Run from a clean checkout and keep the commit, commands, exit codes and original receipts together.

```sh
umask 077
mkdir -m 700 -- "${evidence:?set the private run directory first}" &&
git rev-parse HEAD > "$evidence/source" &&
node scripts/verify-job-headroom.mjs --exercise-isolated-job > "$evidence/job.json" &&
node scripts/verify-neighbor-impact.mjs --run "$evidence/neighbor"
```

The job wrapper starts a disposable process and its child with a 96 MiB cap, zero swap, eight tasks and a quota of 10% of one core.  Both the worker and supervisor check the kernel limits before the exercise.  Require CPU throttling, a local memory limit event, one attributable child kill, a surviving outside supervisor and collection of the unit.  Exit 42 belongs to the fixture.  The ordinary job registry and resource API still need separate evidence of the stop reason and applied per-job limits.  Keep `productionJobEnforcementVerified` false.

The neighbor run creates separate health and load units.  It samples its own loopback HTTP endpoint once a second during a 60-second baseline, ten minutes of capped CPU pressure and 30 seconds of recovery.  Inspect `neighbor/neighbor-impact.json` for every sample, throttle increments in all ten minutes, OOM counts, both p95 comparisons and confirmed cleanup.  A missed deadline, degraded p95, incomplete run or unconfirmed cleanup fails the check.  Retain unsuccessful runs.  These measurements describe the isolated neighbor only.

## Placement Acceptance

For `headroom-enforced-server`, exercise the reviewed resource apply path and per-job cgroups in a disposable harness.  Record one local OOM event, survival of the harness, the job's memory-limit reason and resource API read-back matching that job's cgroup.  An aggregate cap can kill the harness and cannot establish per-job isolation.

For `mount-loss-root-fallback`, create a throwaway unit from the template with a throwaway root-disk directory.  No mount: start is refused; bind mount: start succeeds; unmount: start is refused again.  From the running test unit attempt writes to `/var/lib`, `/home/jay`, `/dev/shm` and `/tmp`, capturing every outcome.  Never use the live unit.  Remove the throwaway unit, mount and fixture files after capturing evidence.

For `other-apps-unchanged`, preserve the neighboring endpoint description, baseline and per-second distribution, along with `cpu.stat throttled_usec` and `memory.events oom_kill` deltas.  Record which service was measured and how the disposable load was scoped.  The fixture does not test production neighbors or authorize a change to the live service.

## Enforcement Labels And Completion

Read actual mechanisms, never claim enforcement from a desired setting.  `kernelCap` means read-back from a working kernel mechanism; `stopWhenOver` means an active watcher; `gateOnly` means checked at admission; `priorityOnly` means full CPU speed remains allowed; `unsupported` and `notApplied` must name the reason.  Saved and applied values stay separate.  Docker work outside the unit's cgroup and absent disk quotas must remain explicit gaps.

Run `node scripts/check-placement-evidence.mjs /absolute/run/placement-evidence.json` as described in [Placement And Ownership Evidence](placement.md).  All hand-run assertions and live measurements remain unasserted until these complete results exist.
