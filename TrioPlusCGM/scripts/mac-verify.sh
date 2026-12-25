#!/bin/bash
# Trio++ CGM checks that need macOS/Xcode. iOS Simulator only: installs nothing on a
# phone, connects to no sensor, never talks to a pump, uploads nothing.
#
#   bash TrioPlusCGM/scripts/mac-verify.sh
#   WITH_GS1NATIVE=1 XDRIP_PLUS_CHECKOUT=/path/to/xdrip-plus bash TrioPlusCGM/scripts/mac-verify.sh
#   INTEGRATION_ROOT=/path/to/Integration WALNUT_ROOT=/path/to/Walnut bash TrioPlusCGM/scripts/mac-verify.sh
#   BUILD_TRIO_APP=1 bash TrioPlusCGM/scripts/mac-verify.sh     # also the unified Trio++ app, Release, unsigned
#
# Run from the Trio+ checkout root (or anywhere; paths are resolved from this file).
# Every step's result is decided by its exit status and, for xcodebuild, by the
# "** TEST/BUILD SUCCEEDED **" marker and a non-zero executed-test count; output never
# passes through a pipe that could hide a failure. A failed or skipped step does not
# stop later steps; the script exits non-zero if any step failed.
#
# Environment:
#   WITH_GS1NATIVE=1      install (or verify) the SHA-256-pinned GS1Native binary and require it in tests
#   XDRIP_PLUS_CHECKOUT   local xdrip-plus be10b6a checkout: provenance against source, port check, GS1Native copy
#   SIM_UDID              iOS Simulator to test on (default: first available iPhone)
#   INTEGRATION_ROOT      Integration checkout: also run `make trio` (app build, ad-hoc signed, Simulator) and `make trio-test`
#   WALNUT_ROOT           Walnut checkout for Integration (passed through)
#   MIN_FREE_GB           skip the package Xcode steps below this free disk space (default 5)
#   BUILD_TRIO_APP=1      build the Trio app (Trio.xcworkspace, scheme Trio: Trio+ Frosty with Walnut and the
#                         Trio++ CGM) in Release for a generic iPhone, unsigned, not installed; keeps Trio.app and
#                         a manifest in .build/artifacts/<UTC>. Needs initialized submodules (see below).
#   APP_MIN_FREE_GB       skip the app build below this free space (default 12; estimate for submodule-free
#                         DerivedData plus Swift packages; the actual need is only known after a first build)
#   KEEP_DERIVED=1        keep this script's DerivedData between steps (default: removed after each heavy
#                         step to fit small disks; only directories under TrioPlusCGM/.build are removed)
set -u
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
root=$(cd "$(dirname "$0")/.." && pwd)
trio_root=$(cd "$root/.." && pwd)
logs="$root/.build/mac-verify"
derived="$root/.build/xcode"
mkdir -p "$logs"
cd "$root" || exit 2
summary="$logs/summary.txt"
: > "$summary"
failures=0

record() { printf '%-28s %s\n' "$1" "$2" | tee -a "$summary"; }

# step NAME COMMAND... : runs the command with all output in $logs/NAME.log.
step() {
  local name=$1; shift
  local log="$logs/$name.log"
  echo "== $name"
  "$@" > "$log" 2>&1
  local rc=$?
  if [ $rc -eq 0 ]; then
    record "$name" "ok"
  else
    tail -n 40 "$log"
    record "$name" "FAILED (exit $rc, $log)"
    failures=$((failures + 1))
  fi
  return $rc
}

skip() { record "$1" "SKIPPED: $2"; }

# xcode_step NAME KIND COMMAND... : KIND is test or build; also checks the success marker and test count.
xcode_step() {
  local name=$1 kind=$2; shift 2
  local log="$logs/$name.log"
  echo "== $name"
  "$@" > "$log" 2>&1
  local rc=$?
  local marker="** TEST SUCCEEDED **"
  [ "$kind" = build ] && marker="** BUILD SUCCEEDED **"
  [ "$kind" = testbuild ] && marker="** TEST BUILD SUCCEEDED **"
  local detail=""
  if [ $rc -eq 0 ] && ! grep -qF "$marker" "$log"; then rc=97; detail="no '$marker' marker"; fi
  if [ $rc -eq 0 ] && [ "$kind" = test ]; then
    local executed
    executed=$(grep -Eo 'Executed [0-9]+ tests?' "$log" | tail -n 1 | grep -Eo '[0-9]+')
    if [ -z "$executed" ] || [ "$executed" -eq 0 ]; then rc=98; detail="no tests executed"; fi
    if grep -Eq 'with [1-9][0-9]* failures?' "$log"; then rc=99; detail="test failures reported"; fi
    [ $rc -eq 0 ] && detail="$(grep -E 'Executed [0-9]+ tests?' "$log" | tail -n 1 | sed 's/^[[:space:]]*//')"
  fi
  if [ $rc -eq 0 ]; then
    record "$name" "ok ${detail}"
  else
    grep -E 'error:|failed|FAILED' "$log" | tail -n 30
    record "$name" "FAILED (exit $rc${detail:+, $detail}, $log)"
    failures=$((failures + 1))
  fi
  return $rc
}

echo "Trio++ CGM mac checks — logs in $logs"
xcodebuild -version > "$logs/xcode-version.log" 2>&1 && record "xcode" "$(head -n 1 "$logs/xcode-version.log")"

free_space_gb() { df -g "$root" | awk 'NR==2 {print $4}'; }
# Removes only this script's own build products.
clean_derived() {
  [ "${KEEP_DERIVED:-0}" = 1 ] && return 0
  rm -rf "$root/.build/xcode" "$root/.build/xcode-hosted" "$root/.build/xcode-app"
}

# 0. Disk space: Xcode steps need several GB of derived data.
free_gb=$(free_space_gb)
min_gb=${MIN_FREE_GB:-5}
heavy=1
if [ -n "$free_gb" ] && [ "$free_gb" -lt "$min_gb" ]; then
  heavy=0
  record "disk" "only ${free_gb} GB free (< ${min_gb}); Xcode steps skipped"
else
  record "disk" "${free_gb:-?} GB free"
fi

# 1. Imported xDrip+ files match the pinned source (and the recorded patches).
if [ -n "${XDRIP_PLUS_CHECKOUT:-}" ]; then
  step provenance python3 -I scripts/check_provenance.py --source "$XDRIP_PLUS_CHECKOUT"
  step owner-test-port python3 -I scripts/port_owner_tests.py --source "$XDRIP_PLUS_CHECKOUT" --check
else
  step provenance python3 -I scripts/check_provenance.py
  skip owner-test-port "XDRIP_PLUS_CHECKOUT not set"
fi

# 1b. Dosing, pump-safety and reading-admission code is unchanged against the stage baseline.
step safety-unchanged python3 -I scripts/check_safety_unchanged.py ${WALNUT_ROOT:+--walnut "$WALNUT_ROOT"}

# 2. GS1Native: installed copy must match the lock exactly.
require_native=0
if [ "${WITH_GS1NATIVE:-0}" = 1 ]; then
  if [ -e Vendor/GS1Native ]; then
    step gs1native sh scripts/fetch-gs1native.sh --verify && require_native=1
  else
    step gs1native sh scripts/fetch-gs1native.sh "${XDRIP_PLUS_CHECKOUT:-}" && require_native=1
  fi
elif [ -e Vendor/GS1Native ]; then
  step gs1native sh scripts/fetch-gs1native.sh --verify && require_native=1
else
  skip gs1native "not installed (GS1 tests that need the V115G binary are skipped)"
fi

if [ $heavy = 1 ]; then
  # 3. Simulator.
  udid=${SIM_UDID:-}
  if [ -z "$udid" ]; then
    udid=$(xcrun simctl list devices available -j 2> "$logs/simctl.log" | python3 -I -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
for runtime in sorted(devices, reverse=True):
    if "iOS" not in runtime: continue
    for d in devices[runtime]:
        if d.get("isAvailable") and d["name"].startswith("iPhone"):
            print(d["udid"]); sys.exit()
')
  fi
  if [ -z "$udid" ]; then
    skip package-tests-simulator "no available iPhone simulator (set SIM_UDID)"
  else
    record "simulator" "$udid"
    # 4a. All package test targets compile for the iOS Simulator (plain SwiftPM scheme).
    xcode_step package-build-for-testing testbuild xcodebuild -scheme TrioPlusCGM-Package \
      -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
      COMPILER_INDEX_STORE_ENABLE=NO build-for-testing
    # 4b. Run them inside a host app that declares Bluetooth use (the drivers create CoreBluetooth
    #     managers; a process without NSBluetoothAlwaysUsageDescription is terminated by iOS).
    if command -v xcodegen > /dev/null 2>&1; then
      step test-host-project xcodegen generate --no-env --spec scripts/test-host/project.yml --project "$root/.build/test-host"
      xcode_step package-tests-simulator test env TEST_RUNNER_TRIOPLUS_REQUIRE_GS1NATIVE=$require_native \
        xcodebuild -project "$root/.build/test-host/TrioPlusCGMTestHost.xcodeproj" -scheme TrioPlusCGMHostedTests \
          -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$root/.build/xcode-hosted" \
          -parallel-testing-enabled NO CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= \
          COMPILER_INDEX_STORE_ENABLE=NO test
      log="$logs/package-tests-simulator.log"
      if [ -f "$log" ]; then
        if grep -q 'NSBluetoothAlwaysUsageDescription\|privacy-sensitive data' "$log"; then
          record "package-tests-cause" "a test process without a Bluetooth usage description was terminated"
        fi
        engine=$(grep -Eo 'GS1 engine: [^"]*' "$log" | head -n 1)
        record "gs1-engine" "${engine:-not reported}"
        record "skipped-tests" "$(grep -Ec "Test Case .* skipped|Test skipped" "$log")"
      fi
    else
      skip package-tests-simulator "xcodegen not installed (brew install xcodegen); tests only compiled"
    fi
  fi
  clean_derived

  # 5. Release build for a device (not signed, not installed): the lifetime experiment and the
  #    Debug transport seams must not exist in it.
  xcode_step package-release-device build xcodebuild -scheme XDripDrivers -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
    COMPILER_INDEX_STORE_ENABLE=NO build
  object=$(find "$derived/Build" -path '*Release-iphoneos*' -name 'XDripDrivers.o' 2> /dev/null | head -n 1)
  if [ -n "$object" ]; then
    seams=$(nm "$object" 2> /dev/null | grep -Ec 'configureLifetimeTest|lifetimeTestWrite|beginLifetimeTest' || true)
    if [ "$seams" = 0 ]; then record "release-seams" "ok (no Debug lifetime seams in $object)"
    else record "release-seams" "FAILED ($seams Debug seam symbols in Release)"; failures=$((failures + 1)); fi
  else
    skip release-seams "Release object not found"
  fi
  clean_derived

  # 6. Trio app with the module (Integration host): Simulator build, ad-hoc signature only, and host tests.
  if [ -n "${INTEGRATION_ROOT:-}" ]; then
    step integration-app-build env TRIO_SOURCE_ROOT="$trio_root" ${WALNUT_ROOT:+WALNUT_ROOT="$WALNUT_ROOT"} make -C "$INTEGRATION_ROOT" trio
    xcode_step integration-host-tests test env TRIO_SOURCE_ROOT="$trio_root" ${WALNUT_ROOT:+WALNUT_ROOT="$WALNUT_ROOT"} \
      WALNUT_TEST_LOG_PATH="$logs/integration-host-tests.xcodebuild.log" \
      sh -c 'make -C "$1" trio-test && cat "$2" "$2.audit"' _ "$INTEGRATION_ROOT" "$logs/integration-host-tests.xcodebuild.log"
  else
    skip integration-app-build "INTEGRATION_ROOT not set"
    skip integration-host-tests "INTEGRATION_ROOT not set"
  fi
else
  skip xcode "low disk space"
fi

# 7. The unified Trio++ app: Trio+ Frosty target with Walnut and the Trio++ CGM, Release, generic iPhone,
#    not signed, not installed. The .app and its manifest are kept as the build artifact.
if [ "${BUILD_TRIO_APP:-0}" = 1 ]; then
  app_min=${APP_MIN_FREE_GB:-12}
  free_gb=$(free_space_gb)
  missing=$(git -C "$trio_root" submodule status 2> /dev/null | grep -c '^-' || true)
  if [ "$missing" != 0 ]; then
    skip trio-app-release "$missing submodule(s) not initialized. Walnut from the local checkout, no network: git -C \"$trio_root\" submodule init && git -C \"$trio_root\" config submodule.Walnut.url \"\${WALNUT_ROOT:-<Walnut 5617406>}\" && git -C \"$trio_root\" -c protocol.file.allow=always submodule update Vendor/Walnut; the others (LoopKit and the device kits, pinned by Trio+) need their sources: git -C \"$trio_root\" submodule update --init --recursive"
  elif [ -n "$free_gb" ] && [ "$free_gb" -lt "$app_min" ]; then
    skip trio-app-release "only ${free_gb} GB free (< ${app_min}); set APP_MIN_FREE_GB to try anyway"
  else
    if [ -e Vendor/GS1Native ]; then record "trio-app-gs1native" "present (GS1 glucose available)"
    else record "trio-app-gs1native" "absent: the app builds with the fallback; GS1 shows no glucose"; fi
    xcode_step trio-app-release build xcodebuild -workspace "$trio_root/Trio.xcworkspace" -scheme Trio \
      -configuration Release -destination 'generic/platform=iOS' -derivedDataPath "$root/.build/xcode-app" \
      -clonedSourcePackagesDirPath "$root/.build/spm-packages" -onlyUsePackageVersionsFromResolvedFile \
      CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
      PROVISIONING_PROFILE_SPECIFIER= COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build
    app=$(find "$root/.build/xcode-app/Build/Products/Release-iphoneos" -maxdepth 1 -name 'Trio.app' 2> /dev/null | head -n 1)
    if [ -n "$app" ]; then
      out="$root/.build/artifacts/$(date -u +%Y%m%dT%H%M%SZ)"
      mkdir -p "$out" && ditto "$app" "$out/Trio.app"
      step trio-app-manifest python3 -I scripts/app_manifest.py --app "$out/Trio.app" --trio-root "$trio_root" \
        --output "$out/manifest.json"
      record "trio-app-artifact" "$out/Trio.app (unsigned; not installed)"
    else
      skip trio-app-manifest "no Trio.app produced"
    fi
    clean_derived
  fi
else
  skip trio-app-release "BUILD_TRIO_APP not set"
fi

echo
echo "Summary ($summary):"
cat "$summary"
if [ $failures -gt 0 ]; then echo "$failures step(s) FAILED"; exit 1; fi
echo "No failed steps (check SKIPPED lines before calling anything verified)."
