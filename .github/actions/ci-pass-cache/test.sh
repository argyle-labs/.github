#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/.github/workflows"
cat > "$work/bin/curl" <<'T'
#!/usr/bin/env bash
echo "${@: -1}" >> "$URL_LOG"
printf 404
T
chmod +x "$work/bin/curl"
cd "$work/repo"
git init -q
cat > .github/workflows/ci.yml <<'T'
name: CI
on: push
jobs:
  build:
    runs-on: ci
    container:
      image: ci-rust:1.95.0
    steps:
      - uses: argyle-labs/.github/.github/actions/job-rust-build@main
        with:
          coverage: 'false'
  test:
    needs: build
    runs-on: ci
    strategy:
      matrix:
        partition: [1/2, 2/2]
    steps:
      - uses: argyle-labs/.github/.github/actions/job-rust-test@main
        with:
          partition: ${{ matrix.partition }}
  lint:
    needs: [test]
    runs-on: ci
    steps:
      - uses: argyle-labs/.github/.github/actions/job-rust-lint@main
      - run: |
          # kept: shell, not YAML
          echo lint
T

export PATH="$work/bin:$PATH" URL_LOG="$work/urls" GITHUB_OUTPUT="$work/out" WORKFLOW_FILE=.github/workflows/ci.yml
export ENDPOINT=cache:9000 S3_ACCESS_KEY=k S3_SECRET_KEY=s S3_REGION=garage BUCKET=b GITHUB_REPOSITORY=o/r MODE=check-batch FORCE=false
hashes='{"a":"aaa","b":"bbb"}'
marker() {
  : > "$GITHUB_OUTPUT"
  JOB=$1 ALSO=$2 JOB_ID=$3 "$here/job-suffixes.sh"
  SUFFIXES=$(sed -n 's/^suffixes=//p' "$GITHUB_OUTPUT") JOB=$(sed -n 's/^job=//p' "$GITHUB_OUTPUT") \
    ALSO=$(sed -n 's/^also=//p' "$GITHUB_OUTPUT") HASHES=$hashes "$here/batch.sh" > /dev/null
}
keys() {
  : > "$URL_LOG"
  marker build-nocov test-nocov@test build
  marker test-nocov '' test
  marker lint-enforce '' lint
  sort -u "$URL_LOG"
}
fail=0
moved() {
  local name=$1 want=$2 before=$3 after=$4 got
  got=$(comm -3 <(echo "$before") <(echo "$after") | sed -E 's|.*/ci-pass/o/r/([^/]+)/crate/([^/]+)/.*|\1:\2|' | sort -u | tr '\n' ' ')
  if [ "$got" = "$want" ]; then
    echo "ok: $name moves ${want:-nothing}"
  else
    echo "FAIL: $name moved '$got', want '$want'" >&2
    fail=1
  fi
}
edit() {
  local before
  before=$(keys)
  perl -0pi -e "$2" .github/workflows/ci.yml
  moved "$1" "$3" "$before" "$(keys)"
}

if [ "$(python3 "$here/job-def.py" dependents "$WORKFLOW_FILE" build 'job-rust-(test|coverage)@')" = test ]; then
  echo "ok: the test job of build is found"
else
  echo "FAIL: dependents of build is not test" >&2
  fail=1
fi
edit 'a lint job edit' 's/echo lint/echo lint --strict/' 'lint-enforce:a lint-enforce:b '
edit 'a test job edit' 's/partition: \[1\/2, 2\/2\]/partition: [1\/3, 2\/3, 3\/3]/' 'test-nocov:a test-nocov:b '
edit 'a build job edit' 's/coverage: .false./coverage: "false"/' 'build-nocov:a build-nocov:b '
edit 'comments and whitespace' 's/^jobs:\n/# top\n\njobs:\n  # the build\n/m; s/runs-on: ci\n/runs-on: ci   # runner\n\n/; s/needs: build/needs: build   /' ''
edit 'a change outside jobs' 's/^name: CI/name: Continuous/m' ''
edit 'a workflow-wide env change' 's/^on: push/on: push\nenv:\n  RUSTFLAGS: -Dwarnings/m' 'build-nocov:a build-nocov:b lint-enforce:a lint-enforce:b test-nocov:a test-nocov:b '
before=$(keys)
hashes='{"a":"aa2","b":"bbb"}'
moved 'a crate source change' 'build-nocov:a lint-enforce:a test-nocov:a ' "$before" "$(keys)"
: > "$URL_LOG"
WORKFLOW_FILE='' marker build-nocov '' build
if grep -qx 'http://cache:9000/b/ci-pass/o/r/build-nocov/crate/b/bbb' "$URL_LOG"; then
  echo "ok: no workflow-file keys by crate hash alone"
else
  echo "FAIL: no workflow-file still suffixed the key: $(cat "$URL_LOG")" >&2
  fail=1
fi
exit "$fail"
