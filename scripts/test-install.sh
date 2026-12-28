#!/bin/bash
# Tests install.sh with a pretend Yawn, a server on this Mac and a pretend Applications folder.
# Installs nothing for real and opens no apps.
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd -P)
source "$scripts/app.conf"
lab=$(cd "$(mktemp -d)" && pwd -P)
server= sleeper= updater= failures=0
trap 'kill $server $sleeper $updater 2>/dev/null; chmod -R u+w "$lab"; rm -rf "$lab"' EXIT
mkdir -p "$lab/files" "$lab/build" "$lab/bin" "$lab/stubs"

# A pretend Yawn: same layout and names, but its programs only wait.
pretend() {   # folder, version, program to use as Yawn
    local contents=$1/Yawn.app/Contents name
    mkdir -p "$contents/MacOS"
    cp "$3" "$contents/MacOS/Yawn"
    cp "$lab/bin/polite" "$contents/MacOS/YawnHook"
    cp "$lab/bin/polite" "$contents/MacOS/YawnHelper"
    plutil -create xml1 "$contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "$BUNDLE_ID" "$contents/Info.plist"
    plutil -insert CFBundleExecutable -string Yawn "$contents/Info.plist"
    plutil -insert CFBundleShortVersionString -string "$2" "$contents/Info.plist"
    for name in Hook:hook Helper:helper; do
        codesign --force --sign - --options runtime --identifier "$BUNDLE_ID.${name#*:}" "$contents/MacOS/Yawn${name%:*}" 2>/dev/null
    done
    codesign --force --sign - --options runtime --identifier "$BUNDLE_ID" "$1/Yawn.app" 2>/dev/null
}
echo '#include <unistd.h>
int main(void) { sleep(300); }' > "$lab/polite.c"
clang -arch arm64 -arch x86_64 "$lab/polite.c" -o "$lab/bin/polite"
echo '#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
int main(int count, char **words) { signal(SIGTERM, SIG_IGN); alarm(60); if (count > 1) close(creat(words[1], 0600)); for (;;) pause(); }' | clang -x c - -o "$lab/bin/stubborn"
pretend "$lab/build" "$VERSION" "$lab/bin/polite"
zip=Yawn-$VERSION.zip
(cd "$lab/build" && zip -q -r -X "$lab/files/$zip" Yawn.app)
sum=$(shasum -a 256 < "$lab/files/$zip" | cut -d ' ' -f 1)

# The server sends the zip in the way that the `how` file says: complete, cut off, changed, and so on.
python3 -I - "$lab" "$zip" <<'PY' &
import http.server, pathlib, sys, time
lab, name = pathlib.Path(sys.argv[1]), sys.argv[2]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(lab / "requests", "a") as log: log.write(self.path + "\n")
        how, body = (lab / "how").read_text().strip(), (lab / "files" / name).read_bytes()
        if how == "missing" or not self.path.endswith("/" + name): return self.send_error(404)
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        if how == "cut": body = body[:len(body) // 2]
        if how == "corrupt": body = body[:500] + bytes([body[500] ^ 1]) + body[501:]
        if how == "stalls": self.wfile.write(body[:len(body) // 2]); return time.sleep(60)
        self.wfile.write(body)
    def log_message(self, *a): pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(lab / "port").write_text(str(server.server_port))
server.serve_forever()
PY
server=$!
disown
until [ -s "$lab/port" ]; do sleep 0.1; done

# A stand-in for `open` that opens nothing and only writes down what it was asked for.
printf '#!/bin/bash\necho "$*" >> "%s/opened"\n' "$lab" > "$lab/stubs/open"; chmod +x "$lab/stubs/open"

# The real script, pointed at the pretend places. It only sees pretend Yawns, so a real one that's open is left alone.
prepare() {
    sed -e "s/@VERSION@/$VERSION/" -e "s/@SHA256@/$sum/" -e "s/{1..150}/{1..10}/" -e "s/--speed-time 20/--speed-time 1/" \
        -e "s|^PATH=|PATH=$1$lab/stubs:|" -e "s|^applications=.*|applications=$lab/Applications|" \
        -e "s|^downloads=.*|downloads=http://127.0.0.1:$(cat "$lab/port")|" -e "s|'=https'|'=http'|g" \
        -e "s|== \*/Yawn.app/|== $lab/*/Yawn.app/|" "$scripts/install.sh"
}
stub() { mkdir -p "$lab/$1"; printf '#!/bin/bash\n%s\n' "$3" > "$lab/$1/$2"; chmod +x "$lab/$1/$2"; }

begin() {   # name, how the server behaves
    name=$1; echo "$2" > "$lab/how"
    chmod -R u+w "$lab/Applications" 2>/dev/null
    rm -rf "$lab/Applications" "$lab/home" "$lab/opened" "$lab/requests" "$lab/tmp"
    mkdir -p "$lab/Applications" "$lab/home" "$lab/tmp"
}
run() { prepare "${1:+$lab/$1:}" | HOME=$lab/home TMPDIR=$lab/tmp bash > "$lab/output" 2>&1; result=$?; }
expect() {   # what, then a test command
    local what=$1; shift
    if "$@"; then echo "  ok    $name: $what"; else echo "  FAIL  $name: $what"; sed 's/^/          /' "$lab/output"; failures=$((failures + 1)); fi
}
says() { grep -qF -- "$1" "$lab/output"; }
version_in() { plutil -extract CFBundleShortVersionString raw -o - "$1/Yawn.app/Contents/Info.plist" 2>/dev/null; }
is_version() { [ "$(version_in "$1")" = "$2" ]; }
clean() { [ -z "$(ls -A "$lab/tmp")" ] && [ -z "$(find "$lab/Applications" "$lab/home" -name '.yawn-install*' 2>/dev/null)" ]; }
nothing() { [ -z "$(ls -A "$lab/Applications")" ] && [ ! -e "$lab/opened" ] && clean; }
old_kept() { is_version "$lab/Applications" 0.0.1 && codesign --verify --strict --deep "$lab/Applications/Yawn.app" 2>/dev/null && clean; }

begin "new install" good; run
expect "works" [ $result -eq 0 ]
expect "is in place and valid" codesign --verify --strict --deep "$lab/Applications/Yawn.app"
expect "opened once, from there" [ "$(cat "$lab/opened")" = "$lab/Applications/Yawn.app" ]
expect "left nothing behind" clean
expect "has no quarantine mark" [ -z "$(find "$lab/Applications" -exec xattr {} + | grep quarantine)" ]
cat "$lab/output" | sed 's/^/        | /'

for how in corrupt cut missing; do
    begin "$how download" $how; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"; run
    expect "stops" [ $result -eq 1 ]
    expect "says why" says "$([ $how = corrupt ] && echo "isn't the right file" || echo "The download failed, see above")"
    expect "keeps the old copy, opens nothing" old_kept
    expect "never opened" [ ! -e "$lab/opened" ]
done

begin "download stops halfway" stalls; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"; SECONDS=0; run
expect "gives up soon" [ $SECONDS -lt 50 ]
expect "after three tries" [ "$(wc -l < "$lab/requests")" -eq 3 ]
expect "says why" says "The download failed, see above"
expect "keeps the old copy, opens nothing" old_kept
expect "never opened" [ ! -e "$lab/opened" ]

begin "script cut off" good
size=$(prepare "" | wc -c); prepare "" > "$lab/whole"
for ((n = 1; n < size - 12; n += 41)); do head -c $n "$lab/whole" | HOME=$lab/home TMPDIR=$lab/tmp bash > "$lab/output" 2>&1; done
expect "does nothing at $((size / 41)) different lengths" nothing
expect "never even downloads" [ ! -e "$lab/requests" ]

stub intel uname 'echo x86_64'
stub intel sysctl 'exit 1'
begin "local Intel package" good
prepare "$lab/intel:" | sed 's|^downloads=.*|downloads=local|' > "$lab/files/install.sh"
local_install() { HOME=$lab/home TMPDIR=$lab/tmp bash "$lab/files/install.sh" > "$lab/output" 2>&1; result=$?; }
local_install
expect "installed the adjacent zip" is_version "$lab/Applications" "$VERSION"
expect "never contacted the server" [ ! -e "$lab/requests" ]
begin "wrong local Intel zip" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"
cp "$lab/files/$zip" "$lab/original.zip"
printf x >> "$lab/files/$zip"
local_install
expect "checks the local zip" says "isn't the right file"
expect "keeps the old copy" old_kept
mv "$lab/original.zip" "$lab/files/$zip"

begin "Intel Mac" good; run intel
expect "works without hw.optional.arm64" [ $result -eq 0 ]
expect "installed" is_version "$lab/Applications" "$VERSION"

stub intel file 'case $2 in */YawnHelper) echo "Mach-O 64-bit executable arm64" ;; *) /usr/bin/file "$@" ;; esac'
begin "Intel app with an ARM-only helper" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"; run intel
expect "refused" says "no x86_64 version of YawnHelper"
expect "keeps the old copy" old_kept
expect "never opened" [ ! -e "$lab/opened" ]

stub rosetta uname 'echo x86_64'
stub rosetta sysctl 'echo 1'
stub rosetta file 'echo "Mach-O 64-bit executable arm64"'
begin "Apple silicon under Rosetta" good; run rosetta
expect "takes the native app" [ $result -eq 0 ]
stub old-macos sw_vers 'echo 14.8.1'
begin "macOS 14" good; run old-macos; expect "refused" says "macOS 15 or newer"; expect "changes nothing" nothing
stub root id '[ "$1" = -u ] && echo 0'
begin "sudo" good; run root; expect "refused" says "without sudo"; expect "changes nothing" nothing

begin "old copy open" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"
"$lab/Applications/Yawn.app/Contents/MacOS/Yawn" & sleeper=$!; disown; sleep 0.3; run
expect "asks it to quit" says "Asking Yawn to quit"
expect "it did" bash -c "! kill -0 $sleeper 2>/dev/null"
expect "replaced" is_version "$lab/Applications" "$VERSION"
expect "left nothing behind" clean

begin "old copy won't quit" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/stubborn"
"$lab/Applications/Yawn.app/Contents/MacOS/Yawn" "$lab/deaf" & sleeper=$!; disown
for _ in {1..100}; do [ ! -e "$lab/deaf" ] || break; sleep 0.1; done    # only then does it ignore the signal
run
expect "says so" says "still open"
expect "doesn't open it twice" [ ! -e "$lab/opened" ]
expect "keeps the old copy" old_kept
expect "isn't forced" kill -0 $sleeper
kill -9 $sleeper

# A stand-in for the update that Yawn installs by itself: it waits until Yawn has quit, and then takes a moment to
# replace the app.
echo '#include <signal.h>
#include <stdlib.h>
#include <unistd.h>
int main(int count, char **words) { alarm(60); while (!kill(atoi(words[1]), 0)) usleep(50000); sleep(1); return system(words[2]); }' \
    | clang -x c - -o "$lab/bin/autoupdate"
updating() {   # the program it waits for. Without one it waits for Yawn.
    local app=$lab/Applications/Yawn.app sparkle=Contents/Frameworks/Sparkle.framework/Versions/B
    pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"
    rm -rf "$lab/waiting" "$lab/moved"; pretend "$lab/waiting" 0.0.2 "$lab/bin/polite"
    mkdir -p "$app/$sparkle"; cp "$lab/bin/autoupdate" "$app/$sparkle/Autoupdate"
    "$app/Contents/MacOS/Yawn" & sleeper=$!; disown
    "$app/$sparkle/Autoupdate" "${1:-$sleeper}" "mv '$app' '$lab/moved'; mv '$lab/waiting/Yawn.app' '$app'" & updater=$!; disown
    sleep 0.3
}
begin "an older update is waiting" good; updating; run
expect "works" [ $result -eq 0 ]
expect "the older one went in first" [ -d "$lab/moved" ]
expect "this version stays" is_version "$lab/Applications" "$VERSION"
expect "left nothing behind" clean
begin "that update hangs" good; updating $$; run
expect "says so" says "still installing another update"
expect "keeps the old copy" is_version "$lab/Applications" 0.0.1
expect "opens it again" [ "$(cat "$lab/opened")" = "$lab/Applications/Yawn.app" ]
expect "left nothing behind" clean
kill $updater

begin "no write access" good; chmod 555 "$lab/Applications"; run
expect "refused" says "This account can't add apps to"
expect "changes nothing" nothing
expect "never even downloads" [ ! -e "$lab/requests" ]
begin "someone else's copy" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"; chmod 555 "$lab/Applications"; run
expect "refused" says "This account can't add apps to"
expect "keeps the old copy" old_kept
begin "copy in the user's own folder" good; pretend "$lab/home/Applications" 0.0.1 "$lab/bin/polite"; run
expect "installs in the usual place" is_version "$lab/Applications" "$VERSION"
expect "mentions the other one" says "another Yawn in $lab/home/Applications"
expect "leaves it alone" is_version "$lab/home/Applications" 0.0.1

stub full ditto '/usr/bin/ditto "$@"; case ${!#} in */new.app) echo x >> "${!#}/Contents/Info.plist" ;; esac'
begin "damaged while copying" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"; run full
expect "noticed" says "The new copy is damaged"
expect "keeps the old copy" old_kept

stub blocked mv 'exit 1'
begin "macOS blocks replacing" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"; run blocked
expect "says what to do" says "Drag it to the Trash"
expect "keeps the old copy" old_kept
stub half mv 'case $1 in */new.app) exit 1 ;; *) exec /bin/mv "$@" ;; esac'
begin "swap fails halfway" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"; run half
expect "says the old copy is back" says "back in place"
expect "and it is" old_kept

begin "another app called Yawn" good; pretend "$lab/Applications" 0.0.1 "$lab/bin/polite"
plutil -replace CFBundleIdentifier -string com.example.other "$lab/Applications/Yawn.app/Contents/Info.plist"; run
expect "left alone" says "a different app with the same name"
expect "still there" is_version "$lab/Applications" 0.0.1

echo
if [ $failures -eq 0 ]; then echo "All install tests passed."; else echo "$failures failed."; exit 1; fi
