import { keepCompositionKey } from "@/lib/composition-key";
import { ProviderMark } from "./ProviderIcons";
import { DispatchedModelMark } from "./DispatchedModelMark";

// A room: several bots + you in one shared thread. The sidebar and call view
// carry the personality; avatars inside the room stay still so a busy group
// does not become a wall of competing motion. Plain messages go to the room's
// default responder; @mentions override that routing.
import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { ArrowDown, Check, ChevronDown, Folder, FolderOpen, Loader2, MessageSquareReply, Pin, PinOff, Plus, Search, SlidersHorizontal, X } from "lucide-react";
import {
  api,
  useStore,
  useStreaming,
  formatTime,
  type Bot,
  type Group,
  type GroupDefaultResponder,
  type Message,
} from "@/state/store";
import { BotMascot } from "./Avatar";
import { TurnPresence } from "./TurnPresence";
import { showToolCallsEnabled, summarizeToolCallsEnabled } from "@/lib/feature-flags";
import { normalizeState } from "@/lib/mascot";
import { effectiveDefaultResponder, groupResponseHint } from "@/lib/group-routing";
import { ChatMarkdown } from "./ChatMarkdown";
import { MentionText } from "./MentionText";
import { Composer } from "./Composer";
import { UpdateDrainNotice } from "./UpdateDrainNotice";
import { ErrorRow, TurnErrorAnnouncement, latestTurnErrorMessage } from "./ErrorRow";
import { ChatFindBar } from "./ChatFindBar";
import { GroupThreadTabs } from "./ThreadTabs";
import { ReplyQuote } from "./ReplyQuote";
import { ConnectorCard } from "./ConnectorCard";
import { SecretRequestCard } from "./SecretRequestCard";
import { SignInRequestCard } from "./SignInRequestCard";
import { AttachedFileChips, AttachedImageGallery, ConversationImagePreview } from "./AttachmentPreview";
import { AttachedDocumentsButton, DocumentFeedbackPane, FileCommentText, useConversationDocuments } from "./DocumentFeedbackPane";
import { GroupCallButton, GroupCallOverlay } from "./GroupCallView";
import { ReactionBar, ReactionChips } from "./Reactions";
import { CopyButton } from "./CopyButton";
import { ApprovalCard } from "./ApprovalCard";
import { ManageMembersPanel } from "./ManageMembersPanel";
import { groupActivityRuns, nestHelperSteps } from "@/lib/activity-runs";
import { ActivityRun } from "./ActivityRun";
import { HelperCard } from "./HelperCard";
import { isHelperRow, runningHelperCount } from "../../shared/helpers";
import { ToolLine } from "./ToolLine";
import { JobFinishedRow, JobsMenu } from "./JobsMenu";
import { useDesktopCapabilities } from "./DesktopCapabilities";
import { cn } from "@/lib/cn";
import { useFocusMessage } from "@/lib/focus-message";
import { shortPath } from "@/lib/short-path";
import { BOTTOM_FOLLOW_THRESHOLD, shouldResumeBottomFollow } from "@/lib/bottom-follow";
import { showWorkingDots } from "@/lib/turn-tail";
import { liveActivityLabel } from "@/lib/live-activity";
import { botActivityLocation } from "@/lib/sidebar-activity";
import { modelChip } from "@/lib/model-chip";
import { splitAttachedImages } from "@/lib/composer-attachments";
import {
  TRANSCRIPT_WINDOW_SIZE,
  expandDisplayWindowStart,
  focusWindowRange,
  hiddenDisplayCount,
  resolveTranscriptWindow,
  tailDisplayWindowStart,
} from "@/lib/transcript-window";

function dayLabel(at: number): string {
  const d = new Date(at);
  const now = new Date();
  const startOfDay = (x: Date) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
  const diffDays = Math.round((startOfDay(now) - startOfDay(d)) / 86_400_000);
  if (diffDays === 0) return "Today";
  if (diffDays === 1) return "Yesterday";
  return d.toLocaleDateString([], { weekday: "short", month: "short", day: "numeric" });
}

/** One finished tool step in a room. Same pill the 1:1 chat uses, minus the
 * status glyph — a room reads as a conversation, not a build log. */
/** A room's step reads exactly like a chat's: same row, same vocabulary.
 * The sender is already named by the cluster label above it. */
function RoomToolChip({ message }: { message: Message }) {
  if (!message.tool) return null;
  if (isHelperRow(message)) return <HelperCard message={message} />;
  return <ToolLine message={message} actor={message.from?.name} />;
}

/** 16px bot + name, shown once per sender cluster. */
function ClusterLabel({ bot, name, color }: { bot?: Bot; name: string; color: string }) {
  return (
    <div className="mt-1 flex items-center gap-1.5 pl-0.5">
      <BotMascot
        color={(bot?.color ?? color) as Bot["color"]}
        state={normalizeState(bot?.mascotExpression) ?? "happy"}
        size={16}
        motion="none"
        motionKey={0}
        animated={false}
      />
      <span className="text-[11px] font-medium text-ink-secondary">{name}</span>
    </div>
  );
}

/** Pin toggle for the conversation and pin displayed at render time. */
function PinToggle({ group, message }: { group: Group; message: Message }) {
  const { dispatch } = useStore();
  if (!group.supportsScopedMessagePins) return null;
  const pinned = group.pinnedMessageId === message.id;
  return (
    <button
      onClick={() =>
        dispatch({
          type: "setGroupMessagePin",
          groupId: group.id,
          threadId: group.threadId,
          pinnedMessageId: pinned ? null : message.id,
          expectedPinnedMessageId: group.pinnedMessageId ?? null,
        })
      }
      aria-label={pinned ? "Unpin message" : "Pin message"}
      className="rounded-md p-1.5 text-ink-secondary opacity-0 transition-opacity hover:bg-raised hover:text-ink focus-visible:opacity-100 group-hover:opacity-100 group-focus-within:opacity-100"
      title={pinned ? "Unpin this message" : "Pin this message to the top of the channel"}
    >
      {pinned ? <PinOff size={14} /> : <Pin size={14} />}
    </button>
  );
}

function GroupTextRow({
  m,
  user,
  group,
  transcript,
  members,
  onReply,
  attachedImages,
}: {
  m: Message;
  user: boolean;
  group: Group;
  transcript: Message[];
  members: Bot[];
  onReply: (message: Message) => void;
  attachedImages: ReturnType<typeof splitAttachedImages> | null;
}) {
  const { state, dispatch } = useStore();
  const [copied, setCopied] = useState(false);
  const copyContent = attachedImages?.display ?? m.text ?? "";
  const requestId = m.card?.requestId;
  const replyAttachmentScope = useMemo(() => (
    m.role === "bot" || m.from?.botId ? { threadId: group.threadId, messageId: m.id } : undefined
  ), [group.threadId, m.id, m.role, m.from?.botId]);

  const handleBubbleClick = (e: React.MouseEvent) => {
    const selection = window.getSelection()?.toString();
    if (selection && selection.trim().length > 0) return;
    const target = e.target as HTMLElement | null;
    if (target?.closest("a, button, input, textarea, summary, pre, code, img")) return;
    if (!copyContent) return;
    void navigator.clipboard?.writeText(copyContent);
    setCopied(true);
    setTimeout(() => setCopied(false), 1400);
    window.dispatchEvent(new CustomEvent("focus-composer"));
  };

  return (
    <div className={cn("group flex w-full flex-col", user ? "items-end" : "items-start")}>
      <div className={cn("flex w-full items-end gap-1.5", user ? "justify-end flex-nowrap" : "justify-start flex-nowrap")}>
        {user && (
          <div className="flex items-center gap-1.5 shrink-0">
            <ReactionBar threadId={group.threadId} message={m} />
            <div className="flex items-center text-[11px] text-ink-secondary/70 opacity-0 transition-opacity group-hover:opacity-100 px-1">
              {formatHoverTime(m.at)}
            </div>
            <CopyButton
              text={copyContent}
              messageId={m.id}
              requestId={requestId}
              copied={copied}
              onCopy={() => {
                setCopied(true);
                setTimeout(() => setCopied(false), 1400);
              }}
            />
            <button
              type="button"
              onClick={() => onReply(m)}
              aria-label="Reply to Message"
              title="Reply"
              className="rounded-md p-1.5 text-ink-secondary opacity-0 transition-opacity hover:bg-raised hover:text-ink focus-visible:opacity-100 group-hover:opacity-100 group-focus-within:opacity-100"
            >
              <MessageSquareReply size={14} />
            </button>
            <PinToggle group={group} message={m} />
          </div>
        )}
        <div
          onClick={handleBubbleClick}
          className={cn(
            "w-fit max-w-[min(42rem,78%)] min-w-0 rounded-2xl px-4 py-2.5 text-[length:var(--chat-text-body)] leading-relaxed cursor-pointer select-text relative",
            user ? "whitespace-pre-wrap bg-bubble-user text-ink" : "bg-card text-ink",
          )}
          
        >
          {m.replyToId && (() => {
            const target = transcript.find((candidate) => candidate.id === m.replyToId);
            return target ? (
              <div className="mb-2">
                <ReplyQuote
                  message={target}
                  fallbackName="Bot"
                  compact
                  onJump={() =>
                    dispatch({ type: "focusMessage", threadId: group.threadId, messageId: target.id })
                  }
                />
              </div>
            ) : null;
          })()}
          {user ? (
            <>
              {attachedImages && attachedImages.images.length > 0 && (
                <AttachedImageGallery messageId={m.id} paths={attachedImages.images} standalone={m.queued} />
              )}
              {attachedImages && attachedImages.files.length > 0 && (
                <AttachedFileChips paths={attachedImages.files} />
              )}
              <MentionText text={attachedImages?.display ?? m.text ?? ""} />
              <FileCommentText comments={m.fileComments} />
            </>
          ) : (
            <ChatMarkdown
              text={m.text ?? ""}
              reply={replyAttachmentScope}
            />
          )}
        </div>
        {!user && (
          <div className="flex items-center gap-1.5 shrink-0">
            <CopyButton
              text={copyContent}
              messageId={m.id}
              requestId={requestId}
              copied={copied}
              onCopy={() => {
                setCopied(true);
                setTimeout(() => setCopied(false), 1400);
              }}
            />
            <button
              type="button"
              onClick={() => onReply(m)}
              aria-label="Reply to Message"
              title="Reply"
              className="rounded-md p-1.5 text-ink-secondary opacity-0 transition-opacity hover:bg-raised hover:text-ink focus-visible:opacity-100 group-hover:opacity-100 group-focus-within:opacity-100"
            >
              <MessageSquareReply size={14} />
            </button>
            <PinToggle group={group} message={m} />
            <ReactionBar threadId={group.threadId} message={m} />
            <div className="flex items-center text-[11px] text-ink-secondary/70 opacity-0 transition-opacity group-hover:opacity-100 group-focus-within:opacity-100 px-1">
              {formatHoverTime(m.at)}
              <DispatchedModelMark message={m} instances={state.instances} size={12} className="ml-1.5 flex items-center" />
            </div>
          </div>
        )}
        
      </div>
      <ReactionChips threadId={group.threadId} message={m} members={members} align={user ? "right" : "left"} />
    </div>
  );
}

const Transcript = memo(function Transcript({
  group,
  members,
  messages,
  transcript,
  emergingId,
  onReply,
}: {
  group: Group;
  members: Bot[];
  /** The windowed suffix of group.messages — the boundary lives in GroupView. */
  messages: Message[];
  /** Full room transcript, used to resolve quoted messages outside the mounted window. */
  transcript: Message[];
  emergingId?: string | null;
  onReply: (message: Message) => void;
}) {
  const { state } = useStore();
  const showToolCalls = showToolCallsEnabled(state.config);
  const summarizeToolCalls = summarizeToolCallsEnabled(state.config);
  const memberOf = (id?: string) => members.find((b) => b.id === id);
  // Several bots working at once turn a room into a wall of chips; fold the
  // finished ones when summarizeToolCalls is enabled.
  const items = useMemo(() => {
    // a helper's steps sit under the row that started the helper
    const ordered = nestHelperSteps(messages);
    return summarizeToolCalls ? groupActivityRuns(ordered) : ordered.map((m) => ({ kind: "message" as const, message: m }));
  }, [messages, summarizeToolCalls]);
  const focus = state.focusMessage;
  const focusedId = focus && !focus.consumed && focus.threadId === group.threadId ? focus.messageId : null;
  return (
    <>
      {items.map((item, i) => {
        const previous = items[i - 1];
        const prev = previous && (previous.kind === "run" ? previous.messages.at(-1) : previous.message);
        const first = item.kind === "run" ? item.messages[0] : item.message;
        const newDay = !prev || new Date(prev.at).toDateString() !== new Date(first.at).toDateString();
        if (item.kind === "run") {
          if (!showToolCalls) return null;
          const cluster = !prev || prev.role !== first.role || prev.from?.botId !== first.from?.botId || newDay;
          return (
            <div key={item.id} className="contents">
              {newDay && (
                <div className="py-3 text-center text-[13px] text-ink-secondary">
                  {dayLabel(first.at)} {formatTime(first.at)}
                </div>
              )}
              {first.from && cluster && (
                <ClusterLabel bot={memberOf(first.from.botId)} name={first.from.name} color={first.from.color} />
              )}
              <ActivityRun messages={item.messages} forceOpen={item.messages.some((step) => step.id === focusedId)}>
                {item.messages.map((step) => (
                  <div key={step.id} className="contents" data-mid={step.id}>
                    <RoomToolChip message={step} />
                  </div>
                ))}
              </ActivityRun>
            </div>
          );
        }
        const m = item.message;
        if (m.id === emergingId) return null;
        const user = m.role === "user" && !m.from?.botId;
        const attachedImages = user && m.kind === "text" && m.text ? splitAttachedImages(m.text) : null;
        const newCluster = !prev || prev.role !== m.role || prev.from?.botId !== m.from?.botId || newDay;
        const row =
          // a member can hit a permission ask mid-turn; without this the
          // card never rendered here and the bot waited out its timeout.
          // `tool` distinguishes a permission from a QUESTION — a question
          // only accepts an "answer", so routing it here would offer an
          // Allow the broker rejects
          m.kind === "secret" && m.secret && m.from?.botId ? (
            <SecretRequestCard botId={m.from.botId} threadId={group.threadId} message={m} />
          ) : m.kind === "sign-in" && m.signIn && m.from?.botId ? (
            <SignInRequestCard botId={m.from.botId} threadId={group.threadId} message={m} />
          ) : m.kind === "connector" && m.connector && m.from?.botId ? (
            <ConnectorCard botId={m.from.botId} threadId={group.threadId} message={m} />
          ) : m.kind === "options" && m.card?.requestId && m.card.tool ? (
            <div className="flex justify-start">
              <ApprovalCard bot={memberOf(m.from?.botId)} message={m} />
            </div>
          ) : m.kind === "activity" && m.job ? (
            <JobFinishedRow job={m.job} />
          ) : m.kind === "activity" && isHelperRow(m) ? (
            <HelperCard message={m} />
          ) : m.kind === "activity" && m.tool ? (
            m.tool.name.startsWith("error:") ? (
              <div className="flex justify-start max-w-full">
                <ErrorRow
                  message={m.tool.name.slice(6).trim()}
                  onRetry={() => {}}
                  botId={m.from?.botId}
                />
              </div>
            ) : m.tool.ok === false || showToolCalls ? (
              <RoomToolChip message={m} />
            ) : null
          ) : m.kind === "text" && m.text ? (
            <GroupTextRow
              m={m}
              user={user}
              group={group}
              transcript={transcript}
              members={members}
              onReply={onReply}
              attachedImages={attachedImages}
            />
          ) : null;
        if (!row) return null;
        return (
          <div key={m.id} className="contents" data-mid={m.id}>
            {newDay && (
              <div className="py-3 text-center text-[13px] text-ink-secondary">
                {dayLabel(m.at)} {formatTime(m.at)}
              </div>
            )}
            {!user && m.from && newCluster && (
              <ClusterLabel bot={memberOf(m.from.botId)} name={m.from.name} color={m.from.color} />
            )}
            {row}
          </div>
        );
      })}
    </>
  );
});

function DefaultResponderSelect({ group, members }: { group: Group; members: Bot[] }) {
  const { dispatch } = useStore();
  const responder = effectiveDefaultResponder(group, members);
  const value = responder.kind === "member" ? `member:${responder.botId}` : responder.kind;
  const lead = responder.kind === "member" ? members.find((member) => member.id === responder.botId) : undefined;
  const title =
    responder.kind === "everyone"
      ? "Plain messages go to every channel member; @mentions override this"
      : responder.kind === "mentions"
        ? "Only explicitly @mentioned bots respond"
        : `Plain messages go to ${lead?.name ?? "the lead bot"}; @mentions override this`;

  const change = (nextValue: string) => {
    let next: GroupDefaultResponder;
    if (nextValue === "everyone") next = { kind: "everyone" };
    else if (nextValue === "mentions") next = { kind: "mentions" };
    else next = { kind: "member", botId: nextValue.slice("member:".length) };
    dispatch({ type: "patchGroup", groupId: group.id, patch: { defaultResponder: next } });
  };

  return (
    <div className="relative shrink-0" title={title}>
      <select
        aria-label="Default Responder"
        value={value}
        onChange={(event) => change(event.target.value)}
        className="h-8 max-w-[170px] appearance-none truncate rounded-full border border-hairline/40 bg-raised/60 py-1 pl-3 pr-7 text-[12.5px] font-medium text-ink outline-none hover:bg-raised focus:border-accent @max-4xl/chathead:max-w-[100px]"
      >
        <optgroup label="Channel Lead">
          {members.map((member) => (
            <option key={member.id} value={`member:${member.id}`}>
              Lead: {member.name}
            </option>
          ))}
        </optgroup>
        <optgroup label="Channel Behavior">
          <option value="everyone">Everyone responds</option>
          <option value="mentions">Only when mentioned</option>
        </optgroup>
      </select>
      <ChevronDown
        size={13}
        aria-hidden="true"
        className="pointer-events-none absolute right-2.5 top-1/2 -translate-y-1/2 text-ink-secondary"
      />
    </div>
  );
}

/** The room's shared desk: where every member's shell and file tools run,
 * overriding each bot's own folder for room turns. The room pins its own
 * copy on its first turn (the server does the pinning — engines key their
 * sessions to the folder a thread starts in, so a folder must not move
 * under a room that already worked somewhere). The PATCH is made directly
 * rather than through patchGroup: the server validates the path and a
 * rejected folder must not stick in local state. */
function RoomWorkingFolder({ group }: { group: Group }) {
  const { capabilities } = useDesktopCapabilities();
  const home = capabilities.host.homeDir;
  const [draft, setDraft] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const canPick = Boolean(window.ogb?.pickFolder);
  const pinned = group.pinnedCwd; // undefined = not yet, null = each bot's own, string = folder
  const locked = pinned !== undefined;
  const shownCwd = locked ? (pinned ?? undefined) : group.cwd;
  const extraCwds = group.extraCwds ?? [];

  const save = async (cwd: string | null, newExtraCwds?: string[]) => {
    setSaving(true);
    setError(null);
    try {
      const payload: Record<string, unknown> = { cwd };
      if (newExtraCwds !== undefined) payload.extraCwds = newExtraCwds;
      await api(`/api/groups/${group.id}`, { method: "PATCH", body: JSON.stringify(payload) });
      setDraft(null);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setSaving(false);
    }
  };

  const pickPrimary = async () => {
    const chosen = await window.ogb?.pickFolder?.(group.cwd);
    if (chosen) void save(chosen);
  };

  const pickExtra = async () => {
    const chosen = await window.ogb?.pickFolder?.(group.cwd);
    if (chosen && !extraCwds.includes(chosen)) {
      void save(group.cwd ?? null, [...extraCwds, chosen]);
    }
  };

  const removeExtra = (pathToRemove: string) => {
    void save(group.cwd ?? null, extraCwds.filter((p) => p !== pathToRemove));
  };

  return (
    <div className="rounded-xl bg-card p-4">
      <div className="text-[15px] font-medium text-ink">Associated Workspaces & Repositories</div>
      <div className="mt-0.5 text-[13px] text-ink-secondary">Primary working folder and additional repositories accessible to channel bots.</div>
      
      {/* Primary Folder */}
      <div className="mt-3">
        <div className="text-[11.5px] font-medium uppercase tracking-wide text-ink-secondary">Primary Workspace</div>
        {locked ? (
          <div className="mt-1.5 truncate rounded-lg border border-hairline/40 bg-inset px-3 py-2 font-mono text-[12.5px] text-ink" title={shownCwd}>
            {shownCwd ? shortPath(shownCwd, home) : <span className="text-ink-secondary">Individual bot defaults</span>}
          </div>
        ) : canPick ? (
          <div className="mt-1.5 flex items-center gap-2">
            <div className="min-w-0 flex-1 truncate rounded-lg border border-hairline/40 bg-inset px-3 py-2 font-mono text-[12.5px] text-ink" title={group.cwd}>
              {group.cwd ? shortPath(group.cwd, home) : <span className="text-ink-secondary">Individual bot defaults</span>}
            </div>
            <button onClick={() => void pickPrimary()} disabled={saving} className="flex shrink-0 items-center gap-1.5 rounded-lg bg-raised px-3 py-2 text-[13px] text-ink hover:bg-raised-hover disabled:opacity-50">
              <FolderOpen size={14} /> Choose…
            </button>
            {group.cwd && (
              <button onClick={() => void save(null)} disabled={saving} className="shrink-0 rounded-lg px-2 py-2 text-[13px] text-ink-secondary hover:text-ink disabled:opacity-50">
                Clear
              </button>
            )}
          </div>
        ) : (
          <form
            className="mt-1.5 flex items-center gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              void save((draft ?? group.cwd ?? "").trim() || null);
            }}
          >
            <input
              className="w-full rounded-lg border border-hairline/40 bg-inset px-3 py-2.5 font-mono text-[12.5px] text-ink placeholder:text-ink-secondary focus:outline-none focus:border-hairline"
              placeholder="e.g. /path/to/your/project"
              value={draft ?? group.cwd ?? ""}
              onChange={(e) => setDraft(e.target.value)}
            />
            <button type="submit" disabled={saving || draft === null} className="shrink-0 rounded-lg bg-raised px-3 py-2 text-[13px] text-ink hover:bg-raised-hover disabled:opacity-50">
              Save
            </button>
          </form>
        )}
      </div>

      {/* Auxiliary Repositories / Folders */}
      <div className="mt-4 border-t border-hairline/30 pt-3">
        <div className="flex items-center justify-between">
          <div className="text-[11.5px] font-medium uppercase tracking-wide text-ink-secondary">Additional Repositories</div>
          {canPick && (
            <button
              onClick={() => void pickExtra()}
              disabled={saving}
              className="flex items-center gap-1 text-[12px] font-medium text-accent hover:text-accent-hover disabled:opacity-50"
            >
              + Add Repo / Folder
            </button>
          )}
        </div>

        {extraCwds.length === 0 ? (
          <div className="mt-2 text-[12px] text-ink-secondary">
            No secondary repositories attached.{"\u00a0 "}Add more folders (e.g. Fleet Ops) so channel bots have full multi-repo context.
          </div>
        ) : (
          <div className="mt-2 flex flex-col gap-1.5">
            {extraCwds.map((path) => (
              <div key={path} className="flex items-center justify-between rounded-lg border border-hairline/30 bg-inset/40 px-3 py-1.5 text-[12px]">
                <span className="truncate font-mono text-ink" title={path}>{shortPath(path, home)}</span>
                <button
                  type="button"
                  onClick={() => removeExtra(path)}
                  disabled={saving}
                  className="ml-2 text-ink-secondary hover:text-danger"
                  title="Remove Repository from Channel"
                >
                  ✕
                </button>
              </div>
            ))}
          </div>
        )}
      </div>

      {error && <div className="mt-2 text-[12px] text-danger">{error}</div>}
    </div>
  );
}

/** The folder this room's turns run in — the pinned folder once a turn ran,
 * else the room folder a first turn would pin. Always present so the desk
 * is settable before any folder exists; quiet (icon only) until then. */
function RoomWorkingFolderChip({ group, onToggle }: { group: Group; onToggle: () => void }) {
  const folder = group.pinnedCwd === undefined ? group.cwd : (group.pinnedCwd ?? undefined);
  if (!folder) {
    return (
      <button
        onClick={onToggle}
        className="rounded-md p-1.5 text-ink-secondary hover:bg-raised hover:text-ink"
        title="Channel Working Folder"
      >
        <Folder size={14} />
      </button>
    );
  }
  const name = folder.replace(/[\\/]+$/, "").split(/[\\/]/).pop() || folder;
  const extraCount = group.extraCwds?.length ?? 0;
  return (
    <button
      onClick={onToggle}
      className={cn(
        "flex max-w-[200px] items-center gap-1.5 rounded-full border border-hairline/40 bg-raised/60 px-2.5 py-1 text-[12.5px] text-ink-secondary hover:bg-raised hover:text-ink",
        "@max-4xl/chathead:size-[30px] @max-4xl/chathead:justify-center @max-4xl/chathead:p-0 @max-4xl/chathead:gap-0",
      )}
      title={`Primary: ${folder}${extraCount > 0 ? ` (+${extraCount} additional repos)` : ""}`}
    >
      <Folder size={12} className="@max-4xl/chathead:size-[14px]" />
      <span className="truncate font-mono @max-4xl/chathead:hidden">{name}</span>
      {extraCount > 0 && (
        <span className="rounded bg-accent/20 px-1.5 py-0.2 text-[10.5px] font-semibold text-accent @max-4xl/chathead:hidden">
          +{extraCount}
        </span>
      )}
    </button>
  );
}


type RoomSetupFields = {
  setupPending?: boolean;
  setupRequired?: boolean;
  setupState?: "required" | "completed" | "skipped";
  setupCompletedAt?: number | string | null;
  setupSkippedAt?: number | string | null;
};

type RoomResponderMode = "lead" | "everyone" | "mentions";

function setupResponderMode(responder: GroupDefaultResponder): RoomResponderMode {
  return responder.kind === "member" ? "lead" : responder.kind;
}

function roomNeedsSetup(group: Group): boolean {
  if (group.dm || group.messages.length > 0) return false;
  // SAFETY: setup fields are additive server metadata; the existing Group shape remains valid when absent.
  const marker = group as Group & RoomSetupFields;
  const hasSetupMarker =
    Object.prototype.hasOwnProperty.call(marker, "setupCompletedAt") ||
    Object.prototype.hasOwnProperty.call(marker, "setupSkippedAt");
  // Legacy empty rooms omit both keys and remain immediately usable.
  if (!hasSetupMarker) return false;
  if (
    marker.setupPending === false ||
    marker.setupRequired === false ||
    marker.setupState === "completed" ||
    marker.setupState === "skipped" ||
    marker.setupCompletedAt != null ||
    marker.setupSkippedAt != null
  ) {
    return false;
  }
  return true;
}

function RoomSetup({ group, members }: { group: Group; members: Bot[] }) {
  const { dispatch } = useStore();
  const [folder, setFolder] = useState(group.cwd ?? "");
  const [behavior, setBehavior] = useState<RoomResponderMode>(setupResponderMode(group.defaultResponder));
  const [leadId, setLeadId] = useState(
    group.defaultResponder.kind === "member" ? group.defaultResponder.botId : members[0]?.id ?? "",
  );
  const [instructions, setInstructions] = useState(group.bulletin);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [leadPickerOpen, setLeadPickerOpen] = useState(false);
  const leadPickerRef = useRef<HTMLDivElement>(null);
  const selectedLead = members.find((member) => member.id === leadId) ?? members[0];

  useEffect(() => {
    if (!leadPickerOpen) return;
    const closeOnOutsideClick = (event: PointerEvent) => {
      if (!leadPickerRef.current?.contains(event.target as Node)) setLeadPickerOpen(false);
    };
    const closeOnEscape = (event: KeyboardEvent) => {
      if (event.key === "Escape") setLeadPickerOpen(false);
    };
    document.addEventListener("pointerdown", closeOnOutsideClick);
    document.addEventListener("keydown", closeOnEscape);
    return () => {
      document.removeEventListener("pointerdown", closeOnOutsideClick);
      document.removeEventListener("keydown", closeOnEscape);
    };
  }, [leadPickerOpen]);

  const responder = (): GroupDefaultResponder => {
    if (behavior === "everyone") return { kind: "everyone" };
    if (behavior === "mentions") return { kind: "mentions" };
    return members.some((member) => member.id === leadId)
      ? { kind: "member", botId: leadId }
      : group.defaultResponder;
  };

  const finish = async (action: "complete" | "skip") => {
    setLeadPickerOpen(false);
    setSaving(true);
    setError(null);
    try {
      const payload =
        action === "skip"
          ? { action }
          : {
              action,
              cwd: folder.trim() || null,
              defaultResponder: responder(),
              bulletin: instructions,
            };
      const result = await api(`/api/groups/${group.id}/setup`, {
        method: "PATCH",
        body: JSON.stringify(payload),
      });
      const now = Date.now();
      const nextGroup = {
        ...(result.group ?? group),
        id: group.id,
        setupPending: false,
        ...(action === "skip" ? { setupSkippedAt: now } : { setupCompletedAt: now }),
      };
      dispatch({ type: "groupPatched", group: nextGroup });
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setSaving(false);
    }
  };

  const pickFolder = async () => {
    const chosen = await window.ogb?.pickFolder?.(folder || group.cwd);
    if (chosen) setFolder(chosen);
  };

  return (
    <section
      data-testid="room-setup"
      aria-labelledby="room-setup-title"
      className="relative z-20 w-full overflow-visible rounded-3xl border border-hairline/50 bg-card shadow-xl shadow-black/10"
    >
      <div className="rounded-t-3xl border-b border-hairline/40 bg-panel/70 px-5 py-5 sm:px-7">
        <div className="flex items-start gap-3">
          <span className="flex size-9 shrink-0 items-center justify-center rounded-xl bg-accent text-sm font-bold text-white">1</span>
          <div>
            <h1 id="room-setup-title" className="text-xl font-semibold tracking-tight text-ink">Set up {group.name}</h1>
            <p className="mt-1 max-w-[560px] text-[13.5px] leading-relaxed text-ink-secondary">
              Give this room a shared workspace, response style, and a little context before the first conversation starts.
            </p>
          </div>
        </div>
      </div>
      <form
        className="space-y-5 px-5 py-5 sm:px-7 sm:py-6"
        onSubmit={(event) => {
          event.preventDefault();
          void finish("complete");
        }}
      >
        <label className="block">
          <span className="text-[13px] font-semibold text-ink">Working Folder</span>
          <span className="mt-1 block text-[12px] text-ink-secondary">Where room members run file and shell tools.</span>
          <div className="mt-2 flex gap-2">
            <input
              value={folder}
              onChange={(event) => setFolder(event.target.value)}
              placeholder="e.g. /path/to/your/project"
              className="min-w-0 flex-1 rounded-xl border border-hairline/50 bg-inset px-3 py-2.5 font-mono text-[12.5px] text-ink placeholder:text-ink-secondary focus:border-accent focus:outline-none"
            />
            {window.ogb?.pickFolder && (
              <button
                type="button"
                onClick={() => void pickFolder()}
                disabled={saving}
                className="flex shrink-0 items-center gap-1.5 rounded-xl border border-hairline/50 bg-raised px-3 py-2 text-[13px] font-medium text-ink hover:bg-raised-hover disabled:opacity-50"
              >
                <FolderOpen size={14} /> Choose
              </button>
            )}
          </div>
        </label>

        <fieldset className="block">
          <legend className="text-[13px] font-semibold text-ink">Default Responder</legend>
          <p className="mt-1 text-[12px] text-ink-secondary">Choose who answers when nobody is mentioned.</p>
          <div role="radiogroup" aria-label="Default Responder" className="mt-2 grid gap-2 sm:grid-cols-3">
            <div ref={leadPickerRef} className="relative min-w-0">
              <button
                type="button"
                role="radio"
                aria-checked={behavior === "lead"}
                aria-haspopup="listbox"
                aria-expanded={behavior === "lead" && leadPickerOpen}
                onClick={() => {
                  setBehavior("lead");
                  setLeadPickerOpen((open) => !open);
                }}
                disabled={saving}
                className={cn(
                  "flex min-h-[72px] w-full flex-col items-start justify-between rounded-2xl border px-3 py-3 text-left transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40 disabled:cursor-not-allowed disabled:opacity-50",
                  behavior === "lead"
                    ? "border-accent bg-accent/10 text-ink ring-1 ring-accent/30"
                    : "border-hairline/50 bg-inset text-ink-secondary hover:border-hairline hover:bg-raised",
                )}
              >
                <span className="flex w-full items-center justify-between gap-2">
                  <span className="flex items-center gap-2 text-[13px] font-semibold">
                    <span
                      className={cn(
                        "flex size-4 shrink-0 items-center justify-center rounded-full border",
                        behavior === "lead" ? "border-accent bg-accent" : "border-ink-secondary/60",
                      )}
                    >
                      {behavior === "lead" && <span className="size-1.5 rounded-full bg-white" />}
                    </span>
                    Specific lead
                  </span>
                  <ChevronDown
                    size={14}
                    aria-hidden="true"
                    className={cn("shrink-0 text-ink-secondary transition-transform", leadPickerOpen && "rotate-180")}
                  />
                </span>
                <span className="ml-6 mt-2 truncate text-[11.5px] text-ink-secondary" title={selectedLead?.name ?? "Choose a teammate"}>
                  {selectedLead?.name ?? "Choose a teammate"}
                </span>
              </button>
              {behavior === "lead" && leadPickerOpen && (
                <div
                  role="listbox"
                  aria-label="Choose a Lead"
                  className="absolute left-0 top-full z-30 mt-2 w-72 max-w-[calc(100vw-3rem)] overflow-hidden rounded-2xl border border-hairline/60 bg-panel shadow-2xl shadow-black/20"
                >
                  <div className="border-b border-hairline/40 px-3 py-2.5">
                    <div className="text-[12.5px] font-semibold text-ink">Choose a Lead</div>
                    <div className="mt-0.5 text-[11.5px] text-ink-secondary">Plain messages go to this teammate.</div>
                  </div>
                  <div className="max-h-48 overflow-y-auto p-1.5">
                    {members.map((member) => {
                      const selected = member.id === leadId;
                      return (
                        <button
                          key={member.id}
                          type="button"
                          role="option"
                          aria-selected={selected}
                          onClick={() => {
                            setLeadId(member.id);
                            setLeadPickerOpen(false);
                          }}
                          className={cn(
                            "flex w-full items-center gap-2 rounded-xl px-2.5 py-2 text-left transition",
                            selected ? "bg-accent/10" : "hover:bg-raised",
                          )}
                        >
                          <BotMascot
                            color={member.color}
                            state={normalizeState(member.mascotExpression) ?? "happy"}
                            size={24}
                            animated={false}
                          />
                          <span className="min-w-0 flex-1">
                            <span className="block truncate text-[13px] font-medium text-ink" title={member.name}>{member.name}</span>
                            <span className="block truncate text-[11px] text-ink-secondary" title={member.title}>{member.title}</span>
                          </span>
                          {selected && <Check size={15} className="shrink-0 text-accent" />}
                        </button>
                      );
                    })}
                  </div>
                </div>
              )}
            </div>

            <button
              type="button"
              role="radio"
              aria-checked={behavior === "everyone"}
              onClick={() => {
                setBehavior("everyone");
                setLeadPickerOpen(false);
              }}
              disabled={saving}
              className={cn(
                "flex min-h-[72px] w-full flex-col items-start justify-between rounded-2xl border px-3 py-3 text-left transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40 disabled:cursor-not-allowed disabled:opacity-50",
                behavior === "everyone"
                  ? "border-accent bg-accent/10 text-ink ring-1 ring-accent/30"
                  : "border-hairline/50 bg-inset text-ink-secondary hover:border-hairline hover:bg-raised",
              )}
            >
              <span className="flex items-center gap-2 text-[13px] font-semibold">
                <span
                  className={cn(
                    "flex size-4 shrink-0 items-center justify-center rounded-full border",
                    behavior === "everyone" ? "border-accent bg-accent" : "border-ink-secondary/60",
                  )}
                >
                  {behavior === "everyone" && <span className="size-1.5 rounded-full bg-white" />}
                </span>
                Everyone responds
              </span>
              <span className="ml-6 mt-2 text-[11.5px] text-ink-secondary">All room members</span>
            </button>

            <button
              type="button"
              role="radio"
              aria-checked={behavior === "mentions"}
              onClick={() => {
                setBehavior("mentions");
                setLeadPickerOpen(false);
              }}
              disabled={saving}
              className={cn(
                "flex min-h-[72px] w-full flex-col items-start justify-between rounded-2xl border px-3 py-3 text-left transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40 disabled:cursor-not-allowed disabled:opacity-50",
                behavior === "mentions"
                  ? "border-accent bg-accent/10 text-ink ring-1 ring-accent/30"
                  : "border-hairline/50 bg-inset text-ink-secondary hover:border-hairline hover:bg-raised",
              )}
            >
              <span className="flex items-center gap-2 text-[13px] font-semibold">
                <span
                  className={cn(
                    "flex size-4 shrink-0 items-center justify-center rounded-full border",
                    behavior === "mentions" ? "border-accent bg-accent" : "border-ink-secondary/60",
                  )}
                >
                  {behavior === "mentions" && <span className="size-1.5 rounded-full bg-white" />}
                </span>
                Only when mentioned
              </span>
              <span className="ml-6 mt-2 text-[11.5px] text-ink-secondary">Only @mentioned members</span>
            </button>
          </div>
        </fieldset>

        <label className="block">
          <span className="text-[13px] font-semibold text-ink">Shared Brief</span>
          <span className="mt-1 block text-[12px] text-ink-secondary">Shown to every member on each turn.{'\u00A0 '}You can edit it later.</span>
          <textarea
            value={instructions}
            onChange={(event) => setInstructions(event.target.value)}
            rows={5}
            placeholder="Goals, tone, ownership, constraints…"
            className="mt-2 w-full resize-y rounded-xl border border-hairline/50 bg-inset px-3 py-2.5 text-[13px] leading-relaxed text-ink placeholder:text-ink-secondary focus:border-accent focus:outline-none"
          />
        </label>

        {error && <div role="alert" className="rounded-xl border border-danger/30 bg-danger/10 px-3 py-2 text-[12.5px] text-danger">{error}</div>}
        <div className="flex flex-col-reverse gap-2 sm:flex-row sm:items-center sm:justify-between">
          <button
            type="button"
            onClick={() => void finish("skip")}
            disabled={saving}
            className="rounded-xl px-3 py-2 text-left text-[13px] text-ink-secondary hover:bg-raised hover:text-ink disabled:opacity-50"
          >
            Skip for now
          </button>
          <button
            type="submit"
            disabled={saving}
            className="flex items-center justify-center gap-2 rounded-xl bg-accent px-4 py-2.5 text-[13px] font-semibold text-white hover:brightness-110 disabled:opacity-50"
          >
            {saving && <Loader2 size={14} className="animate-spin" />}
            Save & continue
          </button>
        </div>
      </form>
    </section>
  );
}
function formatHoverTime(at: number) {
  const date = new Date(at);
  const now = new Date();
  const isSameDay = date.getDate() === now.getDate() && date.getMonth() === now.getMonth() && date.getFullYear() === now.getFullYear();
  const timeStr = date.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  if (isSameDay) return timeStr;
  return `${date.getMonth() + 1}/${date.getDate()} ${timeStr}`;
}

export function GroupView({ group }: { group: Group }) {
  const { state, dispatch } = useStore();
  const documentView = useConversationDocuments(group.messages, group.threadId);
  const { capabilities } = useDesktopCapabilities();
  const macInset = capabilities.windowChrome === "mac-inset";
  const dragStyle: (React.CSSProperties & { WebkitAppRegion: "drag" }) | undefined = macInset
    ? { WebkitAppRegion: "drag" }
    : undefined;
  const noDragStyle: (React.CSSProperties & { WebkitAppRegion: "no-drag" }) | undefined = macInset
    ? { WebkitAppRegion: "no-drag" }
    : undefined;
  const stream = useStreaming();
  const streaming = stream.streaming[group.threadId];
  const scrollRef = useRef<HTMLDivElement>(null);
  const [follow, setFollow] = useState(true);
  const followRef = useRef(true);
  const previousScrollTop = useRef(0);
  const touchY = useRef(0);
  const [bulletinOpen, setBulletinOpen] = useState(false);
  const [bulletinDraft, setBulletinDraft] = useState(group.bulletin);
  const [folderOpen, setFolderOpen] = useState(false);
  const [membersOpen, setMembersOpen] = useState(false);
  const [findOpen, setFindOpen] = useState(false);
  const [replyTo, setReplyTo] = useState<Message | null>(null);
  const [composerHeight, setComposerHeight] = useState(140);
  const composerContainerRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const el = composerContainerRef.current;
    if (!el) return;
    const update = () => {
      const height = Math.round(el.offsetHeight);
      if (height > 0) setComposerHeight((prev) => (prev !== height ? height : prev));
    };
    update();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => update());
    observer.observe(el);
    return () => observer.disconnect();
  }, [group.id]);
  const membersTriggerRef = useRef<HTMLButtonElement>(null);
  const closeMembers = useCallback(() => setMembersOpen(false), []);
  useEffect(() => setFindOpen(false), [group.threadId]);
  useEffect(() => setReplyTo(null), [group.threadId]);
  useEffect(() => {
    const onFind = (event: KeyboardEvent) => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "f") {
        event.preventDefault();
        setFindOpen(true);
      }
    };
    window.addEventListener("keydown", onFind);
    return () => window.removeEventListener("keydown", onFind);
  }, []);

  const members = useMemo(
    () => group.memberIds.map((id) => state.bots.find((b) => b.id === id)).filter((b): b is Bot => Boolean(b)),
    [group.memberIds, state.bots],
  );
  const speaker = members.find((b) => b.id === group.busyBotId);
  const setupPending = roomNeedsSetup(group);
  const helperCount = useMemo(() => runningHelperCount(group.messages), [group.messages]);

  // Mascot stays while a member works; the finished reply pops in above it.
  const lastGroupMessage = group.messages.at(-1);
  const toolInFlight = lastGroupMessage?.kind === "activity" && lastGroupMessage.tool?.ok === undefined;
  const activityLabel = liveActivityLabel(lastGroupMessage);
  const waiting = Boolean(
    speaker && showWorkingDots(true, undefined, group.messages.at(-1), speaker.id),
  );
  const wasWaiting = useRef(false);
  const [popping, setPopping] = useState<{ id: string; text: string; botId?: string } | null>(null);
  useEffect(() => {
    wasWaiting.current = false;
    setPopping(null);
  }, [group.id, group.threadId]);
  useEffect(() => {
    if (waiting) wasWaiting.current = true;
  }, [waiting]);
  useEffect(() => {
    if (lastGroupMessage?.role !== "bot" || lastGroupMessage.kind !== "text" || !wasWaiting.current) return;
    wasWaiting.current = false;
    setPopping({
      id: lastGroupMessage.id,
      text: lastGroupMessage.text ?? "",
      botId: lastGroupMessage.from?.botId,
    });
    const timer = setTimeout(() => setPopping(null), 520);
    return () => clearTimeout(timer);
  }, [
    lastGroupMessage?.id,
    lastGroupMessage?.role,
    lastGroupMessage?.kind,
    lastGroupMessage?.text,
    lastGroupMessage?.from?.botId,
  ]);
  const presenceVisible = waiting || popping !== null;
  const presenceSpeaker = speaker ?? members.find((member) => member.id === popping?.botId) ?? members[0];
  const presenceModel = modelChip(presenceSpeaker, state.instances);

  // Windowed transcript, mirroring ChatView: only a tail of the room mounts;
  // count on-screen items so hidden tool chips cannot bury the prompt.
  // The anchored boundary re-tails on a render-phase reset when the room (or
  // its thread) changes. Working dots below stay on the FULL list's tail.
  const includeToolCalls = showToolCallsEnabled(state.config);
  const summarizeToolCalls = summarizeToolCallsEnabled(state.config);
  const displayWindow = { includeToolCalls, summarizeToolCalls };
  const transcriptKey = `${group.id}:${group.threadId}:${includeToolCalls ? "tools" : "chat"}:${summarizeToolCalls ? "sum" : "all"}`;
  const [transcriptWindow, setTranscriptWindow] = useState<{
    key: string;
    start: number;
    end: number | null;
  }>(() => ({
    key: transcriptKey,
    start: tailDisplayWindowStart(group.messages, displayWindow),
    end: null,
  }));
  if (transcriptWindow.key !== transcriptKey) {
    setTranscriptWindow({
      key: transcriptKey,
      start: tailDisplayWindowStart(group.messages, displayWindow),
      end: null,
    });
  }
  const {
    visible: windowedMessages,
    laterCount,
    startIndex,
    endIndex,
  } = useMemo(
    () => resolveTranscriptWindow(group.messages, transcriptWindow.start, TRANSCRIPT_WINDOW_SIZE, transcriptWindow.end),
    [group.messages, transcriptWindow.start, transcriptWindow.end],
  );
  // scrollback beyond what this client loaded — the desktop hydrates a tail
  // and pulls earlier pages on demand, like the iOS companion
  const moreOnServer = state.hasMore[group.threadId] === true;
  const loadingEarlier = state.loadingEarlier[group.threadId] === true;
  // a full-thread scan; unmemoized it ran on every render of every frame
  const hiddenCount = useMemo(
    () => hiddenDisplayCount(group.messages, startIndex, { includeToolCalls, summarizeToolCalls }),
    [group.messages, startIndex, includeToolCalls, summarizeToolCalls],
  );

  const setBottomFollow = useCallback((next: boolean) => {
    followRef.current = next;
    setFollow(next);
  }, []);

  // Opening a conversation lands at the newest message.
  //
  // The follow-the-bottom effect below only fires while `follow` is armed and
  // the row count changes, so switching TASKS — same bot, different thread —
  // could open a conversation mid-scrollback: `bot.id` had not changed, so
  // follow was never re-armed, and a new thread with the same row count as
  // the old one never triggered a scroll at all.  Opening is an explicit
  // jump, in a layout effect so it happens before the first paint, with one
  // more pass on the next frame for content that lays out late (markdown,
  // images, a code block measuring itself).
  useLayoutEffect(() => {
    setBottomFollow(true);
    const el = scrollRef.current;
    if (!el) return;
    el.scrollTop = el.scrollHeight;
    previousScrollTop.current = el.scrollTop;
    const frame = requestAnimationFrame(() => {
      const settled = scrollRef.current;
      if (!settled || !followRef.current) return;
      settled.scrollTop = settled.scrollHeight;
      previousScrollTop.current = settled.scrollTop;
    });
    return () => cancelAnimationFrame(frame);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- identity only:
    // re-running on every message would fight the reader's own scrolling
  }, [group.id, group.threadId, setBottomFollow]);

  const appliedFocus = useRef<number | null>(null);
  useEffect(() => {
    const focus = state.focusMessage;
    if (!focus || focus.consumed || focus.threadId !== group.threadId || appliedFocus.current === focus.nonce) return;
    const targetIndex = group.messages.findIndex((message) => message.id === focus.messageId);
    // A hit older than the hydrated tail is not loaded yet.  Walk back a
    // page at a time — `appliedFocus` stays unset, so this effect runs again
    // when the page lands and either finds the row or asks for the next one.
    if (targetIndex < 0) {
      if (state.hasMore[group.threadId] === true && state.loadingEarlier[group.threadId] !== true) {
        dispatch({ type: "loadEarlier", threadId: group.threadId });
      }
      return;
    }
    appliedFocus.current = focus.nonce;
    const range = focusWindowRange(group.messages.length, targetIndex);
    setBottomFollow(false);
    setTranscriptWindow({ key: transcriptKey, start: range.start, end: range.end });
  }, [
    dispatch,
    group.messages,
    group.threadId,
    setBottomFollow,
    state.focusMessage,
    state.hasMore,
    state.loadingEarlier,
    transcriptKey,
  ]);
  useFocusMessage(group.threadId, group.messages.length > 0);

  useEffect(() => setBulletinDraft(group.bulletin), [group.id, group.bulletin]);
  // an open folder editor belongs to the room it was opened in
  useEffect(() => setFolderOpen(false), [group.id]);
  useEffect(() => setMembersOpen(false), [group.id]);
  // deps track the FULL messages.length, so expanding the window (which only
  // changes windowedMessages) can never re-trigger this bottom scrollTo
  useEffect(() => {
    const el = scrollRef.current;
    if (!el || !followRef.current) return;
    el.scrollTo({ top: el.scrollHeight });
    previousScrollTop.current = el.scrollTop;
  }, [group.id, group.threadId, group.messages.length, streaming, group.busyBotId, follow, composerHeight]);

  // Expanding prepends rows: capture the height first, then after the commit
  // shift scrollTop by the growth so the message under the cursor stays put
  // (browser scroll anchoring is disabled on this container).
  const preExpandHeight = useRef<number | null>(null);
  const showEarlier = () => {
    preExpandHeight.current = scrollRef.current?.scrollHeight ?? null;
    // expanding means reading scrollback — never let a mid-expand stream
    // event pin the viewport back to the bottom
    setBottomFollow(false);
    // at the oldest message this client holds, the next page comes off the
    // server; the arriving page prepends, so the boundary stays put
    if (startIndex === 0) {
      if (moreOnServer && !loadingEarlier) dispatch({ type: "loadEarlier", threadId: group.threadId });
      return;
    }
    const start = expandDisplayWindowStart(group.messages, startIndex, displayWindow);
    setTranscriptWindow((w) => ({ ...w, start }));
  };
  useLayoutEffect(() => {
    const el = scrollRef.current;
    if (preExpandHeight.current === null || !el) return;
    el.scrollTop += el.scrollHeight - preExpandHeight.current;
    preExpandHeight.current = null;
    // keep the resume-follow heuristic from reading the restore as a
    // downward user scroll
    previousScrollTop.current = el.scrollTop;
  }, [transcriptWindow.start]);

  const showLater = () => {
    setBottomFollow(false);
    const nextEnd = Math.min(group.messages.length, endIndex + TRANSCRIPT_WINDOW_SIZE);
    setTranscriptWindow((w) => ({ ...w, end: nextEnd >= group.messages.length ? null : nextEnd }));
  };

  const atEnd = () => {
    const el = scrollRef.current;
    return !el || el.scrollHeight - el.scrollTop - el.clientHeight < BOTTOM_FOLLOW_THRESHOLD;
  };

  const saveBulletin = () => {
    setBulletinOpen(false);
    if (bulletinDraft !== group.bulletin) {
      dispatch({ type: "patchGroup", groupId: group.id, patch: { bulletin: bulletinDraft } });
    }
  };

  // Static bots: one per member, stacked with overlap and a counter pill when large.
  const maxVisibleBots = 5;
  const visibleMembers = members.slice(0, maxVisibleBots);
  const hiddenMemberCount = members.length - maxVisibleBots;

  const memberBots = (
    <div className="flex items-center -space-x-1.5">
      {visibleMembers.map((b) => {
        const isWorkingHere = group.busyBotId === b.id;
        const busyLocation = !isWorkingHere && b.busy ? botActivityLocation(b, state.groups) : null;
        const isBusyElsewhere = Boolean(busyLocation);
        return (
          <span
            key={b.id}
            title={
              isWorkingHere
                ? `${b.name} — working in this channel…`
                : isBusyElsewhere
                ? `${b.name} — ${busyLocation?.kind === "group" ? `busy in #${busyLocation.name}` : `busy on ${busyLocation?.title}`}…`
                : b.busy
                ? `${b.name} — busy…`
                : b.name
            }
            className={cn(
              "relative inline-flex rounded-full ring-2 ring-app",
              isWorkingHere && "ring-accent",
              isBusyElsewhere && "ring-amber-500/70",
            )}
          >
            <BotMascot
              color={b.color}
              state={isWorkingHere ? "working" : normalizeState(b.mascotExpression) ?? "happy"}
              size={22}
              animated={isWorkingHere}
            />
            {isWorkingHere && (
              <span className="absolute -right-0.5 -top-0.5 size-2 rounded-full border border-app bg-accent animate-pulse" />
            )}
            {isBusyElsewhere && (
              <span className="absolute -right-0.5 -top-0.5 size-2 rounded-full border border-app bg-amber-500" />
            )}
          </span>
        );
      })}
      {hiddenMemberCount > 0 && (
        <span className="relative flex size-[22px] items-center justify-center rounded-full border border-hairline/60 bg-raised text-[10px] font-semibold text-ink-secondary ring-2 ring-app">
          +{hiddenMemberCount}
        </span>
      )}
    </div>
  );

  return (
    <main className="relative flex h-full min-w-0 flex-1 flex-col bg-app">
      <GroupCallOverlay group={group} members={members} />
      {membersOpen && !group.dm && (
        <ManageMembersPanel group={group} onClose={closeMembers} triggerRef={membersTriggerRef} />
      )}
      {/* Header: responsive container so chips fold gracefully */}
      <div
        style={dragStyle}
        className={cn(
          "@container/chathead flex items-center justify-between gap-3 px-5 py-3",
          // Room for the drawer button, which overlays this corner below md.
          "pl-11 md:pl-5",
        )}
      >
        <div style={noDragStyle} className="flex shrink-0 min-w-0 max-w-[45%] items-center gap-2">
          <button
            type="button"
            onClick={() => dispatch({ type: "toggleSettings", open: true })}
            className="flex min-w-0 items-center gap-2 rounded-lg p-1 text-left transition-colors hover:bg-raised/50"
            title="Open Channel Settings"
            aria-label={`Open ${group.name} settings`}
          >
            {group.avatarUrl ? (
              <img
                src={group.avatarUrl}
                alt={group.name}
                className="size-7 shrink-0 object-cover shadow-sm"
                style={{
                  borderRadius:
                    group.avatarCrop === "circle" ? "50%" : group.avatarCrop === "square" ? "0" : "22%",
                }}
                draggable={false}
              />
            ) : (
              <div className="flex size-7 shrink-0 items-center justify-center -space-x-2 rounded-full bg-control p-0.5">
                {members.slice(0, 2).map((b) => (
                  <BotMascot key={b.id} color={b.color} state="happy" size={14} animated={false} />
                ))}
              </div>
            )}
            <span className="truncate min-w-[80px] text-[15px] font-semibold text-ink" title={group.name}>{group.name}</span>
          </button>
          {speaker && (
            <div
              className="flex shrink-0 items-center gap-1.5 rounded-full border border-accent/30 bg-accent/10 px-2.5 py-1 text-[12px] font-medium text-accent"
              title={`${speaker.name} is working in ${group.name}`}
            >
              <span className="size-2 rounded-full bg-accent animate-pulse" />
              <span className="truncate max-w-[160px]">{speaker.name} is working…</span>
            </div>
          )}
        </div>
        <div style={noDragStyle} className="flex shrink-0 items-center gap-1.5 md:gap-2">
          <button
            type="button"
            onClick={() => setFindOpen((open) => !open)}
            aria-label="Find in Conversation"
            aria-pressed={findOpen}
            className={cn(
              "rounded-md p-1.5 hover:bg-raised",
              findOpen ? "text-accent" : "text-ink-secondary hover:text-ink",
            )}
            title="Find in Conversation (⌘F)"
          >
            <Search size={18} />
          </button>
          {documentView.enabled && <AttachedDocumentsButton open={Boolean(documentView.opened)} onClick={documentView.toggle} />}
          {/* Members' background jobs on this room's thread: notices only, never a wake. */}
          <JobsMenu threadId={group.threadId} room helperCount={helperCount} />
          <GroupCallButton group={group} members={members} />
          {!setupPending && !group.dm && <RoomWorkingFolderChip group={group} onToggle={() => setFolderOpen((open) => !open)} />}
          {!setupPending && !group.dm && <DefaultResponderSelect group={group} members={members} />}
          {group.dm ? (
            memberBots
          ) : (
            // The roster lives where you already look to see who is in the
            // room; a dashed + says the row is editable without shouting.
            <button
              ref={membersTriggerRef}
              type="button"
              onClick={() => setMembersOpen(true)}
              title="Manage Members"
              aria-label={`Manage members — ${members.length} ${members.length === 1 ? "bot" : "bots"} in this channel`}
              className="flex items-center gap-1.5 rounded-full py-0.5 pl-1 pr-1.5 hover:bg-raised/60"
            >
              {memberBots}
              <span className="flex size-[18px] items-center justify-center rounded-full border border-dashed border-hairline/70 text-ink-secondary">
                <Plus size={11} />
              </span>
            </button>
          )}
          <button
            type="button"
            onClick={() => dispatch({ type: "toggleSettings", open: true })}
            className={cn(
              "flex size-8 items-center justify-center rounded-md text-ink-secondary hover:bg-raised hover:text-ink",
              state.settingsOpen && "bg-raised text-ink",
            )}
            title="Channel Settings"
            aria-label="Channel Settings"
          >
            <SlidersHorizontal size={18} />
          </button>
        </div>
      </div>

      {!setupPending && <GroupThreadTabs group={group} />}

      {findOpen && <ChatFindBar threadId={group.threadId} onClose={() => setFindOpen(false)} />}

      {/* Bulletin: one pinned line; click to edit */}
      {!setupPending && <div className="w-full px-5">
        {bulletinOpen ? (
          <div className="mb-1 rounded-lg border border-hairline/40 bg-panel p-2">
            <textarea
              autoFocus
              value={bulletinDraft}
              onChange={(e) => setBulletinDraft(e.target.value)}
              onBlur={saveBulletin}
              onKeyDown={(e) => {
                if (keepCompositionKey(e)) return;
                if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) saveBulletin();
                if (e.key === "Escape") {
                  setBulletinDraft(group.bulletin);
                  setBulletinOpen(false);
                }
              }}
              placeholder="Channel instructions — every bot in this channel follows them (who does what, tone, goals, a task checklist…)"
              rows={4}
              className="w-full resize-none bg-transparent text-[13px] leading-relaxed text-ink placeholder:text-ink-secondary focus:outline-none"
            />
          </div>
        ) : (
          <button
            onClick={() => setBulletinOpen(true)}
            className="mb-1 flex w-full items-center gap-2 rounded-lg px-2 py-1.5 text-left hover:bg-raised/40"
            title="Channel bulletin — shared instructions for every bot here"
          >
            <Pin size={12} className="shrink-0 text-ink-secondary" />
            <span
              className={cn("truncate text-[12.5px]", group.bulletin ? "text-ink-secondary" : "text-ink-secondary/60")}
              // the chip shows the first line clipped; the hover carries the
              // whole bulletin, which is the point of a shared instruction
              title={group.bulletin || undefined}
            >
              {group.bulletin.split("\n")[0] || "Add channel instructions…"}
            </span>
          </button>
        )}
      </div>}

      {/* Working folder card — the chip in the header toggles it */}
      {!setupPending && folderOpen && !group.dm && (
        <div className="w-full px-5">
          <div className="mb-1">
            <RoomWorkingFolder group={group} />
          </div>
        </div>
      )}

      {/* Pinned message banner — resolves against the room's full transcript */}
      {(() => {
        const pinned = group.messages.find((m) => m.id === group.pinnedMessageId && m.kind === "text");
        const text = pinned ? (pinned.text ?? "").replace(/\s+/g, " ").trim() : "";
        if (!pinned || !text) return null;
        const sender = pinned.role === "user" ? "You" : (pinned.from?.name ?? "A bot");
        return (
          <div className="w-full px-5">
            <div className="mb-2 flex items-center gap-2 rounded-lg border border-accent/25 bg-accent/[0.07] px-3 py-1.5">
              <Pin size={12} className="shrink-0 text-accent" />
              <button
                onClick={() => dispatch({ type: "focusMessage", threadId: group.threadId, messageId: pinned.id })}
                className="flex min-w-0 flex-1 items-baseline gap-2 text-left"
                title="Jump to the pinned message"
              >
                <span className="shrink-0 text-[11.5px] font-medium text-accent">{sender}</span>
                <span className="truncate text-[12.5px] text-ink-secondary" title={text}>{text}</span>
              </button>
              {group.supportsScopedMessagePins && (
                <button
                  onClick={() => dispatch({
                    type: "setGroupMessagePin",
                    groupId: group.id,
                    threadId: group.threadId,
                    pinnedMessageId: null,
                    expectedPinnedMessageId: pinned.id,
                  })}
                  aria-label="Unpin Message"
                  title="Unpin"
                  className="shrink-0 rounded p-0.5 text-ink-secondary hover:bg-raised hover:text-ink"
                >
                  <X size={13} />
                </button>
              )}
            </div>
          </div>
        );
      })()}

      <div className="relative flex min-h-0 flex-1 @container/chat-document">
      <div className="relative min-h-0 min-w-0 flex-1">
      <TurnErrorAnnouncement
        key={group.threadId}
        latestMessage={latestTurnErrorMessage(group.messages)}
        streamTailId={group.messages.at(-1)?.id}
      />
      <div
        ref={scrollRef}
        className="h-full overflow-x-hidden overflow-y-auto px-5 [overflow-anchor:none]"
        onWheel={(e) => {
          if (e.deltaY < 0) setBottomFollow(false);
          else if (atEnd()) setBottomFollow(true);
        }}
        onTouchStart={(e) => (touchY.current = e.touches[0]?.clientY ?? 0)}
        onTouchMove={(e) => {
          const y = e.touches[0]?.clientY ?? 0;
          if (y > touchY.current + 4) setBottomFollow(false);
          else if (atEnd()) setBottomFollow(true);
        }}
        onScroll={() => {
          const el = scrollRef.current;
          if (!el) return;
          const scrollTop = el.scrollTop;
          const resume = shouldResumeBottomFollow({
            following: followRef.current,
            previousScrollTop: previousScrollTop.current,
            scrollTop,
            distanceFromBottom: el.scrollHeight - scrollTop - el.clientHeight,
          });
          previousScrollTop.current = scrollTop;
          if (resume) setBottomFollow(true);
        }}
      >
        {setupPending ? (
          <div className="flex min-h-full w-full items-center py-8">
            <RoomSetup group={group} members={members} />
          </div>
        ) : (
        <div
          className="flex w-full flex-col gap-3"
          style={{ paddingBottom: `${Math.max(composerHeight + 24, 160)}px` }}
          role="log"
          aria-live="polite"
          aria-label={`Room ${group.name}`}
        >
          {group.messages.length === 0 && (
            <div className="flex flex-1 flex-col items-center justify-center gap-3 py-24 text-center">
              <div className="flex -space-x-2">
                {members.slice(0, 3).map((b) => (
                  <BotMascot
                    key={b.id}
                    color={b.color}
                    state="happy"
                    size={44}
                    motion="none"
                    motionKey={0}
                    animated={false}
                  />
                ))}
              </div>
              <div className="text-[17px] font-semibold text-ink">{group.name}</div>
              <div className="max-w-[380px] text-[14px] text-ink-secondary">
                {groupResponseHint(group, members)}
              </div>
            </div>
          )}
          {(hiddenCount > 0 || moreOnServer) && (
            <div className="flex justify-center pt-2">
              <button
                onClick={showEarlier}
                disabled={loadingEarlier}
                className="rounded-full border border-hairline/40 bg-panel px-3 py-1 text-[12.5px] text-ink-secondary hover:bg-raised hover:text-ink disabled:opacity-60"
              >
                {loadingEarlier
                  ? "Loading earlier messages…"
                  : hiddenCount > 0
                    ? `Show earlier messages (${hiddenCount} more)`
                    : "Load earlier messages"}
              </button>
            </div>
          )}
          <ConversationImagePreview key={group.threadId} messages={group.messages}>
            <Transcript
              group={group}
              members={members}
              messages={windowedMessages}
              transcript={group.messages}
              emergingId={popping?.id}
              onReply={setReplyTo}
            />
          </ConversationImagePreview>
          {laterCount > 0 && (
            <div className="flex justify-center">
              <button
                onClick={showLater}
                className="rounded-full border border-hairline/40 bg-panel px-3 py-1 text-[12.5px] text-ink-secondary hover:bg-raised hover:text-ink"
              >
                Show later messages ({laterCount} more)
              </button>
            </div>
          )}
          {(speaker || presenceVisible) && (
            <TurnPresence
              actorName={presenceSpeaker?.name}
              avatar={
                <BotMascot
                  color={presenceSpeaker?.color ?? "green"}
                  state={toolInFlight ? "working" : "thinking"}
                  size={36}
                  forward={false}
                  lookAround={1}
                  trackPointer={false}
                />
              }
              visible={presenceVisible}
              startedAt={presenceSpeaker?.activityStartedAt}
              label={activityLabel}
              answering={popping !== null}
              modelMark={presenceModel ? <ProviderMark driverKind={presenceModel.driverKind} model={presenceModel.model} size={14} /> : undefined}
              modelName={presenceModel?.name}
            >
              {popping ? (
                <div className="w-fit max-w-[min(42rem,78%)] rounded-2xl bg-card px-4 py-2.5 text-[length:var(--chat-text-body)] leading-relaxed text-ink">
                  <ChatMarkdown text={popping.text} />
                </div>
              ) : null}
            </TurnPresence>
          )}
        </div>
        )}
      </div>

      <div
        ref={composerContainerRef}
        className="absolute inset-x-0 bottom-0 z-[2] flex flex-col items-center"
      >
      {!follow && (
        <button
          onClick={() => {
            setBottomFollow(true);
            setTranscriptWindow({
              key: transcriptKey,
              start: tailDisplayWindowStart(group.messages, displayWindow),
              end: null,
            });
            requestAnimationFrame(() => {
              scrollRef.current?.scrollTo({ top: scrollRef.current.scrollHeight, behavior: "smooth" });
            });
          }}
          aria-label="Jump to Latest Messages"
          className="animate-pop-in relative z-10 mb-2 flex items-center gap-1.5 rounded-full border border-hairline/40 bg-raised px-3 py-1.5 text-[12.5px] text-ink shadow-lg hover:bg-raised-hover"
        >
          <ArrowDown size={13} /> Jump to Latest
        </button>
      )}
      <div className="w-full">
      <UpdateDrainNotice />
      <Composer
        key={group.threadId}
        group={group}
        members={members}
        locked={setupPending}
        replyTo={replyTo}
        onClearReply={() => setReplyTo(null)}
        onRestoreReply={(message) => setReplyTo((current) => current ?? message)}
      />
      </div>
      </div>
      </div>
      {documentView.opened && (
        <DocumentFeedbackPane
          key={JSON.stringify([group.id, group.threadId, documentView.opened.path])}
          target={{ kind: "room", id: group.id, threadId: group.threadId }}
          document={documentView.opened}
          documents={documentView.documents}
          canComment={group.supportsFileComments === true && !setupPending}
          onChoose={documentView.choose}
          onClose={documentView.close}
        />
      )}
      </div>
    </main>
  );
}
