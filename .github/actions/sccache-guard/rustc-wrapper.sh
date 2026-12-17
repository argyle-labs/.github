#!/bin/bash
set -uo pipefail
limit=${SCCACHE_WRAP_TIMEOUT:-1800}
grace=${SCCACHE_WRAP_KILL_GRACE:-5}
beat=${SCCACHE_WRAP_BEAT:-30}
rt=${RUNNER_TEMP:-}
flag=${SCCACHE_BYPASS_FLAG:-${rt:-/tmp}/sccache-bypass-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-${GITHUB_JOB:-job}}
fixed=${rt:+$rt/sccache-bypass}
since=

if [ -n "$rt" ] && [ -n "${GITHUB_RUN_ID:-}" ] && [ ! -e "$rt/sccache-wrap.job" ]; then
  printf '%s:%s' "$GITHUB_RUN_ID" "${GITHUB_RUN_ATTEMPT:-0}" > "$rt/sccache-wrap.job" 2>/dev/null
fi

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# Sets since to the start of the nearest cargo ancestor (or SCCACHE_BYPASS_SINCE
# if later): a flag older than this was left by an earlier build step or attempt.
# Runs without a subshell so the warning marker is claimed by the main shell.
build_start() {
  local s=${SCCACHE_BYPASS_SINCE:-0} c msg
  if ! command -v ps >/dev/null 2>&1 || ! ps -o pid= -p $$ >/dev/null 2>&1; then
    if [ "${BASHPID:-$$}" = "$$" ] && [ -n "$rt" ] && mkdir "$rt/sccache-wrap.nops" 2>/dev/null; then
      msg="ps with -o is unavailable; bypass flags are dated only by SCCACHE_BYPASS_SINCE."
      echo "::warning title=sccache bypass::$msg" >&2
      if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "**sccache bypass: $msg**" >> "$GITHUB_STEP_SUMMARY"; fi
    fi
    since=$s
    return
  fi
  c=$(ps -Ao pid=,ppid=,etime=,comm= 2>/dev/null | awk -v p="$PPID" -v now="$(date +%s)" '
    { par[$1] = $2; et[$1] = $3; cm[$1] = $4 }
    END {
      for (n = 0; n < 32 && (p in par); n++) {
        if (cm[p] ~ /(^|\/)cargo$/) {
          t = et[p]; d = 0
          if (index(t, "-")) { split(t, a, "-"); d = a[1]; t = a[2] }
          k = split(t, b, ":"); secs = 0
          for (i = 1; i <= k; i++) secs = secs * 60 + b[i]
          print now - (d * 86400 + secs); exit
        }
        p = par[p]
      }
    }')
  if [ -n "$c" ] && [ "$c" -gt "$s" ]; then s=$c; fi
  since=$s
}

bypassed() {
  local f m
  for f in "$flag" ${fixed:+"$fixed"}; do
    [ -e "$f" ] || continue
    [ -n "$since" ] || build_start
    m=$(mtime "$f") || return 0
    [ "${m:-0}" -ge "$since" ] && return 0
  done
  return 1
}

# Touches sccache-wrap.alive only when some in-flight rustc of this build gained
# CPU time; the lock and state mtime keep it to one ps per interval per job.
heartbeat() {
  local st="$rt/sccache-wrap.cpu" lock="$rt/sccache-wrap.lock" now dir
  now=$(date +%s)
  [ $((now - $(mtime "$st" || echo 0))) -ge "$beat" ] || return 0
  if ! mkdir "$lock" 2>/dev/null; then
    [ $((now - $(mtime "$lock" || echo "$now"))) -gt $((beat * 2)) ] || return 0
    # Only one taker wins the rename, so two wrappers cannot both clear a stale lock.
    rmdir "$lock.stale.$$" 2>/dev/null
    mv "$lock" "$lock.stale.$$" 2>/dev/null || return 0
    rmdir "$lock.stale.$$" 2>/dev/null
    mkdir "$lock" 2>/dev/null || return 0
  fi
  dir=${CARGO_TARGET_DIR:-${GITHUB_WORKSPACE:-$PWD}}
  if ps -Ao pid=,time=,args= 2>/dev/null | awk -v d="$dir" -v prev="$st" -v st="$st.new.$$" '
    BEGIN { while ((getline l < prev) > 0) { split(l, x, " "); old[x[1]] = x[2] } }
    $3 ~ /(^|\/)rustc$/ && index($0, d) {
      t = $2; dd = 0
      if (index(t, "-")) { split(t, a, "-"); dd = a[1]; t = a[2] }
      k = split(t, b, ":"); c = 0
      for (i = 1; i <= k; i++) c = c * 60 + b[i]
      c += dd * 86400
      print $1, c > st
      if (c > ($1 in old ? old[$1] : 0)) up = 1
    }
    END { close(st); exit !up }'; then
    : > "$rt/sccache-wrap.alive"
  fi
  [ -e "$st.new.$$" ] || : > "$st.new.$$"
  mv -f "$st.new.$$" "$st"
  rmdir "$lock" 2>/dev/null
}

watch() {
  local pid=$1 mode=$2 i
  for ((i = 0; ; i++)); do
    kill -0 "$pid" 2>/dev/null || exit 0
    if [ "$mode" = kill ]; then
      [ "$i" -ge "$limit" ] && : > "$flag"
      if [ "$i" -ge "$limit" ] || bypassed; then
        : > "$buf.killed"
        kill "$pid" 2>/dev/null
        for ((n = 0; n < grace; n++)); do
          kill -0 "$pid" 2>/dev/null || exit 0
          sleep 1
        done
        kill -KILL "$pid" 2>/dev/null
        exit 0
      fi
    fi
    if [ -n "$rt" ] && [ $((i % beat)) -eq $((beat - 1)) ]; then heartbeat; fi
    sleep 1
  done
}

pid='' dog='' stopper='' buf=''
# shellcheck disable=SC2317,SC2329  # invoked via trap
cleanup() {
  # shellcheck disable=SC2086
  kill $pid $dog $stopper 2>/dev/null
  [ -z "$buf" ] || rm -f "$buf" "$buf.err" "$buf.killed"
  exit "$1"
}
trap 'cleanup 130' INT
trap 'cleanup 143' TERM

if bypassed; then
  "$@" <&0 &
  pid=$!
  watch "$pid" beat </dev/null >/dev/null 2>&1 &
  dog=$!
  wait "$pid"
  rc=$?
  kill "$dog" 2>/dev/null
  wait "$dog" 2>/dev/null
  pid='' dog=''
  exit "$rc"
fi

case "${SCCACHE_LOCAL_DIR:-}" in /*) unset SCCACHE_BUCKET SCCACHE_ENDPOINT SCCACHE_S3_USE_SSL SCCACHE_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY ;; esac

# Output is buffered so a killed client has forwarded nothing to cargo; a
# re-run then cannot repeat the rmeta artifact notice cargo already counted.
buf=$(mktemp "${rt:-/tmp}/sccache-wrap.XXXXXX") || exec "$@"
sccache "$@" <&0 >"$buf" 2>"$buf.err" &
pid=$!
watch "$pid" kill </dev/null >/dev/null 2>&1 &
dog=$!
wait "$pid" 2>/dev/null
rc=$?
kill "$dog" 2>/dev/null
wait "$dog" 2>/dev/null
pid='' dog=''
if [ -e "$buf.killed" ] && { [ "$rc" -eq 143 ] || [ "$rc" -eq 137 ]; }; then
  rm -f "$buf" "$buf.err" "$buf.killed"
  echo "warning: sccache stalled; compiling the rest of this job uncached" >&2
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && mkdir "$flag.reported" 2>/dev/null; then
    echo "**sccache stalled in job ${GITHUB_JOB:-job}; the rest of the job compiled uncached.**" >> "$GITHUB_STEP_SUMMARY"
  fi
  # Wait for the server to stop so no server-side rustc writes the outputs this re-run produces.
  sccache --stop-server </dev/null >/dev/null 2>&1 &
  stopper=$!
  for ((i = 0; i < 10; i++)); do
    kill -0 "$stopper" 2>/dev/null || break
    sleep 1
  done
  if ! kill -0 "$stopper" 2>/dev/null; then wait "$stopper" 2>/dev/null; stopper=''; fi
  exec "$@"
fi
if [ "$rc" -ne 0 ] && [ ! -s "$buf" ] && [ ! -s "$buf.err" ]; then
  rm -f "$buf" "$buf.err" "$buf.killed"
  {
    echo "warning: sccache exited $rc with no rustc output; retrying once with plain rustc"
    sccache --show-stats </dev/null 2>&1 || true
    if [ -n "${SCCACHE_ERROR_LOG:-}" ]; then tail -n 40 "$SCCACHE_ERROR_LOG" 2>/dev/null || true; fi
  } >&2
  exec "$@"
fi
cat "$buf"
cat "$buf.err" >&2
rm -f "$buf" "$buf.err" "$buf.killed"
exit "$rc"
