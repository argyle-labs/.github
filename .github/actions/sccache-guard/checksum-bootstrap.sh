#!/bin/bash
# Exports RUSTC_BOOTSTRAP=1 only for a rustc call cargo made with -Zchecksum-hash-algorithm
# (cargo's -Zchecksum-freshness). Build-script probes never carry it, so they see a stable rustc.
# Sourced by rustc-wrapper.sh; run directly it is the RUSTC_WRAPPER when sccache is off.
for a in "$@"; do
  case "$a" in
    -Zchecksum-hash-algorithm*|checksum-hash-algorithm=*) export RUSTC_BOOTSTRAP=1; break ;;
  esac
done
if [ "${BASH_SOURCE[0]}" = "$0" ]; then exec "$@"; fi
