// Same-origin image thumbnails and an in-app lightbox. Transcript text can
// contain arbitrary strings, so callers pass saved paths and this component
// resolves them through attachmentImageUrl rather than loading them as URLs.
import { createContext, useContext, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { ChevronLeft, ChevronRight, Download, File as FileIcon, ImageOff, Maximize2, X } from "lucide-react";

import { attachmentBasename, attachmentFileUrl, attachmentImageUrl } from "@/lib/composer-attachments";
import { isCompositionKey } from "@/lib/composition-key";
import { conversationImages, messageImages } from "@/lib/conversation-images";
import { cn } from "@/lib/cn";
import type { Message } from "@/state/store";

export interface PreviewImage {
  src: string;
  name: string;
}

export function previewImage(path: string): PreviewImage | null {
  const src = attachmentImageUrl(path);
  if (!src) return null;
  return { src, name: attachmentBasename(path) };
}

function PreviewBody({ image }: { image: PreviewImage }) {
  const [failed, setFailed] = useState(false);
  return (
    <div className="flex min-h-0 flex-1 items-center justify-center overflow-auto p-4 sm:p-8">
      {failed ? (
        <div className="flex flex-col items-center gap-3 text-white/60" role="status">
          <ImageOff size={34} aria-hidden="true" />
          <span className="text-[13px]">This attachment is no longer available.</span>
        </div>
      ) : (
        <img
          src={image.src}
          alt={image.name}
          onError={() => setFailed(true)}
          className="block max-h-full max-w-full rounded-lg object-contain shadow-2xl"
        />
      )}
    </div>
  );
}

type PreviewNavigation = {
  position: number;
  count: number;
  previous?: () => void;
  next?: () => void;
};

export function AttachmentPreviewDialog({ image, onClose, navigation }: {
  image: PreviewImage;
  onClose: () => void;
  navigation?: PreviewNavigation;
}) {
  const dialogRef = useRef<HTMLDivElement>(null);
  const actionsRef = useRef({ onClose, navigation });

  useLayoutEffect(() => {
    actionsRef.current = { onClose, navigation };
  }, [onClose, navigation]);

  useLayoutEffect(() => {
    const previousFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    dialogRef.current?.focus();
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || isCompositionKey(event)) return;
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        actionsRef.current.onClose();
        return;
      }
      if (actionsRef.current.navigation && !event.altKey && !event.ctrlKey && !event.metaKey && !event.shiftKey
        && (event.key === "ArrowLeft" || event.key === "ArrowRight")) {
        event.preventDefault();
        event.stopPropagation();
        const move = event.key === "ArrowLeft" ? actionsRef.current.navigation.previous : actionsRef.current.navigation.next;
        move?.();
        return;
      }
      if (event.key !== "Tab") return;
      const dialog = dialogRef.current;
      if (!dialog) return;
      const focusable = [...dialog.querySelectorAll<HTMLElement>(
        'button:not([disabled]), [href], [tabindex]:not([tabindex="-1"])',
      )];
      if (focusable.length === 0) {
        event.preventDefault();
        dialog.focus();
        return;
      }
      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      const focused = document.activeElement;
      if (!dialog.contains(focused)) {
        event.preventDefault();
        (event.shiftKey ? last : first).focus();
      } else if (event.shiftKey && (focused === dialog || focused === first)) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault();
        first.focus();
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => {
      window.removeEventListener("keydown", onKey, true);
      if (previousFocus?.isConnected) previousFocus.focus();
    };
  }, []);

  return createPortal(
    <div
      className="fixed inset-0 z-[70] flex items-center justify-center bg-black/80 p-3 backdrop-blur-sm sm:p-6"
      onMouseDown={(event) => event.target === event.currentTarget && onClose()}
    >
      <div
        ref={dialogRef}
        role="dialog"
        aria-modal="true"
        aria-label={`Preview ${image.name}`}
        tabIndex={-1}
        className="animate-pop-in flex h-full max-h-[900px] w-full max-w-[1200px] flex-col overflow-hidden rounded-2xl border border-white/15 bg-black/70 shadow-2xl outline-none"
      >
        <header className="flex shrink-0 items-center justify-between gap-4 border-b border-white/10 bg-black/45 px-4 py-3">
          <div className="min-w-0">
            <div className="truncate text-[13px] font-medium text-white" title={image.name}>{image.name}</div>
          </div>
          <div className="flex shrink-0 items-center gap-1">
            <a
              href={image.src}
              download={image.name}
              className="flex size-9 items-center justify-center rounded-lg text-white/65 hover:bg-white/10 hover:text-white"
              aria-label={`Download ${image.name}`}
              title="Download"
            >
              <Download size={17} />
            </a>
            <button type="button"
              onClick={onClose}
              className="flex size-9 items-center justify-center rounded-lg text-white/65 hover:bg-white/10 hover:text-white"
              aria-label="Close Image Preview"
            >
              <X size={19} />
            </button>
          </div>
        </header>
        <PreviewBody key={image.src} image={image} />
        {navigation && (
          <footer className="flex shrink-0 items-center justify-center gap-3 border-t border-white/10 bg-black/45 px-4 py-2">
            <button type="button" aria-label="Previous Image" title="Previous Image (Left Arrow)" aria-disabled={!navigation.previous}
              onClick={navigation.previous} className="flex size-9 items-center justify-center rounded-lg text-white hover:bg-white/10 aria-disabled:opacity-40">
              <ChevronLeft size={18} aria-hidden="true" />
            </button>
            <span role="status" aria-atomic="true" className="text-[13px] tabular-nums text-white/80">
              Image {navigation.position} of {navigation.count}
            </span>
            <button type="button" aria-label="Next Image" title="Next Image (Right Arrow)" aria-disabled={!navigation.next}
              onClick={navigation.next} className="flex size-9 items-center justify-center rounded-lg text-white hover:bg-white/10 aria-disabled:opacity-40">
              <ChevronRight size={18} aria-hidden="true" />
            </button>
          </footer>
        )}
      </div>
    </div>,
    document.body,
  );
}

function Thumbnail({ image, onPreview }: { image: PreviewImage; onPreview: () => void }) {
  const [failed, setFailed] = useState(false);
  if (failed) return null;
  return (
    <button
      type="button"
      onClick={onPreview}
      className="group/image relative block max-w-[260px] overflow-hidden rounded-lg border border-hairline/40 bg-inset text-left focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/50"
      aria-label={`Preview attached image ${image.name}`}
      title={`Preview ${image.name}`}
    >
      <img
        src={image.src}
        alt={image.name}
        loading="lazy"
        onError={() => setFailed(true)}
        className="block max-h-[220px] w-full object-cover transition-transform duration-200 group-hover/image:scale-[1.015]"
      />
      <span className="absolute right-1.5 top-1.5 flex size-7 items-center justify-center rounded-full bg-black/55 text-white opacity-0 backdrop-blur-sm transition-opacity group-hover/image:opacity-100 group-focus-visible/image:opacity-100">
        <Maximize2 size={13} />
      </span>
    </button>
  );
}

export type ReplyAttachmentMessage = { threadId: string; messageId: string };

export function AttachedFileChips({ paths, className, reply }: {
  paths: string[];
  className?: string;
  reply?: ReplyAttachmentMessage;
}) {
  if (paths.length === 0) return null;
  return (
    <div className={cn("mb-2 flex flex-wrap gap-2", className)}>
      {paths.map((path) => {
        const name = attachmentBasename(path) || "File";
        const href = reply ? replyAttachmentUrl(reply, name) : attachmentFileUrl(path);
        const extensionStart = name.lastIndexOf(".");
        const inner = reply && href ? (
          <>
            <Download size={16} className="shrink-0 text-ink-secondary" aria-hidden="true" />
            <span className="flex min-w-0 text-[13px] font-medium text-ink" title={name}>
              <span className="truncate">{name.slice(0, extensionStart)}</span>
              <span className="shrink-0">{name.slice(extensionStart)}</span>
            </span>
          </>
        ) : (
          <>
            <FileIcon size={16} className="shrink-0 text-ink-secondary" />
            <span className="min-w-0 truncate text-[13px] font-medium text-ink" title={name}>{name}</span>
          </>
        );
        const chipClass =
          "flex max-w-[220px] items-center gap-2 rounded-xl border border-hairline/40 bg-inset px-2.5 py-2 text-left hover:border-hairline hover:bg-panel";
        return href ? (
          <a
            key={path}
            href={href}
            target={reply ? undefined : "_blank"}
            download={reply ? name : undefined}
            rel="noreferrer"
            className={chipClass}
            aria-label={reply ? `Download ${name}` : `Open ${name}`}
          >
            {inner}
          </a>
        ) : (
          <div key={path} className={chipClass} title={path}>
            {inner}
          </div>
        );
      })}
    </div>
  );
}

const REPLY_ATTACHMENT_NAME =
  /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\.(?:pdf|txt|md|csv|json|zip|gz|mp3|wav|ogg|opus|m4a|aac|webm|mp4|doc|docx|xls|xlsx)$/;
const ROUTE_ID = /^[A-Za-z0-9_-]+$/;

function replyAttachmentUrl({ threadId, messageId }: ReplyAttachmentMessage, name: string): string | null {
  if (!ROUTE_ID.test(threadId) || !ROUTE_ID.test(messageId) || !REPLY_ATTACHMENT_NAME.test(name)) return null;
  return `/api/threads/${threadId}/messages/${messageId}/attachments/${name}`;
}

/** Match only the wire marker for a generated file stored on this host. */
export function replyAttachmentName(line: string): string | null {
  const path = /^<attached-file path="([^"<>]+)"[ \t]*\/?>[ \t]*$/.exec(line)?.[1];
  if (!path || path.length > 4096 || /[\p{Cc}\u2028\u2029]/u.test(path)) return null;
  const name = attachmentBasename(path);
  if (!REPLY_ATTACHMENT_NAME.test(name)) return null;
  if (path === `/api/attachments/${name}`) return name;
  // Only the generated basename reaches the chip; the server verifies the
  // actual storage root and exact message reference before serving it.
  const absolute = path.replaceAll("\\", "/");
  if (!/^(?:[A-Za-z]:)?\/(?!\/)/.test(absolute)) return null;
  const parts = absolute.split("/");
  return parts.at(-2) === "attachments" && !parts.some((part) => part === "." || part === "..") ? name : null;
}

const ConversationImageContext = createContext<((id: string) => void) | null>(null);

export function ConversationImagePreview({ messages, visible = true, children }: {
  messages: readonly Message[];
  visible?: boolean;
  children: ReactNode;
}) {
  const images = useMemo(() => conversationImages(messages), [messages]);
  const [selected, setSelected] = useState<string | null>(null);
  const index = selected === null || !visible ? -1 : images.findIndex((entry) => entry.id === selected);
  if (selected !== null && index < 0) setSelected(null);
  const image = images[index];
  const previous = images[index - 1];
  const next = images[index + 1];

  return (
    <ConversationImageContext.Provider value={setSelected}>
      {children}
      {image && (
        <AttachmentPreviewDialog image={image} onClose={() => setSelected(null)} navigation={images.length > 1 ? {
          count: images.length,
          position: index + 1,
          previous: previous ? () => setSelected(previous.id) : undefined,
          next: next ? () => setSelected(next.id) : undefined,
        } : undefined} />
      )}
    </ConversationImageContext.Provider>
  );
}

export function AttachedImageGallery({ messageId, paths, standalone, className }: {
  messageId: string;
  paths: string[];
  standalone?: boolean;
  className?: string;
}) {
  const open = useContext(ConversationImageContext);
  const images = useMemo(() => messageImages(messageId, paths), [messageId, paths]);
  const [selected, setSelected] = useState<PreviewImage | null>(null);
  if (images.length === 0) return null;
  return (
    <>
      <div className={cn("mb-2 flex flex-wrap justify-end gap-2", className)}>
        {images.map((image) => (
          <Thumbnail key={image.id} image={image} onPreview={() => {
            if (open && !standalone) open(image.id);
            else setSelected(image);
          }} />
        ))}
      </div>
      {selected && images.some((image) => image.src === selected.src) && (
        <AttachmentPreviewDialog image={selected} onClose={() => setSelected(null)} />
      )}
    </>
  );
}
