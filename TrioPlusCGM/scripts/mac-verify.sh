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
#   WITH_GS1NATIVE=1      install the pinned binary from the local xDrip checkout if absent.
#                         Verification always requires GS1Native, including all 39 native-only tests.
#   XDRIP_PLUS_CHECKOUT   local xdrip-plus be10b6a checkout: provenance against source, port check, GS1Native copy
#   SIM_UDID              iOS Simulator to test on (default: first available iPhone)
#   INTEGRATION_ROOT      Integration checkout: also run `make trio` (app build, ad-hoc signed, Simulator) and `make trio-test`
#   WALNUT_ROOT           Walnut checkout for Integration (passed through)
#   MIN_FREE_GB           fail package verification below this free disk space (default 5)
#   BUILD_TRIO_APP=1      build the Trio app (Trio.xcworkspace, scheme Trio: Trio+ Frosty with Walnut and the
#                         Trio++ CGM) in Release for a generic iPhone, unsigned, not installed; keeps Trio.app and
#                         a manifest in .build/artifacts/<UTC>. Needs initialized submodules (see below).
#   APP_MIN_FREE_GB       fail the app build below this free space (default 12; estimate for submodule-free
#                         DerivedData plus Swift packages; the actual need is only known after a first build)
#   KEEP_DERIVED=1        keep this script's DerivedData between steps (default: removed after each heavy
#                         step to fit small disks; only directories under TrioPlusCGM/.build are removed)
set -u
umask 077
export CI=true GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 SKIP_RELEASE_NOTES=1
unset GH_PAT GITHUB_TOKEN
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
root=$(cd "$(dirname "$0")/.." && pwd)
trio_root=$(cd "$root/.." && pwd)
local_xdrip="$trio_root/../../Sources/xdrip-plus"
if [ -z "${XDRIP_PLUS_CHECKOUT:-}" ] && [ -d "$local_xdrip" ]; then
  XDRIP_PLUS_CHECKOUT="$local_xdrip"
fi
logs="$root/.build/mac-verify"
derived="$root/.build/xcode"
mkdir -p "$logs"
cd "$root" || exit 2
# Serialize invocations that share the same DerivedData and logs.
exec 9>"$logs/verify.lock"
python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' || {
  echo "Another mac-verify run owns $logs" >&2
  exit 1
}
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
fail_step() { record "$1" "FAILED: $2"; failures=$((failures + 1)); }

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
    local executed passed
    executed=$(grep -Eo 'Executed [0-9]+ tests?' "$log" | tail -n 1 | grep -Eo '[0-9]+')
    if [ -z "$executed" ] || [ "$executed" -eq 0 ]; then rc=98; detail="no tests executed"; fi
    if grep -Eiq 'with [1-9][0-9]* failures?|Test Case .* (skipped|failed)|Test skipped|[1-9][0-9]* (tests? )?skipped' "$log"; then
      rc=99; detail="test failures or skips reported"
    fi
    if [ $rc -eq 0 ]; then
      # XCTest and simulator logs interleave. A timestamp can precede "Test Case" on a line.
      passed=$(grep -Ec 'Test Case .* passed' "$log" || true)
      if [ "$name" = package-tests-simulator ]; then
        local bundle
        bundle=$(grep -E '\.xcresult$' "$log" | tail -n 1 | sed 's/^[[:space:]]*//')
        if ! passed=$(xcrun xcresulttool get test-results summary --path "$bundle" |
          python3 -IB -c 'import json,sys
s=json.load(sys.stdin)
if s["result"]!="Passed" or any(s[k] for k in ("failedTests","skippedTests","expectedFailures")) or not s["passedTests"]==s["totalTestCount"]>0:
    sys.exit(1)
print(s["passedTests"])'); then
          rc=98; detail="incomplete or unsuccessful XCTest result bundle"
        fi
      fi
      [ $rc -eq 0 ] && detail="${passed:-0} XCTest cases passed, 0 failures, 0 skipped"
    fi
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
  for directory in "$@"; do rm -rf "$root/.build/$directory"; done
}

# 0. Disk space: Xcode steps need several GB of derived data.
free_gb=$(free_space_gb)
min_gb=${MIN_FREE_GB:-5}
heavy=1
if [ -n "$free_gb" ] && [ "$free_gb" -lt "$min_gb" ]; then
  heavy=0
  fail_step disk "only ${free_gb} GB free (< ${min_gb}); Xcode steps skipped"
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

# 1b. Build 46 host boundaries, both Walnut checkouts and the staged gitlink.
step safety-unchanged python3 -IB scripts/check_safety_unchanged.py ${WALNUT_ROOT:+--walnut "$WALNUT_ROOT"} || exit 1

# 2. GS1Native: installed copy must match the lock exactly.
if [ ! -e Vendor/GS1Native ] && [ "${WITH_GS1NATIVE:-0}" = 1 ] && [ -n "${XDRIP_PLUS_CHECKOUT:-}" ]; then
  step gs1native-install sh scripts/fetch-gs1native.sh "$XDRIP_PLUS_CHECKOUT" || exit 1
fi
step gs1native sh scripts/fetch-gs1native.sh --verify || exit 1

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
    fail_step package-tests-simulator "no available iPhone simulator (set SIM_UDID)"
  else
    record "simulator" "$udid"
    # 4a. All package test targets compile for the iOS Simulator (plain SwiftPM scheme).
    xcode_step package-build-for-testing testbuild xcodebuild -scheme TrioPlusCGM-Package \
      -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
      COMPILER_INDEX_STORE_ENABLE=NO build-for-testing
    # 4b. Run them inside a host app that declares Bluetooth use (the drivers create CoreBluetooth
    #     managers; a process without NSBluetoothAlwaysUsageDescription is terminated by iOS).
    if command -v xcodegen > /dev/null 2>&1; then
      step test-host-project xcodegen generate --no-env --spec scripts/test-host/project.yml --project "$root/.build/test-host" &&
      xcode_step package-tests-simulator test env TEST_RUNNER_TRIOPLUS_REQUIRE_GS1NATIVE=1 \
        xcodebuild -project "$root/.build/test-host/TrioPlusCGMTestHost.xcodeproj" -scheme TrioPlusCGMHostedTests \
          -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$root/.build/xcode-hosted" \
          -parallel-testing-enabled NO CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= \
          COMPILER_INDEX_STORE_ENABLE=NO test &&
      if step native-tests python3 -IB scripts/test-host/verify_tests.py "$logs/package-tests-simulator.log"; then
        record gs1-engine "GS1 engine: GS1Native"
        record GS1IntegrationTests "39/39 native-dependent tests passed"
        record skipped-tests 0
      fi
    else
      fail_step package-tests-simulator "xcodegen not installed; tests only compiled"
    fi
  fi
  clean_derived xcode xcode-hosted

  # 5. Release build for a device (not signed, not installed): the lifetime experiment and the
  #    Debug transport seams must not exist in it.
  xcode_step package-release-device build xcodebuild -scheme XDripDrivers -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
    COMPILER_INDEX_STORE_ENABLE=NO build
  object=$(find "$derived/Build" -path '*Release-iphoneos*' -name 'XDripDrivers.o' 2> /dev/null | head -n 1)
  if [ -n "$object" ]; then
    if ! nm "$object" > "$logs/driver-symbols.log" 2>&1; then
      fail_step release-symbols "nm failed"
    fi
    seams=$(grep -Ec 'configureLifetimeTest|lifetimeTestWrite|beginLifetimeTest|aidexTestSubmit' "$logs/driver-symbols.log" || true)
    if [ "$seams" = 0 ]; then record "release-seams" "ok (no Debug lifetime seams in $object)"
    else record "release-seams" "FAILED ($seams Debug seam symbols in Release)"; failures=$((failures + 1)); fi
  else
    fail_step release-seams "Release object not found"
  fi
  clean_derived xcode

  # 6. Trio app with the module (Integration host): Simulator build, ad-hoc signature only, and host tests.
  if [ -n "${INTEGRATION_ROOT:-}" ]; then
    export WALNUT_SIMULATOR_UDID="${WALNUT_SIMULATOR_UDID:-$udid}"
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
  modules=$(git -C "$trio_root" submodule status) || exit 1
  if [ "$(grep -c '^ ' <<< "$modules")" -ne 18 ] || grep -qE '^[-+U]' <<< "$modules"; then
    fail_step trio-app-release "missing, conflicted or unpinned Trio submodules"
  elif [ -n "$free_gb" ] && [ "$free_gb" -lt "$app_min" ]; then
    fail_step trio-app-release "only ${free_gb} GB free (< ${app_min})"
  else
    cache=${TRIO_PACKAGES_CACHE:-"$trio_root/../../../Trio-1.1.0/worktrees/integration-trio-plus-29-2026-12-01/.work/trio-packages"}
    if [ ! -e "$root/.build/spm-packages" ] && [ -d "$cache/checkouts" ] && [ -d "$cache/repositories" ]; then
      step seed-app-packages /bin/cp -cR "$cache" "$root/.build/spm-packages" || exit 1
    fi
    # The shared Run scheme enables Thread Sanitizer, unsupported for physical iOS targets.
    if xcode_step trio-app-release build xcodebuild -workspace "$trio_root/Trio.xcworkspace" -scheme TrioCGMRelease \
      -configuration Release -enableThreadSanitizer NO -destination 'generic/platform=iOS' -derivedDataPath "$root/.build/xcode-app" \
      -clonedSourcePackagesDirPath "$root/.build/spm-packages" -onlyUsePackageVersionsFromResolvedFile \
      -disableAutomaticPackageResolution -skipPackageUpdates \
      CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
      PROVISIONING_PROFILE_SPECIFIER= COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
      CI=true SKIP_RELEASE_NOTES=1 CURRENT_PROJECT_VERSION=46 APP_BUILD_NUMBER=46 MARKETING_VERSION=1.1.0 \
      ENABLE_THREAD_SANITIZER=NO BUNDLE_IDENTIFIER=org.d3xr.apex.trio APP_DISPLAY_NAME=Trio+ \
      APP_URL_SCHEME=TrioWalnut TRIO_APP_GROUP_ID=group.org.d3xr.apex.trio APP_GROUP_ID=group.org.d3xr.apex.trio \
      ONLY_ACTIVE_ARCH=YES build; then
      app="$root/.build/xcode-app/Build/Products/Release-iphoneos/Trio.app"
      out="$root/.build/artifacts/$(date -u +%Y%m%dT%H%M%SZ)"
      if [ ! -d "$app" ]; then
        fail_step trio-app-manifest "no Trio.app produced"
      elif ! mkdir -p "$root/.build/artifacts" || ! mkdir "$out" || ! ditto "$app" "$out/Trio.app"; then
        fail_step trio-app-artifact "could not preserve Trio.app"
      elif step trio-app-manifest python3 -IB scripts/app_manifest.py --app "$out/Trio.app" --trio-root "$trio_root" \
        --output "$out/manifest.json"; then
        record trio-app-artifact "$out/Trio.app (unsigned; not installed)"
      fi
    fi
    clean_derived xcode-app
  fi
else
  skip trio-app-release "BUILD_TRIO_APP not set"
fi

echo
echo "Summary ($summary):"
cat "$summary"
if [ $failures -gt 0 ]; then echo "$failures step(s) FAILED"; exit 1; fi
echo "No failed steps (check SKIPPED lines before calling anything verified)."
