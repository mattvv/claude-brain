#!/usr/bin/env bash
# Update channel: which branch a device follows, and what `brain update` does
# with a checkout left on another branch. Real git repos in a temp dir: a bare
# "origin" and a clone standing in for $BRAIN_REPO_DIR. No network.
#
#   tests/update/run.sh
set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -P "$HERE/../.." && pwd)"
PASS=0; FAIL=0
WORK="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$WORK"' EXIT

export HOME="$WORK/home" BRAIN_STATE_DIR="$WORK/state" BRAIN_CONFIG_DIR="$WORK/config"
export BRAIN_ACCOUNT=default GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset BRAIN_ACCOUNT_FLAG
mkdir -p "$HOME" "$BRAIN_STATE_DIR" "$BRAIN_CONFIG_DIR"

ORIGIN="$WORK/origin.git"; SEED="$WORK/seed"
export BRAIN_REPO_DIR="$WORK/brain"
git init -q --bare -b main "$ORIGIN"
git init -q -b main "$SEED"
( cd "$SEED" && echo 1 > f && git add f && git commit -qm one && git tag v0.1.0 \
  && git remote add origin "$ORIGIN" && git push -q origin main --tags )
git clone -q -b main "$ORIGIN" "$BRAIN_REPO_DIR"

# shellcheck source=../../host/lib/common.sh
. "$ROOT/host/lib/common.sh"
t_ok()  { PASS=$((PASS+1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
t_bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
check() { if ( set +o pipefail; eval "$2" ); then t_ok "$1"; else t_bad "$1 [$2]"; fi; }

# A new commit on origin's main (another device merged a PR).
origin_main_moves() {
  ( cd "$SEED" && echo "$1" >> f && git commit -qam "$1" && git push -q origin main )
}
git_b() { git -C "$BRAIN_REPO_DIR" "$@"; }

echo "== channel setting =="
check "defaults to main"                 '[ "$(update_channel)" = main ]'
setting_set UPDATE_CHANNEL 'bad branch;rm'
check "an unsafe value falls back to main" '[ "$(update_channel)" = main ]'
setting_set UPDATE_CHANNEL main

echo "== on the channel =="
origin_main_moves two
check "update check counts origin/main"  'update_check_now && [ "$(update_field behind)" = 1 ] && [ "$(update_field state)" = on-channel ]'
check "update fast-forwards"             'update_checkout >/dev/null && [ "$(git_b rev-parse HEAD)" = "$(git_b rev-parse origin/main)" ]'

echo "== left on a merged feature branch (the stuck-device case) =="
git_b checkout -q -b feat/done
( cd "$SEED" && git fetch -q origin && git reset -q --hard origin/main ) # seed = origin
origin_main_moves three
check "state is merged"                  'git_b fetch -q origin main && [ "$(update_checkout_state)" = merged ]'
check "update check still counts main"   'update_check_now && [ "$(update_field behind)" = 1 ]'
check "update switches back to main"     'update_checkout >/dev/null && [ "$(update_branch)" = main ] && [ "$(git_b rev-parse HEAD)" = "$(git_b rev-parse origin/main)" ]'
git_b branch -q -D feat/done

echo "== merged branch, local main missing =="
git_b checkout -q -b feat/again && git_b branch -q -D main
origin_main_moves four
check "update recreates main tracking origin" 'update_checkout >/dev/null && [ "$(update_branch)" = main ] && [ "$(git_b rev-parse HEAD)" = "$(git_b rev-parse origin/main)" ] && [ "$(git_b rev-parse --abbrev-ref main@{upstream})" = origin/main ]'
git_b branch -q -D feat/again

echo "== a branch with its own work =="
git_b checkout -q -b feat/wip && echo wip > "$BRAIN_REPO_DIR/g" && git_b add g && git_b commit -qm wip
check "state is diverged"                'update_check_now && [ "$(update_field state)" = diverged ]'
check "update stops and says how to follow it" '( update_checkout ) > "$WORK/out" 2>&1; [ $? -ne 0 ] && grep -q "brain config channel feat/wip" "$WORK/out" && [ "$(update_branch)" = feat/wip ]'
origin_main_moves five
check "the session notice says updates are paused" \
  'update_check_now && printf "{}" | "$ROOT/host/claude/hooks/update-notice.sh" | jq -e ".systemMessage | test(\"updates paused\")" >/dev/null'
check "auto-update skips it"             '! ( setting_set AUTOUPDATE on; update_auto_maybe; [ -e "$(dirname "$BRAIN_UPDATE_FILE")/auto-attempted" ] )'

echo "== uncommitted edits on a merged branch =="
git_b checkout -q main && git_b checkout -q -b feat/dirty && echo edit >> "$BRAIN_REPO_DIR/f"
check "local edits count as diverged"    '[ "$(update_checkout_state)" = diverged ]'
git_b checkout -q -- f && git_b checkout -q main

echo "== a merged branch, but local main has unpublished commits =="
git_b checkout -q main && git_b merge -q --ff-only origin/main
echo local > "$BRAIN_REPO_DIR/h" && git_b add h && git_b commit -qm "local only"
git_b checkout -q -b feat/merged origin/main
# shellcheck disable=SC2034  # consumed inside the quoted check string below
before="$(git_b rev-parse HEAD)"
check "update refuses before moving"     '( update_checkout ) > "$WORK/out" 2>&1; [ $? -ne 0 ] && [ "$(update_branch)" = feat/merged ] && [ "$(git_b rev-parse HEAD)" = "$before" ] && grep -q "local .main. has commits" "$WORK/out"'
check "and keeps the local commit"       'git_b log --format=%s main | grep -qx "local only"'
git_b checkout -q main && git_b reset -q --hard origin/main && git_b branch -q -D feat/merged

echo "== an ignored file the channel starts tracking =="
( cd "$SEED" && git checkout -q main && printf "notes.txt\n" > .gitignore && git add .gitignore && git commit -qm ignore && git push -q origin main )
git_b checkout -q main && git_b fetch -q origin && git_b merge -q --ff-only origin/main
git_b checkout -q -b feat/old
( cd "$SEED" && printf "tracked\n" > notes.txt && git add -f notes.txt && git commit -qm "track notes" && git push -q origin main )
printf "my notes\n" > "$BRAIN_REPO_DIR/notes.txt"
check "fixture: the file is ignored and the branch counts as merged" 'git_b check-ignore -q notes.txt && update_fetch_channel && [ "$(update_checkout_state)" = merged ]'
check "update keeps the ignored file and says it stopped" '( update_checkout ) > "$WORK/out" 2>&1; [ $? -ne 0 ] && [ "$(cat "$BRAIN_REPO_DIR/notes.txt")" = "my notes" ] && grep -q "could not" "$WORK/out"'
rm -f "$BRAIN_REPO_DIR/notes.txt"
check "with the file moved away, it completes" 'update_checkout >/dev/null 2>&1 && [ "$(update_branch)" = main ] && [ "$(git_b rev-parse HEAD)" = "$(git_b rev-parse origin/main)" ]'
git_b branch -q -D feat/old

echo "== single-branch clone following another branch =="
( cd "$SEED" && git checkout -q -b dev2 main && echo d2 > d2 && git add d2 && git commit -qm d2 && git push -q origin dev2 && git checkout -q main )
SB="$WORK/single"; git clone -q --single-branch -b main "$ORIGIN" "$SB"
check "origin/<channel> appears after the fetch" '( BRAIN_REPO_DIR="$SB"; setting_set UPDATE_CHANNEL dev2; update_check_now && git -C "$SB" rev-parse --verify -q origin/dev2 >/dev/null )'
setting_set UPDATE_CHANNEL main

echo "== following a dev branch =="
( cd "$SEED" && git checkout -q -b dev && echo dev > d && git add d && git commit -qm dev && git push -q origin dev )
setting_set UPDATE_CHANNEL dev
check "check counts origin/dev"          'update_check_now && [ "$(update_field channel)" = dev ] && [ "$(update_field behind)" -gt 0 ] && [ "$(update_field behind)" = "$(git_b rev-list --count HEAD..origin/dev)" ]'
check "update moves the checkout to dev" 'update_checkout >/dev/null && [ "$(update_branch)" = dev ] && [ -f "$BRAIN_REPO_DIR/d" ]'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
