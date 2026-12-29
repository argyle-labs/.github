#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/passed-crates.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Listing: a (2 lib + 1 integration test), b (3), c (none), d (1),
# e (ok + one filtered out by partition), q (escaped name).
cat > "$work/list.json" <<'J'
{"rust-suites": {
  "a": {"testcases": {"ok1": {"filter-match": {"status": "matches"}},
                      "ok2": {"filter-match": {"status": "matches"}},
                      "ign": {"filter-match": {"status": "mismatch", "reason": "ignored"}}}},
  "a::it": {"testcases": {"flaky": {"filter-match": {"status": "matches"}}}},
  "b": {"testcases": {"ok": {"filter-match": {"status": "matches"}},
                      "bad": {"filter-match": {"status": "matches"}},
                      "late": {"filter-match": {"status": "matches"}}}},
  "c": {"testcases": {}},
  "d": {"testcases": {"t": {"filter-match": {"status": "matches"}}}},
  "e": {"testcases": {"here": {"filter-match": {"status": "matches"}},
                      "other": {"filter-match": {"status": "mismatch", "reason": "partition"}}}},
  "f": {"testcases": {"timeout": {"filter-match": {"status": "matches"}}}},
  "g": {"testcases": {"t": {"filter-match": {"status": "matches"}}}},
  "q": {"testcases": {"m<&>'\"": {"filter-match": {"status": "matches"}}}}
}}
J
cat > "$work/junit.xml" <<'X'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites name="nextest-run" tests="9" failures="2" errors="1">
    <testsuite name="b" tests="2" failures="1">
        <testcase name="bad" classname="b" time="0.016">
            <failure message="thread &apos;bad&apos; panicked" type="test failure">thread &apos;bad&apos; panicked
&lt;testcase name=&quot;late&quot; classname=&quot;b&quot;/&gt;</failure>
            <system-out>
test bad ... FAILED
</system-out>
        </testcase>
        <testcase name="ok" classname="b" time="0.019"/>
    </testsuite>
    <testsuite name="a" tests="2">
        <testcase name="ok1" classname="a" time="0.019"/>
        <testcase name="ok2" classname="a" time="0.019"/>
    </testsuite>
    <testsuite name="a::it" tests="1">
        <testcase name="flaky" classname="a::it" time="0.1">
            <flakyFailure message="first attempt" type="test failure">x</flakyFailure>
        </testcase>
    </testsuite>
    <testsuite name="e" tests="1">
        <testcase name="here" classname="e" time="0.1"/>
    </testsuite>
    <testsuite name="f" tests="1" errors="1">
        <testcase name="timeout" classname="f" time="60">
            <error message="test timeout" type="test timeout"/>
        </testcase>
    </testsuite>
    <testsuite name="g" tests="1">
        <testcase name="t" classname="g" time="0">
            <skipped/>
        </testcase>
    </testsuite>
    <testsuite name="q" tests="1">
        <testcase name="m&lt;&amp;&gt;&apos;&quot;" classname="q" time="0.1"/>
    </testsuite>
</testsuites>
X

fail=0
expect() {
  local want=$1 name=$2 got
  shift 2
  got=$(env "$@" bash "$script")
  if [ "$got" = "$want" ]; then
    echo "ok: $name"
  else
    echo "FAIL: $name: want $want, got $got" >&2
    fail=1
  fi
}
all='["a","b","c","d","e","f","g","q"]'
run=(JUNIT="$work/junit.xml" LISTING="$work/list.json")

expect '["a","e","q"]' "records only fully passed crates" "${run[@]}" CRATES="$all"
expect '["a"]' "never records crates outside the selection" "${run[@]}" CRATES='["a","z"]'
expect '[]' "a failing integration test binary fails its crate" "${run[@]}" CRATES='["b"]'
expect '[]' "tests that never ran (fail-fast/cancel) fail their crate" "${run[@]}" CRATES='["d"]'
expect '[]' "a crate with no tests is not recorded from a failed run" "${run[@]}" CRATES='["c"]'
expect '[]' "a timeout or error fails its crate" "${run[@]}" CRATES='["f"]'
expect '[]' "a skipped test fails its crate" "${run[@]}" CRATES='["g"]'
expect '[]' "missing JUnit report records nothing" JUNIT="$work/none.xml" LISTING="$work/list.json" CRATES="$all"
: > "$work/empty.json"
expect '[]' "missing listing records nothing" JUNIT="$work/junit.xml" LISTING="$work/empty.json" CRATES="$all"

sed 's#<testcase name="flaky"#<testcase name="flaky2"#' "$work/junit.xml" > "$work/renamed.xml"
expect '["e","q"]' "a test missing from the report fails its crate" JUNIT="$work/renamed.xml" LISTING="$work/list.json" CRATES="$all"

sed 's#<flakyFailure#<failure#; s#</flakyFailure>#</failure>#' "$work/junit.xml" > "$work/itfail.xml"
expect '["e","q"]' "a failure in any binary of a crate fails the crate" JUNIT="$work/itfail.xml" LISTING="$work/list.json" CRATES="$all"

sed 's#<flakyFailure#<rerunFailure#; s#</flakyFailure>#</rerunFailure>#' "$work/junit.xml" > "$work/rerun.xml"
expect '["e","q"]' "a rerun failure fails the crate" JUNIT="$work/rerun.xml" LISTING="$work/list.json" CRATES="$all"

head -c 400 "$work/junit.xml" > "$work/truncated.xml"
expect '[]' "a truncated report records nothing it lacks" JUNIT="$work/truncated.xml" LISTING="$work/list.json" CRATES='["a","e","q"]'

# Over 1 MiB of test names exceeds both ARG_MAX and MAX_ARG_STRLEN.
big=$(printf 'long_test_name_padding_padding_padding_%06d\n' $(seq 1 30000))
awk 'BEGIN { printf "{\"rust-suites\": {\"big\": {\"testcases\": {" }
  { printf "%s\"%s\": {\"filter-match\": {\"status\": \"matches\"}}", (NR > 1 ? "," : ""), $0 }
  END { print "}}}}" }' <<< "$big" > "$work/big.json"
awk 'BEGIN { print "<testsuites><testsuite name=\"big\">" }
  { printf "<testcase name=\"%s\" classname=\"big\"/>\n", $0 }
  END { print "</testsuite></testsuites>" }' <<< "$big" > "$work/big.xml"
expect '["big"]' "a report larger than the argument limit is handled" JUNIT="$work/big.xml" LISTING="$work/big.json" CRATES='["big"]'

exit "$fail"
