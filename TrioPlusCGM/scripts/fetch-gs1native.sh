#!/bin/sh
# Copies the prebuilt GS1Native.xcframework (Kotlin/Native port of the community
# GS1 V1.1.5G calculation, GPL-3.0) into TrioPlusCGM/Vendor/GS1Native after
# verifying every file against scripts/gs1native.lock.json. The binary is not
# kept in Git. Without it, the GS1 source builds but never publishes glucose.
#
# Usage: scripts/fetch-gs1native.sh [path-to-xdrip-plus-checkout]
#        scripts/fetch-gs1native.sh --verify    # check an installed copy against the lock
# Without an argument a shallow clone of the pinned commit is made in a temp dir.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
lock="$here/scripts/gs1native.lock.json"
verify() {
python3 -I - "$lock" "$1" <<'PY'
import hashlib, json, os, sys
lock = json.load(open(sys.argv[1])); base = sys.argv[2]
expected = lock['files']
actual = {}
for d, _, fs in os.walk(os.path.join(base, 'GS1Native.xcframework')):
    for f in fs:
        p = os.path.join(d, f); actual[os.path.relpath(p, base)] = hashlib.sha256(open(p, 'rb').read()).hexdigest()
for f in ['LICENSE.txt', 'NOTICE.md']:
    p = os.path.join(base, f)
    if os.path.exists(p): actual[f] = hashlib.sha256(open(p, 'rb').read()).hexdigest()
if actual != expected:
    missing = set(expected) - set(actual); extra = set(actual) - set(expected)
    changed = [k for k in expected if k in actual and actual[k] != expected[k]]
    sys.exit(f'GS1Native does not match the lock: missing={sorted(missing)} extra={sorted(extra)} changed={changed}')
print(f'GS1Native matches the lock ({len(expected)} files)')
PY
}
if [ "${1:-}" = "--verify" ]; then verify "$here/Vendor/GS1Native"; exit 0; fi
commit=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['commit'])" "$lock")
src=${1:-}
tmp=
if [ -z "$src" ]; then
  tmp=$(mktemp -d)
  git -c core.hooksPath=/dev/null init -q "$tmp"
  git -C "$tmp" -c core.hooksPath=/dev/null fetch -q --depth 1 https://github.com/d3xr/xdrip-plus "$commit"
  git -C "$tmp" -c core.hooksPath=/dev/null sparse-checkout set --no-cone /Vendor/GS1Native/
  git -C "$tmp" -c core.hooksPath=/dev/null checkout -q --detach FETCH_HEAD
  src=$tmp
fi
dest="$here/Vendor/GS1Native"
if [ -e "$dest" ]; then echo "Refusing to overwrite $dest" >&2; exit 1; fi
verify "$src/Vendor/GS1Native"
mkdir -p "$dest"
cp -R "$src/Vendor/GS1Native/GS1Native.xcframework" "$dest/"
cp "$src/Vendor/GS1Native/LICENSE.txt" "$src/Vendor/GS1Native/NOTICE.md" "$dest/"
[ -n "$tmp" ] && rm -rf "$tmp"
verify "$dest"
echo "GS1Native installed at $dest (commit $commit)"
