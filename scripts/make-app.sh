#!/bin/bash
# Builds Yawn.app for Apple Silicon.
#   scripts/make-app.sh
# The app lands in .build/package/Yawn.app. Set SIGN_AS to a certificate name to use that instead of ad-hoc signing.
set -euo pipefail
umask 022

root=$(cd "$(dirname "$0")/.." && pwd -P)
scripts=$root/scripts
source "$scripts/app.conf"
out=$root/.build/package
app=$out/Yawn.app
sign_as=${SIGN_AS:--}

fail() { echo "make-app: $*" >&2; exit 1; }
[ $# -eq 0 ] || fail "usage: scripts/make-app.sh"
[ "$(uname -m)" = arm64 ] || fail "needs an Apple Silicon Mac"
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "VERSION in app.conf must look like 1.2.3"

# Without debug info, because it would make the result depend on the name of this folder.
build=(swift build --package-path "$root" --scratch-path "$out/swift" -c release --arch arm64 -debug-info-format none)
built=$("${build[@]}" --show-bin-path)
sign() { codesign --force --sign "$sign_as" --options runtime --timestamp=none --identifier "$1" "$2"; }

rm -rf "$app" "$out/Yawn.iconset"
rm -f "$out"/helper-*
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

# Builds one program and puts it in the app, ready to be signed. Anything after the name is passed on to Swift.
add() {
    local name=$1 binary=$app/Contents/MacOS/$1; shift
    "${build[@]}" --product "$name" "$@"
    cp "$built/$name" "$binary"
    strip -S -x "$binary"
    # Swift is part of macOS 14, so nothing should ever be looked for inside Xcode.
    otool -l "$binary" | awk '/LC_RPATH/ {r = 1} r && $1 == "path" {print $2; r = 0}' | while read -r path; do
        case $path in /usr/lib/swift) ;; *) install_name_tool -delete_rpath "$path" "$binary" 2>/dev/null ;; esac
    done
    chmod 755 "$binary"
    xattr -c "$binary"
}

add YawnHook
sign "$BUNDLE_ID.hook" "$app/Contents/MacOS/YawnHook"

# Yawn only installs the exact helper whose SHA-256 is inside its own code, so the helper is finished and signed first.
# Nothing below may change it. The hash is in the file's name too, so a new helper always makes Swift link Yawn again.
add YawnHelper
sign "$HELPER_ID" "$app/Contents/MacOS/YawnHelper"
hash=$(shasum -a 256 < "$app/Contents/MacOS/YawnHelper" | cut -d ' ' -f 1)
printf '%s' "$hash" > "$out/helper-$hash"
add Yawn -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __yawn_helper -Xlinker "$out/helper-$hash"

for bundle in "$built"/*.bundle; do
    [ -e "$bundle" ] || continue
    cp -R "$bundle" "$app/Contents/Resources/"
done

swift "$scripts/render-icon.swift" "$out/Yawn.iconset"
iconutil -c icns "$out/Yawn.iconset" -o "$app/Contents/Resources/Yawn.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleDisplayName</key><string>Yawn</string>
	<key>CFBundleExecutable</key><string>Yawn</string>
	<key>CFBundleIconFile</key><string>Yawn</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>Yawn</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
	<key>LSUIElement</key><true/>
	<key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# The app is signed last, which seals everything else. The two commands are already signed and stay as they are.
find "$app" -type d -exec chmod 755 {} +
find "$app" -type f ! -path '*/MacOS/*' -exec chmod 644 {} +
xattr -cr "$app"
sign "$BUNDLE_ID" "$app"

"$scripts/check-app.sh" "$app"
echo "Built $app"
