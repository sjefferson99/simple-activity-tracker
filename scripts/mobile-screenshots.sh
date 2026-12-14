#!/usr/bin/env bash
# Takes the README's phone screenshots on an Android emulator. See
# docs/SCREENSHOTS.md: the throwaway screenshot stack must be running and
# seeded (run scripts/screenshots.py once) first.
#
#   scripts/mobile-screenshots.sh                  # every image
#   scripts/mobile-screenshots.sh live_run history # only these
#
# Emulator only, so every image comes from the same screen size and a real
# phone is never used. ANDROID_SERIAL picks one if several are running.
set -euo pipefail

# Git Bash on Windows would otherwise rewrite the /sdcard/... paths given to adb.
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/../mobile"

# adb and flutter needn't be on PATH (on Windows they usually aren't): set ADB
# or FLUTTER, or the usual install places are tried.
find_tool() {
  local candidate
  for candidate in "$@"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      echo "$candidate"
      return
    fi
  done
}
windows_sdk=""
if [[ -n "${LOCALAPPDATA:-}" ]] && command -v cygpath > /dev/null; then
  windows_sdk="$(cygpath -u "$LOCALAPPDATA")/Android/Sdk"
fi
ADB="${ADB:-$(find_tool "$(command -v adb || true)" \
  "${ANDROID_HOME:+$ANDROID_HOME/platform-tools/adb}" \
  "${windows_sdk:+$windows_sdk/platform-tools/adb.exe}" \
  "$HOME/Library/Android/sdk/platform-tools/adb")}"
FLUTTER="${FLUTTER:-$(find_tool "$(command -v flutter || true)" /c/git/flutter/bin/flutter.bat)}"
if [[ -z "$ADB" || -z "$FLUTTER" ]]; then
  echo "Can't find adb or flutter: set ADB and FLUTTER to their paths." >&2
  exit 1
fi

serial="${ANDROID_SERIAL:-$("$ADB" devices | awk '$1 ~ /^emulator-/ && $2 == "device" { print $1; exit }')}"
if [[ -z "$serial" || "$serial" != emulator-* ]]; then
  echo "No Android emulator running. Start one first (docs/SCREENSHOTS.md)." >&2
  exit 1
fi
if [[ "$("$ADB" -s "$serial" shell getprop ro.kernel.qemu | tr -d '\r')" != "1" ]]; then
  echo "$serial isn't an emulator; refusing to install the screenshot build on it." >&2
  exit 1
fi

if ! curl -sf http://127.0.0.1:8099/healthz > /dev/null; then
  echo "The screenshot stack isn't running on 127.0.0.1:8099 (docs/SCREENSHOTS.md)." >&2
  exit 1
fi
# The app on the emulator reaches the stack as its own 127.0.0.1:8099.
"$ADB" -s "$serial" reverse tcp:8099 tcp:8099 > /dev/null

# The test saves each image in the app's own shared-storage folder. The app
# is kept running afterwards, since stopping it also uninstalls it, which
# would delete that folder; it's stopped once the images are pulled.
package=dev.sjefferson.simple_activity_tracker
device_dir=/sdcard/Android/data/$package/files/screenshots
"$ADB" -s "$serial" shell rm -rf "$device_dir"

# Stopped however the run ends, since --keep-app-running leaves it open.
trap '"$ADB" -s "$serial" shell am force-stop "$package"' EXIT

only="$(IFS=,; echo "$*")"
"$FLUTTER" drive \
  --driver=test_driver/screenshots.dart \
  --target=integration_test/screenshots_test.dart \
  --dart-define=SAT_SCREENSHOTS="$only" \
  --keep-app-running \
  -d "$serial"

mkdir -p ../docs/images/mobile
for png in $("$ADB" -s "$serial" shell ls "$device_dir" | tr -d '\r'); do
  "$ADB" -s "$serial" pull "$device_dir/$png" "../docs/images/mobile/$png" > /dev/null
  echo "docs/images/mobile/$png"
done
