#!/usr/bin/env bash
set -euo pipefail

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R "$(dirname "$0")/../.." "$work/gh"
here=$work/gh/actions/ci-pass-cache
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
permissions:
  contents: read
jobs:
  build:
    runs-on: ci
    container:
      image: ci-rust:1.95.0
    steps:
      - uses: argyle-labs/.github/.github/actions/job-rust-build@main
        with:
          coverage: 'false'
          slices: "a
            # inside a string
            b"
  test:
    needs: build
    runs-on: ci
    env:
      MSG: "a \"b\" c"
    strategy:
      matrix:
        partition: [1/2, 2/2]
    steps:
      - name: don't skip
        uses: argyle-labs/.github/.github/actions/job-rust-test@main
        with:
          partition: ${{ matrix.partition }}
  lint:
    needs: [test]
    runs-on: ci
    steps:
      - uses: argyle-labs/.github/.github/actions/job-rust-lint@main
      - run: |
          # kept: shell, not YAML
          echo "say \"hi\" # not a comment"
          cat <<'X'
          one

          two
          X
  coverage:
    needs:
      - lint
    runs-on: ci
    steps:
      - uses: argyle-labs/.github/.github/actions/job-rust-coverage@main
  reuse:
    uses: argyle-labs/.github/.github/workflows/reuse.yml@main
  own:
    runs-on: ci
    steps:
      - uses: ./.github/actions/job-rust-test
T
mkdir -p .github/actions/job-rust-test
echo 'runs: {using: composite, steps: []}' > .github/actions/job-rust-test/action.yml
cat > "$work/gh/workflows/reuse.yml" <<'T'
on: workflow_call
jobs:
  inner:
    runs-on: ci
    steps:
      - uses: argyle-labs/.github/.github/actions/job-rust-lint@main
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
  marker build-nocov "test-nocov@test+build test-nocov@coverage+build" build
  marker test-nocov '' test+build
  marker test-nocov '' coverage+build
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

expect() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: got '$2', want '$3'" >&2
    fail=1
  fi
}
expect 'test jobs of build, transitively' "$(python3 "$here/job-def.py" testers "$WORKFLOW_FILE" build | tr '\n' ' ')" 'coverage+build test+build '
expect 'build job of coverage, transitively' "$(python3 "$here/job-def.py" test-key "$WORKFLOW_FILE" coverage)" 'coverage+build'
expect 'build and test agree on the test key' "$(keys | grep -c '/test-nocov/crate/a/')" 2
err=$(python3 "$here/job-def.py" testers "$WORKFLOW_FILE" coverage 2>&1 || true)
expect 'no test job fails cleanly' "${err%% needs*}" '::error title=job-def::no job in .github/workflows/ci.yml'
err=$(python3 "$here/job-def.py" hash .github/workflows/missing.yml build 2>&1 || true)
expect 'a missing workflow fails cleanly' "$err" "::error title=job-def::workflow file '.github/workflows/missing.yml' does not exist"
all='build-nocov:a build-nocov:b lint-enforce:a lint-enforce:b test-nocov:a test-nocov:b '
edit 'a lint job edit' 's/echo "say/echo "shout/' 'lint-enforce:a lint-enforce:b '
edit 'a test job edit' 's/partition: \[1\/2, 2\/2\]/partition: [1\/3, 2\/3, 3\/3]/' 'test-nocov:a test-nocov:b '
edit 'a build job edit' 's/coverage: .false./coverage: "false"/' 'build-nocov:a build-nocov:b test-nocov:a test-nocov:b '
edit 'full-line comments and trailing whitespace' 's/^jobs:\n/# top\njobs:   \n  # the build\n/m; s/runs-on: ci\n/runs-on: ci   \n    # runner\n/' ''
edit 'a full-line comment after an apostrophe' 's/(- name: don.t skip\n)/\1        # after\n/' ''
edit 'a trailing comment on a value line' 's/needs: build/needs: build # upstream/' 'test-nocov:a test-nocov:b '
edit 'a full-line comment after an escaped quote' 's/(MSG: .*\n)/\1      # after\n/' ''
edit 'an escaped quote in a value' 's/a \\"b/a \\"z/' 'test-nocov:a test-nocov:b '
edit 'an escaped quote in a run line' 's/not a comment/still not a comment/' 'lint-enforce:a lint-enforce:b '
edit 'a comment-like line in a multi-line string' 's/# inside a string/# inside the string/' 'build-nocov:a build-nocov:b test-nocov:a test-nocov:b '
edit 'a heredoc blank line' 's/one\n\n/one\n/' 'lint-enforce:a lint-enforce:b '
edit 'the workflow name' 's/^name: CI/name: Continuous/m' ''
edit 'the on section' 's/^on: push/on: [push, pull_request]/m' "$all"
edit 'the permissions section' 's/contents: read/contents: write/' "$all"
edit 'a workflow-wide env change' 's/^on: (.*)\n/on: \1\nenv:\n  RUSTFLAGS: -Dwarnings\n/m' "$all"
action() {
  local before
  before=$(keys)
  echo "# changed" >> "$work/gh/actions/$2"
  moved "$1" "$3" "$before" "$(keys)"
}
action 'a job action README' job-rust-test/README.md ''
action 'a job action test.sh' job-rust-test/test.sh ''
action 'the test job action' job-rust-test/action.yml 'test-nocov:a test-nocov:b '
action 'the build job action' job-rust-build/action.yml 'build-nocov:a build-nocov:b test-nocov:a test-nocov:b '
action 'an unrelated action' deps-image/action.yml ''
action 'a script the build action reaches through an actions dir variable' plugin-toolkit-latest/update.sh "$all"
suffix() {
  : > "$GITHUB_OUTPUT"
  JOB=k ALSO='' JOB_ID=$1 "$here/job-suffixes.sh"
  sed -n 's/^suffixes=//p' "$GITHUB_OUTPUT"
}
changes() {
  local before
  before=$(suffix "$2")
  echo "${4:-# changed}" >> "$3"
  if [ "$before" != "$(suffix "$2")" ]; then
    echo "ok: $1 moves the $2 job"
  else
    echo "FAIL: $1 left the $2 job key unchanged" >&2
    fail=1
  fi
}
keeps() {
  local before
  before=$(suffix "$2")
  echo "# changed" >> "$3"
  if [ "$before" = "$(suffix "$2")" ]; then
    echo "ok: $1 keeps the $2 job"
  else
    echo "FAIL: $1 moved the $2 job key" >&2
    fail=1
  fi
}
changes 'the reusable workflow' reuse "$work/gh/workflows/reuse.yml" 'env: {X: y}'
changes 'an action the reusable workflow calls' reuse "$work/gh/actions/job-rust-lint/action.yml"
changes "the caller's own action" own .github/actions/job-rust-test/action.yml
keeps 'the shared action of the same name' own "$work/gh/actions/job-rust-test/action.yml"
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
