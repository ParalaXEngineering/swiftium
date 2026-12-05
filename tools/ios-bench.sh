#!/bin/sh
# Runs the app-hosted SwiftiumDeviceBenchTests on an iPhone (dev plan P0.4).
# usage: tools/ios-bench.sh <device-id> <team-id> [corpus-relative path ...]
# Copies the files from SWIFTIUM_CORPUS (default resources/boards/) into the gitignored
# SwiftiumDeviceBenchTests/Corpus/ and lists them in Corpus/manifest.txt, which the
# bench reads to choose its files; then runs the bench tests on the device.
# Results are the "BENCH {json}" lines in the output.
# Default files: R1 and R2 (dev plan section 8); keep in sync with Reference in SwiftiumTestSupport.
set -eu
[ $# -ge 2 ] || { echo "usage: $0 <device-id> <team-id> [corpus-relative path ...]" >&2; exit 64; }
device=$1 team=$2
shift 2
[ $# -gt 0 ] || set -- \
    limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc \
    urukul/design/PCB/Urukul.PcbDoc

repo=$(cd "$(dirname "$0")/.." && pwd)
corpus=${SWIFTIUM_CORPUS:-$repo/resources/boards}
dest=$repo/SwiftiumDeviceBenchTests/Corpus
# Validate every input before replacing the previous benchmark selection.
for file; do
    case "$file" in
        ''|/*|..|../*|*/../*|*/..|manifest.txt|.gitkeep|*'
'*) echo "Expected a corpus-relative file path: $file" >&2; exit 64 ;;
    esac
    [ -f "$corpus/$file" ] || { echo "Missing corpus file: $corpus/$file" >&2; exit 66; }
done
mkdir -p "$dest"
find "$dest" -mindepth 1 ! -name .gitkeep -delete
for file; do
    mkdir -p "$dest/$(dirname "$file")"
    cp "$corpus/$file" "$dest/$file"
done
printf '%s\n' "$@" > "$dest/manifest.txt"

cd "$repo"
TEST_RUNNER_SWIFTIUM_COMMIT=$(git describe --always --dirty --abbrev=40) \
TEST_RUNNER_SWIFTIUM_BENCH_REQUIRED=1 \
DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer} \
    xcodebuild test -project "$repo/Swiftium.xcodeproj" -scheme 'Swiftium Benchmarks' \
    -destination "id=$device" -only-testing:SwiftiumDeviceBenchTests \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team"
