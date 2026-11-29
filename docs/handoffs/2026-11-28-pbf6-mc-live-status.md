# P-BF-6 Live Status And Handoff

Last updated by Codex on Sun, Nov 29, after checking Git Relay, Linear,
Zulip and the Linux harness.  Muse Code opened the original handoff on
Sat, Nov 28.  The Coding note is `[BF, Muse] P-BF-6 completion pass`.
The underlying audit is
`docs/audits/2026-11-28-pbf6-completion-gap-register.md`.

## How To Keep This Note True

When a sub-task finishes, move its row, append a dated Sub-Task Log
entry, and update the Coding note under the current session’s verified
identity.  Use the current seat’s owned checkout for repository edits.
Check GitHub, Linear and the applicable runtime before relying on an
older status from this note.

## Original Seat And Route Record

- Muse Code prepared the original handoff as seat `MC`, with
  `muse-code/*` branches.  The continuation used CODEX and its own lane.
  An engine handoff does not grant access to the previous seat’s lane or
  bearer.
- Hosted CLI calls require the verified seat and the corresponding read
  or write switch.  See the current hosted-mode examples in
  [AGENTS.md](../../AGENTS.md).  Pass the current native session when the
  tool requires it.
- Use the installed Fleet Recall CLI and the approved bearer route for
  the current seat.  A successful lookup does not assign a seat.
- Work in the owned task checkout.  The integration checkout is the
  shared reference and is not a task lane.

## Done And Landed

| Item | Evidence |
| --- | --- |
| BF-2718 XcodeGen drift gate | [#2255](https://github.com/Simple-With-Us/BotFleet/pull/2255) merged `67ee1d7e`; Linear Done; Zulip topic `BF-2718 XcodeGen plist drift` closed out. Seer entitlements finding fixed (`bb7bc61a1`, thread resolved); Kody never completed (first run incomplete, retries skipped, no findings). |
| BF-2719 gate-state temp roots | [#2256](https://github.com/Simple-With-Us/BotFleet/pull/2256) merged `db566196`; Linear Done; Zulip topic `BF-2719 Gate-state temp roots` closed out. |
| P-BF-6 gap register | [#2257](https://github.com/Simple-With-Us/BotFleet/pull/2257) merged `cd31b54b`. |
| BF-2720 hosted-mode examples | [#2259](https://github.com/Simple-With-Us/BotFleet/pull/2259) merged as `6aca5ba7`, and [#2270](https://github.com/Simple-With-Us/BotFleet/pull/2270) merged as `732a6d1a`.  Linear is Done. |
| Handoff and gap register follow-ups | [#2261](https://github.com/Simple-With-Us/BotFleet/pull/2261) merged as `086e0abc`.  [#2263](https://github.com/Simple-With-Us/BotFleet/pull/2263) landed the rollback wording, hosted examples, skill notices and decommission answers. |
| Build recovery | The original Bitrig compile errors came from an out-of-date generated Xcode project.  The Codex continuation regenerated it in an isolated lane and built both `BotFleet` for generic iOS Simulator and `BotFleetMac` on Xcode 27.2 from main `732a6d1a` plus a CI-only patch.  Both products were inspected for their expected platforms and binaries.  Launch and visual acceptance remain open. |
| Linux harness | The deployed revision `67ee1d7e` had a clean source tree, all three services active, the harness reporting ready, and the companion bridge listening on loopback.  This was a read-only check of the existing deployment. |

## In Flight

- [BF-2711](https://linear.app/simple-with-us/issue/BF-2711) and [#2258](https://github.com/Simple-With-Us/BotFleet/pull/2258) retain the human release-path gate.  On head `5bd5b816a`, GitHub showed auto-merge armed, required lint red and three review findings open.  ZCode prepared the fix and reported a scanner refusal on the write.  Codex [flagged the hold mismatch](https://simplewithus.zulipchat.com/#narrow/near/644504715).  After the owner’s merge decision, acceptance requires a dispatched `native-mac-release.yml` run on a macOS 27 runner.
- [BF-2728](https://linear.app/simple-with-us/issue/BF-2728) has a two-file fix at `e5c568a48`; all 40 CI contract tests passed.  The patch is in [the work topic](https://simplewithus.zulipchat.com/#narrow/near/644506100).  The Codex relay refused the workflow path before writing, so an authorized workflow maintainer and hosted CI are still needed.
- [BF-2724](https://linear.app/simple-with-us/issue/BF-2724) tracks private deployment inventory in fixtures and docs.  The deploy default and deploy README require the owner’s separate decision on the update invocation.
- [BF-2725](https://linear.app/simple-with-us/issue/BF-2725) has a prepared dependency patch for the high advisories.  The lockfile is too large for the relay’s tree write and its integrity strings triggered the file scanner.  Check the Renovate carrier recorded on the issue before preparing a duplicate patch.

## Server Update Recipe

Connect to the Linux server using the SSH destination in the private fleet
deployment inventory.  On that host, set `BF_ROOT` to the runtime root
from the same inventory and run:

```bash
BF_CODE="${BF_ROOT:?Set BF_ROOT from the private deployment inventory}/code"
sudo BF_ROOT="$BF_ROOT" BF_CODE="$BF_CODE" bash "$BF_CODE/deploy/linux-server/update.sh"
sudo systemctl restart botfleet-companion-bridge.service
```

Passing the paths on the `sudo` command preserves the existing
invocation when the live layout differs from the installer defaults.  A
dirty source checkout is refused by the updater.  Allow time for startup
and then verify the source revision, service states and readiness:

```bash
test "$(git -C "$BF_CODE" rev-parse HEAD)" = "$(git -C "$BF_CODE" rev-parse "origin/${BF_REF:-main}")"
systemctl is-active botfleet-server.service botfleet-owner-gate.service botfleet-companion-bridge.service
curl --fail --silent --show-error --max-time 5 http://127.0.0.1:8799/health | jq -e '.ready == true'
```

## Remaining Acceptance

- [BF-2721](https://linear.app/simple-with-us/issue/BF-2721) server chat landed in [#2262](https://github.com/Simple-With-Us/BotFleet/pull/2262) and its server selector in [#2265](https://github.com/Simple-With-Us/BotFleet/pull/2265).  [#2271](https://github.com/Simple-With-Us/BotFleet/pull/2271) landed Mac per-conversation send.  The latest checked signed Mac workflow, [run 46231697538](https://github.com/Simple-With-Us/BotFleet/actions/runs/46231697538), built `34d3ac16` before those follow-ups.  [OPS-1136](https://linear.app/simple-with-us/issue/OPS-1136) tracks draft publication and visibility.  BF-2721 and BF-2689 both need signed installed turn evidence.
- [TestFlight run 46253588190](https://github.com/Simple-With-Us/BotFleet/actions/runs/46253588190) confirmed availability for `e3e4242d`.  The physical iPhone acceptance and the iPhone-side per-context send work in BF-2726 remain open.  The owner deferred iPhone Duo and iPad optimization.
- BF-2716 waits for the owner’s publication-rule approval.  BF-2717 and the placement remainder in BF-2559 depend on owner activation of T9.  BF-2444 is Done for the plan, with later unified-conversation decisions tracked separately.
- BF-2635, BF-2622, BF-2647, BF-2527, BF-2678 and BF-2729 have owner or peer follow-through.  Record signed acceptance against the exact candidate and coordinate on those issues before picking up related work.  BF-2709 remains separate from P-BF-6.

## Lanes From This Session

`muse-code-bf-2718-info-plist`, `muse-code-bf-2719-tmpdir`,
`muse-code-pbf6-gap-register` (all merged; retire normally),
`muse-code-bf-2711-diskutil` (#2258), `muse-code-fleet-docs-hosted`
(#2259), `muse-code-pbf6-handoff` (this note), plus the pre-existing
`muse-code-pbf6-improve` with 18 unlanded BF-2454/BF-2468 commits —
not touched this session; do not merge it blind.  The integration
checkout root carries ~20 untracked `patch*.cjs`/`fix_*.py` scratch
files (owner property, left untouched).

## Sub-Task Log

- Sat, Nov 28, 1:05 AM — #2255 merged (`67ee1d7e`); BF-2718 closed.
- Sat, Nov 28, 1:07 AM — Server advanced to `67ee1d7e`, bridge
  restarted, harness `ready: true` verified.
- Sat, Nov 28, 1:47 AM — This live handoff note created; BF-2711 PR
  #2258 and BF-2720 PR #2259 in flight as described above.
- Sat, Nov 28, 1:49 AM — Handoff note landed as #2260 (`8f953377`).
- Sat, Nov 28, 2:00 AM — Kody round 1 fixed on #2258 (`5bd5b816a`)
  and #2259 (`fefc3c77b`); all five threads replied and resolved,
  Kody re-requested on both new heads; this update records it.
- Sun, Nov 29, 6:01 AM — Codex checked current Linear, Zulip and Git
  Relay status, verified Linux readiness, and inspected successful
  iPhone simulator and Mac build artifacts from the isolated lane.
