#!/usr/bin/env bash
# Simbr — per-Mac local build serialization lock.
#
# Running two heavy Mac builds (xcodebuild / Kotlin/Native / Gradle) from the
# same workstation at the same time doubles Mac RAM use (OOM exit 255), causes
# DerivedData/simulator contention, and forces `reclaim-disk` to refuse.
#
# This lock serializes Mac-bound build/reclaim/migrate operations per target
# Mac (host:port) across every terminal, worktree, and profile on this machine:
#   * Uses kernel-enforced `flock` on fd 8 (auto-released on SIGKILL/crash —
#     can never leave a stale lock file behind).
#   * Keyed by `<host>:<ssh_port>` in a shared per-user lock dir so multiple
#     parallel profiles (~/.simbr, ~/.simbr-app2) pointing at the SAME Mac
#     coordinate cleanly.
#   * Re-entrant: exports MB_BUILD_LOCK_HELD=<key> so nested `simbr make` calls
#     pass straight through without deadlocking.
#   * Opt-out: set MB_NO_BUILD_LOCK=1 (or MB_BUILD_LOCK=0) when an external
#     coordinator already serializes Mac builds.
#   * Every background daemon spawned by Simbr (SSH ControlMaster, Mutagen,
#     baguette tunnel supervisor, scrcpy) closes fd 8 (`8>&-`) so no background
#     process can ever hold this lock past the build's exit.

: "${MB_BUILD_LOCK:=1}"
: "${MB_BUILD_LOCK_WAIT_S:=1800}"

mb_build_lock_dir() {
  local d="${MB_LOCK_DIR:-${XDG_RUNTIME_DIR:+${XDG_RUNTIME_DIR%/}/simbr-locks}}"
  [ -n "$d" ] || d="${MB_HOME:-$HOME/.simbr}/locks"
  mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null || true
  printf '%s' "$d"
}

mb_build_lock_key() {
  local raw="${MB_HOST:-default}:${MB_SSH_PORT:-22}"
  printf '%s' "$raw" | tr -c 'A-Za-z0-9._-' '_'
}

mb_build_lock_file() { printf '%s/%s.lock' "$(mb_build_lock_dir)" "$(mb_build_lock_key)"; }

# mb_build_lock_acquire <label>
# Acquires fd 8 in the current shell. Returns 0 on acquire (or re-entrant / opt-out),
# 75 on wait timeout. Sets MB_BUILD_LOCK_OWNED=1 when this shell holds fd 8.
mb_build_lock_acquire() {
  local label="${1:-simbr}" key lf holder
  MB_BUILD_LOCK_OWNED=0
  [ "${MB_NO_BUILD_LOCK:-0}" = "1" ] && return 0
  [ "${MB_BUILD_LOCK:-1}" = "0" ] && return 0
  command -v flock >/dev/null 2>&1 || return 0

  key="$(mb_build_lock_key)"
  case " ${MB_BUILD_LOCK_HELD:-} " in *" $key "*) return 0 ;; esac

  lf="$(mb_build_lock_file)"
  exec 8>"$lf" || { warn "could not open build lock $lf — proceeding unlocked"; return 0; }
  if ! flock -n 8 2>/dev/null; then
    holder="$(cat "${lf}.holder" 2>/dev/null || true)"
    info "another simbr operation is using ${MB_HOST:-Mac}${holder:+ ($holder)} — waiting up to ${MB_BUILD_LOCK_WAIT_S}s ..."
    if ! flock -w "$MB_BUILD_LOCK_WAIT_S" 8 2>/dev/null; then
      exec 8>&-
      err "timed out after ${MB_BUILD_LOCK_WAIT_S}s waiting for the Mac build lock ($lf${holder:+; held by $holder})."
      return 75
    fi
  fi
  printf 'pid %s: %s\n' "$$" "$label" > "${lf}.holder" 2>/dev/null || true
  MB_BUILD_LOCK_OWNED=1
  MB_BUILD_LOCK_HELD="${MB_BUILD_LOCK_HELD:+$MB_BUILD_LOCK_HELD }$key"
  export MB_BUILD_LOCK_HELD
  return 0
}

mb_build_lock_release() {
  [ "${MB_BUILD_LOCK_OWNED:-0}" = "1" ] || return 0
  MB_BUILD_LOCK_OWNED=0
  local key lf new_held="" k
  key="$(mb_build_lock_key)"
  for k in ${MB_BUILD_LOCK_HELD:-}; do
    [ "$k" = "$key" ] || new_held="${new_held:+$new_held }$k"
  done
  MB_BUILD_LOCK_HELD="$new_held"
  export MB_BUILD_LOCK_HELD
  lf="$(mb_build_lock_file)"
  rm -f "${lf}.holder" 2>/dev/null || true
  exec 8>&- 2>/dev/null || true
}

mb_build_lock_status() {
  local lf holder
  lf="$(mb_build_lock_file)"
  if ! command -v flock >/dev/null 2>&1; then echo "unlocked (flock unavailable)"; return 0; fi
  if [ ! -e "$lf" ]; then echo "idle"; return 0; fi
  if ( flock -n 9 ) 9<"$lf" 2>/dev/null; then
    echo "idle"
  else
    holder="$(cat "${lf}.holder" 2>/dev/null || echo "unknown holder")"
    echo "busy ($holder)"
  fi
}
