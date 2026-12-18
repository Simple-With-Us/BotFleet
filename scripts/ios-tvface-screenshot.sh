#!/usr/bin/env bash
# Capture the DEBUG TV-Face preview harness on a booted iOS Simulator and
# publish a screenshot for actual pixel review (comparison is not automated).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/ios"

BASELINE="$ROOT/ios/AppStore/screenshots/tv-face-preview.png"
OUT="$ROOT/artifacts/ios-tvface-preview.png"
DEVICE="${IOS_SIM_DEVICE:-iPhone 17}"
BUNDLE_ID="app.botfleet.ios"
DERIVED="$ROOT/ios/build/DerivedData-tvface"
APP_PATH="$DERIVED/Build/Products/Debug-iphonesimulator/BotFleet.app"

mkdir -p "$ROOT/artifacts"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ios-tvface-screenshot: skipped (requires macOS + Simulator)"
  exit 0
fi

brew list xcodegen >/dev/null 2>&1 || brew install xcodegen
xcodegen generate

# Capture target is an engineering default, not a visual-clearance claim.
# Validate both existing and newly-created devices against the deployment
# floor and the runtime's supported-device catalog. Never pick by substring.
DEVICE_TYPE="com.apple.CoreSimulator.SimDeviceType.iPhone-17"
RUNTIMES_JSON="$ROOT/artifacts/simctl-runtimes.json"
DEVICES_JSON="$ROOT/artifacts/simctl-devices.json"
xcrun simctl list -j runtimes > "$RUNTIMES_JSON"
xcrun simctl list -j devices available > "$DEVICES_JSON"
DEPLOY_FLOOR="$(awk -F"'" '/IPHONEOS_DEPLOYMENT_TARGET:/{print $2; exit}' "$ROOT/ios/project.yml")"
[[ -n "$DEPLOY_FLOOR" ]] || { echo "deployment floor missing" >&2; exit 1; }
SELECTION="$(python3 - "$DEVICE_TYPE" "$RUNTIMES_JSON" "$DEVICES_JSON" "$DEPLOY_FLOOR" "$DEVICE" <<'SELECT'
import json, sys
want, runtime_file, device_file, floor, name = sys.argv[1:]
def version(s):
    return tuple((list(map(int, s.split("."))) + [0, 0, 0])[:3])
runtimes = [r for r in json.load(open(runtime_file))["runtimes"]
    if r.get("platform") == "iOS" and r.get("isAvailable", True)
    and version(r.get("version", "0")) >= version(floor)
    and any(t.get("identifier") == want for t in r.get("supportedDeviceTypes", []))]
if not runtimes:
    sys.exit("No compatible runtime at or above deployment floor")
devices = json.load(open(device_file))["devices"]
for runtime in sorted(runtimes, key=lambda r: version(r["version"]), reverse=True):
    for device in devices.get(runtime["identifier"], []):
        if device.get("name") == name and device.get("deviceTypeIdentifier") == want and device.get("isAvailable", True):
            print(runtime["identifier"], device["udid"])
            sys.exit(0)
if name != "iPhone 17":
    sys.exit("Override device absent; auto-creation is pinned to iPhone 17")
print(max(runtimes, key=lambda r: version(r["version"]))["identifier"], "CREATE")
SELECT
)"
read -r RUNTIME_ID UDID <<< "$SELECTION"
if [[ "$UDID" == "CREATE" ]]; then
  UDID="$(xcrun simctl create "$DEVICE" "$DEVICE_TYPE" "$RUNTIME_ID")"
fi

xcodebuild \
  -project BotFleet.xcodeproj \
  -scheme BotFleet \
  -configuration Debug \
  -destination "platform=iOS Simulator,id=${UDID}" \
  -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build


# Boot the simulator through the shared helper: it retries a boot the runner
# refused, kicks a device that stays down, and names the failure instead of
# waiting out a deadline on a device that never started booting.  The hosted
# runner needs six minutes for a cold boot, so the wait is eight.
bash "$ROOT/scripts/ios-simulator-boot.sh" "$UDID" 480

# Codex #2433 / CoreSimulator 405: device can flip to Shutdown after boot.
# Pre-launch may re-boot.  After -tvface-preview launches, any non-Booted
# state returns retry to the outer loop (Jet): never re-boot "in place" and
# then screenshot Home.

sim_device_state() {
  xcrun simctl list devices | awk -v id="$UDID" '
    $0 ~ id {
      if ($0 ~ /\(Booted\)/) { print "Booted"; exit }
      if ($0 ~ /\(Shutdown\)/) { print "Shutdown"; exit }
      print "Other"; exit
    }'
}

# May re-boot.  Only call before launch (or install).
ensure_sim_booted_prelaunch() {
  local state
  state="$(sim_device_state)"
  if [[ "$state" == "Booted" ]]; then
    return 0
  fi
  echo "simulator $UDID is $state; re-booting before preview launch" >&2
  bash "$ROOT/scripts/ios-simulator-boot.sh" "$UDID" 480
  state="$(sim_device_state)"
  if [[ "$state" != "Booted" ]]; then
    echo "simulator $UDID still not Booted after re-boot (state=$state)" >&2
    return 1
  fi
}

# Read-only.  Never boots.  Returns 0 only when Booted.
require_sim_booted_readonly() {
  local state
  state="$(sim_device_state)"
  if [[ "$state" == "Booted" ]]; then
    return 0
  fi
  echo "simulator $UDID not Booted (state=$state); need full preview re-launch" >&2
  return 1
}

# Install once while Booted (pre-launch boot allowed).
ensure_sim_booted_prelaunch
xcrun simctl install "$UDID" "$APP_PATH"

# One attempt: terminate → launch → settle (read-only polls) → screenshot.
# rc 0 = ok, rc 2 = retry outer (device left Booted after launch), else fail.
launch_settle_capture() {
  local attempt="$1"
  ensure_sim_booted_prelaunch || return 1
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  ensure_sim_booted_prelaunch || return 1
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -tvface-preview || return 1

  # Cold pack fetch: face ~8s, settle ~20s (MM).  Polls are read-only.
  local waited=0
  while (( waited < 20 )); do
    sleep 2
    waited=$((waited + 2))
    if ! require_sim_booted_readonly; then
      return 2
    fi
  done
  # Final probe: read-only.  Do not re-boot here.
  if ! require_sim_booted_readonly; then
    return 2
  fi
  xcrun simctl io "$UDID" screenshot "$OUT" || return 1
  if [[ ! -s "$OUT" ]]; then
    echo "screenshot missing or empty: $OUT" >&2
    return 1
  fi
  return 0
}

CAPTURE_OK=0
for (( capture_try = 1; capture_try <= 3; capture_try++ )); do
  set +e
  launch_settle_capture "$capture_try"
  rc=$?
  set -e
  if [[ "$rc" -eq 0 ]]; then
    CAPTURE_OK=1
    break
  fi
  if [[ "$rc" -eq 2 ]]; then
    echo "retrying full preview launch after post-launch non-Booted ($capture_try/3)" >&2
    # Outer loop may boot before next launch via ensure_sim_booted_prelaunch.
    bash "$ROOT/scripts/ios-simulator-boot.sh" "$UDID" 480 || true
    continue
  fi
  echo "preview capture attempt $capture_try failed (rc=$rc)" >&2
done
if [[ "$CAPTURE_OK" -ne 1 ]]; then
  echo "TV-Face preview capture failed after 3 attempts (device not ready or empty PNG)" >&2
  exit 1
fi

# Reuse this job's already-built DEBUG app and simulator, never a paired
# device or account. Keep the original TV-Face comparison unchanged, then
# join both actual pixel captures into the existing uploaded artifact.
capture_composer_regression() {
  local container report
  container="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)"
  report="$container/Documents/composer-regression.json"
  rm -f "$report" "$container/Documents/composer-regression.png"
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -composer-regression-preview
  for (( attempt = 0; attempt < 30; attempt++ )); do
    [[ -s "$report" ]] && break
    sleep 1
  done
  test -s "$report"
  test -s "$container/Documents/composer-regression.png"
  swift "$ROOT/scripts/ios-join-preview-captures.swift" "$OUT" "$container/Documents/composer-regression.png" "$OUT"
  python3 - "$report" <<'COMPOSER_REPORT'
import json, sys
report = json.load(open(sys.argv[1]))
expected = {
    "initial short draft does not scroll", "typed growth enables scrolling",
    "typed input reached the binding", "typed shrink disables scrolling",
    "narrow width enables overflow scrolling", "wider width disables overflow scrolling",
    "programmatic edit clamps the selection", "programmatic cursor remains visible",
    "typed growth viewport is capped at eight lines", "editing while scrolling preserves capped height",
    "height-only resize uses the smaller viewport", "height-only resize keeps the cursor visible",
    "unchanged layout preserves intentional reading offset", "horizontal drift recovers visible cursor",
}
checks = report.get("checks", {})
print(json.dumps(report, sort_keys=True))
if set(checks) != expected or any(value is not True for value in checks.values()) or report.get("passed") is not True:
    sys.exit("real composer regression failed; inspect joined capture")
COMPOSER_REPORT
}

# Both views must identify the exact source and reply in this launch.
capture_pinned_reply() {
  local container marker excerpt image attempt
  require_sim_booted_readonly
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  container="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)"
  marker="$container/Documents/pinned-banner.ready"
  excerpt="$container/Documents/reply-excerpt.ready"
  image="$ROOT/artifacts/ios-pinned-reply.png"
  rm -f "$marker" "$excerpt" "$image"
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -store-preview -open-first -chat-fixture -chat-fixture-settled -chat-fixture-pin
  for (( attempt = 0; attempt < 30; attempt++ )); do
    [[ -s "$marker" && -s "$excerpt" ]] && break
    sleep 1
  done
  grep -Fxq "fixture-pinned-reply" "$marker"
  grep -Fxq "fixture-checklist-request" "$excerpt"
  sleep 1
  require_sim_booted_readonly
  xcrun simctl io "$UDID" screenshot "$image"
  test -s "$image"
  swift "$ROOT/scripts/ios-join-preview-captures.swift" "$OUT" "$image" "$OUT"
}

capture_chat_text_legibility() {
  # BF-2785:  the transcript's three scaled roles, drawn at Medium and Extra
  # Large with the reader's Bold Text setting off and on, measured by the ink
  # the glyphs cover.  The simulator has no command that turns Bold Text on,
  # so the harness sets the same environment value the platform publishes and
  # reports what the device drew.
  local container report png
  container="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)"
  report="$container/Documents/chat-text-legibility.json"
  png="$container/Documents/chat-text-legibility.png"
  rm -f "$report" "$png"
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -chat-text-legibility-preview
  for (( attempt = 0; attempt < 30; attempt++ )); do
    [[ -s "$report" ]] && break
    sleep 1
  done
  test -s "$report"
  test -s "$png"
  cp "$png" "$ROOT/artifacts/ios-chat-text-legibility.png"
  python3 - "$report" <<'LEGIBILITY_REPORT'
import json, sys

report = json.load(open(sys.argv[1]))
print(json.dumps(report, sort_keys=True))

expected = "the scaled chat text path renders heavier when the reader's Bold Text setting is on"
checks = report.get("checks", {})
if set(checks) != {expected} or checks.get(expected) is not True:
    sys.exit("the scaled chat text path did not render heavier with the reader's Bold Text setting on")
if report.get("passed") is not True:
    sys.exit("the chat text legibility preview reported a failure")

# Recompute the contract from the measured ink, so the gate does not trust
# the app's own summary.
pairs = report.get("pairs", [])
scaled = [pair for pair in pairs if pair.get("kind") == "the transcript now" and pair.get("size") == "Extra Large"]
if len(scaled) != 3:
    sys.exit(f"expected three scaled roles at Extra Large, found {len(scaled)}")
for pair in scaled:
    if pair.get("on", 0) <= pair.get("off", 0):
        sys.exit(f"{pair.get('role')} did not render heavier with Bold Text on ({pair.get('off')} -> {pair.get('on')})")
LEGIBILITY_REPORT
}

capture_chat_keyboard_regression() {
  [[ "${BOTFLEET_VERIFY_CHAT_KEYBOARD:-0}" == "1" ]] || return 0

  local artifacts container report test_status=0
  mkdir -p "$ROOT/artifacts/ios-chat-keyboard"
  artifacts="$(mktemp -d "$ROOT/artifacts/ios-chat-keyboard/run.XXXXXXXX")"
  container="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)"
  report="$container/Documents/chat-first-keystroke.json"
  rm -f "$report"

  xcodebuild \
    -project BotFleet.xcodeproj \
    -scheme BotFleetChatTyping \
    -configuration Debug \
    -destination "platform=iOS Simulator,id=${UDID}" \
    -derivedDataPath "$DERIVED" \
    -resultBundlePath "$artifacts/ChatTyping.xcresult" \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 150 \
    -maximum-test-execution-time-allowance 180 \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    test || test_status=$?

  # XCTest can reinstall the app. Read its current container even when
  # the driver timed out, so delivery and app responsiveness are distinct.
  if container="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data 2>/dev/null)"; then
    report="$container/Documents/chat-first-keystroke.json"
    if [[ -s "$report" ]]; then
      cp "$report" "$artifacts/stages.json"
    fi
  fi
  python3 - "$artifacts/stages.json" "$test_status" <<'CHAT_REPORT'
import json, pathlib, sys

path = pathlib.Path(sys.argv[1])
status = int(sys.argv[2])
if not path.is_file():
    sys.exit(f"Full-chat fixture emitted no app-side stages (XCTest exit {status})")

stages = json.loads(path.read_text())
print(json.dumps(stages, sort_keys=True))
if status:
    sys.exit(status)

expected = (
    "keyboardReady", "inputReceived", "delegateReceived", "bindingObserved",
    "draftObserved", "mainQueueResponsive",
)
if any(stages.get(stage) is not True for stage in expected):
    sys.exit("Full-chat fixture did not observe every app-side keyboard stage")
CHAT_REPORT
}

if [[ ! -f "$BASELINE" ]]; then
  echo "TV-Face iOS baseline missing at $BASELINE — captured fresh screenshot at $OUT for review."
  test -s "$OUT"
  capture_composer_regression
  capture_pinned_reply
  capture_chat_text_legibility
  capture_chat_keyboard_regression
  exit 0
fi

python3 - "$BASELINE" "$OUT" <<'PNG_COMPARE'
import struct
import sys
import zlib
from collections.abc import Iterator

# Decodes one 8-bit PNG row at a time into a bytearray, with all five
# filter types, so a full simulator capture is never held as Python ints.
# Every row is compared as RGBA, so gray, RGB and RGBA encodings of the
# same pixels match.
CHANNELS = {0: 1, 2: 3, 4: 2, 6: 4}


def paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def read_png(path: str) -> tuple[tuple[int, int], int, bytes]:
    with open(path, "rb") as handle:
        data = handle.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise SystemExit(f"{path}: not a PNG")
    pos = 8
    header = None
    idat: list[bytes] = []
    ended = False
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        chunk_type = data[pos + 4 : pos + 8]
        # A chunk is its 8-byte head, the data and a 4-byte CRC;  a short one
        # means the capture was still being written.
        if pos + 12 + length > len(data):
            raise SystemExit(f"{path}: truncated PNG chunk {chunk_type!r}")
        chunk = data[pos + 8 : pos + 8 + length]
        pos += length + 12
        if chunk_type == b"IHDR":
            header = struct.unpack(">IIBBBBB", chunk[:13])
        elif chunk_type == b"IDAT":
            idat.append(chunk)
        elif chunk_type == b"IEND":
            ended = True
            break
    if not ended:
        raise SystemExit(f"{path}: truncated PNG (missing IEND)")
    if header is None:
        raise SystemExit(f"{path}: missing IHDR")
    width, height, depth, color, _, _, interlace = header
    if depth != 8 or color not in CHANNELS or interlace != 0:
        raise SystemExit(
            f"{path}: unsupported PNG (bit depth {depth}, color type {color}, interlace {interlace})"
        )
    return (width, height), CHANNELS[color], zlib.decompress(b"".join(idat))


def to_rgba(row: bytearray, width: int, bpp: int) -> bytearray:
    """One decoded row as RGBA, so a change of color type alone never differs."""
    if bpp == 4:
        return row
    out = bytearray(width * 4)
    if bpp == 3:
        out[0::4], out[1::4], out[2::4] = row[0::3], row[1::3], row[2::3]
        out[3::4] = b"\xff" * width
    elif bpp == 2:
        gray = row[0::2]
        out[0::4], out[1::4], out[2::4] = gray, gray, gray
        out[3::4] = row[1::2]
    else:
        out[0::4], out[1::4], out[2::4] = row, row, row
        out[3::4] = b"\xff" * width
    return out


def rows(path: str) -> tuple[tuple[int, int], Iterator[bytearray]]:
    (width, height), bpp, inflated = read_png(path)
    stride = width * bpp
    if len(inflated) < height * (stride + 1):
        raise SystemExit(f"{path}: truncated image data")

    def generate() -> Iterator[bytearray]:
        prev = bytearray(stride)
        offset = 0
        for _ in range(height):
            filter_type = inflated[offset]
            row = bytearray(inflated[offset + 1 : offset + 1 + stride])
            offset += stride + 1
            if filter_type == 1:
                for i in range(bpp, stride):
                    row[i] = (row[i] + row[i - bpp]) & 0xFF
            elif filter_type == 2:
                for i in range(stride):
                    row[i] = (row[i] + prev[i]) & 0xFF
            elif filter_type == 3:
                for i in range(stride):
                    left = row[i - bpp] if i >= bpp else 0
                    row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
            elif filter_type == 4:
                for i in range(stride):
                    left = row[i - bpp] if i >= bpp else 0
                    upper_left = prev[i - bpp] if i >= bpp else 0
                    row[i] = (row[i] + paeth(left, prev[i], upper_left)) & 0xFF
            elif filter_type != 0:
                raise SystemExit(f"{path}: invalid PNG filter {filter_type}")
            yield to_rgba(row, width, bpp)
            prev = row

    return (width, height), generate()


baseline_path, capture_path = sys.argv[1], sys.argv[2]
baseline_size, baseline_rows = rows(baseline_path)
capture_size, capture_rows = rows(capture_path)
if baseline_size != capture_size:
    raise SystemExit(
        "TV-Face screenshot size mismatch (width, height): "
        f"baseline {baseline_size}, capture {capture_size}"
    )
mismatches = 0
for left_row, right_row in zip(baseline_rows, capture_rows):
    if left_row != right_row:
        mismatches += sum(1 for left, right in zip(left_row, right_row) if left != right)
if mismatches:
    raise SystemExit(f"TV-Face screenshot differs from baseline ({mismatches} byte mismatches)")
print(f"TV-Face screenshot matches baseline {baseline_path}")
PNG_COMPARE

capture_composer_regression
capture_pinned_reply
capture_chat_text_legibility
capture_chat_keyboard_regression
