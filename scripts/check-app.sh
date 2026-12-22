#!/bin/bash
# Proves that a built Yawn is well formed and safe to publish. Never runs it.
#   scripts/check-app.sh <Yawn.app or Yawn-x.y.z.zip>
# Put extra words that must never be published in PRIVATE_WORDS, separated by commas.
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd -P)
source "$scripts/app.conf"
[ $# -eq 1 ] && [ -e "$1" ] || { echo "usage: scripts/check-app.sh <Yawn.app or .zip>" >&2; exit 2; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
problems=0
good() { echo "  ok    $*"; }
bad() { echo "  FAIL  $*"; problems=$((problems + 1)); }
note() { echo "  note  $*"; }
same() { if [ "$2" = "$3" ]; then good "$1: $2"; else bad "$1 is '$2', expected '$3'"; fi; }
# `head -1` closes the pipe early, which is fine here.
first() { head -1 || true; }

app=${1%/}
if [ -f "$app" ]; then
    zip=$app
    echo "Zip"
    [ "$(basename "$zip")" = "Yawn-$VERSION.zip" ] && good "named for version $VERSION" || bad "name doesn't match version $VERSION"
    if [ -f "$zip.sha256" ]; then
        (cd "$(dirname "$zip")" && shasum -a 256 -c "$(basename "$zip").sha256" >/dev/null 2>&1) && good "checksum matches" || bad "checksum doesn't match"
    else
        bad "no checksum file beside it"
    fi
    extra=$(zipinfo -1 "$zip" | grep -vE '^Yawn\.app/' | first)
    [ -z "$extra" ] && good "holds only Yawn.app" || bad "also holds $extra"
    ditto -x -k "$zip" "$work/unzipped" || bad "can't be unpacked"
    app=$work/unzipped/Yawn.app
fi
contents=$app/Contents

echo "Files"
expected="Info.plist
MacOS/Yawn
MacOS/YawnHelper
MacOS/YawnHook
Resources/Yawn.icns
_CodeSignature/CodeResources"
# Resource bundles made by SwiftPM are allowed too.
found=$(cd "$app" 2>/dev/null && find . ! -type d ! -path './Contents/Resources/Yawn_*.bundle/*' | sed 's|^\./Contents/||' | LC_ALL=C sort)
difference=$(diff <(echo "$expected") <(echo "$found") | grep '^[<>]' | sed 's/^</missing/; s/^>/unexpected/')
[ -z "$difference" ] && good "exactly the expected files" || bad "$difference"
links=$(find "$app" -type l | first)
[ -z "$links" ] && good "no links" || bad "has a link: $links"
junk=$(find "$app" \( -name .DS_Store -o -name '._*' -o -name '*.swiftmodule' -o -name '*.dSYM' \) | first)
[ -z "$junk" ] && good "no leftovers" || bad "leftover file: $junk"
loose=$(find "$app" -perm +022 | first)
[ -z "$loose" ] && good "nobody else can write to it" || bad "writable by others: $loose"
iconutil -c iconset "$contents/Resources/Yawn.icns" -o "$work/icon.iconset" 2>/dev/null
# Not 10: macOS 26 and newer would put a grey frame around the icon if it had the plain 16 and 32 pixel sizes.
same "icon sizes" "$(find "$work/icon.iconset" -name '*.png' 2>/dev/null | wc -l | tr -d ' ')" 8

echo "Info.plist"
value() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }
info=$contents/Info.plist
same "identifier" "$(value "$info" CFBundleIdentifier)" "$BUNDLE_ID"
same "version" "$(value "$info" CFBundleShortVersionString)" "$VERSION"
same "build" "$(value "$info" CFBundleVersion)" "$VERSION"
same "oldest macOS" "$(value "$info" LSMinimumSystemVersion)" "$MIN_MACOS"
same "no Dock icon" "$(value "$info" LSUIElement)" true
same "main program" "$(value "$info" CFBundleExecutable)" Yawn
same "icon" "$(value "$info" CFBundleIconFile)" Yawn

echo "Programs"
sdk14=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX14*.sdk "$(xcode-select -p)"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX14*.sdk 2>/dev/null | first)
for name in Yawn YawnHook YawnHelper; do
    binary=$contents/MacOS/$name
    [ -x "$binary" ] || { bad "$name can't be run"; continue; }
    same "$name chip" "$(lipo -archs "$binary")" arm64
    same "$name oldest macOS" "$(vtool -show-build "$binary" | awk '$1 == "minos" {print $2}')" "$MIN_MACOS"
    outside=$(otool -L "$binary" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)' | first)
    [ -z "$outside" ] && good "$name uses only parts of macOS" || bad "$name needs $outside"
    search=$(otool -l "$binary" | awk '/LC_RPATH/ {r = 1} r && $1 == "path" {print $2; r = 0}' | grep -vx /usr/lib/swift | first)
    [ -z "$search" ] && good "$name looks nowhere else for code" || bad "$name searches $search"
    if [ -n "$sdk14" ]; then
        # Every piece of macOS it can't start without must be listed in Apple's macOS 14 SDK.
        missing=$(perl -e '
            my ($sdk, $binary) = @ARGV; my %need;
            open my $in, "-|", "/usr/bin/dyld_info", "-imports", $binary or die "dyld_info: $!";
            while (<$in>) { $need{$1} = $1 if /^\s+0x\w+\s+(\S+)/ && !/weak-import/ }
            die "nothing read from $binary\n" unless %need;
            s/^_OBJC_(?:(?:META)?CLASS|IVAR|EHTYPE)_\$_// for values %need;
            my %left = map { $_ => 1 } values %need;
            open my $list, "-|", "find", "-L", "$sdk/usr/lib", "$sdk/System/Library/Frameworks", "-name", "*.tbd" or die;
            while (my $path = <$list>) {
                chomp $path; open my $file, "<", $path or next; local $/;
                my $text = <$file>; delete $left{$1} while $text =~ /([\w\$.]+)/g;
            }
            print join " ", (sort keys %left)[0 .. ($#{[keys %left]} > 4 ? 4 : $#{[keys %left]})];
        ' "$sdk14" "$binary" 2>&1)
        [ -z "$missing" ] && good "$name needs nothing newer than macOS 14" || bad "$name needs things macOS 14 lacks: $missing"
    else
        note "no macOS 14 SDK here, so $name's needs weren't compared with it"
    fi
done

echo "Signature"
codesign --verify --strict --deep --all-architectures "$app" 2>"$work/verify" && good "valid, and covers every file" || bad "$(cat "$work/verify")"
signed() {
    local details; details=$(codesign -dv "$1" 2>&1)
    same "$2 identifier" "$(sed -n 's/^Identifier=//p' <<<"$details")" "$3"
    grep -q 'flags=.*runtime' <<<"$details" && good "$2 is hardened" || bad "$2 lacks the hardened runtime"
    [ -z "$(codesign -d --entitlements - --xml "$1" 2>/dev/null)" ] && good "$2 asks for no special rights" || bad "$2 has entitlements"
}
signed "$app" Yawn "$BUNDLE_ID"
signed "$contents/MacOS/YawnHook" YawnHook "$BUNDLE_ID.hook"
signed "$contents/MacOS/YawnHelper" YawnHelper "$HELPER_ID"
# Yawn refuses to install any helper but the one whose SHA-256 is inside its own code.
read -r offset length < <(otool -l "$contents/MacOS/Yawn" 2>/dev/null | awk '
    $1 == "sectname" {mine = $2 == "__yawn_helper"} mine && $1 == "segname" {mine = $2 == "__TEXT"}
    mine && $1 == "size" {size = $2} mine && $1 == "offset" {print $2, size; exit}')
if [ -z "${offset:-}" ]; then
    bad "Yawn holds no helper hash, so it would refuse to install the helper"
else
    held=$(tail -c +$((offset + 1)) "$contents/MacOS/Yawn" | head -c $((length)))
    [ "$held" = "$(shasum -a 256 < "$contents/MacOS/YawnHelper" | cut -d ' ' -f 1)" ] \
        && good "Yawn holds this exact helper's hash" || bad "Yawn's helper hash doesn't match the helper inside the app"
fi
case $(codesign -dvv "$app" 2>&1) in
    *Signature=adhoc*) note "ad-hoc signed: every new version looks like a different app to macOS" ;;
    *) note "signed by $(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=//p' | first)" ;;
esac

echo "Private information"
me=$(id -un)
{
    printf '%s\n' "/Users/" "/home/" "/var/folders/" "/private/tmp/" "/Volumes/" "$HOME" "/$me/" "$me@"
    # A real name, or a Mac named after its owner. Skipped when it's only the account name, which may be an ordinary word.
    for name in "$(id -F)" "$(scutil --get ComputerName 2>/dev/null)" "$(scutil --get LocalHostName 2>/dev/null)" "$(hostname -s)"; do
        [ ${#name} -ge 5 ] && ! grep -qixF -- "$me" <<<"$name" && echo "$name"
    done
    # The name and email that commits would use, read straight from the settings files.
    sed -nE 's/^[[:space:]]*(name|email)[[:space:]]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\2/p' \
        "$HOME/.gitconfig" "$HOME/.config/git/config" "$scripts/../.git/config" 2>/dev/null | awk 'length > 4'
    tr ',' '\n' <<<"${PRIVATE_WORDS:-}"
} | grep -v '^[[:space:]]*$' | sort -u > "$work/words"
email='[[:alnum:]._%+-]+@[[:alnum:]-]+(\.[[:alnum:]-]+)*\.[[:alpha:]]{2,}'
leaks=0
while IFS= read -r -d '' file; do
    short=${file#"$app"/}
    # The second look drops zero bytes, to catch 16-bit text.
    for text in "$file" "$work/narrow"; do
        [ "$text" = "$file" ] || LC_ALL=C tr -d '\0' < "$file" > "$text"
        hit=$(LC_ALL=C grep -aoiF -f "$work/words" "$text" | first)
        [ -z "$hit" ] || { bad "$short contains \"$hit\""; leaks=1; break; }
    done
    hit=$(LC_ALL=C grep -aoE "$email" "$file" | grep -vE '@[23]x\.' | first)
    [ -z "$hit" ] || { bad "$short contains an email address: $hit"; leaks=1; }
done < <(find "$app" -type f -print0)
names=$(find "$app" | sed "s|^$app||" | grep -iF -f "$work/words" | first)
[ -z "$names" ] || { bad "file name: $names"; leaks=1; }
[ $leaks -eq 0 ] && good "none of $(wc -l < "$work/words" | tr -d ' ') private words or paths, and no email addresses"
marks=$(find "$app" -exec xattr {} + 2>/dev/null | grep -v 'com.apple.provenance' | first)
[ -z "$marks" ] && good "no hidden file notes" || bad "has a hidden file note: $marks"

echo
if [ $problems -eq 0 ]; then echo "All checks passed."; else echo "$problems problem(s) found."; exit 1; fi
