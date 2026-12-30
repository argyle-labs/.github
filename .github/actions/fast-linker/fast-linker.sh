#!/bin/bash
# Prints the KEY=VALUE env that links host-triple builds with mold (else lld)
# through clang, installing whichever is missing when INSTALL=true. Linux gnu
# only: macOS keeps the platform linker (ld-prime) and cross targets keep theirs.
# Target-scoped vars, so a step's own RUSTFLAGS for another target cannot clash.
set -euo pipefail

say() { echo "$*" >&2; }

if [ "$(uname -s)" != Linux ]; then
  say "linker: platform default ($({ ld -v 2>&1 || true; } | head -n 1))"
  exit 0
fi
triple=$(rustc -vV | sed -n 's/^host: //p')
case "$triple" in
  *-linux-gnu) ;;
  *) say "linker: default for $triple"; exit 0 ;;
esac

apt_install() {
  [ "${INSTALL:-false}" = true ] && command -v apt-get >/dev/null 2>&1 || return 1
  local sudo=
  [ "$(id -u)" = 0 ] || sudo=sudo
  $sudo apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive $sudo apt-get install -y -qq --no-install-recommends "$@" >/dev/null
}

command -v clang >/dev/null 2>&1 || apt_install clang || true
if ! command -v clang >/dev/null 2>&1; then
  say "::warning title=fast linker::clang unavailable; linking with the default linker"
  exit 0
fi
ld=
if command -v ld.mold >/dev/null 2>&1 || apt_install mold; then
  command -v ld.mold >/dev/null 2>&1 && ld=mold
fi
if [ -z "$ld" ] && { command -v ld.lld >/dev/null 2>&1 || apt_install lld; }; then
  command -v ld.lld >/dev/null 2>&1 && ld=lld
fi
if [ -z "$ld" ]; then
  say "::warning title=fast linker::neither mold nor lld available; linking with the default linker"
  exit 0
fi

var=$(printf '%s' "$triple" | tr 'a-z-' 'A-Z_')
say "linker: clang -fuse-ld=$ld ($("ld.$ld" --version | head -n 1)) for $triple"
echo "CARGO_TARGET_${var}_LINKER=clang"
echo "CARGO_TARGET_${var}_RUSTFLAGS=-C link-arg=-fuse-ld=$ld"
