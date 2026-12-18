// Read ONE skill folder that already sits on this computer.
//
// `skill-fetch.ts` is the network sibling of this file: it turns a GitHub
// URL into a plain {path, content} list.  This turns a folder on this disk
// into the same list, so a skill the person already has — the fleet's own
// `~/.claude/skills/<name>`, a skill they wrote, one a teammate handed them
// on a USB stick — goes through exactly the same door: `installSkill`
// validates it, `scanSkillText` scans it, and it lands DISABLED until a
// person reads the SKILL.md and turns it on.  Nothing here writes anything
// or decides anything about trust; storage and policy stay in `skills.ts`.
//
// Caps mirror `skill-fetch.ts` deliberately, including refusing the whole
// import when a file is over the per-file cap rather than quietly dropping
// it — a skill missing a reference file it names is worse than no skill.
import { isAbsolute, join, resolve } from "node:path";
import { closeSync, constants, fstatSync, lstatSync, openSync, readdirSync, readSync, realpathSync, type Stats } from "node:fs";

const MAX_FILES = 30;
/** Same 256KB per-file cap `skill-fetch.ts` and `skills.ts` use. */
const MAX_FILE_BYTES = 256 * 1024;
/** How many non-importable entries are reported back as skipped.  The list
 * is for the review screen, not an inventory, so it does not need to be
 * complete for a folder with hundreds of files in it. */
const MAX_SKIPPED = 50;

export interface SkillFolderEntry {
  name: string;
  isDirectory: boolean;
}

interface SkillFolderListing {
  entries: SkillFolderEntry[];
  /** A null result means the file exceeded the byte limit. */
  read(name: string, maxBytes: number): string | null;
}

/** Injected so the import rules can also run against synthetic folders. */
export interface SkillFolderReader {
  list(dir: string): SkillFolderListing;
}

function sameFile(a: Stats, b: Stats): boolean {
  return a.dev === b.dev && a.ino === b.ino;
}

type ReadChunk = (fd: number, buffer: Buffer, offset: number, length: number) => number;

function readMarkdown(file: string, maxBytes: number, checkFolder: () => void, readChunk: ReadChunk): string | null {
  checkFolder();
  const listed = lstatSync(file);
  if (!listed.isFile() || listed.nlink !== 1) throw new Error("not a regular single-link markdown file");
  if (listed.size > maxBytes) return null;
  // Windows lacks O_NOFOLLOW. The metadata and identity checks also apply there.
  const fd = openSync(file, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
  try {
    const opened = fstatSync(fd);
    checkFolder();
    const current = lstatSync(file);
    if (!opened.isFile() || opened.nlink !== 1 || !current.isFile() || current.nlink !== 1 ||
        !sameFile(listed, opened) || !sameFile(opened, current)) {
      throw new Error("markdown file changed while opening");
    }
    if (opened.size > maxBytes) return null;
    // Read one byte past the measured length to detect growth without following it.
    const buffer = Buffer.allocUnsafe(opened.size + 1);
    let bytes = 0;
    while (bytes < buffer.length) {
      const count = readChunk(fd, buffer, bytes, buffer.length - bytes);
      if (count === 0) break;
      bytes += count;
    }
    const after = fstatSync(fd);
    if (bytes > maxBytes || after.size > maxBytes) return null;
    if (bytes !== opened.size || after.size !== opened.size || after.nlink !== 1 ||
        after.mtimeMs !== opened.mtimeMs || after.ctimeMs !== opened.ctimeMs) {
      throw new Error("markdown file changed while reading");
    }
    const content = buffer.toString("utf8", 0, bytes);
    return Buffer.byteLength(content, "utf8") <= maxBytes ? content : null;
  } finally {
    closeSync(fd);
  }
}

export const nodeSkillFolderReader = {
  list(
    dir: string,
    readChunk: ReadChunk = (fd, buffer, offset, length) => readSync(fd, buffer, offset, length, null),
  ): SkillFolderListing {
    // Remove a trailing slash before lstat. Canonicalizing afterwards keeps
    // OS directory aliases such as macOS /var from changing under the scan.
    const selected = resolve(dir);
    const listed = lstatSync(selected);
    if (!listed.isDirectory()) throw new Error("not a regular folder");
    const canonical = realpathSync(selected);
    const checkFolder = () => {
      const current = lstatSync(canonical);
      if (!current.isDirectory() || !sameFile(listed, current)) throw new Error("folder changed while reading");
    };
    checkFolder();
    const entries = readdirSync(canonical, { withFileTypes: true }).map((entry) => ({
      name: entry.name,
      isDirectory: entry.isDirectory(),
    }));
    checkFolder();
    return { entries, read: (name, maxBytes) => readMarkdown(join(canonical, name), maxBytes, checkFolder, readChunk) };
  },
} satisfies SkillFolderReader;

export interface ReadSkillFolder {
  source: string;
  files: Array<{ path: string; content: string }>;
}

/** Read a skill folder into the shape `installSkill` takes.
 *
 * Only top-level markdown is read.  Everything else — scripts, binaries,
 * subfolders — is handed on as an empty placeholder entry, because that is
 * how `installSkill` learns to record it under `skippedFiles`: it classifies
 * any sibling that is not markdown as skipped, and the review screen shows
 * that list so a person can see the skill shipped files BotFleet refused to
 * import.  A placeholder is never written; only the markdown is. */
export function readSkillFolder(
  folder: string,
  fs: SkillFolderReader = nodeSkillFolderReader,
): ReadSkillFolder | { error: string } {
  const dir = folder.trim();
  if (!dir) return { error: "choose a skill folder on this computer" };
  if (!isAbsolute(dir)) return { error: "choose a skill folder by its full path on this computer" };

  let listing: SkillFolderListing;
  try {
    listing = fs.list(dir);
  } catch {
    return { error: "that folder could not be read — check it still exists and you can open it" };
  }

  const { entries } = listing;
  const files = entries.filter((entry) => !entry.isDirectory);
  if (!files.some((entry) => entry.name === "SKILL.md")) {
    return { error: "no SKILL.md in that folder — choose the skill's own folder, not the folder above it" };
  }

  const hasMarkdownName = (name: string) => /\.md$/i.test(name);
  const names = new Set<string>();
  for (const { name } of entries) {
    if (!hasMarkdownName(name)) continue;
    const folded = name.toLowerCase();
    if (names.has(folded)) return { error: `that folder has ambiguous markdown names for ${name}` };
    names.add(folded);
  }
  const isMarkdown = (entry: SkillFolderEntry) => !entry.isDirectory && hasMarkdownName(entry.name);
  const markdown = files.filter(isMarkdown);
  if (markdown.length > MAX_FILES) {
    return { error: `that folder has ${markdown.length} markdown files — the import cap is ${MAX_FILES}` };
  }
  // Placeholders carry no content and must never look like markdown to
  // `installSkill`, or it would write an empty file over a real one.
  const skipped = entries
    .filter((entry) => !isMarkdown(entry))
    .slice(0, MAX_SKIPPED)
    .map((entry) => ({ path: hasMarkdownName(entry.name) ? `${entry.name}/` : entry.name, content: "" }));

  const imported: Array<{ path: string; content: string }> = [];
  for (const entry of markdown) {
    try {
      const content = listing.read(entry.name, MAX_FILE_BYTES);
      if (content === null) return { error: `${entry.name} is larger than the 256KB import cap` };
      imported.push({ path: entry.name, content });
    } catch {
      return { error: `${entry.name} could not be read` };
    }
  }

  return { source: dir, files: [...imported, ...skipped] };
}
