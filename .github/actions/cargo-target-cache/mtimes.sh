#!/bin/bash
set -euo pipefail
slot=$1
repo=${2:-.}
git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0
top=$(git -C "$repo" rev-parse --show-toplevel)
list="$slot/.src-mtimes"
now=$(date +%s)
next=$(mktemp "$slot/.src-mtimes.XXXXXX")
dirty=$(mktemp "$slot/.src-dirty.XXXXXX")
git -C "$top" -c core.quotePath=false diff --name-only HEAD > "$dirty"
git -C "$top" -c core.quotePath=false ls-tree -r -t HEAD \
  | awk -v now="$now" -v old="$list" -v dirty="$dirty" '
      BEGIN {
        FS = "\t"
        while ((getline line < old) > 0) {
          split(line, f, "\t")
          sha[f[3]] = f[1]; at[f[3]] = f[2]
        }
        while ((getline line < dirty) > 0) edited[line] = 1
      }
      {
        split($1, h, " ")
        if (h[1] == "120000" || h[1] == "160000") next
        t = ($2 in sha && sha[$2] == h[3] && !($2 in edited)) ? at[$2] : now
        print h[3] "\t" t "\t" $2
      }' > "$next"
rm -f "$dirty"
stamp() {
  if touch -d "@$1" "$2" 2>/dev/null; then return; fi
  touch -t "$(date -r "$1" +%Y%m%d%H%M.%S)" "$2"
}
ref=$(mktemp)
trap 'rm -f "$ref"' EXIT
cut -f2 "$next" | sort -u | while read -r t; do
  stamp "$t" "$ref"
  awk -F'\t' -v t="$t" '$2 == t { print $3 }' "$next" | tr '\n' '\0' \
    | (cd "$top" && xargs -0 touch -c -r "$ref")
done
mv "$next" "$list"
changed=$(awk -F'\t' -v now="$now" '$2 == now' "$list" | wc -l | tr -d ' ')
echo "source mtimes: $changed of $(wc -l < "$list" | tr -d ' ') tracked paths new or changed since the slot's last checkout"
