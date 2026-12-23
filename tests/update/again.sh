#!/bin/bash
# Proves that Yawn looks again soon when it had no internet, and doesn't when GitHub had nothing for it.
#   tests/update/again.sh
# It uses Yawn's own Updates.swift, a throwaway key and a feed on this Mac. Opens no app and installs nothing.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd -P)
here=$root/tests/update id=sh.starlit.yawn.look-again-test program=yawn-look-again-test
sparkle=$root/.build/sparkle/Sparkle.xcframework/macos-arm64_x86_64
"$root/scripts/get-sparkle.sh"

work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/yawn-again.XXXXXX")" && pwd -P)
server= failures=0
forget() { local name; for name in $id $program; do defaults delete $name 2>/dev/null || true; rm -rf "$HOME/Library/Caches/$name" "$HOME/Library/HTTPStorages/$name" "$HOME/Library/Preferences/$name.plist"; done; }
stop_server() { [ -z "$server" ] || { kill "$server" && wait "$server"; } 2>/dev/null || true; server=; }
trap 'stop_server; forget; rm -rf "$work"' EXIT

swiftc -O "$here/tools.swift" -o "$work/tools"
cp "$here/again.swift" "$work/main.swift"
swiftc -swift-version 6 -O -D UPDATES -module-name Again -F "$sparkle" -Xlinker -rpath -Xlinker "$sparkle" \
    "$work/main.swift" "$root/Sources/Yawn/Updates.swift" -o "$work/$program"
port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')

# Not called .app, so nothing could ever open it.
mkdir -p "$work/pretend/Contents" "$work/web"
cat > "$work/pretend/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>CFBundleIdentifier</key><string>$id</string>
	<key>CFBundleName</key><string>Pretend</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1.0</string>
	<key>SUFeedURL</key><string>http://127.0.0.1:$port/appcast.xml</string>
	<key>SUPublicEDKey</key><string>$("$work/tools" key "$work/key")</string>
	<key>SUEnableAutomaticChecks</key><true/>
	<key>SUAutomaticallyUpdate</key><true/>
	<key>SURequireSignedFeed</key><true/>
	<key>SUVerifyUpdateBeforeExtraction</key><true/>
</dict></plist>
PLIST

serve() { python3 -I -m http.server "$port" --bind 127.0.0.1 --directory "$work/web" >/dev/null 2>&1 & server=$!; }
check() {   # what, then how often it should have looked
    forget; "$work/$program" "$work/pretend" > "$work/log" 2>/dev/null || true
    local looks; looks=$(grep -c '^stopped' "$work/log" || true)
    if [ "$looks" $2 "$3" ]; then echo "  ok    $1 (looked $looks times)"; else echo "  FAIL  $1 (looked $looks times)"; sed 's/^/          /' "$work/log"; failures=$((failures + 1)); fi
}

check "without internet it looks again soon" -ge 3
serve; sleep 1
check "a release without a feed isn't asked for again before tomorrow" -eq 1
cat > "$work/web/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>Pretend</title></channel></rss>
XML
"$root/.build/sparkle/bin/sign_update" --ed-key-file "$work/key" "$work/web/appcast.xml" >/dev/null
check "nothing new isn't asked for again before tomorrow" -eq 1

echo
if [ $failures -eq 0 ]; then echo "All tests passed."; else echo "$failures failed."; exit 1; fi
