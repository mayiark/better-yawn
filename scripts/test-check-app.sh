#!/bin/bash
# Breaks the link between Yawn and its helper on purpose, and expects check-app.sh to notice. Runs and installs nothing.
#   scripts/test-check-app.sh <Yawn.app>
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd -P)
source "$scripts/app.conf"
[ $# -eq 1 ] && [ -d "$1" ] || { echo "usage: scripts/test-check-app.sh <Yawn.app>" >&2; exit 2; }
lab=$(mktemp -d)
trap 'rm -rf "$lab"' EXIT
app=$lab/Yawn.app
failures=0

fresh() { rm -rf "$lab/Yawn.app"; ditto "$1" "$app"; }
sign() { codesign --force --sign - --options "$1" --identifier "$2" "$3" 2>/dev/null; }
# The rest of the app stays valid, so the helper check must be the only one that fails.
expect() {   # what was done, the only complaint allowed
    local complaints; complaints=$("$scripts/check-app.sh" "$app" | grep FAIL | sed 's/^ *FAIL *//')
    if [ "$complaints" = "$2" ]; then echo "  ok    $1"; else echo "  FAIL  $1, but it said: ${complaints:-nothing}"; failures=$((failures + 1)); fi
}

fresh "$1"
expect "untouched app passes" ""

fresh "$1"; perl -pi -e 's/__yawn_helper/__yawn_nobody/g' "$app/Contents/MacOS/Yawn"; sign runtime "$BUNDLE_ID" "$app"
expect "missing hash is noticed" "Yawn holds no helper hash, so it would refuse to install the helper"

wrong="Yawn's helper hash doesn't match the helper inside the app"
hash=$(shasum -a 256 < "$1/Contents/MacOS/YawnHelper" | cut -d ' ' -f 1)
fresh "$1"; perl -pi -e "s/$hash/'0' x 64/ge" "$app/Contents/MacOS/Yawn"; sign runtime "$BUNDLE_ID" "$app"
expect "wrong hash is noticed" "$wrong"

fresh "$1"; sign runtime,kill "$HELPER_ID" "$app/Contents/MacOS/YawnHelper"; sign runtime "$BUNDLE_ID" "$app"
expect "helper signed again after its hash was taken is noticed" "$wrong"

echo
if [ $failures -eq 0 ]; then echo "All checker tests passed."; else echo "$failures failed."; exit 1; fi
