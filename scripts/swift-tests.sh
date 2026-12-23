#!/bin/bash
# Runs the Swift tests like `swift test`, with the same options, and also fails if one of the test programs stopped in the
# middle. If nothing had failed until then, `swift test` alone would say that all is well.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."

log=$(mktemp)
trap 'rm -f "$log"' EXIT
swift test "$@" 2>&1 | tee "$log"

count() { grep -aE "$1" "$log" | wc -l | tr -d ' '; }
started=$(count 'Test run started\.$' || :)
finished=$(count 'Test run with [0-9]+ tests? ' || :)
if [ "$started" = 0 ] || [ "$started" != "$finished" ]; then
  echo "error: $started test programs started, but $finished ran to the end." >&2
  exit 1
fi
