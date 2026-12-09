#!/usr/bin/env bash
# Simbr — filesystem sync plane (Mutagen, one-way-replica local->Mac).
#
# Your WSL2/Linux ext4 tree is the single source of truth: Simbr mirrors it
# one-way to the Mac and pulls back only named generated outputs via `mb_pull`.
#
# Selective sync (one session per tree, active only while a command uses it):
#   * The checkout's root session (`mb-<name>`) ignores `/<worktrees_dir>`, so
#     it watches a single tree rather than multiplying daemon CPU across every
#     git worktree.
#   * A command run inside `<worktrees_dir>/<wt>` (including nested worktrees)
#     uses that worktree's own session (`mb-<name>--<wt>`), created on first
#     use with the same mode and ignores and aimed at the matching Mac folder.
#   * Every session is RESUMED when a command needs it (`exec`, `make`, `sync
#     flush`) and PAUSED when the last command using it exits. A paused session
#     costs the Mutagen daemon zero idle CPU.
#   * Concurrency is tracked by a per-session holder file under a per-session
#     flock (fd 9). Each holder records pid + /proc start time so a SIGKILLed
#     command or recycled pid is detected and pruned automatically.

# Auto-install Mutagen (binary + agent bundle) into ~/.local/bin for the local
# OS/arch. Mutagen pushes its agent to the Mac itself, so only the local side
# needs it. Pinned to a tested release with verified SHA-256 checksums.
#
# Note on licensing: Mutagen source is MIT, while Mutagen v0.17+ prebuilt
# official binaries are distributed under the SSPL. We disclose this and prompt
# before downloading (override with SIMBR_ACCEPT_MUTAGEN_LICENSE=1).
mb_mutagen_expected_sha256() {
  case "$1" in
    v0.18.1:linux:amd64)  printf '7735286c778cc438418209f24d03a64f3a0151c8065ef0fe079cfaf093af6f8f' ;;
    v0.18.1:linux:arm64)  printf 'bcba735aebf8cbc11da9b3742118a665599ac697fa06bc5751cac8dcd540db8a' ;;
    v0.18.1:darwin:amd64) printf '7d06f7d8fcfe90bc7e55cc834a2f2f20c2e0af9ea9bc35911fc4341ad56a9bbf' ;;
    v0.18.1:darwin:arm64) printf '6f810416d9e5fc4fd5e18431146f8b3c5a2056ba5a24f76c1e66da86eb3257e2' ;;
    *) return 1 ;;
  esac
}
mb_sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else return 1; fi
}
mb_install_mutagen() {
  command -v curl >/dev/null 2>&1 || { warn "curl required to auto-install Mutagen"; return 1; }
  command -v tar  >/dev/null 2>&1 || { warn "tar required to auto-install Mutagen"; return 1; }
  local os arch ma tag want_sha got_sha
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"; arch="$(uname -m)"
  case "$arch" in x86_64|amd64) ma=amd64;; arm64|aarch64) ma=arm64;; *) warn "unsupported arch: $arch"; return 1;; esac
  case "$os" in linux|darwin) ;; *) warn "unsupported OS for auto-install: $os"; return 1;; esac
  tag="${SIMBR_MUTAGEN_VERSION:-v0.18.1}"
  want_sha="${SIMBR_MUTAGEN_SHA256:-$(mb_mutagen_expected_sha256 "${tag}:${os}:${ma}" 2>/dev/null || true)}"
  if [ -z "$want_sha" ]; then
    warn "no pinned SHA-256 digest for Mutagen ${tag} (${os}/${ma}) — set SIMBR_MUTAGEN_SHA256 or install mutagen manually"
    return 1
  fi
  if [ "${SIMBR_ACCEPT_MUTAGEN_LICENSE:-0}" != "1" ] && [ -t 0 ] && [ -t 2 ]; then
    info "Mutagen ${tag} official binaries are distributed under the SSPL (source is MIT)."
    printf 'Download and install Mutagen %s into ~/.local/bin? [Y/n] ' "$tag" >&2
    local ans=""; read -r ans </dev/tty 2>/dev/null || ans=""
    case "${ans:-y}" in [Nn]*) warn "skipped Mutagen install — install manually from https://mutagen.io"; return 1;; esac
  fi
  local url="https://github.com/mutagen-io/mutagen/releases/download/${tag}/mutagen_${os}_${ma}_${tag}.tar.gz"
  info "installing Mutagen ${tag} (SSPL prebuilt binary) → ~/.local/bin ..."
  mkdir -p "$HOME/.local/bin"
  local tmp; tmp="$(mktemp)"
  curl -fsSL "$url" -o "$tmp" || { warn "Mutagen download failed: $url"; rm -f "$tmp"; return 1; }
  got_sha="$(mb_sha256_file "$tmp")" || { warn "sha256sum/shasum not found — refusing unverified Mutagen binary"; rm -f "$tmp"; return 1; }
  if [ "$got_sha" != "$want_sha" ]; then
    err "Mutagen SHA-256 mismatch! expected=$want_sha got=$got_sha — aborting install"
    rm -f "$tmp"; return 1
  fi
  if ! tar -xzf "$tmp" -C "$HOME/.local/bin" mutagen mutagen-agents.tar.gz; then
    err "failed to extract Mutagen archive from $url"
    rm -f "$tmp"; return 1
  fi
  chmod +x "$HOME/.local/bin/mutagen" 2>/dev/null || true
  rm -f "$tmp"
  if ! command -v mutagen >/dev/null 2>&1; then
    warn "Mutagen installed to ~/.local/bin — add it to PATH: export PATH=\"\$HOME/.local/bin:\$PATH\""
  fi
}

mb_sync_wt_rel()    { printf '%s' "${MB_WORKTREES_REL#/}"; }
mb_sync_wt_ignore() { local r; r="$(mb_sync_wt_rel)"; [ -n "$r" ] && printf '/%s' "$r"; }

# Default ignore set keeps the synced tree lean and the edit->build loop fast.
# Two jobs:
#   (1) Exclude build outputs/caches so the watcher stays fast and a Mac-side
#       build is never wiped by a flush.
#   (2) Protect Mac-only files from one-way-replica deletion (signing configs
#       like LocalDeveloper.xcconfig, volatile xcuserdata, .build-logs).
#
# Projects can append custom ignores (including `!` negations) via
# `[sync] extra_ignores = [...]` in `<project>/.simbr.toml` or `~/.simbr/config.toml`.
mb_sync_ignores() {
  local wt_ign; wt_ign="$(mb_sync_wt_ignore)"
  printf '%s\0' --ignore-vcs
  [ -n "$wt_ign" ] && printf '%s\0' "--ignore=$wt_ign"
  printf '%s\0' \
    --ignore=node_modules \
    --ignore=build \
    --ignore=target \
    --ignore=.build \
    --ignore=dist \
    --ignore=__pycache__ \
    --ignore=Pods \
    --ignore=DerivedData \
    --ignore=.gradle \
    --ignore=.idea \
    --ignore=.DS_Store \
    --ignore=xcuserdata \
    --ignore='bazel-*' \
    --ignore='*.xcframework' \
    --ignore=.terraform \
    --ignore=jniLibs \
    --ignore=.build-logs \
    --ignore=.turbo \
    --ignore=LocalDeveloper.xcconfig \
    --ignore='*.local.xcconfig'
  local pat
  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    printf '%s\0' "--ignore=$pat"
  done < <(cfg_lines sync.extra_ignores merge 2>/dev/null || true)
}

# Polling interval for the alpha (Linux/WSL) watcher, in seconds.
MB_SYNC_POLL_INTERVAL="${MB_SYNC_POLL_INTERVAL:-2}"

mb_sync_root_name() { printf 'mb-%s' "$MB_NAME"; }
# Mutagen session names allow letters, digits and hyphens only ('.' and '_' are
# rejected by Mutagen), so anything else becomes a hyphen. A collision between
# two sanitised names is caught by the alpha path check in acquire.
mb_sync_wt_name() { printf 'mb-%s--%s' "$MB_NAME" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9-' '-')"; }

# Point the sync helpers at the session that serves <path> (default $PWD — the
# same logical path mac_path_for maps). Sets MB_SYNC_KIND (root|worktree),
# MB_SYNC_NAME, MB_SYNC_ALPHA (local folder) and MB_SYNC_BETA (Mac folder).
mb_sync_target() {
  local p="${1:-$PWD}" root rel wt_rel
  wt_rel="$(mb_sync_wt_rel)"
  MB_SYNC_KIND=root MB_SYNC_WT="" MB_SYNC_LEGACY=0
  MB_SYNC_NAME="$(mb_sync_root_name)" MB_SYNC_ALPHA="${MB_LOCAL_ROOT:-}" MB_SYNC_BETA="${MB_MAC_PROJECT:-}"
  [ -n "${MB_LOCAL_ROOT:-}" ] || return 0
  [ -n "$wt_rel" ] || return 0
  root="$(mb_tree_root_for "$p")"
  [ "$root" = "$MB_LOCAL_ROOT" ] && return 0
  rel="${root#"$MB_LOCAL_ROOT/$wt_rel"/}"
  MB_SYNC_KIND=worktree MB_SYNC_WT="$rel"
  MB_SYNC_NAME="$(mb_sync_wt_name "$rel")"
  MB_SYNC_ALPHA="$root"
  MB_SYNC_BETA="$(mac_path_for "$root")"
}
mb_sync_session() { [ -n "${MB_SYNC_NAME:-}" ] || mb_sync_target; printf '%s' "$MB_SYNC_NAME"; }

# Every mutagen call closes fds 8 and 9 (build lock + session lock) so a newly
# spawned Mutagen daemon can NEVER inherit and pin either lock, and redirects
# stdin from /dev/null so piped `simbr ssh` callers never lose stdin.
mb_mutagen() { mutagen "$@" 8>&- 9>&- </dev/null; }
# Hooks overridden by tests to run against a local sandbox without a Mac.
mb_sync_beta_url()   { printf '%s:%s' "$MB_PROFILE" "$1"; }
mb_sync_mkdir_beta() { mb_ssh "mkdir -p $(printf '%q' "$1")" 8>&- 9>&- </dev/null; }

# One line about a session: "<active|paused>|<alpha path>|<wt-ignored|wt-mirrored>|<mutagen status>".
# rc 1 = no such session, 2 = config unreadable, 3 = name matches >1 session.
mb_sync_info() {
  local n="${1:-$(mb_sync_session)}" j wt_ign
  wt_ign="$(mb_sync_wt_ignore)"
  j="$(mb_mutagen sync list "$n" --template '{{ json . }}' 2>/dev/null)" || return 1
  printf '%s' "$j" | python3 -c '
import json, sys
try:
    ss = json.load(sys.stdin)
except Exception:
    sys.exit(2)
if not ss: sys.exit(1)
if len(ss) > 1: sys.exit(3)
s = ss[0]
ign = (s.get("ignore") or {}).get("paths") or []
wt = sys.argv[1]
print("%s|%s|%s|%s" % ("paused" if s.get("paused") else "active",
                       (s.get("alpha") or {}).get("path", ""),
                       "wt-ignored" if (not wt or wt in ign) else "wt-mirrored",
                       s.get("status", "") or ""))
' "$wt_ign"
}

mb_sync_exists() { mb_mutagen sync list "$(mb_sync_session)" >/dev/null 2>&1; }

# 0 when the root session exists and still mirrors the worktrees (pre-migration).
mb_sync_root_legacy() {
  local i; i="$(mb_sync_info "$(mb_sync_root_name)")" || return 1
  case "$i" in *"|wt-mirrored|"*) return 0 ;; esac
  return 1
}

# Resolve legacy mode for the current target: a worktree command falls back to
# the root session while the root still covers the worktrees.
mb_sync_resolve() {
  MB_SYNC_LEGACY=0
  mb_sync_root_legacy || return 0
  MB_SYNC_LEGACY=1
  if [ "$MB_SYNC_KIND" = worktree ]; then
    MB_SYNC_KIND=root MB_SYNC_NAME="$(mb_sync_root_name)" MB_SYNC_ALPHA="$MB_LOCAL_ROOT" MB_SYNC_BETA="$MB_MAC_PROJECT"
  fi
}

# --- Use count -----------------------------------------------------------------
mb_sync_state_dir() { printf '%s' "${MB_SYNC_STATE_DIR:-$MB_HOME/sync-use}"; }
mb_sync_state() { local d; d="$(mb_sync_state_dir)"; mkdir -p "$d" 2>/dev/null; printf '%s/%s.%s' "$d" "${2:-$MB_SYNC_NAME}" "$1"; }

# Run "$@" holding the current session's lock (flock on fd 9, in a subshell).
mb_sync_locked() {
  local lk; lk="$(mb_sync_state lock)"
  if ! command -v flock >/dev/null 2>&1; then "$@"; return; fi
  (
    flock -w "${MB_SYNC_LOCK_WAIT_S:-300}" 9 || { warn "timed out waiting for the lock on sync session $MB_SYNC_NAME ($lk)"; exit 75; }
    "$@"
  ) 9>"$lk"
}

# Start time of a live pid (from /proc), "-" where there is no /proc; rc 1 when
# the pid is gone. Comparing start times catches recycled pids.
mb_sync_pid_start() {
  local s
  if [ -r "/proc/$1/stat" ]; then
    s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
    s="${s##*) }"
    # shellcheck disable=SC2086
    set -- $s
    printf '%s' "${20:-}"; return 0
  fi
  [ -d /proc/self ] && return 1
  kill -0 "$1" 2>/dev/null && { printf -- '-'; return 0; }
  return 1
}
mb_sync_holder_alive() { local cur; cur="$(mb_sync_pid_start "$1")" || return 1; [ "$2" = "-" ] || [ "$cur" = "$2" ]; }

# Locked: drop dead holders; print how many live ones remain.
_mb_sync_prune() {
  local f tmp n=0 pid st rest
  f="$(mb_sync_state holders)"; tmp="$f.tmp"
  : > "$tmp"
  if [ -f "$f" ]; then
    while read -r pid st rest; do
      [ -n "$pid" ] || continue
      mb_sync_holder_alive "$pid" "$st" || continue
      printf '%s %s %s\n' "$pid" "$st" "$rest" >> "$tmp"; n=$((n+1))
    done < "$f"
  fi
  mv -f "$tmp" "$f"; printf '%s' "$n"
}
# Unlocked read of the live holder count (status display only).
mb_sync_holder_count() {
  local f n=0 pid st rest; f="$(mb_sync_state holders "${1:-$MB_SYNC_NAME}")"
  [ -f "$f" ] || { printf 0; return; }
  while read -r pid st rest; do [ -n "$pid" ] && mb_sync_holder_alive "$pid" "$st" && n=$((n+1)); done < "$f"
  printf '%s' "$n"
}
_mb_sync_drop() { local f; f="$(mb_sync_state holders)"; [ -f "$f" ] || return 0; grep -v -F " $1 " "$f" > "$f.tmp" 2>/dev/null; mv -f "$f.tmp" "$f"; }
_mb_sync_touch() { date +%s > "$(mb_sync_state last)" 2>/dev/null || true; }

# A publish/archive run freezes its session (paused for the whole run).
mb_sync_frozen() {
  local f pid st; f="$(mb_sync_state freeze)"
  [ -f "$f" ] || return 1
  read -r pid st < "$f" 2>/dev/null
  if [ -n "${pid:-}" ] && mb_sync_holder_alive "$pid" "${st:--}"; then MB_SYNC_FROZEN_BY="$pid"; return 0; fi
  rm -f "$f"; return 1
}

# Locked: pause the session when nothing uses it ($1 = live holder count).
_mb_sync_pause_if_idle() {
  [ "${1:-0}" -eq 0 ] || return 0
  [ "${MB_SYNC_LEGACY:-0}" = 1 ] && return 0          # pre-migration root: always on
  [ "${MB_SYNC_KEEP_ACTIVE:-0}" = 1 ] && return 0     # opt-out: keep sessions running
  mb_sync_frozen && return 0                          # freezer already paused it
  local i; i="$(mb_sync_info)" || return 0
  # Leave HALTED sessions unpaused so `simbr doctor` surfaces them honestly
  # rather than reading a paused session as healthy.
  if mb_sync_halted_status "${i##*|}"; then
    warn "sync session $MB_SYNC_NAME is halted (${i##*|}); left unpaused so it shows — $(mb_sync_halt_fix)"
    return 0
  fi
  case "$i" in
    active\|*) mb_mutagen sync pause "$MB_SYNC_NAME" >/dev/null 2>&1 \
                 && info "sync session $MB_SYNC_NAME paused (no command is using it)" ;;
  esac
}

mb_sync_halt_fix() {
  if [ "${MB_SYNC_KIND:-root}" = worktree ]; then echo "the next command using it recreates it (or: simbr sync restart)"
  else echo "recreate it: run \`mutagen sync terminate $MB_SYNC_NAME\`, and the next Mac command creates it again"; fi
}
mb_sync_halted_status() { case "$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')" in halted*) return 0 ;; esac; return 1; }

# Locked: terminate and recreate a halted WORKTREE session.
_mb_sync_recreate_halted_locked() {
  [ "$MB_SYNC_KIND" = worktree ] || return 1
  local i; i="$(mb_sync_info)" || return 1
  mb_sync_halted_status "${i##*|}" || return 0
  warn "sync session $MB_SYNC_NAME is halted (${i##*|}) — recreating it"
  mb_mutagen sync terminate "$MB_SYNC_NAME" >/dev/null 2>&1 || { err "could not terminate the halted $MB_SYNC_NAME"; return 1; }
  mb_sync_create
}

# Create the current target's session. Callers hold the session lock.
mb_sync_create() {
  [ -d "$MB_SYNC_ALPHA" ] || { err "sync source folder does not exist: $MB_SYNC_ALPHA"; return 1; }
  mb_sync_mkdir_beta "$MB_SYNC_BETA" || { err "could not create $MB_SYNC_BETA on the Mac"; return 1; }
  info "creating one-way sync $MB_SYNC_NAME: $MB_SYNC_ALPHA  ->  $MB_PROFILE:$MB_SYNC_BETA"
  local -a ig=(); local x; while IFS= read -r -d '' x; do ig+=("$x"); done < <(mb_sync_ignores)
  mb_mutagen sync create \
    --name "$MB_SYNC_NAME" \
    --sync-mode=one-way-replica \
    --watch-polling-interval="$MB_SYNC_POLL_INTERVAL" \
    "${ig[@]}" \
    "$MB_SYNC_ALPHA" "$(mb_sync_beta_url "$MB_SYNC_BETA")" >&2
}

# Locked body of acquire. Prints one word (created|recreated|resumed|active|
# frozen|retarget) on stdout; rc 11 = create failed, 12 = alpha mismatch or
# duplicate session name, 13 = halted and could not recreate, 14 = missing and
# MB_SYNC_NO_CREATE=1.
_mb_sync_acquire_locked() {
  local token="$1" kind_was="$2" me i rc=0
  if [ "$kind_was" = worktree ] && [ "$MB_SYNC_KIND" = root ] && ! mb_sync_root_legacy; then echo retarget; return 0; fi
  me="$(mb_sync_pid_start $$)" || me="-"
  _mb_sync_prune >/dev/null
  printf '%s %s %s %s\n' "$$" "$me" "$token" "$(date +%s)" >> "$(mb_sync_state holders)"
  _mb_sync_touch
  i="$(mb_sync_info)" || rc=$?
  case "$rc" in
    0) ;;
    1) if [ "${MB_SYNC_NO_CREATE:-0}" = 1 ]; then _mb_sync_drop "$token"; return 14; fi
       if mb_sync_create; then echo created; return 0; fi
       _mb_sync_drop "$token"; return 11 ;;
    3) err "more than one Mutagen session is named $MB_SYNC_NAME — terminate the extra one (mutagen sync list $MB_SYNC_NAME)"
       _mb_sync_drop "$token"; return 12 ;;
    *) warn "could not read sync session $MB_SYNC_NAME; trying it anyway"; echo active; return 0 ;;
  esac
  local state alpha wi status
  IFS='|' read -r state alpha wi status <<< "$i"
  if [ "$alpha" != "$MB_SYNC_ALPHA" ] && [ "$(cd "$alpha" 2>/dev/null && pwd -P)" != "$(cd "$MB_SYNC_ALPHA" 2>/dev/null && pwd -P)" ]; then
    err "sync session $MB_SYNC_NAME mirrors $alpha, not $MB_SYNC_ALPHA (two worktree names sanitise to the same session name?)"
    _mb_sync_drop "$token"; return 12
  fi
  if [ "$state" = active ] && mb_sync_halted_status "$status"; then
    if _mb_sync_recreate_halted_locked; then echo recreated; return 0; fi
    [ "$MB_SYNC_KIND" = worktree ] && { _mb_sync_drop "$token"; return 13; }
  fi
  case "$state" in
    paused)
      if mb_sync_frozen; then echo frozen; return 0; fi
      mb_mutagen sync resume "$MB_SYNC_NAME" >/dev/null 2>&1 || warn "could not resume sync session $MB_SYNC_NAME"
      echo resumed ;;
    *) echo active ;;
  esac
}

# Take a use of the session serving the current target (mb_sync_target first):
# create if missing, resume if paused. Caller flushes, runs, and calls
# mb_sync_release (with an EXIT trap backstop). rc 20 = Mutagen not installed.
mb_sync_acquire() {
  MB_SYNC_ACQUIRED=0 MB_SYNC_FROZEN=0 MB_SYNC_FROZE=0
  command -v mutagen >/dev/null 2>&1 || { warn "Mutagen is not installed (simbr setup installs it)"; return 20; }
  [ -n "${MB_SYNC_NAME:-}" ] || mb_sync_target
  local kind_was="$MB_SYNC_KIND" st rc tries=0
  MB_SYNC_TOKEN="t$$-$RANDOM$RANDOM"
  while :; do
    mb_sync_resolve
    [ "$MB_SYNC_LEGACY" = 1 ] && [ "$kind_was" = worktree ] \
      && info "the root sync session still mirrors worktrees (pre-migration) — using $MB_SYNC_NAME"
    st="$(mb_sync_locked _mb_sync_acquire_locked "$MB_SYNC_TOKEN" "$kind_was")"; rc=$?
    if [ "$st" = retarget ] && [ "$tries" -lt 1 ]; then tries=1; mb_sync_target "${MB_SYNC_TARGET_PATH:-$PWD}"; continue; fi
    break
  done
  [ "$rc" -eq 0 ] || return "$rc"
  MB_SYNC_ACQUIRED=1
  case "$st" in
    frozen)    MB_SYNC_FROZEN=1; warn "sync session $MB_SYNC_NAME is frozen by a publish/archive run (pid ${MB_SYNC_FROZEN_BY:-?}): this command sees the Mac copy as of that run's start" ;;
    resumed)   info "sync session $MB_SYNC_NAME resumed" ;;
    recreated) info "sync session $MB_SYNC_NAME was halted; recreated it" ;;
  esac
  return 0
}

# Give the use back; the last user out pauses the session. Idempotent.
mb_sync_release() {
  [ "${MB_SYNC_ACQUIRED:-0}" = 1 ] || return 0
  [ "${MB_SYNC_FROZE:-0}" = 1 ] && mb_sync_unfreeze
  MB_SYNC_ACQUIRED=0
  mb_sync_locked _mb_sync_release_locked "$MB_SYNC_TOKEN" || true
}
_mb_sync_release_locked() {
  _mb_sync_drop "$1"; _mb_sync_touch
  _mb_sync_pause_if_idle "$(_mb_sync_prune)"
}

mb_sync_strict() { [ "${MB_SYNC_KIND:-root}" = worktree ] || [ -n "${SIMBR_INTERFERENCE_FILE:-${MB_INTERFERENCE_FILE:-${GATE_INTERFERENCE_FILE:-}}}" ]; }

mb_sync_unavailable() {
  local rc="${1:-1}" note="${2:-}"
  if [ "$rc" -ne 20 ] && [ "${MB_SYNC_LENIENT:-0}" != 1 ] && mb_sync_strict; then
    [ "$note" = note ] && command -v mb_note_interference >/dev/null 2>&1 \
      && mb_note_interference "the source sync to the Mac is unavailable ($MB_SYNC_NAME could not be created or resumed, rc $rc)"
    die "sync session $MB_SYNC_NAME unavailable (rc $rc) — the Mac copy of $MB_SYNC_ALPHA may be stale; see: simbr sync status"
  fi
  warn "no sync session — the Mac may use STALE source. Start it: simbr sync start"
}

# Sync preamble for commands reading the Mac copy (`exec`, `ssh --sync`).
mb_sync_begin() {
  mb_sync_target
  local rc=0; mb_sync_acquire || rc=$?
  if [ "$rc" -eq 14 ]; then return 0; fi
  if [ "$rc" -ne 0 ]; then mb_sync_unavailable "$rc"; return 0; fi
  trap 'mb_sync_release' EXIT
  [ "$MB_SYNC_FROZEN" = 1 ] && return 0
  mb_sync_flush_ready && return 0
  if [ "${MB_SYNC_LENIENT:-0}" != 1 ] && mb_sync_strict; then
    die "sync flush failed for $MB_SYNC_NAME — not running on a stale Mac copy (check: simbr sync status)"
  fi
  warn "sync flush failed — the Mac may run on STALE files (check: simbr sync status)"
}

# Publish/archive runs: hold the session paused so the watch loop does not
# delete transient files written into tracked paths on the Mac.
mb_sync_freeze() { mb_sync_locked _mb_sync_freeze_locked && MB_SYNC_FROZE=1; }
_mb_sync_freeze_locked() {
  printf '%s %s\n' "$$" "$(mb_sync_pid_start $$ || echo -)" > "$(mb_sync_state freeze)"
  mb_mutagen sync pause "$MB_SYNC_NAME" >/dev/null 2>&1
}
mb_sync_unfreeze() { MB_SYNC_FROZE=0; mb_sync_locked _mb_sync_unfreeze_locked || true; }
_mb_sync_unfreeze_locked() {
  rm -f "$(mb_sync_state freeze)"
  local n; n="$(_mb_sync_prune)"
  if [ "$n" -gt 1 ] || [ "${MB_SYNC_LEGACY:-0}" = 1 ]; then
    mb_mutagen sync resume "$MB_SYNC_NAME" >/dev/null 2>&1 && info "sync session $MB_SYNC_NAME resumed after the publish/archive run"
  fi
}

# Flush the current session, retrying while it reconnects after a resume or boot,
# and automatically recreating a halted worktree session once.
mb_sync_flush_ready() {
  mb_mutagen sync flush "$MB_SYNC_NAME" >/dev/null 2>&1 && return 0
  local w="${MB_SYNC_READY_WAIT_S:-90}" s0 recreated=0 i; s0="$(date +%s)"
  warn "sync flush failed; waiting up to ${w}s for $MB_SYNC_NAME to connect ..."
  while :; do
    i="$(mb_sync_info 2>/dev/null)" || i=""
    if mb_sync_halted_status "${i##*|}"; then
      if [ "$MB_SYNC_KIND" = worktree ] && [ "$recreated" -eq 0 ]; then
        recreated=1
        mb_sync_locked _mb_sync_recreate_halted_locked || { err "could not recreate the halted $MB_SYNC_NAME"; return 1; }
        mb_mutagen sync flush "$MB_SYNC_NAME" >/dev/null 2>&1 && { info "sync session $MB_SYNC_NAME recreated after a halt; flushed."; return 0; }
      else
        err "sync session $MB_SYNC_NAME is halted (${i##*|}) — $(mb_sync_halt_fix)"
        return 1
      fi
    fi
    [ $(( $(date +%s) - s0 )) -lt "$w" ] || return 1
    sleep "${MB_SYNC_RETRY_S:-2}"
    mb_mutagen sync flush "$MB_SYNC_NAME" >/dev/null 2>&1 && { info "sync session $MB_SYNC_NAME connected; flushed."; return 0; }
  done
}

# Compare the live session's ignores / polling interval against current settings.
# rc 0 = in step (or no session), 1 = drift detected, 2 = config unreadable.
mb_sync_drift() {
  mb_sync_exists || return 0
  local want
  want="$(mb_sync_ignores | tr '\0' '\n')"
  mb_mutagen sync list "$(mb_sync_session)" --template '{{ json . }}' 2>/dev/null \
    | python3 -c '
import json, sys
want_lines = sys.argv[1].splitlines()
want_ign = [l[len("--ignore="):] for l in want_lines if l.startswith("--ignore=")]
want_vcs = "--ignore-vcs" in want_lines
want_poll = int(sys.argv[2])
try:
    s = json.load(sys.stdin)[0]
except Exception:
    print("could not read the live sync session configuration"); sys.exit(2)
ign = s.get("ignore") or {}
live = ign.get("paths") or []
live_vcs = bool(ign.get("vcs"))
live_poll = int((s.get("watch") or {}).get("pollingInterval") or 0)
out = []
missing = [p for p in want_ign if p not in live]
extra = [p for p in live if p not in want_ign]
if missing: out.append("missing ignores: " + " ".join(missing))
if extra: out.append("stale ignores: " + " ".join(extra))
if not missing and not extra and live != want_ign: out.append("ignore order differs (negations depend on order)")
if live_vcs != want_vcs: out.append(f"ignore-vcs: live {live_vcs}, want {want_vcs}")
if live_poll != want_poll: out.append(f"polling interval: live {live_poll}s, want {want_poll}s")
for o in out: print(o)
sys.exit(1 if out else 0)
' "$want" "$MB_SYNC_POLL_INTERVAL"
}
mb_sync_drift_fix() { [ "$MB_SYNC_KIND" = root ] && echo "simbr sync migrate" || echo "simbr sync restart"; }

mb_sync_start() {
  require_cmd mutagen
  if mb_sync_exists; then
    info "sync session $(mb_sync_session) already exists"
    local d rc=0
    d="$(mb_sync_drift)" || rc=$?
    if [ "$rc" -eq 1 ]; then
      warn "sync session $(mb_sync_session) predates the current sync settings:"
      printf '%s\n' "$d" | sed 's/^/    /' >&2
      warn "apply them with: $(mb_sync_drift_fix)"
    elif [ "$rc" -ne 0 ]; then
      warn "could not compare sync session $(mb_sync_session) with the current settings: $d"
    fi
  fi
  mb_ssh_ensure
  mb_sync_acquire || die "could not start sync session $MB_SYNC_NAME"
  info "waiting for $MB_SYNC_NAME to catch up (the first scan of a new session takes a while) ..."
  local rc=0; mb_sync_flush_ready || rc=$?
  mb_sync_release
  [ "$rc" -eq 0 ] || die "sync session $MB_SYNC_NAME did not flush"
  info "sync session $MB_SYNC_NAME is caught up"
}

mb_sync_flush() {
  require_cmd mutagen
  mb_sync_exists || [ "$MB_SYNC_KIND" = worktree ] || die "no sync session — run: simbr sync start"
  mb_ssh_ensure
  mb_sync_acquire || die "no usable sync session for $PWD"
  local rc=0
  if [ "$MB_SYNC_FROZEN" = 1 ]; then rc=1; else mb_sync_flush_ready || rc=$?; fi
  mb_sync_release
  return "$rc"
}

mb_sync_pause()  { mb_sync_exists || die "no sync session $MB_SYNC_NAME"; mb_sync_resolve; mb_sync_locked _mb_sync_pause_cmd; }
_mb_sync_pause_cmd() {
  local n; n="$(_mb_sync_prune)"
  [ "$n" -eq 0 ] || { warn "not pausing $MB_SYNC_NAME: $n command(s) are using it"; return 1; }
  [ "${MB_SYNC_LEGACY:-0}" = 1 ] && warn "pausing the pre-migration root session: worktree builds will resume it"
  mb_mutagen sync pause "$MB_SYNC_NAME" >/dev/null && info "paused $MB_SYNC_NAME"
}
mb_sync_where()  { printf '%s\n' "$(mac_path_for "$MB_SYNC_ALPHA")"; }
mb_sync_resume() { mb_sync_exists || die "no sync session $MB_SYNC_NAME"; mb_mutagen sync resume "$MB_SYNC_NAME" >/dev/null && info "resumed $MB_SYNC_NAME (it pauses again when the next command using it ends)"; }

# Every session of this profile:
#   "<name>\t<identifier>\t<active|paused>\t<status>\t<alpha>\t<wt-ignored|wt-mirrored>\t<Mac path>"
mb_sync_sessions() {
  local j wt_ign
  wt_ign="$(mb_sync_wt_ignore)"
  j="$(mb_mutagen sync list --template '{{ json . }}' 2>/dev/null)" || return 1
  printf '%s' "$j" | python3 -c '
import json, sys
root, wtign = sys.argv[1], sys.argv[2]
try:
    ss = json.load(sys.stdin) or []
except Exception:
    sys.exit(2)
for s in ss:
    n = s.get("name") or ""
    if n != root and not n.startswith(root + "--"):
        continue
    ign = (s.get("ignore") or {}).get("paths") or []
    print("\t".join([n, s.get("identifier", ""), "paused" if s.get("paused") else "active",
                     s.get("status", "") or "", (s.get("alpha") or {}).get("path", ""),
                     "wt-ignored" if (not wtign or wtign in ign) else "wt-mirrored",
                     (s.get("beta") or {}).get("path", "")]))
' "$(mb_sync_root_name)" "$wt_ign"
}

mb_sync_status() {
  local rows; rows="$(mb_sync_sessions)" || { warn "could not list the Mutagen sessions"; return 1; }
  if [ -z "$rows" ]; then warn "no sync session ($(mb_sync_root_name)); the next Mac command creates it"; return 1; fi
  local now; now="$(date +%s)"
  if mb_sync_root_legacy; then
    printf 'mode: legacy — %s still mirrors every worktree and stays on (apply: simbr sync migrate)\n' "$(mb_sync_root_name)"
  else
    printf 'mode: selective — one session per tree, resumed for a command and paused when none uses it\n'
  fi
  printf '%-44s %-7s %-22s %-5s %-9s %s  ->  %s\n' SESSION STATE MUTAGEN USERS LAST-USE FOLDER MAC
  local n id state st alpha wi beta last ago
  while IFS=$'\t' read -r n id state st alpha wi beta; do
    last="$(cat "$(mb_sync_state last "$n")" 2>/dev/null)"
    case "$last" in ''|*[!0-9]*) ago="-" ;; *) ago="$(( (now - last) / 60 ))m ago" ;; esac
    printf '%-44s %-7s %-22s %-5s %-9s %s  ->  %s\n' "$n" "$state" "$st" "$(mb_sync_holder_count "$n")" "$ago" "$alpha" "$MB_PROFILE:$beta"
  done <<< "$rows"
}

# Terminate sessions of deleted worktrees (Mac copies are left for reclaim-disk)
# and pause any session left active with zero live users.
mb_sync_gc() {
  command -v mutagen >/dev/null 2>&1 || return 0
  local rows; rows="$(mb_sync_sessions)" || return 0
  [ -n "$rows" ] || return 0
  local legacy=0 wt_rel; wt_rel="$(mb_sync_wt_rel)"
  mb_sync_root_legacy && legacy=1
  local saved_name="${MB_SYNC_NAME:-}" saved_kind="${MB_SYNC_KIND:-}" saved_legacy="${MB_SYNC_LEGACY:-0}"
  local n id state st alpha wi beta
  while IFS=$'\t' read -r n id state st alpha wi beta; do
    MB_SYNC_NAME="$n"
    if [ "$n" != "$(mb_sync_root_name)" ]; then
      MB_SYNC_KIND=worktree MB_SYNC_LEGACY=0
      if [ -n "$wt_rel" ]; then
        case "$alpha" in "$MB_LOCAL_ROOT/$wt_rel"/?*) ;; *) continue ;; esac
      fi
      if [ ! -e "$alpha" ]; then
        mb_sync_locked _mb_sync_gc_terminate "$id" "$alpha" || true
        continue
      fi
    else
      MB_SYNC_KIND=root MB_SYNC_LEGACY="$legacy"
    fi
    [ "$state" = active ] || continue
    mb_sync_locked _mb_sync_gc_idle || true
  done <<< "$rows"
  MB_SYNC_NAME="$saved_name" MB_SYNC_KIND="$saved_kind" MB_SYNC_LEGACY="$saved_legacy"
}
_mb_sync_gc_terminate() {
  [ -e "$2" ] && return 0
  mb_mutagen sync terminate "$1" >/dev/null 2>&1 || { warn "could not terminate $MB_SYNC_NAME"; return 1; }
  rm -f "$(mb_sync_state holders)" "$(mb_sync_state last)" "$(mb_sync_state freeze)"
  info "sync gc: terminated $MB_SYNC_NAME (worktree $2 is gone from this PC; its Mac copy is left for reclaim-disk)"
}
_mb_sync_gc_idle() { _mb_sync_pause_if_idle "$(_mb_sync_prune)"; }

mb_sync_stop() {
  mb_sync_exists || return 0
  mb_mutagen sync terminate "$(mb_sync_session)"
  rm -f "$(mb_sync_state holders)" "$(mb_sync_state freeze)"
}

# Pause all active idle sessions of this profile (used by `simbr stop`).
mb_sync_pause_all_idle() {
  command -v mutagen >/dev/null 2>&1 || return 0
  mb_sync_gc >/dev/null 2>&1 || true
}

# --- Migration -----------------------------------------------------------------
# Optional external guard hook before recreating the root session: set
# MB_SYNC_MIGRATE_GUARD=<executable> (or `[sync] migrate_guard` in user
# ~/.simbr/config.toml — NEVER loaded from repo `.simbr.toml`). Silent when unset.
mb_sync_migrate_guard() {
  local guard="${MB_SYNC_MIGRATE_GUARD:-$(cfg_user_or sync.migrate_guard "")}"
  [ -n "$guard" ] || return 0
  "$guard" "$MB_SYNC_NAME"
}

# Recreate the root session with current ignores/settings. Idempotent.
mb_sync_migrate() {
  require_cmd mutagen
  mb_sync_target "$MB_LOCAL_ROOT"
  if ! mb_sync_exists; then
    info "no root sync session ($MB_SYNC_NAME) — nothing to migrate; the next Mac command creates it with the current settings"
    return 0
  fi
  local d rc=0; d="$(mb_sync_drift)" || rc=$?
  case "$rc" in
    0) info "$MB_SYNC_NAME already has the current settings — nothing to migrate"
       mb_sync_locked _mb_sync_gc_idle || true
       return 0 ;;
    1) ;;
    *) err "could not read $MB_SYNC_NAME's configuration: $d"; return 1 ;;
  esac
  mb_sync_migrate_guard || return 1
  info "$MB_SYNC_NAME differs from the current settings:"; printf '%s\n' "$d" | sed 's/^/    /' >&2
  mb_ssh_ensure
  mb_sync_locked _mb_sync_recreate_locked || return 1
  info "waiting for the recreated $MB_SYNC_NAME to catch up ..."
  mb_sync_flush_ready || { err "$MB_SYNC_NAME was recreated but has not flushed yet; check: simbr sync status"; return 1; }
  MB_SYNC_LEGACY=0
  mb_sync_locked _mb_sync_gc_idle || true
  info "migrated: $MB_SYNC_NAME updated to current settings (Mac copies untouched)"
}
_mb_sync_recreate_locked() {
  local n; n="$(_mb_sync_prune)"
  if [ "$n" -gt 0 ]; then
    err "refusing: $n command(s) are using $MB_SYNC_NAME right now (pids: $(awk '{print $1}' "$(mb_sync_state holders)" | tr '\n' ' ')) — re-run when they end"
    return 1
  fi
  info "terminating $MB_SYNC_NAME to recreate it with the current settings"
  mb_mutagen sync terminate "$MB_SYNC_NAME" >/dev/null || { err "could not terminate $MB_SYNC_NAME"; return 1; }
  mb_sync_create
}

mb_sync_restart() {
  require_cmd mutagen
  if [ "$MB_SYNC_KIND" = root ]; then mb_sync_migrate; return; fi
  mb_ssh_ensure
  if mb_sync_exists; then
    mb_sync_locked _mb_sync_recreate_locked || die "could not recreate $MB_SYNC_NAME"
  else
    mb_sync_locked mb_sync_create || die "could not create $MB_SYNC_NAME"
  fi
  mb_sync_flush_ready >/dev/null && info "sync session $MB_SYNC_NAME recreated and caught up"
  mb_sync_locked _mb_sync_gc_idle || true
}

# Narrow reverse channel: pull specific Mac-side outputs back to the local
# source-of-truth checkout (worktree-aware: pulls from that worktree's Mac copy
# into that worktree, never clobbering the main checkout). Trailing slash =
# directory contents (additive rsync, no --delete); no trailing slash = file.
mb_pull() {
  require_cmd rsync
  local p src dst ok=0 lroot lreal mroot dparent dreal
  lroot="$(mb_tree_root_for "$PWD")"; mroot="$(mac_path_for "$lroot")"
  lreal="$(cd "$lroot" 2>/dev/null && pwd -P)" || lreal="${lroot%/}"
  [ "$lroot" = "$MB_LOCAL_ROOT" ] || info "pulling into worktree $lroot"
  for p in "$@"; do
    if ! mb_safe_relpath --allow-trailing-slash "$p"; then
      err "refusing unsafe reverse-pull path '$p' (must be a clean workspace-relative path without '..' or leading '/')"
      return 1
    fi
    src="$mroot/$p"; dst="$lroot/$p"
    case "$p" in
      */)
        mkdir -p "$dst"
        dreal="$(cd "$dst" 2>/dev/null && pwd -P)" || { err "cannot resolve pull target $dst"; return 1; }
        case "$dreal/" in "$lreal/"*) ;; *) err "refusing reverse-pull outside checkout ($dreal)"; return 1 ;; esac
        if rsync -az "$MB_PROFILE:${src%/}/" "$dst" 2>/dev/null; then
          info "pulled $p"; ok=$((ok+1))
        else
          warn "reverse-pull skipped (not produced?): $p"
        fi ;;
      *)
        dparent="$(dirname "$dst")"
        mkdir -p "$dparent"
        dreal="$(cd "$dparent" 2>/dev/null && pwd -P)" || { err "cannot resolve pull target $dparent"; return 1; }
        case "$dreal/" in "$lreal/"*) ;; *) err "refusing reverse-pull outside checkout ($dreal)"; return 1 ;; esac
        if [ -L "$dst" ]; then err "refusing reverse-pull over symlink ($dst)"; return 1; fi
        if rsync -az "$MB_PROFILE:$src" "$dst" 2>/dev/null; then
          info "pulled $p"; ok=$((ok+1))
        else
          warn "reverse-pull skipped (not produced?): $p"
        fi ;;
    esac
  done
  return 0
}
