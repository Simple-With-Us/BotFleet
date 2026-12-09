// How often a bot actually used one of its imported skills.
//
// Upstream OpenMausBot counts a *library* skill load -- a `Skill` tool call
// naming it, a read of the library's `<name>/SKILL.md`, a saved workflow
// started with `run_workflow` -- once per bot per turn, and keeps the count
// beside the skill in the library.  BotFleet has no shared library and no
// skill assignments: a skill is imported per bot and enabled for that bot.
// This module ports the *mechanism* onto that shape.
//
// The rules live here, in `shared/`, because the rules are the part worth
// testing and the part a client may later want to read.  Pure on purpose:
// no `node:` imports and no I/O, so every rule below can be exercised
// without booting a server.
//
// What a "use" is, in BotFleet terms: the engine READ one of that bot's own
// skill files -- `<skills dir>/<name>/SKILL.md`, or the same file through the
// `.claude/skills/<name>/SKILL.md` link the engine's native discovery uses.
// One read per turn counts once, no matter how many times the file was
// opened.
//
// What a "use" is NOT, and stays not: a path outside this bot's own skills
// tree, another bot's skills, a skill this bot has not enabled, and the
// manifest file itself.  Those are refusals, not counts -- each one has a
// test.

/** The count, as the wire carries it. */
export interface SkillUsage {
  /** How many times the bot has used this skill. */
  uses: number;
  /** ISO-8601 stamp of the last use. */
  lastUsedAt?: string;
  /** The bot that used it last.  Upstream needs this because one library
   *  skill is shared by many bots; BotFleet's manifest is per bot, so the
   *  field is kept for wire parity and always names the owning bot. */
  lastBotId?: string;
}

/** The folders the engine's native skill discovery reads from, relative to
 *  the bot's workspace root.  `server/skills.ts` links an enabled skill into
 *  each of them, so a read of the skill arrives under one of these names. */
export const NATIVE_SKILL_DIRS = [".claude/skills", ".agents/skills", ".grok/skills"] as const;

/** The file a skill's instructions live in.  A read of THIS file under this
 *  bot's own skills tree is what "the bot used the skill" means -- and it is
 *  the only thing that means it, so the manifest file beside it never does. */
export const SKILL_FILE = "SKILL.md";

/** Everything the rules need to know about one bot. */
export interface SkillUsageContext {
  /** The bot's workspace root -- the folder the native skill links live in. */
  workspaceRoot: string;
  /** The bot's skills directory -- where the imported skill folders sit. */
  skillsDir: string;
  /** The folder the turn ran in, as the engine saw it.  A target the engine
   *  reported relative to this folder only names this bot's skills when this
   *  folder IS the bot's workspace, so it is needed to resolve one. */
  cwd?: string;
  /** The home directory the engine shortened paths against. */
  home?: string;
}

/** One of the bot's imported skills. */
export interface SkillUsageSkill {
  name: string;
  /** A skill the bot has not enabled never counts: the bot cannot read it,
   *  and a disabled skill is a decision somebody has not made yet. */
  enabled: boolean;
}

/** The absolute paths a read of this skill can arrive under.  Both shapes are
 *  real: the engine may be handed the skills folder directly, or the native
 *  discovery link inside it. */
export function skillFilePaths(name: string, context: SkillUsageContext): string[] {
  return [
    joinPath(context.skillsDir, name, SKILL_FILE),
    ...NATIVE_SKILL_DIRS.map((dir) => joinPath(context.workspaceRoot, dir, name, SKILL_FILE)),
  ].map(normalizePath);
}

/**
 * The skill a tool target read, or null when the target is not a read of one
 * of this bot's own skill files.
 *
 * The target is the headline the driver recorded for the step: a path,
 * clipped to 160 characters and shortened against the home directory and the
 * turn's working folder.  So it arrives in one of three shapes, and each one
 * is resolved back to an absolute path before anything is compared:
 *
 *   - absolute (`/home/ada/.botfleet/workspaces/b1/skills/x/SKILL.md`);
 *   - home-relative (`~/.botfleet/workspaces/b1/skills/x/SKILL.md`);
 *   - relative to the turn's folder (`skills/x/SKILL.md`).
 *
 * A relative target is the dangerous one: `skills/x/SKILL.md` means this
 * bot's skill only when the turn ran in this bot's workspace.  Without that
 * folder the same words name a different folder entirely, so the target is
 * refused rather than guessed at.
 */
export function matchSkillRead(
  target: string,
  context: SkillUsageContext,
  skills: readonly SkillUsageSkill[],
): string | null {
  const resolved = resolveTarget(target, context);
  if (!resolved) return null;
  for (const skill of skills) {
    if (!skill.enabled) continue;
    for (const candidate of skillFilePaths(skill.name, context)) {
      if (candidate === resolved) return skill.name;
    }
  }
  return null;
}

/** The absolute path a recorded target names, or null when it names none. */
function resolveTarget(target: string, context: SkillUsageContext): string | null {
  const raw = target.trim();
  if (!raw) return null;
  // A clipped target is a headline, not a path: `clip` in
  // shared/tool-activity.ts cuts the tail and marks the cut with a trailing
  // ellipsis, so the string can never equal a whole skill path and the
  // comparison below refuses it without a rule of its own.  If matching ever
  // stops being exact equality, this needs an explicit refusal again.
  const normalized = normalizePath(raw);
  if (!normalized) return null;
  if (normalized.startsWith("~")) {
    // The engine shortened this path against the home directory, so only the
    // home directory can say what it was.
    if (!context.home) return null;
    return normalizePath(joinPath(context.home, normalized.slice(1)));
  }
  if (isAbsolutePath(normalized)) return normalized;
  // Relative: only meaningful against the folder the turn ran in.
  if (!context.cwd) return null;
  return normalizePath(joinPath(context.cwd, normalized));
}

/** One path, one spelling: forward slashes, no trailing slash, no `.` or
 *  `..` segment.  A `..` segment never names a skill file, and resolving it
 *  could walk out of the tree these rules are about, so it refuses. */
function normalizePath(value: string): string {
  const slashed = value.replace(/\\/g, "/");
  const parts: string[] = [];
  for (const part of slashed.split("/")) {
    if (!part || part === ".") continue;
    if (part === "..") return "";
    parts.push(part);
  }
  return slashed.startsWith("/") ? `/${parts.join("/")}` : parts.join("/");
}

function isAbsolutePath(value: string): boolean {
  return value.startsWith("/") || /^[A-Za-z]:\//.test(value);
}

/** Join path segments with one separator, whatever the platform uses. */
function joinPath(base: string, ...parts: string[]): string {
  const trimmed = base.replace(/[/\\]+$/, "");
  const head = trimmed === "" && /^[/\\]/.test(base) ? "/" : trimmed;
  const tail = parts.map((part) => part.replace(/^[/\\]+/, "")).join("/");
  if (!head) return tail;
  if (head === "/") return `/${tail}`;
  return `${head}/${tail}`;
}
