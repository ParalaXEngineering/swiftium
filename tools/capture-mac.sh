#!/bin/bash
# Capture website screenshots from the real Mac app via one XCUITest (SwiftiumUITests/MacCaptureTests).
#
# Usage:  tools/capture-mac.sh [capture-dir]
#   capture-dir: folder holding the limesdr-usb-1v4 copy (default: SWIFTIUM_CAPTURE_DIR, else
#   ~/Documents/ParalaX/Projects/Sources/Swiftium-mac-check-T21).
# Output: tools/captures/macos/NN-name.png (git-ignored), the app window at @2x.
# Kills any running Swiftium and clears its saved window state first (a saved frame or state can
# bring the app back with no window). Don't drive the Mac while it runs: a non-key window swallows clicks.
set -euo pipefail

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$REPO_ROOT/tools/captures/macos"
RESULT="${TMPDIR:-/tmp}/swiftium-capture-mac.xcresult"
EXPORT="${TMPDIR:-/tmp}/swiftium-capture-mac-out"
BID="engineering.paralax.Swiftium"
export TEST_RUNNER_SWIFTIUM_CAPTURE_DIR="${1:-${SWIFTIUM_CAPTURE_DIR:-$HOME/Documents/ParalaX/Projects/Sources/Swiftium-mac-check-T21}}"

# Optional other board for the project shots (see MacCaptureTests): SWIFTIUM_CAPTURE_PROJECT, _SHEET, _BOARD, _OUTJOB;
# SWIFTIUM_CAPTURE_ONLY=name,name takes only those shots.
for v in PROJECT SHEET BOARD OUTJOB ONLY; do n="SWIFTIUM_CAPTURE_$v"; [ -n "${!n:-}" ] && export "TEST_RUNNER_$n=${!n}"; done

echo "==> Cleaning up any running instance / saved window state"
pkill -9 -x Swiftium 2>/dev/null || true
sleep 1
rm -rf ~/Library/"Saved Application State"/"$BID.savedState" ~/Library/Containers/"$BID"/Data/Library/"Saved Application State" 2>/dev/null || true
# SwiftUI also keeps the last window frame in the preferences ("NSWindow Frame ..."), and it wins over the default size.
python3 -c 'import plistlib,os,sys; print("\n".join(k for k in plistlib.load(open(os.path.expanduser("~/Library/Preferences/"+sys.argv[1]+".plist"),"rb")) if k.startswith("NSWindow Frame")))' "$BID" 2>/dev/null \
  | while IFS= read -r key; do [ -n "$key" ] && defaults delete "$BID" "$key" >/dev/null 2>&1 || true; done || true

echo "==> Running capture UI test (macOS) on $TEST_RUNNER_SWIFTIUM_CAPTURE_DIR"
rm -rf "$RESULT"
xcodebuild test \
  -project "$REPO_ROOT/Swiftium.xcodeproj" -scheme Swiftium \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:SwiftiumUITests/MacCaptureTests/testCaptureMacShots \
  -derivedDataPath "${SWIFTIUM_CAPTURE_DERIVED:-$HOME/Library/Developer/Xcode/DerivedData/Swiftium-capture}" \
  -resultBundlePath "$RESULT"

echo "==> Exporting screenshots to $OUT_DIR"
rm -rf "$EXPORT" "$OUT_DIR"; mkdir -p "$OUT_DIR"
xcrun xcresulttool export attachments --path "$RESULT" --output-path "$EXPORT" >/dev/null

python3 - "$EXPORT" "$OUT_DIR" <<'PY'
import json, os, shutil, sys
export, out = sys.argv[1], sys.argv[2]
names = ["01-start-page", "02-schematic", "03-pcb-2d", "04-pcb-3d", "05-library",
         # the user help images (docs/user/img/<name>.png)
         "getting-started-1", "index-1", "schematic-1", "pcb-1", "pcb-2", "workspace-and-commands-1", "workspace-and-commands-2",
         "outputs-1", "libraries-and-catalogs-1", "projects-and-templates-1"]
if os.environ.get("SWIFTIUM_CAPTURE_ONLY"): names = [n for n in names if n in os.environ["SWIFTIUM_CAPTURE_ONLY"].split(",")]
n = 0
for t in json.load(open(os.path.join(export, "manifest.json"))):
    for a in t.get("attachments", []):
        key = a.get("suggestedHumanReadableName", "").split("_")[0]  # the shot name, then the xcresult's own suffix
        if key in names:
            shutil.copy(os.path.join(export, a["exportedFileName"]), os.path.join(out, key + ".png"))
            n += 1
print(f"    wrote {n} screenshots")
if n != len(names):
    raise SystemExit(f"expected {len(names)} screenshots, got {n}: the UI test skipped a shot (missing capture dir?)")
PY

for f in "$OUT_DIR"/*.png; do
  echo "    $(basename "$f") $(sips -g pixelWidth -g pixelHeight "$f" | awk '/pixel/{printf "%s ", $2}')"
done
echo "==> Done: $OUT_DIR (window shots are 2x the window size; 1280x800 default = 2560x1600)"
