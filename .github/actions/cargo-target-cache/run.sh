#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(HOLD="${RUNNER_TEMP:?}" /bin/bash "$here/cache.sh")
if [ -z "$dir" ]; then
  if [ -n "${CI_PREBUILT_TARGET:-}" ] && [ -d "$CI_PREBUILT_TARGET" ] && [ -w "$CI_PREBUILT_TARGET" ]; then
    echo "no persistent target dir; building on the prebuilt dependencies at $CI_PREBUILT_TARGET"
    printf '%s\n' "CARGO_TARGET_DIR=$CI_PREBUILT_TARGET" CARGO_TARGET_CACHE_WARM=true >> "$GITHUB_ENV"
    exit 0
  fi
  echo "no persistent target dir; using the job's own target/"
  exit 0
fi
echo "target dir: $dir"
echo "dir=$dir" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "CARGO_TARGET_DIR=$dir" >> "$GITHUB_ENV"
[ ! -e "$RUNNER_TEMP/.cargo-target-cache.warm" ] || echo CARGO_TARGET_CACHE_WARM=true >> "$GITHUB_ENV"
/bin/bash "$here/mtimes.sh" restore "$dir"
if [ -n "${CACHE_GID:-}" ] || [ -g "$(dirname "$(dirname "$(dirname "$(dirname "$dir")")")")" ]; then
  if command -v setfacl >/dev/null 2>&1; then
    setfacl -m g::rwx,d:g::rwx "$dir" 2>/dev/null || echo "::notice title=cargo target cache::could not set a group ACL on $dir"
  else
    echo "::notice title=cargo target cache::setfacl not found; slot files keep the job's umask"
  fi
fi
