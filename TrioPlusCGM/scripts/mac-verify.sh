#!/bin/sh
# Trio++ CGM checks that need macOS/Xcode. Does not install anything on a phone,
# does not connect to sensors and never talks to a pump.
#
#   sh TrioPlusCGM/scripts/mac-verify.sh            # package tests + iOS Simulator build of the package
#   WITH_GS1NATIVE=1 sh TrioPlusCGM/scripts/mac-verify.sh   # also link the pinned GS1Native binary
#
# Run from the Trio+ checkout root. Logs go to TrioPlusCGM/.build/mac-verify/.
set -eu
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
root=$(cd "$(dirname "$0")/.." && pwd)
logs="$root/.build/mac-verify"
mkdir -p "$logs"
cd "$root"

python3 -I scripts/check_provenance.py | tee "$logs/provenance.log"

if [ "${WITH_GS1NATIVE:-0}" = 1 ] && [ ! -e Vendor/GS1Native ]; then
  sh scripts/fetch-gs1native.sh "${XDRIP_PLUS_CHECKOUT:-}" | tee "$logs/gs1native.log"
fi

# 1. Package unit tests on macOS (real CoreBluetooth is linked but never powered on by the tests).
swift test 2>&1 | tee "$logs/swift-test-macos.log"

# 2. The package for the iOS Simulator, as Xcode links it into Trio.
for scheme in TrioPlusCGMCore XDripDrivers; do
  xcodebuild -scheme "$scheme" -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$root/.build/xcode" build 2>&1 | tee "$logs/xcodebuild-$scheme.log" | tail -3
done
echo "TrioPlusCGM mac checks finished; logs in $logs"
