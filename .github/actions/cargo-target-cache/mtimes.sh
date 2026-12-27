#!/bin/bash
mode=$1 slot=$2 repo=${3:-.}
trap 'rm -f "$slot"/.src-mtimes.tmp.*' EXIT
if ! perl "$(dirname "$0")/mtimes.pl" "$mode" "$slot" "$repo"; then
  rm -f "$slot/.src-mtimes"
  echo "::warning title=cargo target cache::source mtime $mode failed; the next build in this slot recompiles workspace crates"
fi
exit 0
