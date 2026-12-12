#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are consumed by the sourcing scripts
# Shared helpers for claude-brain host scripts. Source, don't execute.
# Portable across macOS (bash 3.2 + BSD tools) and Linux (bash 4+ + GNU tools):
# keep this file free of bash-4 syntax, and route anything platform-specific
# through host/lib/platform.sh.

set -o pipefail

# Resolve this file's real directory without `readlink -f` (BSD readlink lacked
# it before macOS 12.3), then derive the repo root from it. This is what lets
# the repo live anywhere: ~/claude-brain on a droplet, ~/src/... on a Mac.
_brain_self="${BASH_SOURCE[0]}"
while [ -L "$_brain_self" ]; do
  _brain_dir="$(cd -P "$(dirname "$_brain_self")" && pwd)"
  _brain_self="$(readlink "$_brain_self")"
  case "$_brain_self" in /*) ;; *) _brain_self="$_brain_dir/$_brain_self" ;; esac
done
BRAIN_LIB_DIR="$(cd -P "$(dirname "$_brain_self")" && pwd)"
unset _brain_self _brain_dir
BRAIN_REPO_DIR="${BRAIN_REPO_DIR:-$(cd -P "$BRAIN_LIB_DIR/../.." && pwd)}"

# Everything platform-specific (os/arch, package manager, services, stat/timeout
# differences) lives in platform.sh. Sourcing it here means every script that
# sources common.sh gets the portable helpers automatically.
# shellcheck source=platform.sh
. "$BRAIN_LIB_DIR/platform.sh"
# shellcheck source=consult.sh
. "$BRAIN_LIB_DIR/consult.sh"
BRAIN_CONFIG_DIR="${BRAIN_CONFIG_DIR:-$HOME/.config/brain}"
BRAIN_DATA_DIR="${BRAIN_DATA_DIR:-$HOME/.local/share/brain}"
BRAIN_STATE_DIR="${BRAIN_STATE_DIR:-$HOME/.local/state/brain}"
BRAIN_SETTINGS_FILE="$BRAIN_CONFIG_DIR/settings"
BRAIN_PROXY_SRC="$BRAIN_DATA_DIR/proxy/src"
BRAIN_PROXY_BIN="$BRAIN_DATA_DIR/proxy/bin/cli-proxy-api"

# ---- account sets ----
# One machine can hold several sets of logins — say a personal Claude + ChatGPT
# and a work Claude + ChatGPT. "default" is the original layout and is unchanged.
# Every other set gets its own Claude config dir (CLAUDE_CONFIG_DIR), proxy
# auth-dir, token, port, usage cache and proxy process, so one set's credentials
# can never serve another set's request: the proxy round-robins every record in
# its auth-dir, so sharing one would bill work at random to either account.
# BRAIN_ACCOUNT selects the set. RC servers export it into their sessions, so the
# hooks, statusline and brain-ask inside a session resolve the same set.
# A session brain did not start (Orca launches its own Claude and Codex) carries
# no BRAIN_ACCOUNT. If its Claude or Codex config dir is one brain has tied to a
# set (`brain orca link` records Orca's profiles here, one "<dir><TAB><set>" per
# line), that set is the answer, so its consultants and usage match its login.
# An explicit BRAIN_ACCOUNT, or --account, always wins.
BRAIN_DIR_ACCOUNTS="$BRAIN_CONFIG_DIR/dir-accounts"
brain_dir_account() {
  local d
  [ -r "$BRAIN_DIR_ACCOUNTS" ] || return 1
  for d in "${CLAUDE_CONFIG_DIR:-}" "${CODEX_HOME:-}"; do
    while [[ "$d" = */ ]]; do d="${d%/}"; done
    [ -n "$d" ] || continue
    awk -F'\t' -v d="$d" '$1==d{print $2; f=1; exit} END{exit !f}' "$BRAIN_DIR_ACCOUNTS" && return 0
  done
  return 1
}
if [ -z "${BRAIN_ACCOUNT:-}" ]; then
  BRAIN_ACCOUNT="$(brain_dir_account 2>/dev/null || echo default)"
fi
BRAIN_ACCOUNTS_DIR="$BRAIN_CONFIG_DIR/accounts"
BRAIN_REPO_ACCOUNTS="$BRAIN_CONFIG_DIR/repo-accounts"
BRAIN_ACCOUNT_BASE_PORT=8318

# Account names become paths, unit names and tmux names: keep them boring.
account_name_ok() {
  case "$1" in
    # Spelled out: bash 3.2 (macOS) collates [a-z] by locale, so it admits
    # uppercase, and on a case-insensitive disk "Work" would clobber "work".
    ''|-*|*[!abcdefghijklmnopqrstuvwxyz0123456789-]*) return 1 ;;
  esac
  [ "${#1}" -le 32 ]
}

if ! account_name_ok "$BRAIN_ACCOUNT"; then
  printf 'invalid BRAIN_ACCOUNT %s (use a-z, 0-9 and -)\n' "$BRAIN_ACCOUNT" >&2
  BRAIN_ACCOUNT=__invalid__
fi

if [ "$BRAIN_ACCOUNT" = default ]; then
  BRAIN_ACCOUNT_DIR="$BRAIN_CONFIG_DIR"
  BRAIN_ACCOUNT_STATE_DIR="$BRAIN_STATE_DIR"
  BRAIN_AUTH_DIR="${BRAIN_AUTH_DIR:-$HOME/.cli-proxy-api}"
  BRAIN_CLAUDE_DIR="$HOME/.claude"
  BRAIN_CLAUDE_JSON="$HOME/.claude.json"
  BRAIN_PROXY_PORT="${BRAIN_PROXY_PORT:-8317}"
  BRAIN_ACCOUNT_TAG=""
else
  # Deliberately not overridable piecemeal: an inherited BRAIN_AUTH_DIR or
  # BRAIN_PROXY_PORT from another set must not leak into this one.
  BRAIN_ACCOUNT_DIR="$BRAIN_ACCOUNTS_DIR/$BRAIN_ACCOUNT"
  BRAIN_ACCOUNT_STATE_DIR="$BRAIN_STATE_DIR/accounts/$BRAIN_ACCOUNT"
  BRAIN_AUTH_DIR="$HOME/.cli-proxy-api-$BRAIN_ACCOUNT"
  BRAIN_CLAUDE_DIR="$HOME/.claude-$BRAIN_ACCOUNT"
  # With CLAUDE_CONFIG_DIR set, Claude Code keeps .claude.json inside it.
  BRAIN_CLAUDE_JSON="$BRAIN_CLAUDE_DIR/.claude.json"
  BRAIN_PROXY_PORT=""
  [ -f "$BRAIN_ACCOUNT_DIR/account" ] && BRAIN_PROXY_PORT="$(sed -n 's/^PORT=//p' "$BRAIN_ACCOUNT_DIR/account" | tail -1)"
  # Unknown set: port 0 makes every proxy call fail closed instead of reaching
  # some other set's proxy.
  BRAIN_PROXY_PORT="${BRAIN_PROXY_PORT:-0}"
  BRAIN_ACCOUNT_TAG="-$BRAIN_ACCOUNT"
fi
BRAIN_SESSION_CLAUDE_DIR=""
while [[ "${CLAUDE_CONFIG_DIR:-}" = */ ]]; do
  CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR%/}"
done
if [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ -z "${BRAIN_ACCOUNT_FLAG:-}" ] \
    && [ "$CLAUDE_CONFIG_DIR" != "$BRAIN_CLAUDE_DIR" ]; then
  BRAIN_SESSION_CLAUDE_DIR="$CLAUDE_CONFIG_DIR"
fi
BRAIN_USAGE_CLAUDE_DIR="${BRAIN_SESSION_CLAUDE_DIR:-$BRAIN_CLAUDE_DIR}"

BRAIN_ACCOUNT_SETTINGS_FILE="$BRAIN_ACCOUNT_DIR/settings"
export BRAIN_TOKEN_FILE="$BRAIN_ACCOUNT_DIR/token"
BRAIN_PROXY_CONFIG="$BRAIN_ACCOUNT_DIR/proxy-config.yaml"
BRAIN_PROXY_URL="http://127.0.0.1:$BRAIN_PROXY_PORT"

account_exists() {
  [ "$1" = default ] || [ -f "$BRAIN_ACCOUNTS_DIR/$1/account" ]
}

# Every configured set, default first.
account_list() {
  local d
  printf 'default\n'
  for d in "$BRAIN_ACCOUNTS_DIR"/*/; do
    [ -f "$d/account" ] && basename "$d"
  done
  return 0
}

# True when the repo has an explicit pin (exact name match, not a regex).
repo_account_pinned() {
  [ -f "$BRAIN_REPO_ACCOUNTS" ] && awk -F= -v n="$1" '$1==n{f=1} END{exit !f}' "$BRAIN_REPO_ACCOUNTS"
}

# Which set a `brain repo` checkout uses (default when never assigned).
repo_account_get() {
  local a=""
  [ -f "$BRAIN_REPO_ACCOUNTS" ] && a="$(awk -F= -v n="$1" '$1==n{v=$2} END{print v}' "$BRAIN_REPO_ACCOUNTS")"
  printf '%s\n' "${a:-default}"
}

repo_account_set() {
  local tmp
  mkdir -p "$BRAIN_CONFIG_DIR"
  tmp="$(mktemp)"
  [ -f "$BRAIN_REPO_ACCOUNTS" ] && awk -F= -v n="$1" '$1!=n' "$BRAIN_REPO_ACCOUNTS" > "$tmp"
  [ "$2" = default ] || printf '%s=%s\n' "$1" "$2" >> "$tmp"
  mv "$tmp" "$BRAIN_REPO_ACCOUNTS"
}

# The service name of this set's proxy (see svc_systemd_unit / svc_unit_id).
proxy_svc() {
  if [ "$BRAIN_ACCOUNT" = default ]; then echo proxy; else echo "proxy@$BRAIN_ACCOUNT"; fi
}

# Environment a Claude process for this set is launched with. The default set
# scrubs CLAUDE_CONFIG_DIR too: a tmux server first started from a work session
# would otherwise hand the work login to every later personal session.
# All -u options come first: env stops reading options at the first assignment.
# CLAUDE_CODE_OAUTH_TOKEN would override whichever login CLAUDE_CONFIG_DIR picks.
claude_account_env() {
  printf 'env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN -u ANTHROPIC_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN'
  printf ' -u BRAIN_PROXY_PORT -u BRAIN_CLAUDE_CREDS -u BRAIN_ACCOUNT_FLAG'
  if [ "$BRAIN_ACCOUNT" = default ]; then
    printf ' -u CLAUDE_CONFIG_DIR BRAIN_ACCOUNT=default'
  else
    printf ' BRAIN_ACCOUNT=%q CLAUDE_CONFIG_DIR=%q' "$BRAIN_ACCOUNT" "$BRAIN_CLAUDE_DIR"
  fi
  printf ' BRAIN_AUTH_DIR=%q BRAIN_PROXY_URL=%q BRAIN_TOKEN_FILE=%q\n' \
    "$BRAIN_AUTH_DIR" "$BRAIN_PROXY_URL" "$BRAIN_TOKEN_FILE"
}

# Repo names become paths, map keys and tmux names. Trailing slashes (tab
# completion) are dropped by the callers; anything else odd is refused, so
# "core/" can never miss its pin and serve with another set's logins.
repo_name_ok() {
  case "$1" in
    ''|.*|-*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

BRAIN_PIN_FILE="$BRAIN_REPO_DIR/host/proxy/PIN"
# Vendored patches applied on top of the pinned commit. SERIES is a sha256sum-format
# manifest listing them in apply order; PIN records SERIES's own checksum, so a
# tampered patch or a reordered series fails the build instead of shipping silently.
BRAIN_PATCH_DIR="$BRAIN_REPO_DIR/host/proxy/patches"
BRAIN_PATCH_SERIES="$BRAIN_PATCH_DIR/SERIES"
PROXY_REPO_URL="https://github.com/router-for-me/CLIProxyAPI.git"

# Colors only when stdout is a terminal.
if [ -t 1 ]; then
  C_GREEN=$'\033[32m' C_RED=$'\033[31m' C_YELLOW=$'\033[33m' C_BOLD=$'\033[1m' C_RESET=$'\033[0m'
else
  C_GREEN='' C_RED='' C_YELLOW='' C_BOLD='' C_RESET=''
fi

info()  { printf '%s\n' "${C_BOLD}==>${C_RESET} $*"; }
ok()    { printf '%s\n' "${C_GREEN} ✓${C_RESET} $*"; }
warn()  { printf '%s\n' "${C_YELLOW} !${C_RESET} $*" >&2; }
fail()  { printf '%s\n' "${C_RED} ✗${C_RESET} $*" >&2; }
die()   { fail "$@"; exit 1; }

need() {
  local missing=()
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  [ ${#missing[@]} -eq 0 ] || die "missing required commands: ${missing[*]}"
}

# The default account, including same-file aliases, has no separate overlay.
setting_account_overlay() {
  [ "$BRAIN_ACCOUNT_SETTINGS_FILE" != "$BRAIN_SETTINGS_FILE" ] \
    && ! [ "$BRAIN_ACCOUNT_SETTINGS_FILE" -ef "$BRAIN_SETTINGS_FILE" ]
}

setting_account_override() {
  setting_account_overlay && [ -f "$BRAIN_ACCOUNT_SETTINGS_FILE" ] \
    && grep -q "^$1=" "$BRAIN_ACCOUNT_SETTINGS_FILE"
}

# Read a KEY=VALUE user setting, falling back to a default: setting_get KEY DEFAULT
setting_get() {
  local val=""
  if setting_account_override "$1"; then
    val="$(sed -n "s/^$1=//p" "$BRAIN_ACCOUNT_SETTINGS_FILE" | tail -1)"
  else
    [ -f "$BRAIN_SETTINGS_FILE" ] && val="$(sed -n "s/^$1=//p" "$BRAIN_SETTINGS_FILE" | tail -1)"
  fi
  printf '%s\n' "${val:-$2}"
}

# Write a KEY=VALUE user setting: setting_set KEY VALUE
setting_set() {
  ensure_brain_dirs
  umask 077
  touch "$BRAIN_SETTINGS_FILE"
  { grep -v "^$1=" "$BRAIN_SETTINGS_FILE" || true; printf '%s=%s\n' "$1" "$2"; } \
    > "$BRAIN_SETTINGS_FILE.tmp"
  mv "$BRAIN_SETTINGS_FILE.tmp" "$BRAIN_SETTINGS_FILE"
}

# Write an account override, or the global file when both files are the same.
setting_set_account() {
  if ! setting_account_overlay; then
    setting_set "$@"
    return
  fi
  ensure_brain_dirs
  umask 077
  touch "$BRAIN_ACCOUNT_SETTINGS_FILE"
  { grep -v "^$1=" "$BRAIN_ACCOUNT_SETTINGS_FILE" || true; printf '%s=%s\n' "$1" "$2"; } \
    > "$BRAIN_ACCOUNT_SETTINGS_FILE.tmp"
  mv "$BRAIN_ACCOUNT_SETTINGS_FILE.tmp" "$BRAIN_ACCOUNT_SETTINGS_FILE"
}

# Read a KEY=VALUE entry from the PIN file.
pin_get() {
  [ -f "$BRAIN_PIN_FILE" ] || die "PIN file not found: $BRAIN_PIN_FILE"
  sed -n "s/^$1=//p" "$BRAIN_PIN_FILE"
}

ensure_brain_dirs() {
  umask 077
  mkdir -p "$BRAIN_CONFIG_DIR" "$BRAIN_ACCOUNT_DIR" "$BRAIN_DATA_DIR" "$BRAIN_STATE_DIR" "$BRAIN_AUTH_DIR"
  chmod 700 "$BRAIN_CONFIG_DIR" "$BRAIN_ACCOUNT_DIR" "$BRAIN_AUTH_DIR"
}

# Print the proxy API token, generating it on first use.
brain_token() {
  if [ ! -f "$BRAIN_TOKEN_FILE" ]; then
    ensure_brain_dirs
    umask 077
    openssl rand -hex 32 > "$BRAIN_TOKEN_FILE"
  fi
  chmod 600 "$BRAIN_TOKEN_FILE"
  cat "$BRAIN_TOKEN_FILE"
}

proxy_ready() {
  curl -fsS -m 5 -H "Authorization: Bearer $(brain_token)" \
    "$BRAIN_PROXY_URL/v1/models" >/dev/null 2>&1
}

# List model ids the proxy currently serves, one per line.
proxy_models() {
  curl -fsS -m 10 -H "Authorization: Bearer $(brain_token)" \
    "$BRAIN_PROXY_URL/v1/models" | jq -r '.data[].id'
}

# ---- vendor credential records (shared by `brain auth`, the hooks, and usage) ----

# Vendor name -> credential-record filename prefixes under $BRAIN_AUTH_DIR,
# space-separated. Gemini has two logins that both serve Gemini 4 Neon:
# Antigravity (any Google account) and the Google AI Ultra plan.
vendor_record_prefix() {
  case "$1" in
    chatgpt) echo codex ;;
    grok)    echo xai ;;
    kimi)    echo kimi ;;
    muse)    echo meta ;;
    gemini)  echo "antigravity google-ultra" ;;
    gemini-ultra) echo google-ultra ;;   # `brain auth start|check gemini-ultra`
    claude)  echo claude ;;
    *)       return 1 ;;
  esac
}

# True when at least one credential record exists for the vendor.
vendor_linked() {
  local prefixes prefix f
  prefixes="$(vendor_record_prefix "$1")" || return 1
  for prefix in $prefixes; do
    for f in "$BRAIN_AUTH_DIR/$prefix"-*.json; do
      [ -e "$f" ] && return 0
    done
  done
  return 1
}

# The consultant vendors usage-aware routing can offload onto. Anthropic is
# deliberately absent: it is what the reserve protects, never a fallback.
BRAIN_CONSULT_VENDORS="chatgpt grok kimi muse gemini"

# ---- update availability (shared by the statusline, the session hook, and `brain status`) ----
# One line, "behind=N latest=vX.Y.Z checked_at=EPOCH", written atomically. The
# statusline only reads it; always-on brains never see the interactive prompt in
# check_for_updates, so new sessions refresh it in the background instead.
BRAIN_UPDATE_FILE="$BRAIN_STATE_DIR/update/available"
BRAIN_UPDATE_TTL_SECONDS=21600

# The branch this checkout follows: main on every ordinary device, or a named
# branch on a device that runs unreleased work (`brain config channel <branch>`).
# One setting per machine, so each device states what it tracks.
update_channel() {
  local ch
  ch="$(setting_get UPDATE_CHANNEL main)"
  case "$ch" in ''|-*|*[!A-Za-z0-9._/-]*) ch=main ;; esac
  printf '%s\n' "$ch"
}

# The checkout's branch, or HEAD when detached.
update_branch() {
  git -C "$BRAIN_REPO_DIR" symbolic-ref --short HEAD 2>/dev/null || echo HEAD
}

# How the checkout stands against origin/<channel> (fetch first):
#   on-channel  it is on the channel branch
#   merged      another branch (or detached), no local edits, and every commit
#               of it is already in origin/<channel>: safe to switch back
#   diverged    another branch with commits or edits the channel lacks
# A device left on a feature branch after its PR merged used to stay there for
# good: `git pull` only moved that branch, while the notice counted main.
update_checkout_state() {
  local ch
  ch="$(update_channel)"
  if [ "$(update_branch)" = "$ch" ]; then echo on-channel; return 0; fi
  if [ -z "$(git -C "$BRAIN_REPO_DIR" status --porcelain --untracked-files=no 2>/dev/null)" ] \
     && git -C "$BRAIN_REPO_DIR" merge-base --is-ancestor HEAD "origin/$ch" 2>/dev/null; then
    echo merged
  else
    echo diverged
  fi
}

# Bring the checkout to the tip of its channel (update_channel). A branch the
# channel already contains switches back to it; a branch with its own work
# stops here rather than updating nothing while the notice keeps counting.
update_checkout() {
  local ch br g
  ch="$(update_channel)"
  br="$(update_branch)"
  g="git -C $BRAIN_REPO_DIR"
  update_fetch_channel \
    || die "could not fetch '$ch' from $(git -C "$BRAIN_REPO_DIR" remote get-url origin 2>/dev/null)"
  case "$(update_checkout_state)" in
    on-channel)
      git -C "$BRAIN_REPO_DIR" merge --ff-only --quiet --no-overwrite-ignore "origin/$ch" \
        || die "local '$ch' has commits origin/$ch does not; fix the checkout at $BRAIN_REPO_DIR first"
      git -C "$BRAIN_REPO_DIR" merge-base --is-ancestor HEAD "origin/$ch" \
        || warn "local '$ch' has commits origin/$ch does not; running them as they are"
      ;;
    merged)
      # Refuse before moving: a local channel branch with unpublished commits is
      # someone's work, and switching to it would run that instead of origin.
      if git -C "$BRAIN_REPO_DIR" show-ref --verify --quiet "refs/heads/$ch" \
         && ! git -C "$BRAIN_REPO_DIR" merge-base --is-ancestor "refs/heads/$ch" "origin/$ch"; then
        die "local '$ch' has commits origin/$ch does not; push or move them, then run: $g checkout $ch"
      fi
      info "this checkout is on '$br', which '$ch' already contains — switching to '$ch'"
      # --no-overwrite-ignore: an ignored file in this worktree that '$ch' tracks
      # stops the switch instead of being replaced.
      if git -C "$BRAIN_REPO_DIR" show-ref --verify --quiet "refs/heads/$ch"; then
        git -C "$BRAIN_REPO_DIR" checkout --quiet --no-overwrite-ignore "$ch" \
          || die "could not switch to '$ch'; the checkout is still on '$br'"
        git -C "$BRAIN_REPO_DIR" merge --ff-only --quiet --no-overwrite-ignore "origin/$ch" \
          || die "could not fast-forward '$ch' to origin/$ch"
      else
        git -C "$BRAIN_REPO_DIR" checkout --quiet --no-overwrite-ignore -b "$ch" --track "origin/$ch" \
          || die "could not switch to '$ch'; the checkout is still on '$br'"
      fi
      ;;
    *)
      die "this checkout is on '$br', which has work '$ch' lacks (or local edits). To follow that branch on this device: brain config channel $br — otherwise commit or merge it and switch to '$ch'"
      ;;
  esac
}

# Fetch the channel into origin/<channel> explicitly: a single-branch clone's
# refspec would otherwise leave only FETCH_HEAD for any branch but its own.
update_fetch_channel() {
  local ch="${1:-$(update_channel)}"
  run_timeout 20 git -C "$BRAIN_REPO_DIR" fetch --quiet --tags origin \
    "+refs/heads/$ch:refs/remotes/origin/$ch" 2>/dev/null
}

update_check_now() {
  local dir behind latest tmp ch
  dir="$(dirname "$BRAIN_UPDATE_FILE")"
  mkdir -p "$dir"
  ch="$(update_channel)"
  update_fetch_channel "$ch" || return 1
  behind="$(git -C "$BRAIN_REPO_DIR" rev-list --count "HEAD..origin/$ch" 2>/dev/null || echo 0)"
  latest="$(git -C "$BRAIN_REPO_DIR" describe --tags --abbrev=0 "origin/$ch" 2>/dev/null | tr -cd 'A-Za-z0-9._-')"
  tmp="$BRAIN_UPDATE_FILE.tmp.$$"
  printf 'behind=%s latest=%s checked_at=%s channel=%s state=%s\n' "$behind" "$latest" "$(date +%s)" \
    "$(printf '%s' "$ch" | tr -cd 'A-Za-z0-9._/-')" "$(update_checkout_state)" > "$tmp" \
    && mv "$tmp" "$BRAIN_UPDATE_FILE"
}

update_field() {
  [ -r "$BRAIN_UPDATE_FILE" ] || return 1
  awk -v k="$1" 'NR==1{for(i=1;i<=NF;i++){split($i,kv,"="); if(kv[1]==k) print kv[2]}}' \
    "$BRAIN_UPDATE_FILE"
}

# Refresh in the background when the record is missing or stale. A lock dir keeps
# concurrent session starts from stacking fetches; a lock older than 2 minutes is
# from a fetch that died and is taken over.
update_check_maybe() {
  local checked lock="$BRAIN_UPDATE_FILE.lock"
  checked="$(update_field checked_at 2>/dev/null || true)"
  [ $(( $(date +%s) - ${checked:-0} )) -ge "$BRAIN_UPDATE_TTL_SECONDS" ] || return 0
  mkdir -p "$(dirname "$BRAIN_UPDATE_FILE")"
  if [ -d "$lock" ] && [ $(( $(date +%s) - $(file_mtime "$lock") )) -gt 120 ]; then
    rmdir "$lock" 2>/dev/null || true
  fi
  mkdir "$lock" 2>/dev/null || return 0
  ( update_check_now >/dev/null 2>&1; rmdir "$lock" 2>/dev/null; update_auto_maybe ) \
    </dev/null >/dev/null 2>&1 &
}

# Opt-in (`brain config autoupdate on`): run `brain update` unattended when behind.
# At most one attempt a day, stamped before it starts so a slow proxy rebuild is
# never doubled. Skipped when the checkout has work its channel lacks or has local changes (a
# pull would fail or clobber work) and while a consultation runs (the update
# restarts the proxy under it). The next session start announces the result.
BRAIN_AUTOUPDATE_INTERVAL_SECONDS=86400

update_auto_maybe() {
  local dir stamp last behind from to
  [ "$(setting_get AUTOUPDATE off)" = on ] || return 0
  behind="$(update_field behind 2>/dev/null || true)"
  case "${behind:-0}" in ''|*[!0-9]*|0) return 0 ;; esac
  dir="$(dirname "$BRAIN_UPDATE_FILE")"
  stamp="$dir/auto-attempted"
  last="$(cat "$stamp" 2>/dev/null || echo 0)"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( $(date +%s) - last )) -ge "$BRAIN_AUTOUPDATE_INTERVAL_SECONDS" ] || return 0
  # On the channel with no local edits, or on a branch the channel already
  # contains (the update switches back); never on a branch with its own work.
  case "$(update_checkout_state)" in on-channel|merged) ;; *) return 0 ;; esac
  [ -z "$(git -C "$BRAIN_REPO_DIR" status --porcelain --untracked-files=no 2>/dev/null)" ] || return 0
  pgrep -f 'brain-ask ' >/dev/null 2>&1 && return 0
  date +%s > "$stamp"
  from="$(git -C "$BRAIN_REPO_DIR" describe --tags --abbrev=0 HEAD 2>/dev/null | tr -cd 'A-Za-z0-9._-')"
  if "$BRAIN_REPO_DIR/host/bin/brain" update </dev/null > "$dir/auto.log" 2>&1; then
    to="$(git -C "$BRAIN_REPO_DIR" describe --tags --abbrev=0 HEAD 2>/dev/null | tr -cd 'A-Za-z0-9._-')"
    printf 'result=ok from=%s to=%s at=%s\n' "$from" "$to" "$(date +%s)" > "$dir/auto-result"
  else
    printf 'result=failed from=%s to= at=%s\n' "$from" "$(date +%s)" > "$dir/auto-result"
  fi
}

# ---- consultation progress (shared by the statusline, hooks, and `brain consult`) ----

BRAIN_CONSULT_DIR="$BRAIN_STATE_DIR/consult"
BRAIN_CONSULT_LINK="$BRAIN_CONSULT_DIR/current"

# True while one of this session's brain-ask consultations runs, or finished
# within the last 45s so the completion stays visible for one more poll. $1 is
# the Claude session id; empty means any session's (see consult.sh).
consult_active() {
  consult_current_log "${1:-}" >/dev/null
}

# Latest reasoning-summary step from a log's `.thinking` sidecar, if any. Codex
# emits these as `**Bolded step**` headers, which read well as progress.
consult_thinking_step() {
  local t step
  t="$1.thinking"
  [ -f "$t" ] || return 0
  step="$(tail -c 65536 "$t" 2>/dev/null | grep -oE '\*\*[^*]+\*\*' | tail -1 | tr -d '*')"
  [ ${#step} -le 64 ] || step="${step:0:61}..."
  printf '%s' "$step"
}

# One-line progress summary for the session's current consultation. Returns 1
# when idle. xhigh models emit no answer text for minutes, so that window
# reports the live reasoning step instead, and falls back to a plain notice
# before one exists.
consult_progress_line() {
  local log name bytes heading step size
  log="$(consult_current_log "${1:-}")" || return 1
  name="$(basename "$log")"
  name="${name%-*.log}"
  bytes="$(file_size "$log" 2>/dev/null || echo 0)"
  case "$bytes" in '' | *[!0-9]*) bytes=0 ;; esac
  step="$(consult_thinking_step "$log")"
  if [ "$bytes" -eq 0 ]; then
    if [ -n "$step" ]; then
      printf '%s · thinking: %s\n' "$name" "$step"
    else
      printf '%s · thinking, no output yet\n' "$name"
    fi
    return 0
  fi
  heading="$(tail -c 65536 "$log" 2>/dev/null | grep -oE '^#+ .*' | tail -1 | sed -E 's/^#+ *//')"
  if [ "$bytes" -lt 1024 ]; then size="${bytes}B"; else size="$((bytes / 1024))kB"; fi
  printf '%s · %s%s\n' "$name" "$size" "${heading:+ · writing: $heading}"
}

claude_bin() {
  if command -v claude >/dev/null 2>&1; then
    command -v claude
  elif [ -x "$HOME/.local/bin/claude" ]; then
    printf '%s\n' "$HOME/.local/bin/claude"
  elif [ -x "${MISE_DATA_DIR:-$HOME/.local/share/mise}/shims/claude" ]; then
    # launchd/systemd services get a fixed PATH without mise's shims.
    printf '%s\n' "${MISE_DATA_DIR:-$HOME/.local/share/mise}/shims/claude"
  else
    return 1
  fi
}

# ---- subscription usage (shared by the statusline, hooks, and `brain usage`) ----
#
# Three vendors report real headroom, by quite different means:
#
#   Anthropic — GET /api/oauth/usage, per-window utilization for the OAuth
#     subscription the session itself is spending. Free.
#   ChatGPT/Codex — `x-codex-*` response headers, which only ride along on a real
#     POST to /backend-api/codex/responses. See usage_refresh_codex below.
#   Meta Muse — a `response.subscription_usage` stream event on a real POST to
#     /v1/responses. See usage_refresh_muse below.
#
# Grok and Kimi expose nothing reachable, so they stay "unknown = available";
# their only negative signal is a `.cds` cooldown record written by the router
# after a quota error.
#
# Refresh is bash+curl rather than the Rust binary on purpose: brain-compress
# builds reqwest with no TLS feature (loopback proxy only), and adding rustls to
# it just to reach api.anthropic.com is a poor trade for ~40 lines of shell.

BRAIN_USAGE_DIR="$BRAIN_ACCOUNT_STATE_DIR/usage"
BRAIN_USAGE_CLAUDE_STATE_DIR="$BRAIN_USAGE_DIR"
if [ -n "$BRAIN_SESSION_CLAUDE_DIR" ]; then
  BRAIN_USAGE_CLAUDE_STATE_DIR="$BRAIN_USAGE_DIR/login-$(printf '%s' "$BRAIN_USAGE_CLAUDE_DIR" | sha256_hex | cut -c1-8)"
fi
BRAIN_USAGE_SUMMARY="$BRAIN_USAGE_CLAUDE_STATE_DIR/summary.txt"
BRAIN_USAGE_VENDORS="$BRAIN_USAGE_DIR/vendors.txt"
BRAIN_USAGE_STAMP="$BRAIN_USAGE_CLAUDE_STATE_DIR/.last-fetch"
BRAIN_USAGE_LOCK="$BRAIN_USAGE_CLAUDE_STATE_DIR/.refresh.lock"
BRAIN_USAGE_OVERRIDE_FILE="$BRAIN_USAGE_DIR/OVERRIDE"
BRAIN_CLAUDE_CREDS="${BRAIN_CLAUDE_CREDS:-$BRAIN_USAGE_CLAUDE_DIR/.credentials.json}"
# On macOS Claude Code keeps its login in the Keychain, not in .credentials.json.
# A non-default config dir gets the first 8 hex of sha256(dir) appended.
# Set to empty to skip the Keychain lookup.
if [ -z "${BRAIN_CLAUDE_KEYCHAIN_SERVICE+set}" ]; then
  if [ "$BRAIN_USAGE_CLAUDE_DIR" = "$HOME/.claude" ]; then
    BRAIN_CLAUDE_KEYCHAIN_SERVICE="Claude Code-credentials"
  else
    BRAIN_CLAUDE_KEYCHAIN_SERVICE="Claude Code-credentials-$(printf '%s' "$BRAIN_USAGE_CLAUDE_DIR" | sha256_hex 2>/dev/null | cut -c1-8 || true)"
  fi
fi
BRAIN_USAGE_ENDPOINT="${BRAIN_USAGE_ENDPOINT:-https://api.anthropic.com/api/oauth/usage}"

# A cached sample older than the window it describes is meaningless.
BRAIN_USAGE_MAX_AGE=18000

usage_enforce()      { setting_get USAGE_ENFORCE block; }
usage_reserve_pct()  { setting_get USAGE_RESERVE_PCT 15; }
usage_advisory_pct() { setting_get USAGE_ADVISORY_PCT 35; }
usage_ttl() {
  local t; t="$(setting_get USAGE_TTL 90)"
  case "$t" in ''|*[!0-9]*) t=90 ;; esac
  [ "$t" -ge 30 ] || t=30
  printf '%s\n' "$t"
}

# Read one k=v field out of summary.txt. awk-only: this runs in the statusline
# at refreshInterval=2, so it must not spawn jq or curl.
usage_field() {
  [ -f "$BRAIN_USAGE_SUMMARY" ] || return 1
  local v
  v="$(awk -v k="$1" '{for(i=1;i<=NF;i++){split($i,p,"=");if(p[1]==k){print p[2];exit}}}' \
    "$BRAIN_USAGE_SUMMARY")" || return 1
  # A present-but-truncated summary must read as absent, not as an empty value:
  # callers splice this straight into `jq --argjson`, where "" is a parse error.
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# ok | tight | critical | unknown. Derived at read time from the cached raw
# headroom and the *current* thresholds, so changing `brain config usage
# reserve` takes effect immediately rather than at the next fetch. Anything
# unparseable, capped, or older than the window it describes is unknown — and
# unknown always fails open.
usage_state() {
  local headroom updated cap age now
  headroom="$(usage_field headroom 2>/dev/null || true)"
  updated="$(usage_field updated_at 2>/dev/null || true)"
  cap="$(usage_field cap 2>/dev/null || true)"
  case "$updated" in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  now="$(date +%s)"; age=$((now - updated))
  # Too old to mean anything, or stamped in the future (clock skew / hand-edit).
  if [ "$age" -gt "$BRAIN_USAGE_MAX_AGE" ] || [ "$age" -lt -300 ]; then
    printf 'unknown\n'; return 0
  fi
  # An org spend cap is a hard stop regardless of window utilization.
  [ "$cap" = "1" ] && { printf 'critical\n'; return 0; }
  case "$headroom" in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  if   [ "$headroom" -le "$(usage_reserve_pct)" ];  then printf 'critical\n'
  elif [ "$headroom" -le "$(usage_advisory_pct)" ]; then printf 'tight\n'
  else printf 'ok\n'
  fi
}

# True while a `brain usage override` grant is still in effect.
usage_override_active() {
  [ "${BRAIN_USAGE_OVERRIDE:-0}" = "1" ] && return 0
  [ -f "$BRAIN_USAGE_OVERRIDE_FILE" ] || return 1
  local until now
  until="$(cat "$BRAIN_USAGE_OVERRIDE_FILE" 2>/dev/null || echo 0)"
  case "$until" in ''|*[!0-9]*) return 1 ;; esac
  now="$(date +%s)"
  [ "$now" -lt "$until" ]
}

# Per-vendor cooldown from the router's `.cds` records: prints "blocked <epoch>"
# while a quota error is still in effect, otherwise nothing. Absent file means
# unknown, never healthy — the router only writes one after a failure.
vendor_cooldown() {
  local prefixes prefix f now until best=0
  prefixes="$(vendor_record_prefix "$1")" || return 1
  now="$(date +%s)"
  for prefix in $prefixes; do
    for f in "$BRAIN_AUTH_DIR/$prefix"-*.cds; do
      [ -e "$f" ] || continue
      # Go marshals these as RFC3339Nano, and jq's fromdateiso8601 rejects both a
      # fractional-second part and a numeric offset — so normalise to bare
      # "...Z" first, or every cooldown silently reads as "not in cooldown".
      until="$(jq -r '
        [ (.records // [])[]
          | select((.quota.exceeded // false) or ((.status // "") == "cooldown"))
          | (.quota.next_recover_at // .next_retry_after // empty)
          | tostring
          | sub("\\.[0-9]+"; "")
          | sub("(?<t>[+-][0-9]{2}):?[0-9]{2}$"; "Z")
          | sub("([^Z])$"; "\(.)Z")
        ] | map(fromdateiso8601? // 0) | max // 0' "$f" 2>/dev/null || echo 0)"
      case "$until" in ''|*[!0-9]*) until=0 ;; esac
      [ "$until" -gt "$best" ] && best="$until"
    done
  done
  [ "$best" -gt "$now" ] || return 1
  printf 'blocked %s\n' "$best"
}

# Rewrite vendors.txt: one "<vendor> <linked|unlinked|blocked> [until]" per line.
# Purely local — no network, no credentials read.
usage_refresh_vendors() {
  local v state tmp
  tmp="$BRAIN_USAGE_VENDORS.tmp.$$"
  : > "$tmp"
  for v in $BRAIN_CONSULT_VENDORS; do
    if ! vendor_linked "$v"; then
      printf '%s unlinked\n' "$v" >> "$tmp"
    elif state="$(vendor_cooldown "$v")"; then
      printf '%s %s\n' "$v" "$state" >> "$tmp"
    elif [ "$v" = "chatgpt" ] && [ "$(usage_codex_state)" = "critical" ] \
         && { [ "$(routing_strategy)" != claude-first ] || [ "$(routing_codex_subscription_state)" = spent ]; }; then
      # Claude-first spends the remaining ChatGPT subscription before credits.
      printf '%s reserve\n' "$v" >> "$tmp"
    elif [ "$v" = "muse" ] && [ "$(usage_muse_state)" = "critical" ]; then
      printf '%s reserve\n' "$v" >> "$tmp"
    else
      printf '%s linked\n' "$v" >> "$tmp"
    fi
  done
  mv "$tmp" "$BRAIN_USAGE_VENDORS"
}

# Consultant vendors that could take work right now, in BRAIN_CONSULT_VENDORS
# order. Usage only ever removes and demotes — it never reorders on quality,
# because for these vendors we have no quality-relevant signal at all.
usage_rank_lanes() {
  local out=() line v st
  if [ -f "$BRAIN_USAGE_VENDORS" ]; then
    while read -r v st _; do
      # "linked" only: unlinked, blocked (cooldown) and reserve are all excluded.
      [ "$st" = "linked" ] && out+=("$v")
    done < "$BRAIN_USAGE_VENDORS"
  else
    for v in $BRAIN_CONSULT_VENDORS; do
      vendor_linked "$v" && out+=("$v")
    done
  fi
  [ ${#out[@]} -gt 0 ] || return 1
  local IFS=,
  printf '%s\n' "${out[*]}"
}

# jq program turning an /api/oauth/usage body into shell-safe k=v tokens.
#
# Two payload shapes are handled. The current one carries a `limits` array whose
# entries include model-scoped weekly windows (e.g. weekly_scoped/Fable) that the
# flat `seven_day_opus` key reports as null — so `limits` is preferred, and
# missing it would silently understate real usage. The flat five_hour/seven_day/
# seven_day_opus keys are the fallback.
#
# Emits nothing (exit 1) when the payload matches neither shape: an unrecognised
# payload must degrade to "unknown", never to a wrong number.
read -r -d '' BRAIN_USAGE_JQ <<'JQ' || true
def slug: tostring | ascii_downcase | gsub("[^a-z0-9]+"; "_") | sub("^_+"; "") | sub("_+$"; "");
def flat($k): (.[$k] | if type == "object" then {u: .utilization, rs: .resets_at} else null end);
. as $root
| ([ (($root.limits // []) | if type == "array" then . else [] end)
     | .[]
     | select((.percent | type) == "number")
     | { k: ([(.kind // .group // "limit"), (.scope.model.display_name // empty)]
             | map(slug) | join("_")),
         u: .percent,
         rs: (.resets_at // null) }
   ]) as $from_limits
| ([ "five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"
   ] | map(. as $k | (($root | flat($k)) // empty) | {k: $k, u: .u, rs: .rs})
     | map(select((.u | type) == "number"))) as $from_flat
| (if ($from_limits | length) > 0 then $from_limits else $from_flat end) as $rows
| select(($rows | length) > 0)
| select($rows | all(.u >= 0 and .u <= 100))
| ($rows | max_by(.u)) as $bind
| "windows=\($rows | map("\(.k):\(.u | round)") | join(","))",
  "bind=\($bind.k)",
  "headroom=\(100 - ($bind.u | ceil))",
  "resets_raw=\($bind.rs // "")"
JQ

# Fetch Anthropic usage and rewrite summary.txt. Returns 1 on any failure,
# leaving the previous sample in place for `usage_state` to age out.
# Print Claude Code's OAuth credentials JSON: the file, else the macOS Keychain.
usage_claude_creds_json() {
  if [ -f "$BRAIN_CLAUDE_CREDS" ]; then
    cat "$BRAIN_CLAUDE_CREDS" 2>/dev/null
  elif [ -n "$BRAIN_CLAUDE_KEYCHAIN_SERVICE" ] && command -v security >/dev/null 2>&1; then
    security find-generic-password -a "${USER:-$(id -un)}" -s "$BRAIN_CLAUDE_KEYCHAIN_SERVICE" -w 2>/dev/null
  else
    return 1
  fi
}

usage_refresh_anthropic() {
  local token expires creds now body_file code rc=0 fields reason=""
  now="$(date +%s)"
  body_file="$BRAIN_USAGE_CLAUDE_STATE_DIR/.body.$$"
  : > "$body_file" 2>/dev/null || true

  if [ -n "${BRAIN_USAGE_FIXTURE:-}" ]; then
    # Test path: read a canned payload instead of talking to the network.
    cp "$BRAIN_USAGE_FIXTURE" "$body_file" 2>/dev/null || reason="fixture-unreadable"
    code=200
  elif ! creds="$(usage_claude_creds_json)"; then
    reason="no-credentials"
  else
    token="$(printf '%s' "$creds" | jq -r '.claudeAiOauth.accessToken // empty' 2>/dev/null || true)"
    expires="$(printf '%s' "$creds" | jq -r '.claudeAiOauth.expiresAt // empty' 2>/dev/null || true)"
    creds=""
    if [ -z "$token" ]; then
      reason="no-token"
    elif [ -n "$expires" ] && [ "${expires%%.*}" -lt "$((now * 1000))" ] 2>/dev/null; then
      # Expired. We never run the refresh exchange ourselves — rotating the
      # token out from under the live session could invalidate its login.
      reason="token-expired"
    else
      # Header on stdin, never argv: argv is world-readable via /proc.
      code="$(printf 'Authorization: Bearer %s\n' "$token" \
        | curl -sS -m 8 -H @- -H 'Content-Type: application/json' \
               -o "$body_file" -w '%{http_code}' "$BRAIN_USAGE_ENDPOINT" 2>/dev/null)" || rc=$?
      [ "$rc" -eq 0 ] || reason="curl-$rc"
      [ -n "$reason" ] || [ "$code" = "200" ] || reason="http-$code"
    fi
  fi

  if [ -z "$reason" ]; then
    fields="$(jq -r "$BRAIN_USAGE_JQ" "$body_file" 2>/dev/null | tr '\n' ' ')" || fields=""
    [ -n "${fields// /}" ] || reason="unexpected-payload"
  fi

  if [ -n "$reason" ]; then
    rm -f "$body_file"
    printf '%s %s\n' "$now" "$reason" > "$BRAIN_USAGE_CLAUDE_STATE_DIR/.last-error"
    return 1
  fi

  local cap extra on_credits headroom resets_raw resets_at resets_in
  cap="$(jq -r 'if ((.org_spend_cap_reached // false) or (.extra_usage.spend_limit_reached // false))
                then 1 else 0 end' "$body_file" 2>/dev/null || echo 0)"
  extra="$(jq -r 'if (.extra_usage.is_enabled // false) == true then 1 else 0 end' "$body_file" 2>/dev/null || echo 0)"
  headroom="$(printf '%s' "$fields" \
    | awk '{for(i=1;i<=NF;i++){split($i,p,"=");if(p[1]=="headroom"){print p[2];exit}}}')"
  on_credits=0
  if [ "$extra" = 1 ] && [ "$cap" = 0 ] && [ "$headroom" = 0 ]; then
    on_credits=1
  fi
  rm -f "$body_file"
  resets_raw="$(printf '%s' "$fields" | awk '{for(i=1;i<=NF;i++){split($i,p,"=");if(p[1]=="resets_raw"){print substr($i,12)}}}')"
  # jq's fromdateiso8601 rejects both fractional seconds and numeric offsets,
  # which the endpoint emits — hence the conversion here rather than in jq.
  resets_at=0
  [ -n "$resets_raw" ] && resets_at="$(iso_to_epoch "$resets_raw" 2>/dev/null)"
  case "$resets_at" in ''|*[!0-9]*) resets_at=0 ;; esac
  resets_in=$(( resets_at > now ? resets_at - now : 0 ))
  # resets_raw is dropped from the summary: it is the only field that can carry
  # characters awk would have to quote, and resets_in supersedes it.
  fields="$(printf '%s' "$fields" | sed 's/resets_raw=[^ ]*//')"

  local tmp="$BRAIN_USAGE_SUMMARY.tmp.$$"
  printf 'updated_at=%s %scap=%s extra=%s on_credits=%s resets_in=%s\n' \
    "$now" "$fields" "$cap" "$extra" "$on_credits" "$resets_in" > "$tmp"
  mv "$tmp" "$BRAIN_USAGE_SUMMARY"
  rm -f "$BRAIN_USAGE_CLAUDE_STATE_DIR/.last-error"
  printf '%s\n' "$now" > "$BRAIN_USAGE_STAMP"
  return 0
}

usage_refresh_all() {
  # Codex first: vendors.txt folds its state in, so it must be current.
  local codex_last codex_now
  codex_now="$(date +%s)"
  codex_last="$(cat "$BRAIN_CODEX_STAMP" 2>/dev/null || echo 0)"
  case "$codex_last" in ''|*[!0-9]*) codex_last=0 ;; esac
  if [ $((codex_now - codex_last)) -ge "$(usage_probe_ttl)" ]; then
    usage_refresh_codex || true
  fi
  local muse_last
  muse_last="$(cat "$BRAIN_MUSE_STAMP" 2>/dev/null || echo 0)"
  case "$muse_last" in ''|*[!0-9]*) muse_last=0 ;; esac
  if vendor_linked muse && [ $((codex_now - muse_last)) -ge "$(usage_probe_ttl)" ]; then
    usage_refresh_muse || true
  fi
  usage_refresh_vendors
  usage_refresh_anthropic || true
  # Stamp regardless of outcome so a hard-down endpoint backs off instead of
  # being retried on every single hook invocation.
  date +%s > "$BRAIN_USAGE_STAMP"
}

# Full refresh: local vendor states (free) plus the two network reads. Locked so
# concurrent hooks never stampede the endpoints — and a probe costs tokens, so
# "someone else is already doing it" must mean "do nothing", not "do it again".
usage_refresh() {
  ensure_brain_dirs
  mkdir -p "$BRAIN_USAGE_DIR" "$BRAIN_USAGE_CLAUDE_STATE_DIR"
  chmod 700 "$BRAIN_USAGE_DIR" "$BRAIN_USAGE_CLAUDE_STATE_DIR"
  command -v jq >/dev/null 2>&1 || return 1
  with_lock "$BRAIN_USAGE_LOCK" usage_refresh_all
}

# Kick a background refresh when the cache is stale. Never blocks: the caller
# decides on the sample it already has. A blocking curl on the Agent dispatch
# path would add latency to every delegation and stall on any network hiccup.
usage_ensure_fresh() {
  [ "$(usage_enforce)" = "off" ] && return 0
  local last now ttl
  now="$(date +%s)"
  ttl="$(usage_ttl)"
  last="$(cat "$BRAIN_USAGE_STAMP" 2>/dev/null || echo 0)"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  # Back off hard while the endpoint is failing, so a 404 becomes a trickle.
  [ -f "$BRAIN_USAGE_CLAUDE_STATE_DIR/.last-error" ] && ttl=$(( ttl * 20 ))
  [ $((now - last)) -ge "$ttl" ] || return 0
  local brain
  brain="$(command -v brain 2>/dev/null || printf '%s' "$HOME/.local/bin/brain")"
  [ -x "$brain" ] || return 0
  run_detached env BRAIN_ACCOUNT="$BRAIN_ACCOUNT" BRAIN_ACCOUNT_FLAG="${BRAIN_ACCOUNT_FLAG:-}" \
    CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-}" BRAIN_CLAUDE_CREDS="$BRAIN_CLAUDE_CREDS" \
    BRAIN_CLAUDE_KEYCHAIN_SERVICE="$BRAIN_CLAUDE_KEYCHAIN_SERVICE" "$brain" usage --refresh
  return 0
}

# "1h 24m" / "8m" / "" from the cached resets_in.
usage_reset_human() {
  local s; s="$(usage_field resets_in 2>/dev/null || echo 0)"
  case "$s" in ''|*[!0-9]*) return 1 ;; esac
  [ "$s" -gt 0 ] || return 1
  if [ "$s" -ge 3600 ]; then printf '%dh %dm\n' $((s / 3600)) $(((s % 3600) / 60))
  else printf '%dm\n' $(((s + 59) / 60))
  fi
}

# True when the agent spends the session's own Anthropic subscription. In the
# RC lane every non-brain-* agent does; brain-fable is Anthropic in either lane.
usage_agent_is_anthropic() {
  case "$1" in
    brain-fable)                              return 0 ;;
    brain-astra|brain-sol|brain-terra|brain-luna|brain-grok|brain-kimi|brain-muse|brain-neon) return 1 ;;
    brain-*)                                  return 1 ;;
    '')                                       return 1 ;;
    *)                                        return 0 ;;
  esac
}

# Effective routing policy; malformed settings retain the legacy default.
routing_strategy() {
  local strategy; strategy="$(setting_get ROUTING_STRATEGY reserve)"
  case "$strategy" in reserve|claude-first|consultant-first) ;; *) strategy=reserve ;; esac
  printf '%s\n' "$strategy"
}

routing_credits() {
  local credits; credits="$(setting_get ROUTING_CREDITS last)"
  case "$credits" in last|allow) ;; *) credits=last ;; esac
  printf '%s\n' "$credits"
}

# Subscription exhaustion is zero headroom, not the consultant reserve.
# A cooldown overrides even missing measurements; unlinked/unknown fails open.
routing_codex_subscription_state() {
  vendor_linked chatgpt || { printf 'unknown\n'; return 0; }
  if vendor_cooldown chatgpt >/dev/null 2>&1; then
    printf 'spent\n'; return 0
  fi
  [ "$(usage_codex_state)" != unknown ] || { printf 'unknown\n'; return 0; }
  local cx; cx="$(usage_codex_field headroom 2>/dev/null || true)"
  # A garbled sample must not read as "spent" — that would push work to credits.
  case "$cx" in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  if [ "$cx" -gt 0 ]; then printf 'healthy\n'
  else printf 'spent\n'
  fi
}

# Read-time tier respects the Claude reserve; no uncertain sample causes a deny.
routing_tier() {
  local headroom
  [ "$(usage_state)" != unknown ] || { printf 'claude-sub\n'; return 0; }
  headroom="$(usage_field headroom 2>/dev/null || true)"
  case "$headroom" in ''|*[!0-9]*) printf 'claude-sub\n'; return 0 ;; esac
  if [ "$(usage_field cap 2>/dev/null || echo 0)" != 1 ] \
     && [ "$(usage_field on_credits 2>/dev/null || echo 0)" != 1 ] \
     && [ "$headroom" -gt "$(usage_reserve_pct)" ]; then
    printf 'claude-sub\n'; return 0
  fi
  case "$(routing_codex_subscription_state)" in
    healthy) printf 'chatgpt-sub\n' ;;
    spent)   printf 'credits\n' ;;
    *)       printf 'claude-sub\n' ;;
  esac
}

# The routing decision for one Agent/Task dispatch.
#
# Prints "allow", or "advise" / "deny" followed by a message. Always exits 0 —
# the caller decides what to do with the verdict, and every uncertain path
# resolves to "allow". Blocking is only ever applied to Anthropic-backed
# subagents: the main thread has no PreToolUse event, so the session itself can
# never be cut off, and that is what makes the reserve safe.
usage_gate() {
  local agent="$1" state lanes headroom bind resets strategy tier claude_first=0

  [ "$(usage_enforce)" = "off" ] && { printf 'allow\n'; return 0; }
  usage_agent_is_anthropic "$agent" || { printf 'allow\n'; return 0; }

  state="$(usage_state)"
  [ "$state" = unknown ] && { printf 'allow\n'; return 0; }
  strategy="$(routing_strategy)"
  if [ "$strategy" = claude-first ]; then
    tier="$(routing_tier)"
    case "$tier" in
      claude-sub) printf 'allow\n'; return 0 ;;
      chatgpt-sub) state=critical; claude_first=1 ;;
      credits)
        if [ "$(routing_credits)" = last ]; then
          printf 'advise\n'
          printf 'Both subscription caps are spent (or Claude is at its reserve); work is now billed to credits where enabled. Claude is preferred over OpenAI credits.\n'
          return 0
        fi
        ;;
    esac
  elif [ "$strategy" = consultant-first ] && [ "$state" = ok ] \
       && [ -n "$(usage_rank_lanes 2>/dev/null || true)" ]; then
    state=tight
  fi
  case "$state" in ok|unknown) printf 'allow\n'; return 0 ;; esac

  headroom="$(usage_field headroom 2>/dev/null || echo '?')"
  bind="$(usage_field bind 2>/dev/null || echo 'the current window')"
  resets="$(usage_reset_human 2>/dev/null || true)"
  lanes="$(usage_rank_lanes 2>/dev/null || true)"

  local where="Claude subscription at ${headroom}% headroom on ${bind}${resets:+, resets in $resets}"
  local alt="brain-astra / brain-sol / brain-grok / brain-terra / brain-kimi / brain-muse / brain-neon"
  # Name the alternative's actual headroom when we have it — "go use ChatGPT"
  # is far more persuasive with "it is at 98%" attached.
  local cx
  if cx="$(usage_codex_field headroom 2>/dev/null)" && [ "$(usage_codex_state)" != "critical" ]; then
    alt="brain-astra / brain-sol / brain-terra / brain-luna (ChatGPT is at ${cx}% headroom), or brain-grok / brain-kimi / brain-muse / brain-neon"
  fi

  if [ "$claude_first" = 1 ]; then
    where="Claude is at/near cap (${headroom}% headroom); ChatGPT subscription has ${cx}% headroom"
    [ "$(usage_field on_credits 2>/dev/null || echo 0)" = 1 ] && where="Claude is now on extra-usage credits; ChatGPT subscription has ${cx}% headroom"
    alt="brain-sol / brain-luna / brain-astra / brain-terra for implementation, review and bulk reading"
    lanes=chatgpt
  fi

  if [ "$state" = "tight" ]; then
    printf 'advise\n'
    printf '%s. Prefer a consultant (%s) over an Anthropic-backed subagent, and do heavy implementation through one rather than in-session.\n' \
      "$where" "$alt"
    return 0
  fi

  # critical — the three safety valves, each of which downgrades to advisory.
  if usage_override_active; then
    printf 'advise\n'
    printf '%s — below the reserve, but an override is active, so this is allowed.\n' "$where"
    return 0
  fi
  if [ "$(usage_enforce)" != "block" ]; then
    printf 'advise\n'
    printf '%s — below the reserve. Enforcement is advisory, so this is allowed.\n' "$where"
    return 0
  fi
  if [ -z "$lanes" ]; then
    # Nowhere to send the work: blocking here would remove delegation entirely
    # with no alternative, which is strictly worse than spending the reserve.
    printf 'advise\n'
    printf '%s — below the reserve, but no consultant vendor is linked, so there is nowhere to offload. Allowing. Tell the user to run: brain auth chatgpt\n' "$where"
    return 0
  fi

  printf 'deny\n'
  if [ "$claude_first" = 1 ]; then
    printf "Blocked: %s. Delegate to %s.\nIf needed, run 'brain usage override 30' or 'brain config usage advisory'.\n" \
      "$where" "$alt"
    return 0
  fi
  printf "Blocked to preserve the Claude reserve: %s, which is at or below the %s%% reserve. '%s' would spend that reserve, and the reserve is what keeps this session able to answer.\nDo the work inline, or delegate to a consultant with headroom (linked: %s) — %s.\nIf you truly need it, tell the user they can run 'brain usage override 30' or 'brain config usage reserve 0'.\n" \
    "$where" "$(usage_reserve_pct)" "$agent" "$lanes" "$alt"
  return 0
}

# Advisory text is injected into the model's context, so an unlimited one would
# poison every window and burn the very quota it protects. Emit only when the
# band has changed, or after a 10-minute floor, and never at ok/unknown.
BRAIN_USAGE_ADVICE_FLOOR=600
usage_advice_due() {
  local state="$1" f="$BRAIN_USAGE_DIR/.last-advice" prev_state prev_at now
  case "$state" in tight|critical|advise:*|deny:*) ;; *) return 1 ;; esac
  now="$(date +%s)"
  if [ -f "$f" ]; then
    read -r prev_state prev_at < "$f" || true
    case "$prev_at" in ''|*[!0-9]*) prev_at=0 ;; esac
    if [ "$prev_state" = "$state" ] && [ $((now - prev_at)) -lt "$BRAIN_USAGE_ADVICE_FLOOR" ]; then
      return 1
    fi
  fi
  mkdir -p "$BRAIN_USAGE_DIR"
  printf '%s %s\n' "$state" "$now" > "$f"
  return 0
}

# Reason the last refresh failed, if any. Empty when the last fetch succeeded.
usage_last_error() {
  cat "$BRAIN_USAGE_CLAUDE_STATE_DIR/.last-error" 2>/dev/null | cut -d' ' -f2- || true
}

# ---- ChatGPT / Codex headroom ----
#
# Codex reports usage only as `x-codex-*` response headers on a real POST to
# /backend-api/codex/responses. No GET carries them (models is a 400; usage and
# rate_limits sit behind a Cloudflare managed challenge), and our router does not
# forward upstream response headers to loopback clients. So the only way to read
# it is to make one minimal request ourselves.
#
# That request costs ~21 tokens (16 in / 5 out) against a weekly window, which is
# why it is on by default — but it IS the user's quota, so it gets its own longer
# TTL and `brain config usage probe off` switches it off entirely.
BRAIN_CODEX_STATE="$BRAIN_USAGE_DIR/codex.txt"
BRAIN_CODEX_STAMP="$BRAIN_USAGE_DIR/.last-codex"
BRAIN_CODEX_ENDPOINT="${BRAIN_CODEX_ENDPOINT:-https://chatgpt.com/backend-api/codex/responses}"
# Pinned to match the router's own codex client, so the request is not challenged.
BRAIN_CODEX_UA="codex-tui/0.135.0 (Mac OS 26.5.0; arm64) iTerm.app/3.6.10 (codex-tui; 0.135.0)"
BRAIN_CODEX_PROBE_MODEL="${BRAIN_CODEX_PROBE_MODEL:-gpt-5.6-luna}"

usage_probe_enabled() { [ "$(setting_get USAGE_PROBE on)" = "on" ]; }
usage_probe_ttl() {
  local t; t="$(setting_get USAGE_PROBE_TTL 900)"
  case "$t" in ''|*[!0-9]*) t=900 ;; esac
  [ "$t" -ge 120 ] || t=120
  printf '%s\n' "$t"
}

usage_codex_field() {
  [ -f "$BRAIN_CODEX_STATE" ] || return 1
  local v
  v="$(awk -v k="$1" '{for(i=1;i<=NF;i++){split($i,p,"=");if(p[1]==k){print p[2];exit}}}' \
    "$BRAIN_CODEX_STATE")" || return 1
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# Send one minimal turn and keep only the rate-limit headers it comes back with.
usage_refresh_codex() {
  usage_probe_enabled || return 1
  local rec tok acc hdr body now rc=0
  now="$(date +%s)"
  rec="$(ls "$BRAIN_AUTH_DIR"/codex-*.json 2>/dev/null | head -1)"
  [ -n "$rec" ] || return 1
  tok="$(jq -r '.access_token // empty' "$rec" 2>/dev/null || true)"
  acc="$(jq -r '.account_id // empty' "$rec" 2>/dev/null || true)"
  [ -n "$tok" ] || return 1

  hdr="$BRAIN_USAGE_DIR/.codex-hdr.$$"
  body="$BRAIN_USAGE_DIR/.codex-body.$$"
  if [ -n "${BRAIN_CODEX_FIXTURE:-}" ]; then
    cp "$BRAIN_CODEX_FIXTURE" "$hdr" 2>/dev/null || rc=1
  else
    # Header on stdin, never argv. A rejected model 400s *before* the rate-limit
    # middleware and carries no x-codex-* headers, so the turn has to be real.
    printf 'Authorization: Bearer %s\nChatgpt-Account-Id: %s\nOriginator: codex-tui\nUser-Agent: %s\nContent-Type: application/json\nAccept: text/event-stream\nOpenAI-Beta: responses=experimental\n' \
        "$tok" "$acc" "$BRAIN_CODEX_UA" \
      | curl -sS -m 30 -H @- -D "$hdr" -o "$body" \
          --data-binary "{\"model\":\"$BRAIN_CODEX_PROBE_MODEL\",\"instructions\":\"Reply with one character.\",\"input\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]}],\"stream\":true,\"store\":false,\"tools\":[],\"tool_choice\":\"auto\",\"parallel_tool_calls\":false,\"reasoning\":{\"effort\":\"low\",\"summary\":\"auto\"},\"include\":[]}" \
          "$BRAIN_CODEX_ENDPOINT" >/dev/null 2>&1 || rc=$?
  fi
  rm -f "$body"
  printf '%s\n' "$now" > "$BRAIN_CODEX_STAMP"

  local primary secondary plan reset_after credits
  primary="$(sed -n 's/^[Xx]-[Cc]odex-primary-used-percent:[[:space:]]*//p'            "$hdr" 2>/dev/null | tr -d '\r' | head -1)"
  secondary="$(sed -n 's/^[Xx]-[Cc]odex-secondary-used-percent:[[:space:]]*//p'        "$hdr" 2>/dev/null | tr -d '\r' | head -1)"
  plan="$(sed -n 's/^[Xx]-[Cc]odex-plan-type:[[:space:]]*//p'                          "$hdr" 2>/dev/null | tr -d '\r' | head -1)"
  reset_after="$(sed -n 's/^[Xx]-[Cc]odex-primary-reset-after-seconds:[[:space:]]*//p' "$hdr" 2>/dev/null | tr -d '\r' | head -1)"
  credits="$(sed -n 's/^[Xx]-[Cc]odex-credits-has-credits:[[:space:]]*//p'             "$hdr" 2>/dev/null | tr -d '\r' | head -1)"
  rm -f "$hdr"

  case "$primary"   in ''|*[!0-9]*) return 1 ;; esac
  case "$secondary" in ''|*[!0-9]*) secondary=0 ;; esac
  [ "$primary" -le 100 ] && [ "$secondary" -le 100 ] || return 1
  case "$reset_after" in ''|*[!0-9]*) reset_after=0 ;; esac

  local used="$primary"
  [ "$secondary" -gt "$used" ] && used="$secondary"

  local tmp="$BRAIN_CODEX_STATE.tmp.$$"
  printf 'updated_at=%s headroom=%s primary=%s secondary=%s plan=%s resets_in=%s credits=%s\n' \
    "$now" "$((100 - used))" "$primary" "$secondary" "${plan:-unknown}" "$reset_after" \
    "$([ "$credits" = "True" ] && printf yes || printf no)" > "$tmp"
  mv "$tmp" "$BRAIN_CODEX_STATE"
  return 0
}

# ---- Meta Muse headroom ----
#
# Muse Code ends every streamed /responses turn with a `response.subscription_usage`
# event: used_percent for the five-hour window and the week, each with resets_at.
# Our router strips that event before it reaches loopback clients, so — as with
# Codex — the only way to read it is one minimal request of our own, on the same
# probe switch and TTL. The minted Muse Code key is sent on stdin, never argv.
BRAIN_MUSE_STATE="$BRAIN_USAGE_DIR/muse.txt"
BRAIN_MUSE_STAMP="$BRAIN_USAGE_DIR/.last-muse"
# Pinned to match the router's own Meta client.
BRAIN_MUSE_UA="muse-build/1.3.0 (interactive; macos-aarch64; build ac7280f2aca67769d1455a8847bb502b617d50f6)"
BRAIN_MUSE_PROBE_MODEL="${BRAIN_MUSE_PROBE_MODEL:-muse-spark-1.3}"

usage_muse_field() {
  [ -f "$BRAIN_MUSE_STATE" ] || return 1
  local v
  v="$(awk -v k="$1" '{for(i=1;i<=NF;i++){split($i,p,"=");if(p[1]==k){print p[2];exit}}}' \
    "$BRAIN_MUSE_STATE")" || return 1
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

usage_refresh_muse() {
  usage_probe_enabled || return 1
  local rec key base tier body now rc=0
  now="$(date +%s)"
  rec="$(ls "$BRAIN_AUTH_DIR"/meta-*.json 2>/dev/null | head -1)"
  [ -n "$rec" ] || return 1
  body="$BRAIN_USAGE_DIR/.muse-body.$$"
  if [ -n "${BRAIN_MUSE_FIXTURE:-}" ]; then
    cp "$BRAIN_MUSE_FIXTURE" "$body" 2>/dev/null || rc=1
  else
    key="$(jq -r '.api_key // empty' "$rec" 2>/dev/null || true)"
    # No minted key yet: the router mints one on first use; try again next time.
    [ -n "$key" ] || return 1
    base="$(jq -r '.base_url // empty' "$rec" 2>/dev/null || true)"
    base="${base:-https://api.meta.ai/v1}"
    printf 'Authorization: Bearer %s\nX-Client-Id: tbh:tui\nUser-Agent: %s\nContent-Type: application/json\nAccept: text/event-stream\n' \
        "$key" "$BRAIN_MUSE_UA" \
      | curl -sS -m 60 -N -H @- -o "$body" \
          --data-binary "{\"model\":\"$BRAIN_MUSE_PROBE_MODEL\",\"input\":\"hi\",\"stream\":true,\"store\":false,\"max_output_tokens\":16,\"reasoning\":{\"effort\":\"minimal\"}}" \
          "${base%/}/responses" >/dev/null 2>&1 || rc=$?
  fi
  printf '%s\n' "$now" > "$BRAIN_MUSE_STAMP"
  local line
  line="$(sed -n 's/^data:[[:space:]]*//p' "$body" 2>/dev/null \
    | jq -r 'select(.type == "response.subscription_usage") | .subscription
             | "\(.window.used_percent // "x") \(.weekly.used_percent // "x") \(.window.resets_at // 0) \(.weekly.resets_at // 0)"' 2>/dev/null \
    | tail -1)"
  rm -f "$body"
  tier="$(jq -r '.subs_tier_name // "unknown"' "$rec" 2>/dev/null | tr -c 'A-Za-z0-9\n' '_' | sed 's/^Muse_Code_//')"

  local window weekly w_reset k_reset
  read -r window weekly w_reset k_reset <<EOF_MUSE
$line
EOF_MUSE
  # Percentages may arrive as floats; keep the integer part.
  window="${window%%.*}"; weekly="${weekly%%.*}"
  w_reset="${w_reset%%.*}"; k_reset="${k_reset%%.*}"
  case "$window" in ''|*[!0-9]*) return 1 ;; esac
  case "$weekly" in ''|*[!0-9]*) weekly=0 ;; esac
  [ "$window" -le 100 ] && [ "$weekly" -le 100 ] || return 1
  case "$w_reset" in ''|*[!0-9]*) w_reset=0 ;; esac
  case "$k_reset" in ''|*[!0-9]*) k_reset=0 ;; esac

  local used="$window" resets_in=0
  [ "$weekly" -gt "$used" ] && used="$weekly"
  [ "$w_reset" -gt "$now" ] && resets_in=$((w_reset - now))

  local tmp="$BRAIN_MUSE_STATE.tmp.$$"
  printf 'updated_at=%s headroom=%s window=%s weekly=%s plan=%s resets_in=%s weekly_resets_at=%s\n' \
    "$now" "$((100 - used))" "$window" "$weekly" "${tier:-unknown}" "$resets_in" "$k_reset" > "$tmp"
  mv "$tmp" "$BRAIN_MUSE_STATE"
  return 0
}

# ok | tight | critical | unknown for Muse, on the same thresholds as Claude.
usage_muse_state() {
  local h updated now age
  h="$(usage_muse_field headroom 2>/dev/null || true)"
  updated="$(usage_muse_field updated_at 2>/dev/null || true)"
  case "$updated" in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  case "$h" in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  now="$(date +%s)"; age=$((now - updated))
  # The five-hour window can bind, so a sample goes stale like Anthropic's does.
  if [ "$age" -gt 18000 ] || [ "$age" -lt -300 ]; then printf 'unknown\n'; return 0; fi
  if   [ "$h" -le "$(usage_reserve_pct)" ];  then printf 'critical\n'
  elif [ "$h" -le "$(usage_advisory_pct)" ]; then printf 'tight\n'
  else printf 'ok\n'
  fi
}

# ok | tight | critical | unknown for ChatGPT, on the same thresholds as Claude.
usage_codex_state() {
  local h updated now age
  h="$(usage_codex_field headroom 2>/dev/null || true)"
  updated="$(usage_codex_field updated_at 2>/dev/null || true)"
  case "$updated" in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  case "$h" in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  now="$(date +%s)"; age=$((now - updated))
  # The binding Codex window is weekly, so a sample stays meaningful far longer
  # than the Anthropic five-hour one.
  if [ "$age" -gt 86400 ] || [ "$age" -lt -300 ]; then printf 'unknown\n'; return 0; fi
  if   [ "$h" -le "$(usage_reserve_pct)" ];  then printf 'critical\n'
  elif [ "$h" -le "$(usage_advisory_pct)" ]; then printf 'tight\n'
  else printf 'ok\n'
  fi
}
