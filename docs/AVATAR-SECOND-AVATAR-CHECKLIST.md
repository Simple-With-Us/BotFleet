# Second-avatar design checklist

Use this when designing any avatar **after** TV-Face.  TV-Face is the first
option built alongside the evolving framework; passing this list means the
art and code will fit the same players without a parallel stack.

Copy the table into the PR description and tick each row.

| # | Requirement | Pass? | Notes |
|---|-------------|-------|-------|
| 1 | Delivery is **one** animated WebP (or GIF) with **AVAT** (or accepted) manifest | | `docs/AVATAR-AUTHORING.md` |
| 2 | Frame size **256×256**, file **< 2 MB** | | |
| 3 | Transparent background | | |
| 4 | States use existing **BotState** names; `"*"` wildcard present | | `src/lib/mascot.ts` |
| 5 | At least enter/hold/return for one busy state **or** hold under `"*"` only (document which) | | |
| 6 | Recolorable mode chosen: none / shell / full | | `shared/bot-avatar.ts` |
| 7 | No expression picker UI | | situation-driven only |
| 8 | Web player path identified (upload `animated` **or** shipped crop) | | |
| 9 | iOS player path identified | | |
| 10 | Mac path identified (one-file and/or still ladder) | | |
| 11 | Fallback ladder written (miss → still → mascot/symbol) | | |
| 12 | Unit or fixture test for manifest decode | | |
| 13 | Optional DEBUG preview cell | | |
| 14 | Docs link from `docs/AVATAR-FRAMEWORK.md` | | |

## TV-Face scores (reference)

TV-Face passes 1–14 for its primary states (`*`, thinking, working, speaking,
listening, tools, computer, memory).  It **partially** fails 1 for
`fleet|routine|screen|git|webhook` (still multi-GIF / stills) — do not copy
that gap into a brand-new avatar unless you must share TV-Face art.

## Minimal artist handoff

One sentence to the artist:

> Draw a 256-ready transparent character; mark enter, hold, and return frame
> ranges for the bot states you care about; put the rest under a resting
> loop; ship one WebP under 2 MB with the ranges in the file.
