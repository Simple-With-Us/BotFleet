import { FILE_COMMENT_LIMITS, referencedFilePaths, type FileComment } from "../../shared/file-comment";

const DOCUMENT_ROUTE = "/api/attachments/";
const TEXT_MIME = {
  txt: "text/plain",
  md: "text/markdown",
  csv: "text/csv",
  json: "application/json",
};
const DOCUMENT_NAME = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}\.(txt|md|csv|json)$/;
export const MAX_DOCUMENT_BYTES = 256 * 1024;

export type AttachedDocument = { path: string; name: string };

function documentName(path: string): string | undefined {
  if (path.length > 4096 || /[\p{Cc}\u2028\u2029]/u.test(path)) return;
  if (path.startsWith(DOCUMENT_ROUTE)) {
    const name = path.slice(DOCUMENT_ROUTE.length);
    return DOCUMENT_NAME.test(name) ? name : undefined;
  }
  // Upload receipts can also hold the harness's absolute storage path.
  // Accept its generated filename in the attachments directory only. The
  // absolute path goes back as prompt metadata and is never fetched.
  const absolute = path.replaceAll("\\", "/");
  if (!/^(?:[A-Za-z]:)?\/(?!\/)/.test(absolute)) return;
  const parts = absolute.split("/");
  if (parts.some((part) => part === "." || part === "..")) return;
  const name = parts.at(-1);
  if (name && parts.at(-2) === "attachments" && DOCUMENT_NAME.test(name)) return name;
}

export function attachedDocuments(messages: ReadonlyArray<{
  role: string;
  kind: string;
  text?: string;
  queued?: boolean;
  from?: { botId?: string };
}>): AttachedDocument[] {
  const prompts = messages.flatMap((message) =>
    message.role === "user" && message.kind === "text" && message.text && !message.queued && !message.from?.botId
      ? [message.text]
      : [],
  );
  return referencedFilePaths(prompts).flatMap((path) => {
    const name = documentName(path);
    return name ? [{ path, name }] : [];
  });
}

export async function readAttachedDocument(name: string, signal: AbortSignal): Promise<string> {
  const match = DOCUMENT_NAME.exec(name);
  if (!match) throw new Error("This attachment cannot be opened as text.");
  const extension = match[1];
  const mime = Object.entries(TEXT_MIME).find(([suffix]) => suffix === extension)?.[1];
  const response = await fetch(DOCUMENT_ROUTE + name, { mode: "same-origin", redirect: "error", cache: "no-store", signal });
  const contentType = response.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase();
  const announcedBytes = Number(response.headers.get("content-length"));
  const refuse = async (message: string): Promise<never> => {
    await response.body?.cancel().catch(() => undefined);
    throw new Error(message);
  };
  if (response.status !== 200 || !response.body) return refuse("This attachment is no longer available.");
  if (contentType !== mime) return refuse("This attachment is unavailable as plain text.");
  if (announcedBytes > MAX_DOCUMENT_BYTES) return refuse("This document is too large to preview.");

  const reader = response.body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
  let size = 0;
  let text = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      signal.throwIfAborted();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_DOCUMENT_BYTES) throw new Error("This document is too large to preview.");
      text += decoder.decode(value, { stream: true });
    }
    text += decoder.decode();
    if (text.includes("\0")) throw new Error("This attachment is unavailable as plain text.");
    return text;
  } finally {
    void reader.cancel().catch(() => undefined);
    reader.releaseLock();
  }
}

export type DocumentSelection = { offset: number; length: number; quote: string };

// Textareas normalize CRLF to LF. Translate selectionStart/End back to the
// original UTF-16 indices, with the original line endings in the quote.
export function selectedDocumentText(text: string, start: number, end: number): DocumentSelection | undefined {
  if (start < 0 || end <= start) return;
  let offset = start;
  let finish = end;
  for (const match of text.matchAll(/\r\n/g)) {
    if (match.index >= finish) break;
    if (match.index < offset) offset++;
    finish++;
  }
  if (finish > text.length) return;
  return { offset, length: finish - offset, quote: text.slice(offset, finish) };
}

export type DocumentDraft = { note: string; selection?: DocumentSelection; requestId?: string };
export const EMPTY_DOCUMENT_DRAFT: DocumentDraft = { note: "" };

export type DocumentFeedbackTarget = {
  kind: "bot" | "room";
  id: string;
  threadId: string;
};

export type DocumentFeedbackSubmission = {
  target: DocumentFeedbackTarget;
  comment: FileComment;
  requestId: string;
  signal: AbortSignal;
};

export class FileCommentRefused extends Error {}

export function createDocumentFeedbackSession() {
  let connection = new AbortController();
  const drafts = new Map<string, DocumentDraft>();
  return {
    drafts,
    signal: (operation: AbortSignal) => AbortSignal.any([operation, connection.signal]),
    reconnect() {
      connection.abort();
      connection = new AbortController();
    },
  };
}

export function buildDocumentComment(document: AttachedDocument, text: string, draft: DocumentDraft): FileComment | undefined {
  const { selection, note } = draft;
  const cleanNote = note.trim();
  if (!selection || !cleanNote || cleanNote.length > FILE_COMMENT_LIMITS.maxNote) return;
  const { offset, length, quote } = selection;
  if (!Number.isInteger(offset) || offset < 0 || !quote || length !== quote.length || length > FILE_COMMENT_LIMITS.maxQuote) return;
  if (text.slice(offset, offset + length) !== quote) return;
  return { kind: "file", path: document.path, name: document.name, anchor: { kind: "passage", offset, length }, quote, note: cleanNote };
}
