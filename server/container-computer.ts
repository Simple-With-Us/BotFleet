// CUA-backed Local VM lifecycle and health checks.
//
// BotFleet owns only the sandbox boundary: image preparation, container
// lifecycle, resource limits, loopback viewer, and target-scoped lease in the
// harness. Desktop automation itself is CUA Driver. Agents connect directly to
// `cua-driver mcp` inside the container; this module never reimplements clicks,
// typing, screenshots, accessibility, or window discovery.
import { execFile } from "node:child_process";
import { createServer } from "node:net";
import { createHash, randomBytes } from "node:crypto";
import { chmod, mkdir, mkdtemp, rename, rm, stat, writeFile } from "node:fs/promises";
import { homedir, tmpdir, userInfo } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { promisify } from "node:util";
import { z } from "zod";

import {
  CONTAINER_RUNTIME_IDS,
  daemonSlowProblem,
  runtimeProductName,
  type ContainerRuntimeId,
} from "../shared/container-runtime-name.ts";
import { augmentedPath } from "./env-path.ts";
import { isTransientProbeFailure, judgeDesktopProbeFailure, problemText } from "./desktop-probe.ts";
import {
  CONTAINER_RUNTIME_DISABLED_MESSAGE,
  containerRuntimeDisabled,
  fixtureRuntimeCommand,
  resolveRuntimeCommand,
} from "./container-runtime-guard.ts";
import { renderDockerfileCliInstallRun, renderDockerfileVerifyArtifacts } from "./vm-cli-install.ts";
import {
  forgetLocalVmGhToken,
  localVmGhContainerEnv,
  syncLocalVmGhToken,
  syncLocalVmGhTokenWithin,
  type GhSyncOutcome,
} from "./local-vm-gh-credentials.ts";
import {
  allowedCliGuestDestinations,
  cliCredentialCandidates,
  hostCliCredentialMounts,
} from "./vm-cli-credentials.ts";
import { DATA_DIR, loadConfig, type AppConfig } from "./config.ts";
import {
  BOX_GATEWAY_PATH,
  boxGatewayGrants,
  resolveBoxGatewayGrant,
} from "./box-gateway-grant.ts";
import { SPAWNED_PROXIES } from "./proxy-paths.ts";
import { runningLocalVm, type RunningLocalVm } from "./turn-attempt-evidence.ts";

const run = promisify(execFile);
const SCREENSHOT_STATUS_TTL_MS = 10_000;
/** How long create waits for the gh login before leaving it to finish behind. */
const CREATE_GH_SYNC_MAX_WAIT_MS = 20_000;

/** Extras a caller can hand a command.  Both are optional and ignored by
 *  runners that predate them, so existing fakes keep working unchanged. */
export interface CommandRunOptions {
  /** Written to the command's stdin, then stdin is closed.  This is the only
   *  way a secret reaches a command: argv shows up in `ps` and `docker inspect`
   *  echoes `-e` values, stdin does neither. */
  input?: string;
  /** Overlaid on the harness environment for this call.  An `undefined` value
   *  removes that variable. */
  env?: Record<string, string | undefined>;
}

export type CommandRunner = (
  command: string,
  args: string[],
  timeout?: number,
  options?: CommandRunOptions,
) => Promise<{ stdout: string }>;

export const CUA_DRIVER_VERSION = "0.20.0";
export const BASE_IMAGE_REPOSITORY = "docker.io/trycua/xfce-cua";
// Official multi-architecture CUA XFCE 0.1.0 manifest (amd64 + arm64).
export const BASE_IMAGE_DIGEST = "sha256:274eb636f5cf3fc58f705916ee72b7a701270b3877369d08533a385c5325be9b";
export const BASE_IMAGE = `${BASE_IMAGE_REPOSITORY}@${BASE_IMAGE_DIGEST}`;
// This tag is built locally from the pinned CUA base. The explicit localhost
// registry is required by Podman: it prepends localhost to unqualified build
// tags, then may otherwise resolve the same name to Docker Hub when running it.
// Image and container labels below remain the authoritative compatibility
// check, not the mutable tag.
export const IMAGE_REPOSITORY = "localhost/botfleet/cua-local-vm";
// BUMP THIS WHENEVER THE MANAGED IMAGE CONTENTS CHANGE.  `imageLabelsMatch`
// decides whether an existing container still matches, so a content change
// without a bump is invisible: an already-provisioned image is accepted and
// never rebuilt, and the fix only ever reaches newly created Dockerfiles.
//
// v7 (2026-10-06): the VM CLI layer now bakes `ENV RUSTUP_HOME` so the rustup
// shims survive past the RUN that installed them.  Kody review on #911 caught
// that v6 alone would leave every pre-existing container with shims that
// cannot resolve a toolchain.  Safe to bump here because no v6 image has ever
// built — the CLI layer's first three builds all failed at verify — so there
// are no running containers to replace.  Note the contrast with CUA_PATH_SHIMS
// below, which heals in place precisely because bumping there *would* replace
// live containers.
//
// v8 (2026-10-07): the VM CLI layer now carries Homebrew, zsh as the login
// shell, an `open` shim, ripgrep and the gap-list CLIs, and git.  Bumped
// because a v7 image has none of it and `imageLabelsMatch` would otherwise
// keep accepting it.  Any container built from v7 or earlier is replaced on the
// next provision.
//
// Deliberately NOT bumped for a verify-only change (2026-10-08): the baked
// `botfleet-vm-cli-verify` now checks `ping` by presence instead of running
// `ping -V`, which fails as the desktop user in a live VM (no NET_RAW).  A bump
// would block every Local VM bot until Prepare and a recreate, and invalidate
// Self-Hosted VPS containers (they share this label), to fix a script that only
// matters when someone runs it by hand.  The new check ships with the next image
// whose contents change for a real reason.
export const IMAGE_LAYER_VERSION = "8";
export const IMAGE_LAYER_LABEL = "com.botfleet.image-layer";
export const IMAGE = `${IMAGE_REPOSITORY}:driver-${CUA_DRIVER_VERSION}-v${IMAGE_LAYER_VERSION}`;
export function sanitizeContainerSuffix(name: string): string {
  const cleaned = name.toLowerCase().replace(/[^a-z0-9_.-]/g, "-").replace(/^-+|-+$/g, "");
  return cleaned.length > 0 ? cleaned : "user";
}
export const CONTAINER = `botfleet-computer-${sanitizeContainerSuffix(userInfo().username)}`;
const LEGACY_CONTAINER_PREFIXES = ["botfleet-computer", "openmausbot-computer", "opengrokbot-computer"] as const;
export const MANAGED_LABEL = "com.botfleet.local-vm";
export const DRIVER_LABEL = "com.botfleet.cua-driver";
export const BASE_IMAGE_LABEL = "com.botfleet.cua-base";
export const WORKSPACE_LABEL = "com.botfleet.workspace";
export const TARGET_LABEL = "com.botfleet.local-vm-target";
/** The Local VM workspace root, deliberately OUTSIDE `~/.botfleet`.
 *
 *  The desktop app opens anything under `DATA_DIR` on a single click from a
 *  bot's Markdown link — `resolveOpenablePath` in electron/open-file.mjs
 *  confines renderer-supplied paths to exactly that tree and then calls
 *  `shell.openPath`, and the "Reveal Data Folder" item hands the whole
 *  directory to the Finder.  A workspace inside that tree therefore turns a
 *  bot's sandbox into a file the user can be talked into opening, with
 *  whatever the bot had saved in it inside.
 *
 *  A sibling directory is outside every openable root, and it keeps the
 *  migration below a single rename because it is the same volume as
 *  `DATA_DIR`.  Deriving the name from `DATA_DIR` rather than hard-coding
 *  `~/.botfleet-vm` also keeps a test rig that sets `OMB_DATA_DIR` isolated. */
export const VM_WORKSPACE_ROOT = join(dirname(DATA_DIR), `${basename(DATA_DIR)}-vm`);
export const VM_WORKSPACE_DIR = join(VM_WORKSPACE_ROOT, "workspace");
/** Where the workspace lived before it moved out of the openable tree.  Read
 *  only so a pre-move workspace can be found and migrated in place; nothing
 *  creates a workspace here again. */
export const LEGACY_VM_WORKSPACE_DIR = join(DATA_DIR, "vm-home");
const LEGACY_VM_HOMES_DIR = join(DATA_DIR, "vm-homes");
export const VM_WORKSPACE_GUEST = "/home/cua/workspace";
export const DISPLAY = ":1";
export const CUA_SOCKET = "/run/user/1000/botfleet-cua.sock";
export const CUA_EXECUTABLE = "/usr/local/libexec/botfleet/cua-driver";

const RUNTIMES = CONTAINER_RUNTIME_IDS;
export type Runtime = ContainerRuntimeId;
export type LifecycleAction = "pull" | "run" | "start" | "restart" | "stop" | "remove";

export interface DesktopReadyWaitOptions {
  timeoutMs?: number;
  pollIntervalMs?: number;
  sleep?: (ms: number) => Promise<void>;
}

const DESKTOP_READY_WAIT_MS = 30_000;
const DESKTOP_READY_POLL_MS = 1_000;

const INTERNAL_VIEWER_PORT = 6901;
const HOST_VIEWER_PORT = 6080;
/** Hard ceiling for a Local VM (config override cannot exceed). */
export const LOCAL_VM_MAX_CPUS = 4;
export const LOCAL_VM_MAX_MEMORY_GIB = 8;
/** Modest default request before fitting to the runtime VM (OrbStack, Colima, …). */
export const LOCAL_VM_REQUEST_CPUS = 2;
export const LOCAL_VM_REQUEST_MEMORY_GIB = 3;
/** @deprecated Use LOCAL_VM_MAX_* — kept for callers that imported the old names. */
export const CONTAINER_MEMORY_GIB = LOCAL_VM_MAX_MEMORY_GIB;
export const CONTAINER_CPUS = LOCAL_VM_MAX_CPUS;
export const CONTAINER_MEMORY_ARG = `${LOCAL_VM_MAX_MEMORY_GIB}g`;
export const CONTAINER_CPUS_ARG = String(LOCAL_VM_MAX_CPUS);
const MEMORY_BYTES = LOCAL_VM_MAX_MEMORY_GIB * 1024 * 1024 * 1024;
const NANO_CPUS = LOCAL_VM_MAX_CPUS * 1_000_000_000;
const PIDS_LIMIT = 512;
const SHM_BYTES = 512 * 1024 * 1024;

/** What one Local VM container is capped at.  The configured request (2 CPUs,
 * 3 GiB by default) is only a starting point: `adaptContainerLimits` fits it
 * to what the runtime reports, up to LOCAL_VM_MAX_* and down to 1 CPU / 1 GiB
 * when the runtime is tight. */
export interface ContainerLimits {
  cpus: number;
  memoryGib: number;
}
export const DEFAULT_CONTAINER_LIMITS: ContainerLimits = {
  cpus: LOCAL_VM_REQUEST_CPUS,
  memoryGib: LOCAL_VM_REQUEST_MEMORY_GIB,
};
/** Pre-adaptive containers without a limits label used the old 4 / 8 cap. */
export const LEGACY_UNLABELED_CONTAINER_LIMITS: ContainerLimits = {
  cpus: LOCAL_VM_MAX_CPUS,
  memoryGib: LOCAL_VM_MAX_MEMORY_GIB,
};
export const LIMITS_LABEL = "com.botfleet.limits";
const MIN_CONTAINER_MEMORY_GIB = 2;
export const MIN_CONTAINER_CPUS = 2;

export function clampContainerLimits(limits: Partial<ContainerLimits>): ContainerLimits {
  const whole = (value: number | undefined, fallback: number, min: number, max: number) =>
    Number.isFinite(value) ? Math.min(max, Math.max(min, Math.floor(value as number))) : fallback;
  return {
    cpus: whole(limits.cpus, LOCAL_VM_REQUEST_CPUS, 1, LOCAL_VM_MAX_CPUS),
    memoryGib: whole(limits.memoryGib, LOCAL_VM_REQUEST_MEMORY_GIB, 1, LOCAL_VM_MAX_MEMORY_GIB),
  };
}

export function limitsLabelValue(limits: ContainerLimits): string {
  return `${limits.cpus}x${limits.memoryGib}`;
}

/** The limits a container declares it was created with.  An absent or
 * malformed label is a container from before limits adapted, so the historical
 * 4 CPU / 8 GiB cap applies.  The declared numbers are only ever compared with
 * what the runtime reports — never trusted past the LOCAL_VM_MAX ceiling. */
export function limitsFromLabels(labels: Record<string, string> | undefined | null): ContainerLimits {
  const match = /^(\d{1,2})x(\d{1,2})$/.exec(labels?.[LIMITS_LABEL] ?? "");
  if (!match) return LEGACY_UNLABELED_CONTAINER_LIMITS;
  const limits = { cpus: Number(match[1]), memoryGib: Number(match[2]) };
  const clamped = clampContainerLimits(limits);
  return clamped.cpus === limits.cpus && clamped.memoryGib === limits.memoryGib && limits.cpus >= 1 && limits.memoryGib >= 1
    ? limits
    : LEGACY_UNLABELED_CONTAINER_LIMITS;
}

/** Pick limits for a new container: the configured request (default 2 / 3), cut to
 * what the runtime has.  Memory keeps a quarter of the runtime's RAM free for
 * the runtime itself and its other containers. */
export function adaptContainerLimits(
  host: { cpus?: number; memoryBytes?: number } | null,
  configured: Partial<ContainerLimits> = {},
): ContainerLimits {
  const ceiling = clampContainerLimits(configured);
  if (!host) return ceiling;
  const cpus = host.cpus && host.cpus > 0 ? Math.min(ceiling.cpus, Math.floor(host.cpus)) : ceiling.cpus;
  const hostGib = host.memoryBytes && host.memoryBytes > 0 ? Math.floor((host.memoryBytes / 1024 ** 3) * 0.75) : null;
  // Only hold the 2 GiB floor back when the runtime can actually supply it.
  const memoryGib =
    hostGib === null ? ceiling.memoryGib : Math.min(ceiling.memoryGib, hostGib < MIN_CONTAINER_MEMORY_GIB ? Math.max(1, hostGib) : hostGib);
  return { cpus: Math.max(1, cpus), memoryGib };
}

/** Parsed capacity from `docker info` / `podman info` format templates — trust boundary. */
const runtimeHostCapacitySchema = z.object({
  cpus: z.coerce.number().finite().positive(),
  memoryBytes: z.coerce.number().finite().positive(),
});

function parseRuntimeHostInfoStdout(stdout: string): z.infer<typeof runtimeHostCapacitySchema> | null {
  const parts = stdout.trim().split(/\s+/);
  if (parts.length < 2) return null;
  const parsed = runtimeHostCapacitySchema.safeParse({ cpus: parts[0], memoryBytes: parts[1] });
  return parsed.success ? parsed.data : null;
}

/** Best-effort host capacity for the runtime VM (OrbStack, Colima, Podman machine, …). */
export async function readRuntimeHost(
  runtime: Runtime,
  runner: CommandRunner,
): Promise<{ cpus?: number; memoryBytes?: number }> {
  if (runtime === "container") return {};
  const format = runtime === "podman" ? "{{.Host.CPUs}} {{.Host.MemTotal}}" : "{{.NCPU}} {{.MemTotal}}";
  try {
    const { stdout } = await runner(runtime, ["info", "--format", format], 8000);
    const capacity = parseRuntimeHostInfoStdout(stdout);
    if (!capacity) return {};
    return { cpus: capacity.cpus, memoryBytes: capacity.memoryBytes };
  } catch {
    return {};
  }
}

/** Product name shown in operator-facing errors (OrbStack when Docker reports it). */
export async function resolveRuntimeHostLabel(runtime: Runtime, runner: CommandRunner): Promise<string> {
  if (runtime === "container") return "Apple Container";
  try {
    const { stdout } = await runner(runtime, ["info", "--format", "{{.OperatingSystem}}"], 8000);
    const os = stdout.trim();
    if (/orbstack/i.test(os)) return "OrbStack";
    if (/colima/i.test(os)) return "Colima";
    if (/docker desktop/i.test(os)) return "Docker Desktop";
    if (/rancher desktop/i.test(os)) return "Rancher Desktop";
  } catch {
    // Fall back to the runtime family name.
  }
  return runtimeProductName(runtime);
}

/** Plain-language refusal when the runtime VM is smaller than a Local VM can use. */
export function localVmHostCapacityError(
  host: { cpus?: number; memoryBytes?: number },
  runtimeLabel: string,
): string | null {
  const cpus = host.cpus ?? 0;
  const gib = host.memoryBytes && host.memoryBytes > 0 ? host.memoryBytes / 1024 ** 3 : 0;
  if (cpus > 0 && cpus < MIN_CONTAINER_CPUS) {
    const cpusText = Number.isInteger(cpus) ? String(Math.floor(cpus)) : cpus.toFixed(2);
    return `${runtimeLabel} has ${cpusText} CPUs; the Local VM needs at least ${MIN_CONTAINER_CPUS}. Raise it in ${runtimeLabel} Settings → System, then try again.`;
  }
  if (gib > 0 && gib < MIN_CONTAINER_MEMORY_GIB) {
    const gibText = gib < 10 ? gib.toFixed(1).replace(/\.0$/, "") : String(Math.floor(gib));
    return `${runtimeLabel} has about ${gibText} GiB of memory; the Local VM needs at least ${MIN_CONTAINER_MEMORY_GIB} GiB. Raise it in ${runtimeLabel} Settings → System, then try again.`;
  }
  return null;
}

/** Ask the runtime how much it has.  Best effort: a runtime that will not say
 * leaves the configured ceiling in place. */
export async function resolveContainerLimits(
  runtime: Runtime,
  runner: CommandRunner,
  configured: Partial<ContainerLimits> = {},
): Promise<ContainerLimits> {
  if (runtime === "container") return clampContainerLimits(configured);
  const host = await readRuntimeHost(runtime, runner);
  return adaptContainerLimits(host, configured);
}

export interface LocalVmTarget {
  /** Stable, non-secret identity used for leases and caches. */
  key: string;
  containerName: string;
  workspaceDir: string;
  /** The historical shared target keeps 6080 for compatibility. Per-bot
   * targets let the runtime allocate a distinct ephemeral loopback port. */
  viewerPort: number | null;
  label: string;
  /** Per-bot desktop inside a shared container.
   *
   * Absent means the single `:1` desktop the container's supervisor started —
   * the historical behaviour, and what per-bot mode and the human noVNC
   * preview still use.  Present means this bot owns its own X display, Cua
   * socket and screenshot path inside the same container, which is what lets N
   * bots share one container.  Deliberately separate from `key`: `key`
   * identifies the CONTAINER (lifecycle and idle teardown must keep seeing one
   * desktop), while the session identifies the bot's desktop within it. */
  session?: {
    display: string;
    socket: string;
    session: string;
    screenshotPath: string;
  };
  /** Lease lane key, when the target's desktop belongs to one bot inside a
   * shared container.  Absent means the lane IS `key`. */
  laneKey?: string;
}

export const SHARED_LOCAL_VM_TARGET: LocalVmTarget = {
  key: "shared",
  containerName: CONTAINER,
  workspaceDir: VM_WORKSPACE_DIR,
  viewerPort: HOST_VIEWER_PORT,
  label: "shared",
};

/** Every Local VM target a workspace could have created, given the bots it
 * has.  The `shared` / `per-bot` mode decides which target a bot's turn
 * ADDRESSES, so a mode switch has to reckon with both sets at once: whatever
 * the outgoing mode left running is otherwise stranded — still holding its
 * ports, memory and durable workspace — with nothing left in the app that can
 * name it, and a lease held on any of them is a live turn clicking inside a
 * desktop the switch is about to remove.  Deduplicated by key, because a bot
 * can map onto the shared target. */
export function localVmModeSwitchTargets(botIds: readonly string[]): LocalVmTarget[] {
  const all = [SHARED_LOCAL_VM_TARGET, ...botIds.map((botId) => perBotLocalVmTarget(botId))];
  return all.filter((target, i) => all.findIndex((other) => other.key === target.key) === i);
}

/** Derive filesystem/container identities from a digest, never from a bot's
 * display name or caller-controlled path fragment. */
export function perBotLocalVmTarget(botId: string): LocalVmTarget {
  const digest = createHash("sha256").update(botId).digest("hex");
  const short = digest.slice(0, 16);
  return {
    key: `bot:${digest}`,
    containerName: `${CONTAINER}-${short}`,
    workspaceDir: join(VM_WORKSPACE_ROOT, "homes", short),
    viewerPort: null,
    label: digest,
  };
}

/** Where this target's workspace lived before the move out of the openable
 *  tree.  `shared` predates per-bot VMs and is the one that exists on disk for
 *  an install that has been running; a per-bot target's short hash is the last
 *  path segment, so its pre-move directory is recoverable from the target
 *  itself rather than from any caller. */
export function legacyVmWorkspaceDir(target: LocalVmTarget): string {
  return target.key === SHARED_LOCAL_VM_TARGET.key
    ? LEGACY_VM_WORKSPACE_DIR
    : join(LEGACY_VM_HOMES_DIR, basename(target.workspaceDir));
}

/** Both paths a target's workspace may legitimately be at: the current one and
 *  its pre-move location.  The mount check has to accept the second, or a
 *  Local VM that is still running from before the move reads as "unsafe
 *  workspace" in the panel until the user removes and recreates it. */
export function workspaceSources(target: LocalVmTarget): string[] {
  const sources = [target.workspaceDir, legacyVmWorkspaceDir(target)];
  return sources.filter((value, i) => sources.indexOf(value) === i);
}

const LINUX_WHEELS = {
  x86_64: {
    url: "https://files.pythonhosted.org/packages/fa/d7/a43008a328a40c85e7bc706fc20235b9abedc75e28b413817655153157ff/cua_driver-0.20.0-py3-none-manylinux_2_31_x86_64.whl",
    sha256: "f60c35696a37f37ac954935e478ae4754f220856d022036625c9400d72185961",
  },
  aarch64: {
    url: "https://files.pythonhosted.org/packages/94/9d/1c1838b69067e83266c3d2aae02d74eef353a43dc8644884ccf03fe7f933/cua_driver-0.20.0-py3-none-manylinux_2_31_aarch64.whl",
    sha256: "48833bc5e4c60e701fc9eefb57dbac36ec77ef3990f816fbbe85b4e954af2c77",
  },
} as const;

/** Reproducible, multi-architecture derivative of CUA's sandbox desktop.
 * Both Linux wheels are exact-version and SHA-256 verified. Supervisor owns
 * the daemon so it starts, restarts, and stops with the desktop container.
 *
 * The first RUN also rejects a defective base image before anything uses it:
 * some published ARM64 layers of upstream bases have shipped zero-byte
 * OpenSSL libraries, which surfaces later as a baffling "curl: error while
 * loading shared libraries … file too short" that reads as a network fault.
 * The gate names the actual problem at the step that can act on it. */
export function managedImageDockerfile(): string {
  return `# syntax=docker/dockerfile:1
FROM ${BASE_IMAGE}
USER root
RUN set -eux; \\
    arch="$(uname -m)"; \\
    case "$arch" in \\
      x86_64) wheel_url='${LINUX_WHEELS.x86_64.url}'; wheel_sha='${LINUX_WHEELS.x86_64.sha256}'; wheel_path='/tmp/cua_driver-${CUA_DRIVER_VERSION}-py3-none-manylinux_2_31_x86_64.whl'; lib_triplet='x86_64-linux-gnu' ;; \\
      aarch64|arm64) wheel_url='${LINUX_WHEELS.aarch64.url}'; wheel_sha='${LINUX_WHEELS.aarch64.sha256}'; wheel_path='/tmp/cua_driver-${CUA_DRIVER_VERSION}-py3-none-manylinux_2_31_aarch64.whl'; lib_triplet='aarch64-linux-gnu' ;; \\
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \\
    esac; \\
    for ssl_lib in "/lib/$lib_triplet/libssl.so.3" "/lib/$lib_triplet/libcrypto.so.3"; do \\
      if [ -e "$ssl_lib" ] && [ ! -s "$ssl_lib" ]; then \\
        echo "pinned base image is defective on $arch: $ssl_lib is zero bytes, so curl cannot start — re-pull or replace the base image instead of debugging the wheel download" >&2; \\
        exit 1; \\
      fi; \\
    done; \\
    curl -fsSL "$wheel_url" -o "$wheel_path"; \\
    echo "$wheel_sha  $wheel_path" | sha256sum -c -; \\
    /opt/venv/bin/python -m pip install --no-cache-dir --force-reinstall --no-deps "$wheel_path"; \\
    rm -f "$wheel_path"; \\
    driver_bin="$(find /opt/venv/lib -path '*/cua_driver/bin/cua-driver' -type f -print -quit)"; \\
    test -n "$driver_bin"; \\
    install -D -m 0755 "$driver_bin" ${CUA_EXECUTABLE}; \\
    ln -sf ${CUA_EXECUTABLE} /usr/local/bin/cua-driver; \\
    ln -sf ${CUA_EXECUTABLE} /opt/venv/bin/cua-driver; \\
    install -d -o cua -g cua -m 0700 ${VM_WORKSPACE_GUEST}; \\
    test "$(${CUA_EXECUTABLE} --version)" = "cua-driver ${CUA_DRIVER_VERSION}"
RUN printf '%s\\n' \\
      '#!/bin/sh' \\
      'set -eu' \\
      'workspace=${VM_WORKSPACE_GUEST}' \\
      'profiles="$workspace/.browser-profiles"' \\
      'mkdir -p "$profiles/google-chrome" "$profiles/chromium" "$HOME/.config"' \\
      'if ! chmod 0700 "$workspace" "$profiles" "$profiles/google-chrome" "$profiles/chromium" 2>/dev/null; then' \\
      '  for directory in "$workspace" "$profiles" "$profiles/google-chrome" "$profiles/chromium"; do' \\
      '    test -r "$directory" && test -w "$directory" && test -x "$directory"' \\
      '  done' \\
      'fi' \\
      'migrate_profile() {' \\
      '  name="$1"' \\
      '  source="$HOME/.config/$name"' \\
      '  target="$profiles/$name"' \\
      '  if [ -d "$source" ] && [ ! -L "$source" ] && [ -z "$(find "$target" -mindepth 1 -print -quit)" ]; then' \\
      '    cp -a "$source"/. "$target"/' \\
      '  fi' \\
      '  rm -rf "$source"' \\
      '  ln -s "$target" "$source"' \\
      '}' \\
      'migrate_profile google-chrome' \\
      'migrate_profile chromium' \\
      'find "$profiles" \\( -name SingletonLock -o -name SingletonSocket -o -name SingletonCookie -o -name .parentlock \\) -delete' \\
      > /usr/local/bin/prepare-botfleet-workspace.sh \\
    && chmod 0755 /usr/local/bin/prepare-botfleet-workspace.sh
RUN printf '%s\\n' \\
      '#!/bin/sh' \\
      '/usr/local/bin/prepare-botfleet-workspace.sh' \\
      'attempt=0' \\
      'until DISPLAY=:1 xset q >/dev/null 2>&1; do' \\
      '  attempt=$((attempt + 1))' \\
      '  if [ "$attempt" -ge 45 ]; then echo "X display :1 did not become ready within 45 seconds" >&2; exit 1; fi' \\
      '  sleep 1' \\
      'done' \\
      'exec env CUA_DRIVER_INSTALL_CHANNEL=python_package CUA_DRIVER_RS_TELEMETRY_ENABLED=0 ${CUA_EXECUTABLE} serve --socket ${CUA_SOCKET} --permission-mode standard' \\
      > /usr/local/bin/start-botfleet-cua-driver.sh \\
    && chmod 0755 /usr/local/bin/start-botfleet-cua-driver.sh
RUN printf '%s\\n' \\
      '' \\
      '[program:botfleet-cua-driver]' \\
      'command=/usr/local/bin/start-botfleet-cua-driver.sh' \\
      'user=cua' \\
      'environment=HOME="/home/cua",USER="cua",DISPLAY=":1"' \\
      'autorestart=true' \\
      'startsecs=2' \\
      'stdout_logfile=/var/log/supervisor/cua-driver.log' \\
      'stderr_logfile=/var/log/supervisor/cua-driver.error.log' \\
      'priority=30' \\
      >> /etc/supervisor/supervisord.conf
${renderDockerfileCliInstallRun("local-vm")}
${renderDockerfileVerifyArtifacts("local-vm")}
LABEL ${MANAGED_LABEL}="1" \\
      ${DRIVER_LABEL}="${CUA_DRIVER_VERSION}" \\
      ${BASE_IMAGE_LABEL}="${BASE_IMAGE_DIGEST}" \\
      ${IMAGE_LAYER_LABEL}="${IMAGE_LAYER_VERSION}"
`;
}

/** Scrub `NAME=value` secrets from command output and error text.  `docker
 * run … -e VNC_PW=<password>` failures embed the whole command line in the
 * error message, and that message is returned to the UI. */
export function redactSecrets(text: string): string {
  return text.replace(
    /\b([A-Z][A-Z0-9_]*(?:PW|PASSWORD|PASSWD|SECRET|TOKEN|KEY))=("[^"]*"|'[^']*'|[^\s]+)/g,
    "$1=<redacted>",
  );
}

function redactCommandError(error: unknown): unknown {
  if (!(error instanceof Error)) return error;
  const scrubbed = error as Error & { cmd?: string; stdout?: unknown; stderr?: unknown };
  scrubbed.message = redactSecrets(scrubbed.message);
  if (typeof scrubbed.cmd === "string") scrubbed.cmd = redactSecrets(scrubbed.cmd);
  if (typeof scrubbed.stdout === "string") scrubbed.stdout = redactSecrets(scrubbed.stdout);
  if (typeof scrubbed.stderr === "string") scrubbed.stderr = redactSecrets(scrubbed.stderr);
  if (typeof scrubbed.stack === "string") scrubbed.stack = redactSecrets(scrubbed.stack);
  return scrubbed;
}

async function sh(
  cmd: string,
  args: string[],
  timeout = 8000,
  options?: CommandRunOptions,
): Promise<{ stdout: string }> {
  // The one door every default-runner call walks through (`defaultCommandRunner`
  // is this function).  Kept inline, not wrapped: callers compare
  // `runner === sh` to recognise the real runner.
  const command = resolveRuntimeCommand(cmd);
  try {
    const pending = run(command, args, {
      timeout,
      encoding: "utf8",
      maxBuffer: 16 * 1024 * 1024,
      env: { ...process.env, PATH: augmentedPath(), ...options?.env },
    });
    if (options?.input !== undefined) {
      // A command that exits before it reads stdin closes the pipe on us; that
      // is the command's failure to report, not an unhandled stream error.
      pending.child.stdin?.on("error", () => undefined);
      pending.child.stdin?.end(options.input);
    }
    const { stdout } = await pending;
    return { stdout };
  } catch (error) {
    throw redactCommandError(error);
  }
}

async function installed(
  cmd: string,
  runner: CommandRunner,
  platform: NodeJS.Platform,
): Promise<boolean> {
  try {
    await runner(platform === "win32" ? "where.exe" : "/usr/bin/which", [cmd], 4000);
    return true;
  } catch {
    return false;
  }
}

export interface ContainerRuntimeStatus {
  runtime: Runtime | null;
  available: Runtime[];
  daemonUp: boolean;
  /** Set (to true) only when the runtime is installed but its health probe ran
   * out of time on every attempt, so nobody knows whether the daemon is up.
   * Absent otherwise, so a healthy or plainly-stopped runtime keeps its old
   * shape.  Distinct from `daemonUp: false` on its own, which means the daemon
   * answered "not running". */
  daemonSlow?: true;
  /** Set only when the kill switch (container-runtime-guard.ts) removed every
   * runtime: the operator-facing reason no runtime is reported. */
  disabled?: string;
}

/** Budget for one health probe of the daemon (`docker info` and friends).
 *
 *  Ten seconds was too tight on a Mac whose load average sat in the hundreds:
 *  OrbStack was up the whole time and `docker info` took 1.2 s from a shell,
 *  yet the probe timed out and the Local VM card told the owner to start a
 *  runtime that was running.  Two attempts of this length keep the worst case
 *  around 24 s.  A healthy daemon answers the first attempt, so the common case
 *  costs exactly one call, as before. */
export const RUNTIME_PROBE_TIMEOUT_MS = 12_000;
export const RUNTIME_PROBE_ATTEMPTS = 2;

type DaemonProbe = "up" | "down" | "slow";

function daemonProbeArgs(candidate: Runtime): string[] {
  return candidate === "container"
    ? ["system", "status"]
    : candidate === "podman"
      ? ["info", "--format", "json"]
      : ["info", "--format", "{{.ServerVersion}}"];
}

/** Is the runtime's daemon answering?  Only a probe that RAN OUT OF TIME is
 *  asked again, and then once: a fast "Cannot connect to the Docker daemon" is
 *  an answer (the daemon is down, and asking again changes nothing), while a
 *  timeout says nothing about the daemon and often succeeds on a second look.
 *  Two timeouts are reported as "slow", never as "down". */
async function probeDaemon(candidate: Runtime, runner: CommandRunner): Promise<DaemonProbe> {
  for (let attempt = 1; attempt <= RUNTIME_PROBE_ATTEMPTS; attempt += 1) {
    try {
      await runner(candidate, daemonProbeArgs(candidate), RUNTIME_PROBE_TIMEOUT_MS);
      return "up";
    } catch (error) {
      if (!(error instanceof Error) || !isTransientProbeFailure(error)) return "down";
    }
  }
  return "slow";
}

/** Inspect only the host runtime. Unlike a full Local VM status check, this
 * never opens a container, calls CUA, or reads a desktop screenshot. */
export async function containerRuntimeStatus(
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
): Promise<ContainerRuntimeStatus> {
  // Podman is the supported Windows VM lane and owns the pinned managed image.
  // Docker may also be installed and healthy on the same host, so the generic
  // Docker-first order would silently select an empty, unrelated image store.
  const candidates: Runtime[] = platform === "win32"
    ? ["podman", "docker"]
    : RUNTIMES.filter((runtime) => runtime !== "container" || platform === "darwin");
  // Kill switch: with it on, the real runner may run only fixture runtimes, so
  // presence is "is there a fixture file", never a PATH lookup that could find
  // the machine's real docker.  An injected runner is a test double and is left
  // alone.
  const guarded = runner === sh && containerRuntimeDisabled();
  const present = guarded
    ? candidates.map((runtime) => fixtureRuntimeCommand(runtime) !== null)
    : await Promise.all(candidates.map((runtime) => installed(runtime, runner, platform)));
  if (guarded && !present.includes(true)) {
    return { runtime: null, available: [], daemonUp: false, disabled: CONTAINER_RUNTIME_DISABLED_MESSAGE };
  }
  const available = candidates.filter((_, index) => present[index]);
  const verdicts = await Promise.all(available.map((candidate) => probeDaemon(candidate, runner)));
  const healthyIndex = verdicts.indexOf("up");
  // With nothing healthy, a runtime that timed out is the one to name: it may
  // be perfectly fine, whereas the first-listed one that refused is stopped.
  const slowIndex = healthyIndex >= 0 ? -1 : verdicts.indexOf("slow");
  const pickedIndex = healthyIndex >= 0 ? healthyIndex : slowIndex >= 0 ? slowIndex : 0;
  const status: ContainerRuntimeStatus = {
    runtime: available[pickedIndex] ?? null,
    available,
    daemonUp: healthyIndex >= 0,
  };
  // Set only when true, so a healthy or plainly-stopped runtime keeps its shape.
  if (slowIndex >= 0) status.daemonSlow = true;
  return status;
}

export interface ContainerComputerStatus {
  platform: NodeJS.Platform;
  runtime: Runtime | null;
  available: Runtime[];
  daemonUp: boolean;
  /** The runtime is installed but its health probe timed out twice, so whether
   * the daemon is up is unknown right now.  Never "start the runtime": the
   * daemon is probably fine and merely slow (a loaded host), and the next poll
   * re-checks.  Only ever true alongside `daemonUp: false`. */
  daemonSlow: boolean;
  image: boolean;
  imageMatches: boolean;
  managed: boolean;
  container: "running" | "created" | "stopped" | "missing";
  network: "loopback" | "unsafe" | "unknown";
  security: "hardened" | "unsafe" | "unknown";
  persistence: "durable" | "unsafe" | "unknown";
  desktopReady: boolean;
  desktop_error: string | null;
  /** One desktop check timed out, so the desktop's state is unknown right
   * now.  Never a "failed to start": the container is known to be running, and
   * the next poll re-checks. */
  desktopUnreachable: boolean;
  create_supported: boolean;
  ready: boolean;
  problem: string | null;
  image_ref: string;
  image_id: string | null;
  running_vm?: RunningLocalVm;
  base_image_ref: string;
  driver_version: string;
  container_name: string;
  target_key: string;
  workspace_path: string;
  workspace_guest_path: string;
  viewer_port: number | null;
  viewer_url: string;
}

function emptyStatus(platform: NodeJS.Platform, target: LocalVmTarget): ContainerComputerStatus {
  return {
    platform,
    runtime: null,
    available: [],
    daemonUp: false,
    daemonSlow: false,
    image: false,
    imageMatches: false,
    managed: false,
    container: "missing",
    network: "unknown",
    security: "unknown",
    persistence: "unknown",
    desktopReady: false,
    desktop_error: null,
    desktopUnreachable: false,
    create_supported: true,
    ready: false,
    problem: "Install a supported container runtime first",
    image_ref: IMAGE,
    image_id: null,
    base_image_ref: BASE_IMAGE,
    driver_version: CUA_DRIVER_VERSION,
    container_name: target.containerName,
    target_key: target.key,
    workspace_path: target.workspaceDir,
    workspace_guest_path: VM_WORKSPACE_GUEST,
    viewer_port: target.viewerPort,
    viewer_url: target.viewerPort ? `http://127.0.0.1:${target.viewerPort}/vnc.html` : "",
  };
}

function statusProblem(status: ContainerComputerStatus): string | null {
  if (!status.runtime) return "Install a supported container runtime first";
  if (!status.daemonUp) return status.daemonSlow ? daemonSlowProblem(status.runtime) : `Start ${status.runtime} first`;
  if (!status.image) return `Prepare the CUA desktop image with Driver ${CUA_DRIVER_VERSION}`;
  if (status.container === "missing" && !status.create_supported) {
    return "Per-bot Local VMs require Docker or Podman because Apple container requires a fixed host port";
  }
  if (status.container === "missing") return "Create the Local VM";
  if (!status.imageMatches) return "The existing Local VM uses an older desktop or CUA Driver; recreate it";
  if (!status.managed) return "The existing container was not created by BotFleet; recreate it";
  if (status.network === "unsafe") return "The existing Local VM exposes its viewer publicly; recreate it";
  if (status.security === "unsafe") return "The existing Local VM is missing safety limits; recreate it";
  if (status.persistence === "unsafe") return "The existing Local VM is missing its durable workspace; recreate it";
  if (status.container === "created") return "Start the newly created Local VM";
  if (status.container === "stopped") return "This desktop image cannot safely resume; recreate the Local VM";
  if (status.desktopUnreachable) return "Couldn't reach the Local VM desktop just now; retrying";
  if (status.desktop_error) return `The Local VM desktop failed to start: ${status.desktop_error}`;
  if (!status.desktopReady) return "The Local VM started, but CUA Driver is not ready yet";
  return null;
}

/** Shared with the BYO-VPS backend (vps-computer.ts): both containers are
 * built from the same pinned derivative, so image compatibility is one rule. */
export function imageLabelsMatch(labels: Record<string, string> | undefined): boolean {
  const layer = labels?.[IMAGE_LAYER_LABEL];
  const layerMatches = layer === IMAGE_LAYER_VERSION || layer === `v${IMAGE_LAYER_VERSION}`;
  return (
    labels?.[MANAGED_LABEL] === "1" &&
    labels?.[DRIVER_LABEL] === CUA_DRIVER_VERSION &&
    labels?.[BASE_IMAGE_LABEL] === BASE_IMAGE_DIGEST &&
    layerMatches
  );
}

function containerLabelsMatch(
  labels: Record<string, string> | undefined,
  target: LocalVmTarget,
): boolean {
  return (
    imageLabelsMatch(labels) &&
    labels?.[WORKSPACE_LABEL] === "1" &&
    (target.key === SHARED_LOCAL_VM_TARGET.key
      ? labels?.[TARGET_LABEL] === undefined || labels?.[TARGET_LABEL] === target.label
      : labels?.[TARGET_LABEL] === target.label)
  );
}

function normalizeImageId(id: string | undefined): string | null {
  return id?.trim().replace(/^sha256:/, "") || null;
}

function inspectedImage(stdout: string): {
  labels: Record<string, string> | undefined;
  id: string | null;
} {
  const parsed = JSON.parse(stdout) as Array<{
    Id?: string;
    id?: string;
    Config?: { Labels?: Record<string, string> };
    config?: { Labels?: Record<string, string>; labels?: Record<string, string> };
    configuration?: { labels?: Record<string, string>; descriptor?: { digest?: string } };
  }>;
  const image = parsed[0];
  return {
    labels:
      image?.Config?.Labels ?? image?.config?.Labels ?? image?.config?.labels ?? image?.configuration?.labels,
    id: normalizeImageId(image?.Id ?? image?.id ?? image?.configuration?.descriptor?.digest),
  };
}

function viewerPassword(env: string[] | Record<string, string> | undefined): string | null {
  if (Array.isArray(env)) {
    return env.find((entry) => entry.startsWith("VNC_PW="))?.slice("VNC_PW=".length) || null;
  }
  return env?.VNC_PW || null;
}

function viewerUrl(password: string | null, port: number | null): string {
  if (!port) return "";
  const base = `http://127.0.0.1:${port}/vnc.html`;
  if (!password) return base;
  const fragment = new URLSearchParams({ autoconnect: "true", resize: "scale", password });
  return `${base}#${fragment.toString()}`;
}

/** The one authoritative `exec … cua-driver` argv. Shared with the BYO-VPS
 * backend and both MCP bridge entry points so the identity, env, and
 * telemetry knobs can never drift between the Local VM and a VPS container. */
export function cuaExecArgs(
  args: string[],
  options: { container?: string; interactive?: boolean; display?: string; command?: string } = {},
): string[] {
  return [
    "exec",
    ...(options.interactive ? ["-i"] : []),
    "-u",
    "cua",
    "-e",
    "HOME=/home/cua",
    "-e",
    `DISPLAY=${options.display ?? DISPLAY}`,
    "-e",
    "CUA_DRIVER_INSTALL_CHANNEL=python_package",
    "-e",
    "CUA_DRIVER_RS_TELEMETRY_ENABLED=0",
    options.container ?? CONTAINER,
    // Defaults to the driver binary; a caller that needs to run something else
    // inside the same exec (the per-bot session ensure runs a shell script)
    // passes it here rather than rebuilding the argv.
    options.command ?? CUA_EXECUTABLE,
    ...args,
  ];
}

/** PATH entries that must resolve to the root-owned driver binary.  Fresh
 * images get them from the Dockerfile; containers built before that change
 * never will, and bumping IMAGE_LAYER_VERSION to force it would replace
 * every running container under the bots using it. */
export const CUA_PATH_SHIMS = ["/usr/local/bin/cua-driver", "/opt/venv/bin/cua-driver"] as const;

/** Idempotent shell that (re)creates the PATH shims.  A no-op when the driver
 * binary is absent or a shim already points at it. */
export function healCuaShimsScript(): string {
  const links = CUA_PATH_SHIMS.map(
    (shim) =>
      `[ -d "$(dirname ${shim})" ] && [ "$(readlink ${shim} 2>/dev/null)" != "${CUA_EXECUTABLE}" ] && ln -sf ${CUA_EXECUTABLE} ${shim}`,
  );
  return [`[ -x ${CUA_EXECUTABLE} ] || exit 0`, ...links.map((link) => `${link} || true`), "exit 0"].join("; ");
}

/** `exec` argv (as root) that heals the shims inside one container. */
export function healCuaShimsExecArgs(container: string): string[] {
  return ["exec", "-u", "root", container, "sh", "-c", healCuaShimsScript()];
}

const shimHealedAt = new Map<string, number>();
const SHIM_HEAL_TTL_MS = 10 * 60_000;

/** True at most once per `ttlMs` for a key.  Healing is best-effort and must
 * not add a root exec (an SSH round trip on a VPS) to every bot turn. */
export function shouldHealCuaShims(key: string, now = Date.now(), ttlMs = SHIM_HEAL_TTL_MS): boolean {
  const last = shimHealedAt.get(key);
  if (last !== undefined && now - last < ttlMs) return false;
  shimHealedAt.set(key, now);
  return true;
}

export function resetCuaShimHealGate(): void {
  shimHealedAt.clear();
}

/**
 * A read-only snapshot of the things every target shares: which container
 * runtime is usable, and whether the prepared image is there.
 *
 * Probing a list of N targets used to cost N runtime probes and N image
 * probes, because each target repeated the same work.  One context, built
 * once for the whole list, turns that into one of each.
 */
export interface ContainerProbeContext {
  runtimeStatus: ContainerRuntimeStatus;
  /** `present` means the prepared image is there AND still carries the pinned
   * labels, which is what `ContainerComputerStatus.image` reports. */
  image: { present: boolean; image_id: string | null };
}

/** Is the prepared BotFleet derivative image there, and does it still match
 *  the pinned labels?  Read-only: it inspects the image store and changes
 *  nothing. */
async function probePreparedImage(
  runner: CommandRunner,
  runtime: Runtime,
): Promise<{ present: boolean; image_id: string | null }> {
  try {
    const { stdout } = await runner(runtime, ["image", "inspect", IMAGE]);
    const image = inspectedImage(stdout);
    return { present: imageLabelsMatch(image.labels), image_id: image.id };
  } catch {
    // The prepared BotFleet derivative has not been built yet.
    return { present: false, image_id: null };
  }
}

/** Build the shared probe context.  Read-only: it inspects, it never changes.
 *
 *  The image is only inspected when a runtime is actually usable, because a
 *  stopped or missing runtime cannot answer an image inspect either. */
export async function containerProbeContext(
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
): Promise<ContainerProbeContext> {
  const runtimeStatus = await containerRuntimeStatus(runner, platform);
  const image = runtimeStatus.runtime && runtimeStatus.daemonUp
    ? await probePreparedImage(runner, runtimeStatus.runtime)
    : { present: false, image_id: null };
  return { runtimeStatus, image };
}

export async function containerComputerStatus(
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
  context?: ContainerProbeContext,
): Promise<ContainerComputerStatus> {
  const status = emptyStatus(platform, target);
  const runtimeStatus = context ? context.runtimeStatus : await containerRuntimeStatus(runner, platform);
  status.available = runtimeStatus.available;
  status.runtime = runtimeStatus.runtime;
  status.daemonUp = runtimeStatus.daemonUp;
  status.daemonSlow = runtimeStatus.daemonSlow === true;
  if (runtimeStatus.disabled) {
    status.problem = runtimeStatus.disabled;
    return status;
  }
  status.create_supported = target.key === SHARED_LOCAL_VM_TARGET.key || status.runtime !== "container";
  if (!status.runtime || !status.daemonUp) {
    status.problem = statusProblem(status);
    return status;
  }

  // The container inspect is reused for the detail read below, so a target
  // costs one inspect instead of two.  A legacy name that had to be renamed
  // is the one case where the first inspect is stale.
  let inspectedContainer: string | null = null;
  try {
    inspectedContainer = (await runner(status.runtime, ["inspect", target.containerName])).stdout;
  } catch {
    for (const prefix of LEGACY_CONTAINER_PREFIXES) {
      const legacy =
        target.containerName === CONTAINER
          ? prefix
          : target.containerName.replace(CONTAINER, prefix);
      try {
        await runner(status.runtime, ["inspect", legacy]);
        await runner(status.runtime, ["rename", legacy, target.containerName]);
        inspectedContainer = null;
        break;
      } catch {
        /* predecessor missing, or rename lost the race — try the next name */
      }
    }
  }

  const image = context
    ? context.image
    : await probePreparedImage(runner, status.runtime);
  status.image = image.present;
  status.image_id = image.image_id;

  try {
    // The container inspect from above is reused here, so a target costs one
    // inspect instead of two.  It is only re-read when the first inspect did
    // not produce output to reuse.
    const stdout = inspectedContainer ?? (await runner(status.runtime, ["inspect", target.containerName])).stdout;
    if (status.runtime === "container") {
      const inspected = JSON.parse(stdout) as Array<{
        configuration?: {
          image?: string | { reference?: string; descriptor?: { digest?: string } };
          imageReference?: string;
          resources?: { cpus?: number; memoryInBytes?: number };
          publishedPorts?: Array<{ hostAddress?: string; hostPort?: number; containerPort?: number }>;
          environment?: string[] | Record<string, string>;
          labels?: Record<string, string>;
          mounts?: Array<{ source?: string; destination?: string; options?: string[] }>;
        };
        status?: { state?: string };
      }>;
      const detail = inspected[0];
      status.container = detail?.status?.state === "running" ? "running" : "stopped";
      status.network = applePortsAreLocal(detail?.configuration?.publishedPorts) ? "loopback" : "unsafe";
      status.viewer_port = appleViewerPort(detail?.configuration?.publishedPorts, target.viewerPort);
      const appleImage =
        typeof detail?.configuration?.image === "string"
          ? detail.configuration.image
          : detail?.configuration?.image?.reference ?? detail?.configuration?.imageReference;
      const appleImageId =
        typeof detail?.configuration?.image === "object"
          ? normalizeImageId(detail.configuration.image.descriptor?.digest)
          : null;
      if (status.container === "running") status.running_vm = runningLocalVm(undefined, appleImageId ?? undefined);
      status.imageMatches =
        appleImage === IMAGE && status.image_id !== null && appleImageId === status.image_id;
      status.managed = containerLabelsMatch(detail?.configuration?.labels, target);
      status.persistence = appleWorkspaceMountIsSafe(detail?.configuration?.mounts, platform, workspaceSources(target))
        ? "durable"
        : "unsafe";
      const resources = detail?.configuration?.resources;
      const declared = limitsFromLabels(detail?.configuration?.labels);
      status.security =
        (resources?.memoryInBytes ?? 0) >= declared.memoryGib * 1024 ** 3 && resources?.cpus === declared.cpus
          ? "hardened"
          : "unsafe";
      status.viewer_url = viewerUrl(viewerPassword(detail?.configuration?.environment), status.viewer_port);
    } else {
      const inspected = JSON.parse(stdout) as Array<{
        Config?: { Image?: string; Hostname?: string; Labels?: Record<string, string>; Env?: string[] };
        HostConfig?: DockerHardeningConfig & {
          PortBindings?: Record<string, Array<{ HostIp?: string; HostPort?: string }> | null>;
        };
        NetworkSettings?: {
          Ports?: Record<string, Array<{ HostIp?: string; HostPort?: string }> | null>;
        };
        Mounts?: Array<{
          Type?: string;
          Source?: string;
          Destination?: string;
          RW?: boolean;
        }>;
        EffectiveCaps?: string[];
        BoundingCaps?: string[];
        State?: { Running?: boolean; Status?: string };
        Image?: string;
      }>;
      const detail = inspected[0];
      status.container = detail?.State?.Running
        ? "running"
        : detail?.State?.Status === "created" ? "created" : "stopped";
      if (status.container === "running") status.running_vm = runningLocalVm(detail?.Config?.Hostname, detail?.Image);
      status.network = dockerPortsAreLocal(detail?.HostConfig?.PortBindings) ? "loopback" : "unsafe";
      status.viewer_port = dockerViewerPort(detail?.NetworkSettings?.Ports, target.viewerPort);
      status.imageMatches =
        detail?.Config?.Image === IMAGE &&
        imageLabelsMatch(detail?.Config?.Labels) &&
        status.image_id !== null &&
        normalizeImageId(detail?.Image) === status.image_id;
      status.managed = containerLabelsMatch(detail?.Config?.Labels, target);
      status.persistence = dockerWorkspaceMountIsSafe(
        detail?.Mounts,
        platform,
        workspaceSources(target),
        status.runtime,
      ) ? "durable" : "unsafe";
      status.security = (
        status.runtime === "podman"
          ? podmanSecurityIsHardened(
              detail?.HostConfig,
              detail?.EffectiveCaps,
              detail?.BoundingCaps,
              declaredHardening(detail?.Config?.Labels),
            )
          : dockerSecurityIsHardened(detail?.HostConfig, declaredHardening(detail?.Config?.Labels))
      ) ? "hardened" : "unsafe";
      status.viewer_url = viewerUrl(viewerPassword(detail?.Config?.Env), status.viewer_port);
    }
  } catch {
    // No container with this name.
  }

  const canProbe =
    status.container === "running" &&
    status.imageMatches &&
    status.managed &&
    status.network === "loopback" &&
    status.security === "hardened" &&
    status.persistence === "durable";
  if (canProbe) {
    try {
      const expected = `cua-driver ${CUA_DRIVER_VERSION}`;
      const version = await runner(status.runtime, cuaExecArgs(["--version"], { container: target.containerName }), 8000);
      if (version.stdout.trim() !== expected) {
        throw new Error(`expected ${expected}, found "${problemText(version.stdout, 60) || "none"}"`);
      }
      await runner(status.runtime, cuaExecArgs(["status", "--socket", CUA_SOCKET], { container: target.containerName }), 8000);
      const health = await runner(
        status.runtime,
        cuaExecArgs(["call", "health_report", "{}", "--socket", CUA_SOCKET], { container: target.containerName }),
        15_000,
      );
      const report = JSON.parse(health.stdout) as { schema_version?: string; overall?: string; checks?: unknown[] };
      if (
        report.schema_version !== "1" ||
        !Array.isArray(report.checks) ||
        (report.overall !== "ok" && report.overall !== "degraded")
      ) {
        throw new Error(`CUA health report is ${report.overall ?? "invalid"}`);
      }
      const readinessShot = "/tmp/botfleet-readiness.png";
      await runner(
        status.runtime,
        cuaExecArgs([
          "call",
          "get_desktop_state",
          "{}",
          "--socket",
          CUA_SOCKET,
          "--screenshot-out-file",
          readinessShot,
        ], { container: target.containerName }),
        20_000,
      );
      const captured = await runner(
        status.runtime,
        ["exec", target.containerName, "base64", "-w0", readinessShot],
        20_000,
      );
      if (!wholeScreenshot(Buffer.from(captured.stdout.trim(), "base64")).ok) {
        throw new Error("CUA Driver returned an incomplete readiness screenshot");
      }
      status.desktopReady = true;
    } catch (error) {
      // A real startup failure should be actionable in the panel instead of
      // looking like an endless readiness wait, so the supervisor's error log
      // is read for the reason.  It is judged, not pasted: a healthy Driver
      // writes its update notice and WARN lines to that same file, and a probe
      // that merely timed out says nothing about the desktop (see
      // desktop-probe.ts).
      let supervisorLog: string | null = null;
      try {
        const errorLog = await runner(
          status.runtime,
          ["exec", target.containerName, "tail", "-n", "12", "/var/log/supervisor/cua-driver.error.log"],
          4000,
        );
        supervisorLog = errorLog.stdout;
      } catch {
        // The log may not exist during the first seconds of container boot.
      }
      const verdict = judgeDesktopProbeFailure(error instanceof Error ? error : new Error(String(error)), supervisorLog);
      status.desktop_error = verdict.desktopError;
      status.desktopUnreachable = verdict.unreachable;
    }
  }

  status.problem = statusProblem(status);
  // Strip terminal colour codes from whatever reached the problem text.
  if (status.problem) status.problem = problemText(status.problem, 600);
  status.ready = status.problem === null;
  return status;
}

function loopback(address: string | undefined): boolean {
  return address === "127.0.0.1" || address === "::1" || address === "[::1]";
}

function dockerPortsAreLocal(
  bindings: Record<string, Array<{ HostIp?: string; HostPort?: string }> | null> | undefined,
): boolean {
  const viewer = bindings?.[`${INTERNAL_VIEWER_PORT}/tcp`] ?? [];
  const published = Object.values(bindings ?? {}).flatMap((entries) => entries ?? []);
  return viewer.length > 0 && published.length === viewer.length && published.every((entry) => loopback(entry.HostIp));
}

function dockerViewerPort(
  bindings: Record<string, Array<{ HostIp?: string; HostPort?: string }> | null> | undefined,
  fallback: number | null,
): number | null {
  const raw = bindings?.[`${INTERNAL_VIEWER_PORT}/tcp`]?.find((entry) => loopback(entry.HostIp))?.HostPort;
  const parsed = raw ? Number(raw) : NaN;
  return Number.isInteger(parsed) && parsed > 0 && parsed <= 65_535 ? parsed : fallback;
}

function applePortsAreLocal(
  bindings: Array<{ hostAddress?: string; hostPort?: number; containerPort?: number }> | undefined,
): boolean {
  return Boolean(
    bindings?.length === 1 &&
      bindings[0]?.containerPort === INTERNAL_VIEWER_PORT &&
      loopback(bindings[0]?.hostAddress),
  );
}

function appleViewerPort(
  bindings: Array<{ hostAddress?: string; hostPort?: number; containerPort?: number }> | undefined,
  fallback: number | null,
): number | null {
  const raw = bindings?.find(
    (binding) => binding.containerPort === INTERNAL_VIEWER_PORT && loopback(binding.hostAddress),
  )?.hostPort;
  return Number.isInteger(raw) && Number(raw) > 0 && Number(raw) <= 65_535 ? Number(raw) : fallback;
}

function sameWorkspaceSource(
  source: string | undefined,
  platform: NodeJS.Platform,
  expectedWorkspace: string,
): boolean {
  if (!source) return false;
  const actual = resolve(source);
  const expected = resolve(expectedWorkspace);
  return platform === "win32" ? actual.toLowerCase() === expected.toLowerCase() : actual === expected;
}

/** Podman Machine exposes a Windows bind source through its WSL mount path.
 * Accept only the exact drive/path translation; no parent or prefix match. */
function samePodmanWindowsWorkspaceSource(source: string | undefined, expectedWorkspace: string): boolean {
  if (!source) return false;
  const match = expectedWorkspace.match(/^([A-Za-z]):[\\/](.+)$/);
  if (!match) return false;
  const expected = `/mnt/${match[1].toLowerCase()}/${match[2].replaceAll("\\", "/")}`;
  const actual = source.replaceAll("\\", "/");
  return actual.toLowerCase() === expected.toLowerCase();
}

export type { HostCliCredentialCandidate } from "./vm-cli-credentials.ts";
export {
  allowedCliGuestDestinations as ALLOWED_CLI_GUEST_DESTINATIONS,
  cliCredentialCandidates as CLI_CREDENTIAL_CANDIDATES,
  hostCliCredentialMounts,
};

function dockerWorkspaceMountIsSafe(
  mounts:
    | Array<{ Type?: string; Source?: string; Destination?: string; RW?: boolean }>
    | undefined,
  platform: NodeJS.Platform,
  expectedWorkspace: string | readonly string[],
  runtime: Runtime = "docker",
): boolean {
  if (!mounts || mounts.length === 0) return false;
  // Both the current path and the pre-move one count: a Local VM started
  // before the workspace moved out of the openable tree is still correctly
  // bound, it is just bound to where it was created.
  const expected = Array.isArray(expectedWorkspace) ? expectedWorkspace : [expectedWorkspace];
  const workspaceMount = mounts.find((m) => m.Destination === VM_WORKSPACE_GUEST);
  if (!workspaceMount || workspaceMount.Type !== "bind" || workspaceMount.RW === false) return false;

  const sourceMatches =
    expected.some((candidate) => sameWorkspaceSource(workspaceMount.Source, platform, candidate)) ||
    (runtime === "podman" && platform === "win32" && expected.some((candidate) => samePodmanWindowsWorkspaceSource(workspaceMount.Source, candidate)));
  if (!sourceMatches) return false;

  for (const mount of mounts) {
    if (mount === workspaceMount) continue;
    if (mount.Type !== "bind" || mount.RW !== false) return false;
    if (!mount.Destination || !allowedCliGuestDestinations().has(mount.Destination)) return false;
  }
  return true;
}

function appleWorkspaceMountIsSafe(
  mounts: Array<{ source?: string; destination?: string; options?: string[] }> | undefined,
  platform: NodeJS.Platform,
  expectedWorkspace: string | readonly string[],
): boolean {
  if (!mounts || mounts.length === 0) return false;
  const expected = Array.isArray(expectedWorkspace) ? expectedWorkspace : [expectedWorkspace];
  const workspaceMount = mounts.find((m) => m.destination === VM_WORKSPACE_GUEST);
  if (!workspaceMount) return false;
  const wsOptions = workspaceMount.options ?? [];
  if (wsOptions.some((option) => option === "ro" || option === "readonly")) return false;
  if (!expected.some((candidate) => sameWorkspaceSource(workspaceMount.source, platform, candidate))) return false;

  for (const mount of mounts) {
    if (mount === workspaceMount) continue;
    const options = mount.options ?? [];
    const isReadOnly = options.some((opt) => opt === "ro" || opt === "readonly");
    if (!isReadOnly) return false;
    if (!mount.destination || !allowedCliGuestDestinations().has(mount.destination)) return false;
  }
  return true;
}

/** The Docker/Podman HostConfig surface the hardening check reads. */
export interface DockerHardeningConfig {
  Memory?: number;
  MemorySwap?: number;
  NanoCpus?: number;
  PidsLimit?: number | null;
  CapDrop?: string[] | null;
  CapAdd?: string[] | null;
  Privileged?: boolean;
  PidMode?: string;
  IpcMode?: string;
  UTSMode?: string;
  ShmSize?: number;
  Devices?: unknown[] | null;
  DeviceRequests?: unknown[] | null;
  SecurityOpt?: string[] | null;
  UsernsMode?: string;
  CgroupnsMode?: string;
  OomKillDisable?: boolean | null;
  AutoRemove?: boolean;
  RestartPolicy?: { Name?: string; MaximumRetryCount?: number };
}

/** One hardening contract for both managed containers (Local VM here, the
 * BYO-VPS backend in vps-computer.ts): exact resource limits, no privilege,
 * no host namespaces or devices, no disabled security profiles.
 *
 * Two knobs the callers legitimately disagree on. The restart policy: the VPS
 * container must survive a reboot nobody is watching ("unless-stopped"),
 * while the Local VM must NOT auto-resume — its desktop leaves a stale X lock
 * on stop, so a restarted container is a broken one. And the resource budget:
 * the Local VM is the only desktop on the person's own workstation, whereas a
 * VPS hosts one desktop PER BOT on a single shared machine, so it is sized as
 * a fraction of that host.
 *
 * The limits are still compared exactly, not as a floor. That is the point:
 * a container built with different limits than the caller now asks for is a
 * container the caller no longer controls, so it is reported unsafe and
 * replaced rather than quietly accepted. Callers pass the caps they used to
 * create it; the defaults are the Local VM's. */
export function dockerSecurityIsHardened(
  config: DockerHardeningConfig | undefined,
  options: {
    restartPolicy?: "no" | "unless-stopped";
    memoryBytes?: number;
    nanoCpus?: number;
  } = {},
): boolean {
  if (!config) return false;
  const capDrop = (config.CapDrop ?? []).map((cap) => cap.toLowerCase());
  const capAdd = (config.CapAdd ?? [])
    .map((cap) => cap.toLowerCase().replace(/^cap_/, ""))
    .sort();
  const unsafeSecurityOption = (config.SecurityOpt ?? []).some((option) => /(?:^|=)(?:unconfined|disable)$/i.test(option));
  const restartPolicy = config.RestartPolicy?.Name;
  const restartPolicyOk =
    options.restartPolicy === "unless-stopped"
      ? restartPolicy === "unless-stopped"
      : restartPolicy === undefined || restartPolicy === "" || restartPolicy === "no";
  const memoryBytes = options.memoryBytes ?? MEMORY_BYTES;
  const nanoCpus = options.nanoCpus ?? NANO_CPUS;
  return (
    config.Memory === memoryBytes &&
    (config.MemorySwap ?? 0) === memoryBytes &&
    (config.NanoCpus ?? 0) === nanoCpus &&
    config.PidsLimit === PIDS_LIMIT &&
    capDrop.includes("all") &&
    capAdd.join(",") === "setgid,setuid" &&
    config.Privileged === false &&
    !config.PidMode &&
    config.IpcMode === "private" &&
    !config.UTSMode &&
    config.ShmSize === SHM_BYTES &&
    (!config.Devices || config.Devices.length === 0) &&
    (!config.DeviceRequests || config.DeviceRequests.length === 0) &&
    !unsafeSecurityOption &&
    !config.UsernsMode &&
    config.CgroupnsMode === "private" &&
    config.OomKillDisable !== true &&
    config.AutoRemove !== true &&
    restartPolicyOk
  );
}

/** Podman normalizes HostConfig capability and namespace fields when it
 * serializes inspect output. Validate its authoritative effective/bounding
 * sets, then normalize only those known representation differences through
 * the unchanged Docker hardening contract. */
export function podmanSecurityIsHardened(
  config: DockerHardeningConfig | undefined,
  effectiveCaps: string[] | undefined,
  boundingCaps: string[] | undefined,
  options: { memoryBytes?: number; nanoCpus?: number } = {},
): boolean {
  if (!config) return false;
  const normalizeCaps = (caps: string[] | undefined) => (caps ?? [])
    .map((cap) => cap.toLowerCase().replace(/^cap_/, ""))
    .sort();
  const exactCaps = "setgid,setuid";
  if (normalizeCaps(effectiveCaps).join(",") !== exactCaps) return false;
  if (normalizeCaps(boundingCaps).join(",") !== exactCaps) return false;
  return dockerSecurityIsHardened({
    ...config,
    CapDrop: ["all"],
    CapAdd: effectiveCaps,
    PidMode: config.PidMode === "private" ? "" : config.PidMode,
    UTSMode: config.UTSMode === "private" ? "" : config.UTSMode,
    CgroupnsMode: config.CgroupnsMode || "private",
  }, options);
}

/** The exact caps a container declared at creation (see `limitsFromLabels`),
 * as the byte and nano-CPU figures the runtime reports back. */
export function declaredHardening(labels: Record<string, string> | undefined | null): {
  memoryBytes: number;
  nanoCpus: number;
} {
  const declared = limitsFromLabels(labels);
  // Match what `adaptContainerLimits` can emit (down to 1 CPU / 1 GiB on small
  // runtimes).  Absent or invalid labels still use the historical 4 / 8 cap.
  const usable =
    declared.cpus >= 1 && declared.memoryGib >= 1 ? declared : LEGACY_UNLABELED_CONTAINER_LIMITS;
  return { memoryBytes: usable.memoryGib * 1024 ** 3, nanoCpus: usable.cpus * 1_000_000_000 };
}

/** Where the well-known host names point inside a managed container.
 *
 *  A documentation-only address (TEST-NET-3, RFC 5737) that no daemon routes
 *  anywhere, so resolving a host name yields nothing to connect to. */
export const HOST_GATEWAY_BLACKHOLE = "203.0.113.1";
const HOST_GATEWAY_NAMES = ["host.docker.internal", "host.containers.internal"] as const;

/** The host-gateway flags for one runtime, and what each one actually buys.
 *
 *  The container needs outbound internet — it browses, installs, and fetches
 *  pages — so `--network none` is never the answer here.  What the runtimes
 *  offer instead is a partial one, and the differences between them are real:
 *
 *  - podman: rootless Podman puts the container behind slirp4netns, whose
 *    `allow_host_loopback` already defaults to false, so a service bound to
 *    the host's 127.0.0.1 is unreachable from inside.  On macOS and Windows
 *    that is the only supported Podman setup (`podman machine`), so the mode
 *    is stated rather than inherited from a default a future runtime version
 *    is free to change.  On Linux the mode is left alone, because rootful
 *    Podman has no slirp4netns and forcing it would stop the VM starting.
 *  - docker / colima: the bridge gateway cannot be removed by a run flag at
 *    all, and Colima runs Docker's engine, so both get the same treatment.
 *    Naming the bridge stops a daemon default from quietly choosing something
 *    else, and the two host names are pinned at a blackhole so the first
 *    thing a container tries does not work.  Reaching the host by its gateway
 *    IP still works on these runtimes; that needs a host firewall rule, which
 *    is a machine-level change outside this repository.
 *  - container: Apple's `container` CLI cannot be verified from this tree, so
 *    it gets no flag it might reject.  It is also the runtime that places
 *    every container in its own lightweight VM, which is the strongest of the
 *    three boundaries already. */
export function containerNetworkArgs(runtime: Runtime, platform: NodeJS.Platform = process.platform): string[] {
  if (runtime === "container") return [];
  const args: string[] = [];
  if (runtime === "podman") {
    if (platform !== "linux") args.push("--network", "slirp4netns:allow_host_loopback=false");
  } else {
    args.push("--network", "bridge");
  }
  for (const host of HOST_GATEWAY_NAMES) args.push("--add-host", `${host}:${HOST_GATEWAY_BLACKHOLE}`);
  return args;
}

/** Common host CLI credential mounts passed read-only into the guest.
 *
 * When enabled, mounts ~/.infisical, ~/.config/infisical, ~/.ssh, ~/.gitconfig,
 * ~/.config/gh, ~/.aws, ~/.config/gcloud, ~/.docker/config.json, ~/.npmrc, etc.
 * into the guest /home/cua directory, so terminal commands run inside the
 * Local VM container inherit the user's CLI authentication. */

export function containerRunArgs(
  runtime: Runtime,
  password = "CHANGE_ME",
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
  platform: NodeJS.Platform = process.platform,
  options?: {
    shareCliCredentials?: boolean;
    shareGpgPrivateKeys?: boolean;
    homeDir?: string;
    limits?: ContainerLimits;
    materializeCredentials?: boolean;
  },
): string[] {
  const limits = clampContainerLimits(options?.limits ?? DEFAULT_CONTAINER_LIMITS);
  const memoryArg = `${limits.memoryGib}g`;
  const cpusArg = String(limits.cpus);
  if (runtime === "container" && target.key !== SHARED_LOCAL_VM_TARGET.key) {
    throw new Error("Per-bot Local VMs require Docker or Podman because Apple container requires a fixed host port");
  }
  const common = ["run", "-d", "--name", target.containerName];
  common.push(
    "--label",
    `${MANAGED_LABEL}=1`,
    "--label",
    `${DRIVER_LABEL}=${CUA_DRIVER_VERSION}`,
    "--label",
    `${BASE_IMAGE_LABEL}=${BASE_IMAGE_DIGEST}`,
    "--label",
    `${IMAGE_LAYER_LABEL}=${IMAGE_LAYER_VERSION}`,
    "--label",
    `${WORKSPACE_LABEL}=1`,
    "--label",
    `${TARGET_LABEL}=${target.label}`,
    "--label",
    `${LIMITS_LABEL}=${limitsLabelValue(limits)}`,
  );
  if (runtime === "container") {
    // Apple container already places each Linux container in a lightweight VM.
    common.push(
      "--memory",
      memoryArg,
      "--cpus",
      cpusArg,
      "--cap-drop",
      "ALL",
      "--cap-add",
      "SETUID",
      "--cap-add",
      "SETGID",
      "--shm-size",
      "512m",
    );
  } else {
    common.push(
      "--hostname",
      target.containerName,
      "--memory",
      memoryArg,
      "--memory-swap",
      memoryArg,
      "--cpus",
      cpusArg,
      "--pids-limit",
      String(PIDS_LIMIT),
      // Pinned explicitly rather than trusting daemon defaults: the shared
      // hardening check requires private IPC and cgroup namespaces, and a
      // daemon configured with host-mode defaults would otherwise create a
      // container its own acceptance check then rejects.
      "--ipc",
      "private",
      "--cgroupns",
      "private",
      "--cap-drop",
      "ALL",
      "--cap-add",
      "SETUID",
      "--cap-add",
      "SETGID",
      "--shm-size",
      "512m",
    );
  }
  common.push(...containerNetworkArgs(runtime, platform));
  if (options?.shareCliCredentials) {
    common.push(
      ...hostCliCredentialMounts(platform, options?.homeDir ?? homedir(), {
        shareGpgPrivateKeys: options?.shareGpgPrivateKeys,
        materializeCredentials: options?.materializeCredentials,
      }),
    );
    // The gh mount is read-only and, on macOS, holds no token (it lives in the
    // Keychain).  These point gh at a writable directory the token sync logs
    // into, and git's github.com helper at gh.  All non-secret.
    for (const entry of localVmGhContainerEnv()) common.push("-e", entry);
  }
  common.push(
    "--mount",
    runtime === "podman"
      ? `type=bind,source=${target.workspaceDir},target=${VM_WORKSPACE_GUEST},relabel=private,U=true`
      : `type=bind,source=${target.workspaceDir},target=${VM_WORKSPACE_GUEST}`,
    "-e",
    `VNC_PW=${password}`,
    "-p",
    target.viewerPort
      ? `127.0.0.1:${target.viewerPort}:${INTERNAL_VIEWER_PORT}`
      : `127.0.0.1::${INTERNAL_VIEWER_PORT}`,
    IMAGE,
  );
  return common;
}

/** Move a pre-move workspace to the new root, once, in place.
 *
 *  `rename` is the whole migration: the files and their inodes move, so a
 *  workspace a container is already bound to keeps its contents, and the run
 *  path that calls this only fires when no container exists for the target —
 *  `containerComputerAction` refuses `run` unless that container is missing.
 *  Nothing is copied and nothing is deleted, so there is no window in which a
 *  workspace exists in two places or in neither.
 *
 *  A rename that cannot happen is reported rather than swallowed: binding the
 *  new empty directory over a workspace that is still at the old path would
 *  present the user with an empty VM and hide their files.  Both directories
 *  are siblings under the same parent, so the realistic failures are a
 *  permissions problem and a bind mount the platform refuses to rename. */
export async function migrateVmWorkspace(
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
  paths: { from?: string; to?: string } = {},
): Promise<string | null> {
  const from = paths.from ?? legacyVmWorkspaceDir(target);
  const to = paths.to ?? target.workspaceDir;
  if (from === to) return null;
  if (!(await stat(from).catch(() => null))?.isDirectory()) return null;
  if (await stat(to).catch(() => null)) return null;
  await mkdir(dirname(to), { recursive: true, mode: 0o700 });
  try {
    await rename(from, to);
  } catch (error) {
    throw new Error(
      `the Local VM workspace at ${from} could not be moved to ${to} — ` +
        `move it by hand, or remove the Local VM and create it again: ${error instanceof Error ? error.message : String(error)}`,
    );
  }
  return from;
}

export async function ensureVmWorkspace(platform: NodeJS.Platform, target: LocalVmTarget): Promise<void> {
  await migrateVmWorkspace(target);
  await mkdir(target.workspaceDir, { recursive: true, mode: 0o700 });
  if (platform !== "win32") await chmod(target.workspaceDir, 0o700);
  // On Linux the container desktop runs as `cua` (UID 1000) without userns
  // remapping, so when the harness runs as another UID (for example UID 1001)
  // the 0700 host directory would otherwise deny `/home/cua/workspace`.
  if (platform === "linux" && process.getuid?.() !== 1000) {
    await run("setfacl", ["-m", "u:1000:rwx,d:u:1000:rwx", target.workspaceDir]).catch(() => undefined);
  }
}

/** Provision the shared desktop without starting it.  This is for a deliberate
 * offline recovery: it uses the ordinary run contract, but Docker's `create`
 * leaves the desktop off and never removes an existing container or image. */
export async function createStoppedSharedLocalVm(
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
): Promise<void> {
  if (loadConfig().localVm?.mode === "per-bot") {
    throw Object.assign(new Error("Shared Local VM is disabled in per-bot Computer mode"), { status: 409 });
  }
  const { stdout } = await runner("docker", ["image", "inspect", "--format", "{{json .Config.Labels}}", IMAGE]);
  const labels = z.record(z.string(), z.string()).safeParse(JSON.parse(stdout));
  if (!labels.success || !imageLabelsMatch(labels.data)) {
    throw Object.assign(new Error("The prepared BotFleet desktop image is missing or incompatible"), { status: 409 });
  }
  const host = await readRuntimeHost("docker", runner);
  const runtimeLabel = await resolveRuntimeHostLabel("docker", runner);
  const capacityError = localVmHostCapacityError(host, runtimeLabel);
  if (capacityError) throw Object.assign(new Error(capacityError), { status: 409 });
  const limits = await resolveContainerLimits("docker", runner, configuredContainerLimits());
  await ensureVmWorkspace(platform, SHARED_LOCAL_VM_TARGET);
  const target = SHARED_LOCAL_VM_TARGET.viewerPort && !(await loopbackPortFree(SHARED_LOCAL_VM_TARGET.viewerPort))
    ? { ...SHARED_LOCAL_VM_TARGET, viewerPort: null }
    : SHARED_LOCAL_VM_TARGET;
  const runArgs = containerRunArgs(
    "docker", randomBytes(6).toString("base64url"), target, platform,
    {
      shareCliCredentials: shareCliCredentialsConfigured(),
      shareGpgPrivateKeys: shareGpgPrivateKeysConfigured(),
      materializeCredentials: false,
      limits,
    },
  );
  try {
    await runner("docker", ["create", ...runArgs.slice(2)], 2 * 60_000);
  } catch {
    // Docker errors may echo argv, including the private viewer password.
    throw new Error("Docker could not create the stopped Local VM; check the local daemon and available resources");
  }
  forgetLocalVmGhToken(SHARED_LOCAL_VM_TARGET.containerName);
}

/** How long an image build may run.  The CLI layer downloads and installs
 * dozens of tools, so a cold build takes well over the 10 minutes the VPS path
 * used to allow: it measured 21 to 22 minutes on a loaded arm64 Mac.  Shared
 * with the VPS backend so the two cannot drift apart again. */
export const MANAGED_IMAGE_BUILD_TIMEOUT_MS = 45 * 60_000;

async function prepareManagedImage(runtime: Runtime, runner: CommandRunner): Promise<void> {
  await runner(runtime, ["pull", BASE_IMAGE], 10 * 60_000);
  const context = await mkdtemp(join(tmpdir(), "botfleet-cua-image-"));
  try {
    await writeFile(join(context, "Dockerfile"), managedImageDockerfile(), { mode: 0o600 });
    await runner(runtime, ["build", "-t", IMAGE, context], MANAGED_IMAGE_BUILD_TIMEOUT_MS);
  } finally {
    await rm(context, { recursive: true, force: true });
  }
}

/** True when nothing is listening on this loopback port right now. */
export function loopbackPortFree(port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const server = createServer();
    server.once("error", () => resolve(false));
    server.listen({ port, host: "127.0.0.1", exclusive: true }, () => {
      server.close(() => resolve(true));
    });
  });
}

function configuredContainerLimits(): Partial<ContainerLimits> {
  try {
    const localVm = loadConfig()?.localVm;
    return { cpus: localVm?.cpus, memoryGib: localVm?.memoryGib };
  } catch {
    return {};
  }
}

/** Whether the workspace opted into mounting the host's CLI credentials
 * read-only.  Best-effort: an unreadable config means "no". */
function shareCliCredentialsConfigured(): boolean {
  try {
    return Boolean(loadConfig()?.localVm?.shareCliCredentials);
  } catch {
    return false;
  }
}

function shareGpgPrivateKeysConfigured(): boolean {
  try {
    return Boolean(loadConfig()?.localVm?.shareGpgPrivateKeys);
  } catch {
    return false;
  }
}

export async function waitForDesktopReady(
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
  options: DesktopReadyWaitOptions = {},
): Promise<ContainerComputerStatus> {
  const timeoutMs = options.timeoutMs ?? (runner === sh ? DESKTOP_READY_WAIT_MS : 0);
  const pollIntervalMs = Math.max(0, options.pollIntervalMs ?? DESKTOP_READY_POLL_MS);
  const sleep = options.sleep ?? ((ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms)));
  const deadline = Date.now() + Math.max(0, timeoutMs);
  for (;;) {
    const status = await containerComputerStatus(runner, platform, target);
    if (status.ready || status.container !== "running" || Date.now() >= deadline) {
      return status;
    }
    if (pollIntervalMs > 0) await sleep(Math.min(pollIntervalMs, Math.max(0, deadline - Date.now())));
  }
}

export async function containerComputerAction(
  action: LifecycleAction,
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
  waitOptions?: DesktopReadyWaitOptions,
): Promise<ContainerComputerStatus> {
  if (runner === sh && platform === process.platform) screenshotStatusCache.delete(target.key);
  const before = await containerComputerStatus(runner, platform, target);
  const runtime = before.runtime;
  if (!runtime) throw Object.assign(new Error(before.problem ?? "No container runtime is installed"), { status: 409 });
  if (!before.daemonUp) throw Object.assign(new Error(before.problem ?? `${runtime} is not running`), { status: 409 });

  if (action === "run" && before.container !== "missing") {
    throw Object.assign(new Error("A Local VM already exists; remove it before creating a replacement"), { status: 409 });
  }
  if ((action === "run" || action === "restart") && !before.image) {
    throw Object.assign(new Error("Prepare the CUA desktop image before creating the Local VM"), { status: 409 });
  }
  if ((action === "run" || action === "restart") && !before.create_supported) {
    throw Object.assign(new Error(before.problem ?? "This runtime cannot create a per-bot Local VM"), { status: 409 });
  }
  if (action === "start") {
    if (before.container !== "created" || !before.imageMatches || !before.managed ||
        before.network !== "loopback" || before.security !== "hardened" || before.persistence !== "durable") {
      throw Object.assign(new Error("This desktop image cannot safely resume; recreate the Local VM in Computer settings"), {
        status: 409,
      });
    }
  }
  if (action === "stop" && before.container !== "running") {
    throw Object.assign(new Error("The Local VM is not running"), { status: 409 });
  }
  if (action === "remove" && before.container === "missing") return before;

  if (action === "pull") {
    await prepareManagedImage(runtime, runner);
  } else {
    const createsNewContainer = action === "run" || action === "restart";
    const shareCliCredentials = shareCliCredentialsConfigured();
    const shareGpgPrivateKeys = shareGpgPrivateKeysConfigured();
    let limits: ContainerLimits | undefined;
    if (createsNewContainer) {
      const host = await readRuntimeHost(runtime, runner);
      const runtimeLabel = await resolveRuntimeHostLabel(runtime, runner);
      const capacityError = localVmHostCapacityError(host, runtimeLabel);
      if (capacityError) {
        throw Object.assign(new Error(capacityError), { status: 409 });
      }
      limits = await resolveContainerLimits(runtime, runner, configuredContainerLimits());
    }
    if (action === "restart" && before.container !== "missing") {
      await runner(runtime, ["rm", runtime === "container" ? "--force" : "-f", target.containerName], 2 * 60_000);
      forgetLocalVmGhToken(target.containerName);
    }
    if (createsNewContainer) await ensureVmWorkspace(platform, target);
    // The historical shared target asks for host port 6080.  A second OS user
    // on the same Mac (or anything else already on 6080) must not make the
    // Local VM fail to start, so a busy port falls back to an ephemeral
    // loopback one — status reads the port the runtime really bound.  Apple
    // `container` cannot publish an ephemeral port, so it keeps the fixed one.
    const runTarget =
      createsNewContainer && runtime !== "container" && target.viewerPort && !(await loopbackPortFree(target.viewerPort))
        ? { ...target, viewerPort: null }
        : target;
    const args =
      createsNewContainer
        ? containerRunArgs(runtime, randomBytes(6).toString("base64url"), runTarget, platform, {
            shareCliCredentials,
            shareGpgPrivateKeys,
            limits,
          })
        : action === "remove"
          ? ["rm", runtime === "container" ? "--force" : "-f", target.containerName]
          : [action, target.containerName];
    await runner(runtime, args, 2 * 60_000);
    if (createsNewContainer || action === "stop" || action === "remove") {
      // Whatever login the old container held is gone with it; a remembered
      // token hash would make the next sync skip the one login a new
      // container needs.
      forgetLocalVmGhToken(target.containerName);
    }
    if (createsNewContainer && shareCliCredentials && !(runner === sh && containerRuntimeDisabled())) {
      // Right after create, so a human opening the viewer finds gh signed in
      // before any bot turn.  Best-effort: the sync never throws, and the wake
      // path runs inside a bot's turn, so a slow login finishes behind it.  Not
      // under the container-runtime kill switch: the real runner refuses docker.
      await syncLocalVmGhTokenWithin({ runtime, containerName: target.containerName, runner }, CREATE_GH_SYNC_MAX_WAIT_MS);
    }
  }
  if (action === "run" || action === "start" || action === "restart") {
    return waitForDesktopReady(runner, platform, target, waitOptions);
  }
  return containerComputerStatus(runner, platform, target);
}

/** Bring the Local VM's gh login in line with the host's, when the existing
 *  "Share Host CLI Credentials" option is on.  Called for each Local VM turn
 *  once the container is ready, so a host re-login reaches the VM without a
 *  recreate.  Never throws, and touches the container only when the host token
 *  changed (see `syncLocalVmGhToken`).
 *
 *  In shared mode every bot's desktop runs as the same cua user in one
 *  container, so one login covers all of them; a per-bot container is its own
 *  cache entry and gets its own login.
 *
 *  `maxWaitMs` bounds how long a caller waits.  A login that is slower than
 *  that (GitHub unreachable, a loaded host) keeps running and is recorded when
 *  it finishes; the caller just stops waiting for it and gets "pending", so a
 *  nice-to-have credential sync cannot hold up a bot's turn. */
export async function refreshLocalVmGhCredentials(
  runtime: Runtime,
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
  runner: CommandRunner = sh,
  options: { maxWaitMs?: number } = {},
): Promise<GhSyncOutcome | "disabled" | "pending"> {
  if (!shareCliCredentialsConfigured()) return "disabled";
  // The container-runtime kill switch (#948) makes the real runner refuse every
  // docker exec, so there is nothing to deliver a token to: skip before reading
  // the host token at all.  An injected runner is a test double and is left alone.
  if (runner === sh && containerRuntimeDisabled()) return "runtime-disabled";
  const deps = { runtime, containerName: target.containerName, runner };
  return options.maxWaitMs === undefined ? syncLocalVmGhToken(deps) : syncLocalVmGhTokenWithin(deps, options.maxWaitMs);
}

/** Recreate a stopped Local VM container (the auto-wake), or fail truthfully.
 *
 * Removal is destructive before recreation is constructive, so this runs
 * only when `run` has everything it needs — image, runtime, daemon, and
 * create support — and a partial failure reports what actually happened:
 * after a successful remove the container is GONE, and the pre-wake
 * "stopped" snapshot would misreport that as the current state. Returns
 * the freshest status, so the caller's readiness check never judges a
 * stale snapshot. A non-stopped or unsupported status passes through
 * untouched. */
/** The default Local VM command runner.
 *
 * Exported so a caller that already depends on this module (and only this
 * module) can run an argv without `index.ts` having to reach for
 * `node:child_process` itself, and without `local-vm-shared-session.ts`
 * having to import back into here. */
export const defaultCommandRunner: CommandRunner = sh;

export async function wakeContainerComputer(
  status: ContainerComputerStatus,
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
  waitOptions?: DesktopReadyWaitOptions,
): Promise<ContainerComputerStatus> {
  const canWake =
    Boolean(status.image && status.runtime && status.daemonUp && status.create_supported) &&
    (status.container === "created" || status.container === "stopped" || status.container === "missing");
  if (!canWake) {
    return status;
  }
  try {
    if (status.container === "created") {
      return await containerComputerAction("start", runner, platform, target, waitOptions);
    }
    if (status.container === "stopped") {
      await containerComputerAction("remove", runner, platform, target, waitOptions);
    }
    return await containerComputerAction("run", runner, platform, target, waitOptions);
  } catch (error) {
    let fresh = status;
    try {
      fresh = await containerComputerStatus(runner, platform, target);
    } catch {
      // Keep the last known status; the wake error is the truth either way.
    }
    if (fresh.container === "running") return fresh;
    throw new Error(
      `the Local VM could not be started: ${error instanceof Error ? error.message : String(error)}`,
    );
  }
}

/** Cheap capacity probe used by the per-bot pool. It deliberately checks an
 * exact derived container name rather than parsing a broad daemon listing. */
export async function containerComputerExists(
  runtime: Runtime,
  target: LocalVmTarget,
  runner: CommandRunner = sh,
): Promise<boolean> {
  try {
    await runner(runtime, ["inspect", target.containerName], 8_000);
    return true;
  } catch {
    return false;
  }
}

export type ScreenshotCheck = { ok: boolean; mime: "image/png" | "image/jpeg" };

/** Shared with the BYO-VPS backend: a truncated base64 transfer must never
 * become a "successful" preview frame on either transport. */
export function wholeScreenshot(bytes: Buffer): ScreenshotCheck {
  if (bytes.length < 512) return { ok: false, mime: "image/png" };
  const png = bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47;
  if (png) {
    return {
      ok: bytes.subarray(Math.max(0, bytes.length - 12)).includes(Buffer.from("IEND", "ascii")),
      mime: "image/png",
    };
  }
  const jpeg = bytes[0] === 0xff && bytes[1] === 0xd8;
  return {
    ok: jpeg && bytes.subarray(Math.max(0, bytes.length - 32)).includes(Buffer.from([0xff, 0xd9])),
    mime: "image/jpeg",
  };
}

export async function containerComputerScreenshot(
  runner: CommandRunner = sh,
  platform: NodeJS.Platform = process.platform,
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
): Promise<string> {
  const cacheable = runner === sh && platform === process.platform;
  const now = Date.now();
  const cached = screenshotStatusCache.get(target.key);
  const status =
    cacheable && cached && cached.expiresAt > now
      ? cached.status
      : await containerComputerStatus(runner, platform, target);
  if (!status.ready || !status.runtime) {
    if (cacheable) screenshotStatusCache.delete(target.key);
    throw Object.assign(new Error(status.problem ?? "The Local VM is not ready"), { status: 409 });
  }
  if (cacheable) screenshotStatusCache.set(target.key, { status, expiresAt: now + SCREENSHOT_STATUS_TTL_MS });
  try {
    const screenshot = target.session?.screenshotPath ?? "/tmp/botfleet-preview.png";
    await runner(
      status.runtime,
      cuaExecArgs([
        "call",
        "get_desktop_state",
        "{}",
        "--socket",
        target.session?.socket ?? CUA_SOCKET,
        "--screenshot-out-file",
        screenshot,
      ], { container: target.containerName, display: target.session?.display }),
      30_000,
    );
    const { stdout } = await runner(
      status.runtime,
      ["exec", target.containerName, "base64", "-w0", screenshot],
      30_000,
    );
    const data = stdout.trim();
    const checked = wholeScreenshot(Buffer.from(data, "base64"));
    if (!checked.ok) {
      throw Object.assign(new Error("CUA Driver returned an incomplete screenshot"), { status: 502 });
    }
    return `data:${checked.mime};base64,${data}`;
  } catch (error) {
    if (cacheable) screenshotStatusCache.delete(target.key);
    throw error;
  }
}

const screenshotStatusCache = new Map<
  string,
  { status: ContainerComputerStatus; expiresAt: number }
>();

const containerMcpPath = SPAWNED_PROXIES.containerMcp;

/** Spawn contract handed directly to agent runtimes. The tiny host wrapper
 * only preserves stdio through the container CLI; CUA Driver owns the MCP
 * protocol and every computer tool. */
type ContainerMcpLaunch = {
  command: string;
  args: string[];
  env: Record<string, string>;
};

export function containerComputerMcp(
  runtime: Runtime,
  control?: { url: string; token: string },
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
): ContainerMcpLaunch {
  return {
    command: process.execPath,
    // The socket is per-bot in shared mode: two bots sharing one container must
    // not end up driving the same desktop, so the bridge is told which socket
    // belongs to the bot that owns this turn.
    args: [containerMcpPath, runtime, target.containerName, target.session?.socket ?? CUA_SOCKET],
    // The control pair rides in env, not argv — argv is world-readable
    // through `ps` for the life of the bridge.
    env: {
      ELECTRON_RUN_AS_NODE: "1",
      ...(control ? { OMB_CONTROL_URL: control.url, OMB_CONTROL_TOKEN: control.token } : {}),
    },
  };
}

/** Display text a person may paste into a shell.  A word carrying whitespace
 * or a shell metacharacter (the git credential helper, `!gh auth git-credential`)
 * is quoted rather than left to be split or history-expanded.  A backslash or
 * `~` alone is left bare: those are ordinary in a Windows path, which has
 * always been printed as-is here.  POSIX shells get single quotes with the `'\\''`
 * escape; cmd.exe ignores single quotes, so win32 gets the double-quote form
 * with `""` doubling. */
export function shellWord(word: string, platform: NodeJS.Platform = process.platform): string {
  if (word === "") return platform === "win32" ? '""' : "''";
  // Bracket pairs glob in POSIX shells; cmd.exe additionally expands %VAR%
  // inside double quotes and treats ^ as its escape character.
  const trigger = platform === "win32"
    ? /[\s!"'`$&;|<>()*?{}#[\]^%]/
    : /[\s!"'`$&;|<>()*?{}#[\]]/;
  if (!trigger.test(word)) return word;
  // A trailing backslash run would escape the closing quote under the
  // Windows argv parser, so the run is doubled before the quote is added.
  return platform === "win32"
    ? `"${word.replace(/"/g, '""').replace(/(\\+)$/, "$1$1")}"`
    : `'${word.replace(/'/g, `'\\''`)}'`;
}

/** Commands shown as a transparent fallback. Normal setup builds the pinned
 * derivative through the API, so users do not need to author a Dockerfile. */
export function setupCommands(
  runtime: Runtime | null,
  platform: NodeJS.Platform = process.platform,
  target: LocalVmTarget = SHARED_LOCAL_VM_TARGET,
) {
  const install =
    platform === "darwin"
      ? "brew install podman; podman machine init; podman machine start"
      : platform === "win32"
        ? "winget install -e --id RedHat.Podman-Desktop"
        : null;
  const runtimeStart =
    runtime === "container"
      ? "container system start"
      : runtime === "podman" && platform !== "linux"
        ? "podman machine init; podman machine start"
        : runtime === "docker" && platform === "darwin"
          ? "colima start || open -a Docker"
          : runtime === "docker" && platform === "linux"
            ? "sudo systemctl start docker"
            : null;

  if (!runtime) {
    return {
      install,
      runtimeStart: null,
      pull: null,
      run: null,
      start: null,
      stop: null,
      remove: null,
      view: target.viewerPort ? `http://127.0.0.1:${target.viewerPort}/vnc.html` : "",
    };
  }
  const command = (args: string[]) => [runtime, ...args].map((arg) => shellWord(arg, platform)).join(" ");
  return {
    install,
    runtimeStart,
    // This is the inspectable base download. The normal Prepare button also
    // builds the checksum-pinned 0.20.0 derivative automatically.
    pull: command(["pull", BASE_IMAGE]),
    run:
      runtime === "container" && target.key !== SHARED_LOCAL_VM_TARGET.key
        ? null
        : command(
            containerRunArgs(runtime, "CHANGE_ME", target, platform, {
              shareCliCredentials: shareCliCredentialsConfigured(),
              shareGpgPrivateKeys: shareGpgPrivateKeysConfigured(),
              materializeCredentials: false,
            }),
          ),
    start: null,
    stop: command(["stop", target.containerName]),
    remove: command(["rm", runtime === "container" ? "--force" : "-f", target.containerName]),
    view: target.viewerPort ? `http://127.0.0.1:${target.viewerPort}/vnc.html` : "",
  };
}

/* ── Box gateway ───────────────────────────────────────────────────────────
 *
 * The account-wide Box API key used to be handed to the bot's own computer
 * proxy, through that process's environment and the 0600 `mcp.json` the CLI
 * reads.  A bot holding it could list every box in the account, run commands
 * on any of them, and delete any of them — not just the one box its turn had
 * mounted — and it only had to read a file another bot could also read.
 *
 * The key now stays in the harness.  Each mount gets a *grant*: a random
 * bearer that names one box id, and the proxy is pointed at the harness's own
 * loopback gateway instead of ascii.dev.  The gateway re-checks the box id in
 * the path against the grant before it calls the provider, so a proxy that
 * names a box it was not granted is refused here rather than by the provider
 * that would have honoured it.
 */

/** The loopback path the harness serves the gateway on.  Deliberately NOT
 *  under `/api/internal/`, whose routes are gated by the fleet-wide comms
 *  token: a per-mount grant has to be checked here, by this code, and not by
 *  a gate that every bot's proxy already passes. */
export { BOX_GATEWAY_PATH, BOX_GATEWAY_TTL_MS, MAX_BOX_GATEWAY_GRANTS, boxGatewayUrl, mintBoxGatewayGrant } from "./box-gateway-grant.ts";
/** The provider the gateway calls.  Read the harness-side override so a test
 *  rig and a self-hosted deployment address the same base as box.ts does. */
const BOX_GATEWAY_API = process.env.OMB_BOX_API || "https://ascii.dev/api/box/v1";

/** The identity a presented grant names.  How long it stays good for, and how
 *  the token is stored, live in `box-gateway-grant.ts` — a leaf module, so
 *  that `computer-grants.ts` can mint a grant by value without dragging this
 *  file (and `node:path` with it) into the renderer bundle. */
export interface BoxGatewayGrant {
  botId: string;
  boxId: string;
  expiresAt: number;
}

export function revokeBoxGatewayGrant(token: string): void {
  boxGatewayGrants.delete(token);
}

/** Test seam: forget every grant, so one test's mint cannot satisfy another. */
export function resetBoxGatewayGrants(): void {
  boxGatewayGrants.clear();
}

const LOOPBACK = new Set(["127.0.0.1", "::1", "::ffff:127.0.0.1"]);

/** Does this grant authenticate this box?  The box id in the path is checked
 *  here and nowhere else, so a proxy cannot widen its own reach by rewriting
 *  the URL it was configured with. */
export function authorizeBoxGateway(
  authorization: string | string[] | undefined,
  boxId: string,
  now = Date.now(),
): { ok: true; grant: BoxGatewayGrant } | { ok: false; status: 401 | 403; error: string } {
  const presented = Array.isArray(authorization) ? "" : String(authorization ?? "").replace(/^Bearer /, "");
  const grant = resolveBoxGatewayGrant(presented, now);
  if (!grant) return { ok: false, status: 401, error: "no live Box grant for this computer" };
  if (grant.boxId !== boxId) {
    return { ok: false, status: 403, error: "this Box grant does not cover that computer" };
  }
  return { ok: true, grant };
}

/** The Box operations a computer proxy is allowed to make, and the methods
 *  each one takes.  Anything not in this table is not proxied at all: the
 *  account key must never become a general-purpose pass-through.
 *
 *  `action` below is read out of the request path and is a general `string`, so
 *  this table genuinely needs an index signature rather than the narrow
 *  literal-keyed type `satisfies` would infer.  An unmapped action reads back
 *  `undefined`, which is exactly the refusal the handler returns.
 */
// oxlint-disable-next-line anti-slop/no-known-value-widening
const BOX_GATEWAY_ACTIONS: Record<string, "GET" | "POST"> = {
  "": "GET",
  commands: "POST",
  resume: "POST",
  files: "GET",
  artifacts: "GET",
};

export interface BoxGatewayRequest {
  method: string;
  /** Path and query, exactly as it arrived. */
  url: string;
  authorization?: string | string[];
  remoteAddress?: string;
  body?: string;
}

export interface BoxGatewayResponse {
  status: number;
  body: string;
}

const json = (status: number, error: string): BoxGatewayResponse => ({ status, body: JSON.stringify({ error }) });

/** Serve one Box call on behalf of a mount's proxy.
 *
 *  The account key is read from the harness config here and nowhere else, and
 *  it is never taken from the request: the child's `authorization` header is
 *  checked against the grant and then dropped. */
export async function handleBoxGatewayRequest(
  request: BoxGatewayRequest,
  // SAFETY: the default is the caller's "no harness config" case, and the
  // gateway reads `cfg.box.token` off it and nothing else — an empty AppConfig
  // yields the same "no account key configured" refusal a partial one would.
  deps: { cfg: AppConfig; fetchImpl?: typeof fetch; now?: number } = { cfg: {} as AppConfig },
): Promise<BoxGatewayResponse> {
  if (!LOOPBACK.has(request.remoteAddress ?? "")) {
    return json(403, "the Box gateway is loopback-only");
  }
  let parsed: URL;
  try {
    parsed = new URL(request.url, "http://127.0.0.1");
  } catch {
    return json(400, "malformed gateway URL");
  }
  if (!parsed.pathname.startsWith(`${BOX_GATEWAY_PATH}/boxes/`)) {
    return json(404, "unknown gateway route");
  }
  const rest = parsed.pathname.slice(`${BOX_GATEWAY_PATH}/boxes/`.length);
  if (rest.includes("/") && rest.split("/").length > 2) return json(404, "unknown gateway route");
  const [boxId = "", action = ""] = rest.split("/");
  // A box id is a provider identifier, never a path fragment.
  if (!/^[\w-]{1,64}$/.test(boxId)) return json(404, "unknown gateway route");
  const allowedMethod = BOX_GATEWAY_ACTIONS[action];
  if (!allowedMethod || request.method.toUpperCase() !== allowedMethod) {
    return json(405, "that Box operation is not proxied");
  }
  const auth = authorizeBoxGateway(request.authorization, boxId, deps.now ?? Date.now());
  if (!auth.ok) return json(auth.status, auth.error);

  const init: RequestInit = {
    method: allowedMethod,
    headers: {
      authorization: `Bearer ${deps.cfg.box?.token ?? ""}`,
      "content-type": "application/json",
    },
  };
  // A GET carries no body at all, and `body: undefined` would send one anyway.
  if (request.body !== undefined) init.body = request.body;
  const upstream = await (deps.fetchImpl ?? fetch)(
    `${BOX_GATEWAY_API}/boxes/${encodeURIComponent(boxId)}/${action}${parsed.search}`,
    init,
  );
  return { status: upstream.status, body: await upstream.text() };
}

/** Cloud boxes still use BotFleet's high-latency REST adapter. Local VMs
 * bypass it and mount CUA Driver's official MCP server through
 * containerComputerMcp().
 *
 * `OGB_BOX_TOKEN` is the mount's gateway grant, never the account-wide Box
 * API key, and `OGB_BOX_API` is the harness's loopback gateway — so a proxy
 * that reads its own environment finds a bearer that authenticates only here,
 * and only for the one box this turn mounted. */
export function computerProxyEnv(
  computer: { boxId?: string; token?: string; gatewayUrl?: string; control?: { url: string; token: string } },
): NodeJS.ProcessEnv {
  // A token with no gateway is the finding all over again: the child would
  // fall back to ascii.dev and present a credential that authorises every box
  // in the account.  Refuse to build the env instead, so a caller that forgets
  // `gatewayUrl` fails here rather than quietly handing over the account key.
  if (computer.token && !computer.gatewayUrl) {
    throw new Error(
      "computerProxyEnv: a Box grant needs a gatewayUrl; refusing to hand a child an ungated Box token",
    );
  }
  const env: NodeJS.ProcessEnv = {
    OGB_BOX_API: computer.gatewayUrl ?? "",
    OGB_BOX_ID: computer.boxId ?? "",
    OGB_BOX_TOKEN: computer.token ?? "",
  };
  if (computer.control) {
    env.OMB_CONTROL_URL = computer.control.url;
    env.OMB_CONTROL_TOKEN = computer.control.token;
  }
  return env;
}
