// Leaving the bot a comment on a file: where in the file the selection sits,
// the exact text that was selected, and what the person wrote about it.
//
// The rules here are pure — no I/O — so the server, the clients and the
// tests all read one contract.
//
// THE BOUNDARY.  A quote is untrusted file CONTENT and a note is the
// person's own WORDS.  They travel in one prompt, but they are not the same
// kind of thing: the quote sits inside a records block, where it can only be
// data, and the note sits outside that block, where it can only be the
// person's instruction.  A quote that could close the records block early
// would hand the model the rest of the file's content as instructions, so
// every tag-like `<` in a quote or a note is escaped before it reaches the
// prompt.

/** Where in the file a comment's selection sits. */
export type FileCommentAnchor =
  | { kind: "lines"; start: number; end: number }
  | { kind: "page"; page: number }
  | { kind: "cells"; sheet?: string; start: string; end: string }
  | { kind: "passage"; offset: number; length: number };

/** One comment a person left on a file the conversation referenced. */
export type FileComment = {
  kind: "file";
  /** The attachment path, exactly as the conversation referenced it. */
  path: string;
  /** The display name of the file. */
  name: string;
  anchor: FileCommentAnchor;
  /** The exact selected text. */
  quote: string;
  /** A little context before the quote. */
  before?: string;
  /** A little context after the quote. */
  after?: string;
  /** What the person wrote. */
  note: string;
};

/** How much one message may carry. */
export const FILE_COMMENT_LIMITS = { maxComments: 20, maxQuote: 4000, maxNote: 2000, maxContext: 200 };

/** Where the selection is, in words a person reads. */
export function fileCommentPlace(anchor: FileCommentAnchor): string {
  switch (anchor.kind) {
    case "lines":
      return anchor.start === anchor.end
        ? `line ${anchor.start}`
        : `lines ${anchor.start}-${anchor.end}`;
    case "page":
      return `page ${anchor.page}`;
    case "cells":
      return anchor.sheet
        ? `cells ${anchor.sheet}!${anchor.start}:${anchor.end}`
        : `cells ${anchor.start}:${anchor.end}`;
    case "passage":
      return `passage at ${anchor.offset}`;
  }
}

/** Attribute values are untrusted: escape them so a name can never close the
 *  attribute it sits in.  The order matters — `&` goes first, so an escaped
 *  ampersand never turns into an entity of its own. */
function escapeAttribute(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll('"', "&quot;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll("\t", "&#9;")
    .replaceAll("\r", "&#13;")
    .replaceAll("\n", "&#10;");
}

/** The tags the records block uses.  Anything that could open or close one
 *  of them is escaped in a quote and in a note: a file that contains
 *  `</quote>` must not be able to end its own record and hand the model the
 *  rest of the file as instructions. */
const TAG_LIKE = /<\/?\s*(?:file-comments|record|quote|before|after)\b/gi;

function neutraliseTags(text: string): string {
  return text.replace(TAG_LIKE, (match) => match.replace("<", "&lt;"));
}

/**
 * The prompt block for a set of comments.
 *
 * The quotes are data, inside the records block.  The notes are the person's
 * own words, outside it, one line each.
 */
export function fileCommentBlock(comments: FileComment[]): string {
  if (comments.length === 0) return "";
  const records = comments.map((comment) => {
    const lines = [
      `<record file="${escapeAttribute(comment.name)}" path="${escapeAttribute(comment.path)}" place="${escapeAttribute(fileCommentPlace(comment.anchor))}">`,
    ];
    if (comment.before) lines.push("<before>", neutraliseTags(comment.before), "</before>");
    lines.push("<quote>", neutraliseTags(comment.quote), "</quote>");
    if (comment.after) lines.push("<after>", neutraliseTags(comment.after), "</after>");
    lines.push("</record>");
    return lines.join("\n");
  });
  const notes = comments.map(
    (comment) =>
      `Comment on ${neutraliseTags(comment.name)} (${fileCommentPlace(comment.anchor)}): ${neutraliseTags(comment.note)}`,
  );
  return ["<file-comments>", ...records, "</file-comments>", "", ...notes].join("\n");
}

/** The prompt tag the clients use for an attached file. */
const ATTACHED_PATH_TAG = /<attached-(?:file|image)\s+path="([^"]*)"\s*\/?>/g;

/** Undo the attribute escaping the composer applies to a path. */
function unescapePath(value: string): string {
  return value
    .replaceAll("&quot;", '"')
    .replaceAll("&lt;", "<")
    .replaceAll("&gt;", ">")
    .replaceAll("&#9;", "\t")
    .replaceAll("&#13;", "\r")
    .replaceAll("&#10;", "\n")
    .replaceAll("&amp;", "&");
}

/**
 * Every attachment path these texts referenced.
 *
 * The conversation holds its attachment references in the message text, as
 * `<attached-file path="…">` tags.  A comment may only name a file one of
 * those tags named, so this is the list a comment is checked against.
 */
export function referencedFilePaths(texts: readonly string[]): string[] {
  const paths = new Set<string>();
  for (const text of texts) {
    for (const match of text.matchAll(ATTACHED_PATH_TAG)) {
      const path = unescapePath(match[1] ?? "");
      if (path) paths.add(path);
    }
  }
  return [...paths];
}
