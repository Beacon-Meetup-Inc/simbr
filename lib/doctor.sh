#!/usr/bin/env bash
# Simbr — `doctor` preflight. Enforces hard preconditions and reports the
# health of both ends (local tools, ext4, SSH, Mac toolchain, process pressure,
# disk + truncated .pcm repair, sync health + drift). Exits non-zero if any
# HARD check fails.

_DR_FAIL=0
_pass() { printf '  %s✓%s %s\n' "$_C_GRN" "$_C_NC" "$*"; }
_warn() { printf '  %s!%s %s\n' "$_C_YLW" "$_C_NC" "$*"; }
_fail() { printf '  %s✗%s %s\n' "$_C_RED" "$_C_NC" "$*"; _DR_FAIL=$((_DR_FAIL+1)); }

cmd_doctor() {
  printf '%sSimbr doctor%s\n' "$_C_CYN" "$_C_NC"

  printf '\nWindows / WSL side\n'
  command -v python3 >/dev/null && _pass "python3 present ($(python3 --version 2>&1))" || _fail "python3 not found (required)"
  command -v ssh     >/dev/null && _pass "ssh present" || _fail "ssh not found (required)"
  command -v flock   >/dev/null && _pass "flock present" || _warn "flock not found — build and sync concurrency locks will be disabled (install util-linux)"
  command -v mutagen >/dev/null && _pass "mutagen present ($(mutagen version 2>/dev/null))" || _fail "mutagen not found — install it for file sync (simbr setup installs it)"
  command -v rsync   >/dev/null && _pass "rsync present" || _warn "rsync not found — needed for reverse-pull of Mac-generated outputs"
  if command -v scrcpy >/dev/null; then
    local _scrcpy_ver _scrcpy_major
    _scrcpy_ver="$(scrcpy --version 2>/dev/null | sed -n '1s/^scrcpy[[:space:]]*\([0-9][0-9.]*\).*/\1/p')"
    _scrcpy_major="${_scrcpy_ver%%.*}"
    if [ -n "$_scrcpy_major" ] && [ "$_scrcpy_major" -ge 2 ] 2>/dev/null; then
      _pass "scrcpy present (v$_scrcpy_ver)"
    else
      _warn "scrcpy v${_scrcpy_ver:-<1.x>} is too old for modern Android (SurfaceControl reflection fails on Android 12+). Distro apt packages are often stale — install scrcpy 2.0+: https://github.com/Genymobile/scrcpy/releases"
    fi
  else
    _warn "scrcpy not found — needed for the Android window (install 2.0+)"
  fi

  if [ ! -f "$MB_CONFIG" ]; then
    _fail "no config at $MB_CONFIG — run: simbr setup (or simbr init)"
    printf '\n%d hard failure(s).\n' "$_DR_FAIL"; return 1
  fi
  _pass "config present ($MB_CONFIG, profile '$MB_PROFILE')"
  load_profile

  # The single highest-leverage rule: source tree on WSL2 ext4, never /mnt/.
  case "$MB_LOCAL_ROOT" in
    /mnt/*) _fail "workspace.local_root is under /mnt ($MB_LOCAL_ROOT): inotify won't fire and git is 5-25x slower. Move the tree to WSL2 ext4 (e.g. ~/projects)." ;;
    *) [ -d "$MB_LOCAL_ROOT" ] && _pass "workspace on native filesystem ($MB_LOCAL_ROOT)" || _fail "workspace.local_root missing: $MB_LOCAL_ROOT" ;;
  esac

  # Warn if the caller is inside a DIFFERENT git checkout than the active profile's local_root.
  local _cwd_p; _cwd_p="$(pwd -P 2>/dev/null || pwd)"
  if [ -d "$MB_LOCAL_ROOT" ]; then
    local _root_p; _root_p="$(cd "$MB_LOCAL_ROOT" 2>/dev/null && pwd -P)"
    case "$_cwd_p/" in
      "$_root_p"/*) _pass "current directory is inside active workspace ($_root_p)" ;;
      *)
        if git rev-parse --show-toplevel >/dev/null 2>&1; then
          _warn "current directory ($_cwd_p) is a git repo outside active workspace ($_root_p) — Mac builds from here would compile $_root_p unless you configure a profile for this checkout (see PARALLEL-WORKSPACES.md)"
        fi ;;
    esac
  fi

  { grep -qsF "Include \"$MB_SSH_CONFIG\"" "$HOME/.ssh/config" || grep -qsF "Include $MB_SSH_CONFIG" "$HOME/.ssh/config"; } \
    && _pass "~/.ssh/config Includes the simbr ssh_config" \
    || _warn "~/.ssh/config does not Include $MB_SSH_CONFIG (run: simbr init) — Mutagen/scrcpy may not reuse the master"

  printf '\nTransport\n'
  if ssh -O check "$MB_PROFILE" </dev/null 2>/dev/null; then
    _pass "SSH master is up"
  elif timeout 10 ssh -o BatchMode=yes "$MB_PROFILE" true </dev/null 2>/dev/null; then
    _pass "SSH reachable ($MB_USER@$MB_HOST:$MB_SSH_PORT)"
  else
    _fail "cannot reach $MB_USER@$MB_HOST:$MB_SSH_PORT over SSH (key installed? host up? run: simbr init)"
    printf '\n%d hard failure(s).\n' "$_DR_FAIL"; return 1
  fi

  printf '\nMac side\n'
  local report
  report="$(ssh -o BatchMode=yes "$MB_PROFILE" '
    export PATH=/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/Library/Android/sdk/platform-tools:$PATH
    for t in xcodebuild xcrun baguette idb idb_companion adb git; do
      if command -v "$t" >/dev/null 2>&1; then echo "OK $t"; else echo "MISS $t"; fi
    done
    echo "ADBV $(adb version 2>/dev/null | head -1)"
    echo "XLIC $(xcodebuild -license status 2>&1 | head -1)"
  ' </dev/null 2>/dev/null)" || _warn "could not query Mac toolchain"

  while IFS= read -r line; do
    case "$line" in
      "OK baguette") _pass "baguette present (iOS Simulator streamer + input)" ;;
      "OK idb"|"OK idb_companion") _pass "${line#OK } present (optional: input diagnostics / older-iOS)" ;;
      "OK "*)   _pass "${line#OK } present" ;;
      "MISS baguette") _warn "baguette not on the Mac — needed for the iOS Simulator window (brew install tddworks/tap/baguette; Apple Silicon + Xcode 26)" ;;
      "MISS idb"|"MISS idb_companion") _warn "${line#MISS } not on the Mac — optional (mb-input diagnostics / older-iOS): brew tap facebook/fb && brew install idb-companion && pipx install fb-idb" ;;
      "MISS adb") _warn "adb not on the Mac — needed for Android builds/emulators (install Android platform-tools)" ;;
      "MISS xcodebuild"|"MISS xcrun") _fail "${line#MISS } not on the Mac — install Xcode + command line tools" ;;
      "MISS git") _warn "git not on the Mac — CocoaPods/SPM/Flutter git deps need it" ;;
      "MISS "*) _warn "${line#MISS } not on the Mac" ;;
      "ADBV "*) _adb_parity "${line#ADBV }" ;;
      "XLIC "*) [ -n "${line#XLIC }" ] && _warn "Xcode license: ${line#XLIC } (accept with: sudo xcodebuild -license accept)" ;;
    esac
  done <<< "$report"

  printf '\nProcess pressure\n'
  local pp pn pm ppct
  pp="$(ssh -o BatchMode=yes "$MB_PROFILE" 'uid=$(id -u); \
        m=$(sysctl -n kern.maxprocperuid 2>/dev/null || echo 0); \
        c=$(ps -o pid= -u "$uid" 2>/dev/null | wc -l | tr -d " "); \
        printf "%s %s" "${c:-0}" "${m:-0}"' </dev/null 2>/dev/null)"
  pn="${pp%% *}"; pm="${pp##* }"
  if [ -n "$pp" ] && [ "${pm:-0}" -gt 0 ] 2>/dev/null; then
    ppct=$(( pn * 100 / pm ))
    if [ "$ppct" -ge 80 ]; then
      _warn "Mac per-user processes $pn/$pm ($ppct%) — near kern.maxprocperuid; leaked helpers can fail builds with fork errors. A 'simbr make' run auto-reaps orphaned leftovers; recover: simbr ssh 'killall -9 socat upload-symbols'"
    else
      _pass "Mac per-user processes $pn/$pm ($ppct%)"
    fi
  else
    _warn "could not read Mac process count"
  fi

  printf '\nDisk\n'
  mb_doctor_disk

  printf '\nSync\n'
  mb_sync_status 2>/dev/null || _warn "no sync session yet (the next Mac command creates it, or: simbr sync start)"
  mb_sync_target
  local _sinfo _sstate _sstatus
  if _sinfo="$(mb_sync_info 2>/dev/null)"; then
    _sstate="${_sinfo%%|*}"
    _sstatus="${_sinfo##*|}"
    if [ "$_sstate" = "paused" ]; then
      _pass "sync session $MB_SYNC_NAME is paused (resumes on the next Mac command)"
    elif mb_sync_halted_status "$_sstatus"; then
      _fail "sync session $MB_SYNC_NAME is HALTED ($_sstatus) — Mac builds would use stale source ($(mb_sync_halt_fix))"
    else
      case "$_sstatus" in
        Disconnected*|disconnected*)
          _fail "sync session $MB_SYNC_NAME is disconnected while active ($_sstatus) — check: simbr sync status" ;;
        Connecting*|connecting*)
          _warn "sync session $MB_SYNC_NAME is reconnecting ($_sstatus) — re-run doctor to confirm it settles" ;;
        *)
          _pass "sync session $MB_SYNC_NAME healthy ($_sstatus)" ;;
      esac
    fi
  fi
  local _drift _drc=0
  _drift="$(mb_sync_drift 2>/dev/null)" || _drc=$?
  case "$_drc" in
    0) ;;
    1) _warn "sync session $MB_SYNC_NAME predates the current sync settings (run: $(mb_sync_drift_fix)): $(printf '%s' "$_drift" | tr '\n' ';')" ;;
    *) _warn "could not compare the sync session with the current settings: $_drift" ;;
  esac

  printf '\n'
  if [ "$_DR_FAIL" -eq 0 ]; then info "doctor: all hard checks passed"; return 0
  else err "doctor: $_DR_FAIL hard failure(s)"; return 1; fi
}

_adb_parity() {
  local mac_v="$1" local_v
  [ -n "$mac_v" ] || return 0
  local_v="$(adb version 2>/dev/null | head -1)"
  if [ -n "$local_v" ] && [ "$local_v" = "$mac_v" ]; then _pass "adb versions match ($mac_v)"
  elif [ -n "$local_v" ]; then _warn "adb version skew — local '$local_v' vs Mac '$mac_v' (pin platform-tools to avoid 'more than one device' errors)"
  else _warn "no local adb to compare (Mac: $mac_v)"; fi
}
