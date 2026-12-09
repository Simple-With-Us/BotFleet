// A source file is a chat attachment too, but it is stored as PLAIN TEXT and
// served as `text/plain; charset=utf-8`.  The extension the file had is gone
// by the time anything can reach it, so a browser that opens one reads it
// instead of running it.
//
// Active content (`.html`, `.svg`) and executables (`.exe`, `.ps1`, `.bat`)
// are deliberately NOT in this set.  A document the harness cannot hold as
// inert text is a document it refuses, and the SVG that IS accepted today is
// accepted as an image with a sandboxed content policy — a different path,
// with different rules, unchanged by this file.

/** The extensions the harness accepts as a source file. */
export const CODE_FILE_EXTENSIONS: readonly string[] = [
  ".py",
  ".ts",
  ".tsx",
  ".js",
  ".jsx",
  ".mjs",
  ".cjs",
  ".sql",
  ".sh",
  ".rb",
  ".go",
  ".rs",
  ".java",
  ".c",
  ".h",
  ".cpp",
  ".hpp",
  ".cs",
  ".php",
  ".swift",
  ".kt",
  ".yml",
  ".yaml",
  ".toml",
  ".ini",
  ".xml",
];

/** The extension a source file is stored under. */
export const CODE_FILE_STORED_EXTENSION = ".txt";

/** How a stored source file is served. */
export const CODE_FILE_CONTENT_TYPE = "text/plain; charset=utf-8";

/** The lowercased extension of `name`, or "" when it has none. */
export function fileExtension(name: string): string {
  const dot = name.lastIndexOf(".");
  if (dot <= 0) return "";
  return name.slice(dot).toLowerCase();
}

/** Is this extension one the harness stores as plain text? */
export function isCodeFileExtension(extension: string): boolean {
  return CODE_FILE_EXTENSIONS.includes(extension.toLowerCase());
}

/** Is this file name a source file? */
export function isCodeFile(name: string): boolean {
  return isCodeFileExtension(fileExtension(name));
}

/** The name a source file is stored under: its extension becomes `.txt`. */
export function storedNameForCodeFile(name: string): string {
  const dot = name.lastIndexOf(".");
  if (dot <= 0) return `${name}${CODE_FILE_STORED_EXTENSION}`;
  return `${name.slice(0, dot)}${CODE_FILE_STORED_EXTENSION}`;
}
