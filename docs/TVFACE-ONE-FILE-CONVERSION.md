# TV-Face One-File Conversion


Product map for all avatar shapes: [`docs/AVATAR-FRAMEWORK.md`](./AVATAR-FRAMEWORK.md).
Checklist for designing avatar #2: [`docs/AVATAR-SECOND-AVATAR-CHECKLIST.md`](./AVATAR-SECOND-AVATAR-CHECKLIST.md).
Target:  256×256 animated WebP with an embedded manifest.  Keep the shipped glossy TV head and cyan neon visor glyphs (red glyphs on green).  The head stays still on a transparent background.  Do not redesign.

## Status

The one-file player is wired.  `TVFaceAvatar` loads a pack from `public/tv-face/packs/` through `AnimatedFileAvatar` when `tvFaceOneFilePackUrl(color, state)` returns a URL.  Colors without a pack still use the multi-GIF skin tree.

## Packs On Main

| File | Role |
|---|---|
| `tvface-default.webp` | Orange / default expanded: `*`, working, speaking, listening, tools, computer, memory (enter/hold/return where art ships) under 2 MB |
| `tvface-thinking.webp` | Orange denser pack used only for pure `thinking` |
| `tvface-blue.webp` … `tvface-black.webp` | Expanded color shells (`*`, thinking, working, speaking, listening, tools, computer, memory) under 2 MB |

Orange and `default` share `tvface-default.webp`.  Pure `thinking` on orange prefers `tvface-thinking.webp`.  Working / tools / computer / memory / listening on orange use the expanded default pack.  Other colors use their expanded color pack for idle/working/speaking and for the thinking-class expanded states (thinking, listening, tools, computer, memory).  Fleet, routine, screen, git, and webhook states remain multi-GIF-only on every color.


## Demos Already On Main

`tests/fixtures/avatar/`:

- `tvface-working-demo.webp`
- `tvface-three-part-demo.webp`
- `tvface-speaking-demo.webp`

## Building Color Packs From The Default Pack

1. Extract frames:  `magick public/tv-face/packs/tvface-default.webp -coalesce -scene 0 frames/f%03d.png`
2. Recolor shell pixels (same masks as `scripts/tv-face-build-color-skins.py`).
3. Encode with `img2webp -loop 0 -d 83 -lossless … -o raw.webp`
4. Embed the AVAT manifest (same frame ranges as default; `name` = `tvface-<color>`).

Multi-GIF color skins under `public/tv-face/skins/{color}/` remain for desktop bundles and as a fallback when a one-file pack is not registered in `SHIPPED_ONE_FILE_PACKS`.


## Size budget (BF-2627)

Every shipped pack under `public/tv-face/packs/` must stay under 2 MB.  Packs that were slightly over were re-encoded lossy at 256×256 (quality ~70) with the same frame count and AVAT ranges re-embedded.  Expanding to the full TVFACE_MANIFEST expression set still requires a Mac seat running `scripts/avatar-build.ts` against the multi-GIF art.


## Expanded default (BF-2627)

The default pack now embeds thinking / working / speaking / listening / tools / computer / memory ranges.  Build recipe: `python3 scripts/tv-face-expand-onefile-packs.py --skin public/tv-face/skins/default --out public/tv-face/packs/tvface-default.webp`.  Color shells still need a Mac recolor pass from the expanded frames.

## Native iOS and Mac (BF-2627)

CompanionCore owns the wire shape:

- `AvatarManifest.swift` — AVAT parse + `planSteps` (mirrors `shared/avatar-manifest.ts`)
- `TVFaceOneFilePacks.swift` — color / state → pack basename (mirrors `src/components/tv-face/packs.ts`)

Shared UI:

- `ios/Shared/AnimatedWebPAvatar.swift` — ImageIO frame player for iOS + macOS

iOS `TVFaceAvatar` prefers one-file packs (default host: GitHub raw of `public/tv-face/packs/`), then multi-GIF FleetLink, then `BotMascot`.

BotFleetMac sidebar shows `MacTVFaceAvatar` when `bot.avatarCrop == .tvface`.  `project.yml` includes `Shared` on the Mac target.

Tests: `ios/Tests/CompanionCoreTests/AvatarManifestTests.swift` (manifest extract + pack registry).  Full Xcode / Simulator verification is a Mac-seat step.

### Native integration map (rewrite)

| Surface | Behavior |
|---|---|
| iOS `BotAvatarView` | TV-Face crop → one-file packs |
| iOS chat live reply | Animated working/speaking face while streaming |
| iOS Agent Profile | Existing crop picker (mascot / tvface / shapes) |
| Mac sidebar row | `MacBotAvatar` (TV-Face or SF Symbol) |
| Mac conversation header | Live `MacBotAvatar` for the active bot |
| Mac bot settings | Crop picker + TV-Face preview; saves `avatarCrop` |
| Widgets | Shared AVAT player excluded (stays on BotMascot) |

### Pack failure fallback (BF-2627 follow-up)

- iOS `TVFaceAvatar` sets `oneFileFailed` via `AnimatedWebPAvatar.onFailure` and
  starts the multi-GIF player (then BotMascot).
- BotFleetMac `MacTVFaceAvatar` uses the same `onFailure` path and falls back to
  the situation SF Symbol so sidebar/header never go blank offline or on 404.

Mac-seat Simulator / BotFleetMac visual acceptance was requested on Work-In-Progress
(Echo, ZCode, MM, Claude, Jet, Wise).  Jet reported CI-only; no seat reported a
local visual PASS as of Dec 2026.  Re-request visual when packaging a TestFlight.

### Pack failure identity (Jet review on #2424)

Failures are tracked **per resolved pack URL**, not as one view-wide latch:

- Mac `MacTVFaceAvatar` keeps `failedURLs` and walks companion → GitHub raw,
  state pack → idle shell → default pack.  A 404 on idle no longer suppresses a
  different busy URL.
- iOS `TVFaceAvatar` keeps `failedOneFileURLs` the same way, then multi-GIF /
  BotMascot when every one-file candidate is exhausted.


## Color shells expanded (2026-12-15)

All shipped color packs were rebuilt from multi-GIF skins via magick 256×256 + AVAT embed (same plan as default).  fleet/routine/screen/git/webhook remain multi-GIF-only until added to the expand plan.


### iOS preview harness (MM visual follow-up)

`TVFacePreviewHarness` (DEBUG, `-tvface-preview`) must exercise:

1. One-file packs (orange working, blue speaking via GitHub raw)
2. Multi-GIF fallback (white fleet, black git — multiGifOnly states)

`scripts/ios-tvface-screenshot.sh` settles **20s** after launch so cold pack
fetches finish (MM measured face ~8s, settle ~20s; 4s was spinner-only).


### iOS vs Mac pack candidates (Jet #2440)

`TVFaceOneFilePacks.candidateURLs(..., includeIdleAndDefaultFallback:)`:

- **iOS (`false`)**: only the requested state across hosts.  If
  `packBasename` is nil (`fleet` / `routine` / `screen` / `git` / `webhook`),
  candidates are empty and multi-GIF keeps the exact situation.
- **Mac (`true`)**: after state, also idle shell + default pack so the sidebar
  still shows a same-color TV when the exact state is multi-GIF-only.


### Mac multi-GIF tool states (render-time with BF-2802 / activity face)

Activity-face resolvers (web + iOS + Mac) can ask for `git`, `fleet`, `webhook`,
`routine`, or `screen`.  The one-file registry has **no** basename for those
states (`multiGifOnly` / `MULTI_GIF_ONLY_STATES`).

| Platform | What the user sees for multiGifOnly |
|----------|-------------------------------------|
| **iOS** | multi-GIF CDN still for that exact situation (`includeIdleAndDefaultFallback: false`) |
| **Mac** | situation PNG still for that exact state, then the idle color shell if the still fails |
| **Web** | multi-GIF / situation path per `tvFaceOneFilePackUrl` null |

BF-2818 draws that still on the Mac for those five names.  The one-file candidate chain is unchanged, so a missing still still draws the idle pack.  The sidebar does not download the GIF tree.  Do not claim the Mac animates those five the way the iPhone does.

## Cross-Platform Parity Additions (BF-2911)

- `OneFileAvatarPlayer.packSession` backs one-file pack fetches with a dedicated 32 MiB memory / 128 MiB disk `URLCache` (`BotFleetAvatarPacks`).  `MacTVFaceAvatar.SituationStillView` caches decoded situation PNGs in a 16 MiB `NSCache`.
- `MacBotAvatar` renders every `AvatarCrop`: `.tvface`, `.animated` (one-file `AVAT` playback with live `AvatarRecolor`), `.circle`/`.rounded`/`.square` (authenticated fetch with bounded cache), and palette-tinted `.mascot` fallback.
- `MacAvatarStudioSheet` lets Mac users browse `AvatarFamilyRegistry`, preview all 12 skins across live situations, import `.webp` packs, and inspect the 10-point `AvatarPackValidator` report before uploading to a paired server.
- Reduced-motion support is wired in `TVFaceGifAvatar` (web multi-GIF fallback), `ios/App/TVFaceAvatar.swift`, and `AnimatedWebPAvatar`.
