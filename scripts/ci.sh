#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PROJECT_PATH="ePhotoFrame.xcodeproj"
SCHEME="ePhotoFrame"
DERIVED_DATA_DIR="${ROOT_DIR}/build"
BOOTED_BY_SCRIPT=()

cleanup() {
  local udid
  for udid in "${BOOTED_BY_SCRIPT[@]:-}"; do
    if [[ -n "$udid" ]]; then
      xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    fi
  done
}
trap cleanup EXIT

select_simulators() {
  /usr/bin/python3 - <<'PY'
import json
import re
import subprocess
import sys

raw = subprocess.check_output(["xcrun", "simctl", "list", "-j"], text=True)
data = json.loads(raw)

runtimes_by_id = {}
for rt in data.get("runtimes", []):
    if not rt.get("isAvailable", False):
        continue
    identifier = rt.get("identifier", "")
    platform = rt.get("platform", "")
    if platform == "iOS" or "SimRuntime.iOS-" in identifier:
        ver_str = rt.get("version", "0")
        ver_tuple = tuple(int(x) for x in re.findall(r"\d+", ver_str))
        runtimes_by_id[identifier] = (ver_tuple, rt.get("name", identifier))

def pick_best(kind: str):
    candidates = []
    for rt_id, devices in data.get("devices", {}).items():
        if rt_id not in runtimes_by_id:
            continue
        ver_tuple, rt_name = runtimes_by_id[rt_id]
        for dev in devices:
            if not dev.get("isAvailable", False):
                continue
            dev_type = dev.get("deviceTypeIdentifier", "")
            name = dev.get("name", "")
            if kind == "iPhone":
                if "iPhone" not in dev_type and "iPhone" not in name:
                    continue
                if "Duo" in name:
                    preference = 0
                elif "Pro" in name:
                    preference = 2
                else:
                    preference = 1
            else:
                if "iPad" not in dev_type and "iPad" not in name:
                    continue
                if "Pro" in name:
                    preference = 2
                else:
                    preference = 1

            is_booted = 1 if dev.get("state") == "Booted" else 0
            candidates.append((ver_tuple, is_booted, preference, name, dev["udid"], rt_name, dev.get("state", "Shutdown")))

    if not candidates:
        return None
    candidates.sort(key=lambda item: (item[0], item[1], item[2], item[3]), reverse=True)
    return candidates[0]

iphone = pick_best("iPhone")
ipad = pick_best("iPad")

if not iphone or not ipad:
    sys.stderr.write("Error: Could not find both available iPhone and iPad iOS simulators.\n")
    sys.stderr.write(f"Available iOS runtimes: {list(runtimes_by_id.values())}\n")
    sys.exit(1)

print(f"IPHONE_UDID={iphone[4]}")
print(f"IPHONE_NAME={iphone[3]} ({iphone[5]})")
print(f"IPHONE_STATE={iphone[6]}")
print(f"IPAD_UDID={ipad[4]}")
print(f"IPAD_NAME={ipad[3]} ({ipad[5]})")
print(f"IPAD_STATE={ipad[6]}")
PY
}

echo "==> Inspecting available iOS simulators..."
SIM_INFO="$(select_simulators)"
while IFS='=' read -r key value; do
  case "$key" in
    IPHONE_UDID) IPHONE_UDID="$value" ;;
    IPHONE_NAME) IPHONE_NAME="$value" ;;
    IPHONE_STATE) IPHONE_STATE="$value" ;;
    IPAD_UDID) IPAD_UDID="$value" ;;
    IPAD_NAME) IPAD_NAME="$value" ;;
    IPAD_STATE) IPAD_STATE="$value" ;;
  esac
done <<< "$SIM_INFO"

echo "==> Selected iPhone simulator: ${IPHONE_NAME} [${IPHONE_UDID}] (initial state: ${IPHONE_STATE})"
echo "==> Selected iPad simulator:   ${IPAD_NAME} [${IPAD_UDID}] (initial state: ${IPAD_STATE})"

if [[ "$IPHONE_STATE" != "Booted" ]]; then
  echo "==> Booting iPhone simulator..."
  xcrun simctl boot "$IPHONE_UDID" || true
  BOOTED_BY_SCRIPT+=("$IPHONE_UDID")
fi
xcrun simctl bootstatus "$IPHONE_UDID" -b

echo "==> Building ${SCHEME} for iOS Simulator (ad-hoc signing)..."
xcodebuild build \
  -project "$PROJECT_PATH" \
  -scheme "$SCHEME" \
  -configuration Debug \
  -destination "platform=iOS Simulator,id=${IPHONE_UDID}" \
  -derivedDataPath "$DERIVED_DATA_DIR" \
  CODE_SIGN_IDENTITY="-" \
  DEVELOPMENT_TEAM="" \
  CODE_SIGN_STYLE=Manual

echo "==> Running unit tests (${SCHEME})..."
xcodebuild test \
  -project "$PROJECT_PATH" \
  -scheme "$SCHEME" \
  -configuration Debug \
  -destination "platform=iOS Simulator,id=${IPHONE_UDID}" \
  -derivedDataPath "$DERIVED_DATA_DIR" \
  CODE_SIGN_IDENTITY="-" \
  DEVELOPMENT_TEAM="" \
  CODE_SIGN_STYLE=Manual

APP_PATH="${DERIVED_DATA_DIR}/Build/Products/Debug-iphonesimulator/ePhotoFrame.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "Error: Built app not found at ${APP_PATH}" >&2
  exit 1
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${APP_PATH}/Info.plist")"
echo "==> Built app bundle ID: ${BUNDLE_ID}"

verify_launch() {
  local label="$1"
  local udid="$2"
  local initial_state="$3"

  if [[ "$initial_state" != "Booted" && "$udid" != "$IPHONE_UDID" ]]; then
    echo "==> Booting ${label} simulator (${udid})..."
    xcrun simctl boot "$udid" || true
    BOOTED_BY_SCRIPT+=("$udid")
  fi
  xcrun simctl bootstatus "$udid" -b

  echo "==> Installing app on ${label} (${udid})..."
  xcrun simctl install "$udid" "$APP_PATH"
  xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true

  echo "==> Launching app on ${label}..."
  local launch_out
  launch_out="$(xcrun simctl launch "$udid" "$BUNDLE_ID" --ephemeral-storage)"
  echo "    ${launch_out}"

  local pid
  pid="$(echo "$launch_out" | awk -F': ' '{print $2}' | tr -d '[:space:]')"
  if [[ -z "$pid" || ! "$pid" =~ ^[0-9]+$ ]]; then
    echo "Error: Failed to capture launched PID on ${label}" >&2
    exit 1
  fi

  sleep 3
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "Error: App process ${pid} exited prematurely on ${label}" >&2
    exit 1
  fi

  local launchctl_out
  launchctl_out="$(xcrun simctl spawn "$udid" launchctl list)"
  if ! printf '%s\n' "$launchctl_out" | grep -qE "^[[:space:]]*${pid}[[:space:]]"; then
    echo "Error: App process ${pid} not found in simulator launchctl on ${label}" >&2
    exit 1
  fi

  echo "==> Verified ${label} app process (PID ${pid}) is alive after launch."
  xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
}

verify_launch "iPhone (${IPHONE_NAME})" "$IPHONE_UDID" "$IPHONE_STATE"
verify_launch "iPad (${IPAD_NAME})" "$IPAD_UDID" "$IPAD_STATE"

echo "==> CI validation passed cleanly!"
echo "    iPhone: ${IPHONE_NAME} [${IPHONE_UDID}]"
echo "    iPad:   ${IPAD_NAME} [${IPAD_UDID}]"
