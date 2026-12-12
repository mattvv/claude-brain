#!/usr/bin/env bash
# brain orca: tie Orca's Claude profiles and Codex homes to an account set, and
# resolve BRAIN_ACCOUNT from them in sessions brain did not start. Sandbox HOME,
# fake Orca dirs shaped like the real app's; no network, no Orca needed.
#
#   tests/orca/run.sh
set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -P "$HERE/../.." && pwd)"
BRAIN="$ROOT/host/bin/brain"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
check(){ if ( set +o pipefail; eval "$2" ); then ok "$1"; else bad "$1 [$2]"; fi; }

TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" BRAIN_STATE_DIR="$TMP/state" BRAIN_CONFIG_DIR="$TMP/config"
unset BRAIN_ACCOUNT BRAIN_ACCOUNT_FLAG CLAUDE_CONFIG_DIR CODEX_HOME ORCA_CLI_COMMAND
mkdir -p "$HOME" "$BRAIN_STATE_DIR" "$BRAIN_CONFIG_DIR/accounts/work"
printf 'PORT=8318\n' > "$BRAIN_CONFIG_DIR/accounts/work/account"

# Orca's layout: Claude profile homes and a Codex account home.
ORCA="$TMP/orca"; export BRAIN_ORCA_DIRS="$ORCA"
PROFILE="$ORCA/claude-profiles/aaaa-1111/home"
CODEX="$ORCA/codex-accounts/bbbb-2222/home"
mkdir -p "$PROFILE" "$CODEX/skills"
printf '@~/.claude/CLAUDE.md\n' > "$PROFILE/CLAUDE.md"
: > "$CODEX/config.toml"
ln -s "$TMP/old-worktree/host/codex/skills/brain-council" "$CODEX/skills/brain-council"
export DIRMAP="$BRAIN_CONFIG_DIR/dir-accounts"

# What a session sees: source common.sh with the env Orca gives it.
acct_for() { env "$@" bash -c '. "$0/host/lib/common.sh"; printf "%s %s\n" "$BRAIN_ACCOUNT" "$BRAIN_PROXY_PORT"' "$ROOT"; }

echo "== before linking =="
check "status says unlinked"                  'bash "$BRAIN" orca status 2>&1 | grep -q "not linked"'
check "an Orca session falls back to default" '[ "$(acct_for CLAUDE_CONFIG_DIR="$PROFILE")" = "default 8317" ]'
check "link needs --account"                  '! bash "$BRAIN" orca link >/dev/null 2>&1'
check "link refuses an unknown set"           '! bash "$BRAIN" orca link --account nope >/dev/null 2>&1'
check "link refuses a profile that is not there" '! bash "$BRAIN" orca link --account work --profile zzzz >/dev/null 2>&1'

echo "== link --account work =="
mkdir -p "$TMP/bin" && printf '#!/bin/sh\n' > "$TMP/bin/orca-ide" && chmod +x "$TMP/bin/orca-ide"
ORCA_CLI_COMMAND="$TMP/bin/orca-ide" bash "$BRAIN" orca link --account work > "$TMP/link.out" 2>&1
check "the Claude profile maps to work"       'grep -qF "$(printf "%s\twork" "$PROFILE")" "$DIRMAP"'
check "the Codex home maps to work"           'grep -qF "$(printf "%s\twork" "$CODEX")" "$DIRMAP"'
check "an Orca Claude session resolves work"  '[ "$(acct_for CLAUDE_CONFIG_DIR="$PROFILE")" = "work 8318" ]'
check "a trailing slash resolves the same"    '[ "$(acct_for CLAUDE_CONFIG_DIR="$PROFILE/")" = "work 8318" ]'
check "an Orca Codex session resolves work"   '[ "$(acct_for CODEX_HOME="$CODEX")" = "work 8318" ]'
check "an explicit BRAIN_ACCOUNT still wins"  '[ "$(acct_for CLAUDE_CONFIG_DIR="$PROFILE" BRAIN_ACCOUNT=default)" = "default 8317" ]'
check "an unmapped Claude dir stays default"  '[ "$(acct_for CLAUDE_CONFIG_DIR="$TMP/elsewhere")" = "default 8317" ]'
check "the stale brain-council link now points here" '[ "$(readlink "$CODEX/skills/brain-council")" = "$ROOT/host/codex/skills/brain-council" ]'
check "and is recorded for uninstall"         'grep -qxF "$CODEX/skills/brain-council" "$BRAIN_STATE_DIR/codex-skill-links"'
check "the Claude profile got no Codex skill" '[ ! -e "$PROFILE/skills" ]'
check "nothing Orca manages was written"      '[ "$(cat "$PROFILE/CLAUDE.md")" = "@~/.claude/CLAUDE.md" ] && [ ! -e "$PROFILE/settings.json" ]'
check "orca-ide is linked onto PATH"          '[ "$(readlink "$HOME/.local/bin/orca-ide")" = "$TMP/bin/orca-ide" ]'
check "status shows the link"                 'bash "$BRAIN" orca status 2>&1 | grep -q "$PROFILE -> account set work"'
check "relinking does not duplicate"          'bash "$BRAIN" orca link --account work >/dev/null 2>&1; [ "$(grep -c . "$DIRMAP")" = 2 ]'

echo "== the user's own things are kept =="
rm -f "$CODEX/skills/brain-council"; mkdir -p "$CODEX/skills/brain-council"; : > "$CODEX/skills/brain-council/mine"
check "a real brain-council folder is kept"   'bash "$BRAIN" orca link --account work >/dev/null 2>&1; [ -f "$CODEX/skills/brain-council/mine" ]'
rm -rf "$CODEX/skills/brain-council"; ln -s "$TMP/my-own-skill" "$CODEX/skills/brain-council"
check "a link to something else is kept"      'bash "$BRAIN" orca link --account work >/dev/null 2>&1; [ "$(readlink "$CODEX/skills/brain-council")" = "$TMP/my-own-skill" ]'
rm -f "$CODEX/skills/brain-council"
rm -f "$HOME/.local/bin/orca-ide"; printf 'mine\n' > "$HOME/.local/bin/orca-ide"
check "an existing orca-ide is not replaced"  'ORCA_CLI_COMMAND="$TMP/bin/orca-ide" bash "$BRAIN" orca link --account work >/dev/null 2>&1; [ "$(cat "$HOME/.local/bin/orca-ide")" = mine ]'

echo "== one profile only, then unlink =="
check "unlink --profile drops just that one"  'bash "$BRAIN" orca unlink --profile aaaa-1111 >/dev/null 2>&1; ! grep -qF "$PROFILE" "$DIRMAP" && grep -qF "$CODEX" "$DIRMAP"'
check "that session is default again"         '[ "$(acct_for CLAUDE_CONFIG_DIR="$PROFILE")" = "default 8317" ]'
check "link --profile adds just that one"     'bash "$BRAIN" orca link --account work --profile aaaa-1111 >/dev/null 2>&1; grep -qF "$PROFILE" "$DIRMAP"'
check "unlink drops them all"                 'bash "$BRAIN" orca unlink >/dev/null 2>&1; [ ! -s "$DIRMAP" ]'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
