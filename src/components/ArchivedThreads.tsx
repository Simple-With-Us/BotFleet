import { Archive, ArchiveRestore } from "lucide-react";
import { cn } from "@/lib/cn";

type ThreadName = { threadId: string; title: string; supportsThreadArchive?: true };

export function ThreadArchiveButton({
  title,
  archived,
  blocked,
  onClick,
}: {
  title: string;
  archived: boolean;
  blocked?: boolean;
  onClick: () => void;
}) {
  const action = archived ? "Restore" : "Archive";
  const Icon = archived ? ArchiveRestore : Archive;
  return (
    <button
      type="button"
      aria-label={`${action} ${title || "thread"}`}
      title={blocked ? "Finish the turn or answer its request before archiving" : `${action} Thread`}
      disabled={blocked}
      onClick={onClick}
      className="shrink-0 rounded p-1 text-ink-secondary hover:bg-raised hover:text-ink disabled:opacity-40"
    >
      <Icon size={13} aria-hidden="true" />
    </button>
  );
}

export function ArchivedThreads({
  threads,
  shownThreadId,
  onView,
  onRestore,
  popover = false,
}: {
  threads: ThreadName[];
  shownThreadId: string;
  onView: (threadId: string) => void;
  onRestore: (threadId: string) => void;
  popover?: boolean;
}) {
  if (!threads.length) return null;
  return (
    <details className={cn("relative shrink-0", popover && "border-l border-hairline/40")}>
      <summary className="cursor-pointer rounded px-2.5 py-1.5 text-[12px] text-ink-secondary hover:bg-raised hover:text-ink">
        Archived ({threads.length})
      </summary>
      <ul
        aria-label="Archived Conversations"
        className={cn(
          "max-h-64 overflow-y-auto rounded-lg bg-card p-1",
          popover && "absolute right-0 top-full z-30 w-64 border border-hairline/50 shadow-xl",
        )}
      >
        {threads.map((thread) => (
          <li key={thread.threadId} className="flex items-center gap-1">
            <button
              type="button"
              onClick={() => onView(thread.threadId)}
              aria-current={thread.threadId === shownThreadId ? "true" : undefined}
              title={`Read ${thread.title || "Untitled"}`}
              className="min-w-0 flex-1 truncate rounded px-2 py-1 text-left text-[13px] text-ink hover:bg-raised"
            >
              {thread.title || "Untitled"}
            </button>
            {thread.supportsThreadArchive === true && (
              <ThreadArchiveButton title={thread.title} archived onClick={() => onRestore(thread.threadId)} />
            )}
          </li>
        ))}
      </ul>
    </details>
  );
}
