#!/bin/bash
fail=0
is() {
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: want '$3', got '$2'" >&2; fail=$((fail + 1)); fi
}
lockfile() {
  printf '[[package]]\nname = "app"\nversion = "%s"\ndependencies = ["dep"]\n\n' "$1"
  printf '[[package]]\nname = "dep"\nversion = "%s"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' "$2"
}
