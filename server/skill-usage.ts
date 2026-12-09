// Counting what a bot actually used.
//
// The rules live in `shared/skill-usage.ts`; this file is the server's side
// of them.  It reads the bot's skills manifest, counts a use, writes the
// manifest back, and hands the counts to the skills route.
//
// Two rules the server keeps on top of the shared ones:
//
//   - a corrupt or missing manifest NEVER breaks a turn.  A bot's turn must
//     not fail over a bookkeeping field, so a manifest that cannot be read
//     is warned about once and skipped;
//   - the write is atomic, so a crash mid-write cannot leave half a
//     manifest behind for the next reader.
//
// The count is per bot, and the manifest is per bot, so the count answers
// "how often did THIS bot use this skill" -- the question the per-bot
// imported-skill model can actually answer.  Upstream's shared library kept
// a `lastBotId` because one skill was shared by many bots; BotFleet's
// manifest is per bot, so that field always names the owner.
import { homedir } from "node:os";

import {
  matchSkillRead,
  type SkillUsage,
  type SkillUsageContext,
  type SkillUsageSkill,
} from "../shared/skill-usage.ts";

/** The counts for one bot, keyed by skill name. */
export interface SkillUsageCounts {
  [name: string]: SkillUsage;
}
import { isSkillName, listSkills, readSkillManifest, skillsDir, writeSkillManifest } from "./skills.ts";
import { workspaceDir } from "./workspace.ts";

/** Bots whose manifest could not be read.  One warning each: a bot with a
 *  broken manifest would otherwise say so on every turn for the life of the
 *  process. */
const warnedManifests = new Set<string>();

function warnManifestOnce(botId: string, status: "missing" | "corrupt"): void {
  // A bot with no skills is not a fault, and it is the common case.
  if (status === "missing") return;
  const key = `${botId}:${status}`;
  if (warnedManifests.has(key)) return;
  warnedManifests.add(key);
  console.warn(
    `[skill-usage] bot ${botId}: its skills manifest could not be read, so no skill use was counted`,
  );
}

/**
 * Count one use of one skill for one bot.
 *
 * Reads the bot's manifest, increments the skill's count, stamps when it was
 * last used and by whom, and writes the manifest back atomically.  Returns
 * whether the use was counted -- false for a skill this bot does not have,
 * has not enabled, or whose manifest could not be read.
 */
export function recordSkillUse(botId: string, name: string, now: Date): boolean {
  if (!isSkillName(name)) return false;
  const { manifest, status } = readSkillManifest(botId);
  if (status !== "ok") {
    warnManifestOnce(botId, status);
    return false;
  }
  const entry = manifest[name];
  if (!entry) return false;
  // A skill the bot has not enabled is not one it can read, so a read of it
  // is not a use of it.
  if (!entry.enabled) return false;
  const uses = entry.uses;
  entry.uses = (uses !== undefined && Number.isFinite(uses) ? uses : 0) + 1;
  entry.lastUsedAt = now.toISOString();
  entry.lastBotId = botId;
  writeSkillManifest(botId, manifest);
  return true;
}

/** The counts for one bot, keyed by skill name.  A bot with no skills, or a
 *  manifest that cannot be read, has no counts -- never a throw. */
export function skillUsageFor(botId: string): SkillUsageCounts {
  const { manifest, status } = readSkillManifest(botId);
  if (status !== "ok") {
    warnManifestOnce(botId, status);
    return {};
  }
  const usage: SkillUsageCounts = {};
  for (const [name, entry] of Object.entries(manifest)) {
    const count: SkillUsage = { uses: 0 };
    const uses = entry.uses;
    if (uses !== undefined && Number.isFinite(uses)) count.uses = uses;
    if (entry.lastUsedAt) count.lastUsedAt = entry.lastUsedAt;
    if (entry.lastBotId) count.lastBotId = entry.lastBotId;
    usage[name] = count;
  }
  return usage;
}

/**
 * Count the skills one turn used.
 *
 * The turn's tool targets are matched against this bot's own skill files.
 * A skill read several times in one turn counts once: the count answers
 * "how many turns used this skill", not "how many times a file was opened".
 * Returns the number of skills counted.
 */
export function countSkillUsesForTurn(
  botId: string,
  targets: readonly string[],
  cwd: string | undefined,
  now: Date,
): number {
  if (!targets.length) return 0;
  const skills: SkillUsageSkill[] = listSkills(botId);
  if (!skills.length) return 0;
  const context: SkillUsageContext = {
    workspaceRoot: workspaceDir(botId),
    skillsDir: skillsDir(botId),
    cwd,
    home: homedir(),
  };
  const used = new Set<string>();
  for (const target of targets) {
    const name = matchSkillRead(target, context, skills);
    if (name) used.add(name);
  }
  let counted = 0;
  for (const name of used) {
    if (recordSkillUse(botId, name, now)) counted++;
  }
  return counted;
}

// ── the turn's own tool targets ────────────────────────────────────────
//
// The engine reports what a step acted on, and the harness records it as the
// step's target.  One turn's targets are collected as they arrive and spent
// when the turn ends.
//
// A LIMIT worth stating plainly: the Grok, MiniMax, Pi and ZCode drivers
// report no raw input, so their steps carry no target at all and a skill
// those engines read is invisible here.  That is a property of those
// drivers, not of this counter, and changing them is out of scope here.
const turnTargets = new Map<string, Set<string>>();

/** How many turns are tracked at once.  A turn that never reports completion
 *  (a crash, a kill) would otherwise leave its targets behind for the life
 *  of the process, so the oldest entry is dropped when the map grows past
 *  this.  The bound is generous: a turn in flight is a handful of entries. */
const MAX_TRACKED_TURNS = 512;

function turnKey(threadId: string, turnId: string | undefined): string {
  return `${threadId} ${turnId ?? ""}`;
}

/** Remember that a step in this turn acted on this target. */
export function noteSkillTarget(threadId: string, turnId: string | undefined, target: string): void {
  const key = turnKey(threadId, turnId);
  let targets = turnTargets.get(key);
  if (!targets) {
    targets = new Set<string>();
    turnTargets.set(key, targets);
    while (turnTargets.size > MAX_TRACKED_TURNS) {
      const oldest = turnTargets.keys().next();
      if (oldest.done) break;
      turnTargets.delete(oldest.value);
    }
  }
  targets.add(target);
}

/** The targets this turn acted on, and forget them. */
export function takeSkillTargets(threadId: string, turnId: string | undefined): string[] {
  const key = turnKey(threadId, turnId);
  const targets = turnTargets.get(key);
  turnTargets.delete(key);
  return targets ? [...targets] : [];
}
