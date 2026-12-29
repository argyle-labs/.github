#!/usr/bin/env bash
# Prints the JSON list of crates in $CRATES whose every test this run was
# expected to execute ran and passed. Expected tests come from $LISTING
# (`cargo nextest list --message-format json` with the run's filter and
# partition); results from $JUNIT (nextest's JUnit report). A crate with no
# expected tests, a missing test, or any failure or error is left out.
set -euo pipefail

[ -s "$JUNIT" ] && [ -s "$LISTING" ] || { echo '[]'; exit 0; }

expected=$(jq -r '
  ."rust-suites" | to_entries[] | .key as $bin
  | .value.testcases | to_entries[]
  | select(.value."filter-match".status == "matches")
  | "\($bin)\t\(.key)"' "$LISTING")

# One "<binary-id>\t<test>\t<pass|fail|skip>" line per <testcase>. nextest
# escapes text content, so every raw "<" starts a tag.
results=$(awk '
  BEGIN { RS = "<" }
  function attr(s, k,   v) {
    if (!match(s, "[[:space:]]" k "=\"[^\"]*\"")) return ""
    v = substr(s, RSTART + length(k) + 3, RLENGTH - length(k) - 4)
    gsub(/&lt;/, "<", v); gsub(/&gt;/, ">", v); gsub(/&quot;/, "\"", v)
    gsub(/&apos;/, "\047", v); gsub(/&amp;/, "\\&", v)
    return v
  }
  function emit() { if (open) printf "%s\t%s\t%s\n", bin, name, status; open = 0 }
  /^testcase[[:space:]]/ {
    emit()
    bin = attr($0, "classname"); name = attr($0, "name"); status = "pass"; open = 1
    if ($0 ~ /\/>[[:space:]]*$/) emit()
    next
  }
  /^\/testcase>/ { emit(); next }
  /^(failure|error|rerunFailure|rerunError)[[:space:]>\/]/ { if (open) status = "fail"; next }
  /^skipped[[:space:]>\/]/ { if (open && status == "pass") status = "skip"; next }
  END { emit() }
' "$JUNIT")

# Data goes through files and the environment: on a failed run it exceeds
# the per-argument limit.
CRATES=${CRATES:-[]} jq -cn \
  --rawfile expected <(printf '%s' "$expected") \
  --rawfile results <(printf '%s' "$results") '
  def lines($s): $s | split("\n") | map(select(. != "") | split("\t"));
  def crate: split("::")[0];
  (env.CRATES | fromjson) as $crates
  | (lines($results) | map({key: "\(.[0])\t\(.[1])", value: .[2]}) | from_entries) as $got
  | (lines($results) | map(select(.[2] == "fail") | .[0] | crate) | unique) as $failed
  | (lines($expected) | group_by(.[0] | crate)
      | map({key: (.[0][0] | crate), value: map("\(.[0])\t\(.[1])")}) | from_entries) as $want
  | [$crates[] | select(. as $c
      | ($want[$c] // []) as $w
      | ($w | length) > 0
        and ($failed | index($c) | not)
        and all($w[]; $got[.] == "pass"))]'
