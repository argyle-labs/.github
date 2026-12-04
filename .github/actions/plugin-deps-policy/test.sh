#!/usr/bin/env bash
set -euo pipefail

here=$(realpath "$(dirname "$0")")
export CARGO_REGISTRIES_GITEA_INDEX=sparse+https://gitea.invalid/api/packages/x/cargo/
fail=0

if out=$(cd "$here/fixtures/pass" && bash "$here/check.sh" 2>&1); then
  echo "ok: pass fixture"
else
  echo "FAIL: pass fixture: $out" >&2; fail=1
fi

if out=$(cd "$here/fixtures/fail" && bash "$here/check.sh" 2>&1); then
  echo "FAIL: fail fixture passed" >&2; fail=1
else
  for want in "orca-contract (>=0.2.1-rc.47)" "normal dependency on orca-derive" "build dependency on orca-openapi" "dev dependency on orca-utils" "orca-derive (>=0.2.1-rc.47) as \`derive\`" "dependency on orca-core (>=0.2.1-rc.47) as \`core\`" "orca-sys (>=0.2.1-rc.47) as \`orca-sys\` for target \`cfg(unix)\`" "dependency on orca-git"; do
    if grep -qF -- "$want" <<< "$out"; then echo "ok: flags $want"; else echo "FAIL: missing '$want' in: $out" >&2; fail=1; fi
  done
  if grep -qF "on orca-plugin-toolkit" <<< "$out"; then echo "FAIL: flagged the toolkit" >&2; fail=1; else echo "ok: toolkit allowed"; fi
  if grep -qF "orca-local" <<< "$out"; then echo "FAIL: flagged a path dep" >&2; fail=1; else echo "ok: path dep allowed"; fi
fi

if out=$(cd "$here/fixtures/pass" && CARGO_REGISTRIES_GITEA_INDEX='' bash "$here/check.sh" 2>&1); then
  echo "FAIL: unconfigured registry passed" >&2; fail=1
elif grep -qF '::error title=Plugin deps policy::cargo metadata failed' <<< "$out"; then
  echo "ok: metadata failure annotated"
else
  echo "FAIL: no metadata error annotation in: $out" >&2; fail=1
fi

exit "$fail"
