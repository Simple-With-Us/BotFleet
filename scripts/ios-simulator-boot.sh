#!/usr/bin/env bash
# Boots one iOS Simulator and waits until it reports Booted, and says what
# actually went wrong when it does not.
#
# `xcrun simctl boot` fails often enough on a busy hosted runner to matter,
# and the form this replaces discarded the boot command's own error, so a
# device that never started booting was polled for four minutes and then
# reported as a boot timeout.  Two failure shapes are handled here:
#
#   - the boot command is refused, and its own error names why; and
#   - the boot command reports success and the device still stays down,
#     which is what the hosted `xcode-27` image does under load.
#
# The second shape gets a re-kick of the boot command and the rest of the
# budget, because a device that is slow to start is not a device that failed.
# The wait is bounded, and every failure names the state the device was in.
#
# Usage: ios-simulator-boot.sh <udid> [timeout_seconds]
set -euo pipefail

UDID="${1:?usage: ios-simulator-boot.sh <udid> [timeout_seconds]}"
TIMEOUT="${2:-360}"
ATTEMPTS="${IOS_SIM_BOOT_ATTEMPTS:-3}"
RETRY_AFTER="${IOS_SIM_BOOT_RETRY_AFTER:-60}"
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

DEADLINE=$(( $(date +%s) + TIMEOUT ))
LAST_ERROR=""
STATE="unknown"
attempt=0
while (( $(date +%s) < DEADLINE )); do
  attempt=$(( attempt + 1 ))
  # The boot command's own error is kept: a refusal is named, not guessed at.
  if OUTPUT="$(xcrun simctl boot "$UDID" 2>&1)"; then
    LAST_ERROR=""
  else
    case "$OUTPUT" in
      # A device that is already booting or already booted is not a refusal:
      # the wait below is what tells those two apart from a failed boot.
      *"current state: Booted"*|*"current state: Booting"*)
        LAST_ERROR=""
        ;;
      *)
        LAST_ERROR="$OUTPUT"
        ;;
    esac
  fi

  # Give this attempt its window, then decide whether to re-kick the boot.
  if [[ -n "$LAST_ERROR" ]]; then
    # A refused boot never began booting: the state check below names the
    # attempt on the next poll and the outer loop kicks the boot again, so
    # no retry window is spent on a device that cannot start.
    ATTEMPT_DEADLINE=$(date +%s)
  elif (( attempt >= ATTEMPTS )); then
    # The last attempt is spent, so the rest of the budget is the only thing
    # left to give a slow device.
    ATTEMPT_DEADLINE=$DEADLINE
  else
    ATTEMPT_DEADLINE=$(( $(date +%s) + RETRY_AFTER ))
  fi

  while true; do
    xcrun simctl list -j devices > "$DEVICES_JSON"
    STATE="$(device_state)"
    [[ "$STATE" == "Booted" ]] && break
    NOW=$(date +%s)
    if (( NOW >= DEADLINE )); then
      echo "ios-simulator-boot: simulator $UDID not Booted after ${TIMEOUT}s (state: ${STATE:-unknown}; boot attempts: $attempt; last boot error: ${LAST_ERROR:-none})" >&2
      exit 1
    fi
    if [[ "$STATE" == "Shutdown" ]] && (( NOW >= ATTEMPT_DEADLINE )); then
      if [[ -n "$LAST_ERROR" ]]; then
        if (( attempt >= ATTEMPTS )); then
          echo "ios-simulator-boot: simulator $UDID never started booting: $LAST_ERROR" >&2
          exit 1
        fi
        echo "ios-simulator-boot: simctl boot attempt $attempt of $ATTEMPTS failed: $LAST_ERROR" >&2
      elif (( attempt >= ATTEMPTS )); then
        ATTEMPT_DEADLINE=$DEADLINE
      else
        # The boot command reported success and the device stayed down: kick
        # the boot again and keep waiting.
        echo "ios-simulator-boot: simulator $UDID stayed $STATE after a successful boot command; booting it again" >&2
      fi
      [[ "$ATTEMPT_DEADLINE" == "$DEADLINE" ]] || break
    fi
    sleep "$POLL_SECONDS"
  done
  [[ "$STATE" == "Booted" ]] && break
done

if [[ "$STATE" != "Booted" ]]; then
  echo "ios-simulator-boot: simulator $UDID not Booted after ${TIMEOUT}s (state: ${STATE:-unknown}; boot attempts: $attempt; last boot error: ${LAST_ERROR:-none})" >&2
  exit 1
fi
