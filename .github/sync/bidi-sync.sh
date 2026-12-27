#!/usr/bin/env bash
# Two-way branch/tag sync between Gitea and GitHub.
#
# Pairs come from .github/sync/pairs.json, because the cutover deletes the
# push mirrors they were generated from. The Gitea push_mirrors API is read
# only to warn about mirrors missing from that file.
#
# Per branch, with S = last-synced SHA stored on Gitea at
# refs/sync/github/<gh-owner>/<gh-repo>/<branch> (a leading "." in the repo
# name becomes "_", since ref components cannot start with ".")
#   equal                    -> nothing (record S if missing)
#   one side ancestor        -> fast-forward the behind side (never forced)
#   only on one side, S unset or that side != S
#                            -> create it on the other side
#   only on one side, that side == S
#                            -> deleted on purpose on the other side; delete it
#                               here too (lease on S) instead of resurrecting
#   any branch but main/master (SYNC_BRANCHES) -> not mirrored; feature
#                               branches and force-pushes never reach GitHub
#   refs/heads/archive/*     -> never created on the other side
#   diverged                 -> no push; one open Gitea issue labelled
#                               sync-conflict per repo, refreshed each run
# Tags are a union: a missing tag is created, an existing tag is never moved,
# a tag that differs is reported. Major tags (^v[0-9]+$) are moved on purpose
# by actions-major-tag.yml on Gitea, so GitHub's copy is set to Gitea's (leased
# force-push of that tag only); they are never copied toward Gitea.
# Repos where any .gitattributes at any branch tip on either side uses
# filter=lfs are skipped and fail the run: plain git pushes would leave their
# LFS objects behind.
# Any conflict or error exits nonzero.
#
# State refs are bookkeeping and are updated with a lease; branches are never
# forced.
#
# Env:
#   GITEA_HOST   e.g. gitea.scottkey.me
#   GITEA_TOKEN  Gitea token: read push_mirrors, write every paired repo
#   GH_TOKEN     GitHub token with repo+workflow scope (optional in DRY_RUN;
#                anonymous fetch then only reaches public repos)
#   PAIRS_FILE   defaults to pairs.json next to this script
#   DRY_RUN      1 = print the actions, write nothing
#   ONLY_REPO    optional Gitea owner/name to sync just that repo
set -uo pipefail

: "${GITEA_HOST:?}"; : "${GITEA_TOKEN:?}"
GH_TOKEN="${GH_TOKEN:-}"
DRY_RUN="${DRY_RUN:-0}"
ONLY_REPO="${ONLY_REPO:-}"
PAIRS_FILE="${PAIRS_FILE:-$(dirname "$0")/pairs.json}"
API="https://$GITEA_HOST/api/v1"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
FAILED=0
ACTIONS="$WORK/actions"; : > "$ACTIONS"
INCOMPLETE="$WORK/incomplete"; : > "$INCOMPLETE"

# Credentials reach git only through env-scoped config; nothing lands on disk.
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0="credential.https://$GITEA_HOST.helper"
export GIT_CONFIG_VALUE_0="!f() { echo username=oauth2; echo password=\$GITEA_TOKEN; }; f"
export GIT_CONFIG_KEY_1="credential.https://github.com.helper"
if [ -n "$GH_TOKEN" ]; then
  export GIT_CONFIG_VALUE_1="!f() { echo username=x-access-token; echo password=\$GH_TOKEN; }; f"
else
  export GIT_CONFIG_VALUE_1=''
fi
export GITEA_TOKEN GH_TOKEN

log() { printf '%s\n' "$*"; }
act() {
  printf '%s\t%s\n' "$1" "${*:2}" >> "$ACTIONS"
  if [ "$DRY_RUN" = 1 ]; then log "  [dry-run] $1 ${*:2}"; else log "  $1 ${*:2}"; fi
}
fail() { FAILED=$((FAILED+1)); printf '::error::%s\n' "$*"; }

gitea() { curl -fsS -H @<(printf 'Authorization: token %s\n' "$GITEA_TOKEN") -H 'Content-Type: application/json' "$@"; }

read_pairs() {
  jq -r '.pairs[] | "\(.gitea) \(.github)"' "$PAIRS_FILE" \
    | { if [ -n "$ONLY_REPO" ]; then awk -v r="$ONLY_REPO" '$1 == r'; else cat; fi; }
}

api_pairs() {
  local out="$1" errs="$2" page=1 resp names r mirrors
  while :; do
    resp=$(gitea "$API/repos/search?limit=50&page=$page" 2>&1) || { echo "list Gitea repos: $resp" >> "$errs"; return; }
    names=$(printf '%s' "$resp" | jq -r '.data[] | select(.mirror | not) | .full_name')
    [ -z "$names" ] && break
    while IFS= read -r r; do
      mirrors=$(gitea "$API/repos/$r/push_mirrors" 2>&1) || { echo "$r push_mirrors: $mirrors" >> "$errs"; continue; }
      printf '%s' "$mirrors" | jq -r --arg r "$r" '.[]?.remote_address
          | select(test("^https://github\\.com/"))
          | sub("^https://github\\.com/"; "") | sub("\\.git$"; "") | "\($r) \(.)"' >> "$out"
    done <<< "$names"
    page=$((page+1))
  done
}

check_drift() {
  local out="$WORK/api-pairs" errs="$WORK/api-errors" known line
  : > "$out"; : > "$errs"
  api_pairs "$out" "$errs"
  while IFS= read -r line; do fail "drift check: $line"; done < "$errs"
  known=$(jq -r '(.pairs + .excluded)[] | "\(.gitea) \(.github)"' "$PAIRS_FILE" | sort -u)
  while IFS= read -r line; do
    [ -n "$line" ] && printf '::warning::push mirror not in pairs.json (not synced): %s\n' "$line"
  done < <(comm -23 <(sort -u "$out") <(printf '%s\n' "$known"))
}

ensure_label() {
  local repo="$1" page=1 resp id=""
  while [ -z "$id" ]; do
    resp=$(gitea "$API/repos/$repo/labels?limit=50&page=$page") || return 1
    [ "$(printf '%s' "$resp" | jq length)" -eq 0 ] && break
    id=$(printf '%s' "$resp" | jq -r '.[] | select(.name=="sync-conflict") | .id' | head -1)
    page=$((page+1))
  done
  if [ -z "$id" ]; then
    id=$(gitea -X POST "$API/repos/$repo/labels" \
      -d '{"name":"sync-conflict","color":"#d73a4a","description":"Gitea and GitHub diverged"}' | jq -r .id) || return 1
  fi
  printf '%s' "$id"
}

report_conflicts() {
  local repo="$1" body="$2" resp num label
  resp=$(gitea "$API/repos/$repo/issues?state=open&type=issues&labels=sync-conflict") \
    || { fail "$repo: list sync-conflict issues failed"; return; }
  num=$(printf '%s' "$resp" | jq -r '[.[] | select(any(.labels[]; .name == "sync-conflict"))][0].number // empty')
  if [ -z "$body" ]; then
    [ -z "$num" ] && return
    act close-issue "$repo#$num"
    [ "$DRY_RUN" = 1 ] && return
    gitea -X PATCH "$API/repos/$repo/issues/$num" -d '{"state":"closed"}' >/dev/null || fail "$repo: close issue #$num failed"
    return
  fi
  if [ -n "$num" ]; then
    act refresh-issue "$repo#$num"
    [ "$DRY_RUN" = 1 ] && return
    jq -n --arg b "$body" '{body:$b}' | gitea -X PATCH "$API/repos/$repo/issues/$num" -d @- >/dev/null \
      || fail "$repo: refresh issue #$num failed"
  else
    act open-issue "$repo"
    [ "$DRY_RUN" = 1 ] && return
    label=$(ensure_label "$repo") || { fail "$repo: sync-conflict label failed"; return; }
    jq -n --arg b "$body" --argjson l "$label" '{title:"Gitea/GitHub sync conflict", body:$b, labels:[$l]}' \
      | gitea -X POST "$API/repos/$repo/issues" -d @- >/dev/null || fail "$repo: open issue failed"
  fi
}

push() {
  local remote="$1"; shift
  [ "$#" -eq 0 ] && return 0
  [ "$DRY_RUN" = 1 ] && return 0
  git -C "$DIR" push --quiet --atomic "$remote" "$@" || { fail "$PAIR: push to $remote failed: $*"; return 1; }
}

mark_incomplete() { printf '%s\n' "$1" >> "$INCOMPLETE"; }

lfs_check() {
  local tip rc
  for tip in $(git -C "$DIR" for-each-ref --format='%(objectname)' refs/gitea/heads refs/github/heads | sort -u); do
    git -C "$DIR" grep -q 'filter=lfs' "$tip" -- '.gitattributes' '*.gitattributes'
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    [ "$rc" -eq 1 ] || return 2
  done
  return 1
}

sync_pair() {
  local repo="$1" ghrepo="$2" err
  PAIR="$repo -> github:$ghrepo"
  DIR="$WORK/$(printf '%s__%s' "$repo" "$ghrepo" | tr '/' '_')"
  local state="refs/sync/github/${ghrepo/\/./\/_}"
  log "=== $PAIR"
  git init --quiet --bare "$DIR"
  git -C "$DIR" remote add gitea "https://$GITEA_HOST/$repo.git"
  git -C "$DIR" remote add github "https://github.com/$ghrepo.git"
  if ! err=$(git -C "$DIR" fetch --quiet --no-tags gitea \
      "+refs/heads/*:refs/gitea/heads/*" "+refs/tags/*:refs/gitea/tags/*" "+$state/*:refs/state/*" 2>&1); then
    fail "$PAIR: fetch from Gitea failed: $err"; mark_incomplete "$repo"; return
  fi
  if ! err=$(git -C "$DIR" fetch --quiet --no-tags github \
      "+refs/heads/*:refs/github/heads/*" "+refs/tags/*:refs/github/tags/*" 2>&1); then
    fail "$PAIR: fetch from GitHub failed: $err"; mark_incomplete "$repo"; return
  fi
  lfs_check
  case $? in
    0) act skip-lfs "$PAIR"; fail "$PAIR: uses Git LFS; not synced"; mark_incomplete "$repo"; return ;;
    2) fail "$PAIR: LFS check failed"; mark_incomplete "$repo"; return ;;
  esac

  local to_gitea=() to_github=() state_set=() state_lease=() del_gitea=() del_github=() conflicts=""
  local b gt gh s
  while IFS= read -r b; do
    [ -z "$b" ] && continue
    case " ${SYNC_BRANCHES:-main master} " in
      *" $b "*) ;;
      *) act skip-branch "$PAIR $b (only the default branch is mirrored)"; continue ;;
    esac
    gt=$(git -C "$DIR" rev-parse --verify --quiet "refs/gitea/heads/$b" || true)
    gh=$(git -C "$DIR" rev-parse --verify --quiet "refs/github/heads/$b" || true)
    s=$(git -C "$DIR" rev-parse --verify --quiet "refs/state/$b" || true)
    if [ "$gt" = "$gh" ]; then
      if [ "$s" != "$gt" ]; then
        act record "$PAIR $b ${gt:0:12}"
        state_set+=("$gt:$state/$b"); state_lease+=("--force-with-lease=$state/$b:$s")
      fi
      printf 'equal\t%s\n' "$PAIR $b" >> "$ACTIONS"
    elif [ -n "$gt" ] && [ -z "$gh" ]; then
      if [ "$gt" = "$s" ]; then
        act delete-gitea "$PAIR $b (deleted on GitHub, Gitea unchanged at ${gt:0:12})"
        del_gitea+=("$b:$gt")
        state_set+=(":$state/$b"); state_lease+=("--force-with-lease=$state/$b:$s")
      elif [[ "$b" == archive/* ]]; then
        act skip-archive "$PAIR $b (gitea only)"
      else
        act create-github "$PAIR $b ${gt:0:12}"
        to_github+=("$gt:refs/heads/$b")
        state_set+=("$gt:$state/$b"); state_lease+=("--force-with-lease=$state/$b:$s")
      fi
    elif [ -z "$gt" ] && [ -n "$gh" ]; then
      if [ "$gh" = "$s" ]; then
        act delete-github "$PAIR $b (deleted on Gitea, GitHub unchanged at ${gh:0:12})"
        del_github+=("$b:$gh")
        state_set+=(":$state/$b"); state_lease+=("--force-with-lease=$state/$b:$s")
      elif [[ "$b" == archive/* ]]; then
        act skip-archive "$PAIR $b (github only)"
      else
        act create-gitea "$PAIR $b ${gh:0:12}"
        to_gitea+=("$gh:refs/heads/$b")
        state_set+=("$gh:$state/$b"); state_lease+=("--force-with-lease=$state/$b:$s")
      fi
    elif git -C "$DIR" merge-base --is-ancestor "$gh" "$gt" 2>/dev/null; then
      act ff-github "$PAIR $b ${gh:0:12}..${gt:0:12}"
      to_github+=("$gt:refs/heads/$b")
      state_set+=("$gt:$state/$b"); state_lease+=("--force-with-lease=$state/$b:$s")
    elif git -C "$DIR" merge-base --is-ancestor "$gt" "$gh" 2>/dev/null; then
      act ff-gitea "$PAIR $b ${gt:0:12}..${gh:0:12}"
      to_gitea+=("$gh:refs/heads/$b")
      state_set+=("$gh:$state/$b"); state_lease+=("--force-with-lease=$state/$b:$s")
    else
      act diverged "$PAIR $b gitea=$gt github=$gh"
      conflicts+="- branch \`$b\` → github.com/$ghrepo: gitea \`$gt\`, github \`$gh\`"$'\n'
    fi
  done < <( { git -C "$DIR" for-each-ref --format='%(refname:strip=3)' refs/gitea/heads refs/github/heads; } | sort -u)

  local t tt tg majors=()
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    tt=$(git -C "$DIR" rev-parse --verify --quiet "refs/gitea/tags/$t" || true)
    tg=$(git -C "$DIR" rev-parse --verify --quiet "refs/github/tags/$t" || true)
    if [ "$tt" = "$tg" ]; then
      :
    elif [[ "$t" =~ ^v[0-9]+$ ]]; then
      if [ -n "$tt" ]; then
        act move-major-github "$PAIR $t ${tg:0:12}..${tt:0:12}"; majors+=("$t:$tg:$tt")
      else
        act skip-major "$PAIR $t (github only)"
      fi
    elif [ -n "$tt" ] && [ -z "$tg" ]; then
      act tag-github "$PAIR $t"; to_github+=("$tt:refs/tags/$t")
    elif [ -z "$tt" ] && [ -n "$tg" ]; then
      act tag-gitea "$PAIR $t"; to_gitea+=("$tg:refs/tags/$t")
    else
      act tag-conflict "$PAIR $t gitea=$tt github=$tg"
      conflicts+="- tag \`$t\` → github.com/$ghrepo: gitea \`$tt\`, github \`$tg\`"$'\n'
    fi
  done < <( { git -C "$DIR" for-each-ref --format='%(refname:strip=3)' refs/gitea/tags refs/github/tags; } | sort -u)

  if [ -n "$conflicts" ]; then
    FAILED=$((FAILED+1))
    printf '%s' "$conflicts" >> "$WORK/conflicts.$(printf '%s' "$repo" | tr '/' '_')"
  fi
  [ "$DRY_RUN" = 1 ] && return

  local d
  push github ${to_github[@]+"${to_github[@]}"} || return
  push gitea ${to_gitea[@]+"${to_gitea[@]}"} || return
  for d in ${majors[@]+"${majors[@]}"}; do
    IFS=: read -r t tg tt <<< "$d"
    git -C "$DIR" push --quiet --force-with-lease="refs/tags/$t:$tg" github "$tt:refs/tags/$t" \
      || { fail "$PAIR: move tag $t on github failed"; return; }
  done
  for d in ${del_github[@]+"${del_github[@]}"}; do
    git -C "$DIR" push --quiet --force-with-lease="refs/heads/${d%%:*}:${d#*:}" github ":refs/heads/${d%%:*}" \
      || { fail "$PAIR: delete github ${d%%:*} failed"; return; }
  done
  for d in ${del_gitea[@]+"${del_gitea[@]}"}; do
    git -C "$DIR" push --quiet --force-with-lease="refs/heads/${d%%:*}:${d#*:}" gitea ":refs/heads/${d%%:*}" \
      || { fail "$PAIR: delete gitea ${d%%:*} failed"; return; }
  done
  if [ "${#state_set[@]}" -gt 0 ]; then
    git -C "$DIR" push --quiet --atomic "${state_lease[@]}" gitea "${state_set[@]}" \
      || fail "$PAIR: state ref update failed"
  fi
}

main() {
  local pairs repo ghrepo f body
  [ -r "$PAIRS_FILE" ] || { fail "pairs file $PAIRS_FILE not readable"; exit 1; }
  check_drift
  pairs=$(read_pairs)
  [ -z "$pairs" ] && { fail "no pairs in $PAIRS_FILE${ONLY_REPO:+ for $ONLY_REPO}"; exit 1; }
  log "$(printf '%s\n' "$pairs" | wc -l | tr -d ' ') pair(s)"
  while read -r repo ghrepo; do
    sync_pair "$repo" "$ghrepo"
  done <<< "$pairs"

  for repo in $(printf '%s\n' "$pairs" | awk '{print $1}' | sort -u); do
    grep -qxF "$repo" "$INCOMPLETE" && continue
    f="$WORK/conflicts.$(printf '%s' "$repo" | tr '/' '_')"
    body=""
    if [ -s "$f" ]; then
      body="Gitea and GitHub diverged; mirror-sync pushed nothing for these refs. Reconcile by hand (merge or rebase on one side, then let the next run fast-forward the other)."$'\n\n'"$(cat "$f")"
    fi
    report_conflicts "$repo" "$body"
  done

  log "--- summary"
  cut -f1 "$ACTIONS" | sort | uniq -c
  grep -E '^(diverged|tag-conflict|skip-lfs)' "$ACTIONS" || true
  log "failures: $FAILED"
  [ "$FAILED" -eq 0 ]
}
main "$@"
