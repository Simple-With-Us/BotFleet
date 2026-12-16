import { lstatSync } from "node:fs";
import type { ServerResponse } from "node:http";
import { join } from "node:path";
import { pipeline } from "node:stream/promises";

import { ATTACHMENTS_DIR, openAttachmentStream, servedContentType } from "./attachments.ts";
import { rootOwnedPathSync } from "./opened-file.ts";
import type { Store } from "./store.ts";

// Keep this exact basename grammar in both companion allowlists. Image
// attachments still use their existing dedicated preview/download routes.
const ATTACHMENT_NAME = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\.(?:pdf|txt|md|csv|json|zip|gz|mp3|wav|ogg|opus|m4a|aac|webm|mp4|doc|docx|xls|xlsx)$/;
const FILE_TAG = /^<attached-file path="([^"<>]+)"[ \t]*\/?>[ \t]*$/;
const MAX_TRANSCRIPT_BYTES = 256 * 1024;

export function messageAttachmentRequest(path: string) {
  const match = /^\/api\/threads\/([\w-]+)\/messages\/([\w-]+)\/attachments\/([\w.-]+)$/.exec(path);
  if (!match || match[0] !== path || !ATTACHMENT_NAME.test(match[3]!)) return null;
  return { threadId: match[1]!, messageId: match[2]!, filename: match[3]! };
}

type TranscriptAttachmentScope = Pick<Store, "botByThread" | "groupByThread" | "messageById" | "activePathIds">;

function storageDirectory(): string | null {
  try {
    // The configured data directory may use an OS-owned ancestor alias
    // (such as /var on macOS). The attachment directory itself must be real.
    return lstatSync(ATTACHMENTS_DIR).isDirectory() ? rootOwnedPathSync(ATTACHMENTS_DIR) : null;
  } catch {
    return null;
  }
}

function escapePath(value: string): string {
  return value.replaceAll("&", "&amp;").replaceAll('"', "&quot;").replaceAll("<", "&lt;").replaceAll(">", "&gt;")
    .replaceAll("\t", "&#9;").replaceAll("\r", "&#13;").replaceAll("\n", "&#10;");
}

/** Match only composer/renderer attachment blocks, including several tags
 * in one block. Markdown code or HTML comments never authorize a read. */
function referencesFile(text: string, filename: string, paths: ReadonlySet<string>): boolean {
  const lines = text.split(/\r?\n/);
  let fence: string | undefined;
  let inComment = false;
  let inAttachmentBlock = false;
  let namesInBlock = 0;
  let matchingPaths = 0;
  let matchingNames = 0;
  for (const [index, line] of lines.entries()) {
    if (fence) {
      const ending = /^ {0,3}(`{3,}|~{3,})[ \t]*$/.exec(line)?.[1];
      if (ending && ending[0] === fence[0] && ending.length >= fence.length) fence = undefined;
      continue;
    }
    if (inComment || line.includes("<!--")) {
      inComment = line.lastIndexOf("<!--") >= 0
        ? line.lastIndexOf("<!--") > line.lastIndexOf("-->")
        : !line.includes("-->");
      inAttachmentBlock = false;
      continue;
    }
    const opening = /^ {0,3}(`{3,}|~{3,})/.exec(line)?.[1];
    if (opening) {
      fence = opening;
      inAttachmentBlock = false;
      continue;
    }
    const tagPath = FILE_TAG.exec(line)?.[1];
    const atBlockStart = index === 0 || !lines[index - 1]?.trim();
    if (atBlockStart) namesInBlock = 0;
    inAttachmentBlock = Boolean(tagPath) && (atBlockStart || inAttachmentBlock);
    if (!inAttachmentBlock || !tagPath) continue;
    if (tagPath.endsWith(`/${filename}`) || tagPath.endsWith(`\\${filename}`)) {
      matchingNames += 1;
      if (paths.has(tagPath)) namesInBlock += 1;
    }
    if (!lines[index + 1]?.trim()) matchingPaths += namesInBlock;
  }
  return matchingPaths === 1 && matchingNames === 1;
}

/**
 * Validate the exact owning transcript and use its attachment block solely
 * as an authorization check. Only the validated request basename goes to
 * openAttachmentStream. No path read from a transcript goes to the OS.
 */
export async function serveMessageAttachment(
  scope: TranscriptAttachmentScope,
  res: ServerResponse,
  threadId: string,
  messageId: string,
  filename: string,
): Promise<boolean> {
  if (ATTACHMENT_NAME.exec(filename)?.[0] !== filename) return false;
  const directory = storageDirectory();
  if (!directory) return false;
  const paths = new Set([
    escapePath(join(ATTACHMENTS_DIR, filename)),
    escapePath(join(directory, filename)),
    `/api/attachments/${filename}`,
  ]);
  const allowedMessage = () => {
    if (Boolean(scope.botByThread(threadId)) === Boolean(scope.groupByThread(threadId))) return null;
    const message = scope.messageById(threadId, messageId);
    // A client queue placeholder can retain its queue ID as the message ID
    // even if its queued flag was cleared. A drained row has its own ID.
    if (message?.id !== messageId || message.kind !== "text" || (message.role !== "user" && message.role !== "bot")
      || (message.queued !== undefined && message.queued !== false) || message.queueId === message.id || !message.text
      || Buffer.byteLength(message.text) > MAX_TRANSCRIPT_BYTES
      || !referencesFile(message.text, filename, paths) || !scope.activePathIds(threadId).has(messageId)) return null;
    return message.text;
  };
  const authorizedText = allowedMessage();
  if (!authorizedText) return false;
  const attachment = await openAttachmentStream(filename);
  if (!attachment) return false;
  const { stream, size, mime } = attachment;
  try {
    if (storageDirectory() !== directory || allowedMessage() !== authorizedText) return false;
    if (res.destroyed) return true;
    res.writeHead(200, {
      "content-type": servedContentType(mime),
      "content-length": String(size),
      "content-disposition": `attachment; filename="${filename}"`,
      "cache-control": "private, no-store",
      "x-content-type-options": "nosniff",
      "content-security-policy": "default-src 'none'; sandbox",
    });
    stream.once("end", () => {
      if (stream.bytesRead !== size) res.destroy();
    });
    await pipeline(stream, res);
  } catch (error) {
    // After binary bytes have left the server, only a broken stream can
    // signal failure to the client.
    if (!res.headersSent) throw error;
    res.destroy();
  } finally {
    stream.destroy();
  }
  return true;
}
