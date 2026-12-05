#!/bin/bash
# Shared defaults for the BotFleet Linux server deploy scripts.
#
# Sourced by install.sh, update.sh and uninstall.sh.  Every value can be
# overridden from the environment, so a second host can use another root
# without editing a script.

# The fleet volume.  Everything the harness writes has to live under it.
BF_VOLUME="${BF_VOLUME:-/mnt/fleet-extra}"

# The service account and its group.
BF_USER="${BF_USER:-jay}"
BF_GROUP="${BF_GROUP:-fleet}"

# The runtime root (home, data, logs, config, workdir) and the code checkout.
BF_ROOT="${BF_ROOT:-$BF_VOLUME/apps/botfleet-server}"
BF_CODE="${BF_CODE:-$BF_VOLUME/Code/BotFleet-server}"

# The upstream repository and the ref to deploy.
BF_REPO="${BF_REPO:-https://github.com/Simple-With-Us/BotFleet.git}"
BF_REF="${BF_REF:-main}"

# An optional local clone the checkout borrows objects from.  Off by default:
# a partial (blob:none) clone cannot serve as a reference and fails the clone.
BF_REFERENCE_REPO="${BF_REFERENCE_REPO:-}"

# Node, the pnpm store, and the ports.
NODE_VERSION="${NODE_VERSION:-24.18.0}"
PNPM_STORE_DIR="${PNPM_STORE_DIR:-$BF_VOLUME/.pnpm-store}"
HARNESS_PORT="${HARNESS_PORT:-8799}"
TS_HTTPS_PORT="${TS_HTTPS_PORT:-8799}"

# The owner gate's port is fixed in code (deploy/linux-server/owner-gate.mjs):
# the gate is a loopback listener in front of a loopback harness, and there is
# nothing about it to configure.  `tailscale serve` has to point at exactly
# that port.
GATE_PORT="8798"

# The Infisical service token the owner gate bootstraps with.  This is the ONE
# local item: a read-only Infisical service token, scoped to the BotFleet
# project, the prod environment and the /botfleet-server path.  The gate reads
# its whole configuration from the vault; the token is only the key to it.
INFISICAL_READ_TOKEN_FILE="${BF_ROOT}/config/infisical-read-token"

# The systemd units.
SERVER_UNIT="botfleet-server.service"
GATE_UNIT="botfleet-owner-gate.service"

# The companion bridge unit, and the switch that installs it.  The bridge is
# default-off: with BF_COMPANION_BRIDGE unset, install.sh, update.sh and
# uninstall.sh behave exactly as they do without it, and the bridge is never
# written, enabled or started.  Set it to 1 to install and enable it.
BRIDGE_UNIT="botfleet-companion-bridge.service"
BF_COMPANION_BRIDGE="${BF_COMPANION_BRIDGE:-0}"

# The bridge listens on loopback only.  The port is fixed in code
# (deploy/linux-server/companion-bridge-server.mjs), like the owner gate's,
# because `tailscale serve` has to point at exactly that port.
BRIDGE_PORT="8797"

# The tailnet https port the bridge's route is published on.  The owner gate
# takes TS_HTTPS_PORT; the bridge takes its own, so publishing the bridge
# never disturbs the harness's route.
TS_BRIDGE_HTTPS_PORT="${TS_BRIDGE_HTTPS_PORT:-8800}"

say() {
  printf '==> %s\n' "$*"
}

note() {
  printf '    %s\n' "$*"
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

# Run a command, or print what would run when --dry-run is set.
run() {
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    note "would run: $*"
    return 0
  fi
  "$@"
}

# Write a file from stdin, or print it when --dry-run is set.
write_file() {
  local path="$1"
  local mode="${2:-0640}"
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    note "would write ${path} (mode ${mode}):"
    sed 's/^/      /'
    return 0
  fi
  cat >"$path"
  chmod "$mode" "$path"
  chown "$BF_USER:$BF_GROUP" "$path"
}

# Run a command as the service user, with the service user's home and PATH.
as_user() {
  runuser -u "$BF_USER" -- env "HOME=$BF_ROOT/home" "PATH=$BF_ROOT/node/bin:$PATH" "$@"
}

# Refuse to install without the Infisical read token, and say exactly how to
# create it.  The token never touches argv and never reaches the shell
# history: it is read from the terminal without echo and written straight
# into the file by the service user.
#
# The file has to be a regular file (a symlink is refused), mode 0600 and
# owned by the service user: it is the key to the vault, and the gate refuses
# anything else.
require_infisical_read_token() {
  local path="$1"
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    note "would check $path (a regular file, mode 0600, owned by $BF_USER)"
    return 0
  fi

  local problem=""
  local mode=""
  local owner=""

  if [ -L "$path" ]; then
    problem="it is a symlink"
  elif [ ! -e "$path" ]; then
    problem="it does not exist"
  elif [ ! -f "$path" ]; then
    problem="it is not a regular file"
  else
    mode="$(stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path" 2>/dev/null || echo "")"
    owner="$(stat -c '%u' "$path" 2>/dev/null || stat -f '%u' "$path" 2>/dev/null || echo "")"
    if [ "$mode" != "600" ]; then
      problem="its mode is ${mode:-unknown}, not 600"
    elif [ -n "$owner" ] && [ "$owner" != "$(id -u "$BF_USER" 2>/dev/null || echo "")" ]; then
      problem="it is not owned by $BF_USER"
    fi
  fi

  if [ -z "$problem" ]; then
    say "the Infisical read token is in place"
    return 0
  fi

  local message
  message="$(cat <<EOF
the Infisical read token $path cannot be used: $problem

Create it with a read-only Infisical service token scoped to the BotFleet project, the prod environment and the /botfleet-server path.  The token is read from the terminal without echo, so it never reaches argv or the shell history:

  sudo install -m 600 -o $BF_USER -g $BF_GROUP /dev/null $BF_ROOT/config/infisical-read-token && sudo -u $BF_USER bash -c 'IFS= read -rs t && printf %s "\$t" > '"$BF_ROOT"'/config/infisical-read-token'
EOF
)"
  die "$message"
}

# Refuse to run unless we are root, re-executing with sudo when that is possible.
require_root() {
  if [ "$(id -u)" -eq 0 ]; then
    return 0
  fi
  if command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
    say "re-executing as root with sudo"
    exec sudo -E bash "$0" "$@"
  fi
  die "this script must run as root; re-run it with: sudo $0 $*"
}

# Refuse a path that is not under the fleet volume.
require_under_volume() {
  local path="$1"
  local label="$2"
  if [[ ! "$path" =~ ^/[a-zA-Z0-9_./+-]+$ ]] || [[ "$path" == *"/../"* || "$path" == *"/./"* || "$path" == */.. || "$path" == */. ]]; then
    die "$label must be a safe absolute path"
  fi
  if [[ ! "$BF_VOLUME" =~ ^/[a-zA-Z0-9_./+-]+$ ]] || [ "$BF_VOLUME" = "/" ]; then
    die "BF_VOLUME must be a dedicated absolute volume path"
  fi
  if [[ ! "$BF_USER" =~ ^[a-z_][a-z0-9_-]*\$?$ ]] || [[ ! "$BF_GROUP" =~ ^[a-z_][a-z0-9_-]*\$?$ ]]; then
    die "BF_USER and BF_GROUP must be valid service identities"
  fi
  local resolved_volume resolved_path
  resolved_volume="$(realpath -m -- "$BF_VOLUME")" || die "cannot resolve BF_VOLUME"
  resolved_path="$(realpath -m -- "$path")" || die "cannot resolve $label"
  if [ "${DRY_RUN:-0}" -ne 1 ]; then
    mountpoint -q -- "$BF_VOLUME" || die "BF_VOLUME is not mounted; refusing to create runtime files"
    local volume_device root_device
    volume_device="$(stat -c %d -- "$BF_VOLUME")" || die "cannot read the volume device"
    root_device="$(stat -c %d /)" || die "cannot read the root device"
    [ "$volume_device" != "$root_device" ] || die "BF_VOLUME is on the root device; refusing to create runtime files"
  fi
  case "$resolved_path" in
    "$resolved_volume"/*) return 0 ;;
    *) die "$label must live under $BF_VOLUME: $path" ;;
  esac
}

# The tailnet DNS name of this host, without the trailing dot.
tailscale_dns_name() {
  local json name
  json="$(tailscale status --self --json 2>/dev/null || true)"
  if [ -z "$json" ]; then
    return 1
  fi
  if [ -x "$BF_ROOT/node/bin/node" ]; then
    name="$(printf '%s' "$json" | "$BF_ROOT/node/bin/node" -e 'let s="";process.stdin.on("data",(d)=>{s+=d}).on("end",()=>{try{const j=JSON.parse(s);const n=(j&&j.Self&&j.Self.DNSName)||"";process.stdout.write(String(n).replace(/\.$/,""));}catch(e){process.exit(1);}});')" || return 1
  elif command -v node >/dev/null 2>&1; then
    name="$(printf '%s' "$json" | node -e 'let s="";process.stdin.on("data",(d)=>{s+=d}).on("end",()=>{try{const j=JSON.parse(s);const n=(j&&j.Self&&j.Self.DNSName)||"";process.stdout.write(String(n).replace(/\.$/,""));}catch(e){process.exit(1);}});')" || return 1
  elif command -v python3 >/dev/null 2>&1; then
    name="$(printf '%s' "$json" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("Self",{}).get("DNSName","").rstrip("."))')" || return 1
  else
    return 1
  fi
  if [ -z "$name" ]; then
    return 1
  fi
  printf '%s' "$name"
}

# Allow a full boot after the harness binds, including provider and vault initialization.
HARNESS_READY_TIMEOUT_SECONDS="${HARNESS_READY_TIMEOUT_SECONDS:-180}"

validate_harness_ready_timeout() {
  if ! [[ "$HARNESS_READY_TIMEOUT_SECONDS" =~ ^[1-9][0-9]{0,3}$ ]] ||
     [ "$HARNESS_READY_TIMEOUT_SECONDS" -gt 3600 ]; then
    printf 'error: HARNESS_READY_TIMEOUT_SECONDS must be a whole number from 1 to 3600\n' >&2
    return 2
  fi
}

# Return 1 if the harness never becomes healthy, or 2 for invalid setup or a parser failure.
wait_for_health() {
  validate_harness_ready_timeout || return "$?"
  local port="${1:-$HARNESS_PORT}"
  local parser="$BF_ROOT/node/bin/node"
  local deadline=$((SECONDS + HARNESS_READY_TIMEOUT_SECONDS))
  local remaining probe_timeout health parser_status
  if [ ! -x "$parser" ] || ! as_user "$parser" -e 'require("node:fs")' </dev/null >/dev/null 2>&1; then
    printf 'error: cannot start readiness parser %s as %s\n' "$parser" "$BF_USER" >&2
    return 2
  fi

  while :; do
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || break
    probe_timeout=$((remaining < 10 ? remaining : 10))
    if health="$(curl -q --noproxy '*' --connect-timeout 2 --max-time "$probe_timeout" -fs "http://127.0.0.1:${port}/api/health")"; then
      if as_user "$parser" -e '
        const { readFileSync } = require("node:fs");
        const body = readFileSync(0, "utf8");
        let health;
        try { health = JSON.parse(body); } catch { process.exit(3); }
        process.exitCode = health?.app === "botfleet" && health.ready === true && health.degraded !== true ? 0 : 3;
      ' <<<"$health"; then
        return 0
      else
        parser_status=$?
        if [ "$parser_status" -ne 3 ]; then
          printf 'error: readiness parser %s failed with exit status %s\n' "$parser" "$parser_status" >&2
          return 2
        fi
      fi
    fi
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -gt 0 ]; then
      sleep "$((remaining < 2 ? remaining : 2))"
    fi
  done
  return 1
}
