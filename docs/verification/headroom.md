# Headroom And Storage Evidence

Refs BF-2559, BF-2596 and BF-2544.  Four of the five [active placement checks](placement.md#active-checks) cover headroom, storage, neighbor impact and inventory.  This guide describes the resource evidence to capture before reviewing a numeric default.

BF-2598 adds the harness's read-only `GET /api/host/resources` report and its injected enforcement/probe tests; see [Host Resource Report Rollout](../rollouts/2026-10-30-host-resources.md).  It does not assert any complete placement recipe or authorize a live host measurement.

BF-2600 and BF-2601 provide the [Linux storage scaffold](../rollouts/2026-10-30-linux-storage-scaffold.md) and [bounded inventory collector](host-inventory.md), with isolated device/inode, rendering and measurement fixtures.  Volume pinning, temporary paths, journal use and log rotation still need the authorized live recipe, and the collector needs authorization for each host measurement.  These source changes set no budgets and change none of the assertions below.

## Active Resource Checks

| Key | Fixture And Action | Required Result |
| --- | --- | --- |
| `headroom-enforced-server` | In a disposable Linux harness with systemd and cgroup v2, run children past per-job `memory.max` and measure throttling under `cpu.max`. | `memory.events oom_kill` increases inside the job cgroup, the harness survives, the job reports a memory limit and the resource API agrees with cgroup read-back. |
| `mount-loss-root-fallback` | In a disposable unit, check rendered mount requirements, root-device fallback refusal, mount loss and exhausted inodes. | Startup refusal names the missing mount or root device.  Runtime jobs park with "Server storage offline" on mount loss and refuse admission on inode exhaustion.  Record the write-isolation outcomes. |
| `other-apps-unchanged` | Authorized throwaway server service, separate root and saturating job; neighboring HTTP health every second for ten minutes; sample CPU throttling and OOM counters before/during/after. | Neighbor p95 stays within its measured baseline; logs show counter deltas and harness survival.  CI simulation is insufficient. |
| `inventory-recorded` | Authorized read-only inventory on Mac and server, capacity plus other-app baseline and peak demand; attach both artifacts before committing defaults. | Both host outputs carry measurement window, units, source commit and owner-clock run time; Mac output includes OrbStack's reservation and Local VM inside it; numeric defaults remain unset until reviewed. |

## Inventory Before Numbers

Use the [inventory collector](host-inventory.md) on each authorized host.  Capture cores, RAM, swap, volume size, free bytes, inodes, I/O and data-volume mount identity beside root-disk free.  Record the sampling window, ordinary demand, other services' baseline and the seven-day resource-watch peak.  The Mac artifact must record existing OrbStack CPU/RAM reservations and that the Local VM uses the same reservation.

Run only after Jay authorizes the read-only inventory on both hosts.  Attach outputs to BF-2559 and record their paths under `inventory.server` and `inventory.mac` in the run's placement evidence.  The checker requires both paths even before a new default is proposed.  A later numeric default or drop-in must cite that inventory and the owner's resulting choice; no inventory run changes settings.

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

The job wrapper starts a disposable process and its child with a 96 MiB cap, zero swap, eight tasks and a quota of 10% of one core.  Both the worker and supervisor check the kernel limits before the exercise.  Require CPU throttling, a local memory limit event, one attributable child kill, a surviving outside supervisor and collection of the unit.  Exit 42 belongs to the fixture.  Verify that the registry records a memory-limit kill with SIGKILL and that reopening the scratch registry preserves the reason.  The supervisor checks the waiting child’s identity and kernel exit status against fresh counters for that dedicated unit.  Ordinary jobs that share the service cgroup have no per-job attribution.  Keep `productionJobEnforcementVerified` false.

The neighbor run creates separate health and load units.  It samples its own loopback HTTP endpoint once a second during a 60-second baseline, ten minutes of capped CPU pressure and 30 seconds of recovery.  Inspect `neighbor/neighbor-impact.json` for every sample, throttle increments in all ten minutes, OOM counts, both p95 comparisons and confirmed cleanup.  A missed deadline, degraded p95, incomplete run or unconfirmed cleanup fails the check.  Retain unsuccessful runs.  These measurements describe the isolated neighbor only.

## Placement Acceptance

For `headroom-enforced-server`, exercise the reviewed resource apply path and per-job cgroups in a disposable harness.  Record one local OOM event, survival of the harness, the job's memory-limit reason and resource API read-back matching that job's cgroup.  An aggregate cap can kill the harness and cannot establish per-job isolation.

For `mount-loss-root-fallback`, create a throwaway unit from the template with a throwaway root-disk directory.  No mount: start is refused; bind mount: start succeeds; unmount: start is refused again.  From the running test unit attempt writes to `/var/lib`, `/home/jay`, `/dev/shm` and `/tmp`, capturing every outcome.  Never use the live unit.  Remove the throwaway unit, mount and fixture files after capturing evidence.

For `other-apps-unchanged`, preserve the neighboring endpoint description, baseline and per-second distribution, along with `cpu.stat throttled_usec` and `memory.events oom_kill` deltas.  Record which service was measured and how the disposable load was scoped.  The fixture does not test production neighbors or authorize a change to the live service.

## Enforcement Labels And Completion

Read actual mechanisms, never claim enforcement from a desired setting.  `kernelCap` means read-back from a working kernel mechanism; `stopWhenOver` means an active watcher; `gateOnly` means checked at admission; `priorityOnly` means full CPU speed remains allowed; `unsupported` and `notApplied` must name the reason.  Saved and applied values stay separate.  Docker work outside the unit's cgroup and absent disk quotas must remain explicit gaps.

Run `node scripts/check-placement-evidence.mjs /absolute/run/placement-evidence.json` as described in [Placement And Ownership Evidence](placement.md).  Record `at`, `by` and `log` for the three operational resource checks and attach both inventory artifacts for `inventory-recorded`.

## Historical Mac Worker Checks

The original [Native Server Mode plan](../plans/2026-10-29-native-server-mode.md) included `mac-high-cpu-accepted`, `settings-saved-vs-applied` and `headroom-enforced-mac`.  Those three keys became optional historical fields with the Dec 1, 2026 retirement of the Mac Node recipes.  The original Mac watchdog exercise recorded process-group signals, resident memory and whether neighboring jobs kept running.  Its CPU label was `priorityOnly` and its memory label depended on an active `stopWhenOver` watcher.
