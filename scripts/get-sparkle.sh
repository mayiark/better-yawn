#!/bin/bash
# Gets Sparkle, the open source program that installs new versions of Yawn, and unpacks it into .build/sparkle.
#   scripts/get-sparkle.sh
# Only this exact file is ever unpacked. The checksum is also in Sparkle's own Package.swift for this version.
set -euo pipefail
umask 022

version=2.11.1
checksum=a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628

build=$(cd "$(dirname "$0")/.." && pwd -P)/.build
zip=$build/Sparkle-$version.zip
right() { echo "$checksum  $1" | shasum -a 256 -c - >/dev/null 2>&1; }

mkdir -p "$build"
if ! right "$zip"; then
    rm -f "$zip" "$zip.new"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 2 --output "$zip.new" \
        "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-for-Swift-Package-Manager.zip"
    right "$zip.new" || { rm -f "$zip.new"; echo "get-sparkle: the download isn't Sparkle $version, so it was deleted" >&2; exit 1; }
    mv "$zip.new" "$zip"
fi
rm -rf "$build/sparkle"
mkdir "$build/sparkle"
ditto -x -k "$zip" "$build/sparkle"
