# BotFleet Avatar Framework

This is the map of every avatar shape the product can show, how the pieces
connect, and what TV-Face taught us about designing the next avatar.  It is
the entry point for engineers and designers; the authoring and packaging
docs are the deep dives.

## Crop shapes (what a bot can pick)

Defined in `shared/bot-avatar.ts` as `BOT_AVATAR_CROPS`:

| Crop | What draws | Color row | Expression source |
|------|------------|-----------|-------------------|
| **mascot** | Cursor/blob SVG (`CursorAvatar`) | yes (full body gradient) | situation-driven `BotState` (`src/lib/mascot.ts`) — no manual picker |
| **tvface** | One-file WebP packs + multi-GIF fallback | yes (shell recolor: bezel vs cyan glyphs) | same `BotState` / activity-face table |
| **animated** | Uploaded one-file GIF/WebP with embedded AVAT manifest (`AnimatedFileAvatar`) | `recolorable: shell` when upload carries a manifest | manifest `states` keys vs bot state |
| **circle / rounded / square** | Uploaded static image | `recolorable: none` | none (still) |

Groups never get mascot / tvface / animated (`GROUP_AVATAR_CROPS`).

## Three delivery formats (pick one for a new avatar)

1. **One-file animated WebP + AVAT chunk (preferred for new art)**  
   Spec: `docs/AVATAR-AUTHORING.md`.  
   Build: `scripts/avatar-build.ts` (or expand helpers under `scripts/tv-face-*.py`).  
   Delivery: **256×256**, under **2 MB**, enter/hold/return ranges, `"*"` wildcard.  
   Web player: `AnimatedFileAvatar` (upload) or TV-Face `TVFaceAvatar` (shipped packs).  
   Native player: `AnimatedWebPAvatar` + `AvatarManifest` (ImageIO).

2. **Shipped named skin packs (TV-Face family)**  
   Registry: web `src/components/tv-face/packs.ts`, native  
   `ios/Sources/CompanionCore/TVFaceOneFilePacks.swift`.  
   Public files: `public/tv-face/packs/tvface-*.webp`.  
   Hosts: paired companion base, else GitHub raw.  
   Conversion notes: `docs/TVFACE-ONE-FILE-CONVERSION.md`.

3. **Legacy multi-GIF tree (TV-Face only, shrinking)**  
   Spec leftovers: `docs/AVATAR-PACKAGING-GUIDELINES.md` § multi-GIF.  
   Still used for `fleet` / `routine` / `screen` / `git` / `webhook` until those
   states ship inside one-file packs (`MULTI_GIF_ONLY_STATES` / `multiGifOnly`).  
   iOS: multi-GIF CDN stills keep the exact situation.  
   Mac: situation PNG still first, then idle color shell, then SF Symbol  
   (`situationStillURL`) — never the 480×480 GIF tree in the sidebar.

## Situation-driven expressions (no picker)

TV-Face and mascot expressions are **not** owner-picked faces.  They follow
bot situation:

- Web: `stateForBot` + speech + role tiers in `src/lib/mascot.ts`
- Native activity: `ActivityFace` / `MascotState` (BF-2802: live tool names
  like git / fleet / shell)
- Upload path: `mascotExpression` cleared when switching to tvface/mascot

That is why designing a second avatar means **mapping BotState → art**, not
building a face picker UI.

## Recolorable modes

`recolorable` on the bot: `none` | `shell` | `full` (`shared/bot-avatar.ts`).

- TV-Face shells: **shell** (bezel follows Color; cyan glyphs stay authored).
- One-file upload with AVAT: defaults to **shell** on upload.
- Plain image: **none**.

## Platform surface (where faces appear)

| Surface | Mascot | TV-Face one-file | Animated upload | Notes |
|---------|--------|------------------|-----------------|-------|
| Web chat / sidebar | yes | yes | yes | `BotAvatar` routes by crop |
| iPhone chat / profile | yes | yes | yes | `BotAvatarView` / `TVFaceAvatar` |
| BotFleetMac sidebar / header / settings | yes | yes | image crops | Mac: stills for multiGifOnly, no multi-GIF tree |
| Live Activity / Island / widgets | stills | stills / cache | — | Codex presentation lane; smaller art + readable text |

## TV-Face as the worked example (what a second avatar must copy)

TV-Face is the first complete option next to the evolving code.  A new avatar
should ship with the same **contract**, not necessarily the same art style.

### Contract checklist (pass/fail)

1. **One delivery file** per skin (or per avatar) under 2 MB at 256×256.  
2. **AVAT manifest** inside the file: `formatVersion`, frame size/count/delay,
   `restingFrame`, `states` with at least `"*"` hold, plus named states you care
   about (`working`, `speaking`, `thinking`, …).  
3. **Transparent background** (composites on light/dark UI).  
4. **Situation mapping** to existing `BotState` names — do not invent a parallel
   state machine.  
5. **Color policy**: document shell vs full vs none; if shell, which pixels
   recolor.  
6. **Fallback ladder** documented: pack miss → still → symbol/mascot.  
7. **Platform players**: web + iOS + Mac either share the one-file player or
   deliberately document a reduced Mac path (still only).  
8. **Tests**: unit (registry / manifest), layout harness (if DEBUG preview),
   optional visual matrix.  
9. **Authoring recipe** one page in `docs/` or an expansion of this file.  
10. **No expression picker** unless product explicitly reopens that surface.

### What TV-Face still leaves to multi-GIF / stills

These states are **not** in the expanded one-file plan yet:

`fleet`, `routine`, `screen`, `git`, `webhook`

Until they are embedded, iOS keeps multi-GIF/stills; Mac uses FleetLink
situation PNGs then idle shell.  Activity-face can *name* `git` while Mac
pixels stay a still or idle pack — that limitation is intentional and
documented in `docs/TVFACE-ONE-FILE-CONVERSION.md`.

## How to design avatar #2 (practical path)

1. Read **this file**, then `docs/AVATAR-AUTHORING.md`.  
2. Ignore multi-GIF packaging for new art unless you must match TV-Face legacy.  
3. Draw source frames (any size); build scales to 256.  
4. Write `avatar.json` with `"*"` + the states you animate.  
5. Run `scripts/avatar-build.ts <frames> --manifest avatar.json --out face.webp --lossy`.  
6. Prove AVAT extract (native tests use fixtures under
   `ios/Tests/CompanionCoreTests/Fixtures/`).  
7. Wire either:
   - **upload path**: user sets crop `animated`, attachment carries AVAT →
     `AnimatedFileAvatar` / native equivalent; or  
   - **shipped family**: new registry next to `tv-face/packs` + crop name.  
8. Add a DEBUG preview harness row (see `TVFacePreviewHarness`) with at least
   one one-file cell and one fallback cell.  
9. Document recolorable mode and Color behavior in the PR.  
10. Do not claim cross-platform pixel parity for states that only one platform
    animates.

## File map (start here)

| Concern | Path |
|---------|------|
| Crop / recolorable / upload rules | `shared/bot-avatar.ts` |
| Web routing | `src/components/Avatar.tsx` |
| One-file web player | `src/components/avatar-file/AnimatedFileAvatar.tsx` |
| TV-Face web | `src/components/tv-face/*` |
| TV-Face packs registry | `src/components/tv-face/packs.ts` |
| Manifest schema | `shared/avatar-manifest.ts` |
| Build tool | `scripts/avatar-build.ts` |
| Native one-file player | `ios/Shared/AnimatedWebPAvatar.swift` |
| Native pack registry | `ios/Sources/CompanionCore/TVFaceOneFilePacks.swift` |
| Native manifest | `ios/Sources/CompanionCore/AvatarManifest.swift` |
| Mac face | `ios/MacApp/MacTVFaceAvatar.swift`, `MacBotAvatar.swift` |
| iOS face | `ios/App/TVFaceAvatar.swift`, `BotAvatarView.swift` |
| Activity / tool face names | `ios/Sources/CompanionCore/ActivityFace.swift`, `ios/App/MascotState.swift` |
| Situation states | `src/lib/mascot.ts` |
| Profile UI | `src/components/BotProfileAvatarCard.tsx` |
| iOS preview capture | `scripts/ios-tvface-screenshot.sh`, `ios/App/TVFacePreviewHarness.swift` |

## Related docs

- `docs/AVATAR-AUTHORING.md` — one-file formula  
- `docs/AVATAR-PACKAGING-GUIDELINES.md` — legacy multi-GIF + upload zip shape  
- `docs/TVFACE-ONE-FILE-CONVERSION.md` — TV-Face conversion + platform notes  
- `docs/tv-face-color-skins.md` — color shell art  
- `docs/AVATAR-SECOND-AVATAR-CHECKLIST.md` — short pass/fail for a new design
