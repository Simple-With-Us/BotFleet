#!/usr/bin/env bash
# Boots one iOS Simulator and waits until it reports Booted, and says what
# actually went wrong when it does not.
#
# `xcrun simctl boot` fails often enough on a busy hosted runner to matter,
# and the form this replaces discarded the boot command's own error, so a
# device that never started booting was polled for four minutes and then
# reported as a boot timeout.  Here the last boot error is kept, the boot is
# retried a bounded number of times, and a device the boot command refused
# fails at once with the reason instead of waiting out the deadline.
#
# Usage: ios-simulator-boot.sh <udid> [timeout_seconds]
set -euo pipefail

UDID="${1:?usage: ios-simulator-boot.sh <udid> [timeout_seconds]}"
TIMEOUT="${2:-240}"
ATTEMPTS="${IOS_SIM_BOOT_ATTEMPTS:-3}"
POLL_SECONDS="${IOS_SIM_BOOT_POLL_SECONDS:-5}"

# BSD mktemp only replaces trailing X's, so the template ends with them.
DEVICES_JSON="$(mktemp "${TMPDIR:-/tmp}/ios-sim-devices.XXXXXX")"
trap 'rm -f "$DEVICES_JSON"' EXIT

# The device's state, or a refusal when the device is gone or ambiguous.
device_state() {
  python3 - "$DEVICES_JSON" "$UDID" <<'STATE'
import json, sys
matches = [d for group in json.load(open(sys.argv[1]))["devices"].values()
           for d in group if d.get("udid") == sys.argv[2]]
if len(matches) != 1:
    sys.exit("Selected simulator missing or ambiguous")
print(matches[0]["state"])
STATE
}

LAST_ERROR=""
for attempt in $(seq 1 "$ATTEMPTS"); do
  if OUTPUT="$(xcrun simctl boot "$UDID" 2>&1)"; then
    LAST_ERROR=""
    break
  fi
  # A device that is already booting or already booted is not a failure: the
  # wait below is what tells those two apart from a refused boot.
  case "$OUTPUT" in
    *"current state: Booted"*|*"current state: Booting"*)
      LAST_ERROR=""
      break
      ;;
  esac
  LAST_ERROR="$OUTPUT"
  echo "ios-simulator-boot: simctl boot attempt $attempt of $ATTEMPTS failed: $OUTPUT" >&2
  xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true
  sleep "$POLL_SECONDS"
done

# A freshly created device is the slowest to boot, so the wait is bounded and
# the failure names the state the device was actually in.
DEADLINE=$(( $(date +%s) + TIMEOUT ))
while true; do
  xcrun simctl list -j devices > "$DEVICES_JSON"
  STATE="$(device_state)"
  [[ "$STATE" == "Booted" ]] && break
  # The boot command refused and the device is still down, so it never began
  # booting: waiting out the deadline would only turn a named failure into a
  # timeout.
  if [[ "$STATE" == "Shutdown" && -n "$LAST_ERROR" ]]; then
    echo "ios-simulator-boot: simulator $UDID never started booting: $LAST_ERROR" >&2
    exit 1
  fi
  if (( $(date +%s) >= DEADLINE )); then
    echo "ios-simulator-boot: simulator $UDID not Booted after ${TIMEOUT}s (state: ${STATE:-unknown})" >&2
    exit 1
  fi
  sleep "$POLL_SECONDS"
done
