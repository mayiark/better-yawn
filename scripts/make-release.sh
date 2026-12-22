#!/bin/bash
# Builds Yawn and packs it for GitHub Releases.
#   scripts/make-release.sh
# Makes .build/package/Yawn-<version>.zip, a .sha256 file beside it, and install.sh for that exact zip.
# All three belong in a GitHub release tagged v<version>.
# The same source, Xcode and project folder give the same zip.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
source "$root/scripts/app.conf"
out=$root/.build/package
zip=Yawn-$VERSION.zip

"$root/scripts/make-app.sh"

cd "$out"
rm -f "$zip" "$zip.sha256"
# Fixed dates, a fixed order and no Mac-only extras, so the zip only changes when the app does.
# Both commands need UTC, or the dates would give away the builder's time zone.
TZ=UTC find Yawn.app -exec touch -h -t 202601010000 {} +
find Yawn.app | LC_ALL=C sort | TZ=UTC zip -q -X -y "$zip" -@
shasum -a 256 "$zip" > "$zip.sha256"

sed -e "s/@VERSION@/$VERSION/" -e "s/@SHA256@/$(cut -d ' ' -f 1 "$zip.sha256")/" "$root/scripts/install.sh" > install.sh

# The same checks again, on what people will really download.
report=$("$root/scripts/check-app.sh" "$zip") || { echo "$report"; exit 1; }
echo "Zip: ${report##*$'\n'}"
echo "Packed $out/$zip"
cat "$zip.sha256"
