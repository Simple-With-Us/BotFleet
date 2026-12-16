// Double-click a title to rename it in place. Settings still exists for
// the rest of the profile — this is just the fast path for the name.
import { keepCompositionKey } from "@/lib/composition-key";
import { useEffect, useState } from "react";
import { Pencil } from "lucide-react";

import { nextRename } from "@/lib/rename";
import { cn } from "@/lib/cn";
import { BOT_PROFILE_LIMITS } from "../../shared/bot-profile";

export function RenameTitle({
  value,
  onCommit,
  onEditingChange,
  onActivate,
  showEditButton = false,
  embedded = false,
  className,
  inputClassName,
}: {
  value: string;
  onCommit: (next: string) => void;
  onEditingChange?: (editing: boolean) => void;
  /** Optional single-click action for locations where the title opens a profile or selects. */
  onActivate?: () => void;
  /** Preserve deliberate inline rename beside an onActivate title. */
  showEditButton?: boolean;
  /** When embedded inside an outer interactive row or button, avoid nested role="button"/tabIndex. */
  embedded?: boolean;
  className?: string;
  inputClassName?: string;
}) {
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState(value);

  useEffect(() => {
    if (!editing) setDraft(value);
  }, [value, editing]);

  const setMode = (next: boolean) => {
    setEditing(next);
    onEditingChange?.(next);
  };

  const finish = (save: boolean) => {
    const next = save ? nextRename(value, draft) : null;
    setMode(false);
    if (next) onCommit(next);
    else setDraft(value);
  };

  if (editing) {
    return (
      <input
        autoFocus
        value={draft}
        maxLength={BOT_PROFILE_LIMITS.name}
        aria-label="Rename"
        onFocus={(event) => event.currentTarget.select()}
        onChange={(event) => setDraft(event.target.value)}
        onBlur={() => finish(true)}
        onClick={(event) => event.stopPropagation()}
        onKeyDown={(event) => {
          if (keepCompositionKey(event)) return;
          if (event.key === "Enter") {
            event.preventDefault();
            event.stopPropagation();
            finish(true);
          }
          if (event.key === "Escape") {
            event.preventDefault();
            event.stopPropagation();
            finish(false);
          }
        }}
        className={cn("min-w-0 bg-transparent text-ink focus:outline-none", inputClassName)}
      />
    );
  }

  const startRename = (event: { preventDefault(): void; stopPropagation(): void }) => {
    event.preventDefault();
    event.stopPropagation();
    setDraft(value);
    setMode(true);
  };

  if (showEditButton) {
    return (
      <span className="flex min-w-0 items-center gap-0.5">
        {onActivate ? (
          <button
            type="button"
            onClick={onActivate}
            aria-label={`Open ${value}'s Profile`}
            className={cn("min-w-0 truncate text-left", className)}
            // callers pass a truncating className, so the hover has to carry
            // the whole name as well as the action
            title={`${value} · Open Bot Profile`}
          >
            {value}
          </button>
        ) : (
          <span className={cn("min-w-0 truncate", className)} title={value}>{value}</span>
        )}
        <button
          type="button"
          onClick={startRename}
          aria-label={`Rename ${value}`}
          title="Rename Bot"
          className="flex size-10 shrink-0 items-center justify-center rounded text-ink-secondary opacity-70 hover:bg-raised hover:text-ink hover:opacity-100"
        >
          <Pencil size={12} aria-hidden="true" />
        </button>
      </span>
    );
  }

  if (embedded) {
    return (
      <span
        className={cn("cursor-pointer select-none", className)}
        title={`${value} · Double-click to rename`}
        onClick={(e) => {
          e.stopPropagation();
          onActivate?.();
        }}
        onDoubleClick={startRename}
      >
        {value}
      </span>
    );
  }

  return (
    <span
      className={cn("cursor-text", className)}
      title={`${value} · Double-click to rename`}
      tabIndex={0}
      role="button"
      aria-label={`Rename ${value}`}
      onDoubleClick={startRename}
      onKeyDown={(event) => {
        if (keepCompositionKey(event)) return;
        if (event.key === "Enter" || event.key === " ") {
          startRename(event);
        }
      }}
    >
      {value}
    </span>
  );
}
