#!/bin/bash
# Installs Yawn, or updates it. make-release.sh fills in the version and checksum below and puts the result in the release.
#
# The checksum shows that the zip is complete and is the one this script was made for. It can't protect you if the website
# or the GitHub account is taken over. GitHub can confirm that a file is unchanged since its release was published:
#   gh release verify-asset <tag> <file> --repo starlit-sh/yawn
#
# This script never uses sudo. It also never removes the quarantine mark that macOS puts on downloads: a file fetched by
# curl doesn't get one.

# Everything is in functions that only run from the last line, so a script that was cut off while downloading does
# nothing.
set -uo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin
version=@VERSION@
checksum=@SHA256@
downloads=https://github.com/starlit-sh/yawn/releases/download
applications=/Applications
app=$applications/Yawn.app

work= stage= old_moved= closed=

say() { printf '%s\n' "$*"; }
stop() { printf '\nYawn was not installed. %s\n' "$*" >&2; exit 1; }

# Runs whenever the script ends. If the new copy isn't in place, this puts the old one back.
clean_up() {
    trap '' INT TERM HUP
    if [ -n "$old_moved" ] && [ ! -e "$app" ]; then mv "$stage/old.app" "$app" && say "Your old copy is back in place."; fi
    if [ -n "$old_moved" ] && [ ! -e "$app" ]; then say "Your old copy is in $stage"; stage=; fi
    if [ -n "$closed" ] && [ -e "$app" ]; then open "$app" && say "Yawn is open again."; fi
    if [ -n "$stage" ]; then rm -rf "$stage"; fi
    if [ -n "$work" ]; then rm -rf "$work"; fi
}

check_mac() {
    # A Terminal running under Rosetta reports x86_64 even on Apple silicon.
    chip=$(uname -m)
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then chip=arm64; fi
    case "$chip" in arm64|x86_64) ;; *) stop "Unsupported Mac architecture: $chip." ;; esac
    local macos; macos=$(sw_vers -productVersion)
    [ "${macos%%.*}" -ge 15 ] 2>/dev/null || stop "It needs macOS 15 or newer. This Mac has $macos."
    [ "$(id -u)" -ne 0 ] || stop "Please run this without sudo."
}

check_place() {
    [ -w "$applications" ] || stop "This account can't add apps to $applications."
    [ ! -L "$app" ] || stop "$app is a link to somewhere else. Remove it first."
    if [ -e "$app" ] && [ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null)" != sh.starlit.yawn ]; then
        stop "$app is a different app with the same name. Move it first."
    fi
}

download() {
    work=$(mktemp -d) || stop "Couldn't make a temporary folder."
    local zip=$work/Yawn-$version.zip
    if [ "$downloads" = local ]; then
        # The Intel workflow supplies the matching zip beside this script.
        [ -n "${BASH_SOURCE[0]:-}" ] || stop "Run install.sh from the extracted Intel artifact."
        cp "$(dirname "${BASH_SOURCE[0]}")/Yawn-$version.zip" "$zip" || stop "Keep Yawn-$version.zip beside install.sh."
    else
        fetch_zip "$zip"
    fi
    [ "$(shasum -a 256 < "$zip" | cut -d ' ' -f 1)" = "$checksum" ] \
        || stop "The download is damaged or isn't the right file. Try again."
    ditto -x -k "$zip" "$work/new" || stop "The download couldn't be unpacked."
}

fetch_zip() {
    local zip=$1
    say "Downloading Yawn $version..."
    # Tries again if nothing arrives for about 20 seconds.
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --retry 2 --connect-timeout 15 --speed-time 20 --max-time 600 --output "$zip" "$downloads/v$version/Yawn-$version.zip" \
        || stop "The download failed, see above."
}

# Finds the programs of this user's running Yawn, wherever it was opened from, but no other programs with the same
# names.
running() {   # names of programs inside Yawn.app
    local name pid
    for name in "$@"; do
        for pid in $(pgrep -x -U "$(id -u)" "$name"); do
            [[ $(ps -o comm= -p "$pid") == */Yawn.app/Contents/*/"$name" ]] && echo "$pid"
        done
    done
}

# A plain "please stop" signal. AppleScript would make macOS ask for permission to control Yawn.
quit_old() {
    local pids tries
    pids=$(running Yawn)
    [ -n "$pids" ] || return 0
    say "Asking Yawn to quit..."
    kill -TERM $pids 2>/dev/null
    for tries in {1..50}; do
        [ -n "$(running Yawn)" ] || { closed=yes; return 0; }
        sleep 0.2
    done
    stop "Yawn is still open. Quit it from its menu and try again."
}

# If Yawn has already downloaded an update by itself, that gets installed when Yawn quits. Wait until it is done, or it
# could replace the version from this script.
wait_for_update() {
    local tries
    for tries in {1..150}; do
        [ -n "$(running Autoupdate Updater)" ] || return 0
        sleep 0.2
    done
    stop "Yawn is still installing another update. Try again in a minute."
}

# The new copy is finished and checked beside the old one first, so swapping them is only two quick renames.
put_in_place() {
    stage=$(mktemp -d "$applications/.yawn-install.XXXXXX") || stop "Couldn't write to $applications."
    ditto "$work/new/Yawn.app" "$stage/new.app" || stop "Couldn't copy Yawn to $applications. Is the disk full?"
    codesign --verify --strict --deep "$stage/new.app" || stop "The new copy is damaged. Try again."
    # file ships with macOS. Check all three programs before asking a working copy to quit.
    local name
    for name in Yawn YawnHook YawnHelper; do
        file -b "$stage/new.app/Contents/MacOS/$name" | grep -qw "$chip" \
            || stop "This download has no $chip version of $name. Get a build for this Mac."
    done
    quit_old
    wait_for_update
    quit_old    # that update may have opened Yawn again
    if [ -e "$app" ]; then
        old_moved=yes
        mv "$app" "$stage/old.app" || { old_moved=; stop "Couldn't replace the old copy. Drag it to the Trash, then run this again right away."; }
    fi
    mv "$stage/new.app" "$app" || stop "Couldn't put Yawn in $applications."
    closed=
}

main() {
    [[ $version != @* ]] || stop "This is the unfinished script from the source code. Use the one in the release."
    trap clean_up EXIT
    trap 'exit 130' INT TERM HUP
    check_mac
    check_place
    download
    put_in_place

    if [ -n "$old_moved" ]; then say "Replaced the old copy in $applications."; else say "Put Yawn in $applications."; fi
    if open "$app"; then say "Opened it. Look for Yawn in the menu bar."; else say "It's ready. Open it from $applications."; fi
    say "Nothing else was changed."
    if [ -e "$HOME/Applications/Yawn.app" ]; then
        say "There is another Yawn in $HOME/Applications. It can't keep a closed Mac awake from there, so drag it to the Trash."
    fi
}

main "$@"
