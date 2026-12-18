#!/usr/bin/env bash
# Two-way branch/tag sync between Gitea and GitHub.
#
# Pairs are discovered, not listed: every Gitea repo the token can see whose
# push_mirrors point at github.com becomes one (gitea repo, github repo) pair.
# A repo with two GitHub mirrors yields two pairs.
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
#   refs/heads/archive/*     -> never created on the other side
#   diverged                 -> no push; one open Gitea issue labelled
#                               sync-conflict per repo, refreshed each run
# Tags are a union: a missing tag is created, an existing tag is never moved,
# a tag that differs is reported. Any conflict or error exits nonzero.
#
# State refs are bookkeeping and are force-updated; branches never are.
#
# Env:
#   GITEA_HOST   e.g. gitea.scottkey.me
#   GITEA_TOKEN  Gitea token: read push_mirrors, write every mirrored repo
#   GH_TOKEN     GitHub token with repo+workflow scope (optional in DRY_RUN;
#                anonymous fetch then only reaches public repos)
#   DRY_RUN      1 = print the actions, write nothing
#   ONLY_REPO    optional Gitea owner/name to sync just that repo
set -uo pipefail

: "${GITEA_HOST:?}"; : "${GITEA_TOKEN:?}"
GH_TOKEN="${GH_TOKEN:-}"
DRY_RUN="${DRY_RUN:-0}"
ONLY_REPO="${ONLY_REPO:-}"
API="https://$GITEA_HOST/api/v1"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
FAILED=0
ACTIONS="$WORK/actions"; : > "$ACTIONS"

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

gitea() { curl -fsS -H "Authorization: token $GITEA_TOKEN" -H 'Content-Type: application/json' "$@"; }

list_pairs() {
  local page=1 out names r
  while :; do
    out=$(gitea "$API/repos/search?limit=50&page=$page") || { fail "list Gitea repos failed"; return; }
    names=$(printf '%s' "$out" | jq -r '.data[] | select(.mirror | not) | .full_name')
    [ -z "$names" ] && break
    while IFS= read -r r; do
      [ -n "$ONLY_REPO" ] && [ "$r" != "$ONLY_REPO" ] && continue
      gitea "$API/repos/$r/push_mirrors" 2>/dev/null \
        | jq -r --arg r "$r" '.[]?.remote_address
            | select(test("^https://github\\.com/"))
            | sub("^https://github\\.com/"; "") | sub("\\.git$"; "") | "\($r) \(.)"'
    done <<< "$names"
    page=$((page+1))
  done
}

ensure_label() {
  local repo="$1" id
  id=$(gitea "$API/repos/$repo/labels?limit=50" | jq -r '.[] | select(.name=="sync-conflict") | .id' | head -1)
  if [ -z "$id" ]; then
    id=$(gitea -X POST "$API/repos/$repo/labels" \
      -d '{"name":"sync-conflict","color":"#d73a4a","description":"Gitea and GitHub diverged"}' | jq -r .id)
  fi
  printf '%s' "$id"
}

report_conflicts() {
  local repo="$1" body="$2" num label
  num=$(gitea "$API/repos/$repo/issues?state=open&type=issues&labels=sync-conflict" 2>/dev/null | jq -r '[.[] | select(any(.labels[]; .name == "sync-conflict"))][0].number // empty')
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

sync_pair() {
  local repo="$1" ghrepo="$2"
  PAIR="$repo -> github:$ghrepo"
  DIR="$WORK/$(printf '%s__%s' "$repo" "$ghrepo" | tr '/' '_')"
  local state="refs/sync/github/${ghrepo/\/./\/_}"
  log "=== $PAIR"
  git init --quiet --bare "$DIR"
  git -C "$DIR" remote add gitea "https://$GITEA_HOST/$repo.git"
  git -C "$DIR" remote add github "https://github.com/$ghrepo.git"
  if ! git -C "$DIR" fetch --quiet --no-tags gitea \
      "+refs/heads/*:refs/gitea/heads/*" "+refs/tags/*:refs/gitea/tags/*" "+$state/*:refs/state/*" 2>/dev/null; then
    fail "$PAIR: fetch from Gitea failed"; return
  fi
  if ! git -C "$DIR" fetch --quiet --no-tags github \
      "+refs/heads/*:refs/github/heads/*" "+refs/tags/*:refs/github/tags/*" 2>/dev/null; then
    fail "$PAIR: fetch from GitHub failed"; return
  fi

  local to_gitea=() to_github=() state_set=() del_gitea=() del_github=() state_del=() conflicts=""
  local b gt gh s
  while IFS= read -r b; do
    [ -z "$b" ] && continue
    gt=$(git -C "$DIR" rev-parse --verify --quiet "refs/gitea/heads/$b" || true)
    gh=$(git -C "$DIR" rev-parse --verify --quiet "refs/github/heads/$b" || true)
    s=$(git -C "$DIR" rev-parse --verify --quiet "refs/state/$b" || true)
    if [ "$gt" = "$gh" ]; then
      [ "$s" != "$gt" ] && { act record "$PAIR $b ${gt:0:12}"; state_set+=("+$gt:$state/$b"); }
      printf 'equal\t%s\n' "$PAIR $b" >> "$ACTIONS"
    elif [ -n "$gt" ] && [ -z "$gh" ]; then
      if [ "$gt" = "$s" ]; then
        act delete-gitea "$PAIR $b (deleted on GitHub, Gitea unchanged at ${gt:0:12})"
        del_gitea+=("$b:$gt"); state_del+=(":$state/$b")
      elif [[ "$b" == archive/* ]]; then
        act skip-archive "$PAIR $b (gitea only)"
      else
        act create-github "$PAIR $b ${gt:0:12}"
        to_github+=("$gt:refs/heads/$b"); state_set+=("+$gt:$state/$b")
      fi
    elif [ -z "$gt" ] && [ -n "$gh" ]; then
      if [ "$gh" = "$s" ]; then
        act delete-github "$PAIR $b (deleted on Gitea, GitHub unchanged at ${gh:0:12})"
        del_github+=("$b:$gh"); state_del+=(":$state/$b")
      elif [[ "$b" == archive/* ]]; then
        act skip-archive "$PAIR $b (github only)"
      else
        act create-gitea "$PAIR $b ${gh:0:12}"
        to_gitea+=("$gh:refs/heads/$b"); state_set+=("+$gh:$state/$b")
      fi
    elif git -C "$DIR" merge-base --is-ancestor "$gh" "$gt" 2>/dev/null; then
      act ff-github "$PAIR $b ${gh:0:12}..${gt:0:12}"
      to_github+=("$gt:refs/heads/$b"); state_set+=("+$gt:$state/$b")
    elif git -C "$DIR" merge-base --is-ancestor "$gt" "$gh" 2>/dev/null; then
      act ff-gitea "$PAIR $b ${gt:0:12}..${gh:0:12}"
      to_gitea+=("$gh:refs/heads/$b"); state_set+=("+$gh:$state/$b")
    else
      act diverged "$PAIR $b gitea=$gt github=$gh"
      conflicts+="- branch \`$b\` → github.com/$ghrepo: gitea \`$gt\`, github \`$gh\`"$'\n'
    fi
  done < <( { git -C "$DIR" for-each-ref --format='%(refname:strip=3)' refs/gitea/heads refs/github/heads; } | sort -u)

  local t tt tg
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    tt=$(git -C "$DIR" rev-parse --verify --quiet "refs/gitea/tags/$t" || true)
    tg=$(git -C "$DIR" rev-parse --verify --quiet "refs/github/tags/$t" || true)
    if [ "$tt" = "$tg" ]; then
      :
    elif [ -n "$tt" ] && [ -z "$tg" ]; then
      act tag-github "$PAIR $t"; to_github+=("$tt:refs/tags/$t")
    elif [ -z "$tt" ] && [ -n "$tg" ]; then
      act tag-gitea "$PAIR $t"; to_gitea+=("$tg:refs/tags/$t")
    else
      act tag-conflict "$PAIR $t gitea=$tt github=$tg"
      conflicts+="- tag \`$t\` → github.com/$ghrepo: gitea \`$tt\`, github \`$tg\`"$'\n'
    fi
  done < <( { git -C "$DIR" for-each-ref --format='%(refname:strip=3)' refs/gitea/tags refs/github/tags; } | sort -u)

  local ok=1 d
  push github "${to_github[@]}" || ok=0
  push gitea "${to_gitea[@]}" || ok=0
  for d in "${del_github[@]}"; do
    [ "$DRY_RUN" = 1 ] && break
    git -C "$DIR" push --quiet --force-with-lease="refs/heads/${d%%:*}:${d#*:}" github ":refs/heads/${d%%:*}" \
      || { fail "$PAIR: delete github ${d%%:*} failed"; ok=0; }
  done
  for d in "${del_gitea[@]}"; do
    [ "$DRY_RUN" = 1 ] && break
    git -C "$DIR" push --quiet --force-with-lease="refs/heads/${d%%:*}:${d#*:}" gitea ":refs/heads/${d%%:*}" \
      || { fail "$PAIR: delete gitea ${d%%:*} failed"; ok=0; }
  done
  [ "$ok" = 1 ] && push gitea "${state_set[@]}" "${state_del[@]}"

  if [ -n "$conflicts" ]; then
    FAILED=$((FAILED+1))
    printf '%s' "$conflicts" >> "$WORK/conflicts.$(printf '%s' "$repo" | tr '/' '_')"
  fi
}

main() {
  local pairs repo ghrepo f body
  pairs=$(list_pairs)
  [ -z "$pairs" ] && { fail "no repos with GitHub push mirrors found"; exit 1; }
  log "$(printf '%s\n' "$pairs" | wc -l | tr -d ' ') pair(s)"
  while read -r repo ghrepo; do
    sync_pair "$repo" "$ghrepo"
  done <<< "$pairs"

  for repo in $(printf '%s\n' "$pairs" | awk '{print $1}' | sort -u); do
    f="$WORK/conflicts.$(printf '%s' "$repo" | tr '/' '_')"
    body=""
    if [ -s "$f" ]; then
      body="Gitea and GitHub diverged; mirror-sync pushed nothing for these refs. Reconcile by hand (merge or rebase on one side, then let the next run fast-forward the other)."$'\n\n'"$(cat "$f")"
    fi
    report_conflicts "$repo" "$body"
  done

  log "--- summary"
  cut -f1 "$ACTIONS" | sort | uniq -c
  grep -E '^(diverged|tag-conflict)' "$ACTIONS" || true
  log "failures: $FAILED"
  [ "$FAILED" -eq 0 ]
}
main "$@"
