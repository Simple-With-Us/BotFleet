import { keepCompositionKey } from "@/lib/composition-key";
import { createSTTSession, disposeAppleSTTSession, type STTSession } from "@/lib/call-stt";
import { sessionKeyterms } from "@/lib/stt-keyterms";
import { acceptComposerTranscript } from "@/lib/composer-dictation";
import { mergeCloudSttCapabilities } from "@/lib/cloud-stt-capabilities";
import { pickSTTProvider } from "@/lib/transcription-provider";
import { useTranscriptionAvailability } from "@/lib/use-transcription-availability";
import { track } from "@/lib/analytics";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type ComponentProps } from "react";
import { currentCall, useOnCall } from "@/lib/call";
import { ArrowUp, Check, Clock, Hand, Mic, Paperclip, ShieldCheck, Square, Users, Zap, Hash, AppWindow, MessageSquare, Pencil, Trash2, Terminal } from "lucide-react";
import { canStopBotTurn, useStore, visibleMessages, type Bot, type Group, type Message } from "@/state/store";
import { botSupportsImageAttachments } from "@/lib/model-images";
import { cn } from "@/lib/cn";
import { botThreadDraftId, foldSentDrafts, getDraft, getDraftAttachments, getStore, migrateThreadDraft, useComposerDraft, useFailedSendRestore, type SentDraft } from "@/lib/drafts";
import { BotMascot } from "./Avatar";
import { BotOffComposer } from "./BotOffComposer";
import { ComposerAttachments, pathForFile } from "./ComposerAttachments";
import { LocalComputerAutoWarning } from "./LocalComputerAutoWarning";
import {
  appendPastedText,
  composeMessage,
  fileFromNativeClipboardImage,
  filesFromClipboard,
  imageAttachmentFromFile,
  intakeFiles,
  isLongPaste,
  pasteAttachment,
  type Attachment,
  type PasteAttachment,
} from "@/lib/composer-attachments";
import { normalizeState } from "@/lib/mascot";
import { groupComposerHint, roomRespondersForComposer } from "@/lib/group-routing";
import { PendingApprovalActions, PendingApprovalPanel, pendingApprovals } from "./PendingApproval";
import { useDesktopCapabilities } from "./DesktopCapabilities";
import { ReplyQuote } from "./ReplyQuote";
import { instanceSupportsLocalComputer } from "@/lib/local-computer";
import { queuedChipLabel, useUpdateDrain } from "@/lib/update-control";
import { requiresLocalAutoConsent } from "../../shared/local-auto-consent";
import { resolveRoomLabels } from "../../shared/terminology";
import {
  parseBusySendDefault,
  shouldInterruptForBusySteer,
  type BusySendDefault,
} from "../../shared/busy-send-default.ts";
import { readCachedInventory } from "@/lib/connected-apps-cache";
import {
  autocompleteQueryAt,
  getAutocompleteCandidates,
  applyAutocomplete,
  type AutocompleteChoice,
} from "@/lib/composer-autocomplete";
import {
  botCommandAutocompleteChoices,
  fetchBotCommands,
} from "@/lib/bot-commands-client";
import type { BotCommandsResponse } from "../../shared/bot-commands.ts";

function PermissionModeSelector({ bot, onSetAuto }: { bot: Bot; onSetAuto: (auto: boolean) => void }) {
  const [open, setOpen] = useState(false);
  const wrapperRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    function handleClickOutside(e: MouseEvent) {
      if (wrapperRef.current && !wrapperRef.current.contains(e.target as Node)) setOpen(false);
    }
    document.addEventListener("mousedown", handleClickOutside);
    return () => document.removeEventListener("mousedown", handleClickOutside);
  }, []);

  useEffect(() => {
    if (!open) return;
    const closeOnEscape = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(false);
    };
    document.addEventListener("keydown", closeOnEscape);
    return () => document.removeEventListener("keydown", closeOnEscape);
  }, [open]);

  const mode = bot.autoApprove ? "auto" : "ask";
  const Icon = mode === "auto" ? ShieldCheck : Hand;
  const label = mode === "auto" ? "Approve for Me" : "Ask for Approval";

  return (
    <div className="relative flex items-center" ref={wrapperRef}>
      <button
        type="button"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-label={label}
        onClick={() => setOpen((current) => !current)}
        className="flex h-8 items-center gap-1.5 whitespace-nowrap rounded-full border border-hairline/20 bg-transparent px-3 text-[13px] text-ink-secondary hover:bg-raised hover:text-ink"
      >
        <Icon size={14} className="opacity-70" aria-hidden="true" />
        {label}
      </button>

      {open && (
        <div
          role="menu"
          aria-label={`Permission mode for ${bot.name}`}
          className="absolute bottom-full left-0 z-30 mb-2 w-80 overflow-hidden rounded-xl border border-hairline/40 bg-raised shadow-lg"
        >
          <div className="border-b border-hairline/20 px-4 py-3 text-[13px] font-medium text-ink-secondary">
            How should {bot.name} actions be approved?
          </div>
          <div className="flex flex-col py-1">
            <button
              type="button"
              role="menuitemradio"
              aria-checked={mode === "ask"}
              onClick={() => {
                onSetAuto(false);
                setOpen(false);
              }}
              className="flex items-start gap-3 px-4 py-3 text-left hover:bg-raised-hover"
            >
              <Hand size={16} className="mt-0.5 shrink-0 opacity-70" aria-hidden="true" />
              <div className="flex w-full flex-col gap-0.5">
                <div className="flex items-center justify-between text-[14px] text-ink">
                  Ask for Approval
                  {mode === "ask" && <Check size={14} aria-hidden="true" />}
                </div>
                <div className="text-[13px] text-ink-secondary">Ask before actions that need your permission</div>
              </div>
            </button>
            <button
              type="button"
              role="menuitemradio"
              aria-checked={mode === "auto"}
              onClick={() => {
                onSetAuto(true);
                setOpen(false);
              }}
              className="flex items-start gap-3 px-4 py-3 text-left hover:bg-raised-hover"
            >
              <ShieldCheck size={16} className="mt-0.5 shrink-0 opacity-70" aria-hidden="true" />
              <div className="flex w-full flex-col gap-0.5">
                <div className="flex items-center justify-between text-[14px] text-ink">
                  Approve for Me
                  {mode === "auto" && <Check size={14} aria-hidden="true" />}
                </div>
                <div className="text-[13px] text-ink-secondary">
                  Keep going automatically; destructive and sensitive actions still ask
                </div>
              </div>
            </button>
          </div>
        </div>
      )}
    </div>
  );
}

/** Renders the editable message composer and its pending attachments.
 *
 *  A 1:1 bot that is switched Off (shared/bot-power.ts) gets the disabled
 *  state instead: the harness refuses every new turn for it, so offering an
 *  input would only collect a message that can never send.  The chat above
 *  stays as it was, and the draft survives (it is keyed by bot, not by this
 *  component).  Rooms keep their composer: a message there still lands in the
 *  transcript, and an Off member is skipped with a notice. */
export function Composer(props: ComponentProps<typeof ComposerInner>) {
  const { state: store, dispatch: send } = useStore();
  const bot = props.bot;
  if (bot && !props.group && bot.off === true) {
    // Read the live record, not the prop, so a Turn On from another window
    // swaps the real composer back in without a remount of the whole chat.
    const live = store.bots.find((candidate) => candidate.id === bot.id) ?? bot;
    if (live.off === true) {
      return (
        <BotOffComposer
          botName={live.name}
          onTurnOn={() => send({ type: "updateBot", botId: live.id, patch: { off: false } })}
        />
      );
    }
  }
  return <ComposerInner {...props} />;
}

function ComposerInner({
  bot,
  group,
  members,
  onEditLast,
  replyTo,
  onClearReply,
  onRestoreReply,
  locked = false,
}: {
  bot?: Bot;
  group?: Group;
  members?: Bot[];
  onEditLast?: () => void;
  replyTo?: Message | null;
  onClearReply?: () => void;
  /** A send the server refused: put the message it replied to back. */
  onRestoreReply?: (message: Message) => void;
  /** New rooms keep the composer inert until their setup is saved or skipped. */
  locked?: boolean;
}) {
  const { state, dispatch } = useStore();
  const { capabilities } = useDesktopCapabilities();
  const cloudConfigured = useTranscriptionAvailability();
  const cloudStt = useMemo(
    () => mergeCloudSttCapabilities(state.config?.callStt?.cloud, cloudConfigured),
    [state.config?.callStt?.cloud, cloudConfigured],
  );
  const dictationAvailable = pickSTTProvider({
    cloudStt,
    appleSpeechAvailable: capabilities.dictation.available && Boolean(window.ogb?.speechStart),
    platform: window.ogb?.platform ?? "unknown",
    explicitPreference: state.config?.callStt?.provider ?? undefined,
    ladder: state.config?.callStt?.ladder,
  }).provider !== null;
  // Unified target: a 1:1 bot thread or a room. In a room the @ picker
  // offers members plus @everyone; explicit mentions override the room's
  // configured default responder.
  const busy = group ? Boolean(group.busyBotId) : Boolean(bot?.busy);
  // an engine with a live session takes a message INTO the running turn;
  // for those the composer never locks — the server steers instead of 409
  const canSteer =
    !group && Boolean(bot) && state.instances.find((i) => i.instanceId === bot!.modelSelection.instanceId)?.capabilities?.queueing === true;
  // a pending approval blocks the prompt until it is answered
  const threadId = group?.threadId ?? bot?.threadId ?? "";
  const hasStopTarget = group !== undefined || (bot !== undefined && canStopBotTurn(state, bot.id, threadId));
  // the VISIBLE branch only — an approval left on a branch you edited away
  // from must not keep blocking the composer
  const approvals = pendingApprovals(group ? group.messages : bot ? visibleMessages(bot) : []);
  const approval = approvals[0];
  const approvalBot = group
    ? members?.find((member) => member.id === approval?.message.from?.botId) ??
      members?.find((member) => member.id === group.busyBotId)
    : bot;
  const busyName = group
    ? (members?.find((b) => b.id === group.busyBotId)?.name ?? "A bot")
    : (bot?.name ?? "The bot");
  // Per-thread draft: switching bots unmounts this component, so both the
  // text and its attachment chips have to outlive it (see lib/drafts).
  // A browsed non-active thread drafts under its own key; the active
  // thread keeps the legacy per-bot key.
  const draftId = group
    ? `group:${group.id}:${group.threadId}`
    : botThreadDraftId(
        bot?.id ?? "",
        bot?.threadId ?? "",
        state.bots.find((candidate) => candidate.id === bot?.id)?.threadId ?? bot?.threadId ?? "",
      );
  const [text, setText, attachments, setAttachments] = useComposerDraft(draftId);
  // A thread typed while browsed drafts under its per-thread key; when
  // that thread becomes the active one this composer resolves the legacy
  // per-bot key instead.  Carry the text across so Switch keeps what was
  // typed — scoped to this bot going active on the migrated thread, so
  // closing a view or switching bots never moves text between threads.
  const prevDraftId = useRef(draftId);
  useEffect(() => {
    const previous = prevDraftId.current;
    prevDraftId.current = draftId;
    if (!bot || group || previous === draftId) return;
    const perThread = previous.match(/^bot:([^:]+):(.+)$/);
    const [, migratedBotId, migratedThreadId] = perThread ?? [];
    if (!migratedBotId || !migratedThreadId || `bot:${migratedBotId}` !== draftId || migratedBotId !== bot.id) return;
    const liveThreadId = state.bots.find((candidate) => candidate.id === bot.id)?.threadId;
    if (liveThreadId !== migratedThreadId) return;
    const store = getStore();
    migrateThreadDraft(store, previous, draftId);
    setText(getDraft(store, draftId));
    setAttachments(getDraftAttachments(store, draftId));
  }, [bot, group, draftId, state.bots, setText, setAttachments]);
  // The composer clears the moment a message goes out; a send the server
  // refuses, or cannot be reached for, hands it all back through this.
  const restoreFailedSend = useFailedSendRestore<Message>(threadId, onRestoreReply);
  const addAttachments = useCallback(
    (next: Attachment[]) => setAttachments((prev) => [...prev, ...next]),
    [setAttachments],
  );
  const removeAttachment = useCallback(
    (id: string) => setAttachments((prev) => prev.filter((a) => a.id !== id)),
    [setAttachments],
  );
  const displayPasteInChatBox = useCallback(
    /** Moves one pasted attachment into the editable draft and restores focus. */
    function displayPasteInChatBox(attachment: PasteAttachment) {
      const nextText = appendPastedText(text, attachment.text);
      setText(nextText);
      setAttachments((prev) => prev.filter((a) => a.id !== attachment.id));
      setCaret(nextText.length);
      setDismissedAt(null);
      requestAnimationFrame(() => {
        const input = inputRef.current;
        if (!input) return;
        input.focus();
        input.setSelectionRange(nextText.length, nextText.length);
      });
    },
    [text, setText, setAttachments],
  );
  const [recording, setRecording] = useState(false);
  const onCall = useOnCall();
  // Stop the independent composer microphone before the call overlay starts
  // its own session. Keep the draft, but never resume capture implicitly.
  useLayoutEffect(() => {
    if (onCall && recording) setRecording(false);
  }, [onCall, recording]);
  const [speechError, setSpeechError] = useState<string | null>(null);
  const [caret, setCaret] = useState(0);
  const [highlight, setHighlight] = useState(0);
  const [dismissedAt, setDismissedAt] = useState<number | null>(null); // Esc'd this @
  const inputRef = useRef<HTMLTextAreaElement>(null);
  // what was typed before the mic went on — partials append after it
  const baseText = useRef("");
  // Long-lived STT session for push-to-talk dictation. Created lazily on
  // first mic-on so the cloud-side assemblyai session only spins up when a
  // user explicitly opts into dictation. Composer is much simpler than
  // CallView: no queue, no approvals, just one ongoing capture turn at a time.
  const sttSessionRef = useRef<STTSession | null>(null);

  // image paste is offered only when every bot that will actually answer
  // can open one. sendGroup routes to mentions, else the room default —
  // `members.some` would let a mixed room send <attached-image> to Grok.
  const botSupportsImages = (candidate?: Bot) => botSupportsImageAttachments(state.instances, candidate);
  const imageTargetsSupport = (message: string) => {
    if (!group) return botSupportsImages(bot);
    const responders = roomRespondersForComposer(message, members ?? [], group);
    return responders.length > 0 && responders.every(botSupportsImages);
  };
  const engineSupportsImages = imageTargetsSupport(text);

  // ── Autocomplete picker (@ bots, # apps/channels, / slash commands) ──
  const [botCommands, setBotCommands] = useState<BotCommandsResponse | null>(null);
  useEffect(() => {
    if (!bot || group) {
      setBotCommands(null);
      return;
    }
    const botId = bot.id;
    const threadId = bot.threadId;
    setBotCommands(null);
    let cancelled = false;
    void fetchBotCommands(botId, threadId)
      .then((menu) => {
        if (cancelled) return;
        setBotCommands(menu);
      })
      .catch(() => {
        if (!cancelled) setBotCommands(null);
      });
    return () => {
      cancelled = true;
    };
  }, [bot?.id, bot?.threadId, group]);

  const triggerInfo = autocompleteQueryAt(text, caret);
  const candidates = useMemo(() => {
    if (!triggerInfo || triggerInfo.start === dismissedAt) return [];
    if (triggerInfo.trigger === "/") {
      if (!bot || group || !botCommands) return [];
      return botCommandAutocompleteChoices(botCommands, triggerInfo.query);
    }
    const connectedApps = readCachedInventory()?.services;
    const terminology = resolveRoomLabels(state.config?.terminology);
    return getAutocompleteCandidates(triggerInfo, {
      bots: state.bots,
      groups: state.groups,
      routines: state.routines,
      connectedApps,
      currentBotId: bot?.id,
      group,
      members,
      terminologySingular: terminology.singular,
    });
  }, [
    triggerInfo,
    dismissedAt,
    state.bots,
    state.groups,
    state.routines,
    state.config?.terminology,
    bot?.id,
    group,
    members,
    botCommands,
  ]);
  const pickerOpen = candidates.length > 0;
  const pickerLabel =
    triggerInfo?.trigger === "@"
      ? "Tag a Bot"
      : triggerInfo?.trigger === "/"
        ? "Slash Commands"
        : "Link an App or Channel";
  const pickerHeading =
    triggerInfo?.trigger === "@"
      ? "Bots"
      : triggerInfo?.trigger === "/"
        ? "Commands"
        : "Apps & Channels";

  useEffect(() => {
    const firstPickable = candidates.findIndex((candidate) => !candidate.disabled);
    setHighlight(firstPickable >= 0 ? firstPickable : 0);
  }, [triggerInfo?.start, triggerInfo?.query, candidates]);

  // one line at rest, then grow with the draft — hard cap at six lines
  useEffect(() => {
    const el = inputRef.current;
    if (!el) return;
    const line = parseFloat(getComputedStyle(el).lineHeight) || 24;
    const cap = line * 6;
    el.style.height = "0px";
    el.style.height = `${Math.max(line, Math.min(el.scrollHeight, cap))}px`;
  }, [text]);

  const pickCandidate = (choice: AutocompleteChoice) => {
    if (!triggerInfo || choice.disabled) return;
    const { text: nextText, caret: newCaret } = applyAutocomplete(text, caret, triggerInfo, choice);
    setText(nextText);
    setCaret(newCaret);
    // picking completes this tag — close the popup so the next Enter sends
    setDismissedAt(triggerInfo.start);
    requestAnimationFrame(() => {
      inputRef.current?.focus();
      inputRef.current?.setSelectionRange(newCaret, newCaret);
    });
  };

  // Rooms hold one message client-side while a member speaks; it auto-sends
  // the moment the room settles. 1:1 mid-turn sends still POST (the harness
  // queue), but stay off the transcript until drain — the chip here is the
  // pending row so they cannot become the active leaf mid-turn.
  const [queued, setQueued] = useState<{ text: string; replyToId?: string; sent: SentDraft<Message> } | null>(null);
  const pendingItems = useMemo(() => {
    if (group) {
      // The room's held message is one client-side entry, so the pill's entry
      // is built here rather than read from pendingQueued.  It carries the
      // same shape the bot branch gets, attachments included, so handleEditQueued
      // has one contract instead of two.
      return queued
        ? [{
            queueId: "group-queued",
            text: queued.text,
            at: Date.now(),
            reply: queued.sent.reply,
            attachments: queued.sent.attachments,
          }]
        : [];
    }
    if (!bot) return [];
    return state.pendingQueued?.[bot.threadId] ?? [];
  }, [group, queued, bot, state.pendingQueued]);

  /** Focus the composer and put the caret at the end of whatever it now holds.
 * Not entry.text: on a restore the box is the merged draft, which can be a
 * different length from the composed text the pill was showing. */
const focusCaretToEnd = useCallback(() => {
  requestAnimationFrame(() => {
    const input = inputRef.current;
    if (!input) return;
    input.focus();
    const end = input.value.length;
    input.setSelectionRange(end, end);
  });
}, []);

const handleEditQueued = useCallback((entry: { queueId: string; text: string; rawText?: string; reply?: Message; attachments: Attachment[] }) => {
    if (group && queued) {
      // The held message carries more than its text: the draft it took, which
      // is where the attachment chips live, and the reply it was aimed at.
      // Putting only entry.text back would leave the attachments stranded on
      // a queued item that no longer exists and drop the reply target, so the
      // restore path is the one a refused send already uses.
      const { sent } = queued;
      setQueued(null);
      restoreFailedSend(sent);
      return;
    }
    if (bot) {
      // The bot's queued entry carries reply (the Message, not just the id)
      // and the attachments, because the server only sees replyToId: putting
      // only entry.text back would drop the reply quote and the attachment
      // chips on the floor.  Restore through the same path a refused send
      // uses so the quote and the chips come back with the text.
      const sent: SentDraft<Message> = {
        draftId,
        threadId,
        text: entry.rawText ?? entry.text,
        attachments: entry.attachments,
        reply: entry.reply,
      };
      dispatch({
        type: "cancelQueued",
        botId: bot.id,
        queueId: entry.queueId,
        // Restore only once the harness has taken the queued message, and
        // only when it did: a fast resend while the DELETE is in flight sends
        // the original and the copy together, and restoring on failure leaves
        // the draft sitting beside a message that is still going to be sent.
        // A refusal keeps the pill and the error, and the person can edit
        // again.  The caret moves with the restore, because on this path the
        // box is still empty until the DELETE answers.
        onSettled: () => {
          restoreFailedSend(sent);
          focusCaretToEnd();
        },
      });
      return;
    }
  }, [group, bot, queued, draftId, threadId, dispatch, restoreFailedSend, focusCaretToEnd]);

  const handleCancelQueued = useCallback((queueId: string) => {
    if (group) {
      setQueued(null);
    } else if (bot) {
      dispatch({ type: "cancelQueued", botId: bot.id, queueId });
    }
  }, [group, bot, dispatch]);

  const stopTurn = useCallback(() => {
    if (group) {
      dispatch({ type: "interruptGroup", groupId: group.id });
    } else if (bot && hasStopTarget) {
      dispatch({ type: "interruptTurn", botId: bot.id, threadId });
    }
  }, [group, bot, hasStopTarget, threadId, dispatch]);
  const steerQueued = useCallback(() => {
    if (group) {
      stopTurn();
    } else if (bot && hasStopTarget && pendingItems.length > 0) {
      dispatch({
        type: "interruptTurn", botId: bot.id, threadId,
        expectedQueueIds: pendingItems.map((item) => item.queueId),
      });
    }
  }, [group, bot, hasStopTarget, pendingItems, threadId, dispatch, stopTurn]);
  // While an update holds new work, a queued send waits for the restart and
  // not for the bot, which may be idle.  The chip says so.
  const updateHolding = useUpdateDrain() !== null;
  // a chip on its own is a message: the send control has to appear for it
  const fileInput = useRef<HTMLInputElement>(null);
  const [autoWarn, setAutoWarn] = useState(false);
  const [attachmentNotice, setAttachmentNotice] = useState<string | null>(null);
  // Auto mode belongs to one bot; a room has several, each with its own.
  const autoBot = group ? undefined : bot;
  const pickFiles = async (picked: FileList | null) => {
    if (!picked?.length) return;
    const { attachments: added, notice } = await intakeFiles(Array.from(picked), {
      allowImages: engineSupportsImages,
      getPath: pathForFile,
      uploadImage: imageAttachmentFromFile,
    });
    if (added.length) addAttachments(added);
    // Keep file-specific failures beside the attachments. A successful
    // overlapping intake must not erase an earlier failure before it is read.
    if (notice) setAttachmentNotice(notice);
  };
  const setAuto = (auto: boolean) => {
    if (!autoBot) return;
    // Turning it on for a bot that drives THIS computer is the one case that
    // has to be acknowledged first. The flag the dialog sends is stripped by
    // the reducer rather than stored, so — exactly like the settings panel —
    // the warning is shown on every switch-on, not just the first.
    if (auto && !autoBot.autoApprove && requiresLocalAutoConsent(
      autoBot.computers,
      state.config?.botDefaults?.computers,
      state.config?.botDefaults?.allowedComputers,
      {
        hostPlatform: capabilities.host.platform,
        providerSupportsLocal: instanceSupportsLocalComputer(state.instances, autoBot),
      },
    )) {
      setAutoWarn(true);
      return;
    }
    dispatch({ type: "updateBot", botId: autoBot.id, patch: { autoApprove: auto } });
  };

  const hasContent = Boolean(text.trim()) || attachments.length > 0;
  const busySendDefault = hasStopTarget ? parseBusySendDefault(state.config?.busySendDefault) : "queue";
  const send = (opts?: { steerNow?: boolean; queueOnly?: boolean }) => {
    if (locked) return;
    if (attachments.some((attachment) => attachment.kind === "image")) {
      if (!imageTargetsSupport(text)) {
        dispatch({ type: "error", message: "The selected responder does not support image attachments." });
        return;
      }
      // The server knows the active task's model override and updates that
      // task (or the bot only when it inherits the default) before dispatch.
      // A composer-side bot patch would overwrite an unrelated default.
    }
    const t = composeMessage(text, attachments);
    if (!t) return;
    const sent: SentDraft<Message> = { draftId, threadId, text, attachments, reply: replyTo ?? undefined };
    const onError = () => restoreFailedSend(sent);
    if (busy && group) {
      if (opts?.steerNow) {
        dispatch({ type: "interruptGroup", groupId: group.id });
        dispatch({ type: "sendGroup", groupId: group.id, text: t, replyToId: replyTo?.id, onError });
      } else {
        // one message is held at a time: a second joins it, never replaces it
        setQueued((held) => {
          const merged = held ? foldSentDrafts(held.sent, sent) : sent;
          return { text: composeMessage(merged.text, merged.attachments), replyToId: merged.reply?.id, sent: merged };
        });
      }
      setText("");
      setAttachments([]);
      onClearReply?.();
      return;
    }
    if (group) {
      dispatch({ type: "sendGroup", groupId: group.id, text: t, replyToId: replyTo?.id, onError });
      track("message_sent", { room: true });
    } else if (bot) {
      let busyDelivery: BusySendDefault | undefined;
      if (opts?.queueOnly) busyDelivery = "queue";
      else if (opts?.steerNow && hasStopTarget) busyDelivery = "steer";
      else if (busy) busyDelivery = busySendDefault;
      const interruptForSteer = hasStopTarget && shouldInterruptForBusySteer(busy, busyDelivery, canSteer);
      dispatch({
        type: "send",
        botId: bot.id,
        text: t,
        // Composer text before compose.  Queued edit restores this, not the wire prompt.
        rawText: text,
        replyToId: replyTo?.id,
        reply: replyTo ?? undefined,
        attachments,
        onError,
        busyDelivery,
      });
      if (interruptForSteer) stopTurn();
      track("message_sent", {
        driver: bot.modelSelection?.instanceId,
        queued: busy && busyDelivery === "queue",
        steerNow: busyDelivery === "steer" && interruptForSteer,
      });
    }
    setText("");
    setAttachments([]);
    onClearReply?.();
  };
  useEffect(() => {
    if (busy || !queued) return;
    if (group) {
      if (queued.text.includes("<attached-image ") && !imageTargetsSupport(queued.text)) {
        dispatch({ type: "error", message: "The selected responder does not support image attachments." });
        restoreFailedSend(queued.sent);
        setQueued(null);
        return;
      }
      dispatch({
        type: "sendGroup",
        groupId: group.id,
        text: queued.text,
        replyToId: queued.replyToId,
        onError: () => restoreFailedSend(queued.sent),
      });
      track("message_sent", { room: true, queued: true });
    }
    setQueued(null);
  }, [busy, queued, group, members, state.instances, dispatch, restoreFailedSend]);

  // native dictation: partials stream into the input while the Swift
  // helper runs; the final transcript stays in the box, ready to edit/send
  useEffect(() => {
    if (!recording || onCall) return;
    let detached = false;
    let finalizing = false;
    let offTranscript: () => void = () => {};
    let offEnd: () => void = () => {};
    const bridge = window.ogb;
    if (!bridge) {
      setRecording(false);
      return;
    }
    setSpeechError(null);
    let session: STTSession | null = sttSessionRef.current;

    const handleTranscript = (line: { text: string; partial: boolean; error?: string }) => {
      if (acceptComposerTranscript(detached, finalizing, Boolean(currentCall())) && line.text) {
        const base = baseText.current;
        setText(base ? `${base} ${line.text}` : line.text);
      }
    };
    const handleEnd = ({ code, reason }: { code: number; reason?: string }) => {
      setRecording(false);
      if (code === 2) {
        setSpeechError(
          reason === "no-provider"
            ? "Add an AssemblyAI API key in Settings to use dictation on this computer."
            : "Dictation needs a working provider.\u00A0 Add an AssemblyAI key, or install the desktop app for macOS.",
        );
      } else if (code === 1) {
        setSpeechError(
          session?.provider === "assemblyai"
            ? "Cloud dictation stopped.\u00A0 Check the AssemblyAI key, connection, and microphone access."
            : reason === "helper-build-failed"
              ? "The dictation helper couldn't be built.\u00A0 Install Apple's Command Line Tools and try again."
              : "Dictation needs Microphone + Speech Recognition access — System Settings → Privacy & Security.",
        );
      }
    };

    const wireExisting = async () => {
      if (!session) {
        const status = await bridge.transcription?.status?.().catch(() => undefined);
        const hostPlatform = bridge.platform ?? "unknown";
        const choice = pickSTTProvider({
          cloudStt: mergeCloudSttCapabilities(state.config?.callStt?.cloud, Boolean(status?.configured)),
          appleSpeechAvailable: hostPlatform === "darwin" && capabilities.dictation.available,
          platform: hostPlatform,
          explicitPreference: state.config?.callStt?.provider ?? undefined,
          ladder: state.config?.callStt?.ladder,
        });
        if (choice.provider === null) {
          if (!detached) {
            setRecording(false);
            setSpeechError(
              choice.missing === "cloud-stt-key"
                ? "Add an AssemblyAI API key in Settings to use dictation on this computer."
                : "Dictation isn't available in this app build.",
            );
          }
          return;
        }
        if (detached) return;
        try {
          session = createSTTSession(choice.provider);
          sttSessionRef.current = session;
        } catch (error) {
          if (!detached) {
            setRecording(false);
            setSpeechError(error instanceof Error ? error.message : String(error));
          }
          return;
        }
      }
      if (detached || currentCall()) return;
      offTranscript = session.onTranscript(handleTranscript);
      offEnd = session.onEnd(handleEnd);
      session.start({ keyterms: sessionKeyterms([...(bot ? [bot.name] : []), ...(members?.map((member) => member.name) ?? [])], state.config?.callStt?.keyterms ?? []) }).catch(() => {
        if (!detached) {
          setRecording(false);
          setSpeechError(session?.provider === "assemblyai"
            ? "Cloud dictation couldn't start.\u00A0 Check the AssemblyAI key, connection, and microphone access."
            : "The microphone couldn't start.\u00A0 Check Microphone and Speech Recognition access.");
        }
      });
    };
    void wireExisting();

    return () => {
      detached = true;
      // A call takes the microphone, so drop the composer listener at once
      // and close its cloud socket without a final hidden draft update.
      const callStarted = Boolean(currentCall());
      const drainsFinal = session?.provider === "assemblyai" || session?.provider === "xai";
      finalizing = !callStarted && drainsFinal;
      if (callStarted) {
        offTranscript();
        offEnd();
      }
      // An ordinary mic-off still drains the last formatted cloud turn.
      void (async () => {
        try {
          if (session && drainsFinal && !callStarted) await session.finish();
          else await session?.stop();
        } catch {
          // A provider can close during navigation; still detach listeners.
        } finally {
          finalizing = false;
          offTranscript();
          offEnd();
          if (session?.provider === "apple") disposeAppleSTTSession(session);
          if (sttSessionRef.current === session) sttSessionRef.current = null;
        }
      })();
    };
  }, [recording, onCall]);

  const toggleMic = () => {
    if (onCall || !dictationAvailable || !window.ogb) {
      setSpeechError("Dictation isn't available in this build.");
      return;
    }
    baseText.current = text.trim();
    setRecording((r) => !r);
  };


  useEffect(() => {
    const onFocusComposer = () => {
      const el = inputRef.current;
      if (!el) return;
      el.focus();
      // Move to end of text if already has text
      if (el.value.length > 0) {
        el.setSelectionRange(el.value.length, el.value.length);
      }
    };
    window.addEventListener("focus-composer", onFocusComposer);
    return () => window.removeEventListener("focus-composer", onFocusComposer);
  }, []);

  useEffect(() => {
    // Automatically focus the composer when opening or switching to a bot, channel, or task
    const el = inputRef.current;
    if (!el) return;
    const active = document.activeElement;
    if (active && active !== el && (active.tagName === "INPUT" || active.tagName === "TEXTAREA" || (active as HTMLElement).isContentEditable)) {
      return;
    }
    el.focus();
    if (el.value.length > 0) {
      el.setSelectionRange(el.value.length, el.value.length);
    }
  }, [bot?.id, group?.id, bot?.threadId]);

  useEffect(() => {
    const onGlobalPaste = (e: ClipboardEvent) => {
      // Skip other editables (Search, Settings, CommandPalette, etc.) so file paste stays local.
      // Composer textarea (inputRef) and pastes outside any text field still run file intake;
      // filesFromClipboard returns [] for text-only clips, so text paste stays in textarea onPaste.
      const target = e.target as HTMLElement | null;
      if (
        target &&
        target !== inputRef.current &&
        (target.tagName === "INPUT" || target.tagName === "TEXTAREA" || target.isContentEditable)
      ) {
        return;
      }
      const intake = async (files: File[]) => {
        const { attachments: added, notice } = await intakeFiles(files, {
          allowImages: engineSupportsImages,
          getPath: pathForFile,
          uploadImage: imageAttachmentFromFile,
        });
        if (added.length) addAttachments(added);
        if (notice) setAttachmentNotice(notice);
      };
      const files = filesFromClipboard(e.clipboardData);
      if (files.length > 0) {
        e.preventDefault();
        void intake(files);
        return;
      }
      // A macOS screenshot copy can live only in the native pasteboard:
      // the DOM event then carries no file, and filesFromClipboard has
      // nothing to return.  Ask Electron for the native image instead --
      // but only when the paste carried no text, so a text paste is never
      // shadowed by a stale image still sitting in the pasteboard.
      const pastedText =
        e.clipboardData?.getData("text/plain") ||
        e.clipboardData?.getData("text") ||
        e.clipboardData?.getData("text/html") ||
        "";
      const readNativeImage = window.ogb?.readClipboardImage;
      if (!pastedText && readNativeImage) {
        void (async () => {
          const file = fileFromNativeClipboardImage(await readNativeImage().catch(() => null));
          if (file) await intake([file]);
        })();
      }
    };
    window.addEventListener("paste", onGlobalPaste);
    return () => window.removeEventListener("paste", onGlobalPaste);
  }, [engineSupportsImages, addAttachments]);

  return (
    <div className="pointer-events-none relative px-5 pb-3">
      <div
        aria-hidden
        className="pointer-events-none h-10 bg-gradient-to-t from-app to-transparent"
      />
      <div className="pointer-events-auto relative w-full overflow-hidden rounded-3xl border border-hairline/50 bg-raised shadow-[0_-10px_28px_rgba(20,24,32,0.08)]">
      <div className="px-3 pb-2 pt-2">
      {speechError && (
        <div className="mb-2 w-full rounded-lg border border-warning/30 bg-warning/10 px-3 py-2 text-[12px] text-warning">
          {speechError}
        </div>
      )}
        {pendingItems.length > 0 && (
          <div className="mb-2 flex flex-col gap-1.5 max-h-36 overflow-y-auto pr-0.5">
            {pendingItems.map((entry) => (
              <div
                key={entry.queueId}
                className="flex items-center gap-2 rounded-xl border border-hairline/40 bg-panel px-3 py-1.5 text-[12.5px] text-ink shadow-xs transition-colors hover:border-hairline"
              >
                <MessageSquare size={13} className="shrink-0 text-ink-secondary" aria-hidden="true" />
                <span
                  className="min-w-0 flex-1 truncate font-normal"
                  title={queuedChipLabel({ text: entry.text, busyName, draining: updateHolding })}
                >
                  {queuedChipLabel({ text: entry.text, busyName, draining: updateHolding })}
                </span>
                {/* Labeled actions, not bare glyphs: three 24px icons in a row were
                    easy to mis-tap, and "Steer" beside "Cancel" says which one
                    ends the wait.  The order is Steer, Edit, Cancel — Edit sits in
                    the middle so neither neighbour reads as its default.  The
                    accessible names stay the ones the screen readers and the
                    tests already use. */}
                <div className="flex shrink-0 items-center gap-2">
                  {hasStopTarget && <button
                    type="button"
                    onClick={steerQueued}
                    className={cn(
                      "inline-flex h-6 items-center gap-1 whitespace-nowrap rounded-md border px-2 text-[11.5px] font-medium leading-none transition-colors",
                      "border-accent/30 bg-accent/10 text-accent hover:bg-accent/15",
                    )}
                    title="Stops the current turn and sends this now."
                    aria-label="Steer Now"
                  >
                    <ArrowUp size={12} strokeWidth={2.5} aria-hidden="true" />
                    Steer
                  </button>}
                  <button
                    type="button"
                    onClick={() => handleEditQueued(entry)}
                    className={cn(
                      "inline-flex h-6 items-center gap-1 whitespace-nowrap rounded-md border px-2 text-[11.5px] font-medium leading-none transition-colors",
                      "border-hairline/40 bg-inset/30 text-ink-secondary hover:bg-raised hover:text-ink",
                    )}
                    title="Puts the message back in the composer to edit."
                    aria-label="Edit Queued Message"
                  >
                    <Pencil size={12} strokeWidth={2} aria-hidden="true" />
                    Edit
                  </button>
                  <button
                    type="button"
                    onClick={() => handleCancelQueued(entry.queueId)}
                    className={cn(
                      "inline-flex h-6 items-center gap-1 whitespace-nowrap rounded-md border px-2 text-[11.5px] font-medium leading-none transition-colors",
                      "border-hairline/40 bg-inset/30 text-ink-secondary hover:bg-raised hover:text-danger",
                    )}
                    title="Cancel Queued Message"
                    aria-label="Cancel Queued Message"
                  >
                    <Trash2 size={12} strokeWidth={2} aria-hidden="true" />
                    Cancel
                  </button>
                </div>
              </div>
            ))}
          </div>
        )}
        {pickerOpen && (
          <div
            role="listbox"
            aria-label={pickerLabel}
            className="absolute bottom-full left-2 z-20 mb-2 w-80 max-h-72 overflow-y-auto rounded-xl border border-hairline/40 bg-raised shadow-lg"
          >
            <div className="border-b border-hairline/20 px-3 py-1.5 text-[11px] font-medium uppercase tracking-wider text-ink-secondary">
              {pickerHeading}
            </div>
            {candidates.map((item, i) => (
              <button
                key={item.id}
                role="option"
                aria-selected={i === highlight}
                disabled={item.disabled}
                onClick={() => pickCandidate(item)}
                onMouseEnter={() => setHighlight(i)}
                className={cn(
                  "flex w-full items-center gap-2.5 px-3 py-2 text-left transition-colors",
                  i === highlight ? "bg-raised-hover" : "",
                  item.disabled ? "cursor-not-allowed opacity-50" : "",
                )}
              >
                {item.kind === "bot" ? (
                  item.bot ? (
                    <BotMascot
                      color={item.bot.color}
                      state={normalizeState(item.bot.mascotExpression) ?? "happy"}
                      size={24}
                    />
                  ) : (
                    <span className="flex size-6 shrink-0 items-center justify-center rounded-full bg-raised text-ink-secondary">
                      <Users size={14} aria-hidden="true" />
                    </span>
                  )
                ) : item.kind === "channel" ? (
                  <span className="flex size-6 shrink-0 items-center justify-center rounded-full bg-raised text-ink-secondary">
                    <Hash size={14} aria-hidden="true" />
                  </span>
                ) : item.kind === "routine" ? (
                  <span className="flex size-6 shrink-0 items-center justify-center rounded-full bg-raised text-accent">
                    <Zap size={14} aria-hidden="true" />
                  </span>
                ) : item.kind === "command" ? (
                  <span className="flex size-6 shrink-0 items-center justify-center rounded-full bg-raised text-accent">
                    <Terminal size={14} aria-hidden="true" />
                  </span>
                ) : (
                  <span className="flex size-6 shrink-0 items-center justify-center rounded-full bg-raised text-accent">
                    <AppWindow size={14} aria-hidden="true" />
                  </span>
                )}
                <div className="min-w-0 flex-1">
                  <div className="flex items-center gap-1.5">
                    <span className="truncate text-[14px] font-medium text-ink" title={item.name}>
                      {item.kind === "command" && item.command
                        ? item.command.label
                        : `${triggerInfo?.trigger ?? ""}${item.name}`}
                    </span>
                  </div>
                  {item.description && (
                    <div className="truncate text-[11.5px] text-ink-secondary" title={item.description}>
                      {item.description}
                    </div>
                  )}
                </div>
                <span className="shrink-0 rounded bg-raised px-1.5 py-0.5 text-[10.5px] font-medium text-ink-secondary border border-hairline/30">
                  {item.badge}
                </span>
              </button>
            ))}
          </div>
        )}
        {/* An approval takes over the composer: you answer it before you
            can type again, so a waiting bot is impossible to miss. */}
        {approval && (
          <div className="mb-2 overflow-hidden rounded-2xl border border-accent/40 bg-card">
            <PendingApprovalPanel
              pending={approval}
              count={approvals.length}
              index={0}
              bypassActive={Boolean(approvalBot?.bypassPermissions)}
            />
            <PendingApprovalActions
              pending={approval}
              threadId={threadId}
              bot={approvalBot}
              totalCount={approvals.length}
              onCancelTurn={hasStopTarget ? stopTurn : undefined}
            />
          </div>
        )}
        {replyTo && (
          <div className="mb-2 px-1">
            <ReplyQuote
              message={replyTo}
              fallbackName={bot?.name}
              onClear={onClearReply}
            />
          </div>
        )}
        <ComposerAttachments
          items={attachments}
          onAdd={addAttachments}
          onRemove={removeAttachment}
          onDisplayInChatBox={displayPasteInChatBox}
          allowImages={engineSupportsImages}
          notice={attachmentNotice}
          onNotice={setAttachmentNotice}
        />
        <div className="relative grid grid-cols-[auto_1fr_auto] items-center gap-x-2">
          <input
            ref={fileInput}
            type="file"
            multiple
            className="hidden"
            onChange={(e) => {
              void pickFiles(e.target.files);
              // same file twice in a row still fires onChange
              e.target.value = "";
            }}
          />
          {!locked && (
            <div className="col-start-1 row-start-2 mt-1 flex items-center gap-1">
              <button
                type="button"
                onClick={() => fileInput.current?.click()}
                aria-label="Attach a File"
                title="Attach a File"
                className="flex size-8 shrink-0 items-center justify-center rounded-full text-ink-secondary hover:bg-control hover:text-ink"
              >
                <Paperclip size={17} aria-hidden="true" />
              </button>
              {autoBot && <PermissionModeSelector bot={autoBot} onSetAuto={setAuto} />}
            </div>
          )}
          <textarea
          ref={inputRef}
          rows={1}
          value={text}
          onChange={(e) => {
            setText(e.target.value);
            setCaret(e.target.selectionStart ?? e.target.value.length);
            setDismissedAt(null);
          }}
          onPaste={(e) => {
            // rely on onGlobalPaste for files to prevent double-intake
            const pasted = e.clipboardData?.getData("text/plain") || e.clipboardData?.getData("text") || e.clipboardData?.getData("text/html");
            if (!pasted || !isLongPaste(pasted)) {
              // auto-grow on normal text paste
              setTimeout(() => {
                if (inputRef.current) {
                  inputRef.current.style.height = "0px";
                  inputRef.current.style.height = inputRef.current.scrollHeight + "px";
                }
              }, 0);
              return;
            }
            e.preventDefault();
            // Preserve native paste replacement semantics: if text was
            // selected, the attachment replaces that selection.
            const start = e.currentTarget.selectionStart;
            const end = e.currentTarget.selectionEnd;
            if (start !== end) {
              setText(`${text.slice(0, start)}${text.slice(end)}`);
              setCaret(start);
            }
            setAttachments((prev) => [...prev, pasteAttachment(pasted)]);
          }}
          onKeyUp={(e) => setCaret((e.target as HTMLTextAreaElement).selectionStart ?? 0)}
          onClick={(e) => setCaret((e.target as HTMLTextAreaElement).selectionStart ?? 0)}
          onKeyDown={(e) => {
            if (keepCompositionKey(e)) return;
            if (pickerOpen) {
              if (e.key === "ArrowDown" || e.key === "ArrowUp") {
                e.preventDefault();
                const delta = e.key === "ArrowDown" ? 1 : -1;
                if (candidates.length === 0) return;
                let next = highlight;
                for (let step = 0; step < candidates.length; step += 1) {
                  next = (next + delta + candidates.length) % candidates.length;
                  if (!candidates[next]?.disabled) {
                    setHighlight(next);
                    break;
                  }
                }
                return;
              }
              if (e.key === "Enter" || e.key === "Tab") {
                const choice = candidates[highlight];
                if (choice && !choice.disabled) {
                  e.preventDefault();
                  pickCandidate(choice);
                  return;
                }
              }
              if (e.key === "Escape") {
                e.preventDefault();
                setDismissedAt(triggerInfo?.start ?? null);
                return;
              }
            }
            // an empty composer + ArrowUp = edit your last message (like a chat app)
            if (e.key === "ArrowUp" && !hasContent && onEditLast) {
              e.preventDefault();
              onEditLast();
              return;
            }
            // When queued messages exist and input is empty, Cmd/Ctrl+Enter steers all queued messages
            if (hasStopTarget && pendingItems.length > 0 && !hasContent && (e.metaKey || e.ctrlKey) && e.key === "Enter") {
              e.preventDefault();
              steerQueued();
              return;
            }
            // Shift+Enter inserts a newline; plain Enter sends; Alt/Cmd+Enter steers immediately when busy
            if (e.key === "Enter" && !e.shiftKey) {
              e.preventDefault();
              if (busy && hasStopTarget && (e.altKey || e.metaKey)) {
                if (group) send({ steerNow: true });
                else send(busySendDefault === "queue" ? { steerNow: true } : { queueOnly: true });
              } else {
                send();
              }
            }
            if (e.key === "Escape" && recording) setRecording(false);
          }}
          disabled={Boolean(approval) || locked}
          placeholder={
            locked
              ? "Finish room setup to start chatting"
              : approval
              ? "Answer the approval above to continue"
              : recording
              ? "Listening…"
              : hasStopTarget && pendingItems.length > 0
              ? "Cmd/Ctrl+Enter steers all queued messages"
              : busy && busySendDefault === "steer" && canSteer
                ? `${busyName} is working — Enter sends this into the running turn`
              : busy
                ? group
                  ? `${busyName} is working — Enter queues your message`
                  : busySendDefault === "steer"
                    ? `${busyName} is working — Enter steers after stopping the turn`
                    : `${busyName} is working — sends when this turn finishes`
                : group
                  ? `Message ${group.name} — ${groupComposerHint(group, members ?? [])}`
                  : `Message ${bot?.name ?? ""}`
          }
          aria-label={`Message ${group ? group.name : (bot?.name ?? "")}`}
            className="col-span-full row-start-1 max-h-[9rem] min-h-6 w-full resize-none overflow-y-auto self-center bg-transparent px-1 py-1 text-[length:var(--chat-text-body)] leading-6 text-ink placeholder:italic placeholder:text-ink-secondary focus:outline-none"
          />
          <div className="col-start-3 row-start-2 mt-1 flex items-center gap-1">
          {busy && !locked && hasStopTarget && (
          <button
            onClick={stopTurn}
            aria-label="Stop This Turn"
            className="flex size-8 shrink-0 items-center justify-center rounded-full text-ink-secondary hover:bg-raised hover:text-ink"
            title="Stop"
          >
            <Square size={14} className="fill-current" aria-hidden="true" />
          </button>
        )}
        {!locked && !busy && !hasContent && !onCall && dictationAvailable && (
          <button
            onClick={toggleMic}
            aria-label={recording ? "Stop Dictation" : "Start Dictation"}
            className={cn(
              "flex size-8 shrink-0 items-center justify-center rounded-full",
              recording
                ? "animate-pulse bg-danger/20 text-danger"
                : "text-ink-secondary hover:bg-raised hover:text-ink",
            )}
            title={recording ? "Stop Dictation (Esc)" : "Dictate"}
          >
            <Mic size={18} aria-hidden="true" />
          </button>
        )}
        {hasContent && !locked && busy && hasStopTarget && busySendDefault === "queue" && (
          <button
            type="button"
            onClick={() => send({ steerNow: true })}
            aria-label="Steer Now (send and interrupt current turn)"
            title="Steer Now — send message and interrupt current turn immediately (Alt+Enter)"
            className="flex h-8 items-center gap-1 rounded-full bg-accent px-2.5 text-[12px] font-medium text-white shadow-sm hover:brightness-110"
          >
            <Zap size={13} className="fill-current" aria-hidden="true" />
            <span>Steer Now</span>
          </button>
        )}
        {hasContent && !locked && busy && !group && busySendDefault === "steer" && (
          <button
            type="button"
            onClick={() => send({ queueOnly: true })}
            aria-label="Queue Message (wait until current turn finishes)"
            title="Queue — wait until the current turn finishes before sending (Alt+Enter)"
            className="flex h-8 items-center gap-1 rounded-full bg-raised px-2.5 text-[12px] font-medium text-ink-secondary hover:bg-raised-hover hover:text-ink"
          >
            <Clock size={13} aria-hidden="true" />
            <span>Queue</span>
          </button>
        )}
        {hasContent && !locked && (
          <button
            type="button"
            onClick={(e) => {
              if (busy && hasStopTarget && e.altKey) {
                if (group) send({ steerNow: true });
                else send(busySendDefault === "queue" ? { steerNow: true } : { queueOnly: true });
              } else {
                send();
              }
            }}
            aria-label={
              busy && busySendDefault === "steer" && canSteer
                ? "Send into the running turn"
                : busy
                  ? busySendDefault === "queue"
                    ? (hasStopTarget ? "Queue Message (Alt+Click to Steer Now)" : "Queue Message")
                    : "Steer after stopping the turn (Alt+Click to queue)"
                  : "Send Message"
            }
            title={
              busy && busySendDefault === "steer" && canSteer
                ? "Send into the running turn"
                : busy
                  ? busySendDefault === "queue"
                    ? (hasStopTarget ? "Sends when the current turn finishes (Alt+Click to Steer Now)" : "Sends when the current turn finishes")
                    : "Stops the turn and sends now (Alt+Click to queue)"
                  : "Send"
            }
            className={cn(
              "flex size-8 shrink-0 items-center justify-center rounded-full text-white",
              busy && busySendDefault === "queue" ? "bg-raised text-ink-secondary hover:bg-raised-hover" : "bg-accent hover:brightness-110",
            )}
          >
            {busy && busySendDefault === "queue" ? <Clock size={15} aria-hidden="true" /> : <ArrowUp size={17} aria-hidden="true" />}
          </button>
        )}
          </div>
        </div>
      </div>
      </div>
      <div className="pointer-events-auto">
      <LocalComputerAutoWarning
        open={autoWarn}
        onCancel={() => setAutoWarn(false)}
        onConfirm={() => {
          if (autoBot) {
            dispatch({
              type: "updateBot",
              botId: autoBot.id,
              patch: { autoApprove: true, acknowledgeLocalAuto: true },
            });
          }
          setAutoWarn(false);
        }}
      />
      </div>
    </div>
  );
}
