#!/usr/bin/env bash
# Simbr — shared shell library.
# Sourced by bin/simbr and the generated shims. Not executed directly.

# --- Paths -------------------------------------------------------------------
# CWD-based profile auto-select. When MB_PROFILE is NOT already set in the
# environment, pick the profile whose workspace.local_root contains $PWD, by
# scanning every ~/.simbr[-*] config home. This makes the CURRENT DIRECTORY
# authoritative for which Mac checkout a command targets — so multiple parallel
# checkouts (each with its own Simbr profile) route correctly in ANY shell,
# including non-interactive subshells, scripts, and editor tasks. An explicit
# MB_PROFILE/MB_HOME in the environment always wins, and if nothing matches we
# fall through to `default` — so single-workspace setups are unaffected.
if [ -z "${MB_PROFILE:-}" ]; then
  _mb_cwd="$(pwd -P 2>/dev/null || pwd)"
  _mb_best_root="" _mb_best_home=""
  for _mb_h in "$HOME/.simbr" "$HOME"/.simbr-*; do
    [ -f "$_mb_h/config.toml" ] || continue
    _mb_root="$(sed -n 's/^[[:space:]]*local_root[[:space:]]*=[[:space:]]*//p' "$_mb_h/config.toml" 2>/dev/null | head -1 | sed 's/[[:space:]]*#.*$//' | tr -d '"'\''' | sed 's/[[:space:]]*$//')"
    case "$_mb_root" in "~"/*) _mb_root="$HOME/${_mb_root#"~"/}" ;; "~") _mb_root="$HOME" ;; esac
    _mb_root="${_mb_root%/}"
    [ -n "$_mb_root" ] || continue
    # $PWD must equal local_root or sit beneath it (trailing-slash guard avoids
    # /projects/app matching /projects/app2).
    case "$_mb_cwd/" in
      "$_mb_root"/*)
        # Prefer the LONGEST matching root (most specific workspace wins).
        if [ "${#_mb_root}" -gt "${#_mb_best_root}" ]; then
          _mb_best_root="$_mb_root"; _mb_best_home="$_mb_h"
        fi ;;
    esac
  done
  if [ -n "$_mb_best_home" ]; then
    MB_HOME="$_mb_best_home"
    case "$_mb_best_home" in
      "$HOME/.simbr")   MB_PROFILE="default" ;;
      *)                MB_PROFILE="${_mb_best_home##*/.simbr-}" ;;
    esac
    export MB_HOME MB_PROFILE
  fi
  unset _mb_cwd _mb_best_root _mb_best_home _mb_h _mb_root
fi
: "${MB_HOME:=$HOME/.simbr}"
# MB_ROOT is the installed project root (set by the caller; fall back to repo layout).
: "${MB_ROOT:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
: "${MB_CONFIG:=$MB_HOME/config.toml}"
: "${MB_SSH_CONFIG:=$MB_HOME/ssh_config}"
: "${MB_PROFILE:=default}"          # which [mac.<profile>] block to use
: "${MB_MAC_STATE_DIR:=.simbr}"     # relative to $HOME on the Mac (claims/, trash/)

# Track whether project-overridable knobs came from the environment so an
# explicit env var always beats both ~/.simbr/config.toml and <repo>/.simbr.toml.
_MB_WT_REL_FROM_ENV=0;        [ -n "${MB_WORKTREES_REL:-}" ]       && _MB_WT_REL_FROM_ENV=1
_MB_BUILD_DIRS_FROM_ENV=0;    [ -n "${MB_BUILD_DIRS:-}" ]          && _MB_BUILD_DIRS_FROM_ENV=1
_MB_MIRROR_DIRS_FROM_ENV=0;   [ -n "${MB_MIRROR_BUILD_DIRS:-}" ]   && _MB_MIRROR_DIRS_FROM_ENV=1
_MB_MAKE_DIR_FROM_ENV=0;      [ -n "${MB_MAKE_DIR:-}" ]            && _MB_MAKE_DIR_FROM_ENV=1
_MB_ANDROID_TGT_FROM_ENV=0;   [ -n "${MB_ANDROID_TARGET:-}" ]      && _MB_ANDROID_TGT_FROM_ENV=1
: "${MB_WORKTREES_REL:=.worktrees}"
: "${MB_BUILD_DIRS:=.build mobile/.build}"
: "${MB_MIRROR_BUILD_DIRS:=.build build mobile/.build mobile/shared/build mobile/android/app/build}"

# Ensure ~/.local/bin (where get.sh links `simbr` and `simbr setup`
# installs Mutagen) is on PATH, so simbr finds mutagen / rsync / itself
# regardless of the user's interactive shell PATH.
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH";; esac

# --- Logging -----------------------------------------------------------------
if [ -t 2 ]; then
  _C_RED=$'\033[0;31m'; _C_GRN=$'\033[0;32m'; _C_YLW=$'\033[1;33m'
  _C_CYN=$'\033[0;36m'; _C_DIM=$'\033[2m'; _C_NC=$'\033[0m'
else
  _C_RED=; _C_GRN=; _C_YLW=; _C_CYN=; _C_DIM=; _C_NC=
fi
log()  { printf '%s[simbr]%s %s\n'        "$_C_CYN" "$_C_NC" "$*" >&2; }
info() { printf '%s[simbr]%s %s\n'        "$_C_GRN" "$_C_NC" "$*" >&2; }
warn() { printf '%s[simbr:warn]%s %s\n'   "$_C_YLW" "$_C_NC" "$*" >&2; }
err()  { printf '%s[simbr:error]%s %s\n'  "$_C_RED" "$_C_NC" "$*" >&2; }
die()  { err "$*"; exit 1; }

require_cmd() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

expand_tilde() { case "$1" in "~"/*) printf '%s\n' "$HOME/${1#"~"/}";; *) printf '%s\n' "$1";; esac; }

# --- Config ------------------------------------------------------------------
# User config (~/.simbr/config.toml) holds machine-local pairing settings.
# Optional repo-level project config (<workspace.local_root>/.simbr.toml) holds
# team-shared settings (worktrees_dir, sync.extra_ignores, reverse_pull, disk).
# Precedence: environment > user config > project .simbr.toml > built-in default.
cfg() { # cfg <dotted.key>  -> value on stdout, exit 3 if missing
  [ -f "$MB_CONFIG" ] || die "no config at $MB_CONFIG — run: simbr init"
  python3 "$MB_ROOT/lib/cfg.py" "$MB_CONFIG" "$1"
}
# Locate the active project `.simbr.toml`. When running inside a worktree under
# MB_LOCAL_ROOT, prefer the worktree's own `.simbr.toml` (walking up from $PWD
# to $MB_LOCAL_ROOT) so branch-local config edits take effect before merge, then
# fall back to $MB_LOCAL_ROOT/.simbr.toml.
mb_project_config_file() {
  if [ -n "${MB_PROJECT_CONFIG:-}" ]; then
    [ -f "$MB_PROJECT_CONFIG" ] && printf '%s\n' "$MB_PROJECT_CONFIG" && return 0
    return 1
  fi
  local root="${MB_LOCAL_ROOT%/}"
  if [ -n "$root" ]; then
    local d="$PWD"
    case "$d" in
      "$root"|"$root"/*)
        while :; do
          if [ -f "$d/.simbr.toml" ]; then printf '%s\n' "$d/.simbr.toml"; return 0; fi
          [ "$d" = "$root" ] && break
          local parent="${d%/*}"; [ -z "$parent" ] && parent="/"
          [ "$parent" = "$d" ] && break
          d="$parent"
        done
        ;;
    esac
    [ -f "$root/.simbr.toml" ] && { printf '%s\n' "$root/.simbr.toml"; return 0; }
  fi
  return 1
}
# Validate a repo-relative path from config (e.g., worktrees_dir, build_dirs,
# reverse_pull entries). Rejects absolute paths, `.`/`..` traversal segments,
# tildes, newlines, and shell metacharacters so untrusted `.simbr.toml` files
# can never escape the workspace root.
# Usage: mb_safe_relpath [--allow-trailing-slash] <path>
mb_safe_relpath() {
  local allow_slash=0 p
  if [ "${1:-}" = "--allow-trailing-slash" ]; then allow_slash=1; shift; fi
  p="${1:-}"
  [ -n "$p" ] || return 1
  # Reject newlines / CR / control / shell metacharacters / globbing
  case "$p" in
    *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
    /*|~*|*'$'*|*'`'*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*'('*|*')'*|*"'"*|*'"'*|*'\\'*|*'['*|*']'*|*'?'*|*'*'*) return 1 ;;
  esac
  if [ "$allow_slash" -eq 1 ]; then p="${p%/}"; [ -n "$p" ] || return 1; fi
  case "$p" in */) return 1 ;; esac
  # Reject empty, `.`, or `..` path segments anywhere in the path.
  local rest="$p" seg
  while :; do
    case "$rest" in
      */*) seg="${rest%%/*}"; rest="${rest#*/}" ;;
      *)   seg="$rest"; rest="" ;;
    esac
    case "$seg" in ''|.|..) return 1 ;; esac
    [ -n "$rest" ] || break
  done
  return 0
}

# Explicit allowlist of keys that a repo-committed `.simbr.toml` may supply.
# Sensitive machine/auth/execution keys (`mac.*`, `transport.*`, `shims.*`,
# `sync.migrate_guard`, etc.) are NEVER read from `.simbr.toml`.
mb_project_key_allowed() {
  case "$1" in
    workspace.worktrees_dir|workspace.make_dir|\
    sync.extra_ignores|\
    disk.build_dirs|disk.mirror_build_dirs|disk.reclaim_hint|\
    android.default_target|android.env_file|android.env_keys|\
    make.*|reverse_pull.*) return 0 ;;
    *) return 1 ;;
  esac
}

# Read ONLY from the user's machine-local config (~/.simbr/config.toml), never
# from a repository's `.simbr.toml`. Use for all auth/transport/exec keys.
cfg_user_or() {
  local v
  if [ -f "$MB_CONFIG" ] && v="$(python3 "$MB_ROOT/lib/cfg.py" "$MB_CONFIG" "$1" 2>/dev/null)"; then
    printf '%s' "$v"; return 0
  fi
  printf '%s' "$2"
}
cfg_project() { # cfg_project <dotted.key> -> value from active .simbr.toml (allowlisted keys only)
  mb_project_key_allowed "$1" || return 3
  local pf; pf="$(mb_project_config_file)" || return 3
  python3 "$MB_ROOT/lib/cfg.py" "$pf" "$1"
}
cfg_or() {
  local v
  if [ -f "$MB_CONFIG" ] && v="$(python3 "$MB_ROOT/lib/cfg.py" "$MB_CONFIG" "$1" 2>/dev/null)"; then
    printf '%s' "$v"; return 0
  fi
  if mb_project_key_allowed "$1" && v="$(cfg_project "$1" 2>/dev/null)"; then
    printf '%s' "$v"; return 0
  fi
  printf '%s' "$2"
}
# Emit list values one item per line; merges project .simbr.toml then user config
# when <mode> is "merge", else uses user-overrides-project precedence.
cfg_lines() { # cfg_lines <dotted.key> [merge]
  local key="$1" mode="${2:-override}" pf=""
  if mb_project_key_allowed "$key"; then
    pf="$(mb_project_config_file 2>/dev/null || true)"
  fi
  if [ "$mode" = "merge" ]; then
    [ -n "$pf" ] && [ -f "$pf" ] && python3 "$MB_ROOT/lib/cfg.py" --lines "$pf" "$key" 2>/dev/null || true
    [ -f "$MB_CONFIG" ] && python3 "$MB_ROOT/lib/cfg.py" --lines "$MB_CONFIG" "$key" 2>/dev/null || true
    return 0
  fi
  if [ -f "$MB_CONFIG" ] && python3 "$MB_ROOT/lib/cfg.py" --lines "$MB_CONFIG" "$key" 2>/dev/null; then
    return 0
  fi
  [ -n "$pf" ] && [ -f "$pf" ] && python3 "$MB_ROOT/lib/cfg.py" --lines "$pf" "$key" 2>/dev/null || return 3
}

# Populate MB_* from the active profile + workspace (+ allowlisted .simbr.toml keys).
# Call once per command.
load_profile() {
  local p="mac.$MB_PROFILE"
  MB_HOST="$(cfg "$p.host")"            || die "config missing $p.host"
  MB_USER="$(cfg_user_or "$p.user" "simbr")"
  MB_SSH_PORT="$(cfg_user_or "$p.ssh_port" 22)"
  MB_IDENTITY="$(expand_tilde "$(cfg_user_or "$p.identity" "$MB_HOME/id_ed25519")")"
  MB_MAC_WS="$(expand_tilde "$(cfg "$p.mac_workspace")")" || die "config missing $p.mac_workspace"
  MB_MAC_WS="${MB_MAC_WS%/}"
  MB_ADB_PORT="$(cfg_user_or "$p.adb_port" 5037)"
  MB_LOCAL_ROOT="$(expand_tilde "$(cfg workspace.local_root)")" || die "config missing workspace.local_root"
  MB_LOCAL_ROOT="${MB_LOCAL_ROOT%/}"
  MB_NAME="$(cfg workspace.name)"       || die "config missing workspace.name"
  MB_MAC_PROJECT="$MB_MAC_WS/$MB_NAME"  # synced working copy on the Mac

  local _v _d
  if [ "${_MB_WT_REL_FROM_ENV:-0}" != "1" ]; then
    _v="$(cfg_or workspace.worktrees_dir "")"
    if [ -n "$_v" ]; then
      mb_safe_relpath "$_v" || die "unsafe workspace.worktrees_dir '$_v' (must be a clean relative path without '..' or leading '/')"
      MB_WORKTREES_REL="$_v"
    fi
  else
    mb_safe_relpath "$MB_WORKTREES_REL" || die "unsafe MB_WORKTREES_REL '$MB_WORKTREES_REL'"
  fi
  if [ "${_MB_MAKE_DIR_FROM_ENV:-0}" != "1" ]; then
    _v="$(cfg_or workspace.make_dir "")"
    if [ -n "$_v" ]; then
      mb_safe_relpath "$_v" || die "unsafe workspace.make_dir '$_v'"
      MB_MAKE_DIR="$_v"
    else
      MB_MAKE_DIR=""
    fi
  elif [ -n "${MB_MAKE_DIR:-}" ]; then
    mb_safe_relpath "$MB_MAKE_DIR" || die "unsafe MB_MAKE_DIR '$MB_MAKE_DIR'"
  fi
  if [ "${_MB_BUILD_DIRS_FROM_ENV:-0}" != "1" ]; then
    _v="$(cfg_or disk.build_dirs "")"
    [ -n "$_v" ] && MB_BUILD_DIRS="$_v"
  fi
  for _d in $MB_BUILD_DIRS; do
    mb_safe_relpath "$_d" || die "unsafe disk.build_dirs entry '$_d' (must be a clean relative path)"
  done
  if [ "${_MB_MIRROR_DIRS_FROM_ENV:-0}" != "1" ]; then
    _v="$(cfg_or disk.mirror_build_dirs "")"
    [ -n "$_v" ] && MB_MIRROR_BUILD_DIRS="$_v"
  fi
  for _d in $MB_MIRROR_BUILD_DIRS; do
    mb_safe_relpath "$_d" || die "unsafe disk.mirror_build_dirs entry '$_d' (must be a clean relative path)"
  done
  if [ "${_MB_ANDROID_TGT_FROM_ENV:-0}" != "1" ]; then
    MB_ANDROID_TARGET="$(cfg_or android.default_target "")"
  fi
  _v="$(cfg_or disk.reclaim_hint "")"
  [ -n "$_v" ] && [ -z "${MB_DISK_RECLAIM_HINT_SET:-}" ] && MB_DISK_RECLAIM_HINT="$_v"
}

# --- SSH over the warm ControlMaster ----------------------------------------
# All subsystems reuse ONE authenticated multiplexed connection. We rely on the
# alias `default` (Host block in ~/.simbr/ssh_config, Include'd from
# ~/.ssh/config by `simbr init`). Using the alias — not `ssh -F` — means
# Mutagen and scrcpy, which call plain `ssh`, share the same master + identity.
mb_ssh()    { ssh "$MB_PROFILE" "$@"; }
mb_ssh_tt() { ssh -tt "$MB_PROFILE" "$@"; }

# Ensure the master is up; cheap no-op if already alive (ControlPersist).
# Closes lock fds (8, 9) and stdin so the background ControlPersist master
# daemon NEVER inherits a build or sync flock or swallows caller input.
mb_ssh_ensure() {
  ssh -O check "$MB_PROFILE" </dev/null 2>/dev/null && return 0
  log "opening SSH master to $MB_USER@$MB_HOST:$MB_SSH_PORT ..."
  ssh -fN "$MB_PROFILE" 8>&- 9>&- </dev/null && return 0
  command -v mb_note_interference >/dev/null 2>&1 && mb_note_interference "could not reach the Mac over SSH"
  die "could not open SSH master (run: simbr doctor)"
}

# Guard against Mac-side per-user process exhaustion. macOS caps processes per uid
# at kern.maxprocperuid; once you hit it, every fork() fails with "Resource
# temporarily unavailable" and a build dies opaquely mid-stream. Leaky dev helpers
# are the usual cause — e.g. a `socat ...,fork` forwarder whose half-open
# children never exit, or stuck `upload-symbols` dSYM uploaders piling up.
#
# Best-effort, never blocks the build: query the count cheaply, and at >=80%
# reap only OBVIOUSLY-orphaned leftovers (reparented to launchd, ppid 1 — their
# real parent is already gone, so they are safe to kill), then warn with an
# actionable recovery hint if a live leaker is still climbing.
mb_check_proc_pressure() {
  local out n max pct
  _mb_proc_snapshot() {
    mb_ssh 'uid=$(id -u); m=$(sysctl -n kern.maxprocperuid 2>/dev/null || echo 0); \
            c=$(ps -o pid= -u "$uid" 2>/dev/null | wc -l | tr -d " "); \
            printf "%s %s" "${c:-0}" "${m:-0}"' </dev/null 2>/dev/null
  }
  out="$(_mb_proc_snapshot)" || { unset -f _mb_proc_snapshot; return 0; }
  n="${out%% *}"; max="${out##* }"
  case "$n$max" in ''|*[!0-9]*) unset -f _mb_proc_snapshot; return 0;; esac
  [ "$max" -gt 0 ] || { unset -f _mb_proc_snapshot; return 0; }
  pct=$(( n * 100 / max ))
  [ "$pct" -lt 80 ] && { unset -f _mb_proc_snapshot; return 0; }

  warn "Mac process pressure: $n/$max ($pct%) of your per-user limit (kern.maxprocperuid)."
  warn "Reaping orphaned dev-helper leftovers (leaked socat relays / stuck upload-symbols) ..."
  mb_ssh 'u=$(id -u); pkill -U "$u" -P 1 -x socat 2>/dev/null; \
          pkill -U "$u" -P 1 -x upload-symbols 2>/dev/null; true' </dev/null >/dev/null 2>&1 || true

  out="$(_mb_proc_snapshot)"; unset -f _mb_proc_snapshot
  n="${out%% *}"; max="${out##* }"
  case "$n$max" in ''|*[!0-9]*) return 0;; esac
  pct=$(( n * 100 / max ))
  if [ "$pct" -ge 90 ]; then
    warn "Still high: $n/$max ($pct%). A LIVE process is leaking children (e.g. a running 'socat ...,fork' forwarder)."
    warn "  Inspect:  simbr ssh \"ps -o comm= -u \\\$(id -u) | sed 's#.*/##' | sort | uniq -c | sort -rn | head\""
    warn "  Recover:  simbr ssh 'killall -9 socat upload-symbols'"
  else
    info "Reaped orphaned leftovers — Mac process count now $n/$max ($pct%)."
  fi
}

# --- Device ownership claims -------------------------------------------------
# A claim is a tiny TTL'd marker file on the MAC ($HOME/$MB_MAC_STATE_DIR/claims/,
# shared across all local profiles/worktrees targeting this Mac) recording that
# a simulator or emulator is IN USE. Simbr writes one automatically whenever it
# hands a device to you (run-*/relaunch-* targets, `simbr ios`, `simbr android`)
# and refreshes it on each subsequent touch. Reclamation skips any device with a
# live claim, whoever owns it. Claims expire after MB_CLAIM_TTL_SEC (default 2h)
# so a crashed session can never permanently pin the Mac's RAM.
#
# Format: $HOME/$MB_MAC_STATE_DIR/claims/<device-id>.claim -> "<epoch>\t<owner>\t<kind>"
: "${MB_CLAIM_TTL_SEC:=7200}"          # 2h; refreshed on every touch

# Stable across invocations (no pid): a later `simbr ios --stop` in the same
# workspace releases what an earlier `simbr make run-ios` took. Overridable via
# MB_CLAIM_OWNER for external scripts or CI runners.
mb_claim_owner() {
  if [ -n "${MB_CLAIM_OWNER:-}" ]; then printf '%s' "$MB_CLAIM_OWNER"; return; fi
  printf '%s@%s' "$MB_PROFILE" "$(hostname -s 2>/dev/null || echo host)"
}

# Whitelist device IDs (simulator UDIDs / adb serials) before passing over SSH.
mb_safe_ids() {
  local id out=""
  for id in "$@"; do
    case "$id" in
      ''|.|..|.*|*[!A-Za-z0-9._-]*) warn "ignoring malformed device id: $id" ;;
      *) out="$out $id" ;;
    esac
  done
  printf '%s' "${out# }"
}

# Duplicate-only floor: given sorted same-platform unclaimed devices, print all
# but the last one so a single warm simulator stays booted for fast rebuilds.
mb_duplicate_devices() {
  local out=""
  while [ $# -gt 1 ]; do out="$out $1"; shift; done
  printf '%s' "${out# }"
}

# Leave-as-found decision for a non-interactive build: given booted device sets
# sampled BEFORE and AFTER it (newline-separated, sorted), print the devices
# THIS build booted minus one survivor.
mb_build_sweep_targets() {
  local before="$1" after="$2" new
  new="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") 2>/dev/null)"
  [ -n "$new" ] || return 0
  # shellcheck disable=SC2086 # ids are whitelist-validated and must word-split
  mb_duplicate_devices $new
}

# Orphaned dev helpers (reparented to launchd, ppid 1) belong to no session.
mb_reap_orphan_helpers() {
  mb_ssh 'set +e; u=$(id -u)
          pkill -U "$u" -P 1 -x socat 2>/dev/null
          pkill -U "$u" -P 1 -x upload-symbols 2>/dev/null
          true' </dev/null >/dev/null 2>&1 || true
}

# mb_device_claim <ios|android> <device-id>...   Atomic write; idempotent; refreshes TTL.
mb_device_claim() {
  local kind="$1"; shift
  case "$kind" in ios|android) ;; *) return 0;; esac
  local ids; ids="$(mb_safe_ids "$@")"
  [ -n "$ids" ] || return 0
  local owner; owner="$(mb_claim_owner)"
  # shellcheck disable=SC2086 # ids are whitelist-validated and must word-split
  mb_ssh "MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_CK=$(printf '%q' "$kind") MB_CO=$(printf '%q' "$owner") bash -s $ids" <<'REMOTE' >/dev/null 2>&1 || true
set +e
d="$HOME/${MB_STATE:-.simbr}/claims"; mkdir -p "$d" 2>/dev/null
for id in "$@"; do
  case "$id" in ''|.|..|.*|*[!A-Za-z0-9._-]*) continue;; esac
  printf '%s\t%s\t%s\n' "$(date +%s)" "${MB_CO:-?}" "${MB_CK:-?}" > "$d/$id.claim.tmp.$$" \
    && mv -f "$d/$id.claim.tmp.$$" "$d/$id.claim"
done
REMOTE
}

# mb_device_release <device-id>...  (no args = release every claim this workspace owns)
mb_device_release() {
  local owner; owner="$(mb_claim_owner)"
  if [ $# -eq 0 ]; then
    mb_ssh "MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_CO=$(printf '%q' "$owner") bash -s" <<'REMOTE' >/dev/null 2>&1 || true
set +e
d="$HOME/${MB_STATE:-.simbr}/claims"; [ -d "$d" ] || exit 0
for f in "$d"/*.claim; do
  [ -f "$f" ] || continue
  o=$(awk -F'\t' 'NR==1{print $2}' "$f" 2>/dev/null)
  [ "$o" = "${MB_CO:-?}" ] && rm -f "$f" 2>/dev/null
done
REMOTE
    return 0
  fi
  local ids; ids="$(mb_safe_ids "$@")"
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086 # ids are whitelist-validated and must word-split
  mb_ssh "MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") bash -s $ids" <<'REMOTE' >/dev/null 2>&1 || true
set +e
d="$HOME/${MB_STATE:-.simbr}/claims"
for id in "$@"; do
  case "$id" in ''|.|..|.*|*[!A-Za-z0-9._-]*) continue;; esac
  rm -f "$d/$id.claim" 2>/dev/null
done
REMOTE
}

# Claim whatever devices of <kind> are live right now.
mb_claim_active_devices() {
  local kind="$1" ids
  case "$kind" in
    ios)     ids="$(mb_ssh 'xcrun simctl list devices booted 2>/dev/null | grep -oE "[0-9A-Fa-f-]{36}"' </dev/null 2>/dev/null)" ;;
    android) ids="$(mb_ssh 'ADB=$(command -v adb 2>/dev/null || echo /opt/homebrew/bin/adb); \
                            [ -x "$ADB" ] && "$ADB" devices 2>/dev/null | awk "\$2==\"device\" && \$1 ~ /^emulator-/ {print \$1}"' </dev/null 2>/dev/null)" ;;
    *) return 0 ;;
  esac
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  mb_device_claim "$kind" $ids
}

# Claim the live device of <kind> ONLY when there is exactly one of them, so a
# no-build relaunch never pins an entire pile-up of stray simulators.
mb_claim_sole_active_device() {
  local kind="$1" ids n
  case "$kind" in
    ios)     ids="$(mb_ssh 'xcrun simctl list devices booted 2>/dev/null | grep -oE "[0-9A-Fa-f-]{36}"' </dev/null 2>/dev/null)" ;;
    android) ids="$(mb_ssh 'ADB=$(command -v adb 2>/dev/null || echo /opt/homebrew/bin/adb); \
                            [ -x "$ADB" ] && "$ADB" devices 2>/dev/null | awk "\$2==\"device\" && \$1 ~ /^emulator-/ {print \$1}"' </dev/null 2>/dev/null)" ;;
    *) return 0 ;;
  esac
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  n="$(printf '%s\n' $ids | wc -w | tr -d ' ')"
  if [ "$n" = "1" ]; then
    # shellcheck disable=SC2086
    mb_device_claim "$kind" $ids
  else
    info "$n $kind devices are up — not claiming any of them (cannot tell which one you launched onto)."
    info "  Pin yours so another session's build cannot reclaim it: simbr claim $kind <id>   (simbr claims)"
  fi
}

# Shut down the given devices EXCEPT any carrying a live claim.
mb_shutdown_unclaimed() {
  local kind="$1"; shift
  case "$kind" in ios|android) ;; *) return 0;; esac
  local ids; ids="$(mb_safe_ids "$@")"
  [ -n "$ids" ] || return 0
  local out
  out="$(printf '%s\n%s\n' "$(mb_remote_claim_lib)" "$(cat <<'REMOTE_KILL'
set +e
ADB=$(command -v adb 2>/dev/null || echo /opt/homebrew/bin/adb)
skipped=0
for id in $MB_IDS; do
  case "$id" in ''|*[!A-Za-z0-9._-]*) continue;; esac
  if mb_r_claimed "$id"; then skipped=$(( skipped + 1 )); continue; fi
  if [ "$MB_KIND" = "android" ]; then "$ADB" -s "$id" emu kill >/dev/null 2>&1
  else xcrun simctl shutdown "$id" >/dev/null 2>&1; fi
  rm -f "$(mb_r_claim_file "$id")" 2>/dev/null
done
printf '%s' "$skipped"
REMOTE_KILL
)" | mb_ssh "MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_KIND=$(printf '%q' "$kind") MB_IDS=$(printf '%q' "$ids") MB_TTL=$(printf '%q' "$MB_CLAIM_TTL_SEC") bash -s" 2>/dev/null)"
  case "$out" in ''|0|*[!0-9]*) ;; *) info "  (left $out claimed device(s) running — another session holds them)";; esac
}

# Mac-side shell library (bash 3.2 safe) classifying devices as claimed vs reclaimable.
mb_remote_claim_lib() {
  cat <<'REMOTE_LIB'
mb_r_claim_file() { echo "$HOME/${MB_STATE:-.simbr}/claims/$1.claim"; }
mb_r_claimed() {
  f=$(mb_r_claim_file "$1"); [ -f "$f" ] || return 1
  ts=$(awk -F'\t' 'NR==1{print $1}' "$f" 2>/dev/null)
  case "${ts:-x}" in ''|*[!0-9]*) rm -f "$f" 2>/dev/null; return 1;; esac
  now=$(date +%s)
  if [ $(( now - ts )) -ge "${MB_TTL:-7200}" ]; then rm -f "$f" 2>/dev/null; return 1; fi
  return 0
}
mb_r_claim_owner() { awk -F'\t' 'NR==1{print $2}' "$(mb_r_claim_file "$1")" 2>/dev/null; }
mb_r_booted_sims() { xcrun simctl list devices booted 2>/dev/null | grep -oE '[0-9A-Fa-f-]{36}' | sort; }
mb_r_running_emus() {
  ADB=$(command -v adb 2>/dev/null || echo /opt/homebrew/bin/adb)
  [ -x "$ADB" ] || return 0
  "$ADB" devices 2>/dev/null | awk '$2=="device" && $1 ~ /^emulator-/ {print $1}' | sort
}
REMOTE_LIB
}

# Mac-side body of the memory probe:
#   "<freeMB> <swapPct> <nReclaimable> <nOtherPlatform> <nClaimed> [<id>...]"
mb_remote_mem_probe() {
  cat <<'REMOTE_PROBE'
set +e
vs=$(vm_stat 2>/dev/null)
psz=$(printf "%s" "$vs" | sed -n "s/.*page size of \([0-9]*\) bytes.*/\1/p"); : "${psz:=4096}"
fp=$(printf "%s\n" "$vs" | awk '/Pages free/{gsub(/[.]/,"");print $3}')
sp=$(printf "%s\n" "$vs" | awk '/speculative/{gsub(/[.]/,"");print $3}')
free_mb=$(( ( ${fp:-0} + ${sp:-0} ) * psz / 1048576 ))
su=$(sysctl -n vm.swapusage 2>/dev/null)
swtot=$(printf "%s" "$su" | awk '{t=$3; sub(/M.*/,"",t); print int(t)}')
swusd=$(printf "%s" "$su" | awk '{u=$6; sub(/M.*/,"",u); print int(u)}')
swpct=0; [ "${swtot:-0}" -gt 0 ] && swpct=$(( ${swusd:-0} * 100 / swtot ))

sims=$(mb_r_booted_sims); emus=$(mb_r_running_emus)
case "${MB_PLAT:-}" in
  ios)     mine="$sims"; theirs="$emus" ;;
  android) mine="$emus"; theirs="$sims" ;;
  *)       mine="";      theirs=$(printf '%s\n%s\n' "$sims" "$emus") ;;
esac
own=0; claimed=0; free_ids=""
for id in $mine; do
  if mb_r_claimed "$id"; then claimed=$(( claimed + 1 ))
  else own=$(( own + 1 )); free_ids="$free_ids $id"; fi
done
other=0; for id in $theirs; do other=$(( other + 1 )); done
printf '%s %s %s %s %s %s' "$free_mb" "$swpct" "$own" "$other" "$claimed" "${free_ids# }"
REMOTE_PROBE
}

# Determine which device platform (if any) a build's goals target: "ios"|"android"|"".
mb_goal_platform() {
  local g has_ios=0 has_android=0
  for g in "$@"; do
    case "$g" in *[iI][oO][sS]*)          has_ios=1 ;; esac
    case "$g" in *[aA]ndroid*|*ANDROID*)  has_android=1 ;; esac
  done
  if [ "$has_ios" -eq 1 ] && [ "$has_android" -eq 0 ]; then printf 'ios'
  elif [ "$has_android" -eq 1 ] && [ "$has_ios" -eq 0 ]; then printf 'android'
  fi
}

# Guard against Mac-side memory thrash that OOM-kills heavy links (opaque exit 255).
# Bounded by three hard rules:
#   1. SAME-PLATFORM ONLY (Android builds never shut down iOS sims, and vice versa).
#   2. UNCLAIMED ONLY (live claims veto reclamation, whoever owns them).
#   3. DUPLICATES ONLY (keeps 1 warm device booted unless free RAM < MB_MEM_CRIT_FREE_MB
#      or swap >= MB_MEM_CRIT_SWAP_PCT).
mb_check_mem_pressure() {
  local plat="${1:-}"
  MB_MEM_FLOOR_HELD=0
  local snap free_mb sw_pct n_own n_other n_claimed ids
  local _min_free="${MB_MEM_MIN_FREE_MB:-1000}" _max_swap="${MB_MEM_MAX_SWAP_PCT:-80}"
  local _crit_free="${MB_MEM_CRIT_FREE_MB:-400}" _crit_swap="${MB_MEM_CRIT_SWAP_PCT:-95}"

  snap="$(printf '%s\n%s\n' "$(mb_remote_claim_lib)" "$(mb_remote_mem_probe)" \
          | mb_ssh "MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_PLAT=$(printf '%q' "$plat") MB_TTL=$(printf '%q' "$MB_CLAIM_TTL_SEC") bash -s" 2>/dev/null)" || return 0

  # shellcheck disable=SC2086
  set -- $snap
  free_mb="${1:-0}"; sw_pct="${2:-0}"; n_own="${3:-0}"; n_other="${4:-0}"; n_claimed="${5:-0}"
  shift 5 2>/dev/null || true
  ids="$(mb_safe_ids "$@")"
  case "$free_mb$sw_pct$n_own$n_other$n_claimed" in ''|*[!0-9]*) return 0;; esac

  if [ "$sw_pct" -lt "$_max_swap" ] && [ "$free_mb" -ge "$_min_free" ]; then return 0; fi

  local dev_word; dev_word=$([ "$plat" = "android" ] && echo emulator || echo simulator)
  warn "Mac memory pressure: ${free_mb}MB free, swap ${sw_pct}% full."

  if [ "$n_own" -eq 0 ]; then
    [ "$n_claimed" -gt 0 ] && warn "  $n_claimed $dev_word(s) are claimed by a live session — leaving them alone."
    if [ "$n_other" -gt 0 ]; then
      case "$plat" in
        ios)     warn "  $n_other Android emulator(s) are running — an iOS build never kills those." ;;
        android) warn "  $n_other iOS simulator(s) are booted — an Android build never shuts those down." ;;
        *)       warn "  $n_other device(s) are up, but this build targets no platform — it reclaims none of them." ;;
      esac
      warn "  If this build dies with exit 255 (OOM mid-link), free them deliberately: simbr cleanup --all"
    fi
    [ "$n_claimed" -eq 0 ] && [ "$n_other" -eq 0 ] && \
      warn "  No reclaimable device leftovers — the pressure is from something else (check: simbr cleanup)."
    mb_reap_orphan_helpers
    return 0
  fi

  local critical=0 n_kill="$n_own" kept=0
  if [ "$sw_pct" -ge "$_crit_swap" ] || [ "$free_mb" -lt "$_crit_free" ]; then critical=1; fi
  if [ "$critical" -eq 0 ] && [ "$n_claimed" -eq 0 ]; then
    # shellcheck disable=SC2086
    ids="$(mb_duplicate_devices $ids)"
    n_kill=$(( n_own - 1 )); kept=1; MB_MEM_FLOOR_HELD=1
  fi

  if [ "$n_kill" -le 0 ] || [ -z "$ids" ]; then
    if [ "$kept" -eq 1 ]; then
      warn "  The one unclaimed $dev_word booted is left running — the next build reuses it rather than cold-booting one."
      warn "  Need that RAM back now? simbr cleanup ${plat:+--$plat} (or let it fall below ${_crit_free}MB free, where the next build reclaims it)."
    fi
    mb_reap_orphan_helpers
    return 0
  fi

  local _kill_word="unclaimed leftover"; [ "$kept" -eq 1 ] && _kill_word="spare"
  [ "$critical" -eq 1 ] && warn "  Free memory is critically low (<${_crit_free}MB or swap >=${_crit_swap}%) — reclaiming every unclaimed $dev_word, the last one included."
  warn "Reclaiming $n_kill $_kill_word $dev_word(s) to keep the build from being OOM-killed mid-link (exit 255) ..."
  [ "$kept" -eq 1 ]      && info "  (keeping 1 unclaimed $dev_word booted for the next build to reuse)"
  [ "$n_claimed" -gt 0 ] && info "  (skipping $n_claimed claimed $dev_word(s) — another session is driving them)"
  [ "$n_other" -gt 0 ]   && info "  (leaving $n_other other-platform device(s) untouched)"

  # shellcheck disable=SC2086
  mb_ssh "MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_PLAT=$(printf '%q' "$plat") bash -s $ids" <<'REMOTE' >/dev/null 2>&1 || true
set +e
ADB=$(command -v adb 2>/dev/null || echo /opt/homebrew/bin/adb)
for id in "$@"; do
  case "$id" in ''|*[!A-Za-z0-9._-]*) continue;; esac
  if [ "$MB_PLAT" = "android" ]; then "$ADB" -s "$id" emu kill >/dev/null 2>&1
  else xcrun simctl shutdown "$id" >/dev/null 2>&1; fi
  rm -f "$HOME/${MB_STATE:-.simbr}/claims/$id.claim" 2>/dev/null
done
u=$(id -u)
pkill -U "$u" -P 1 -x socat 2>/dev/null
pkill -U "$u" -P 1 -x upload-symbols 2>/dev/null
true
REMOTE

  snap="$(mb_ssh '
    vs=$(vm_stat 2>/dev/null)
    psz=$(printf "%s" "$vs" | sed -n "s/.*page size of \([0-9]*\) bytes.*/\1/p"); : "${psz:=4096}"
    fp=$(printf "%s\n" "$vs" | awk "/Pages free/{gsub(/[.]/,\"\");print \$3}")
    sp=$(printf "%s\n" "$vs" | awk "/speculative/{gsub(/[.]/,\"\");print \$3}")
    printf "%s" "$(( ( ${fp:-0} + ${sp:-0} ) * psz / 1048576 ))"' </dev/null 2>/dev/null)"
  case "$snap" in ''|*[!0-9]*) ;; *) info "Reclaimed $n_kill $_kill_word $dev_word(s) — Mac free memory now ${snap}MB. Run 'simbr cleanup' anytime for a full sweep.";; esac
}

# --- Path translation (WSL ext4 -> Mac-local synced copy) --------------------
# Maps an absolute WSL path under MB_LOCAL_ROOT to its Mac counterpart.
# Echoes empty string for paths outside the workspace (caller decides).
mac_path_for() {
  local p="$1"
  case "$p" in
    "$MB_LOCAL_ROOT")    printf '%s' "$MB_MAC_PROJECT" ;;
    "$MB_LOCAL_ROOT"/*)  printf '%s' "$MB_MAC_PROJECT${p#"$MB_LOCAL_ROOT"}" ;;
    *)                   printf '' ;;
  esac
}

# The checkout holding <path>: the INNERMOST worktree <root>/$MB_WORKTREES_REL/<wt>
# containing it (nested worktrees are supported), else MB_LOCAL_ROOT itself.
mb_tree_root_for() {
  local p="$1" root="$MB_LOCAL_ROOT" rel="${MB_WORKTREES_REL#/}" rest wt
  [ -n "$rel" ] || { printf '%s' "$root"; return; }
  while :; do
    case "$p" in
      "$root/$rel"/?*)
        rest="${p#"$root/$rel"/}"; wt="${rest%%/*}"
        case "$wt" in ''|.|..) break ;; esac
        root="$root/$rel/$wt" ;;
      *) break ;;
    esac
  done
  printf '%s' "$root"
}

# Best-effort translation of a single argument: if it looks like an absolute
# path inside the workspace, rewrite it; otherwise pass through unchanged.
translate_arg() {
  local a="$1" m
  case "$a" in
    "$MB_LOCAL_ROOT"|"$MB_LOCAL_ROOT"/*) m="$(mac_path_for "$a")"; printf '%s' "$m" ;;
    *) printf '%s' "$a" ;;
  esac
}

# Build base64(JSON {mode,token,cwd,cmd:[tool,args...]}) — the gate-safe wire form.
mb_b64payload() { # mode token cwd tool [args...]
  python3 -c 'import sys,json,base64
o={"mode":sys.argv[1],"token":sys.argv[2],"cwd":sys.argv[3],"cmd":sys.argv[4:]}
sys.stdout.write(base64.b64encode(json.dumps(o).encode()).decode())' "$@"
}

# Default Mac-side agent path. A leading ~ is expanded by the remote login shell
# (plain-key mode) or normalized by agent-gate (hardened mode).
mb_agent_path() { printf '%s' "${MB_REMOTE_AGENT:-~/.simbr-agent/bin/exec-agent}"; }
