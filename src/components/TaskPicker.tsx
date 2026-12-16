// Separate task contexts for a bot or a channel.
//
// One endless thread per bot means every job contaminates the next, and
// the only clean slate is a second bot. A task is a real boundary — its
// own transcript and its own provider session — so sensitive work, a
// long job and a quick question can sit side by side under one bot.
import { keepCompositionKey } from "@/lib/composition-key";
import { useEffect, useRef, useState } from "react";
import { Check, ChevronDown, Eye, Pencil, Plus, Trash2 } from "lucide-react";
import { useStore, formatTime, getConversationMode, type Bot, type Group, type Task } from "@/state/store";
import { allowsMultipleBotThreads } from "../../shared/conversation-mode";
import { cn } from "@/lib/cn";
import { COMPACT_BUBBLE } from "@/lib/compact-chip";
import { formatTokens } from "@/lib/format-tokens";
import { nextRename } from "@/lib/rename";
import { ArchivedThreads, ThreadArchiveButton } from "./ArchivedThreads";
import { archiveBlocked, partitionThreadArchive } from "@/lib/thread-archive";
import { isThreadArchived } from "../../shared/thread-archive";

/** Click-to-switch used to close this menu immediately, which unmounted the
 * row before a double-click (or right-click) could start a rename. Linger
 * just long enough for the second click to land; rename cancels the close. */
export const TASK_PICKER_DISMISS_MS = 500;

export const TASK_RENAME_HINT = "Click to switch · double-click or right-click to rename";

/** Decide what a pointer event on a task row should do. The click that
 * accompanies a dblclick (detail >= 2) must not switch/close — that is
 * what used to eat the advertised rename. */
export function taskPickerPointerIntent(
  type: string,
  detail = 1,
): "select" | "rename" | "ignore" {
  if (type === "dblclick" || type === "contextmenu") return "rename";
  if (type === "click" && detail >= 2) return "ignore";
  if (type === "click") return "select";
  return "ignore";
}

/** What picking a thread row or tab means.  Browsing is passive: while
 * the bot works, picking another thread only *views* it — becoming the
 * execution target (`switch`) stays gated on the turn finishing, and
 * picking the active thread while a view is in effect returns to it
 * (`viewActive`).  Without a view affordance (`canView` false, e.g.
 * channels) busy picking stays `none`, exactly as before. */
export function threadPickIntent(input: {
  busy: boolean;
  active: boolean;
  viewing: boolean;
  canView: boolean;
  archived?: boolean;
}): "switch" | "view" | "viewActive" | "none" {
  if (input.archived) return input.canView ? "view" : "none";
  if (input.active) return input.canView && input.viewing ? "viewActive" : "none";
  if (input.busy) return input.canView ? "view" : "none";
  return "switch";
}

/** Quiet per-task token tally — input+output combined, because one honest
 * total reads faster than a split; the split lives in the hover title. */
function TaskUsage({ usage }: { usage: Task["usage"] }) {
  if (!usage) return null;
  const label = formatTokens(usage.input + usage.output);
  if (!label) return null;
  return (
    <span title={`${usage.input.toLocaleString()} in · ${usage.output.toLocaleString()} out`}>
      {" · "}
      {label}
    </span>
  );
}

type PickerTask = Pick<Task, "threadId" | "title" | "createdAt" | "archivedAt" | "supportsThreadArchive"> & { usage?: Task["usage"] };

function ConversationTaskPicker({
  threadId,
  tasks,
  busy,
  onNew,
  onSwitch,
  onRename,
  onDelete,
  viewedThreadId,
  onView,
  onArchive,
  isArchiveBlocked,
}: {
  threadId: string;
  tasks: PickerTask[];
  busy: boolean;
  onNew?: () => void;
  onSwitch: (threadId: string) => void;
  onRename: (threadId: string, title: string) => void;
  onDelete: (threadId: string) => void;
  /** The thread open for reading when it is not the active one. */
  viewedThreadId?: string | null;
  /** Open a thread for reading only; null returns to the active one. */
  onView?: (threadId: string | null) => void;
  onArchive?: (threadId: string, archived: boolean) => void;
  isArchiveBlocked?: (threadId: string) => boolean;
}) {
  const [open, setOpen] = useState(false);
  const [renaming, setRenaming] = useState<string | null>(null);
  const [draft, setDraft] = useState("");
  const ref = useRef<HTMLDivElement>(null);
  const dismissTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const finishingRename = useRef(false);

  const shownThreadId = viewedThreadId ?? threadId;
  const current = tasks.find((t) => t.threadId === shownThreadId);
  const { visible, archived } = onArchive
    ? partitionThreadArchive(tasks, shownThreadId)
    : { visible: tasks, archived: [] };

  const clearDismiss = () => {
    if (dismissTimer.current) {
      clearTimeout(dismissTimer.current);
      dismissTimer.current = null;
    }
  };

  const closeMenu = () => {
    clearDismiss();
    setRenaming(null);
    setOpen(false);
  };

  const queueDismiss = () => {
    clearDismiss();
    dismissTimer.current = setTimeout(() => {
      dismissTimer.current = null;
      setRenaming(null);
      setOpen(false);
    }, TASK_PICKER_DISMISS_MS);
  };

  const startRename = (task: Task) => {
    clearDismiss();
    finishingRename.current = false;
    setDraft(task.title);
    setRenaming(task.threadId);
  };

  useEffect(() => () => {
    if (dismissTimer.current) clearTimeout(dismissTimer.current);
  }, []);

  useEffect(() => {
    if (!open) {
      if (dismissTimer.current) {
        clearTimeout(dismissTimer.current);
        dismissTimer.current = null;
      }
      setRenaming(null);
      return;
    }
    const onDown = (e: MouseEvent) => {
      // SAFETY: a mousedown target inside a document is always a DOM Node
      if (!ref.current?.contains(e.target as Node)) {
        if (dismissTimer.current) {
          clearTimeout(dismissTimer.current);
          dismissTimer.current = null;
        }
        setRenaming(null);
        setOpen(false);
      }
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      if (renaming) return;
      if (dismissTimer.current) {
        clearTimeout(dismissTimer.current);
        dismissTimer.current = null;
      }
      setRenaming(null);
      setOpen(false);
    };
    window.addEventListener("mousedown", onDown);
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("mousedown", onDown);
      window.removeEventListener("keydown", onKey);
    };
  }, [open, renaming]);

  // a bot that has only ever done one thing doesn't need a switcher yet —
  // just the button that gives it a second context
  const hasArchiveMenu = Boolean(onArchive && (current?.supportsThreadArchive === true || archived.length > 0));
  if (tasks.length <= 1 && !hasArchiveMenu) {
    return (
      <button
        type="button"
        onClick={onNew}
        disabled={busy}
        title={busy ? "Let this turn finish first" : "New task — a fresh conversation"}
        className={cn(
          "flex items-center gap-1 rounded-full border border-hairline/40 px-2.5 py-1 text-[12.5px] text-ink-secondary hover:bg-raised hover:text-ink disabled:opacity-40",
          COMPACT_BUBBLE,
        )}
      >
        <Plus size={12} className="@max-4xl/chathead:size-[14px]" />
        <span className="@max-4xl/chathead:hidden">Task</span>
      </button>
    );
  }

  const commitRename = (threadId: string, save: boolean) => {
    // Escape unmounts the input, which fires blur. Without this guard the
    // blur would save the draft the user just cancelled.
    if (finishingRename.current) return;
    finishingRename.current = true;
    const currentTitle = tasks.find((task) => task.threadId === threadId)?.title ?? "";
    const title = save ? nextRename(currentTitle, draft) : null;
    setRenaming(null);
    if (title) onRename(threadId, title);
  };

  // the picker button stays as-is — a token count next to a truncated title
  // and count would crowd it; the open task's tally rides the hover title
  const u = current?.usage;
  const currentLabel = u ? formatTokens(u.input + u.output) : null;
  // the button clips the title (and hides it entirely when folded), so the
  // hover leads with the whole task name before the tally
  const currentTitle = current?.title ?? "Task";
  const switchTitle =
    u && currentLabel
      ? `${currentTitle} · Switch Task · ${currentLabel} (${u.input.toLocaleString()} in · ${u.output.toLocaleString()} out)`
      : `${currentTitle} · Switch Task`;

  return (
    <div className="relative" ref={ref}>
      <button
        type="button"
        onClick={() => {
          if (open) closeMenu();
          else setOpen(true);
        }}
        title={switchTitle}
        className={cn(
          "flex max-w-[220px] items-center gap-1.5 rounded-full border border-hairline/40 px-2.5 py-1 text-[12.5px] text-ink-secondary hover:bg-raised hover:text-ink",
          COMPACT_BUBBLE,
        )}
      >
        <span className="truncate @max-4xl/chathead:hidden">{current?.title ?? "Task"}</span>
        {/* folded: just the count in the bubble — the title rides the tooltip */}
        <span className="shrink-0 tabular-nums opacity-60 @max-4xl/chathead:opacity-100">{visible.length}</span>
        <ChevronDown size={12} className="shrink-0 @max-4xl/chathead:hidden" />
      </button>

      {open && (
        <div className="absolute right-0 top-full z-40 mt-1 w-[300px] overflow-hidden rounded-xl border border-hairline/50 bg-card py-1 shadow-2xl shadow-black/50">
          <div className="max-h-[320px] overflow-y-auto">
            {visible.map((task) => {
              const active = task.threadId === threadId;
              const viewed = Boolean(viewedThreadId && task.threadId === viewedThreadId && !active);
              const taskArchived = Boolean(onArchive) && isThreadArchived(task.archivedAt);
              const canRename = !taskArchived && renaming === task.threadId;
              return (
                <div
                  key={task.threadId}
                  data-viewed-thread={viewed ? "true" : undefined}
                  className={cn("group flex items-center gap-2 px-2.5 py-2", active ? "bg-raised/60" : "hover:bg-raised/40")}
                >
                  {viewed ? (
                    <Eye size={13} className="shrink-0 text-ink-secondary" />
                  ) : (
                    <Check size={13} className={cn("shrink-0", active ? "text-accent" : "opacity-0")} />
                  )}
                  {canRename ? (
                    <input
                      autoFocus
                      value={draft}
                      maxLength={80}
                      aria-label="Rename Task"
                      onFocus={(e) => e.currentTarget.select()}
                      onChange={(e) => setDraft(e.target.value)}
                      onClick={(e) => e.stopPropagation()}
                      onMouseDown={(e) => e.stopPropagation()}
                      onBlur={() => commitRename(task.threadId, true)}
                      onKeyDown={(e) => {
                        if (keepCompositionKey(e)) return;
                        if (e.key === "Enter") {
                          e.preventDefault();
                          e.stopPropagation();
                          commitRename(task.threadId, true);
                        }
                        if (e.key === "Escape") {
                          e.preventDefault();
                          e.stopPropagation();
                          commitRename(task.threadId, false);
                        }
                      }}
                      className="min-w-0 flex-1 rounded bg-inset px-1.5 py-0.5 text-[13px] text-ink focus:outline-none"
                    />
                  ) : (
                    <button
                      type="button"
                      onClick={(e) => {
                        if (taskPickerPointerIntent("click", e.detail) !== "select") return;
                        const intent = threadPickIntent({
                          busy,
                          active,
                          viewing: Boolean(viewedThreadId && viewedThreadId !== threadId),
                          canView: Boolean(onView),
                          archived: taskArchived,
                        });
                        if (intent === "switch") onSwitch(task.threadId);
                        else if (intent === "view") onView?.(task.threadId);
                        else if (intent === "viewActive") onView?.(null);
                        // intent "none" stays a no-op: without a view
                        // affordance a busy row must not switch, exactly
                        // like the tabs, which have no such fallback.
                        queueDismiss();
                      }}
                      onDoubleClick={(e) => {
                        e.preventDefault();
                        e.stopPropagation();
                        if (!taskArchived) startRename(task);
                      }}
                      onContextMenu={(e) => {
                        e.preventDefault();
                        e.stopPropagation();
                        if (!taskArchived) startRename(task);
                      }}
                      className="min-w-0 flex-1 text-left"
                      title={taskArchived ? `${task.title} · Archived` : task.title ? `${task.title} · ${TASK_RENAME_HINT}` : TASK_RENAME_HINT}
                    >
                      <div className="truncate text-[13px] text-ink">{task.title}</div>
                      <div className="text-[11px] text-ink-secondary">
                        {formatTime(task.createdAt)}
                        <TaskUsage usage={task.usage} />
                        {viewed ? " · Viewing" : null}
                        {taskArchived ? " · Archived" : null}
                      </div>
                    </button>
                  )}
                  {onArchive && task.supportsThreadArchive === true && !canRename && (
                    <ThreadArchiveButton
                      title={task.title}
                      archived={taskArchived}
                      blocked={!taskArchived && (isArchiveBlocked?.(task.threadId) ?? (busy && active))}
                      onClick={() => onArchive(task.threadId, !taskArchived)}
                    />
                  )}
                  {!taskArchived && !canRename && (
                    <button
                      type="button"
                      onClick={() => startRename(task)}
                      aria-label={`Rename ${task.title}`}
                      title="Rename this task"
                      className="rounded p-1 text-ink-secondary opacity-0 hover:bg-raised hover:text-ink focus-visible:opacity-100 group-hover:opacity-100"
                    >
                      <Pencil size={13} />
                    </button>
                  )}
                  {!taskArchived && <button
                    type="button"
                    onClick={() => onDelete(task.threadId)}
                    disabled={busy && active}
                    aria-label="Delete Task"
                    title="Delete this task and its conversation"
                    className="rounded p-1 text-ink-secondary opacity-0 hover:bg-raised hover:text-danger group-hover:opacity-100 disabled:opacity-20"
                  >
                    <Trash2 size={13} />
                  </button>}
                </div>
              );
            })}
            {onArchive && onView && (
              <ArchivedThreads
                threads={archived}
                shownThreadId={shownThreadId}
                onView={(id) => { onView(id); closeMenu(); }}
                onRestore={(id) => onArchive(id, false)}
              />
            )}
          </div>
          {onNew && (
            <button
              type="button"
              onClick={() => {
                onNew();
                closeMenu();
              }}
              disabled={busy}
              className="mt-1 flex w-full items-center gap-2 border-t border-hairline/40 px-3 py-2 text-left text-[13px] text-ink hover:bg-raised/50 disabled:opacity-40"
            >
              <Plus size={13} className="text-ink-secondary" /> New task
            </button>
          )}
        </div>
      )}
    </div>
  );
}

export function TaskPicker({ bot }: { bot: Bot }) {
  const { state, dispatch } = useStore();
  return (
    <ConversationTaskPicker
      threadId={bot.threadId}
      tasks={bot.tasks ?? []}
      busy={Boolean(bot.busy)}
      onNew={allowsMultipleBotThreads(getConversationMode(state.config))
          ? () => dispatch({ type: "requestNewTask", botId: bot.id }) : undefined}
      onSwitch={(threadId) => dispatch({ type: "switchTask", botId: bot.id, threadId })}
      onRename={(threadId, title) => dispatch({ type: "renameTask", botId: bot.id, threadId, title })}
      onDelete={(threadId) => dispatch({ type: "deleteTask", botId: bot.id, threadId })}
      viewedThreadId={
        state.viewedThreadId && (bot.tasks ?? []).some((task) => task.threadId === state.viewedThreadId)
          ? state.viewedThreadId
          : null
      }
      onView={(threadId) => dispatch({ type: "viewThread", botId: bot.id, threadId })}
      onArchive={(threadId, archived) => dispatch({ type: "archiveTask", botId: bot.id, threadId, archived })}
      isArchiveBlocked={(threadId) => archiveBlocked(bot, threadId, state.routineRuns)}
    />
  );
}

/** The same task affordance in a channel. DMs never render it because their
 * transcript is the private bot-to-bot exchange rather than user work. */
export function GroupTaskPicker({ group }: { group: Group }) {
  const { dispatch } = useStore();
  return (
    <ConversationTaskPicker
      threadId={group.threadId}
      tasks={group.tasks ?? []}
      busy={Boolean(group.busyBotId)}
      onNew={() => dispatch({ type: "newGroupTask", groupId: group.id })}
      onSwitch={(threadId) => dispatch({ type: "switchGroupTask", groupId: group.id, threadId })}
      onRename={(threadId, title) => dispatch({ type: "renameGroupTask", groupId: group.id, threadId, title })}
      onDelete={(threadId) => dispatch({ type: "deleteGroupTask", groupId: group.id, threadId })}
    />
  );
}
