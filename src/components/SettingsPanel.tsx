import { AlertTriangle, Bug, ChevronDown, ChevronLeft, Crown, FolderOpen, X } from "lucide-react";
import { useEffect, useState } from "react";
import { api, useStore, type Bot } from "@/state/store";
import type { BotUpdatePatch } from "@/state/bot-patch-queue";
import { CompactionActionGate } from "@/state/compaction-actions";
import { stateForBot } from "@/lib/mascot";
import { CloudBackendPicker } from "./CloudBackendPicker";
import { BotFallbackModels } from "./BotFallbackModels";
import { ModelPicker } from "./ModelPicker";
import { ModelSettings } from "./ModelSettings";
import { useDesktopCapabilities } from "./DesktopCapabilities";
import { cn } from "@/lib/cn";
import { railAsideClass } from "@/lib/layout-rails";
import { requestNotificationPermission } from "@/lib/notify";
import { botUsage, costCaption, formatTokens, formatUsd, hasFiniteCost } from "@/lib/usage";
import { shortPath } from "@/lib/short-path";
import { botCloudBackend, cloudBackendInherited, cloudDestinationLabel } from "@/lib/cloud-backend";
import {
  COMPUTER_REACH_CHECKING,
  cloudBackendUnavailableNote,
  computerDestinationDisabledReason,
  engineReachKnown,
  instanceSupportsCloudComputer,
  instanceSupportsLocalComputer,
  localComputerDisabledReason,
  localComputerSelectable,
  runsOnDisabledNote,
} from "@/lib/local-computer";
import { BotProfileAvatarCard } from "./BotProfileAvatarCard";
import { BotPowerToggle } from "./BotPowerToggle";
import { ConfirmDialog } from "./ConfirmDialog";
import {
  BOT_OFF_AFTER_TURN,
  BOT_OFF_KEEP_ON,
  BOT_OFF_STOP_AND_POWER_OFF,
  botOffWhileRunningBody,
  botOffWhileRunningTitle,
} from "../../shared/bot-power";
import { BotSkillsPanel } from "./BotSkillsPanel";
import { ConnectorToolsSettings } from "./ConnectorToolsSettings";
import { McpServersSettings, type McpServerView } from "./McpServersSettings";
import { LocalComputerAutoWarning, shouldWarnBeforeAddingLocalAuto } from "./LocalComputerAutoWarning";
import { BypassPermissionsWarning } from "./BypassPermissionsWarning";
import {
  BYPASS_LOCAL_COMPUTER_WARNING_BODY,
  BYPASS_LOCAL_COMPUTER_WARNING_TITLE,
  BypassLocalComputerControl,
} from "./BypassLocalComputerControl";
import { evaluateModelRiskForBypass } from "../../shared/model-safety";
import { bypassCoverageNote } from "../../shared/bypass-coverage";
import { VoiceSettings } from "./VoiceSettings";
import { AutoReviewCard } from "./AutoReviewCard";
import { BOT_PROFILE_LIMITS } from "../../shared/bot-profile";
import { botCapabilityGates, historySummaryGate, toolRoundsGate } from "@/lib/bot-settings-gates";
import { MaxToolRoundsField } from "./MaxToolRoundsField";
import { HistoryCompressionField } from "./HistoryCompressionField";
import { requiresLocalAutoConsent } from "../../shared/local-auto-consent";
import { effortLabel } from "@/lib/model-effort";
import { selectionEffortLevels, selectionWithEffort } from "@/lib/model-pick";
import { CONNECTED_APPS_HEADING, connectedAppsBlurb } from "@/lib/connected-apps-copy";
import { BotAlwaysAllowCard } from "./BotAlwaysAllowCard";

function Field({
  label,
  children,
}: {
  label: string;
  children: React.ReactNode;
}) {
  return (
    <label className="block">
      <div className="mb-1.5 text-[13px] text-ink-secondary">{label}</div>
      {children}
    </label>
  );
}

/** What this bot has spent across its tasks. Cost is captioned by how the
 * engine is billed — on a subscription the figure is an equivalent. */
function BotUsageCard({ bot }: { bot: Bot }) {
  const { state, dispatch } = useStore();
  const usage = botUsage(bot);
  const instance = state.instances.find((i) => i.instanceId === bot.modelSelection.instanceId);
  if (usage.turns === 0) return null;
  return (
    <div className="rounded-xl bg-card p-4">
      <div className="flex items-baseline justify-between">
        <div className="text-[15px] font-medium text-ink">Usage</div>
        <button
          onClick={() => dispatch({ type: "toggleAppSettings", open: true, section: "usage" })}
          className="text-[12px] text-ink-secondary hover:text-ink"
        >
          All Bots →
        </button>
      </div>
      <div className="mt-3 grid grid-cols-3 gap-3 text-[13px]">
        <div>
          <div className="text-[11.5px] uppercase tracking-wide text-ink-secondary">Turns</div>
          <div className="mt-0.5 tabular-nums text-ink">{usage.turns}</div>
        </div>
        <div>
          <div className="text-[11.5px] uppercase tracking-wide text-ink-secondary">Tokens</div>
          <div className="mt-0.5 tabular-nums text-ink" title={`${formatTokens(usage.input)} in · ${formatTokens(usage.output)} out`}>
            {formatTokens(usage.input + usage.output)}
          </div>
        </div>
        <div>
          <div className="text-[11.5px] uppercase tracking-wide text-ink-secondary">Cost</div>
          <div className="mt-0.5 tabular-nums text-ink">{hasFiniteCost(usage.costUsd) ? formatUsd(usage.costUsd) : "—"}</div>
        </div>
      </div>
      <div className="mt-2 text-[12px] text-ink-secondary">
        {hasFiniteCost(usage.costUsd) ? `Cost ${costCaption(instance?.snapshot.billing)}.` : "This engine doesn't report a price; tokens are counted."}
      </div>
    </div>
  );
}

const inputCls =
  "w-full rounded-lg border border-hairline/40 bg-inset px-3 py-2.5 text-[15px] text-ink placeholder:text-ink-secondary focus:outline-none focus:border-hairline";

/** Where a bot's shell tools run. Set per bot; each task pins its own copy
 * on its first turn (the server does the pinning — Claude keeps sessions
 * per project folder, so a folder must not move under a live task). The
 * PATCH is made directly rather than through updateBot: the server
 * validates the path and a rejected folder must not stick in local state. */
function WorkingFolder({ bot }: { bot: Bot }) {
  const { capabilities } = useDesktopCapabilities();
  const home = capabilities.host.homeDir;
  const [draft, setDraft] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const canPick = Boolean(window.ogb?.pickFolder);
  const task = bot.tasks?.find((t) => t.threadId === bot.threadId);
  const pinned = task?.cwd; // undefined = not yet, null = legacy home, string = folder
  const pinnedElsewhere = pinned !== undefined && (pinned ?? undefined) !== bot.cwd;

  const save = async (cwd: string | null) => {
    setSaving(true);
    setError(null);
    try {
      await api(`/api/bots/${bot.id}`, { method: "PATCH", body: JSON.stringify({ cwd }) });
      setDraft(null);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setSaving(false);
    }
  };
  const pick = async () => {
    const chosen = await window.ogb?.pickFolder?.(bot.cwd);
    if (chosen) void save(chosen);
  };

  return (
    <div className="rounded-xl bg-card p-4">
      <div className="text-[15px] font-medium text-ink">Working Folder</div>
      <div className="mt-0.5 text-[13px] text-ink-secondary">Where this bot runs its shell and file tools.</div>
      {canPick ? (
        <div className="mt-3 flex items-center gap-2">
          <div className="min-w-0 flex-1 truncate rounded-lg border border-hairline/40 bg-inset px-3 py-2 font-mono text-[12.5px] text-ink" title={bot.cwd}>
            {bot.cwd ? shortPath(bot.cwd, home) : <span className="text-ink-secondary">Private bot workspace</span>}
          </div>
          <button onClick={() => void pick()} disabled={saving} className="flex shrink-0 items-center gap-1.5 rounded-lg bg-control px-3 py-2 text-[13px] text-ink hover:bg-raised-hover disabled:opacity-50">
            <FolderOpen size={14} /> Choose…
          </button>
          {bot.cwd && (
            <button onClick={() => void save(null)} disabled={saving} className="shrink-0 rounded-lg px-2 py-2 text-[13px] text-ink-secondary hover:text-ink disabled:opacity-50">
              Clear
            </button>
          )}
        </div>
      ) : (
        <form
          className="mt-3 flex items-center gap-2"
          onSubmit={(e) => {
            e.preventDefault();
            // an emptied field clears the folder — the server wants null
            void save((draft ?? bot.cwd ?? "").trim() || null);
          }}
        >
          <input
            className={cn(inputCls, "font-mono text-[12.5px]")}
            placeholder="Private bot workspace — or an absolute path"
            value={draft ?? bot.cwd ?? ""}
            onChange={(e) => setDraft(e.target.value)}
          />
          <button type="submit" disabled={saving || draft === null} className="shrink-0 rounded-lg bg-control px-3 py-2 text-[13px] text-ink hover:bg-raised-hover disabled:opacity-50">
            Save
          </button>
        </form>
      )}
      {error && <div className="mt-2 text-[12px] text-danger">{error}</div>}
      {pinnedElsewhere && (
        <div className="mt-2 text-[12px] text-ink-secondary">
          New tasks start here. This task is pinned to {pinned ? <span className="font-mono">{shortPath(pinned, home)}</span> : "the home folder"} — start a new task to use the new folder.
        </div>
      )}
    </div>
  );
}

interface MemoryTopic {
  name: string;
  bytes: number;
}

const formatBytes = (bytes: number) => (bytes < 1024 ? `${bytes} B` : `${Math.round(bytes / 102.4) / 10} KB`);

/** MEMORY.md + memory/ topic files, surfaced so the user can read and fix
 * what the bot believes. Fetched on expand, not on mount: settings opens for
 * every bot and most visits never look at memory — and an expand also
 * re-reads, so notes the bot wrote mid-session show up on the next open. */
function MemoryCard({ bot }: { bot: Bot }) {
  const [open, setOpen] = useState(false);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [text, setText] = useState("");
  const [dirty, setDirty] = useState(false);
  const [truncated, setTruncated] = useState(false);
  const [topics, setTopics] = useState<MemoryTopic[]>([]);
  const [saving, setSaving] = useState(false);
  const [topic, setTopic] = useState<{ name: string; text: string } | null>(null);

  const load = async () => {
    setLoading(true);
    setError(null);
    setTopic(null);
    try {
      const result: { text: string; truncated: boolean; topics: MemoryTopic[] } = await api(
        `/api/bots/${bot.id}/memory`,
      );
      setText(result.text);
      setTruncated(result.truncated);
      setTopics(result.topics);
      setDirty(false);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setLoading(false);
    }
  };

  const save = async () => {
    setSaving(true);
    setError(null);
    try {
      const result: { truncated: boolean } = await api(`/api/bots/${bot.id}/memory`, {
        method: "PUT",
        body: JSON.stringify({ text }),
      });
      setTruncated(result.truncated);
      setDirty(false);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setSaving(false);
    }
  };

  const openTopic = async (name: string) => {
    setError(null);
    try {
      setTopic(await api(`/api/bots/${bot.id}/memory/topics/${encodeURIComponent(name)}`));
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    }
  };

  return (
    <div className="rounded-xl bg-card p-4">
      <button
        className="flex w-full items-center justify-between gap-4 text-left"
        aria-expanded={open}
        onClick={() => {
          const next = !open;
          setOpen(next);
          if (next) void load();
        }}
      >
        <div>
          <div className="text-[15px] font-medium text-ink">Memory</div>
          <div className="mt-0.5 text-[13px] text-ink-secondary">
            Notes this bot keeps between tasks — plain files you can edit.
          </div>
        </div>
        <ChevronDown size={16} className={cn("shrink-0 text-ink-secondary transition-transform", open && "rotate-180")} />
      </button>

      {open && loading && <div className="mt-3 text-[13px] text-ink-secondary">Loading…</div>}

      {open && !loading && topic && (
        <div className="mt-3">
          <div className="flex items-center justify-between gap-2">
            <span className="truncate font-mono text-[12.5px] text-ink" title={`memory/${topic.name}`}>memory/{topic.name}</span>
            <button
              onClick={() => setTopic(null)}
              className="shrink-0 rounded-md px-2 py-1 text-[13px] text-ink-secondary hover:bg-control hover:text-ink"
            >
              Back
            </button>
          </div>
          <pre className="mt-2 max-h-[240px] overflow-auto whitespace-pre-wrap rounded-lg border border-hairline/40 bg-inset p-3 font-mono text-[12.5px] leading-relaxed text-ink">
            {topic.text}
          </pre>
        </div>
      )}

      {open && !loading && !topic && (
        <div className="mt-3">
          <textarea
            className={cn(inputCls, "min-h-[160px] resize-y font-mono text-[12.5px] leading-relaxed")}
            value={text}
            placeholder={"Nothing remembered yet.\u00a0 The bot writes durable notes here — or add your own."}
            aria-label="Bot memory"
            onChange={(e) => {
              setText(e.target.value);
              setDirty(true);
            }}
          />
          <div className="mt-2 flex items-center gap-3">
            <button
              onClick={() => void save()}
              disabled={saving || !dirty}
              className="rounded-lg bg-control px-3 py-1.5 text-[13px] text-ink hover:bg-raised-hover disabled:opacity-50"
            >
              {saving ? "Saving…" : "Save"}
            </button>
            {truncated && (
              <span className="text-[11.5px] text-ink-secondary">
                Over the budget — only the top of this file loads each turn.
              </span>
            )}
          </div>
          {topics.length > 0 && (
            <div className="mt-3">
              <div className="mb-1.5 text-[12px] font-medium uppercase tracking-[0.08em] text-ink-secondary">
                Topic files
              </div>
              <div className="overflow-hidden rounded-lg border border-hairline/40">
                {topics.map((entry) => (
                  <button
                    key={entry.name}
                    onClick={() => void openTopic(entry.name)}
                    className="flex w-full items-center justify-between gap-2 border-b border-hairline/40 px-3 py-2 text-left last:border-b-0 hover:bg-control/60"
                  >
                    <span className="truncate font-mono text-[12.5px] text-ink" title={entry.name}>{entry.name}</span>
                    <span className="shrink-0 text-[11.5px] text-ink-secondary">{formatBytes(entry.bytes)}</span>
                  </button>
                ))}
              </div>
            </div>
          )}
        </div>
      )}

      {error && <div className="mt-2 text-[12px] text-danger">{error}</div>}
    </div>
  );
}

export function SettingsPanel({ bot }: { bot: Bot }) {
  const { state, dispatch, flushBotPatches, confirmBotPatches } = useStore();
  // Compact Now waits on a settings confirmation before it posts;
  // Revert posts at once.  The gate keeps a Revert clicked during
  // that wait from losing to the compact it raced.
  const [compactionGate] = useState(() => new CompactionActionGate());
  const { capabilities } = useDesktopCapabilities();
  const providerSupportsLocal = instanceSupportsLocalComputer(state.instances, bot);
  const localSelectable = localComputerSelectable({ capabilities, providerSupportsLocal });
  const [localAutoWarning, setLocalAutoWarning] = useState<"auto" | "local" | "bypassLocal" | null>(null);
  // The switch is held open while this is true, so the bot is still On until
  // the person has said what should happen to the turn it is running.
  const [powerOffWhileRunning, setPowerOffWhileRunning] = useState(false);
  const localDisabledReason = localComputerDisabledReason({ capabilities, providerSupportsLocal });
  const autoWouldUseLocal = requiresLocalAutoConsent(
    bot.computers,
    state.config?.botDefaults?.computers,
    state.config?.botDefaults?.allowedComputers,
    {
      hostPlatform: capabilities.host.platform,
      providerSupportsLocal,
    },
  );
  // Resolved the way the server resolves it, so this panel's destination
  // label, its backend picker, its Start-VPS toggle, AND the
  // destination-disabled check above all describe the machine the bot will
  // actually open — not the empty field it happens to carry.  Hoisted above
  // `destinationDisabled` because that helper takes cloudBackend too.
  const cloudBackend = botCloudBackend(bot, state.config?.botDefaults?.cloudBackend);
  const platformIsMac =
    capabilities.host.platform === "darwin" ||
    (capabilities.host.platform === "other" && globalThis.navigator?.userAgent.includes("Mac") === true);
  const reachReady = engineReachKnown({
    instances: state.instances,
    hydrationStatus: state.hydration.status,
  });
  // The server refuses an unsupported destination at turn time; the picker
  // should not have offered it.  See computerDestinationDisabledReason.
  const destinationDisabled = (mode: "cloud" | "vm" | "local" | "off"): string | null => {
    if (mode === "local") return localSelectable ? null : localDisabledReason;
    if (mode === "cloud" || mode === "vm") {
      if (!reachReady) return COMPUTER_REACH_CHECKING;
      return computerDestinationDisabledReason(mode, state.instances, bot, cloudBackend, platformIsMac);
    }
    return null;
  };
  const vpsSupported = reachReady && instanceSupportsCloudComputer(state.instances, bot, "vps");
  const boxSupported = reachReady && instanceSupportsCloudComputer(state.instances, bot, "box");
  const cloudNote = reachReady
    ? cloudBackendUnavailableNote(state.instances, bot, platformIsMac)
    : COMPUTER_REACH_CHECKING;
  const cloudPickerVisible = !(bot.computers?.length) || Boolean(bot.computers?.includes("cloud"));
  const runsOnNote = runsOnDisabledNote(
    destinationDisabled("cloud"),
    destinationDisabled("vm"),
    cloudNote,
    cloudPickerVisible,
  );
  // The MCP servers this bot may mount:  the workspace's shared ones and
  // this bot's own.  The listing names a server's credential FIELDS and
  // never their values, so nothing secret reaches the panel.
  const [mcpServers, setMcpServers] = useState<McpServerView[]>([]);
  const [mcpError, setMcpError] = useState<string | null>(null);
  useEffect(() => {
    let live = true;
    void api(`/api/bots/${bot.id}/mcp-servers`)
      .then((result: { servers?: McpServerView[] }) => {
        if (live) setMcpServers(result.servers ?? []);
      })
      .catch((error: Error) => {
        // The list is empty when the read fails, and the reason is logged:
        // a fetch outage that leaves no trace is the hardest kind of
        // failure to notice.
        console.warn("[mcp-servers] the bot's MCP servers could not be read", error);
        if (live) setMcpServers([]);
      });
    return () => {
      live = false;
    };
  }, [bot.id, bot.mcpServers, bot.ownMcpServers]);

  const patch = (
    p: Partial<BotUpdatePatch> & {
      // Panel-only fields the broad PATCH boundary (BotUpdatePatch) does not
      // carry:  everything else derives from the canonical queue type, so a
      // future whitelist on the queue cannot silently drop a setting the
      // panel shows as saved.
      autoReview?: Bot["autoReview"];
      bypassLocalComputer?: Bot["bypassLocalComputer"];
      alwaysAllow?: Bot["alwaysAllow"];
      connectorTools?: Bot["connectorTools"];
      mcpServers?: Bot["mcpServers"] | null;
      ownMcpServers?: Bot["ownMcpServers"];
    },
  ) => dispatch({ type: "updateBot", botId: bot.id, patch: p });
  const alwaysAllow = bot.alwaysAllow ?? [];
  const activeState = stateForBot(bot);
  const mascotMotion = state.mascotMotion?.botId === bot.id ? state.mascotMotion : null;
  const modelRisk = evaluateModelRiskForBypass(bot.modelSelection?.model, bot.modelSelection?.instanceId);
  const [bypassWarningOpen, setBypassWarningOpen] = useState(false);
  // One read of the engine's capabilities for the whole panel, so a control
  // can never disagree with its neighbour about which engine this is.  See
  // lib/bot-settings-gates.ts.
  const gates = botCapabilityGates(state.instances, bot);
  const engine = gates.engine;
  const { canCoordinate, canUseConnectedApps, canUseMcpServers } = gates;
  const roundsGate = toolRoundsGate(state.instances, bot);
  const historyGate = historySummaryGate(state.instances, bot);
  // Null when the engine asks and the broker answers, which is the common case.
  const bypassNote = bypassCoverageNote(engine?.capabilities?.bypassCoverage ?? "asks");
  const connectedAppsConfigured = state.config?.composio?.configured === true;
  // The apps that are actually usable, so the card does not claim
  // Composio access for a workspace that has a key and nothing connected.
  const connectedAppsInventory = state.connectedApps;
  const connectedAppsEnabled = bot.composio !== false;
  const sectionName = bot.section?.trim() || "General";
  const currentChief = state.bots.find(
    (candidate) =>
      candidate.chiefOfStaff &&
      (candidate.section?.trim() || "") === (bot.section?.trim() || ""),
  );

  return (
    <>
    <aside className={railAsideClass("w-[400px]")}>
      {/* Header */}
      <div className="flex items-center justify-between px-4 py-3">
        <button
          onClick={() => dispatch({ type: "toggleSettings", open: false })}
          aria-label="Collapse Bot Profile"
          title="Collapse Bot Profile"
          className="flex size-10 items-center justify-center rounded-md text-ink-secondary hover:bg-control hover:text-ink"
        >
          <ChevronLeft size={18} />
        </button>
        <span className="text-[15px] font-semibold text-ink">Bot Profile</span>
        <button
          onClick={() => dispatch({ type: "toggleSettings", open: false })}
          aria-label="Close Bot Profile"
          title="Close Bot Profile"
          className="flex size-10 items-center justify-center rounded-md text-ink-secondary hover:bg-control hover:text-ink"
        >
          <X size={18} />
        </button>
      </div>

      <div className="flex-1 overflow-y-auto px-5 pb-5">
        <div className="flex flex-col gap-4 pt-4">
          <BotProfileAvatarCard
            bot={bot}
            activeState={activeState}
            mascotMotion={mascotMotion}
            onPatch={patch}
          />

          <Field label="Name">
            <input
              className={inputCls}
              maxLength={BOT_PROFILE_LIMITS.name}
              value={bot.name}
              onChange={(e) => patch({ name: e.target.value })}
            />
          </Field>
          <Field label="Title">
            <input
              className={inputCls}
              maxLength={BOT_PROFILE_LIMITS.title}
              placeholder="Describe what your bot does"
              value={bot.title}
              onChange={(e) => patch({ title: e.target.value })}
            />
          </Field>
          <Field label="Description">
            <textarea
              className={cn(inputCls, "min-h-[96px] resize-none")}
              maxLength={BOT_PROFILE_LIMITS.description}
              placeholder="What this bot is for"
              value={bot.description}
              onChange={(e) => patch({ description: e.target.value })}
            />
          </Field>

          {/* Switching a working bot Off is really two decisions — stop the turn
              now, or stop it starting from now — and the switch cannot tell
              which one was meant.  Only a busy bot has a turn to decide about,
              so only a busy bot is asked, and it stays On until they answer. */}
          <BotPowerToggle
            off={bot.off === true}
            onChange={(off) => {
              if (off && bot.busy) {
                setPowerOffWhileRunning(true);
                return;
              }
              patch({ off });
            }}
          />

          <div className={cn(
            "rounded-xl border p-4",
            bot.chiefOfStaff ? "border-accent/40 bg-accent/10" : "border-hairline/40 bg-card",
          )}>
            <div className="flex items-center gap-3">
              <span className={cn(
                "flex size-8 shrink-0 items-center justify-center rounded-lg",
                bot.chiefOfStaff ? "bg-accent text-white" : "bg-control text-ink-secondary",
              )}>
                <Crown size={17} />
              </span>
              <div className="min-w-0 flex-1">
                <div className="text-[15px] font-medium text-ink">Chief of Staff</div>
                <div className="text-[11.5px] text-ink-secondary">One for {sectionName}</div>
              </div>
              <button
                role="switch"
                aria-checked={Boolean(bot.chiefOfStaff)}
                aria-label="Chief of Staff"
                disabled={!bot.chiefOfStaff && !canCoordinate}
                onClick={() => patch({ chiefOfStaff: !bot.chiefOfStaff })}
                title={!bot.chiefOfStaff && !canCoordinate ? "This engine cannot contact other bots" : undefined}
                className={cn(
                  "relative h-[26px] w-[44px] shrink-0 rounded-full transition-colors disabled:cursor-not-allowed disabled:opacity-40",
                  bot.chiefOfStaff ? "bg-accent" : "bg-control",
                )}
              >
                <span
                  className={cn(
                    "absolute top-[3px] size-5 rounded-full bg-white transition-all",
                    bot.chiefOfStaff ? "left-[21px]" : "left-[3px]",
                  )}
                />
              </button>
            </div>
            <div className="mt-3 text-[13px] leading-relaxed text-ink-secondary">
              {bot.chiefOfStaff && !canCoordinate
                ? "This bot still holds the role, but its current engine cannot contact teammates.  Choose a coordination-capable engine to restore coordination."
                : bot.chiefOfStaff
                  ? `This is the primary contact for ${sectionName}. It can create and coordinate specialists in this section, then combine their work into one answer.`
                : !canCoordinate
                  ? "Choose an engine that supports bot coordination to let this bot coordinate teammates."
                  : currentChief
                    ? `Make this bot the ${sectionName} Chief and hand the role over from ${currentChief.name}.`
                    : `Make this bot the primary contact for the ${sectionName} section.`}
            </div>
          </div>

          <div className="flex items-center justify-between gap-4 rounded-xl bg-card p-4">
            <div>
              <div className="text-[15px] font-medium text-ink">
                Ask me before contacting other bots
              </div>
              <div className="mt-0.5 text-[13px] text-ink-secondary">
                {bot.approvePeerComms
                  ? "This bot will stop and ask before it reaches out to another bot."
                  : "Let this bot talk to teammates on its own, without a confirmation step."}
              </div>
            </div>
            <button
              role="switch"
              aria-checked={Boolean(bot.approvePeerComms)}
              aria-label="Ask me before contacting other bots"
              disabled={!bot.approvePeerComms && !canCoordinate}
              onClick={() => patch({ approvePeerComms: !bot.approvePeerComms })}
              title={!bot.approvePeerComms && !canCoordinate ? "This engine cannot contact other bots" : undefined}
              className={cn(
                "relative h-[26px] w-[44px] shrink-0 rounded-full transition-colors disabled:cursor-not-allowed disabled:opacity-40",
                bot.approvePeerComms ? "bg-accent" : "bg-control",
              )}
            >
              <span
                className={cn(
                  "absolute top-[3px] size-5 rounded-full bg-white transition-all",
                  bot.approvePeerComms ? "left-[21px]" : "left-[3px]",
                )}
              />
            </button>
          </div>

          <BotAlwaysAllowCard
            alwaysAllow={alwaysAllow}
            onRemove={(key) => patch({ alwaysAllow: alwaysAllow.filter((entry) => entry !== key) })}
          />

          <div className="flex items-center justify-between gap-4 rounded-xl bg-card p-4">
            <div>
              <div className="text-[15px] font-medium text-ink">{CONNECTED_APPS_HEADING}</div>
              <div className="mt-0.5 text-[13px] text-ink-secondary">
                {connectedAppsBlurb({
                  configured: connectedAppsConfigured,
                  canUse: canUseConnectedApps,
                  enabled: connectedAppsEnabled,
                  apps: connectedAppsInventory?.apps ?? null,
                  authoritative: connectedAppsInventory?.authoritative !== false,
                })}
              </div>
            </div>
            <button
              role="switch"
              aria-checked={connectedAppsEnabled}
              aria-label="Let this bot use connected Composio apps"
              disabled={
                !connectedAppsEnabled && (!connectedAppsConfigured || !canUseConnectedApps)
              }
              onClick={() => patch({ composio: !connectedAppsEnabled })}
              title={
                !connectedAppsEnabled && !connectedAppsConfigured
                  ? "Composio is not set up for this workspace"
                  : !connectedAppsEnabled && !canUseConnectedApps
                    ? "This engine cannot call Composio tools"
                    : undefined
              }
              className={cn(
                "relative h-[26px] w-[44px] shrink-0 rounded-full transition-colors disabled:cursor-not-allowed disabled:opacity-40",
                connectedAppsEnabled ? "bg-accent" : "bg-control",
              )}
            >
              <span
                className={cn(
                  "absolute top-[3px] size-5 rounded-full bg-white transition-all",
                  connectedAppsEnabled ? "left-[21px]" : "left-[3px]",
                )}
              />
            </button>
          </div>

          {connectedAppsConfigured && canUseConnectedApps && connectedAppsEnabled && (
            <ConnectorToolsSettings bot={bot} onPatch={patch} />
          )}

          {canUseMcpServers && (
            <McpServersSettings
              bot={bot}
              servers={mcpServers}
              onPatch={(mcpPatch) => patch(mcpPatch)}
              onError={setMcpError}
            />
          )}
          {mcpError && (
            <div className="rounded-xl border border-danger/40 bg-inset px-4 py-3 text-[13px] text-danger">
              {mcpError}
            </div>
          )}

          <div className="rounded-xl bg-card p-4 flex flex-col gap-4">
            <ModelPicker
              bot={bot}
              contained
              label={<div className="text-[15px] font-medium text-ink">Primary Model</div>}
            />
            
            <BotFallbackModels bot={bot} onChange={(modelSelection) => patch({ modelSelection })} />
          </div>

          {(() => {
            const effortLevels = selectionEffortLevels(engine, bot.modelSelection);
            if (!effortLevels.length && !bot.modelSelection.effort) return null;
            return (
              <div className="rounded-xl bg-card p-4">
                <div className="text-[15px] font-medium text-ink">Reasoning</div>
                {/* Says what the app does, not what the engine ends up at:
                    Codex applies a level to the whole thread and has no way to
                    take one back, so "currently: engine default" was a promise
                    we could not keep for a thread that had already been sent
                    one. Sending nothing is true on every engine. */}
                <div className="mt-0.5 text-[13px] text-ink-secondary">
                  {effortLevels.length
                    ? "How hard this bot thinks."
                    : "This model does not support reasoning effort."}
                </div>
                {effortLevels.length > 0 ? (
                  <div className="mt-3 flex overflow-hidden rounded-lg border border-hairline/40">
                    {([undefined, ...effortLevels] as const).map((level, i) => (
                      <button
                        key={level ?? "default"}
                        aria-pressed={bot.modelSelection.effort === level}
                        onClick={() => patch({ modelSelection: selectionWithEffort(bot.modelSelection, level) })}
                        className={cn(
                          "flex-1 py-1.5 text-[13px]",
                          i > 0 && "border-l border-hairline/40",
                          bot.modelSelection.effort === level
                            ? "bg-control text-ink"
                            : "text-ink-secondary hover:bg-control/60 hover:text-ink",
                        )}
                      >
                        {effortLabel(level)}
                      </button>
                    ))}
                  </div>
                ) : (
                  <button
                    onClick={() => patch({ modelSelection: selectionWithEffort(bot.modelSelection, undefined) })}
                    className="mt-3 rounded-lg border border-hairline/40 bg-control px-3 py-1.5 text-[13px] font-medium text-ink hover:bg-control/80"
                  >
                    Clear Saved Reasoning ({bot.modelSelection.effort})
                  </button>
                )}
              </div>
            );
          })()}

          <ModelSettings
            instance={engine}
            selection={bot.modelSelection}
            showEffort={false}
            disabled={Boolean(bot.busy)}
            onChange={(modelSelection) => patch({ modelSelection })}
          />

          {roundsGate.visible && (
            <MaxToolRoundsField
              value={bot.maxToolRounds}
              onChange={(maxToolRounds) => patch({ maxToolRounds })}
              gate={roundsGate}
            />
          )}

          {historyGate.visible && (
            <HistoryCompressionField
              maxHistoryTurns={bot.maxHistoryTurns}
              historySummaryModel={bot.historySummaryModel}
              contextPolicy={bot.contextPolicy}
              contextBudgetKind={bot.contextBudgetKind}
              contextBudgetValue={bot.contextBudgetValue}
              contextSummary={bot.contextSummary}
              pendingManualCompaction={bot.pendingManualCompaction}
              busy={Boolean(bot.busy)}
              onMaxHistoryTurns={(maxHistoryTurns) => patch({ maxHistoryTurns })}
              onHistorySummaryModel={(historySummaryModel) => patch({ historySummaryModel })}
              onContextConfig={(next) => patch(next)}
              onCompactNow={() => {
                const compactToken = compactionGate.beginCompact();
                void (async () => {
                  // The server compacts under the bot's SAVED settings,
                  // and a settings change made just before this click is
                  // still inside the patch queue's debounce — posting
                  // first would compact under the old settings and
                  // persist coverage for a configuration the user just
                  // replaced.  Flush the queue so the save lands first —
                  // and gate the POST on confirmation that it landed:
                  // the queue draining is not confirmation.  A rejected
                  // save leaves the server on the old settings (the
                  // queue's error path has already surfaced that and
                  // rolled the panel back), so compacting then would
                  // persist a summary under settings the user replaced
                  // and the server never accepted.  The reconciled bot
                  // answers for the lost-response case too: when the
                  // PATCH committed despite its response being lost,
                  // the saved values match and the POST proceeds.
                  if (confirmBotPatches) {
                    const saved = await confirmBotPatches(bot.id);
                    const persisted =
                      saved !== null &&
                      (saved.contextPolicy ?? undefined) === (bot.contextPolicy ?? undefined) &&
                      (saved.contextBudgetKind ?? undefined) === (bot.contextBudgetKind ?? undefined) &&
                      (saved.contextBudgetValue ?? undefined) === (bot.contextBudgetValue ?? undefined);
                    if (!persisted) {
                      console.warn("[history-compaction] Compact Now skipped: the settings change did not persist");
                      return;
                    }
                  } else {
                    await flushBotPatches(bot.id);
                  }
                  // A Revert clicked while the confirmation was in
                  // flight cancels this compact: its clear has already
                  // posted, and a compact landing after it would
                  // recreate the coverage the revert just removed.
                  if (!compactionGate.compactMayPost(compactToken)) {
                    console.warn("[history-compaction] Compact Now skipped: superseded by a revert");
                    return;
                  }
                  await api(`/api/bots/${encodeURIComponent(bot.id)}/compact`, { method: "POST" });
                })().catch((error: Error) => {
                  console.warn("[history-compaction] the Compact Now request failed", error.message);
                });
              }}
              onRevertCompaction={() => {
                compactionGate.cancelCompact();
                void api(`/api/bots/${encodeURIComponent(bot.id)}/compact/clear`, { method: "POST" }).catch((error: Error) => {
                  console.warn("[history-compaction] the revert compaction request failed", error.message);
                });
              }}
              gate={historyGate}
            />
          )}

          <div className="rounded-xl bg-card p-4">
            <div className="text-[15px] font-medium text-ink">Computer</div>
            <div className="mt-0.5 text-[13px] text-ink-secondary">
              {bot.computers?.length
                ? "Which computers this bot can use — pick more than one and it chooses per task"
                : bot.computers
                  ? "This bot has no computer"
                  : "Where this bot's computer runs (currently: auto)"}
            </div>
            <div className="mt-3 flex overflow-hidden rounded-lg border border-hairline/40">
              {([
                // The cloud destination is whichever backend this bot resolves
                // to.  Labelling it "ASCII.dev Box" while the bot is headed
                // for a VPS tells the person the wrong thing about where their
                // bot is about to click — and reading the bot's own field did
                // exactly that for every bot inheriting a "vps" default.
                ["cloud", cloudDestinationLabel(cloudBackend)],
                ["vm", "Local VM"],
                ["local", typeof window !== "undefined" && (window.ogb?.platform === "darwin" || (typeof navigator !== "undefined" && navigator.userAgent.includes("Mac"))) ? "This Mac" : "This Computer"],
                ["off", "Off"],
              ] as const).map(([mode, label], i) => {
                const blocked = destinationDisabled(mode);
                const selected = mode === "off"
                  ? bot.computers !== undefined && bot.computers.length === 0
                  : (bot.computers ?? []).includes(mode as any);
                return (
                <button
                  key={mode}
                  type="button"
                  disabled={Boolean(blocked)}
                  title={blocked ?? undefined}
                  onClick={() => {
                    if (mode === "off") {
                      patch({ computers: [] });
                      return;
                    }
                    if (mode === "local" && shouldWarnBeforeAddingLocalAuto(bot.computers, bot.autoApprove)) {
                      setLocalAutoWarning("local");
                      return;
                    }
                    const cur = bot.computers ?? [];
                    const nxt = cur.includes(mode as any) ? cur.filter(c => c !== mode) : [...cur, mode as any];
                    patch({ computers: nxt });
                  }}
                  className={cn(
                    "flex-1 py-1.5 text-[13px] capitalize",
                    i > 0 && "border-l border-hairline/40",
                    blocked && "cursor-not-allowed opacity-40",
                    selected ? "bg-control text-ink font-medium" : "text-ink-secondary",
                    !blocked && !selected && "hover:bg-control/60 hover:text-ink",
                  )}
                >
                  {label}
                </button>
                );
              })}
            </div>
            {runsOnNote && (
              <div className="mt-2 text-[11.5px] leading-relaxed text-ink-secondary">
                {runsOnNote}
              </div>
            )}
            {(bot.computers ?? []).length > 1 && (
              <div className="mt-3 rounded-lg bg-inset px-3 py-2.5 text-[11.5px] text-ink-secondary">
                This bot has {(bot.computers ?? []).length} computers and its own tools for each.  It picks per task,
                preferring a remote desktop and using this computer only when the work genuinely needs it.
              </div>
            )}
            {(!(bot.computers?.length) || bot.computers?.includes("cloud")) && (
              <>
                <CloudBackendPicker
                  value={cloudBackend}
                  inherited={cloudBackendInherited(bot)}
                  vpsSupported={vpsSupported}
                  boxSupported={boxSupported}
                  engineName={engine?.displayName}
                  unavailableNote={cloudNote}
                  onChange={(backend) => patch({ cloudBackend: backend })}
                />
                {!(bot.computers?.length) && cloudBackend === "vps" && (
                  <div className="mt-3 flex items-center justify-between gap-4 rounded-lg bg-inset px-3 py-2.5">
                    <div className="min-w-0">
                      <div className="text-[13px] text-ink">Start VPS automatically</div>
                      <div className="mt-0.5 text-[11.5px] text-ink-secondary">
                        Off by default.  When enabled, Auto may create or wake this bot's managed container.
                      </div>
                    </div>
                    <button
                      role="switch"
                      aria-checked={Boolean(bot.autoStartVps)}
                      aria-label="Start VPS automatically"
                      onClick={() => patch({ autoStartVps: !bot.autoStartVps })}
                      className={cn(
                        "relative h-6 w-11 shrink-0 rounded-full transition-colors",
                        bot.autoStartVps ? "bg-accent" : "bg-control",
                      )}
                    >
                      <span
                        className={cn(
                          "absolute top-[3px] size-[18px] rounded-full bg-white transition-all",
                          bot.autoStartVps ? "left-[22px]" : "left-[4px]",
                        )}
                      />
                    </button>
                  </div>
                )}
              </>
            )}
          </div>

          <BotUsageCard bot={bot} />
          <WorkingFolder bot={bot} />

          {/* keyed so switching bots never shows one bot's notes under another's name */}
          <MemoryCard key={bot.id} bot={bot} />

          {/* Skills sit beside Memory because they are the same kind of
              thing: plain files in the bot's workspace that a person owns.
              Keyed for the same reason — one bot's imports must never show
              under another's name, and the read-then-enable gate is a
              per-bot decision. */}
          <BotSkillsPanel key={`skills-${bot.id}`} bot={bot} driverKind={engine?.driverKind} />

          <div className="flex items-center justify-between gap-4 rounded-xl bg-card p-4">
            <div>
              <div className="text-[15px] font-medium text-ink">Auto Mode</div>
              <div className="mt-0.5 text-[13px] text-ink-secondary">
                {(bot.computers ?? []).includes("local")
                  ? bot.autoApprove
                    ? "Keeps going on this computer — you'll still be asked about anything destructive, and about questions it asks you."
                    : "Approve each action on this computer yourself. Turn on to let this bot keep working without stopping to ask."
                  : bot.autoApprove
                  ? "Keeps going on its own — you'll still be asked about anything destructive, and about questions it asks you."
                  : "Approve each action yourself. Turn on to let this bot keep working without stopping to ask."}
              </div>
            </div>
            <button
              role="switch"
              aria-checked={Boolean(bot.autoApprove)}
              aria-label="Auto Mode"
              onClick={() => {
                if (!bot.autoApprove && autoWouldUseLocal) setLocalAutoWarning("auto");
                else patch({ autoApprove: !bot.autoApprove });
              }}
              className={cn(
                "relative h-[26px] w-[44px] shrink-0 rounded-full transition-colors",
                bot.autoApprove ? "bg-accent" : "bg-control",
              )}
            >
              <span
                className={cn(
                  "absolute top-[3px] size-5 rounded-full bg-white transition-all",
                  bot.autoApprove ? "left-[21px]" : "left-[3px]",
                )}
              />
            </button>
          </div>

          <div className="rounded-xl bg-card p-4">
            <div className="flex items-center justify-between gap-4">
              <div>
                <div className="flex items-center gap-2">
                  <span className="text-[15px] font-medium text-ink">Bypass Permissions</span>
                  {modelRisk.isDangerous && (
                    <span className="rounded-full bg-danger/10 px-2 py-0.5 text-[11px] font-semibold text-danger">
                      High-Risk Model
                    </span>
                  )}
                  {bot.bypassPermissions && (
                    <span className="rounded-full bg-accent/15 px-2 py-0.5 text-[11px] font-semibold text-accent">
                      Active
                    </span>
                  )}
                </div>
                <div className="mt-0.5 text-[13px] text-ink-secondary">
                  {bot.bypassPermissions
                    ? "Executing tools, shell commands, and routine proposals autonomously without approval cards.  Requests that control This Mac still ask, unless Bypass Including This Mac is on."
                    : "Automatically approve all tool, command, and routine requests without stopping for manual approval cards.  Requests that control This Mac still ask."}
                </div>
              </div>
              <button
                role="switch"
                aria-checked={Boolean(bot.bypassPermissions)}
                aria-label="Bypass Permissions"
                onClick={() => {
                  if (bot.bypassPermissions) {
                    patch({ bypassPermissions: false });
                  } else {
                    setBypassWarningOpen(true);
                  }
                }}
                className={cn(
                  "relative h-[26px] w-[44px] shrink-0 rounded-full transition-colors",
                  bot.bypassPermissions ? "bg-accent" : "bg-control",
                )}
              >
                <span
                  className={cn(
                    "absolute top-[3px] size-5 rounded-full bg-white transition-all",
                    bot.bypassPermissions ? "left-[21px]" : "left-[3px]",
                  )}
                />
              </button>
            </div>
            <BypassLocalComputerControl
              bypassPermissions={Boolean(bot.bypassPermissions)}
              bypassLocalComputer={Boolean(bot.bypassLocalComputer)}
              onTurnOff={() => patch({ bypassLocalComputer: false })}
              onRequestOn={() => setLocalAutoWarning("bypassLocal")}
            />
            {bypassNote && (
              <div className="mt-3 text-[12px] leading-relaxed text-ink-secondary">{bypassNote}</div>
            )}
            {modelRisk.isDangerous && (
              <div className="mt-3 flex items-start gap-2 rounded-lg border border-warning/40 bg-warning/10 p-2.5 text-[12px] text-warning">
                <AlertTriangle size={15} className="mt-0.5 shrink-0" />
                <div>
                  <span className="font-semibold">{modelRisk.model}: </span>
                  {modelRisk.warningBody}
                </div>
              </div>
            )}
          </div>

          <AutoReviewCard bot={bot} onMode={(autoReview) => patch({ autoReview })} />

          <VoiceSettings bot={bot} onPatch={patch} />

          <div className="flex items-center justify-between gap-4 rounded-xl bg-card p-4">
            <div>
              <div className="text-[15px] font-medium text-ink">
                Notifications
              </div>
              <div className="mt-0.5 text-[13px] text-ink-secondary">
                Get notified when this bot finishes or needs input
              </div>
            </div>
            <button
              role="switch"
              aria-checked={bot.notifications}
              aria-label="Bot Notifications"
              onClick={() => {
                const enabled = !bot.notifications;
                if (enabled) void requestNotificationPermission();
                patch({ notifications: enabled });
              }}
              className={cn(
                "relative h-[26px] w-[44px] shrink-0 rounded-full transition-colors",
                bot.notifications ? "bg-accent" : "bg-control",
              )}
            >
              <span
                className={cn(
                  "absolute top-[3px] size-5 rounded-full bg-white transition-all",
                  bot.notifications ? "left-[21px]" : "left-[3px]",
                )}
              />
            </button>
          </div>

          <div className="flex items-center justify-between gap-4 rounded-xl bg-card p-4">
            <div>
              <div className="flex items-center gap-2 text-[15px] font-medium text-ink">
                <Bug size={16} className="text-ink-secondary" /> Chat Inspector
              </div>
              <div className="mt-0.5 text-[13px] text-ink-secondary">
                See this chat’s events, tool results, and connection details.
              </div>
            </div>
            <button
              type="button"
              onClick={() => dispatch({ type: "toggleInspector" })}
              className={cn(
                "shrink-0 rounded-lg border border-hairline/60 px-3 py-1.5 text-[13px] font-medium transition-colors",
                state.inspectorOpen
                  ? "border-accent bg-accent/10 text-accent"
                  : "bg-control text-ink hover:bg-raised-hover",
              )}
            >
              {state.inspectorOpen ? "Hide Inspector" : "Show Inspector"}
            </button>
          </div>
        </div>
      </div>
    </aside>
    <LocalComputerAutoWarning
      open={localAutoWarning !== null}
      title={localAutoWarning === "bypassLocal" ? BYPASS_LOCAL_COMPUTER_WARNING_TITLE : undefined}
      body={localAutoWarning === "bypassLocal" ? BYPASS_LOCAL_COMPUTER_WARNING_BODY : undefined}
      onCancel={() => setLocalAutoWarning(null)}
      onConfirm={() => {
        if (localAutoWarning === "auto") patch({ autoApprove: true, acknowledgeLocalAuto: true });
        if (localAutoWarning === "local") patch({ computers: [...(bot.computers ?? []), "local"], acknowledgeLocalAuto: true });
        // The same warning stands in front of the second switch: both give
        // up the asking for the real desktop, so neither gets a quieter path.
        if (localAutoWarning === "bypassLocal") patch({ bypassLocalComputer: true, acknowledgeLocalAuto: true });
        setLocalAutoWarning(null);
      }}
    />
    <BypassPermissionsWarning
      open={bypassWarningOpen}
      onCancel={() => setBypassWarningOpen(false)}
      onConfirm={() => {
        patch({
          bypassPermissions: true,
          ...(autoWouldUseLocal ? { acknowledgeLocalAuto: true } : {}),
        });
        setBypassWarningOpen(false);
      }}
      botName={bot.name}
      model={bot.modelSelection?.model ?? ""}
      engineId={bot.modelSelection?.instanceId}
    />
    <ConfirmDialog
      open={powerOffWhileRunning}
      title={botOffWhileRunningTitle(bot.name)}
      body={botOffWhileRunningBody(bot.name)}
      confirmLabel={BOT_OFF_STOP_AND_POWER_OFF}
      cancelLabel={BOT_OFF_KEEP_ON}
      altLabel={BOT_OFF_AFTER_TURN}
      onCancel={() => setPowerOffWhileRunning(false)}
      onAlt={() => {
        // What Off means on its own: no turn is stopped here.
        setPowerOffWhileRunning(false);
        patch({ off: true });
      }}
      onConfirm={() => {
        setPowerOffWhileRunning(false);
        // Off first, then stop.  The flag is what stops anything else from
        // starting in the gap, and it is safe to set while a turn runs:
        // settleWorkForOffBot returns early for a busy bot.  The interrupt
        // still works afterwards, because it acts on the turn in flight
        // rather than on the bot being on or off.
        patch({ off: true });
        dispatch({ type: "interrupt", botId: bot.id });
      }}
    />
    </>
  );
}
