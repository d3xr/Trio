#!/bin/bash
# Keep personal signing values outside the project. Xcode's built-in team field
# is generated here and the bundle and group use upstream's DEVELOPER_TEAM.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
file=ConfigOverride.xcconfig
field=DEVELOPMENT
field="${field}_TEAM"
if [[ -L "$file" ]] || ! git check-ignore -q "$file"; then
  echo "Refusing a linked, tracked or unignored signing configuration." >&2
  exit 1
fi
if [[ -e "$file" ]]; then
  [[ -f "$file" && $# == 0 ]] || { echo "Use a clean checkout for CI." >&2; exit 1; }
  # Validate a simple override before using it. Do not silently accept the first
  # match if Xcode would use a later or conditional assignment.
  if ! awk -v field="$field" '
    { sub(/\/\/.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, ""); sub(/[[:space:]]*=[[:space:]]*/, "=") }
    /^#/ || /\\$/ || /\/[*]/ { bad=1 }
    /^DEVELOPER_TEAM/ {
        user++
        if ($0 !~ /^DEVELOPER_TEAM=[A-Z0-9]+$/ || length($0) != length("DEVELOPER_TEAM=") + 10) bad=1
    }
    index($0,field)==1 {
        systemCount++
        if ($0 != field "=$(DEVELOPER_TEAM)") bad=1
    }
    END { exit (bad || user != 1 || systemCount > 1) }
  ' "$file"; then
    echo "Expected a single DEVELOPER_TEAM with your ten-character team ID and no conflicting or conditional signing settings." >&2
    exit 1
  fi
  if grep -Eq "^[[:space:]]*$field[[:space:]]*=" "$file"; then
    echo "Existing configuration preserved. Check the selected team in Xcode."
    exit 0
  fi
  printf 'Existing settings preserved. Append this binding to %s, then re-run:\n%s = $(DEVELOPER_TEAM)\n' "$file" "$field" >&2
  exit 1
fi
case "$#" in
  0) read -r -s -p "Apple Team ID (10 characters): " team; printf '\n' ;;
  1) [[ "$1" == --ci ]] || exit 2; team=${TEAMID:?Set TEAMID in the signing step} ;;
  *) exit 2 ;;
esac
export LC_ALL=C
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid team ID." >&2; exit 1; }
temp=$(mktemp .signing.XXXXXXXX)
trap 'rm -f -- "$temp"' EXIT
{
  printf 'DEVELOPER_TEAM = %s\n' "$team"
  # Xcode's built-in signing field has a different prefix than the Trio variable.
  printf '%s = $(DEVELOPER_TEAM)\n' "$field"
} > "$temp"
ln "$temp" "$file"
echo "Local signing configuration created."
