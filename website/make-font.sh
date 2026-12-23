#!/bin/bash
# Makes public/round.woff2: the round letters for browsers that don't have Apple's.
# It is Google Sans Flex 5.000 (public/OFL.txt), cut down to the letters the page uses. New letters on the page go into `letters`.
#   pip install fonttools==4.69.1 brotli==1.2.1
#   curl -Lo flex.ttf 'https://github.com/google/fonts/raw/fa826bb2a3e26df8c1bee99351fc0d039aeed7d2/ofl/googlesansflex/GoogleSansFlex%5BROND,opsz,slnt,wdth,wght%5D.ttf'
#   ./make-font.sh flex.ttf
set -euo pipefail
letters='ABCDFGHIMOPSTVWYabcdefghiklmnoprstuvwxy1247,.'
echo "a9ac770798857d5e8ac593ced42b22e40a7c08cec98319f92b0eccc2783a77ba  $1" | shasum -a 256 -c -
cut=$(mktemp)
trap 'rm -f "$cut"' EXIT
# Fully round, and about as wide as Apple's letters, so the page looks the same and nothing moves when the font arrives.
fonttools varLib.instancer "$1" ROND=100 opsz=60 wdth=92 slnt=0 wght=600:900 --no-recalc-timestamp -q -o "$cut"
pyftsubset "$cut" --text="$letters" --unicodes=20,A0 --layout-features=kern --name-IDs=0,1,2,5,7,13,14 --no-hinting --no-recalc-timestamp \
  --flavor=woff2 --output-file="$(dirname "$0")/public/round.woff2"
