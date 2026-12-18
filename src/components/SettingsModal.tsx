// App settings, as a real modal with sections rather than one long panel.
// Per-bot settings (persona, model, computer) stay in SettingsPanel — this
// is the stuff shared by every bot: who you are, your keys, and the
// machine your bots can borrow.
import { useEffect, useMemo, useRef, useState } from "react";
import { Activity, Coins, Gauge, Globe, KeyRound, Layers, Monitor, Smartphone, Terminal, User, X } from "lucide-react";
import { ApiError, api, useStore, type AppSettingsSection, type ConfigStatus } from "@/state/store";
import { searchSettings, type SettingsSearchItem } from "@/lib/settings-search";
import { isCompositionKey } from "@/lib/composition-key";
import { SettingsSearchResultsView } from "./SettingsSearchResultsView";
import { SETTINGS_SECTIONS, SettingsNav } from "./SettingsNav";
import {
  DEFAULT_ROOM_TERMINOLOGY,
  ROOM_LABEL_MAX_LENGTH,
  ROOM_TERMINOLOGY_OPTIONS,
  ROOM_TERMINOLOGY_PRESETS,
  lowerRoomLabels,
  suggestPlural,
  type RoomLabels,
  type RoomTerminology,
} from "../../shared/terminology";
import {
  CONVERSATION_MODE_COPY,
  CONVERSATION_MODES,
  parseConversationMode,
  type ConversationMode,
} from "../../shared/conversation-mode";
import {
  conversationModeFailureCopy,
  simpleMergeConflictLabel,
  simpleMergeConflicts,
  simpleMergeRefusal,
  type SimpleMergeConflict,
} from "../../shared/task-workspace-context";
import {
  BUSY_SEND_DEFAULTS,
  parseBusySendDefault,
  type BusySendDefault,
} from "../../shared/busy-send-default.ts";
import { analyticsEnabled, setAnalyticsEnabled } from "@/lib/analytics";
import { showToolCallsEnabled, skillRecorderEnabled, summarizeToolCallsEnabled } from "@/lib/feature-flags";
import { ApiKeyRow, EngineKeyRow, VpsConnection } from "./ApiKeys";
import { LinqSettings } from "./LinqSettings";
import { useUpdaterState } from "@/lib/updater";
import {
  activeDrain,
  availableLabel,
  drainLabel,
  idleLabel,
  installPausesWork,
  PAUSES_WORK_COPY,
  installBlockedReason,
  installedLabel,
  lastRunDetail,
  lastRunLabel,
  runningLabel,
  updateSource,
  useNow,
  useUpdateControl,
} from "@/lib/update-control";
import { EnginesSettings } from "./EnginesSettings";
import { FleetModelsSection } from "./FleetModelsSection";
import { BotComputerDefaults } from "./BotComputerDefaults";
import { LocalComputerSection } from "./LocalComputerSection";
import { HostCliIntegrationCard } from "./HostCliIntegrationCard";
import { LocalVmRuntimeCard } from "./LocalVmRuntimeCard";
import { SharedVpsRuntimeCard } from "./SharedVpsRuntimeCard";
import { CompanionSection } from "./CompanionSection";
import { RemoteAccessSection } from "./RemoteAccessSection";
import { Card } from "./SettingsPrimitives";
import { UsageSection } from "./UsageSection";
import { ObservabilitySection } from "./ObservabilitySection";
import { ResourcesSection } from "./ResourcesSection";
import { scrollToSettingDomId } from "./scroll-to-setting";
import { SecretsSection } from "./SecretsSection";
import { ChatTextSizePicker } from "./ChatTextSizePicker";
import { SkinPicker } from "./SkinPicker";
import { RoomTurnTimeoutSettings } from "./RoomTurnTimeoutSettings";
import { TranscriptionSettings } from "./TranscriptionSettings";
import { StsSettings } from "./StsSettings";
import { QdrantRagConnection } from "./QdrantRagConnection";
import { cn } from "@/lib/cn";
import { putAutomaticUpdateSetting } from "@/lib/automatic-update-setting";

export const DEFAULT_SETTINGS_MODAL_WIDTH_PX = 1292; // 1100px + 192px (2 inches wider)
export const DEFAULT_SETTINGS_MODAL_HEIGHT_PX = 976; // 880px + 96px (1 inch taller)
export const MIN_SETTINGS_MODAL_WIDTH_PX = 760;
export const MIN_SETTINGS_MODAL_HEIGHT_PX = 520;
export const SETTINGS_MODAL_SIZE_STORAGE_KEY = "botfleet.settingsModalSize";

export function loadSettingsModalSize(): { width: number; height: number } {
  if (typeof window === "undefined") {
    return { width: DEFAULT_SETTINGS_MODAL_WIDTH_PX, height: DEFAULT_SETTINGS_MODAL_HEIGHT_PX };
  }
  try {
    const raw = localStorage.getItem(SETTINGS_MODAL_SIZE_STORAGE_KEY);
    if (raw) {
      const parsed = JSON.parse(raw);
      if (typeof parsed?.width === "number" && typeof parsed?.height === "number") {
        return {
          width: Math.max(MIN_SETTINGS_MODAL_WIDTH_PX, parsed.width),
          height: Math.max(MIN_SETTINGS_MODAL_HEIGHT_PX, parsed.height),
        };
      }
    }
  } catch {
    // Ignore storage errors
  }
  return { width: DEFAULT_SETTINGS_MODAL_WIDTH_PX, height: DEFAULT_SETTINGS_MODAL_HEIGHT_PX };
}

export function saveSettingsModalSize(size: { width: number; height: number }): void {
  try {
    localStorage.setItem(SETTINGS_MODAL_SIZE_STORAGE_KEY, JSON.stringify(size));
  } catch {
    // Ignore storage errors
  }
}

const SECTION_ICONS: Record<AppSettingsSection, typeof User> = {
  general: User,
  connections: KeyRound,
  remote: Globe,
  engines: Terminal,
  models: Layers,
  companion: Smartphone,
  computers: Monitor,
  usage: Coins,
  observability: Activity,
  secrets: KeyRound,
  resources: Gauge,
};

/** Name + email, persisted to /api/config {profile} on blur. */
function ProfileFields() {
  const { state, dispatch } = useStore();
  const [name, setName] = useState(state.config?.profile?.name ?? "");
  const [email, setEmail] = useState(state.config?.profile?.email ?? "");
  useEffect(() => {
    setName(state.config?.profile?.name ?? "");
    setEmail(state.config?.profile?.email ?? "");
  }, [state.config?.profile?.name, state.config?.profile?.email]);

  const save = () => {
    void fetch("/api/config", {
      method: "PUT",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ profile: { name: name.trim(), email: email.trim().toLowerCase() } }),
    })
      .then((r) => r.json())
      .then((config) => dispatch({ type: "configStatus", config }))
      .catch(() => {});
  };

  const inputClass =
    "w-full rounded-lg border border-hairline/40 bg-inset px-3 py-2 text-[14px] text-ink placeholder:text-ink-secondary focus:border-hairline focus:outline-none";
  return (
    <div className="flex flex-col gap-3">
      <input value={name} onChange={(e) => setName(e.target.value)} onBlur={save} placeholder="Your name" className={inputClass} />
      <input
        type="email"
        value={email}
        onChange={(e) => setEmail(e.target.value)}
        onBlur={save}
        placeholder="you@example.com"
        className={inputClass}
      />
    </div>
  );
}

/** A finished Test Setup result.  `tunnel` is present only once the server
 *  has actually paired a tunnel, which is why it is optional rather than
 *  empty. */
interface IngressTestResult {
  kind: "ok" | "error";
  reason: string;
  tunnel?: string;
}

/** The companion tunnel bridge, or undefined off the desktop.  The contract
 *  is the preload's own, stated once in `src/types/ogb.d.ts`. */
function companionTunnel(): NonNullable<Window["ogb"]>["companion"] {
  return window.ogb?.companion;
}

function CustomIngressFields() {
  const { state, dispatch } = useStore();
  // The persisted value drives the toggle and the input; the toggle defaults
  // to "on" so a config written by an older build keeps applying its URL.
  const persistedEnabled = state.config?.ingress?.enabled !== false;
  const persistedUrl = state.config?.ingress?.publicUrl ?? "";
  const persistedWebhookEnabled = state.config?.ingress?.webhookEnabled !== false;
  const persistedWebhookUrl = state.config?.ingress?.webhookPublicUrl ?? "";
  const [publicUrl, setPublicUrl] = useState(persistedUrl);
  const [enabled, setEnabled] = useState(persistedEnabled);
  const [webhookUrl, setWebhookUrl] = useState(persistedWebhookUrl);
  const [webhookEnabled, setWebhookEnabled] = useState(persistedWebhookEnabled);
  // "dirty" means the user has typed or toggled something the server has
  // not yet seen.  Only the Save button publishes; the input never autosaves
  // on blur anymore.
  const [dirty, setDirty] = useState(false);
  const [saving, setSaving] = useState(false);
  const [savedAt, setSavedAt] = useState<number | null>(null);
  const [useFreeUrl, setUseFreeUrl] = useState(false);
  const [tunnelUrl, setTunnelUrl] = useState("");
  // Test Setup result.  `null` = never run, otherwise the server's reply.
  const [test, setTest] = useState<
    | null
    | { kind: "running" }
    | IngressTestResult
  >(null);
  // Save failures render next to the Save button, not into the Test Setup
  // slot above -- the two actions are independent, so a failed Save must
  // not be mistaken for (or overwrite) a Test Setup result and vice versa.
  const [saveError, setSaveError] = useState<string | null>(null);
  const [saveErrorDetail, setSaveErrorDetail] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    const bridge = companionTunnel();
    if (!bridge) return;

    // Poll the companion state.  The free URL is the managed connection's,
    // not the companion's own: the sidecar's state carries the paired phones
    // and the pairing code, and the hosted tunnel hangs off the managed
    // connection the desktop app wraps around it.
    const poll = async () => {
      try {
        const state = await bridge.state();
        const url = state?.managedConnection?.url;
        if (active) {
          // The URL is set on every poll, not only when there is one:  a
          // tunnel that stopped must take its URL off the screen, or the
          // stopped tunnel stays visible and copyable.  Only the free
          // tunnel's own hostname is shown here, because this card labels
          // the value a free, temporary URL.
          setTunnelUrl(isFreeTunnelUrl(url) ? url ?? "" : "");
        }
      } catch {}
      if (active) setTimeout(poll, 2000);
    };
    poll();
    return () => { active = false; };
  }, []);


  // A remote config refresh (e.g. the harness broadcast a newer config)
  // resets the local draft so the fields never silently disagree with what
  // is on disk.  A pending edit wins until the user actually saves it.
  useEffect(() => {
    if (dirty) return;
    setPublicUrl(persistedUrl);
    setEnabled(persistedEnabled);
    setWebhookUrl(persistedWebhookUrl);
    setWebhookEnabled(persistedWebhookEnabled);
  }, [persistedUrl, persistedEnabled, persistedWebhookUrl, persistedWebhookEnabled, dirty]);

  const save = async () => {
    if (saving) return;
    setSaving(true);
    setSaveError(null);
    setSaveErrorDetail(null);
    try {
      const trimmed = publicUrl.trim();
      const response = await fetch("/api/config", {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          ingress: {
            // Always send the trimmed value, including "" -- the server
            // reads an *absent* publicUrl as "no change" (so a stray
            // `|| undefined` here silently dropped the field from the JSON
            // body and clearing the input never reached disk), but an
            // explicit "" is the documented clear-the-URL path.  The
            // dedicated webhook URL follows the same contract.
            publicUrl: trimmed,
            enabled,
            webhookPublicUrl: webhookUrl.trim(),
            webhookEnabled,
          },
        }),
      });
      if (!response.ok) {
        setSaveError("Couldn't Save.\u00A0 Check the URL and try again.");
        setSaveErrorDetail(`HTTP ${response.status}`);
        return;
      }
      const config = await response.json();
      dispatch({ type: "configStatus", config });
      setDirty(false);
      setSavedAt(Date.now());
    } catch (cause) {
      setSaveError("Couldn't Save.\u00A0 Check the URL and try again.");
      setSaveErrorDetail(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setSaving(false);
    }
  };

  // Run Test Setup against either the unsaved draft (so the user can dry-run
  // a value before saving it) or, when the input is empty, the saved URL --
  // the more useful behaviour, and the one this comment already promised.
  // The input starts pre-filled from `persistedUrl`, so the only way it can
  // be empty while a saved URL still exists is the user having deliberately
  // cleared it -- silently testing the URL they just tried to remove would
  // be confusing, so that case is called out in the result text instead of
  // being folded in unannounced.
  const runTest = async () => {
    setSaveError(null);
    setSaveErrorDetail(null);
    const draft = publicUrl.trim();
    const savedUrl = persistedUrl.trim();
    const usingSavedFallback = !draft && Boolean(savedUrl);
    const candidate = draft || savedUrl;
    if (!candidate) {
      setTest({ kind: "error", reason: "Enter a public URL first, then run Test Setup." });
      return;
    }
    setTest({ kind: "running" });
    try {
      const response = await fetch("/api/ingress/test", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ publicUrl: candidate }),
      });
      // SAFETY: this endpoint is owned by the app and always answers with
      // this shape: `ok` plus a `reason`, and `tunnel` only after a pairing
      // actually succeeded.
      const body = (await response.json()) as {
        ok: boolean;
        reason: string;
        tunnel?: string;
      };
      const reason = usingSavedFallback ? `${body.reason} (testing the saved URL -- the field is empty)` : body.reason;
      // Build the result first and attach the tunnel only when the server
      // actually paired one, so the omitted key is a real omission rather
      // than a property that spreads in as `{}`.
      const outcome: IngressTestResult = {
        kind: body.ok ? "ok" : "error",
        reason,
      };
      if (body.tunnel) outcome.tunnel = body.tunnel;
      setTest(outcome);
    } catch (cause) {
      setTest({ kind: "error", reason: cause instanceof Error ? cause.message : String(cause) });
    }
  };

  const toggleEnabled = () => {
    const next = !enabled;
    setEnabled(next);
    setDirty(true);
    setSaveError(null);
    setSaveErrorDetail(null);
  };

  const toggleWebhookEnabled = () => {
    const next = !webhookEnabled;
    setWebhookEnabled(next);
    setDirty(true);
    setSaveError(null);
    setSaveErrorDetail(null);
  };

  const toggleFreeUrl = () => {
    const next = !useFreeUrl;
    setUseFreeUrl(next);
    const companion = companionTunnel();
    if (companion) {
      companion.tryCloudflare(next).catch(() => {});
    }
  };

  const inputClass =
    "w-full rounded-lg border border-hairline/40 bg-inset px-3 py-2 text-[14px] text-ink placeholder:text-ink-secondary focus:border-hairline focus:outline-none disabled:opacity-50";
  const buttonSecondary =
    "rounded-lg border border-hairline/40 px-3 py-1.5 text-[13px] text-ink hover:bg-control disabled:opacity-40 disabled:hover:bg-transparent";

  return (
    <div className="flex flex-col gap-3">
      <label className="flex items-center gap-2 text-[13px] text-ink">
        <input
          type="checkbox"
          checked={enabled}
          onChange={toggleEnabled}
          className="accent-ink"
          aria-label="Enable Custom Webhook Domain"
        />
        Enable Custom Webhook Domain
      </label>

      <div className="flex flex-col gap-1.5">
        <input
          type="url"
          value={publicUrl}
          onChange={(e) => {
            setPublicUrl(e.target.value);
            setDirty(true);
            setSaveError(null);
            setSaveErrorDetail(null);
            // a new URL invalidates the previous test result
            if (test && test.kind !== "running") setTest(null);
          }}
          placeholder="https://bots.botfleet.app"
          disabled={!enabled || useFreeUrl}
          className={inputClass}
        />
        <div className="text-[12px] text-ink-secondary leading-relaxed">
          {enabled
            ? "If you run your own Cloudflare Tunnel (e.g. bots.botfleet.app), enter its public URL here to route webhooks."
            : `When this is off, the saved URL is kept on disk but BotFleet advertises its local webhook receiver instead.${"\u00A0 "}Flip the switch back on to apply it again.`}
        </div>
      </div>

      <label className="flex items-center gap-2 text-[13px] text-ink">
        <input
          type="checkbox"
          checked={webhookEnabled}
          onChange={toggleWebhookEnabled}
          className="accent-ink"
          aria-label="Enable Webhook Public URL"
        />
        Enable Webhook Public URL
      </label>

      <div className="flex flex-col gap-1.5">
        <input
          type="url"
          value={webhookUrl}
          onChange={(e) => {
            setWebhookUrl(e.target.value);
            setDirty(true);
            setSaveError(null);
            setSaveErrorDetail(null);
          }}
          placeholder="https://hooks.botfleet.app"
          disabled={!enabled || !webhookEnabled || useFreeUrl}
          className={inputClass}
          aria-label="Webhook Public URL"
        />
        <div className="text-[12px] text-ink-secondary leading-relaxed">
          {webhookEnabled
            ? `A dedicated public URL advertised only in webhook credentials, for senders that cannot reach the Remote URL above.${"\u00A0 "}Leave it empty to keep advertising that one.`
            : `When this is off, the saved webhook URL is kept on disk but webhook credentials advertise the Remote URL instead.${"\u00A0 "}Flip the switch back on to apply it again.`}
        </div>
      </div>

      <div className="flex flex-wrap items-center gap-2">
        <button
          onClick={() => void save()}
          disabled={saving || !dirty}
          aria-label="Save custom webhook domain"
          className={buttonSecondary}
        >
          {saving ? "Saving…" : dirty ? "Save" : savedAt ? "Saved" : "Save"}
        </button>
        <button
          onClick={() => void runTest()}
          disabled={test?.kind === "running" || !(publicUrl.trim() || persistedUrl.trim())}
          aria-label="Test custom webhook domain"
          className={buttonSecondary}
        >
          {test?.kind === "running" ? "Testing…" : "Test Setup"}
        </button>
        {/* Independent, not mutually exclusive: Save and Test Setup can now
            overlap (Test Setup does not check `saving`), so a Save that
            fails AFTER a Test Setup result already rendered must not hide
            that result behind the save error — the two actions carry their
            own outcome and both are shown when both have one. */}
        {saveError ? (
          <span
            role="alert"
            data-testid="ingress-save-error"
            className="text-[12px] leading-relaxed text-danger"
            title={saveErrorDetail ?? undefined}
          >
            {saveError}
          </span>
        ) : null}
        {test && test.kind !== "running" ? (
          <span
            role={test.kind === "ok" ? "status" : "alert"}
            data-testid="ingress-test-result"
            className={`text-[12px] leading-relaxed ${test.kind === "ok" ? "text-success" : "text-danger"}`}
          >
            {test.reason}
          </span>
        ) : null}
      </div>

      <div className="h-px w-full bg-hairline/40" />

      <div className="flex flex-col gap-1.5">
        <label className="flex items-center gap-2 text-[13px] text-ink cursor-pointer">
          <input
            type="checkbox"
            checked={useFreeUrl}
            onChange={toggleFreeUrl}
            className="accent-ink"
          />
          Enable Free URL (TryCloudflare)
        </label>

        <div className="text-[12px] text-ink-secondary leading-relaxed">
          Generates a free, temporary URL for quick phone pairing.{"\u00A0 "}This URL changes every time BotFleet restarts, so it is not recommended for permanent webhooks like Slack.
        </div>
        {useFreeUrl && tunnelUrl && (
          <div className="mt-2 flex items-center justify-between rounded-lg border border-hairline/50 bg-control px-3 py-2">
            <span className="text-[13px] font-mono text-ink">{tunnelUrl}</span>
            <button
              onClick={() => navigator.clipboard.writeText(tunnelUrl ?? "")}
              className="text-[12px] text-ink-secondary hover:text-ink"
            >
              Copy
            </button>
          </div>
        )}

      </div>
    </div>
  );
}

function UpdatesRow() {
  const { state, dispatch } = useStore();
  const s = useUpdaterState();
  // The local harness answers "is this Mac's checkout behind origin/main?".
  // A locally built app has no signed release feed at all, so this is the
  // only path that works there — and on a Mac that has both, it is the one
  // that can actually install without waiting for a published build.
  const local = useUpdateControl();
  // A countdown while an update holds new work, so it ticks; a hook, so it
  // comes before the early return below.
  const holdNow = useNow(local.status?.drain ? 1_000 : null);
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState<string | null>(null);
  const hasBridge = Boolean(window.ogb?.updater);
  const source = updateSource(local.status, hasBridge);
  if (source === "none") return null;
  const status = local.status;
  const running = status?.running ?? null;
  const feedLabel =
    s?.status === "checking"
      ? "Checking…"
      : s?.status === "available"
        ? `${s.version} available`
        : s?.status === "downloading"
          ? `Downloading ${Math.round(s.percent ?? 0)}%`
          : s?.status === "downloaded"
            ? `${s.version} ready — restart to apply`
            : s?.status === "error"
              ? `Check failed: ${s.message ?? "unknown error"}`
              : "You're on the latest version we know of.";
  const harnessLine =
    source === "harness" && status
      ? running
        ? runningLabel(running)
        : (availableLabel(status) ?? idleLabel(status))
      : null;
  // Why Install Update is down.  The harness ships a reason with every
  // refusal it can see coming, and no surface rendered one — so a card with an
  const blockedReason = source === "harness" ? installBlockedReason(status) : null;
  const isBlocked = blockedReason !== null;
  const subtitleReason = blockedReason ?? (source === "harness" && installPausesWork(status) ? PAUSES_WORK_COPY : null);
  // How many messages are saved for after the restart, and when it begins.
  const holdLine = source === "harness" ? drainLabel(activeDrain(status, holdNow), holdNow) : null;
  const subtitle =
    source === "harness" && status
      ? `Installed ${installedLabel(status)}.${"\u00A0 "}${harnessLine}${subtitleReason ? `.${"\u00A0 "}${subtitleReason}` : ""}${holdLine ? `${"\u00A0 "}${holdLine}` : ""}`
      : `${feedLabel}${"\u00A0 "}Auto-checks at most once per 6 hours;${"\u00A0 "}you can manually check any time if an update is available.`;
  const lastRun = source === "harness" ? lastRunLabel(status?.lastRun ?? null) : null;
  // The updater's own message for that run — a hover only, never inline.
  const lastRunMessage = source === "harness" ? lastRunDetail(status?.lastRun ?? null) : null;
  // Shown whenever there is something to install, disabled when this Mac may
  // not: a button that is merely down beside a sentence saying why beats a
  // button that is not there at all.
  const hasUpdate = source === "harness" && Boolean(status?.available) && !running;
  const newCommits = source === "harness" ? (status?.available?.commits ?? []) : [];

  return (
    <Card title="Updates" subtitle={subtitle}>
      <div className="flex flex-col items-end gap-3">
        {hasBridge && (
          <label className="flex items-center gap-2 text-[13px] text-ink">
            <input
              type="checkbox"
              checked={state.config?.autoUpdate?.enabled ?? false}
              disabled={saving}
              onChange={async (e) => {
                const enabled = e.target.checked;
                setSaving(true);
                setSaveError(null);
                try {
                  const config = await putAutomaticUpdateSetting(enabled);
                  dispatch({ type: "configStatus", config });
                  void window.ogb?.updater?.setEnabled?.(enabled);
                } catch (error) {
                  setSaveError(error instanceof Error ? error.message : "Could not save automatic updates.");
                } finally {
                  setSaving(false);
                }
              }}
            />
            Enable Automatic Update Checks
          </label>
        )}
        {saveError && (
          <div role="alert" className="max-w-sm text-right text-[12px] text-danger">
            Automatic update preference was not saved.{"\u00A0 "}{saveError}
          </div>
        )}
        {newCommits.length > 0 && (
          <ul className="max-w-sm text-right text-[12px] text-ink-secondary">
            {newCommits.slice(0, 5).map((commit) => (
              <li key={commit.sha} className="truncate" title={commit.subject}>
                {commit.subject}
              </li>
            ))}
          </ul>
        )}
        {lastRun && (
          <div className="max-w-sm text-right text-[12px] text-ink-secondary" title={lastRunMessage ?? undefined}>
            {lastRun}
          </div>
        )}
        {local.error && (
          <div role="alert" className="max-w-sm text-right text-[12px] text-danger">
            {local.error}
          </div>
        )}
        {source === "harness" ? (
          <div className="flex items-center gap-2">
            <button
              onClick={() => void local.check()}
              disabled={local.busy !== null || Boolean(running) || !status?.capabilities.canCheck}
              className="rounded-lg border border-hairline/40 px-3 py-1.5 text-[13px] text-ink hover:bg-control disabled:opacity-40"
            >
              {local.busy === "check" ? "Checking…" : "Check for Updates"}
            </button>
            {hasUpdate && (
              <button
                onClick={() => void local.install()}
                disabled={local.busy !== null || isBlocked}
                className="rounded-lg bg-accent px-3 py-1.5 text-[13px] font-medium text-white disabled:bg-control disabled:text-ink-secondary"
              >
                {local.busy === "install" ? "Starting…" : "Install Update"}
              </button>
            )}
          </div>
        ) : (
          <button
            onClick={() => {
              if (s?.status === "available") return void window.ogb?.updater?.download();
              if (s?.status === "downloaded") return void window.ogb?.updater?.install();
              void window.ogb?.updater?.check();
            }}
            disabled={s?.status === "checking" || s?.status === "downloading"}
            className="rounded-lg border border-hairline/40 px-3 py-1.5 text-[13px] text-ink hover:bg-control disabled:opacity-40"
          >
            {s?.status === "available"
              ? "Download"
              : s?.status === "downloaded"
                ? "Restart and Install"
                : "Check for Updates"}
          </button>
        )}
      </div>
    </Card>
  );
}

import { loadUpdateNotificationsEnabled, saveUpdateNotificationsEnabled } from "@/lib/update-preferences";

function UpdateNotificationsRow() {
  const [on, setOn] = useState(true);
  useEffect(() => { setOn(loadUpdateNotificationsEnabled()); }, []);
  return (
    <Card
      title="Update Notifications"
      subtitle="Show a small popup when a new version of BotFleet is available to download."
    >
      <button
        role="switch"
        aria-checked={on}
        aria-label="Show update notifications"
        onClick={() => {
          const next = !on;
          saveUpdateNotificationsEnabled(next);
          setOn(next);
          // dispatch custom event to re-render banner immediately
          window.dispatchEvent(new Event("botfleet:update-pref-changed"));
        }}
        className={cnSwitch(on)}
      >
        <span className={cnKnob(on)} />
      </button>
    </Card>
  );
}

export function ConversationModeRow() {
  const { state, dispatch } = useStore();
  const current = parseConversationMode(state.config?.conversationMode);
  const labels = state.config?.roomLabels ?? { singular: "Channel", plural: "Channels" };
  // Mid-sentence form:  keeps the capitals of a custom proper noun such as HUB.
  const lower = lowerRoomLabels(labels);
  const [saving, setSaving] = useState(false);
  const [pendingSimple, setPendingSimple] = useState(false);
  const [mergeConflicts, setMergeConflicts] = useState<SimpleMergeConflict[]>([]);
  const [saveError, setSaveError] = useState<string | null>(null);
  const save = async (conversationMode: ConversationMode, mergeThreads = false) => {
    if (saving) return;
    setSaving(true);
    setSaveError(null);
    try {
      // `mergeThreads` is absent rather than false when the caller did not
      // ask for it, so each payload stays one the route actually documents.
      const payload = mergeThreads
        ? { conversationMode, mergeThreads: true }
        : { conversationMode };
      const config: ConfigStatus = await api("/api/conversation-mode", {
        method: "PATCH",
        body: JSON.stringify(payload),
      });
      dispatch({ type: "configStatus", config });
      setPendingSimple(false);
      setMergeConflicts([]);
    } catch (error) {
      if (error instanceof ApiError) {
        const serverMessage = typeof error.body?.error === "string" ? error.body.error : error.message;
        setSaveError(conversationModeFailureCopy(error.status, serverMessage));
      } else {
        setSaveError(conversationModeFailureCopy(undefined, undefined));
      }
    } finally {
      setSaving(false);
    }
  };
  const choose = (conversationMode: ConversationMode) => {
    if (saving || conversationMode === current) return;
    setSaveError(null);
    if (conversationMode === "simple" && current === "projects") {
      setMergeConflicts(simpleMergeConflicts([...state.bots, ...state.groups]));
      setPendingSimple(true);
      return;
    }
    setPendingSimple(false);
    void save(conversationMode);
  };
  return (
    <Card
      title="Workspace Arrangement"
      subtitle={`Choose how your bots and ${lower.plural} are structured.${"\u00A0 "}Simple is Grok-style with named bots, while ${lower.plural} mode treats each ${lower.singular} as a category for threads.`}
    >
      <div className="flex flex-col gap-2">
        {CONVERSATION_MODES.map((mode) => {
          const copy = CONVERSATION_MODE_COPY[mode];
          const selected = current === mode;
          const displayTitle = mode === "projects" ? labels.plural : copy.title;
          const displaySubtitle = copy.subtitle(lower.singular);
          return (
            <button
              key={mode}
              type="button"
              disabled={saving}
              aria-pressed={selected}
              onClick={() => void choose(mode)}
              className={cn(
                "rounded-lg border px-3 py-2.5 text-left",
                selected ? "border-accent bg-accent/10" : "border-hairline/40 hover:bg-raised/60",
              )}
            >
              <div className="text-[14px] font-medium text-ink">{displayTitle}</div>
              <div className="mt-0.5 text-[12px] leading-relaxed text-ink-secondary">{displaySubtitle}</div>
            </button>
          );
        })}
        {pendingSimple && (
          <div className="rounded-lg border border-hairline/40 bg-raised/40 px-3 py-2.5" data-testid="simple-merge-prompt">
            {mergeConflicts.length > 0 ? (
              <div data-testid="simple-merge-refusal">
                <div className="text-[14px] font-medium text-ink">These Stay Separate</div>
                <p className="mt-0.5 text-[12px] leading-relaxed text-ink-secondary">
                  {simpleMergeRefusal(mergeConflicts)}
                </p>
                <ul className="mt-2 flex flex-col gap-0.5">
                  {mergeConflicts.map((conflict) => (
                    <li key={conflict.threadId} className="text-[12px] text-ink-secondary">
                      <span className="text-ink">{conflict.title}</span>
                      {"\u00A0 "}— {simpleMergeConflictLabel(conflict.reason)}
                    </li>
                  ))}
                </ul>
              </div>
            ) : (
              <>
                <div className="text-[14px] font-medium text-ink">Merge Extra Threads?</div>
                <div className="mt-0.5 text-[12px] leading-relaxed text-ink-secondary">
                  Simple is one conversation per bot.{"\u00A0"} Merge extra threads into that conversation, or keep them saved and out of the sidebar.
                </div>
              </>
            )}
            <div className="mt-2 flex flex-wrap gap-2">
              {mergeConflicts.length === 0 && (
                <button
                  type="button"
                  disabled={saving}
                  onClick={() => void save("simple", true)}
                  className="rounded-lg border border-accent bg-accent/10 px-3 py-1.5 text-[13px] font-medium text-ink"
                >
                  Merge All Threads
                </button>
              )}
              <button
                type="button"
                disabled={saving}
                onClick={() => void save("simple")}
                className="rounded-lg border border-hairline/40 px-3 py-1.5 text-[13px] font-medium text-ink hover:bg-raised/60"
              >
                Keep Them Out of the Sidebar
              </button>
              <button
                type="button"
                disabled={saving}
                onClick={() => {
                  setPendingSimple(false);
                  setSaveError(null);
                }}
                className="rounded-lg px-3 py-1.5 text-[13px] text-ink-secondary hover:text-ink"
              >
                Cancel
              </button>
            </div>
          </div>
        )}
        {saveError && (
          <p role="alert" data-testid="conversation-mode-error" className="text-[12px] leading-relaxed text-danger">
            {saveError}
          </p>
        )}
      </div>
    </Card>
  );
}

const BUSY_SEND_COPY = {
  queue: {
    title: "Queue",
    subtitle: "While a bot is working, Enter holds your message until the turn finishes.  Use Steer Now when you need to interrupt.",
  },
  steer: {
    title: "Steer",
    subtitle: "While a bot is working, Enter sends into the running turn when the engine supports it, or stops the turn and sends when it does not.",
  },
} satisfies Record<BusySendDefault, { title: string; subtitle: string }>;

export function BusySendDefaultRow() {
  const { state, dispatch } = useStore();
  const current = parseBusySendDefault(state.config?.busySendDefault);
  const [saving, setSaving] = useState(false);
  const save = async (busySendDefault: BusySendDefault) => {
    if (saving || busySendDefault === current) return;
    setSaving(true);
    try {
      const config: ConfigStatus = await api("/api/busy-send-default", {
        method: "PATCH",
        body: JSON.stringify({ busySendDefault }),
      });
      dispatch({ type: "configStatus", config });
    } catch {
    } finally {
      setSaving(false);
    }
  };
  return (
    <Card
      title="Busy Sends"
      subtitle="Choose what happens when you send while a bot is already working.  Each send can still override this from the composer."
    >
      <div className="flex flex-col gap-2">
        {BUSY_SEND_DEFAULTS.map((mode) => {
          const copy = BUSY_SEND_COPY[mode];
          const selected = current === mode;
          return (
            <button
              key={mode}
              type="button"
              disabled={saving}
              aria-pressed={selected}
              onClick={() => void save(mode)}
              className={cn(
                "rounded-lg border px-3 py-2.5 text-left",
                selected ? "border-accent bg-accent/10" : "border-hairline/40 hover:bg-raised/60",
              )}
            >
              <div className="text-[14px] font-medium text-ink">{copy.title}</div>
              <div className="mt-0.5 text-[12px] leading-relaxed text-ink-secondary">{copy.subtitle}</div>
            </button>
          );
        })}
      </div>
    </Card>
  );
}

/** Usage analytics, on by default and switchable here. Naming what is sent
 * matters more than the switch: people who cannot see the scope assume the
 * worst, and the worst — conversation text — is exactly what this never
 * sends (autocapture is off; see lib/analytics.ts). */
function TerminologyRow() {
  const { state, dispatch } = useStore();
  const current = state.config?.terminology ?? DEFAULT_ROOM_TERMINOLOGY;
  const stored = state.config?.roomLabels;
  const [saving, setSaving] = useState(false);
  // Held locally so typing stays responsive; only a finished pair is saved.
  const [draft, setDraft] = useState<RoomLabels>(() =>
    current === "custom" && stored ? stored : { singular: "", plural: "" },
  );
  const [pluralEdited, setPluralEdited] = useState(
    () => current === "custom" && Boolean(stored?.plural),
  );

  // The three callers below send exactly this shape: a preset choice sends
  // only `terminology`, and a custom one adds the label pair.  Naming the
  // values keeps the payload checkable here instead of handing the server a
  // bag of unknowns it has to re-guess the shape of.
  const save = async (body: { terminology: RoomTerminology; terminologyCustom?: RoomLabels }) => {
    if (saving) return;
    setSaving(true);
    try {
      const config: ConfigStatus = await api("/api/terminology", {
        method: "PATCH",
        body: JSON.stringify(body),
      });
      dispatch({ type: "configStatus", config });
    } catch {
    } finally {
      setSaving(false);
    }
  };

  const choose = async (terminology: RoomTerminology) => {
    if (terminology !== "custom") return save({ terminology });
    // Switching to Custom keeps whatever is already in the fields, and seeds
    // them from the current word so the boxes are never blank to start.
    const seed = draft.singular ? draft : (stored ?? { singular: "", plural: "" });
    setDraft(seed);
    await save({ terminology: "custom", terminologyCustom: seed });
  };

  const commitCustom = (next: RoomLabels) => {
    setDraft(next);
    if (!next.singular.trim()) return;
    void save({ terminology: "custom", terminologyCustom: next });
  };

  return (
    <Card
      title="Terminology"
      subtitle="Choose what you prefer to call multi-bot shared spaces across the app.  It applies on this computer and on your phone."
    >
      <div className="flex flex-wrap gap-1 rounded-lg border border-hairline/40 bg-inset p-0.5">
        {ROOM_TERMINOLOGY_OPTIONS.map((option) => {
          const label =
            option === "custom" ? "Custom" : ROOM_TERMINOLOGY_PRESETS[option].plural;
          return (
            <button
              key={option}
              disabled={saving}
              onClick={() => void choose(option)}
              aria-pressed={current === option}
              className={cn(
                "flex-1 rounded-md px-3 py-1.5 text-[13px] font-medium transition-colors",
                current === option
                  ? "bg-raised text-ink shadow-sm"
                  : "text-ink-secondary hover:text-ink",
              )}
            >
              {label}
            </button>
          );
        })}
      </div>
      {current === "custom" && (
        <div className="mt-3 space-y-2">
          <p className="text-[12px] text-ink-secondary">
            Enter both forms.{"\u00A0 "}The plural is not always just an added
            &ldquo;s&rdquo;, so it has its own box &mdash; Category and Categories.
          </p>
          <div className="flex gap-2">
            <label className="flex-1">
              <span className="mb-1 block text-[12px] font-medium text-ink-secondary">
                One of them
              </span>
              <input
                value={draft.singular}
                disabled={saving}
                maxLength={ROOM_LABEL_MAX_LENGTH}
                placeholder="App"
                onChange={(event) => {
                  const singular = event.target.value;
                  // The plural follows along until it is edited by hand, so
                  // the usual case stays one thing to type.
                  setDraft({
                    singular,
                    plural: pluralEdited ? draft.plural : suggestPlural(singular),
                  });
                }}
                onBlur={() =>
                  commitCustom({
                    singular: draft.singular,
                    plural: draft.plural || suggestPlural(draft.singular),
                  })
                }
                className="w-full rounded-md border border-hairline/40 bg-inset px-2 py-1.5 text-[13px] text-ink"
              />
            </label>
            <label className="flex-1">
              <span className="mb-1 block text-[12px] font-medium text-ink-secondary">
                More than one
              </span>
              <input
                value={draft.plural}
                disabled={saving}
                maxLength={ROOM_LABEL_MAX_LENGTH}
                placeholder="Apps"
                onChange={(event) => {
                  setPluralEdited(true);
                  setDraft({ singular: draft.singular, plural: event.target.value });
                }}
                onBlur={() => commitCustom(draft)}
                className="w-full rounded-md border border-hairline/40 bg-inset px-2 py-1.5 text-[13px] text-ink"
              />
            </label>
          </div>
        </div>
      )}
    </Card>
  );
}

function AnalyticsRow() {
  const [on, setOn] = useState(analyticsEnabled);
  return (
    <Card
      title="Usage Analytics"
      subtitle={"Anonymous product events — app opened, which features get used.\u00a0 Never conversations, prompts, file contents, or bot output.\u00a0 Your email is only attached if you shared it during setup."}
    >
      <button
        role="switch"
        aria-checked={on}
        aria-label="Send usage analytics"
        onClick={() => {
          const next = !on;
          setAnalyticsEnabled(next);
          setOn(next);
        }}
        className={cnSwitch(on)}
      >
        <span className={cnKnob(on)} />
      </button>
    </Card>
  );
}

function ToolCallsRow() {
  const { state, dispatch } = useStore();
  const showCalls = showToolCallsEnabled(state.config);
  const summarize = summarizeToolCallsEnabled(state.config);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");

  const patchFeatures = async (patch: { showToolCalls?: boolean; summarizeToolCalls?: boolean }) => {
    if (saving) return;
    setSaving(true);
    setError("");
    try {
      const config: ConfigStatus = await api("/api/config", {
        method: "PATCH",
        body: JSON.stringify({ features: patch }),
      });
      dispatch({ type: "configStatus", config });
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Could not save setting.");
    } finally {
      setSaving(false);
    }
  };

  return (
    <Card
      title="Tool Calls & Tasks"
      subtitle="Configure how tool executions and background tasks are displayed in the transcript."
    >
      <div className="flex flex-col gap-4 divide-y divide-hairline/30">
        <div className="flex items-center justify-between gap-4">
          <div className="min-w-0">
            <div className="text-[14px] font-medium text-ink">Show tool calls</div>
            <div className="mt-0.5 text-[12px] leading-relaxed text-ink-secondary">
              Named chips for Bash, search, and other tools.{"\u00a0 "}Errors and bot-to-bot messages still appear.
            </div>
          </div>
          <button
            role="switch"
            aria-checked={showCalls}
            aria-label="Show tool calls in chat"
            disabled={saving}
            onClick={() => void patchFeatures({ showToolCalls: !showCalls })}
            className={`${cnSwitch(showCalls)} disabled:cursor-wait disabled:opacity-50`}
          >
            <span className={cnKnob(showCalls)} />
          </button>
        </div>

        <div className="flex items-center justify-between gap-4 pt-4">
          <div className="min-w-0">
            <div className="text-[14px] font-medium text-ink">Summarize bot tasks</div>
            <div className="mt-0.5 text-[12px] leading-relaxed text-ink-secondary">
              Group consecutive tool actions into an expandable live summary card with real-time step counters and latest command status.
            </div>
          </div>
          <button
            role="switch"
            aria-checked={summarize}
            aria-label="Summarize bot tasks"
            disabled={saving}
            onClick={() => void patchFeatures({ summarizeToolCalls: !summarize })}
            className={`${cnSwitch(summarize)} disabled:cursor-wait disabled:opacity-50`}
          >
            <span className={cnKnob(summarize)} />
          </button>
        </div>
      </div>
      {error ? <p role="alert" className="mt-2 text-[12px] text-danger">{error}</p> : null}
    </Card>
  );
}

function ExperimentalFeaturesRow() {
  const { state, dispatch } = useStore();
  const enabled = skillRecorderEnabled(state.config);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");

  const toggle = async () => {
    if (saving) return;
    setSaving(true);
    setError("");
    try {
      const config: ConfigStatus = await api("/api/config", {
        method: "PATCH",
        body: JSON.stringify({ features: { skillRecorder: !enabled } }),
      });
      dispatch({ type: "configStatus", config });
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Could not save the experimental feature setting.");
    } finally {
      setSaving(false);
    }
  };

  return (
    <Card
      title="Experimental Features"
      subtitle={"Early features may change while we test them.\u00a0 They stay off unless you enable them."}
    >
      <div className="flex items-center justify-between gap-4">
        <div className="min-w-0">
          <div className="text-[14px] font-medium text-ink">Teach a Skill</div>
          <div className="mt-0.5 text-[12px] leading-relaxed text-ink-secondary">
            Show the workflow recorder in the sidebar.
          </div>
        </div>
        <button
          role="switch"
          aria-checked={enabled}
          aria-label="Show Teach a Skill"
          disabled={saving}
          onClick={() => void toggle()}
          className={`${cnSwitch(enabled)} disabled:cursor-wait disabled:opacity-50`}
        >
          <span className={cnKnob(enabled)} />
        </button>
      </div>
      {error ? <p role="alert" className="mt-2 text-[12px] text-danger">{error}</p> : null}
    </Card>
  );
}

const cnSwitch = (on: boolean) =>
  `relative h-6 w-11 shrink-0 rounded-full transition-colors ${on ? "bg-accent" : "bg-control"}`;
const cnKnob = (on: boolean) =>
  `absolute top-[3px] h-[18px] w-[18px] rounded-full bg-white transition-all ${on ? "left-[21px]" : "left-[3px]"}`;

/** Writes a redacted diagnostics file to a location the user picks. The
 * report holds versions, configured-or-not booleans and the server.log tail —
 * never credential values (the desktop shell does not read secret fields). */
function DiagnosticsRow() {
  const [exporting, setExporting] = useState(false);
  const [result, setResult] = useState<{ kind: "success" | "error"; message: string } | null>(null);

  const exportDiagnostics = async () => {
    if (!window.ogb?.exportDiagnostics || exporting) return;
    setExporting(true);
    setResult(null);
    try {
      const path = await window.ogb.exportDiagnostics();
      if (path) setResult({ kind: "success", message: `Saved to ${path}` });
    } catch (e) {
      setResult({ kind: "error", message: e instanceof Error ? e.message : String(e) });
    } finally {
      setExporting(false);
    }
  };

  return (
    <Card
      title="Diagnostics"
      subtitle={"Versions, configuration on/off state and a redacted server log tail.\u00a0 Review the file before sharing it."}
    >
      <div className="flex min-w-0 flex-col items-end gap-2">
        <button
          onClick={() => void exportDiagnostics()}
          disabled={exporting}
          aria-label="Export diagnostics to a text file"
          className="rounded-lg border border-hairline/40 px-3 py-1.5 text-[13px] text-ink hover:bg-control disabled:opacity-40"
        >
          {exporting ? "Exporting…" : "Export Diagnostics…"}
        </button>
        {result ? (
          <span
            role={result.kind === "error" ? "alert" : "status"}
            className={`max-w-64 break-all text-right text-[12px] ${result.kind === "error" ? "text-danger" : "text-success"}`}
          >
            {result.message}
          </span>
        ) : null}
      </div>
    </Card>
  );
}

// Which build is running. Deliberately the quietest thing in General: it is
// there to be read when something looks wrong and copied into a bug report,
// not to be configured. Nothing here is editable, and a build that has not
// answered yet simply renders nothing rather than a placeholder.
function BuildInfoRow() {
  const [info, setInfo] = useState<AppRuntimeInfo | null>(null);

  useEffect(() => {
    let live = true;
    const ogb = window.ogb;
    if (!ogb?.appInfo) return;
    ogb
      .appInfo()
      .then((value) => {
        if (live) setInfo(value);
      })
      .catch(() => {});
    return () => {
      live = false;
    };
  }, []);

  if (!info) return null;

  return (
    <div className="flex items-center gap-2 px-1 pt-1 text-[12px] text-ink-secondary">
      <span className="font-mono">{info.summary}</span>
      <button
        type="button"
        onClick={() => void navigator.clipboard?.writeText(info.summary)}
        aria-label="Copy build details"
        className="rounded px-1.5 py-0.5 text-[11px] text-ink-secondary hover:bg-control hover:text-ink"
      >
        Copy
      </button>
    </div>
  );
}

/** Whether this address is the free tunnel's own, and not the permanent
 *  hosted endpoint. */
function isFreeTunnelUrl(url: string | undefined): boolean {
  if (!url) return false;
  try {
    return /\.trycloudflare\.com$/i.test(new URL(url).hostname);
  } catch {
    return false;
  }
}

export function SettingsModal() {
  const { state, dispatch } = useStore();
  const bots = state.bots ?? [];
  const section = state.appSettingsSection;
  // Remote Access describes THIS install, so its address is the one this
  // Mac saved under `ingress.publicUrl` — never a host compiled into the
  // bundle.  A saved-but-disabled ingress publishes nothing, so the card
  // gets no address and renders its setup sentence instead.
  const ingress = state.config?.ingress;
  const remoteAccessUrl = ingress?.enabled === false ? null : (ingress?.publicUrl ?? null);
  const remoteAccessWebhookUrl =
    ingress?.enabled === false || ingress?.webhookEnabled === false ? null : (ingress?.webhookPublicUrl ?? null);
  const dialogRef = useRef<HTMLDivElement>(null);
  const [query, setQuery] = useState("");
  const trimmedQuery = query.trim();
  const searchResult = useMemo(() => searchSettings(trimmedQuery), [trimmedQuery]);
  const [selectedSectionFilter, setSelectedSectionFilter] = useState<AppSettingsSection | null>(null);
  const [highlightedDomId, setHighlightedDomId] = useState<string | null>(null);
  const highlightTimerRef = useRef<number | null>(null);

  const visibleSections = useMemo(
    () => SETTINGS_SECTIONS.filter((entry) => searchResult.matchingSectionIds.has(entry.id)),
    [searchResult.matchingSectionIds],
  );

  useEffect(() => {
    return () => {
      if (highlightTimerRef.current !== null) {
        window.clearTimeout(highlightTimerRef.current);
      }
    };
  }, []);

  const handleNavigateToSetting = (item: SettingsSearchItem) => {
    setQuery("");
    setSelectedSectionFilter(null);
    dispatch({ type: "toggleAppSettings", open: true, section: item.sectionId });
    setHighlightedDomId(item.domId);

    if (highlightTimerRef.current !== null) {
      window.clearTimeout(highlightTimerRef.current);
    }
    highlightTimerRef.current = window.setTimeout(() => {
      setHighlightedDomId(null);
    }, 2600);

    // The target card mounts its id only after its fetch resolves, so wait
    // for it instead of racing a fixed timeout (see scroll-to-setting.ts).
    scrollToSettingDomId(item.domId);
  };

  const highlightClass = (domId: string) =>
    highlightedDomId === domId
      ? "ring-2 ring-accent ring-offset-2 ring-offset-panel shadow-[0_0_20px_rgba(33,139,255,0.35)] rounded-xl transition-all duration-300"
      : undefined;

  useEffect(() => {
    if (trimmedQuery) return;
    if (visibleSections.some((entry) => entry.id === section)) return;
    const first = visibleSections[0];
    if (first) dispatch({ type: "toggleAppSettings", open: true, section: first.id });
  }, [dispatch, visibleSections, section, trimmedQuery]);

  useEffect(() => {
    const previousFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const dialog = dialogRef.current;
    dialog?.focus();

    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !isCompositionKey(event)) {
        event.preventDefault();
        dispatch({ type: "toggleAppSettings", open: false });
        return;
      }
      if (event.key !== "Tab" || !dialog) return;

      const focusable = Array.from(
        dialog.querySelectorAll<HTMLElement>(
          'button:not([disabled]), a[href], input:not([disabled]), [tabindex]:not([tabindex="-1"])',
        ),
      );
      if (focusable.length === 0) {
        event.preventDefault();
        dialog.focus();
        return;
      }

      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      const active = document.activeElement;
      if (event.shiftKey && (active === first || !dialog.contains(active))) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && active === last) {
        event.preventDefault();
        first.focus();
      }
    };

    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("keydown", onKey);
      previousFocus?.focus();
    };
  }, [dispatch]);

  const [modalSize, setModalSize] = useState(() => loadSettingsModalSize());
  const isResizingRef = useRef(false);
  const [isResizing, setIsResizing] = useState(false);

  const startResize = (e: React.MouseEvent) => {
    e.preventDefault();
    isResizingRef.current = true;
    setIsResizing(true);
    const startX = e.clientX;
    const startY = e.clientY;
    const startW = modalSize.width;
    const startH = modalSize.height;

    const onMouseMove = (moveEvent: MouseEvent) => {
      if (!isResizingRef.current) return;
      const maxW = Math.max(MIN_SETTINGS_MODAL_WIDTH_PX, window.innerWidth - 32);
      const maxH = Math.max(MIN_SETTINGS_MODAL_HEIGHT_PX, window.innerHeight - 32);
      // Since the modal is centered with flexbox, moving mouse by deltaX moves the right edge by deltaX
      // and requires the width to expand by deltaX * 2 so the edge stays right under the mouse.
      const deltaX = (moveEvent.clientX - startX) * 2;
      const deltaY = (moveEvent.clientY - startY) * 2;
      const nextW = Math.max(MIN_SETTINGS_MODAL_WIDTH_PX, Math.min(maxW, Math.round(startW + deltaX)));
      const nextH = Math.max(MIN_SETTINGS_MODAL_HEIGHT_PX, Math.min(maxH, Math.round(startH + deltaY)));
      setModalSize({ width: nextW, height: nextH });
    };

    const onMouseUp = (upEvent: MouseEvent) => {
      if (!isResizingRef.current) return;
      isResizingRef.current = false;
      setIsResizing(false);
      window.removeEventListener("mousemove", onMouseMove);
      window.removeEventListener("mouseup", onMouseUp);
      const maxW = Math.max(MIN_SETTINGS_MODAL_WIDTH_PX, window.innerWidth - 32);
      const maxH = Math.max(MIN_SETTINGS_MODAL_HEIGHT_PX, window.innerHeight - 32);
      const deltaX = (upEvent.clientX - startX) * 2;
      const deltaY = (upEvent.clientY - startY) * 2;
      const finalW = Math.max(MIN_SETTINGS_MODAL_WIDTH_PX, Math.min(maxW, Math.round(startW + deltaX)));
      const finalH = Math.max(MIN_SETTINGS_MODAL_HEIGHT_PX, Math.min(maxH, Math.round(startH + deltaY)));
      const finalSize = { width: finalW, height: finalH };
      setModalSize(finalSize);
      saveSettingsModalSize(finalSize);
    };

    window.addEventListener("mousemove", onMouseMove);
    window.addEventListener("mouseup", onMouseUp);
  };

  const resetSize = () => {
    const def = { width: DEFAULT_SETTINGS_MODAL_WIDTH_PX, height: DEFAULT_SETTINGS_MODAL_HEIGHT_PX };
    setModalSize(def);
    saveSettingsModalSize(def);
  };

  const handleResizeKey = (e: React.KeyboardEvent) => {
    const step = 20;
    if (e.key === "ArrowRight") {
      e.preventDefault();
      setModalSize((prev) => {
        const next = { ...prev, width: Math.min(window.innerWidth - 32, prev.width + step) };
        saveSettingsModalSize(next);
        return next;
      });
    } else if (e.key === "ArrowLeft") {
      e.preventDefault();
      setModalSize((prev) => {
        const next = { ...prev, width: Math.max(MIN_SETTINGS_MODAL_WIDTH_PX, prev.width - step) };
        saveSettingsModalSize(next);
        return next;
      });
    } else if (e.key === "ArrowDown") {
      e.preventDefault();
      setModalSize((prev) => {
        const next = { ...prev, height: Math.min(window.innerHeight - 32, prev.height + step) };
        saveSettingsModalSize(next);
        return next;
      });
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setModalSize((prev) => {
        const next = { ...prev, height: Math.max(MIN_SETTINGS_MODAL_HEIGHT_PX, prev.height - step) };
        saveSettingsModalSize(next);
        return next;
      });
    } else if (e.key === "Home" || e.key === "0") {
      e.preventDefault();
      resetSize();
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-6"
      onMouseDown={(e) => e.target === e.currentTarget && dispatch({ type: "toggleAppSettings", open: false })}
    >
      <div
        ref={dialogRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby="app-settings-title"
        tabIndex={-1}
        style={{
          width: `min(${modalSize.width}px, calc(100vw - 2rem))`,
          height: `min(${modalSize.height}px, calc(100dvh - 2rem))`,
        }}
        className={cn(
          "relative flex overflow-hidden rounded-2xl border border-hairline/50 bg-panel shadow-2xl outline-none",
          isResizing && "select-none",
        )}
      >
        {/* section nav */}
        <SettingsNav
          section={section}
          query={query}
          onQueryChange={setQuery}
          onClearQuery={() => {
            setQuery("");
            setSelectedSectionFilter(null);
          }}
          onEscapeEmpty={() => dispatch({ type: "toggleAppSettings", open: false })}
          searchResult={searchResult}
          selectedSectionFilter={selectedSectionFilter}
          onSelectSectionFilter={setSelectedSectionFilter}
          onSelectSection={(id) => dispatch({ type: "toggleAppSettings", open: true, section: id })}
        />

        <div className="flex min-w-0 flex-1 flex-col">
          <div className="flex items-center justify-between px-5 py-3">
            <span className="text-[15px] font-semibold text-ink">
              {trimmedQuery ? "Settings Search" : SETTINGS_SECTIONS.find((s) => s.id === section)?.label}
            </span>
            <button
              onClick={() => dispatch({ type: "toggleAppSettings", open: false })}
              aria-label="Close Settings"
              className="rounded-md p-1 text-ink-secondary hover:bg-control hover:text-ink"
            >
              <X size={18} />
            </button>
          </div>

          {trimmedQuery ? (
            <SettingsSearchResultsView
              query={trimmedQuery}
              searchResult={searchResult}
              selectedSectionFilter={selectedSectionFilter}
              onSelectSectionFilter={setSelectedSectionFilter}
              onNavigateToSetting={handleNavigateToSetting}
              onClearSearch={() => {
                setQuery("");
                setSelectedSectionFilter(null);
              }}
              onSelectChipQuery={(chip) => setQuery(chip)}
              sectionIcons={SECTION_ICONS}
            />
          ) : (
            <div className="flex flex-1 flex-col gap-4 overflow-y-auto px-5 pb-5">
              {section === "general" && (
                <>
                  <Card
                    id="setting-general-profile"
                    className={highlightClass("setting-general-profile")}
                    title="Profile"
                    subtitle={"Shown in the sidebar.\u00a0 Saved as you go."}
                  >
                    <ProfileFields />
                  </Card>
                  <Card
                    id="setting-general-skin"
                    className={highlightClass("setting-general-skin")}
                    title="Skin"
                    subtitle="Applies instantly and is remembered on this machine.  System Auto uses Midnight when this computer is dark, and Studio when it is light."
                  >
                    <SkinPicker />
                  </Card>
                  <Card
                    id="setting-general-chat-text-size"
                    className={highlightClass("setting-general-chat-text-size")}
                    title="Chat Text Size"
                    subtitle={"Sizes the transcript text on this computer.\u00a0 It applies at once, and the choice is remembered here rather than on your account."}
                  >
                    <ChatTextSizePicker />
                  </Card>
                  <div id="setting-general-terminology" className={highlightClass("setting-general-terminology")}>
                    <TerminologyRow />
                  </div>
                  <div id="setting-general-conversation-mode" className={highlightClass("setting-general-conversation-mode")}>
                    <ConversationModeRow />
                  </div>
                  <div id="setting-general-busy-send" className={highlightClass("setting-general-busy-send")}>
                    <BusySendDefaultRow />
                  </div>
                  <Card
                    id="setting-general-room-turn-timeout"
                    className={highlightClass("setting-general-room-turn-timeout")}
                    title="Channel Turns"
                    subtitle="Set one maximum duration for every bot turn in a channel."
                  >
                    <RoomTurnTimeoutSettings />
                  </Card>
                  <div id="setting-general-tool-calls" className={highlightClass("setting-general-tool-calls")}>
                    <ToolCallsRow />
                  </div>
                  <div id="setting-general-experimental" className={highlightClass("setting-general-experimental")}>
                    <ExperimentalFeaturesRow />
                  </div>
                  <div id="setting-general-updates" className={highlightClass("setting-general-updates")}>
                    <UpdatesRow />
                  </div>
                  <div id="setting-general-update-notifications" className={highlightClass("setting-general-update-notifications")}>
                    <UpdateNotificationsRow />
                  </div>
                  <div id="setting-general-diagnostics" className={highlightClass("setting-general-diagnostics")}>
                    <DiagnosticsRow />
                  </div>
                  <div id="setting-general-analytics" className={highlightClass("setting-general-analytics")}>
                    <AnalyticsRow />
                  </div>
                  <div id="setting-general-build" className={highlightClass("setting-general-build")}>
                    <BuildInfoRow />
                  </div>
                </>
              )}

              {section === "connections" && (
                <Card
                  id="setting-connections-composio"
                  className={highlightClass("setting-connections-composio")}
                  title="Connections"
                  subtitle={"Connected apps use a connected-apps service via Composio when one is configured, or your own Composio project key.\u00a0 Other optional service keys stay on this computer."}
                >
                  <div className="flex flex-col gap-4">
                    {state.config?.composio.mode === "managed" ? (
                      <div className="rounded-lg border border-success/25 bg-success/10 px-3 py-2 text-[13px] text-success">
                        Connected apps service via Composio is ready
                      </div>
                    ) : state.config?.composio.managedSetup?.status === "failed" ? (
                      <div role="status" className="rounded-lg border border-warning/25 bg-warning/10 px-3 py-2 text-[13px] text-warning">
                        {state.config.composio.managedSetup.message ?? "Connected apps via Composio could not be set up."}
                      </div>
                    ) : null}
                    <div id="setting-connections-transcription" className={highlightClass("setting-connections-transcription")}>
                      <TranscriptionSettings />
                    </div>
                    <div id="setting-connections-sts" className={highlightClass("setting-connections-sts")}>
                      <StsSettings />
                    </div>
                    <div id="setting-connections-api-keys" className={cn("flex flex-col gap-4", highlightClass("setting-connections-api-keys"))}>
                      <ApiKeyRow section="box" />
                      <ApiKeyRow section="opencodeGo" />
                      <ApiKeyRow section="deepseek" />
                      <div>
                        <EngineKeyRow engine="minimax" />
                        <p className="mt-1 text-[12px] text-ink-secondary">Powers MiniMax language models and all MiniMax voice synthesis features across BotFleet.</p>
                      </div>
                      <EngineKeyRow engine="openaiCompat" />
                    </div>
                    <div id="setting-connections-qdrant" className={highlightClass("setting-connections-qdrant")}>
                      <QdrantRagConnection />
                    </div>
                    <div id="setting-connections-ingress" className={highlightClass("setting-connections-ingress")}>
                      <details className="rounded-lg border border-hairline/40 bg-inset px-3 py-2">
                        <summary className="cursor-pointer text-[13px] text-ink-secondary">Custom Webhook Domain / Ingress</summary>
                        <div className="mt-3">
                          <CustomIngressFields />
                        </div>
                      </details>
                    </div>
                    <div id="setting-connections-selfhost-composio" className={highlightClass("setting-connections-selfhost-composio")}>
                      <details className="rounded-lg border border-hairline/40 bg-inset px-3 py-2">
                        <summary className="cursor-pointer text-[13px] text-ink-secondary">Self-Host Connected Apps via Composio</summary>
                        <div className="mt-3">
                          <ApiKeyRow section="composio" />
                        </div>
                      </details>
                    </div>
                    <div id="setting-connections-linq" className={highlightClass("setting-connections-linq")}>
                      <LinqSettings
                        bots={bots}
                        config={state.config ?? undefined}
                        onPatch={async (patch) => {
                          await api("/api/config", { method: "PUT", body: JSON.stringify(patch) });
                        }}
                      />
                    </div>
                  </div>
                </Card>
              )}

              {section === "remote" && <RemoteAccessSection configuredUrl={remoteAccessUrl} webhookUrl={remoteAccessWebhookUrl} highlightClass={highlightClass} />}

              {section === "engines" && (
                <Card
                  id="setting-engines-clis"
                  className={highlightClass("setting-engines-clis")}
                  title="Engine CLIs"
                  subtitle={"Which binary each engine runs.\u00a0 Saved as you go."}
                >
                  <EnginesSettings highlightClass={highlightClass} />
                </Card>
              )}

              {section === "models" && (
                <div id="setting-models-fleet" className={highlightClass("setting-models-fleet")}>
                  <FleetModelsSection />
                </div>
              )}

              {section === "companion" && (
                <div id="setting-companion-pairing" className={highlightClass("setting-companion-pairing")}>
                  <CompanionSection profileEmail={state.config?.profile?.email} />
                </div>
              )}

              {section === "computers" && (
                <>
                  <div id="setting-computers-providers" className={highlightClass("setting-computers-providers")}>
                    <LocalComputerSection />
                  </div>
                  <div className={highlightClass("setting-computers-cli-credentials")}>
                    <HostCliIntegrationCard />
                  </div>
                  <div id="setting-computers-local-vm" className={highlightClass("setting-computers-local-vm")}>
                    <LocalVmRuntimeCard />
                  </div>
                  <div id="setting-computers-shared-vps" className={highlightClass("setting-computers-shared-vps")}>
                    <SharedVpsRuntimeCard />
                  </div>
                  <Card
                    id="setting-computers-vps-connection"
                    className={highlightClass("setting-computers-vps-connection")}
                    title="VPS Connection"
                    subtitle="Configure SSH access for your Self-hosted VPS."
                  >
                    <VpsConnection />
                  </Card>
                  <div id="setting-computers-defaults" className={highlightClass("setting-computers-defaults")}>
                    <BotComputerDefaults />
                  </div>
                </>
              )}

              {section === "usage" && <UsageSection highlightClass={highlightClass} />}

              {section === "observability" && <ObservabilitySection highlightClass={highlightClass} />}

              {section === "secrets" && (
                <div id="setting-secrets-infisical" className={highlightClass("setting-secrets-infisical")}>
                  <SecretsSection />
                </div>
              )}

              {section === "resources" && <ResourcesSection highlightClass={highlightClass} />}
            </div>
          )}
        </div>

        {/* Resize handle */}
        <div
          role="separator"
          aria-orientation="vertical"
          aria-label="Resize settings dialog"
          tabIndex={0}
          title="Drag to resize, double-click to reset"
          onMouseDown={startResize}
          onDoubleClick={resetSize}
          onKeyDown={handleResizeKey}
          className="absolute bottom-1 right-1 z-50 flex size-4 cursor-nwse-resize items-center justify-center text-ink-secondary/40 hover:text-ink select-none"
        >
          <svg width="10" height="10" viewBox="0 0 10 10" fill="none" className="stroke-current stroke-1">
            <line x1="8" y1="2" x2="2" y2="8" />
            <line x1="8" y1="5" x2="5" y2="8" />
            <line x1="8" y1="8" x2="8" y2="8" />
          </svg>
        </div>
      </div>
    </div>
  );
}
