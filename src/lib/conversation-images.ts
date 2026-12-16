import { attachmentImageUrl, splitAttachedImages } from "./composer-attachments";

const ATTACHMENT_PREFIX = "/api/attachments/";
const GENERATED_IMAGE = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\.[a-z]+$/i;

export type ConversationImage = { id: string; src: string; name: string };

function storedImage(path: string) {
  if (path.length > 4096 || /[\p{Cc}\u2028\u2029]/u.test(path)) return;
  const normal = path.replaceAll("\\", "/");
  if (!/^(?:[A-Za-z]:)?\/(?!\/)/.test(normal)) return;
  const parts = normal.split("/");
  const name = parts.at(-1);
  if (!name || !GENERATED_IMAGE.test(name) || parts.at(-2) !== "attachments") return;
  if (parts.slice(1).some((part) => !part || part === "." || part === "..")) return;
  // A route reference must be the exact same-origin attachment route. Disk
  // receipts contribute a generated basename, never a renderer file path.
  const src = attachmentImageUrl(`${ATTACHMENT_PREFIX}${name}`);
  if (normal.startsWith("/api/") && normal !== src) return;
  if (src) return { src, name };
}

export function messageImages(messageId: string, paths: readonly string[]): ConversationImage[] {
  return paths.flatMap((path, position) => {
    const image = storedImage(path);
    return image ? [{ ...image, id: JSON.stringify([messageId, position, image.src]) }] : [];
  });
}

type ImageMessage = {
  id: string;
  kind: string;
  role: string;
  text?: string;
  queued?: boolean;
  from?: { botId?: string };
};

export function conversationImages(messages: readonly ImageMessage[]): ConversationImage[] {
  return messages.flatMap((message) => {
    if (message.role !== "user" || message.kind !== "text" || message.from?.botId || message.queued || !message.text?.includes("<attached-")) return [];
    return messageImages(message.id, splitAttachedImages(message.text).images);
  });
}
