import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { FileText, X } from "lucide-react";
import { FILE_COMMENT_LIMITS, type FileComment } from "../../shared/file-comment";
import {
  attachedDocuments,
  buildDocumentComment,
  EMPTY_DOCUMENT_DRAFT,
  FileCommentRefused,
  readAttachedDocument,
  selectedDocumentText,
  type AttachedDocument,
  type DocumentDraft,
  type DocumentFeedbackTarget,
} from "@/lib/document-feedback";
import { useStore, type Message } from "@/state/store";

type LoadedDocument = { status: "loading" } | { status: "ready"; text: string } | { status: "failed"; message: string };

function errorMessage(error: Error | undefined, fallback: string): string {
  if (error instanceof DOMException && error.name === "AbortError") return "The connection changed.\u00A0 Try again when it reconnects.";
  return error?.message || fallback;
}

export function useConversationDocuments(messages: Message[], threadId: string) {
  const { documentFeedback } = useStore();
  const documents = useMemo(() => attachedDocuments(messages), [messages]);
  const [view, setView] = useState<{ threadId: string; path: string } | null>(null);
  const opened = view?.threadId === threadId ? documents.find((document) => document.path === view.path) : undefined;
  const choose = (path: string) => setView({ threadId, path });
  const close = () => setView(null);
  const toggle = () => {
    const latest = documents.at(-1);
    if (opened) close();
    else if (latest) choose(latest.path);
  };
  return { documents, opened, enabled: Boolean(documentFeedback && documents.length), toggle, choose, close };
}

export function AttachedDocumentsButton({ open, onClick }: { open: boolean; onClick: () => void }) {
  return (
    <button type="button" title="Attached Documents" aria-label="Attached Documents" aria-expanded={open}
      onClick={onClick} className="rounded-md p-1.5 text-ink-secondary hover:bg-raised hover:text-ink">
      <FileText size={18} aria-hidden="true" />
    </button>
  );
}

export function FileCommentText({ comments }: { comments?: FileComment[] }) {
  return Array.isArray(comments) && comments.map((comment, index) => (
    <div key={`${comment.name}-${index}`} className="mt-2 border-l border-hairline pl-2 text-[13px] [overflow-wrap:anywhere]">
      <blockquote className="line-clamp-4 text-ink-secondary">{comment.quote}</blockquote>
      <p>{comment.note}</p>
    </div>
  ));
}

export function DocumentFeedbackPane({
  target,
  document: attachment,
  documents,
  canComment,
  onChoose,
  onClose,
}: {
  target: DocumentFeedbackTarget;
  document: AttachedDocument;
  documents: AttachedDocument[];
  canComment: boolean;
  onChoose: (path: string) => void;
  onClose: () => void;
}) {
  const { documentFeedback: session } = useStore();
  const draftKey = JSON.stringify([target.kind, target.id, target.threadId, attachment.path]);
  const [draft, setDraft] = useState(() => session?.drafts.get(draftKey) ?? EMPTY_DOCUMENT_DRAFT);
  const [loaded, setLoaded] = useState<LoadedDocument>({ status: "loading" });
  const [attempt, setAttempt] = useState(0);
  const [sending, setSending] = useState(false);
  const [status, setStatus] = useState("");
  const [selectionTooLong, setSelectionTooLong] = useState(false);
  const pendingSend = useRef<AbortController | null>(null);

  useLayoutEffect(() => () => pendingSend.current?.abort(), []);
  useEffect(() => {
    if (!session) return;
    const request = new AbortController();
    const signal = session.signal(request.signal);
    setLoaded({ status: "loading" });
    const read = async () => {
      try {
        const text = await readAttachedDocument(attachment.name, signal);
        signal.throwIfAborted();
        setLoaded({ status: "ready", text });
      } catch (error) {
        if (!request.signal.aborted) {
          setLoaded({ status: "failed", message: errorMessage(error instanceof Error ? error : undefined, "Could not open this document.") });
        }
      }
    };
    void read();
    return () => request.abort();
  }, [attachment.name, attempt, session]);

  const saveDraft = (next: DocumentDraft) => {
    if (next.note || next.selection) session?.drafts.set(draftKey, next);
    else session?.drafts.delete(draftKey);
    setDraft(next);
  };
  const select = (start: number, end: number) => {
    if (!canComment || sending || loaded.status !== "ready" || start === end) return;
    const next = selectedDocumentText(loaded.text, start, end);
    if (!next) return;
    const tooLong = next.length > FILE_COMMENT_LIMITS.maxQuote;
    setSelectionTooLong(tooLong);
    if (next.offset === draft.selection?.offset && next.length === draft.selection.length && next.quote === draft.selection.quote) return;
    saveDraft({ note: draft.note, selection: tooLong ? undefined : next });
    setStatus("");
  };
  const comment = loaded.status === "ready" ? buildDocumentComment(attachment, loaded.text, draft) : undefined;
  const send = async () => {
    if (!session || !canComment || !comment || selectionTooLong || pendingSend.current) return;
    const request = new AbortController();
    pendingSend.current = request;
    try {
      const signal = session.signal(request.signal);
      const requestId = draft.requestId ?? crypto.getRandomValues(new Uint32Array(4)).join("-");
      const submitted = { ...draft, requestId };
      saveDraft(submitted);
      setSending(true);
      setStatus("");
      await session.submit({ target, comment, requestId, signal });
      signal.throwIfAborted();
      if (!request.signal.aborted && session.drafts.get(draftKey) === submitted) {
        saveDraft(EMPTY_DOCUMENT_DRAFT);
        setStatus("Feedback Submitted");
      }
    } catch (error) {
      if (!request.signal.aborted) {
        if (error instanceof FileCommentRefused) saveDraft({ note: draft.note, selection: draft.selection });
        setStatus(errorMessage(error instanceof Error ? error : undefined, "Could not send feedback."));
      }
    } finally {
      if (!request.signal.aborted) {
        pendingSend.current = null;
        setSending(false);
      }
    }
  };

  return (
    <aside aria-label="Document Feedback" className="absolute inset-0 z-30 flex min-h-0 min-w-0 flex-col gap-3 border-l border-hairline bg-panel p-4 @[45rem]/chat-document:relative @[45rem]/chat-document:w-[min(42%,26rem)]">
      <header className="flex shrink-0 items-center justify-between gap-2">
        <h2 className="text-[15px] font-semibold text-ink">Attached Documents</h2>
        <button type="button" title="Close Document" aria-label="Close Document" onClick={onClose} className="rounded p-1 text-ink-secondary hover:bg-raised hover:text-ink">
          <X size={16} aria-hidden="true" />
        </button>
      </header>
      {documents.length > 1 ? (
        <select aria-label="Attached Document" className="min-w-0 shrink-0 rounded border border-hairline bg-card p-1 text-[13px] text-ink" value={attachment.path} onChange={(event) => onChoose(event.target.value)}>
          {documents.map((document) => <option key={document.path} value={document.path}>{document.name}</option>)}
        </select>
      ) : <p className="shrink-0 truncate text-[13px] text-ink-secondary" title={attachment.name}>{attachment.name}</p>}
      {loaded.status === "loading" && <p role="status" className="text-[13px] text-ink-secondary">Opening Document…</p>}
      {loaded.status === "failed" && (
        <div role="status" className="text-[13px] text-ink-secondary">
          <p>{loaded.message}</p>
          <button type="button" onClick={() => setAttempt((value) => value + 1)} className="mt-2 rounded border border-hairline px-2 py-1 text-ink">Try Again</button>
        </div>
      )}
      {loaded.status === "ready" && (
        <textarea
          aria-label="Document Text"
          className="min-h-24 flex-1 resize-none rounded-lg border border-hairline bg-card p-3 font-mono text-[13px] leading-relaxed text-ink"
          spellCheck={false}
          readOnly
          value={loaded.text}
          onSelect={(event) => select(event.currentTarget.selectionStart, event.currentTarget.selectionEnd)}
        />
      )}
      {canComment && (
        <form className="flex shrink-0 flex-col gap-2" onSubmit={(event) => {
          event.preventDefault();
          // A failure in setup or error handling must never expose the draft in a log.
          void send().catch(() => setStatus("Could not send feedback."));
        }}>
          <div className="min-w-0 text-[12px] text-ink-secondary" aria-live="polite">
            {selectionTooLong ? "Select a shorter passage." : draft.selection ? (
              <blockquote className="line-clamp-2 whitespace-pre-wrap border-l border-hairline pl-2 [overflow-wrap:anywhere]">{draft.selection.quote}</blockquote>
            ) : "Select a passage to quote."}
          </div>
          <label className="flex flex-col gap-1 text-[13px] text-ink">
            Feedback
            <textarea maxLength={FILE_COMMENT_LIMITS.maxNote} value={draft.note} disabled={sending} rows={3}
              onChange={(event) => saveDraft({ note: event.target.value, selection: draft.selection })}
              className="resize-none rounded-lg border border-hairline bg-card p-2 text-[13px] text-ink" />
          </label>
          <div className="flex flex-wrap items-center justify-between gap-2">
            <span role="status" className="text-[12px] text-ink-secondary">{status}</span>
            <button type="submit" disabled={!comment || sending || selectionTooLong} className="ml-auto rounded-lg bg-accent px-3 py-1.5 text-[13px] font-medium text-white disabled:opacity-50">
              {sending ? "Sending…" : "Send Feedback"}
            </button>
          </div>
        </form>
      )}
    </aside>
  );
}
