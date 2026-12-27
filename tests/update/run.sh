#!/bin/bash
# Proves with a small stand-in app that good updates go in and bad ones are refused. Yawn itself isn't touched.
#   scripts/make-app.sh && tests/update/run.sh
# It uses Yawn's own Updates.swift, its packed Sparkle and make-feed.sh, but a throwaway key and a feed on this Mac.
# Everything happens in a temporary folder. If any window or permission question shows up, it stops at once.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd -P)
here=$root/tests/update
id=sh.starlit.yawn.update-test
sparkle=$root/.build/package/Yawn.app/Contents/Frameworks/Sparkle.framework
[ -d "$sparkle" ] || { echo "Run scripts/make-app.sh first." >&2; exit 2; }
"$root/scripts/get-sparkle.sh"

work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/yawn-update.XXXXXX")" && pwd -P)
web=$work/web server= app=
forget() { defaults delete $id 2>/dev/null || true; rm -rf "$HOME/Library/Caches/$id" "$HOME/Library/HTTPStorages/$id" "$HOME/Library/Preferences/$id.plist"; }
stop_app() { [ -z "$app" ] || { kill "$app" && wait "$app"; } 2>/dev/null || true; app=; }
clean_up() { stop_app; [ -z "$server" ] || { kill "$server" && wait "$server"; } 2>/dev/null || true; forget; rm -rf "$work"; }
trap clean_up EXIT

mkdir "$web"
swiftc -O "$here/tools.swift" -o "$work/tools"
cp "$here/standin.swift" "$work/main.swift"
swiftc -swift-version 6 -O -D UPDATES -module-name Standin -F "$root/.build/sparkle/Sparkle.xcframework/macos-arm64_x86_64" \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks "$work/main.swift" "$root/Sources/Yawn/Updates.swift" -o "$work/Standin"
key=$("$work/tools" key "$work/key")
other=$("$work/tools" key "$work/other-key")
windows=$("$work/tools" windows)

port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
# Writes down what was asked for, and in which languages.
python3 -I - "$port" "$web" 2> "$work/requests" >/dev/null <<'PY' &
import functools, http.server, sys
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_request(self, code="-", size="-"): self.log_message("%s %s languages=%s", self.requestline, code, self.headers["Accept-Language"])
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), functools.partial(Handler, directory=sys.argv[2])).serve_forever()
PY
server=$!
address=http://127.0.0.1:$port

make() {   # version, folder it goes in, public key
    local app=$2/Standin.app; mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
    cp "$work/Standin" "$app/Contents/MacOS/"
    ditto "$sparkle" "$app/Contents/Frameworks/Sparkle.framework"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>CFBundleExecutable</key><string>Standin</string>
	<key>CFBundleIdentifier</key><string>$id</string>
	<key>CFBundleName</key><string>Standin</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$1</string>
	<key>CFBundleVersion</key><string>$1</string>
	<key>LSBackgroundOnly</key><true/>
	<key>LSMinimumSystemVersion</key><string>15.0</string>
	<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
	<key>SUFeedURL</key><string>$address/appcast.xml</string>
	<key>SUPublicEDKey</key><string>$3</string>
	<key>SUEnableAutomaticChecks</key><true/>
	<key>SUAutomaticallyUpdate</key><true/>
	<key>SURequireSignedFeed</key><true/>
	<key>SURequireFeedBundleIdentifier</key><true/>
	<key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
	<key>SUVerifyUpdateBeforeExtraction</key><true/>
	<key>SUAllowsPackageUpdates</key><false/>
</dict></plist>
PLIST
    codesign --force --sign - --options runtime --identifier $id --entitlements "$root/scripts/yawn.entitlements" "$app" 2>/dev/null
}

pack() { rm -f "$web"/*; (cd "$work/$1" && zip -q -X -y -r "$web/new.zip" Standin.app); }
feed() { "$root/scripts/make-feed.sh" "$web/new.zip" "$address/new.zip" "$web/appcast.xml" --ed-key-file "$work/${1:-key}"; }
sign_feed() { "$root/.build/sparkle/bin/sign_update" --ed-key-file "$work/key" "$web/appcast.xml" >/dev/null; }

for v in 1.0 1.1 1.2; do make $v "$work/v$v" "$key"; done

failures=0 seen=
# Starts version 1.1 with a plan and waits until the log has a line like this.
try() {   # what happens, plan, line to wait for
    stop_app; forget
    seen=$work/try; rm -rf "$seen"; mkdir "$seen"; : > "$work/requests"
    ditto "$work/v1.1/Standin.app" "$seen/Standin.app"; echo "$2" > "$seen/plan"
    "$seen/Standin.app/Contents/MacOS/Standin" 2> "$seen/errors" & app=$!
    for _ in $(seq 100); do
        if [ "$("$work/tools" windows)" -gt "$windows" ]; then echo "  STOP  $1: a window appeared" >&2; cat "$seen/log" >&2; exit 3; fi
        grep -qE "$3" "$seen/log" 2>/dev/null && return
        sleep 0.2
    done
    bad "$1: never saw \"$3\""
}
# Whether Sparkle's own programs run, which wait to install something.
running() { grep -qE "^[^ ]*/${work##*/}/.*/Versions/B/(Autoupdate|Updater)" <<<"$(ps -axo command)" && echo yes || echo no; }
version() { plutil -extract CFBundleVersion raw -o - "$seen/Standin.app/Contents/Info.plist" 2>/dev/null || echo none; }
good() { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; sed 's/^/          /' "$seen/log"; failures=$((failures + 1)); }
check() { if [ "$2" = "$3" ]; then good "$1"; else bad "$1: '$2' instead of '$3'"; fi; }
why() { [ -z "${WHY:-}" ] || sed -n "s/^1\.1 stopped:/          /p" "$seen/log"; }     # WHY=1 shows Sparkle's own words
refused() {   # what is wrong, why Sparkle says no
    try "$1" wait '^1\.1 (stopped|ready)'
    sleep 1
    if [ "$(version)" = 1.1 ] && ! grep -q ready "$seen/log" && grep -qE "$2" "$seen/log"; then good "refused: $1"; why; else bad "refused: $1"; fi
}

echo "Good updates"
pack v1.2; feed
try "goes in, also if the app first refuses to quit" "refuse once" '^1\.2 started'
check "goes in and opens again, also if the app first refuses to quit" "$(version) $(grep -c 'refused to quit' "$seen/log")" "1.2 1"
app=$(sed -n 's/^1\.2 started //p' "$seen/log")
codesign --verify --strict --deep "$seen/Standin.app" && good "the new version is whole"
[ -z "$(find "$seen/Standin.app" -exec xattr {} + | grep quarantine)" ] && good "macOS won't ask about it" || bad "has a download mark"

check "tells the server no languages, for the feed and the zip" "$(grep GET "$work/requests" | sed 's/.*languages=//' | sort -u) $(grep -c GET "$work/requests")" "* 2"
sleep 14
check "is opened only once" "$(grep -c 'started\|twice' "$seen/log")" 2

for plan in "lose it" "refuse once, then lose it"; do
    try "opens again" "$plan" '^1\.1 quits'
    for _ in $(seq 100); do [ "$(grep -c started "$seen/log")" = 2 ] && break; sleep 0.2; done
    check "without its download it doesn't go in, but the app opens again ($plan)" "$(version) $(grep -c started "$seen/log")" "1.1 2"
    app=$(sed -n 's/^1\.1 started //p' "$seen/log" | tail -1)
done

try "waits" wait '^1\.1 ready'; sleep 4
check "waits until the app says so" "$(version) $(kill -0 "$app" && echo runs)" "1.1 runs"
check "and Sparkle waits with it" "$(running)" yes

try "goes in when the app quits" quit '^1\.1 quits'
for _ in $(seq 50); do [ "$(version)" = 1.2 ] && break; sleep 0.2; done; sleep 2
check "goes in when the app quits, and stays closed" "$(version) $(grep -c started "$seen/log")" "1.2 1"

# How a stolen key is replaced, see make-feed.sh.
make 1.2 "$work/new-key" "$other"; pack new-key; feed
try "a new key" "refuse once" '^1\.2 started'
check "a version with a new key goes in if the old key signed it" "$(version) $(plutil -extract SUPublicEDKey raw -o - "$seen/Standin.app/Contents/Info.plist")" "1.2 $other"
app=$(sed -n 's/^1\.2 started //p' "$seen/log"); pack v1.2; feed

try "a removed app stays away" remove '^1\.1 quits'; sleep 5
check "a removed app stays away" "$(version) $(ls "$seen" | tr '\n' ' ')" "none errors log plan trash.app "
check "and leaves no download and no notes about servers" "$(ls -d "$HOME/Library/Caches/$id" "$HOME/Library/HTTPStorages/$id" 2>/dev/null)" ""

echo "Bad updates"
pack v1.2; feed; python3 -I - "$web/new.zip" <<'PY'
import sys
data = bytearray(open(sys.argv[1], "rb").read()); data[len(data) // 2] ^= 1; open(sys.argv[1], "wb").write(data)
PY
refused "a changed zip" 'EdDSA signature does not match. Data of the update'
pack v1.2; feed other-key; sign_feed
refused "a zip signed with another key" 'EdDSA signature does not match. Data of the update'
pack v1.2; feed; perl -pi -e 's/sparkle:edSignature="[^"]*"//' "$web/appcast.xml"; sign_feed
refused "a zip without a signature" 'no EdDSA signature in the update'
pack v1.2; feed other-key
refused "a feed signed with another key" 'EdDSA signature does not match. Data of the appcast'
pack v1.2; feed; perl -0pi -e 's/<!-- *sparkle-signatures.*?-->//gs' "$web/appcast.xml"
! grep -q 'edSignature:' "$web/appcast.xml" || bad "the feed is still signed"
refused "a feed without a signature" 'no EdDSA signature in the appcast'
pack v1.2; feed; perl -pi -e 's|new\.zip|old.zip|' "$web/appcast.xml"
refused "a feed changed after signing" 'EdDSA signature does not match. Data of the appcast'
pack v1.2; feed; perl -pi -e "s|$id<|$id.other<|" "$web/appcast.xml"; sign_feed
refused "a feed for another app" 'no sparkle:bundleIdentifier element in the feed matches'
pack v1.0; feed
refused "an older version" 'stopped: 1001'
pack v1.1; feed
refused "the same version" 'stopped: 1001'
pack v1.0; feed; perl -pi -e 's|<sparkle:version>1.0|<sparkle:version>1.2|' "$web/appcast.xml"; sign_feed
refused "an older version that claims to be newer" 'Refusing to downgrade app from version 1.1 to 1.0'

echo "Switched off"
pack v1.2; feed
try "asks nobody" off '^1\.1 started'; sleep 5
check "asks nobody for new versions" "$(version) $(grep -c GET "$work/requests")" "1.1 0"
for when in early late; do      # while it is being downloaded, and once it is ready
    try "throws it away" "off $when" '^1\.1 off'; asked=$(grep -c GET "$work/requests")
    for _ in $(seq 60); do grep -q '^1\.1 quits' "$seen/log" && break; sleep 0.2; done; sleep 4
    check "a downloaded version doesn't go in when the app quits ($when)" "$(version) $(grep -c quits "$seen/log") $(($(grep -c GET "$work/requests") - asked))" "1.1 1 0"
    check "and nothing of Sparkle keeps running" "$(running)" no
done
# Sparkle looks once a day, so its last look is forgotten here to see the next one.
try "on again" "off, then on" '^1\.1 on'; stop_app; defaults delete $id SULastCheckTime
echo quit > "$seen/plan"; "$seen/Standin.app/Contents/MacOS/Standin" 2>> "$seen/errors" & app=$!
for _ in $(seq 60); do [ "$(version)" = 1.2 ] && break; sleep 0.2; done
check "switched on again, that same version goes in" "$(version)" 1.2

echo
if [ $failures -eq 0 ]; then echo "All update tests passed."; else echo "$failures failed."; exit 1; fi
