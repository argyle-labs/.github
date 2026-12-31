#!/bin/bash
prebuilt_warm() {
  [ -n "${CI_PREBUILT_KEY:-}" ] && [ "$(cat "$1/.complete" 2>/dev/null || true)" = "$CI_PREBUILT_KEY" ]
}
