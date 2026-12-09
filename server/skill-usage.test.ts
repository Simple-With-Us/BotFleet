// What counts as a skill use, and what must never count.
//
// The rules live in `shared/skill-usage.ts` (pure, so they can be exercised
// without a server) and the counting lives in `server/skill-usage.ts`.  Both
// halves are tested here, because the refusals are the interesting part:
// a count that credits the wrong bot, a disabled skill or a file outside the
// bot's own skills tree is worse than no count at all.
import { describe, expect, it, beforeEach, afterEach, vi } from "vitest";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

import { matchSkillRead, skillFilePaths, type SkillUsageContext } from "../shared/skill-usage.ts";
import { countSkillUsesForTurn, recordSkillUse } from "./skill-usage.ts";
import {
  buildSkillsIndex,
  installSkill,
  listSkills,
  setSkillEnabled,
  skillsDir,
  type SkillListing,
} from "./skills.ts";
import { removeTempDir } from "./testing/cleanup.ts";
import { workspaceDir } from "./workspace.ts";

const SKILL = (name: string, description = "Reviews a PR the way this team reviews PRs.") =>
  `---\nname: ${name}\ndescription: ${description}\n---\n\n# ${name}\n\nDo the thing.\n`;

// One bot id per test, so a count never leaks into the next case.
let scratch: string;
let bot: string;
let other: string;

beforeEach(() => {
  scratch = mkdtempSync(join(tmpdir(), "omb-skill-usage-"));
  bot = `usage-bot-${Math.random().toString(36).slice(2, 10)}`;
  other = `usage-other-${Math.random().toString(36).slice(2, 10)}`;
});

afterEach(async () => {
  await removeTempDir(scratch);
});

/** Import a skill and turn it on, the way a person would. */
function withSkill(botId: string, name: string): void {
  installSkill(botId, `github.com/x/y/skills/${name}`, [
    { path: "SKILL.md", content: SKILL(name) },
  ]);
  setSkillEnabled(botId, name, true);
}

function contextFor(botId: string, cwd?: string): SkillUsageContext {
  return {
    workspaceRoot: workspaceDir(botId),
    skillsDir: skillsDir(botId),
    cwd,
    home: homedir(),
  };
}

/** The row the skills route carries for one skill -- the shape a client
 *  reads, so a test asserts on the wire and not on an internal map. */
const row = (botId: string, name: string): SkillListing | undefined =>
  listSkills(botId).find((skill) => skill.name === name);
const usesOf = (botId: string, name: string): number => row(botId, name)?.uses ?? 0;

/** The three fields a count writes. */
const USAGE_FIELDS = new Set(["uses", "lastUsedAt", "lastBotId"]);

/** A listing row without the three usage fields, as JSON, so a test can say
 *  "nothing else about this skill changed". */
function stripUsage(skill: SkillListing): string {
  return JSON.stringify(
    Object.fromEntries(Object.entries(skill).filter(([key]) => !USAGE_FIELDS.has(key))),
  );
}

describe("matchSkillRead", () => {
  it("names the skill when the target is the bot's own SKILL.md", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot);
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    expect(matchSkillRead(target, context, listSkills(bot))).toBe("code-review");
  });

  it("names the skill when the engine read it through the native discovery link", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot);
    for (const dir of [".claude/skills", ".agents/skills", ".grok/skills"]) {
      const target = join(workspaceDir(bot), dir, "code-review", "SKILL.md");
      expect(matchSkillRead(target, context, listSkills(bot))).toBe("code-review");
    }
  });

  it("resolves a target the engine shortened against the home directory", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot);
    const home = homedir();
    const absolute = join(skillsDir(bot), "code-review", "SKILL.md");
    if (!absolute.startsWith(`${home}/`)) return; // the data dir is not under home here
    const shortened = `~/${absolute.slice(home.length + 1)}`;
    expect(matchSkillRead(shortened, context, listSkills(bot))).toBe("code-review");
  });

  it("resolves a target the engine shortened against the turn's folder", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot, workspaceDir(bot));
    expect(matchSkillRead("skills/code-review/SKILL.md", context, listSkills(bot))).toBe("code-review");
    expect(matchSkillRead(".claude/skills/code-review/SKILL.md", context, listSkills(bot))).toBe("code-review");
  });

  it("never counts another bot's skills", () => {
    withSkill(bot, "code-review");
    withSkill(other, "code-review");
    const context = contextFor(bot);
    const otherTarget = join(skillsDir(other), "code-review", "SKILL.md");
    expect(matchSkillRead(otherTarget, context, listSkills(bot))).toBeNull();
  });

  it("never counts a path outside the bot's own skills tree", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot);
    for (const target of [
      "/etc/passwd",
      join(workspaceDir(bot), "MEMORY.md"),
      join(skillsDir(bot), "code-review", "references", "notes.md"),
      join(workspaceDir(bot), "skills", "code-review", "SKILL.md.bak"),
    ]) {
      expect(matchSkillRead(target, context, listSkills(bot))).toBeNull();
    }
  });

  it("never counts a disabled skill", () => {
    installSkill(bot, "github.com/x/y/skills/code-review", [
      { path: "SKILL.md", content: SKILL("code-review") },
    ]);
    const context = contextFor(bot);
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    expect(matchSkillRead(target, context, listSkills(bot))).toBeNull();
    setSkillEnabled(bot, "code-review", true);
    expect(matchSkillRead(target, context, listSkills(bot))).toBe("code-review");
  });

  it("never counts the manifest file itself", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot);
    expect(matchSkillRead(join(skillsDir(bot), "skills.json"), context, listSkills(bot))).toBeNull();
  });

  // The outcome, not a rule: a headline whose tail was clipped can never
  // equal a whole skill path, so it must never count.
  it("refuses a clipped target rather than guessing what it named", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot);
    const target = `${join(skillsDir(bot), "code-review", "SKILL.md")}…`;
    expect(matchSkillRead(target, context, listSkills(bot))).toBeNull();
  });

  it("refuses a relative target when the turn's folder is unknown", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot);
    expect(matchSkillRead("skills/code-review/SKILL.md", context, listSkills(bot))).toBeNull();
  });

  it("refuses a relative target that the turn's folder places elsewhere", () => {
    withSkill(bot, "code-review");
    const context = contextFor(bot, join(scratch, "some-project"));
    expect(matchSkillRead("skills/code-review/SKILL.md", context, listSkills(bot))).toBeNull();
  });

  it("names the two paths a skill can be read under", () => {
    const context = contextFor(bot);
    expect(skillFilePaths("code-review", context)).toEqual([
      join(skillsDir(bot), "code-review", "SKILL.md"),
      join(workspaceDir(bot), ".claude/skills", "code-review", "SKILL.md"),
      join(workspaceDir(bot), ".agents/skills", "code-review", "SKILL.md"),
      join(workspaceDir(bot), ".grok/skills", "code-review", "SKILL.md"),
    ]);
  });
});

describe("recordSkillUse", () => {
  it("counts a use, stamps when it happened and who did it", () => {
    withSkill(bot, "code-review");
    const now = new Date("2026-12-09T08:00:00.000Z");
    expect(recordSkillUse(bot, "code-review", now)).toBe(true);
    expect(row(bot, "code-review")).toMatchObject({
      uses: 1,
      lastUsedAt: "2026-12-09T08:00:00.000Z",
      lastBotId: bot,
    });
  });

  it("counts every use", () => {
    withSkill(bot, "code-review");
    recordSkillUse(bot, "code-review", new Date());
    recordSkillUse(bot, "code-review", new Date());
    expect(usesOf(bot, "code-review")).toBe(2);
  });

  it("never counts a disabled skill, and never counts a skill the bot does not have", () => {
    installSkill(bot, "github.com/x/y/skills/code-review", [
      { path: "SKILL.md", content: SKILL("code-review") },
    ]);
    expect(recordSkillUse(bot, "code-review", new Date())).toBe(false);
    expect(recordSkillUse(bot, "not-imported", new Date())).toBe(false);
    expect(usesOf(bot, "code-review")).toBe(0);
  });

  it("skips a corrupt manifest instead of breaking the turn, and says so once", () => {
    withSkill(bot, "code-review");
    const manifest = join(skillsDir(bot), "skills.json");
    writeFileSync(manifest, "{ not json", { mode: 0o600 });
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    expect(recordSkillUse(bot, "code-review", new Date())).toBe(false);
    expect(recordSkillUse(bot, "code-review", new Date())).toBe(false);
    expect(warn).toHaveBeenCalledTimes(1);
    warn.mockRestore();
  });

  it("skips a missing manifest quietly", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    expect(recordSkillUse(bot, "code-review", new Date())).toBe(false);
    expect(listSkills(bot)).toEqual([]);
    expect(warn).not.toHaveBeenCalled();
    warn.mockRestore();
  });
});

describe("countSkillUsesForTurn", () => {
  it("counts a read of an enabled skill once, however many times the file was read", () => {
    withSkill(bot, "code-review");
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    expect(countSkillUsesForTurn(bot, [target, target], undefined, new Date())).toBe(1);
    expect(usesOf(bot, "code-review")).toBe(1);
  });

  it("counts two turns as two uses", () => {
    withSkill(bot, "code-review");
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    countSkillUsesForTurn(bot, [target], undefined, new Date());
    countSkillUsesForTurn(bot, [target], undefined, new Date());
    expect(usesOf(bot, "code-review")).toBe(2);
  });

  it("counts a read the engine made through the native discovery link", () => {
    withSkill(bot, "code-review");
    const target = join(workspaceDir(bot), ".claude/skills", "code-review", "SKILL.md");
    expect(countSkillUsesForTurn(bot, [target], undefined, new Date())).toBe(1);
  });

  it("counts a read the engine made relative to the turn's folder", () => {
    withSkill(bot, "code-review");
    expect(
      countSkillUsesForTurn(bot, ["skills/code-review/SKILL.md"], workspaceDir(bot), new Date()),
    ).toBe(1);
  });

  it("counts nothing for another bot's skill", () => {
    withSkill(bot, "code-review");
    withSkill(other, "code-review");
    const target = join(skillsDir(other), "code-review", "SKILL.md");
    expect(countSkillUsesForTurn(bot, [target], undefined, new Date())).toBe(0);
    expect(usesOf(bot, "code-review")).toBe(0);
    expect(usesOf(other, "code-review")).toBe(0);
  });

  it("counts nothing for a disabled skill", () => {
    installSkill(bot, "github.com/x/y/skills/code-review", [
      { path: "SKILL.md", content: SKILL("code-review") },
    ]);
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    expect(countSkillUsesForTurn(bot, [target], undefined, new Date())).toBe(0);
  });

  it("counts nothing for the manifest itself", () => {
    withSkill(bot, "code-review");
    const target = join(skillsDir(bot), "skills.json");
    expect(countSkillUsesForTurn(bot, [target], undefined, new Date())).toBe(0);
  });

  it("counts nothing, and does not throw, when the manifest is corrupt", () => {
    withSkill(bot, "code-review");
    writeFileSync(join(skillsDir(bot), "skills.json"), "{ not json", { mode: 0o600 });
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    expect(countSkillUsesForTurn(bot, [target], undefined, new Date())).toBe(0);
    warn.mockRestore();
  });

  it("leaves the prompt and the listing otherwise alone", () => {
    withSkill(bot, "code-review");
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    const promptBefore = buildSkillsIndex(bot).prompt;
    const before = listSkills(bot).map((skill) => stripUsage(skill));
    countSkillUsesForTurn(bot, [target], undefined, new Date());
    const after = listSkills(bot);
    expect(after[0]?.description).toBe("Reviews a PR the way this team reviews PRs.");
    expect(after[0]?.enabled).toBe(true);
    expect(after[0]?.uses).toBe(1);
    // only the count moved
    expect(after.map((skill) => stripUsage(skill))).toEqual(before);
    // and the prompt the bot reads never carries the count
    expect(buildSkillsIndex(bot).prompt).toBe(promptBefore);
  });

  it("keeps the manifest readable after a count", () => {
    withSkill(bot, "code-review");
    const target = join(skillsDir(bot), "code-review", "SKILL.md");
    countSkillUsesForTurn(bot, [target], undefined, new Date());
    // the manifest is the one file the counter writes, so read it the way the server does
    const raw = JSON.parse(readFileSync(join(skillsDir(bot), "skills.json"), "utf8"));
    expect(raw["code-review"].uses).toBe(1);
    expect(raw["code-review"].lastBotId).toBe(bot);
    expect(raw["code-review"].enabled).toBe(true);
  });
});

describe("a corrupt manifest never breaks a bot's own files", () => {
  it("leaves the skill file on disk and reports no skills", () => {
    withSkill(bot, "code-review");
    const skillFile = join(skillsDir(bot), "code-review", "SKILL.md");
    writeFileSync(join(skillsDir(bot), "skills.json"), "{ not json", { mode: 0o600 });
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    countSkillUsesForTurn(bot, [skillFile], undefined, new Date());
    warn.mockRestore();
    expect(readFileSync(skillFile, "utf8")).toContain("name: code-review");
    expect(listSkills(bot)).toEqual([]);
  });
});
