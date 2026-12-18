# Placement And Ownership Evidence

Refs BF-2559, BF-2596, BF-2544, BF-2514 and BF-2515.  In the current topology, Linux owns its bot turns and the native Mac and iPhone connect as clients.  This Mac remains independently usable for Mac-local work.  Use the five checks below when building the placement receipt for a selected candidate.

## Active Checks

| Assertion | Required Evidence | `handRun` Record |
| --- | --- | --- |
| `headroom-enforced-server` | In a disposable harness, show job-specific kernel limits, a local OOM event, harness survival, the job's memory-limit classification, and applied limits in the resource API.  Record CPU throttling and the values read back from the job cgroup. | Required |
| `mount-loss-root-fallback` | In a disposable unit, show startup refusal without the mount, success with the fixture mount, and refusal after its removal.  Record the root-device, inode and write-isolation checks. | Required |
| `other-apps-unchanged` | Measure a neighboring service before, during and after disposable load.  Verify the latency limit, throttle and OOM counters, harness survival and cleanup. | Required |
| `inventory-recorded` | Attach separate Mac and server inventories under `inventory.mac` and `inventory.server`.  Record each measurement window, source revision, capacity, and baseline and peak demand. | Inventory paths only |
| `server-first-mac-asleep-iphone` | On a named physical iPhone build paired directly with the authorized Linux companion bridge, submit a server-owned turn while the Mac is asleep.  Verify Linux dispatch and direct Linux APNs delivery to the phone. | Required |

The [placement checker](../../scripts/check-placement-evidence.mjs) requires five explicit `true` assertions, four `handRun` records and both inventory artifacts.  The `handRun` field records who performed the work, when it ran and where to find the log.  Under the Dec 8, 2026 ruling, agents run the approved isolated server checks and record their own evidence.  A physical-phone run uses the separately authorized device and route.  See [Headroom And Storage Evidence](headroom.md) and [iOS Companion Sync Acceptance](ios-companion-sync-acceptance.md).

## Recorded Evidence

- The private BF-2559 receipt recorded inventory and mount-loss evidence.  The inventories covered 358 Mac and 361 server samples.  A later server observation captured 181 of 181 samples for both observed units and yielded `host-inventory.json` and `host-inventory.md`.  Review the private artifacts and their provenance before citing them for another candidate. [BF-2559 evidence receipt](https://linear.app/simple-with-us/issue/BF-2559/native-rewrite-optional-server-first-mode-and-configurable-per-host#comment-f972b052-a955-4dd9-be00-5e6748b7b704)
- BF-2804 recorded kernel caps, a cgroup-local OOM kill, and survival of the disposable supervisor.  Job classification through the ordinary harness and production job enforcement remain unverified.  The stricter neighbor run missed its latency limit, so `other-apps-unchanged` remains unconfirmed.  Keep both the earlier and stricter run results. [BF-2804](https://github.com/Simple-With-Us/BotFleet/pull/2446)
- Physical iPhone dispatch and Linux APNs delivery while the Mac sleeps remain unverified.  The committed [evidence template](placement-evidence.json) starts with false assertions and empty artifact references for each new run.

## Separate Native Acceptance

The Mac-asleep iPhone check exercises a Linux-owned turn and direct Linux APNs.  Capture the iPhone build, pairing, dispatch and push receipt together.  A signed Mac Server First window has its own check for a turn against an enrolled server and continued access to This Mac.  A Mac-origin approval has its own physical Lock Screen check for an exact pending request on the original Mac pairing, including when a dual-pair relay signs the push on Linux.  Record separately which host owned the turn and which host sent the push. [Signed Native Route Acceptance](signed-native-route-acceptance.md)

## Preparing And Checking The Packet

1. For a final candidate packet, record the 40-character source SHA, 12-digit shared build number, 64-character signed artifact SHA-256, host roles and placement mode.  Keep any prior retained artifact and the rollback probe's result with their own provenance. [Native Final Evidence Bundle](native-final-evidence.md)
2. Copy the evidence template into the private packet.  For each operational check, capture the commands, relevant before and after state, counts and outcome.  Enter `at` in the owner's clock such as `2026-10-30 3:15 PM`, `by` for the runner and `log` for the evidence path.  Set an assertion true after reviewing its complete result.
3. Store both inventory artifacts and the logs referenced by the four records beside the manifest or in its child directories.  Use relative paths to readable single-link files.  The checker refuses path escapes and symbolic or hard links, and verifies that the opened file still matches the listed inode.  Keep the packet and its parent directories under the reviewer's control.  Redact the evidence before packaging and hashing it.

```sh
node scripts/check-placement-evidence.mjs /absolute/run/placement-evidence.json
```

Exit 0 confirms the five assertions and required references are present and readable.  Exit 1 lists unmet checks and references.  Exit 2 reports invalid input, such as unknown fields, string values in place of booleans or malformed records.  The reviewer still evaluates the logs, artifact provenance and candidate binding before a human asserts `placement-evidence` in the decommission state.  Production activation, numeric defaults and other live changes require their own authorization.

## Source Fixtures

Use temporary stores and free loopback ports for source tests.  Keep fixtures away from the production listener and user data.  Existing contract tests cover stable private host IDs, persisted controller and worker IDs, historical rows and matching Swift and TypeScript decoding.  Preserve each host's private `host-id` with its store during update and rollback.

```sh
pnpm exec vitest run server/host-id.test.ts shared/placement.test.ts server/jobs/registry.test.ts shared/jobs.test.ts
node --test scripts/placement-evidence.node-test.mjs scripts/decommission-gates.node-test.mjs
swift test --package-path ios --filter JobsTests
```

## Historical Guidance

The Nov 22, 2026 T9 scope described connecting a Mac Node worker to the controller, activating SQLite placement authority, and requiring the old recipe set and owner-attended server runs.  The Nov 26 topology ruling and BF-2514 retired the Mac Node harness.  The Dec 1 and Dec 8 guidance preserves twelve old assertion keys as optional fields for historical packets and uses the five active checks above.  The Linux storage guard remains part of server operation, while `inventory-recorded` is the current checker key.  Fixture work and live placement activation remain separately scoped. [Historical T9 scope](../plans/2026-11-22-placement-t9-activation-scope.md)
