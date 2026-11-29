# Verifying BotFleet

Every claim of "it works" points at a recipe that proves it in an isolated fixture.  This document catalogs the verification recipes and their evidence.  Never verify against live user data.

## Launch

Start a fixture in the repository. The packaged server comes with its own runtime dependencies:

```sh
pnpm typecheck && pnpm test
```

Run the complete suite to verify the build is healthy. For targeted recipes, run individual test files or the smoke scripts.

## Drive

Verification uses these isolated fixtures:

- [Chat UI](chat-ui.md) — driven headlessly through the real renderer
- [Routines and webhooks](routines.md) — scheduled task execution and webhook delivery
- [Approvals and the permission broker](approvals.md) — access control and approval workflows
- [Auto mode guards](auto-mode-guards.md) — the commands and file writes that stop for a person even in auto mode
- [iOS companion pairing and stream resume](ios-companion.md) — device pairing and message stream recovery
- [Packaged server smoke test](packaged-server.md) — server start-up and module resolution
- [Model fallback on quota chips](quota-fallback.md) — provider failover when quota is exhausted
- [Mac updater transaction](mac-updater.md) — signed update delivery and application
- [Independent server controls](server-controls.md) — native menu bar controls, startup policy and protected VM shutdown
- [Native Lifecycle Controls](native-lifecycle-controls.md) — Start Server, the startup policy and the Local VM controls in BotFleetMac's own Settings
- [Placement and ownership](placement.md) — shared job contract, local identity and seventeen required multi-host acceptance recipes
- [Host headroom](headroom.md) — inventory, honest enforcement, pressure, storage isolation and authorized server fixture evidence
- [Native host package smoke](native-host-package.md) — the real packager, the real archive and the packaged executable's own identity
- [Staged candidate smoke test](staged-candidate-smoke.md) — the pre-activation probe that runs a candidate before anything live is touched
- [Connector grants](connector-grants.md) — per-bot third-party tool authorization
- [Saved data faults](saved-data.md) — unreadable bots, rooms, routines and settings files are set aside, never deleted
- [Bot On/Off switch](bot-off.md) — an Off bot starts nothing new and finishes a running turn
- [Named tunnel loopback Host](named-tunnel-loopback-host.md) — proves the Access tunnel reaches the harness with loopback Host and documents the mutation gate (BF-2129)
- [Optional secret store fixture](optional-secret-store-fixture.md) — the fake-credential fixture and readback for the optional secret store: primary selection, independent read and write references, and mode isolation (BF-2622)
- [Claude advisor model](claude-advisor.md) — the advisor flag on a turn, and the CLI that cannot run one
- [Control disposition](control-disposition.md) — the receipt that lets Electron retire: the ruling and the landed controls measured against a commit, and the owner's Muster attestation
- [Other conversations in the Mac window](mac-conversations.md) — a bot's other conversations listed and read in BotFleetMac without moving its active one
- [The Mac menu bar](mac-menu-bar.md) — what each BotFleetMac menu has, the File and Help items the Electron app had, and how to check them

### Test Fixtures

Many recipes are codified as unit tests or integration tests:

- **Chat UI:** See `src/` for component tests and accessibility verification.
- **Routines:** `server/routines.test.ts` covers execution and scheduling.
- **Approvals:** `server/delegations.test.ts` covers approval chains.
- **iOS:** `ios/BotFleetTests/` contains Xcode UI and integration tests.
- **Packaged server:** `scripts/smoke-packaged-server.mjs` proves the built server starts without repo node_modules.
- **Quota fallback:** `server/turn-tools.test.ts` exercises provider failover.
- **Mac updater:** `scripts/mac-update-transaction.node-test.mjs` simulates signed update delivery.
- **Release-store provenance:** `scripts/release-provenance.node-test.mjs` proves a release tree against its commit's git objects.  See [Release-Store Provenance](mac-updater.md#release-store-provenance-pr-1539) for the recipe, the opt-in install qualification and the Mac checklist nobody has run yet.
- **Staged candidate smoke:** `smokeStagedServer` boots a real signed bundle; see [staged-candidate-smoke.md](staged-candidate-smoke.md) for the recipe that runs it against the installed app.
- **Connector grants:** `server/mcp-server.test.ts` and integration fixtures verify tool authorization per bot.
- **Saved data faults:** `server/store-quarantine.test.ts`, `server/routines-quarantine.test.ts`, `server/config-salvage.test.ts` and `server/data-faults-boot.test.ts` cover each store and the real server; `tests/e2e/data-fault-banner.spec.ts` covers the bar.
- **Control disposition:** `scripts/emit-control-disposition-receipt.node-test.mjs` proves the check against temporary repositories and the emitter's refusals; see [control-disposition.md](control-disposition.md) for the recipe.

## Evidence

Every recipe records:

1. **The command:** Exact commands to reproduce the test
2. **Expected output:** What a passing run looks like
3. **Logs:** Server logs and test output paths
4. **Screenshots or snapshots:** For UI verification

Keep all evidence with the test run so a reviewer can spot-check any claim.

## Cleanup

After a test completes, temporary data directories are removed. Server logs remain at the printed path.  Interrupt long-running fixtures with Ctrl-C; the launcher stops its child before cleanup.

## Container Runtimes Are Off In Fixtures

A throwaway HOME does not isolate docker, podman, Apple `container` or OrbStack.  They talk to one machine-wide daemon, and the Local VM container name follows the OS username, so a fixture that turns the Local VM on can create, replace or remove the owner's real `botfleet-computer-<user>` container.

Every fixture therefore runs with `BOTFLEET_DISABLE_CONTAINER_RUNTIME=1` (`server/container-runtime-guard.ts`).  The default Local VM runner, the BYO-VPS Docker-over-SSH runner and the MCP stdio bridge refuse any runtime command before they spawn it, and runtime detection reports no runtime with a clear problem string.  `spawnDetached`, `server/testing/setup.ts` and the smoke scripts apply it for you.  A suite that must exercise a fake `docker` puts the script in a directory of its own and names that directory in `BOTFLEET_CONTAINER_RUNTIME_FIXTURE_DIR`; with the switch on, a runtime then runs only from that directory, by absolute path, so a PATH lookup can never reach the real binary.  `server/local-vm-runtime-guard.test.ts` boots a harness with trap runtimes on PATH and fails if one ever runs.

## What This Proves And What It Does Not

Each recipe proves a specific user workflow in isolation—never against live data, never in the running app on port 8799, never with the user's real bots or threads.

**Not proven** by this document alone: End-to-end flows across multiple clients, device pairing outside a simulator, settings sync across mobile platforms, and features gated behind feature flags or beta availability.  Use the relevant smoke test and state that limitation.

For UI changes affecting Settings, sidebar, the VM modal, the built-in browser panel, or updater UI, verify through code review and the CI renderer suite (`pnpm test:ci-scope`).  Live screenshots are not required in the PR body.

## Running Verification Before Landing

Before pushing a branch or creating a PR:

```sh
pnpm typecheck
pnpm test
cd ios && swift test
```

If iOS files changed, also run:

```sh
xcodebuild -scheme BotFleet -destination 'platform=iOS Simulator,name=iPhone 15' test
```

The hosted CI suite runs the complete gate plus optional smoke tests.  Documentation-only changes skip typecheck and tests via the fast path in `.github/workflows/ci.yml`.
