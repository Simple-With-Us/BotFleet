// Host & CLI Integration — the two workspace toggles that apply to EVERY VM a
// bot can use (the Local VM and the Shared VPS), so they live in a card of
// their own rather than inside the Local VM runtime card.  Each toggle saves
// as soon as it is clicked, shows that it is saving, and reports its own
// failure here: a save that fails must never leave a box that looks ticked.
import { useEffect, useState } from "react";
import { Loader2 } from "lucide-react";
import { api, useStore, type ConfigStatus } from "@/state/store";
import { Card } from "./SettingsPrimitives";
import { redactCommandSecrets } from "@/lib/redact-command-secrets";
import { PersistentActionErrorCard } from "./PersistentActionErrorCard";

type VmToggle = "shareCliCredentials" | "shareGpgPrivateKeys" | "allowHostTerminal" | "allowMacSsh";

export function HostCliIntegrationCard() {
  const { state, dispatch } = useStore();
  const [saving, setSaving] = useState<VmToggle | "macSshAlias" | null>(null);
  const [error, setError] = useState<string | null>(null);
  const localVm = state.config?.localVm;
  const [aliasDraft, setAliasDraft] = useState(localVm?.macSshAlias ?? "mac");

  useEffect(() => {
    setAliasDraft(localVm?.macSshAlias ?? "mac");
  }, [localVm?.macSshAlias]);

  const save = (key: VmToggle, value: boolean) => {
    setSaving(key);
    setError(null);
    api("/api/config", {
      method: "PUT",
      body: JSON.stringify({ localVm: { [key]: value } }),
    })
      .then((config: ConfigStatus) => {
        dispatch({ type: "configStatus", config });
      })
      .catch((e) => setError(redactCommandSecrets(e instanceof Error ? e.message : String(e))))
      .finally(() => setSaving(null));
  };

  const saveAlias = () => {
    const trimmed = aliasDraft.trim() || "mac";
    setSaving("macSshAlias");
    setError(null);
    api("/api/config", {
      method: "PUT",
      body: JSON.stringify({ localVm: { macSshAlias: trimmed } }),
    })
      .then((config: ConfigStatus) => {
        dispatch({ type: "configStatus", config });
      })
      .catch((e) => setError(redactCommandSecrets(e instanceof Error ? e.message : String(e))))
      .finally(() => setSaving(null));
  };

  const rows: Array<{ key: VmToggle; title: string; body: string }> = [
    {
      key: "shareCliCredentials",
      title: "Share Host CLI Credentials with Local & Cloud VMs",
      body:
        "Makes manifest-listed host CLI login files available read-only inside Local and Shared VPS VMs (Infisical, SSH, Git, cloud CLIs, registries, kubectl, turso, vercel, and more).\u00a0 " +
        "The Shared VPS is synced automatically when a bot starts a turn, at most once every ten minutes.\u00a0 " +
        "A Local VM mounts them when it is created, so recreate an existing Local VM to pick this up.",
    },
    {
      key: "shareGpgPrivateKeys",
      title: "Include GPG Private Keys in VM Credential Sync",
      body:
        "When enabled, GPG private keys under ~/.gnupg/private-keys-v1.d are included in VPS sync and Local VM mounts.\u00a0 " +
        "Public GPG configuration is always synced; private keys stay on the host unless you opt in here.",
    },
    {
      key: "allowHostTerminal",
      title: "Host Shell Execution with VM Screen (Hybrid Mode)",
      body:
        "Lets bots using a Local VM or the Shared VPS run shell commands on your Mac (for example `gh`, `kodus`, and other CLIs you already installed) while every mouse click, keystroke, and desktop view stays inside the VM.\u00a0 Heavy or auth-bound tools stay on the host; the VM image can stay lean.",
    },
    {
      key: "allowMacSsh",
      title: "Allow Bots to SSH into Owner Mac",
      body:
        "Tells bots they can run non-interactive SSH commands against your Mac (via your configured SSH alias, default `mac`) whenever needed for macOS-only tasks like Xcode, simulators, or Mac files.\u00a0 Keep this enabled only when passwordless SSH to your Mac is configured on this host.",
    },
  ];

  return (
    <Card
      id="setting-computers-cli-credentials"
      title="Host & CLI Integration"
      subtitle="Manage CLI authentication and terminal access for bots using Local and Cloud VMs."
    >
      <div className="flex flex-col gap-3">
        {rows.map((row) => (
          <label key={row.key} className="flex cursor-pointer items-start gap-3">
            <input
              type="checkbox"
              checked={Boolean(localVm?.[row.key])}
              disabled={saving === row.key}
              onChange={(e) => save(row.key, e.target.checked)}
              className="mt-0.5 rounded border-hairline/40 accent-accent"
            />
            <div className="text-[13px]">
              <div className="flex items-center gap-1.5 font-medium text-ink">
                {row.title}
                {saving === row.key && <Loader2 size={12} className="animate-spin" aria-label="Saving" />}
              </div>
              <div className="text-[12px] text-ink-secondary">{row.body}</div>
            </div>
          </label>
        ))}
        {Boolean(localVm?.allowMacSsh) && (
          <div className="ml-6 flex flex-wrap items-center gap-2 text-[12.5px]">
            <label htmlFor="setting-mac-ssh-alias" className="text-ink-secondary">
              SSH Host Alias:
            </label>
            <input
              id="setting-mac-ssh-alias"
              type="text"
              value={aliasDraft}
              onChange={(e) => setAliasDraft(e.target.value)}
              placeholder="mac"
              className="w-36 rounded-md border border-hairline/50 bg-transparent px-2 py-1 text-[12.5px] text-ink"
            />
            <button
              type="button"
              onClick={saveAlias}
              disabled={saving === "macSshAlias"}
              className="rounded-md border border-hairline/50 px-2.5 py-1 text-[12px] text-ink hover:bg-control disabled:opacity-40"
            >
              {saving === "macSshAlias" ? "Saving…" : "Save Alias"}
            </button>
          </div>
        )}
        {error && (
          <PersistentActionErrorCard message={error} onDismiss={() => setError(null)} />
        )}
      </div>
    </Card>
  );
}
