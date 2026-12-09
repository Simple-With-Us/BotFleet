// The request boundary for a file comment: the schemas that parse one, and
// the check that the file it names is a file this conversation actually
// referenced.
//
// The parse lives here, not in the route, so both message routes refuse the
// same way.  Nothing about a comment is trusted until the schema has read
// it, and nothing about it is stored until the conversation has been asked
// whether it may open that file.
import { z } from "zod";

import {
  FILE_COMMENT_LIMITS,
  fileCommentBlock,
  type FileComment,
} from "../shared/file-comment.ts";

/** A cell reference: letters, digits and the punctuation a range uses. */
const CELL_REF = /^[A-Za-z0-9$.!:]{1,32}$/;

const linesAnchor = z
  .object({
    kind: z.literal("lines"),
    start: z.number().int().min(1),
    end: z.number().int().min(1),
  })
  .strict();

const pageAnchor = z
  .object({
    kind: z.literal("page"),
    page: z.number().int().min(1),
  })
  .strict();

const cellsAnchor = z
  .object({
    kind: z.literal("cells"),
    sheet: z.string().min(1).max(200).optional(),
    start: z.string().regex(CELL_REF),
    end: z.string().regex(CELL_REF),
  })
  .strict();

const passageAnchor = z
  .object({
    kind: z.literal("passage"),
    offset: z.number().int().min(0),
    length: z.number().int().min(1),
  })
  .strict();

/** Where the selection is.  The four kinds are the whole vocabulary: an
 *  anchor the harness cannot place is an anchor it refuses. */
export const fileCommentAnchorSchema = z.discriminatedUnion("kind", [
  linesAnchor,
  pageAnchor,
  cellsAnchor,
  passageAnchor,
]);

/** One file comment.  `.strict()` at the boundary: a field the contract does
 *  not name is a client mistake, not something to ignore quietly. */
export const fileCommentSchema = z
  .object({
    kind: z.literal("file"),
    path: z.string().min(1).max(4096),
    name: z.string().min(1).max(512),
    anchor: fileCommentAnchorSchema,
    quote: z.string().min(1).max(FILE_COMMENT_LIMITS.maxQuote),
    before: z.string().max(FILE_COMMENT_LIMITS.maxContext).optional(),
    after: z.string().max(FILE_COMMENT_LIMITS.maxContext).optional(),
    note: z.string().min(1).max(FILE_COMMENT_LIMITS.maxNote),
  })
  .strict();

/** Every comment one message may carry. */
export const fileCommentsSchema = z.array(fileCommentSchema).max(FILE_COMMENT_LIMITS.maxComments);

/** What the route may hand over: the shape the schema expects.  The value
 *  itself is untrusted until the schema has parsed it, which is what
 *  `prepareFileComments` does first. */
export type FileCommentsInput = z.input<typeof fileCommentsSchema> | undefined;

/** What the caller has to know to answer the question. */
export interface FileCommentDeps {
  /** The attachment paths this conversation has already referenced. */
  referencedPaths(threadId: string): string[];
}

export type PreparedFileComments =
  | { ok: true; comments: FileComment[]; block: string }
  | { ok: false; status: number; error: string };

/** One plain sentence for each way a comment can be refused.  The shape of
 *  the failure is never echoed back: a caller learns that its comment was
 *  wrong, not how the contract is spelled.  Exported so a route that parses
 *  the field itself answers with these same words. */
export function fileCommentsRefusal(error: z.ZodError): string {
  for (const issue of error.issues) {
    if (issue.code === "invalid_type" && issue.path.length === 0) {
      return "fileComments must be an array of file comments";
    }
    // The anchor is the only union in the schema, so a union that matched
    // nothing is an anchor whose kind the harness does not know.
    if (issue.code === "invalid_union") {
      return "each file comment's anchor must be lines, page, cells or passage";
    }
    if (issue.code === "too_big") {
      const field = issue.path.at(-1);
      if (field === "quote") return "a file comment's quoted text is too long";
      if (field === "note") return "a file comment's note is too long";
      if (field === "before" || field === "after") return "a file comment's context is too long";
      return `fileComments accepts at most ${FILE_COMMENT_LIMITS.maxComments} comments`;
    }
  }
  return "each file comment must name a file, a location, the quoted text and a note";
}

/**
 * Parse and check the comments one message carries.
 *
 * The value is untrusted until the schema below has parsed it, which is
 * what this does first.  A route whose body schema keeps the field
 * untyped parses it with `fileCommentsSchema` and answers
 * `fileCommentsRefusal` before calling here, so both routes refuse in
 * the same words.
 *
 * A comment may only name a file this conversation already referenced.  The
 * refusal is a 400 and says nothing about whether the file exists anywhere
 * else: the conversation's own attachments are the whole world here.
 */
export function prepareFileComments(
  deps: FileCommentDeps,
  threadId: string,
  value: FileCommentsInput,
): PreparedFileComments {
  // A message that carries no comments at all is the ordinary case: nothing
  // to check, nothing to refuse.
  if (value === undefined) return { ok: true, comments: [], block: "" };
  const parsed = fileCommentsSchema.safeParse(value);
  if (!parsed.success) return { ok: false, status: 400, error: fileCommentsRefusal(parsed.error) };
  for (const comment of parsed.data) {
    if (comment.anchor.kind === "lines" && comment.anchor.end < comment.anchor.start) {
      return { ok: false, status: 400, error: "a file comment's line range must end at or after it starts" };
    }
  }
  const referenced = new Set(deps.referencedPaths(threadId));
  for (const comment of parsed.data) {
    if (!referenced.has(comment.path)) {
      return { ok: false, status: 400, error: "a file comment must name a file this conversation already attached" };
    }
  }
  return { ok: true, comments: parsed.data, block: fileCommentBlock(parsed.data) };
}
