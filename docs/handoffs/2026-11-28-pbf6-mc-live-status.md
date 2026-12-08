# P-BF-6 Live Status And Handoff (Seat MC)

Last updated: Mon, Dec 7, 8:47 PM, by MC (Muse in Bitrig, Operator
session XX, session `01a2535d-c1e7-73d3-916c-4aa39e2832a1`).  Main at
verification: `092382c11` ("Update non-major dependencies (#2359)").
Mirror: Apple Note `[BF, Muse] P-BF-6 completion pass` (Coding folder,
`p13006`).  The durable audit behind this note is
`docs/audits/2026-11-28-pbf6-completion-gap-register.md` on main; its
November 28 statuses are partly stale, as recorded below.

## How To Keep This Note True

Update this file every time a sub-task finishes, in the same commit or
the next one: move its row, append one Sub-Task Log line with the
owner-clock time, push this lane's branch, and refresh the Apple Note
with `AGENT_SESSION=<your session id> /Users/jay/apps/apple-notes-coding.sh --update "[BF, Muse] P-BF-6 completion pass" "<body>"`.  A model taking
over mid-stream should be able to continue from this file plus the
linked PRs alone; if a fact here and a live system disagree, believe
the live system and fix this file first.

Rename the Bitrig conversation to this session's verified Operator
letters (`XX: …` form) at the first available action: list the project
conversations, find the `is_caller` row, and rename it if it still
carries a predecessor's prefix.  A continued conversation inherits the
previous seat's letters, so never trust the inherited title.

## Identity And Routes (Verified 2026-12-07 As MC)

- Seat is `MC` (Muse; branches `muse-code/*`; PR header `[MC]`).
  GUI/Bitrig shells start with `AGENT_SEAT` empty: prefix every fleet
  CLI call with `AGENT_SEAT=MC` or it fails closed.
- Linear (hosted): `simple-board whoami`; list `--team BF --status <one>`;
  writes need `SIMPLE_BOARD_REMOTE_WRITES=1`; `claim <id> --by MC` with
  one `--session`; `file --app botfleet` (without `--app` it lands in OPS).
  A held claim answers `claim_held`: file a child issue for the remaining
  slice instead of taking the other seat's claim.
- Zulip (hosted): `SIMPLE_CHAT_REMOTE_WRITES=1 simple-chat post --topic "<ID> <subject>" - < body`
  (stdin body; `--quiet`/`--no-tag`/`--body-file` rejected in hosted mode,
  so start the body with 👀 plus the plain header `[MC  📁 BF]`).
- Git: `simple-git publish` lands files on a branch through the relay and
  carried a workflow-file change for this seat on 2026-12-07; a first
  `simple-git push` can refuse at branch creation, after which publish
  plus a fast-forward push works.  `gr_open_pr` refused when
  `origin_session_claim`/`origin_letter_claim` were supplied and
  succeeded without them; do not retry the claims on a refusal.
- Recall: `AGENT_SEAT=MC /Users/jay/.local/bin/recall "<q>" --limit 5`
  after passing the exact query through `gitleaks stdin` (no `-q` flag;
  this build rejects it).
- Lanes only: never edit `/Users/jay/Code/BotFleet` (integration tree).
  Create lanes with `AGENT_SEAT=MC ~/apps/lane new BotFleet <slug>`.

## Done And Landed

| Item | Evidence |
| --- | --- |
| BF-2718 XcodeGen drift gate | [#2255](https://github.com/Simple-With-Us/BotFleet/pull/2255) merged; Linear Done. |
| BF-2719 gate-state temp roots | [#2256](https://github.com/Simple-With-Us/BotFleet/pull/2256) merged; Linear Done. |
| P-BF-6 gap register | [#2257](https://github.com/Simple-With-Us/BotFleet/pull/2257) merged. |
| BF-2711 diskutil image | [#2258](https://github.com/Simple-With-Us/BotFleet/pull/2258) merged (`01388b748`).  Final acceptance remains a dispatched native release run on a current macOS runner. |
| BF-2720 hosted-mode docs | [#2259](https://github.com/Simple-With-Us/BotFleet/pull/2259) and [#2270](https://github.com/Simple-With-Us/BotFleet/pull/2270) merged. |
| MC parity sweep (quota-stopped lane) | Recovered by CODEX as BF-2749: [#2317](https://github.com/Simple-With-Us/BotFleet/pull/2317) merged `77f9fe705`, Linear Done, deployed to the Linux server.  The dirty `muse-code-pbf6-parity-sweep` lane is fully superseded (8 of 10 files byte-identical to main, 2 deliberate review variants); drop it, do not re-apply. |
| Native parity slices since Nov 28 | BF-2746 series ([#2335](https://github.com/Simple-With-Us/BotFleet/pull/2335), [#2336](https://github.com/Simple-With-Us/BotFleet/pull/2336), [#2341](https://github.com/Simple-With-Us/BotFleet/pull/2341), [#2342](https://github.com/Simple-With-Us/BotFleet/pull/2342)), BF-2745 Server First placement [#2347](https://github.com/Simple-With-Us/BotFleet/pull/2347), BF-2764 Room Stop [#2353](https://github.com/Simple-With-Us/BotFleet/pull/2353), companion sends [#2355](https://github.com/Simple-With-Us/BotFleet/pull/2355), BF-2748 [#2326](https://github.com/Simple-With-Us/BotFleet/pull/2326), BF-2762 [#2345](https://github.com/Simple-With-Us/BotFleet/pull/2345). |
| BF-2744 local dSYM half | [#2301](https://github.com/Simple-With-Us/BotFleet/pull/2301) merged: `scripts/mac-package.sh` uploads archive dSYMs.  The CI half is BF-2767 below. |

## In Flight (Verified 2026-12-07)

1. **MC: BF-2767 / [#2360](https://github.com/Simple-With-Us/BotFleet/pull/2360)**
   uploads Mac dSYMs from `native-mac-release.yml` (the BF-2744 half
   DUET left blocked; BF-2744's claim is still held, so this is a child
   issue).  Head `7f5fbd2ba5` carries the review fixes: token folded
   into the `native-mac-sentry` Infisical consumer under the native
   release read token, helper requires caller-configured org/project.
   Auto-merge is armed; on merge, close BF-2767 and comment BF-2744.
2. **CODEX open PRs (help only via their threads):**
   [#2321](https://github.com/Simple-With-Us/BotFleet/pull/2321) and
   [#2354](https://github.com/Simple-With-Us/BotFleet/pull/2354) ready,
   [#2338](https://github.com/Simple-With-Us/BotFleet/pull/2338),
   [#2343](https://github.com/Simple-With-Us/BotFleet/pull/2343) and
   [#2350](https://github.com/Simple-With-Us/BotFleet/pull/2350) draft,
   all BF-2740/BF-2745/BF-2746.  The local
   `codex-bf-2740-mac-preset-questions` lane is mid-merge against a
   further-advanced remote head; its owner reconciles it.
3. **CODEX local-only risk:** `codex-bf-2736-mac-usability`
   (`codex/bf-2746-iphone-native-chat`, `98ee5962c`) holds 25 unpushed
   commits (94 files) that overlap the landed BF-2746 slices.  Only its
   owner can split what is still missing from what main already has.
4. **BF-2766** (CODEX): branch `codex/bf-2766-ios-transcript-links` is
   pushed (`54992d36a`) and tree-identical to its lane, but has no open
   PR as of this verification.

## What P-BF-6 Still Needs (Not MC's To Duplicate)

Owner-gated: publish the current native release draft (OPS-1136), then
BF-2689 signed-build acceptance (imported bots, real This Mac turn,
clean-profile first bot); BF-2716 (release publish input); BF-2717
recipes only if the owner activates T9; BF-2444's four product
questions before unified Slices 1–2.  Placement evidence still reads
all-false (`docs/verification/placement-evidence.json`), so the
decommission gates stay open even though placement code advanced.
Claimed by other seats, help via their topics only: BF-2689, BF-2635,
BF-2559, BF-2622, BF-2647, BF-2527, BF-2678.  BF-2709's remaining
replay families need real transcript fixtures per engine; do not
fabricate them.  iPhone Duo and iPad optimization stay deferred by
owner instruction; scope is iPhone + Mac.

Small unclaimed follow-ups an MC session can take next: answer the two
Phase 6 bookkeeping questions in the gap register (ruleset required
checks, the unimported `harness` dependency); re-verify the
Dependabot/Renovate state after [#2359](https://github.com/Simple-With-Us/BotFleet/pull/2359);
prepare the Mac host-inventory ask so the owner's yes is the only
missing step.

## Server Update

Use the linux-server update recipe in `deploy/linux-server/` (see git
history of this file for the exact November commands and the private
operations inventory for hosts and paths).  Verify after updating:
checkout equals `origin/main`, all units active, loopback health ready.

## Lanes

Retire when convenient (all landed): the November `muse-code-bf-2711-*`,
`muse-code-bf-2718-*`, `muse-code-bf-2719-*`, `muse-code-fleet-docs-*`,
`muse-code-pbf6-gap-register`, `muse-code-pbf6-handoff{,-2}` lanes and
the superseded dirty `muse-code-pbf6-parity-sweep`.  Active MC lanes:
`muse-code-bf-2744-ci-dsym` (#2360) and `muse-code-pbf6-handoff-refresh`
(this note).  Codex lanes BF-2748/BF-2749/BF-2762/BF-2764 are landed and
retire with their owner.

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
- Mon, Dec 7, 8:47 PM — MC XX resumed from the Codex KK handoff:
  renamed the Bitrig conversation to `XX:`, verified main
  `092382c11`, five open Codex PRs, and every MC/Codex lane above;
  filed and claimed BF-2767 and opened #2360 for the BF-2744 CI half.
