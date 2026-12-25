#!/bin/bash
# Writes the signed feed that tells every installed Yawn about a new version. sign-update.sh and the update test use it.
# Run it by hand only for a release that brings a new key, because installed copies only accept that one if the old key
# signed it.
#   scripts/make-feed.sh <zip> <address of the zip> <feed to write> <how sign_update finds the key...>
set -euo pipefail

zip=$1 address=$2 feed=$3; shift 3
sign_update=$(cd "$(dirname "$0")/.." && pwd -P)/.build/sparkle/bin/sign_update
app=$(unzip -Z1 "$zip" | sed -n '1s|/.*||p')
value() { unzip -p "$zip" "$app/Contents/Info.plist" | plutil -extract "$1" raw -o - -; }
signature=$("$sign_update" "$@" "$zip")     # sparkle:edSignature="..." length="..."

cat > "$feed" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel>
        <title>${app%.app}</title>
        <sparkle:bundleIdentifier>$(value CFBundleIdentifier)</sparkle:bundleIdentifier>
        <item>
            <title>$(value CFBundleShortVersionString)</title>
            <sparkle:version>$(value CFBundleVersion)</sparkle:version>
            <sparkle:minimumSystemVersion>$(value LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
            <enclosure url="$address" type="application/octet-stream" $signature />
        </item>
    </channel>
</rss>
XML
"$sign_update" "$@" "$feed" >/dev/null
"$sign_update" "$@" --verify "$feed"
