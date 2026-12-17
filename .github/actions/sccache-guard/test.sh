#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/guard.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat > "$work/bin/sccache" <<'T'
#!/bin/bash
[ "$*" = "--show-stats --stats-format json" ] || exit 1
cat "$STATS"
T
chmod +x "$work/bin/sccache"

cat > "$work/quota.log" <<'T'
[2026-11-01T00:00:00Z INFO sccache::server] server started
[2026-11-01T00:00:01Z ERROR sccache::server] cache write failed: S3 PutObject status code 403: QuotaExceeded: bucket quota exceeded
[2026-11-01T00:00:02Z ERROR sccache::compiler] rustc error: could not compile foo
[2026-11-01T00:00:03Z ERROR sccache::compiler] rustc error: could not compile bar
[2026-11-01T00:00:04Z ERROR sccache::server] s3 client error: connection reset
[2026-11-01T00:00:05Z ERROR sccache::compiler] error reading dep-info
[2026-11-01T00:00:06Z ERROR sccache::compiler] error: linker failed
[2026-11-01T00:00:07Z ERROR sccache::compiler] error: build script failed
T

cat > "$work/secrets.log" <<'T'
[2026-11-01T00:00:02Z ERROR sccache::server] AccessDenied request https://s3/x?X-Amz-Credential=GK0123456789abcdef&X-Amz-Signature=deadbeefcafe failed
[2026-11-01T00:00:03Z DEBUG sccache::server] AccessDenied Authorization: AWS4-HMAC-SHA256 Credential=GKsecretsecretsecret, secret_access_key=hunter2
[2026-11-01T00:00:04Z ERROR sccache::server] status code 403: s3 secret 5f3c0123456789abcdef0123456789abcdef0123456789abcdef0123456789ab in bucket orca-sccache
[2026-11-01T00:00:05Z ERROR sccache::server] Forbidden: s3 aws secret wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY rejected
[2026-11-01T00:00:06Z ERROR sccache::server] Forbidden: s3 Authorization: Bearer tok3nvalue123 rejected
T

cat > "$work/sig.log" <<'T'
[2026-11-01T00:00:01Z ERROR sccache::server] PutObject: SignatureDoesNotMatch
T

fail=0
expect() {
  local want=$1 name=$2 event=$3 stats=$4 must=$5 mustnot=$6 log=${7:-$work/quota.log} got=pass out
  printf '%s' "$stats" > "$work/stats.json"
  out=$(PATH="$work/bin:$PATH" STATS="$work/stats.json" GITHUB_EVENT_NAME=$event \
    SCCACHE_BYPASS_FLAG="$work/none" GITHUB_STEP_SUMMARY='' \
    bash "$script" stats "$log" 2>&1) || got=fail
  if [ "$got" = "$want" ] && [[ "$out" == *"$must"* ]] && { [ -z "$mustnot" ] || [[ "$out" != *"$mustnot"* ]]; }; then
    echo "ok: $name ($want)"
  else
    echo "FAIL: $name should $want [$must] without [$mustnot], got $got: $out" >&2
    fail=1
  fi
}

ro='{"stats":{"cache_write_errors":74,"cache_writes":0}}'
expect pass "read-only on push names the cause" push "$ro" QuotaExceeded ""
expect pass "credentials scrubbed" push "$ro" "X-Amz-Signature=***" deadbeefcafe "$work/secrets.log"
expect pass "secret key scrubbed" push "$ro" "::warning" hunter2 "$work/secrets.log"
expect pass "access key id scrubbed" push "$ro" "::warning" GK0123456789abcdef "$work/secrets.log"
expect pass "bucket name survives" push "$ro" orca-sccache "" "$work/secrets.log"
expect pass "status code survives" push "$ro" "status code 403" "" "$work/secrets.log"
expect pass "bare hex secret scrubbed" push "$ro" "s3 secret ***" 5f3c0123456789abcdef "$work/secrets.log"
expect pass "base64 secret scrubbed" push "$ro" "aws secret ***" wJalrXUtnFEMI "$work/secrets.log"
expect pass "bearer token scrubbed" push "$ro" "Authorization: ***" tok3nvalue123 "$work/secrets.log"
expect pass "read-only on push warns, never errors" push "$ro" "::warning title=sccache READ-ONLY" "::error"
expect pass "read-only on pull_request warns" pull_request "$ro" "::warning title=sccache READ-ONLY" ""
expect pass "some writes succeeded" push '{"stats":{"cache_write_errors":3,"cache_writes":10}}' "" READ-ONLY
expect pass "no write errors" push '{"stats":{"cache_write_errors":0,"cache_writes":0}}' "" READ-ONLY
expect pass "pretty-printed stats parsed" push $'{\n  "stats": {\n    "cache_write_errors" : 74,\n    "cache_writes" : 0\n  }\n}' "::warning title=sccache READ-ONLY" "stats unreadable"
expect pass "pretty-printed stats with writes" push $'{\n  "stats": {\n    "cache_write_errors": 3,\n    "cache_writes": 10\n  }\n}' "" "stats unreadable"
expect pass "unreadable stats + quota log on push" push 'garbage' "stats unreadable" ""
expect pass "cause survives later unrelated errors" push "$ro" QuotaExceeded "linker failed"
expect pass "unreadable stats + SignatureDoesNotMatch" push 'garbage' SignatureDoesNotMatch "" "$work/sig.log"
expect pass "unreadable stats + quota log names cause" push 'garbage' "QuotaExceeded" hunter2
expect pass "unreadable stats + quota log on pull_request" pull_request 'garbage' "::warning title=sccache READ-ONLY" "::error"
printf '[2026-11-01T00:00:00Z INFO sccache::server] server started\n' > "$work/clean.log"
expect pass "unreadable stats + clean log warns" push 'garbage' "::warning title=sccache guard::stats unreadable" READ-ONLY "$work/clean.log"

cat > "$work/write.log" <<'T'
[2026-11-01T00:00:00Z ERROR sccache::server] storage write check failed
  PUT https://s3/x?X-Amz-Credential=GK0123456789abcdef%2Fus-east-1&X-Amz-Signature=deadbeefcafe
T
out=$(GITHUB_EVENT_NAME=push GITHUB_STEP_SUMMARY='' bash "$script" errlog "$work/write.log" 2>&1) && got=pass || got=fail
if [ "$got" = pass ] && [[ "$out" == *"::warning title=sccache READ-ONLY"* ]] && [[ "$out" == *"X-Amz-Signature=***"* ]] && [[ "$out" != *deadbeefcafe* ]] && [[ "$out" != *GK0123456789abcdef* ]]; then
  echo "ok: errlog output scrubbed (warns, passes)"
else
  echo "FAIL: errlog output should be scrubbed, got $got: $out" >&2
  fail=1
fi

out=$(AWS_SECRET_ACCESS_KEY=awssecretval AWS_SESSION_TOKEN=sesstok SCCACHE_S3_KEY_PREFIX=pfx \
  SCCACHE_S3_SECRET=s3secretval SCCACHE_BUCKET=orca-sccache GITHUB_EVENT_NAME=push GITHUB_STEP_SUMMARY='' \
  bash "$script" errlog "$work/none.log" 2>&1) || true
if [[ "$out" == *"::add-mask::awssecretval"* ]] && [[ "$out" == *"::add-mask::sesstok"* ]] \
  && [[ "$out" == *"::add-mask::s3secretval"* ]] && [[ "$out" == *"::add-mask::pfx"* ]] && [[ "$out" != *orca-sccache* ]]; then
  echo "ok: add-mask emitted for set secret env vars"
else
  echo "FAIL: add-mask lines missing, got: $out" >&2
  fail=1
fi
out=$(env -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN GITHUB_EVENT_NAME=push bash "$script" errlog "$work/none.log" 2>&1) || true
if [[ "$out" != *add-mask* ]]; then
  echo "ok: no add-mask for unset vars"
else
  echo "FAIL: add-mask emitted for unset vars: $out" >&2
  fail=1
fi

wrap="$(dirname "$script")/rustc-wrapper.sh"
mkdir -p "$work/wbin" "$work/tgt"
cat > "$work/wbin/sccache" <<'T'
#!/bin/bash
[ "${1:-}" = --stop-server ] && exit 0
[ "${1:-}" = --show-stats ] && { echo "stats-shown"; exit 0; }
echo cached >> "$WORK/sccache-calls"
[ "${HANG:-}" = silent ] && exit 2
[ "${HANG:-}" = 2 ] && sleep 3
[ "${HANG:-}" = 3 ] && { trap '' TERM; sleep 30; }
[ "${HANG:-}" = 4 ] && exec sleep 30
if [ "${HANG:-}" = 1 ]; then echo '{"artifact":"x.rmeta"}' >&2; sleep 30; fi
exec "$@"
T
cat > "$work/wbin/fakerustc" <<'T'
#!/bin/bash
echo ran >> "$WORK/runs"
echo '{"artifact":"x.rmeta"}' >&2
T
chmod +x "$work/wbin/sccache" "$work/wbin/fakerustc"
ln -sf "$(command -v perl)" "$work/wbin/rustc"
now=$(date +%s)
wrun() {
  local rt=$1; shift
  rm -f "$work/runs" "$work/sccache-calls"
  mkdir -p "$rt"
  env PATH="$work/wbin:$PATH" WORK="$work" RUNNER_TEMP="$rt" GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=build \
    GITHUB_STEP_SUMMARY='' CARGO_TARGET_DIR="$work/tgt" SCCACHE_BYPASS_SINCE="$now" "$@"
}
check() {
  if [ "$2" -eq 0 ]; then echo "ok: $1"; else echo "FAIL: $1" >&2; fail=1; fi
}
lines() { [ -e "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }

err=$(wrun "$work/rt1" HANG=1 SCCACHE_WRAP_TIMEOUT=1 bash "$wrap" fakerustc 2>&1 >/dev/null)
if [ "$(grep -c artifact <<< "$err")" = 1 ] && [ "$(lines "$work/runs")" = 1 ]; then r=0; else r=1; fi; check "killed client's output is not replayed" "$r"

flag="$work/rt2/sccache-bypass-4242-1-build"
mkdir -p "$work/rt2" && : > "$flag" && touch -t 202001010000 "$flag"
wrun "$work/rt2" bash "$wrap" fakerustc 2>/dev/null
if [ "$(lines "$work/sccache-calls")" = 1 ]; then r=0; else r=1; fi; check "stale run-attempt-job flag ignored" "$r"

mkdir -p "$work/rt3" && : > "$work/rt3/sccache-bypass" && touch -t 202001010000 "$work/rt3/sccache-bypass"
wrun "$work/rt3" bash "$wrap" fakerustc 2>/dev/null
if [ "$(lines "$work/sccache-calls")" = 1 ]; then r=0; else r=1; fi; check "stale fixed-name flag ignored" "$r"

: > "$work/rt3/sccache-bypass"
wrun "$work/rt3" SCCACHE_BYPASS_SINCE=$((now - 5)) bash "$wrap" fakerustc 2>/dev/null
if [ "$(lines "$work/sccache-calls")" = 0 ] && [ "$(lines "$work/runs")" = 1 ]; then r=0; else r=1; fi; check "fresh fixed-name flag bypasses sccache" "$r"

mkdir -p "$work/rt4" && echo 1111 > "$work/rt4/sccache-wrap.job"
wrun "$work/rt5" bash "$wrap" fakerustc 2>/dev/null
wrun "$work/rt4" bash "$wrap" fakerustc 2>/dev/null
if [ "$(cat "$work/rt5/sccache-wrap.job")" = 4242:1 ] && [ "$(cat "$work/rt4/sccache-wrap.job")" = 1111 ]; then r=0; else r=1; fi; check "job id written once" "$r"

# shellcheck disable=SC2016
burn='my $t = time; 1 while time - $t < 3'
wrun "$work/rt6" SCCACHE_WRAP_BEAT=1 bash "$wrap" rustc -e "$burn" "$work/tgt" 2>/dev/null
if [ -e "$work/rt6/sccache-wrap.alive" ]; then r=0; else r=1; fi; check "heartbeat while rustc burns CPU" "$r"
wrun "$work/rt7" HANG=2 SCCACHE_WRAP_BEAT=1 bash "$wrap" fakerustc 2>/dev/null
if [ ! -e "$work/rt7/sccache-wrap.alive" ]; then r=0; else r=1; fi; check "no heartbeat while sccache waits without compiling" "$r"
wrun "$work/rt9" SCCACHE_WRAP_BEAT=1 bash "$wrap" rustc -e "${burn/< 3/< 5}" "$work/tgt" 2>/dev/null &
long=$!
for ((i = 0; i < 40; i++)); do [ -e "$work/rt9/sccache-wrap.alive" ] && break; sleep 0.1; done
rm -f "$work/rt9/sccache-wrap.alive"
wait "$long"
if [ -e "$work/rt9/sccache-wrap.alive" ]; then r=0; else r=1; fi; check "one long rustc keeps refreshing the heartbeat" "$r"
out=$(printf 'fn main() {}' | wrun "$work/rt10" bash "$wrap" cat 2>/dev/null)
if [ "$out" = 'fn main() {}' ]; then r=0; else r=1; fi; check "stdin reaches a cached compile" "$r"
mkdir -p "$work/rt11" && : > "$work/rt11/sccache-bypass"
out=$(printf 'fn main() {}' | wrun "$work/rt11" SCCACHE_BYPASS_SINCE=$((now - 5)) bash "$wrap" cat 2>/dev/null)
if [ "$out" = 'fn main() {}' ]; then r=0; else r=1; fi; check "stdin reaches a bypassed compile" "$r"

mkdir -p "$work/rt12"
(exec env PATH="$work/wbin:$PATH" WORK="$work" RUNNER_TEMP="$work/rt12" HANG=4 bash "$wrap" fakerustc 2>/dev/null) &
w=$!
for ((i = 0; i < 50; i++)); do ls "$work/rt12"/sccache-wrap.?????? >/dev/null 2>&1 && break; sleep 0.1; done
sleep 0.3
client=$(pgrep -P "$w" | head -1)
kill -TERM "$w"
rc=0; wait "$w" || rc=$?
sleep 0.2
if [ "$rc" = 143 ] && ! ls "$work/rt12"/sccache-wrap.?????? >/dev/null 2>&1 && ! kill -0 "${client:-0}" 2>/dev/null; then r=0; else r=1; fi
check "TERM kills the client and removes buffers" "$r"

s0=$SECONDS
wrun "$work/rt13" HANG=3 SCCACHE_WRAP_TIMEOUT=1 SCCACHE_WRAP_KILL_GRACE=1 bash "$wrap" fakerustc 2>/dev/null
if [ "$(lines "$work/runs")" = 1 ] && [ $((SECONDS - s0)) -lt 10 ]; then r=0; else r=1; fi
check "client ignoring TERM is killed and the unit re-runs" "$r"

mkdir -p "$work/nops"
printf '#!/bin/bash\nexit 1\n' > "$work/nops/ps" && chmod +x "$work/nops/ps"
mkdir -p "$work/rt14" && : > "$work/rt14/sccache-bypass" && : > "$work/sum14"
for _ in 1 2; do
  wrun "$work/rt14" PATH="$work/nops:$work/wbin:$PATH" GITHUB_STEP_SUMMARY="$work/sum14" bash "$wrap" fakerustc 2>>"$work/err14" >/dev/null
done
if [ "$(grep -c 'title=sccache bypass::ps with -o is unavailable' "$work/err14")" = 1 ] && grep -q 'sccache bypass' "$work/sum14"; then r=0; else r=1; fi
check "missing ps -o warns once, to the log and the summary" "$r"

mkdir -p "$work/rt8/sccache-wrap.lock" && touch -t 203001010000 "$work/rt8/sccache-wrap.lock"
wrun "$work/rt8" SCCACHE_WRAP_BEAT=1 bash "$wrap" rustc -e "$burn" "$work/tgt" 2>/dev/null
if [ ! -e "$work/rt8/sccache-wrap.alive" ]; then r=0; else r=1; fi; check "held lock suppresses the heartbeat" "$r"

mkdir -p "$work/rt15" && echo 'server-log-tail' > "$work/rt15/err.log"
err=$(wrun "$work/rt15" HANG=silent SCCACHE_ERROR_LOG="$work/rt15/err.log" bash "$wrap" fakerustc 2>&1 >/dev/null)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(lines "$work/runs")" = 1 ] && [[ "$err" == *stats-shown* ]] && [[ "$err" == *server-log-tail* ]]; then r=0; else r=1; fi
check "silent sccache failure logs stats and the server log, then retries with plain rustc" "$r"

exit "$fail"
