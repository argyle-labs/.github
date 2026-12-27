#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(HOLD="${RUNNER_TEMP:?}" /bin/bash "$here/cache.sh")
if [ -z "$dir" ]; then
  echo "no persistent target dir; using the job's own target/"
  exit 0
fi
echo "target dir: $dir"
echo "dir=$dir" >> "${GITHUB_OUTPUT:-/dev/null}"
{
  echo "CARGO_TARGET_DIR=$dir"
  if [ "${INCREMENTAL:-false}" = true ]; then echo "CARGO_INCREMENTAL=1"; fi
} >> "$GITHUB_ENV"
if [ -n "${CACHE_GID:-}" ] || [ -g "$(dirname "$(dirname "$(dirname "$(dirname "$dir")")")")" ]; then
  f="$RUNNER_TEMP/cargo-target-cache-umask.sh"
  chain=""
  if [ -n "${BASH_ENV:-}" ] && [ "$BASH_ENV" != "$f" ]; then chain=$(printf '. %q' "$BASH_ENV"); fi
  printf '%s\numask 0002\n' "$chain" > "$f"
  echo "BASH_ENV=$f" >> "$GITHUB_ENV"
fi
