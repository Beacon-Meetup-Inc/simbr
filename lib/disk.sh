#!/usr/bin/env bash
# Simbr — Mac disk-space guard, pre-build self-heal, and rebuildable-cache reclaim.
#
# Prevents Mac builds from failing part-way with "No space left on device" (and
# leaving truncated Xcode .pcm module caches behind):
#   mb_check_disk_space  warn below MB_DISK_WARN_GB (25), refuse below
#                        MB_DISK_MIN_GB (8).
#   mb_disk_self_heal    before every `simbr make`: under MB_DISK_WARN_GB free,
#                        caps per-mirror xcode-derived folders to MB_DERIVED_KEEP
#                        (4) most recently built; under MB_DISK_AUTORECLAIM_GB
#                        (15) free, deletes rebuildable outputs oldest first until
#                        MB_DISK_AUTORECLAIM_TARGET_GB (30) is free.
#   mb_reclaim_disk      `simbr reclaim-disk [--dry-run]`: clears rebuildable
#                        outputs only (Xcode DerivedData, iOS DeviceSupport,
#                        shut-down simulators' symbol caches and XCTest
#                        attachments, mirror build dirs minus *.xcarchive
#                        release archives, mirrors of deleted worktrees, and
#                        any leftover Simbr trash). Refuses while a build runs.
#   mb_reclaim_mirror    `simbr reclaim-disk --mirror <worktree> [--over-gb N]`:
#                        clears ONE worktree mirror's build outputs atomically
#                        via rename-to-trash-then-delete; refuses only while a
#                        build runs inside THAT mirror.
#   mb_doctor_disk       reports disk bands and removes ModuleCache.noindex dirs
#                        containing truncated (<1 KB) .pcm files.

: "${MB_DISK_WARN_GB:=25}"
: "${MB_DISK_MIN_GB:=8}"
: "${MB_DISK_AUTORECLAIM_GB:=15}"
: "${MB_DISK_AUTORECLAIM_TARGET_GB:=30}"
: "${MB_DERIVED_KEEP:=4}"
[ -n "${MB_DISK_RECLAIM_HINT:-}" ] && MB_DISK_RECLAIM_HINT_SET=1
: "${MB_DISK_RECLAIM_HINT:=simbr reclaim-disk}"

# Free KB on the volume holding the Mac's $HOME (POSIX df -> column 4).
mb_remote_disk_probe() { printf '%s' 'df -Pk "$HOME" 2>/dev/null | awk '\''NR==2{print $4}'\'''; }

mb_disk_verdict() {
  local kb="${1:-}"
  case "$kb" in ''|*[!0-9]*) printf 'unknown'; return;; esac
  if   [ "$kb" -lt $(( MB_DISK_MIN_GB  * 1048576 )) ]; then printf 'refuse'
  elif [ "$kb" -lt $(( MB_DISK_WARN_GB * 1048576 )) ]; then printf 'warn'
  else printf 'ok'; fi
}

mb_kb_gb() { local kb="${1:-0}"; printf '%d.%d GB' $(( kb / 1048576 )) $(( kb % 1048576 * 10 / 1048576 )); }

# Preflight: returns 0 to proceed, 2 when a build must not start.
mb_check_disk_space() {
  local kb verdict
  kb="$(mb_ssh "$(mb_remote_disk_probe)" </dev/null 2>/dev/null | tr -d '[:space:]')"
  verdict="$(mb_disk_verdict "$kb")"
  case "$verdict" in
    ok) return 0 ;;
    unknown) warn "could not read the Mac's free disk space (df gave '${kb}') — not checking it this time."; return 0 ;;
    warn)
      warn "Mac disk is getting full: $(mb_kb_gb "$kb") free (warning below ${MB_DISK_WARN_GB} GB; builds stop below ${MB_DISK_MIN_GB} GB)."
      warn "  Clear rebuildable caches before it fills: $MB_DISK_RECLAIM_HINT"
      return 0 ;;
    refuse)
      err "Mac disk is almost full: $(mb_kb_gb "$kb") free. Not starting a build — below ${MB_DISK_MIN_GB} GB it fails part-way with 'No space left on device'."
      err "  Clear rebuildable caches (Xcode DerivedData, iOS DeviceSupport, simulator symbol caches and UI-test attachments, mirror build outputs, deleted worktree mirrors): $MB_DISK_RECLAIM_HINT"
      return 2 ;;
  esac
}

# Mac-side helpers (bash 3.2 safe) shared by doctor, self-heal, and reclaim.
# Callers export: MB_PROJ, MB_WT_REL, MB_BDIRS, MB_MDIRS, MB_STATE, MB_PROTECT, LIVE, PRUNE.
mb_remote_disk_lib() {
  cat <<'LIB'
mb_r_build_running() {
  local u p hits=""; u=$(id -u)
  for p in xcodebuild make; do pgrep -u "$u" -x "$p" >/dev/null 2>&1 && hits="$hits $p"; done
  pgrep -u "$u" -f GradleWrapperMain >/dev/null 2>&1 && hits="$hits gradle"
  printf '%s' "${hits# }"
}
mb_r_bad_pcm_caches() {
  local root bd mc IFS=$' \t\n'
  for root in "$@"; do
    for bd in ${MB_BDIRS:-.build mobile/.build}; do
      mc="$root/$bd/xcode-derived/ModuleCache.noindex"
      [ -d "$mc" ] || continue
      if [ -n "$(find "$mc" -type f -name '*.pcm' -size -1024c 2>/dev/null | head -1)" ]; then
        printf '%s\n' "$mc"
      fi
    done
  done
}
mb_r_mirror_roots() {
  printf '%s\n' "$MB_PROJ"
  mb_r_nested_mirrors "$MB_PROJ"
}
# Every worktree mirror under <root>, parent before child (never follows symlinks).
mb_r_nested_mirrors() {
  local d wt="${MB_WT_REL:-.worktrees}"
  [ -n "$wt" ] || return 0
  for d in "$1/$wt"/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"; printf '%s\n' "$d"
    [ -L "$d" ] || mb_r_nested_mirrors "$d"
  done
}
mb_r_kb() { local kb; kb="$(du -sk "$1" 2>/dev/null | awk '{print $1}')"; printf '%s' "${kb:-0}"; }
mb_r_gb() { local kb="${1:-0}"; printf '%d.%d GB' $(( kb / 1048576 )) $(( kb % 1048576 * 10 / 1048576 )); }
mb_r_free_kb() { df -Pk "$HOME" 2>/dev/null | awk 'NR==2{print $4}'; }
mb_r_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
mb_r_date() { date -r "$1" '+%Y-%m-%d %H:%M' 2>/dev/null || date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "?"; }
mb_r_last_used() { if [ -d "$1/Logs/Build" ]; then mb_r_mtime "$1/Logs/Build"; else mb_r_mtime "$1"; fi; }

# Validate a relative subpath on the Mac (defense-in-depth against traversal).
mb_r_safe_rel() {
  local p="$1" rest seg
  [ -n "$p" ] || return 1
  case "$p" in /*|*/|~*|*$'\n'*) return 1 ;; esac
  rest="$p"
  while :; do
    case "$rest" in */*) seg="${rest%%/*}"; rest="${rest#*/}" ;; *) seg="$rest"; rest="" ;; esac
    case "$seg" in ''|.|..) return 1 ;; esac
    [ -n "$rest" ] || break
  done
  return 0
}

# Empty when reclaim may act on $MB_PROJ, else the reason it refuses.
mb_r_scope_problem() {
  local p home_real proj_real p_real
  home_real="$(cd "$HOME" 2>/dev/null && pwd -P)" || home_real="${HOME%/}"
  case "$MB_PROJ" in "$HOME"/?*) ;; *) echo "workspace path '$MB_PROJ' is not inside \$HOME"; return;; esac
  [ -d "$MB_PROJ" ] || { echo "'$MB_PROJ' does not exist on the Mac"; return; }
  proj_real="$(cd "$MB_PROJ" 2>/dev/null && pwd -P)" || { echo "cannot canonicalize '$MB_PROJ'"; return; }
  case "$proj_real" in "$home_real"/?*) ;; *) echo "workspace path '$MB_PROJ' resolves outside \$HOME ($proj_real)"; return;; esac
  if [ -n "${MB_WT_REL:-}" ] && ! mb_r_safe_rel "$MB_WT_REL"; then
    echo "unsafe worktrees dir '$MB_WT_REL'"; return
  fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    p_real="$(cd "$p" 2>/dev/null && pwd -P)" || p_real="${p%/}"
    case "$MB_PROJ/"  in "$p"/*)      echo "'$MB_PROJ' is inside another workspace ($p)"; return;; esac
    case "$p/"        in "$MB_PROJ"/*) echo "another workspace ($p) lives inside '$MB_PROJ'"; return;; esac
    case "$proj_real/" in "$p_real"/*)      echo "'$MB_PROJ' resolves inside another workspace ($p)"; return;; esac
    case "$p_real/"    in "$proj_real"/*)   echo "another workspace ($p) resolves inside '$MB_PROJ'"; return;; esac
  done <<< "$MB_PROTECT"
}

mb_r_plist_val() { # <file> <key>
  awk -v k="<key>$2</key>" 'index($0,k){f=1;next} f{sub(/^[[:space:]]*<[a-z]+>/,"");sub(/<\/[a-z]+>[[:space:]]*$/,"");print;exit}' "$1" 2>/dev/null
}

# Two rebuildable caches inside each SHUT-DOWN simulator (never apps or app data):
#   Library/Caches/com.apple.coresymbolicationd  symbol cache
#   testmanagerd's Attachments                   XCTest screenshots/recordings
# Double-checked against device.plist state == 1 AND `xcrun simctl list devices booted`
# right before each delete so a simulator booted meanwhile is never touched.
MB_R_SIMS="$HOME/Library/Developer/CoreSimulator/Devices"
mb_r_sim_off() {
  [ "$(mb_r_plist_val "$1/device.plist" state)" = "1" ] || return 1
  command -v xcrun >/dev/null 2>&1 || return 0
  ! xcrun simctl list devices booted 2>/dev/null | grep -q "${1##*/}"
}
mb_r_sim_now_busy() {
  local rest
  case "$1" in "$MB_R_SIMS"/?*) ;; *) return 1;; esac
  rest="${1#"$MB_R_SIMS"/}"
  ! mb_r_sim_off "$MB_R_SIMS/${rest%%/*}"
}
mb_r_in_sims() { case "$1" in "$MB_R_SIMS"/?*) return 0;; esac; return 1; }
mb_r_empty_dir() { find "$1" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; }
mb_r_sim_cache_set() {
  local dev name c
  for dev in "$MB_R_SIMS"/*/; do
    dev="${dev%/}"
    [ -f "$dev/device.plist" ] || continue
    mb_r_sim_off "$dev" || continue
    name="$(mb_r_plist_val "$dev/device.plist" name)"; name="${name:-${dev##*/}}"
    [ -d "$dev/data/Library/Caches/com.apple.coresymbolicationd" ] &&
      printf 'simcache\t%s\t%s\n' "$dev/data/Library/Caches/com.apple.coresymbolicationd" "simulator '$name' symbol cache"
    for c in "$dev"/data/Containers/Data/InternalDaemon/*/; do
      c="${c%/}"
      [ -d "$c/Attachments" ] || continue
      grep -qa 'com.apple.testmanagerd' "$c/.com.apple.mobile_container_manager.metadata.plist" 2>/dev/null || continue
      printf 'simcache\t%s\t%s\n' "$c/Attachments" "simulator '$name' UI-test attachments"
    done
  done
}

mb_r_has_archive() {
  local bd IFS=$' \t\n'
  for bd in ${MB_BDIRS:-.build mobile/.build}; do
    [ -n "$(find "$1/$bd" -maxdepth 1 -name '*.xcarchive' 2>/dev/null | head -1)" ] && return 0
  done
  return 1
}

# A mirror's .build dir minus iOS release archives (*.xcarchive hold shipped dSYMs).
mb_r_build_dir_set() { # <dir> <label>
  local c
  [ -d "$1" ] || return 0
  [ -L "$1" ] && { printf 'note\t%s\t\n' "left in place: $1 is a symlink"; return 0; }
  for c in "$1"/* "$1"/.[!.]*; do
    [ -e "$c" ] || continue
    case "$c" in
      *.xcarchive) printf 'note\t%s\t\n' "kept release archive ($(mb_r_gb "$(mb_r_kb "$c")")) — holds the shipped build's dSYMs: $c" ;;
      *) printf 'path\t%s\t%s\n' "$c" "$2 ${c##*/}" ;;
    esac
  done
}

mb_r_mirror_build_dirs_for() { # <mirror root> <label>
  local bd IFS=$' \t\n'
  for bd in ${MB_BDIRS:-.build mobile/.build}; do
    mb_r_safe_rel "$bd" || { printf 'note\t%s\t\n' "skipped unsafe build_dirs entry: $bd"; continue; }
    [ -d "$1/$bd" ] && mb_r_build_dir_set "$1/$bd" "$2 $bd"
  done
}

# Check every parent component of a relative path inside <root> for symlinks.
mb_r_parent_symlink() { # <root> <relpath>
  local cur="$1" rest="$2" part
  while case "$rest" in */*) true;; *) false;; esac; do
    part="${rest%%/*}"; rest="${rest#*/}"
    cur="$cur/$part"
    if [ -L "$cur" ]; then printf '%s' "$cur"; return 0; fi
  done
  return 1
}

# ONE mirror's build outputs for `--mirror`. Refuses any symlinked parent.
mb_r_mirror_build_set() { # <mirror root> <label>
  local s sym IFS=$' \t\n'
  local dirs="${MB_MDIRS:-.build build mobile/.build mobile/shared/build mobile/android/app/build}"
  for s in $dirs; do
    mb_r_safe_rel "$s" || { printf 'note\t%s\t\n' "left everything in place: unsafe mirror build dir '$s'"; return 0; }
    sym="$(mb_r_parent_symlink "$1" "$s")"
    if [ -n "$sym" ]; then printf 'note\t%s\t\n' "left everything in place: $sym is a symlink"; return 0; fi
  done
  for s in $dirs; do
    if [ -L "$1/$s" ]; then printf 'note\t%s\t\n' "left in place: $1/$s is a symlink"; continue; fi
    [ -d "$1/$s" ] || continue
    case "$s" in
      .build|*/.build) mb_r_build_dir_set "$1/$s" "$2 $s" ;;
      *) printf 'path\t%s\t%s\n' "$1/$s" "$2 $s" ;;
    esac
  done
}

# "<total KB><TAB><dir1> X.X GB, ... (total Y.Y GB)"
mb_r_mirror_sizes() {
  local s kb total=0 line="" IFS=$' \t\n'
  local dirs="${MB_MDIRS:-.build build mobile/.build mobile/shared/build mobile/android/app/build}"
  for s in $dirs; do
    if [ -d "$1/$s" ] && [ ! -L "$1/$s" ]; then
      kb="$(mb_r_kb "$1/$s")"
      total=$(( total + kb ))
      line="$line${line:+, }$s $(mb_r_gb "$kb")"
    fi
  done
  [ -n "$line" ] || line="none"
  printf '%s\t%s (total %s)' "$total" "$line" "$(mb_r_gb "$total")"
}

mb_r_cwd_of() { lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1; }
mb_r_build_pids() {
  local u; u=$(id -u)
  { pgrep -u "$u" -x xcodebuild; pgrep -u "$u" -x make; pgrep -u "$u" -x gmake
    pgrep -u "$u" -f GradleWrapperMain; pgrep -u "$u" -f org.gradle.launcher.GradleMain; } 2>/dev/null | sort -u
}
mb_r_builds_in() { # <root>
  local pid cwd hits="" real
  real="$(cd "$1" 2>/dev/null && pwd -P)"; [ -n "$real" ] || real="$1"
  for pid in $(mb_r_build_pids); do
    kill -0 "$pid" 2>/dev/null || continue
    cwd="$(mb_r_cwd_of "$pid")"
    if [ -z "$cwd" ]; then hits="$hits $pid?"; continue; fi
    case "$cwd/" in "$1"/*|"$real"/*) hits="$hits $pid" ;; esac
  done
  printf '%s' "${hits# }"
}

# THE definition of what is rebuildable, one TAB-separated record per line:
#   contents <dir> <label>  folder kept, children emptied
#   path     <path> <label> deleted whole
#   simcache <dir> <label>  shut-down simulator cache, emptied whole
#   note     <message>      informational only
mb_r_reclaim_set() {
  local d n stale l wt="${MB_WT_REL:-.worktrees}"
  printf 'contents\t%s\t%s\n' "$HOME/Library/Developer/Xcode/DerivedData"       "Xcode DerivedData"
  printf 'contents\t%s\t%s\n' "$HOME/Library/Developer/Xcode/iOS DeviceSupport" "iOS DeviceSupport"
  [ -d "$HOME/${MB_STATE:-.simbr}/trash" ] &&
    printf 'contents\t%s\t%s\n' "$HOME/${MB_STATE:-.simbr}/trash" "Simbr leftover trash"
  mb_r_sim_cache_set
  mb_r_mirror_build_dirs_for "$MB_PROJ" "main mirror"
  [ -n "$wt" ] || return 0
  for d in "$MB_PROJ/$wt"/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"; n="${d##*/}"
    stale=0
    if [ "$PRUNE" = "1" ]; then
      stale=1
      case "$n" in *[!A-Za-z0-9._-]*) stale=0;; esac
      for l in $LIVE; do [ "$l" = "$n" ] && { stale=0; break; }; done
    fi
    if [ "$stale" = "1" ] && mb_r_has_archive "$d"; then
      printf 'note\t%s\t\n' "mirror of deleted worktree '$n' kept: it holds a release archive (clearing the rest of its build outputs)"
      stale=0
    fi
    if [ "$stale" = "1" ]; then printf 'path\t%s\t%s\n' "$d" "mirror of deleted worktree '$n'"
    else
      mb_r_mirror_build_dirs_for "$d" "worktree '$n'"
      [ -L "$d" ] || mb_r_nested_mirrors "$d" | while IFS= read -r m; do
        mb_r_mirror_build_dirs_for "$m" "worktree '${m#"$MB_PROJ/$wt"/}'"
      done
    fi
  done
}

mb_r_derived_by_age() {
  local root bd dd IFS=$' \t\n'
  mb_r_mirror_roots | while IFS= read -r root; do
    [ "$root" = "$1" ] && continue
    for bd in ${MB_BDIRS:-.build mobile/.build}; do
      dd="$root/$bd/xcode-derived"
      [ -d "$dd" ] && printf '%s\t%s\n' "$(mb_r_last_used "$dd")" "$dd"
    done
  done
}

mb_r_is_skip_build_path() { # <skip root> <path>
  local bd IFS=$' \t\n'
  for bd in ${MB_BDIRS:-.build mobile/.build}; do
    case "$2" in "$1/$bd"/*) return 0;; esac
  done
  return 1
}

mb_r_auto_candidates() {
  local kind path label c
  mb_r_reclaim_set | while IFS=$'\t' read -r kind path label; do
    case "$kind" in
      contents)
        # Skip global iOS DeviceSupport during automatic pre-build self-heal by
        # default (slow to re-download for physical devices; manual `reclaim-disk`
        # still clears it, or set MB_DISK_AUTO_INCLUDE_DEVICESUPPORT=1).
        if [ "${MB_AUTO_DEV_SUPPORT:-0}" != "1" ] && [ "$path" = "$HOME/Library/Developer/Xcode/iOS DeviceSupport" ]; then
          continue
        fi
        for c in "$path"/* "$path"/.[!.]*; do
          [ -e "$c" ] && printf '%s\t%s\t%s\n' "$(mb_r_last_used "$c")" "$c" "$label ${c##*/}"
        done ;;
      simcache)
        printf '%s\t%s\t%s\n' "$(mb_r_mtime "$path")" "$path" "$label" ;;
      path)
        mb_r_is_skip_build_path "$1" "$path" && continue
        printf '%s\t%s\t%s\n' "$(mb_r_last_used "$path")" "$path" "$label" ;;
    esac
  done
}
LIB
}

# Names of worktrees that exist on THIS (PC) side, one per line.
mb_local_worktree_names() {
  local wt="${MB_WORKTREES_REL#/}" dir d n rc=0
  [ -n "$wt" ] || return 1
  dir="$MB_LOCAL_ROOT/$wt"
  [ -d "$dir" ] || return 1
  for d in "$dir"/* "$dir"/.[!.]*; do
    [ -d "$d" ] || [ -L "$d" ] || continue
    n="${d##*/}"
    case "$n" in ''|*[!A-Za-z0-9._-]*) rc=1; continue;; esac
    printf '%s\n' "$n"
  done
  return "$rc"
}

# Mac-side project paths of every OTHER profile configured on this PC.
mb_other_profile_projects() {
  local h ws name prof
  for h in "$HOME/.simbr" "$HOME"/.simbr-*; do
    [ -f "$h/config.toml" ] || continue
    [ "$h/config.toml" = "$MB_CONFIG" ] && continue
    case "$h" in "$HOME/.simbr") prof=default ;; *) prof="${h##*/.simbr-}" ;; esac
    ws="$(python3 "$MB_ROOT/lib/cfg.py" "$h/config.toml" "mac.$prof.mac_workspace" 2>/dev/null)" || continue
    name="$(python3 "$MB_ROOT/lib/cfg.py" "$h/config.toml" workspace.name 2>/dev/null)" || continue
    [ -n "$ws" ] && [ -n "$name" ] && printf '%s/%s\n' "$ws" "$name"
  done
}

reclaim_usage() {
  cat <<'USAGE'
usage: simbr reclaim-disk [--dry-run] | --auto [--dry-run]
  Frees Mac disk by deleting rebuildable outputs only:
    - Xcode DerivedData and iOS DeviceSupport
    - inside each shut-down simulator: its symbol cache and XCTest UI-test
      attachments (never a booted simulator, never apps or app data)
    - build outputs (.build / mobile/.build, configurable via disk.build_dirs)
      in this workspace's mirror and every worktree mirror, preserving iOS
      release archives (*.xcarchive: shipped dSYMs)
    - whole mirrors of worktrees that no longer exist on this PC (kept, minus
      rebuildable outputs, if they hold a release archive)
    - any leftover Simbr trash from interrupted cleans
  Never deletes a simulator, its apps or data, an Android AVD, source files of
  a live mirror, or another profile's workspace. Refuses while a build runs.
  --dry-run   list what would be deleted, with sizes; delete nothing
  --auto      run only what every `simbr make` runs before a build: below
              MB_DISK_WARN_GB (25) free keep only the Xcode derived data of the
              MB_DERIVED_KEEP (4) most recently built mirrors, and below
              MB_DISK_AUTORECLAIM_GB (15) free delete rebuildable outputs oldest
              first until MB_DISK_AUTORECLAIM_TARGET_GB (30) is free.

usage: simbr reclaim-disk --mirror <worktree folder> [--over-gb N] [--dry-run]
  Clears ONE worktree's build output on the Mac (configurable via
  disk.mirror_build_dirs; release archives and source stay). <worktree folder>
  must be inside this workspace's worktrees dir (default .worktrees/,
  configurable via workspace.worktrees_dir). Refuses only while a build runs
  inside that mirror; builds in other mirrors carry on.
  --over-gb N  a cap: delete only when build outputs exceed N GB
  --dry-run    say what it would delete; delete nothing
USAGE
}

cmd_reclaim_disk() {
  local a; for a in "$@"; do case "$a" in -h|--help) reclaim_usage; return 0;; esac; done
  load_profile
  case " $* " in *" --mirror "*) mb_reclaim_mirror "$@"; return ;; esac
  case " $* " in
    *" --dry-run "*|*" -n "*) ;;
    *) mb_build_lock_acquire "reclaim-disk" || return $?
       trap 'mb_build_lock_release' EXIT ;;
  esac
  mb_ssh_ensure
  local rc=0
  case " $* " in
    *" --auto "*)
      local d=""; case " $* " in *" --dry-run "*|*" -n "*) d=--dry-run;; esac
      local here; here="$(mac_path_for "$PWD")"
      mb_disk_self_heal $d "$(mb_mirror_root_for "${here:-$MB_MAC_PROJECT}")" || rc=$? ;;
    *) mb_reclaim_disk "$@" || rc=$? ;;
  esac
  mb_build_lock_release
  return "$rc"
}

mb_reclaim_disk() {
  local dry=0 a
  for a in "$@"; do case "$a" in
    --dry-run|-n) dry=1 ;;
    *) die "reclaim-disk: unknown option $a (see: simbr reclaim-disk --help)" ;;
  esac; done

  local wt_rel="${MB_WORKTREES_REL#/}" live="" prune=1
  if ! live="$(mb_local_worktree_names)"; then
    prune=0
    if [ -n "$wt_rel" ] && [ -d "$MB_LOCAL_ROOT/$wt_rel" ]; then
      warn "could not list every worktree under $MB_LOCAL_ROOT/$wt_rel (a name outside A-Z a-z 0-9 . _ -) — leaving every worktree mirror on the Mac in place (only its build outputs are cleared)."
    fi
  fi
  local protect; protect="$(mb_other_profile_projects)"

  info "reclaiming rebuildable Mac disk for $MB_MAC_PROJECT$([ "$dry" -eq 1 ] && echo ' (dry run: nothing is deleted)') ..."
  printf '%s\n%s\n' "$(mb_remote_disk_lib)" "$(cat <<'REMOTE'
set +e
fail() { echo "REFUSED: $*"; exit 3; }

scope="$(mb_r_scope_problem)"; [ -z "$scope" ] || fail "$scope"

busy="$(mb_r_build_running)"
if [ -n "$busy" ]; then
  [ "$DRY" = "1" ] || fail "a build is running on the Mac ($busy). Deleting caches under it would break it — run this again once it finishes."
  echo "  note: a build is running ($busy) — a real run would refuse until it finishes."
fi

kb_free() { mb_r_free_kb; }
gb() { mb_r_gb "$@"; }
before="$(kb_free)"
echo "  free before: $(gb "$before")"

total=0
reclaim() {
  local path="$1" label="$2" kb
  [ -e "$path" ] || return 0
  kb="$(mb_r_kb "$path")"
  total=$(( total + kb ))
  if [ "$DRY" = "1" ]; then echo "  would delete $label ($(gb "$kb")): $path"
  else rm -rf "$path"; echo "  deleted $label ($(gb "$kb")): $path"; fi
}
reclaim_contents() {
  local dir="$1" label="$2" kb
  [ -d "$dir" ] || return 0
  kb="$(mb_r_kb "$dir")"
  total=$(( total + kb ))
  if [ "$DRY" = "1" ]; then echo "  would empty $label ($(gb "$kb")): $dir"
  else mb_r_empty_dir "$dir"; echo "  emptied $label ($(gb "$kb")): $dir"; fi
}

while IFS= read -r mc; do
  [ -n "$mc" ] || continue
  echo "  truncated .pcm module files (left by a disk-full write) in: $mc"
done < <(mb_r_mirror_roots | while IFS= read -r r; do mb_r_bad_pcm_caches "$r"; done)

while IFS=$'\t' read -r kind path label; do
  case "$kind" in
    contents) reclaim_contents "$path" "$label" ;;
    simcache) if mb_r_sim_now_busy "$path"; then echo "  kept $label: the simulator was booted since the listing"
              else reclaim_contents "$path" "$label"; fi ;;
    path)     reclaim "$path" "$label" ;;
    note)     echo "  $path" ;;
  esac
done < <(mb_r_reclaim_set)

after="$(kb_free)"
if [ "$DRY" = "1" ]; then echo "  would free about $(gb "$total"); free now: $(gb "$after")"
else echo "  freed about $(gb "$total"); free before: $(gb "$before") -> after: $(gb "$after")"; fi
true
REMOTE
)" | mb_ssh "MB_PROJ=$(printf '%q' "$MB_MAC_PROJECT") MB_WT_REL=$(printf '%q' "$wt_rel") MB_BDIRS=$(printf '%q' "$MB_BUILD_DIRS") MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_PROTECT=$(printf '%q' "$protect") LIVE=$(printf '%q' "$(printf '%s ' $live)") PRUNE=$prune DRY=$dry bash -s" 2>&1
  local rc="${PIPESTATUS[1]}"
  [ "$rc" -eq 0 ] || { err "reclaim-disk did not run (see the REFUSED line above)."; return "$rc"; }
  [ "$dry" -eq 1 ] && info "dry run only — run without --dry-run to delete." \
                   || info "done. Everything removed is rebuilt by the next build (expect the first one to be slower)."
  return 0
}

mb_reclaim_mirror() {
  local dry=0 over="" pc="" wt_rel="${MB_WORKTREES_REL#/}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --mirror)  pc="${2:-}"; shift 2 || { err "reclaim-disk: --mirror needs a folder"; return 2; } ;;
      --over-gb) over="${2:-}"; shift 2 || { err "reclaim-disk: --over-gb needs a number"; return 2; } ;;
      --dry-run|-n) dry=1; shift ;;
      *) err "reclaim-disk: unknown option $1 (see: simbr reclaim-disk --help)"; return 2 ;;
    esac
  done
  [ -n "$pc" ] || { err "reclaim-disk: --mirror needs a folder"; return 2; }
  case "$over" in '') over=0 ;; *[!0-9]*) err "reclaim-disk: --over-gb takes whole GB, not '$over'"; return 2 ;; esac
  local cap_kb=0
  [ "$over" -gt 0 ] && cap_kb="${MB_MIRROR_CAP_KB:-$(mb_gb_kb "$over")}"
  local abs root name rest
  root="$(cd "$MB_LOCAL_ROOT" 2>/dev/null && pwd -P)" || root="${MB_LOCAL_ROOT%/}"
  abs="$(cd "$pc" 2>/dev/null && pwd -P)" || abs="$pc"
  case "$abs" in
    "$root/$wt_rel"/?*) rest="${abs#"$root/$wt_rel"/}"; name="${rest%%/*}" ;;
    *) echo "REFUSED: $pc is not a worktree of this workspace ($root/$wt_rel/<name>) — not cleaning anything"
       return 3 ;;
  esac
  case "$name" in
    .|..|*[!A-Za-z0-9._-]*) echo "REFUSED: worktree name '$name' is '.', '..' or has characters outside A-Z a-z 0-9 . _ - — not cleaning anything"; return 3 ;;
  esac
  local mirror="$MB_MAC_PROJECT/$wt_rel/$name"
  local protect; protect="$(mb_other_profile_projects)"
  mb_ssh_ensure

  printf '%s\n%s\n' "$(mb_remote_disk_lib)" "$(cat <<'REMOTE'
set +e
fail() { echo "REFUSED: $*"; exit 3; }
scope="$(mb_r_scope_problem)"; [ -z "$scope" ] || fail "$scope"
[ -L "$MIRROR" ] && fail "$MIRROR is a symlink"
if [ ! -d "$MIRROR" ]; then echo "mirror clean: $NAME: no copy on the Mac ($MIRROR), nothing to clean"; exit 0; fi
sz="$(mb_r_mirror_sizes "$MIRROR")"; total="${sz%%$'\t'*}"; sizes="${sz#*$'\t'}"
echo "  before: $sizes"
if [ "$CAP_KB" -gt 0 ] && [ "$total" -le "$CAP_KB" ]; then
  echo "mirror clean: $NAME: kept $(mb_r_gb "$total") of build output (within the $(mb_r_gb "$CAP_KB") cap; the next build reuses it)"
  exit 0
fi
[ "$total" -gt 0 ] || { echo "mirror clean: $NAME: no build output to clean"; exit 0; }
busy="$(mb_r_builds_in "$MIRROR")"
if [ -n "$busy" ]; then
  [ "$DRY" = "1" ] || fail "a build is running in $NAME's copy (pid $busy) — deleting its output under it would break it; the next clean gets it"
  echo "  note: a build is running in this copy (pid $busy) — a real run would refuse."
fi
free0="$(mb_r_free_kb)"
# Move aside first (same-volume instant rename), delete second: an interrupted
# clean never leaves a half-deleted build folder in the mirror.
TRASH="$HOME/${MB_STATE:-.simbr}/trash"; run="$TRASH/$NAME.$$.$(date +%s)"
[ "$DRY" = "1" ] || mkdir -p "$run" || fail "could not make $run"
n=0
while IFS=$'\t' read -r kind path label; do
  case "$kind" in
    path) if [ "$DRY" = "1" ]; then echo "  would delete $label: $path"
          else n=$(( n + 1 ))
               mv "$path" "$run/$n" 2>/dev/null || rm -rf "$path"
               echo "  deleted $label: $path"; fi ;;
    note) echo "  $path" ;;
  esac
done < <(mb_r_mirror_build_set "$MIRROR" "$NAME")
if [ "$DRY" = "1" ]; then echo "mirror clean: $NAME: would free about $(mb_r_gb "$total") (dry run, nothing deleted)"; exit 0; fi
sz="$(mb_r_mirror_sizes "$MIRROR")"; left="${sz%%$'\t'*}"; sizes="${sz#*$'\t'}"
echo "  after: $sizes"
rm -rf "$run" 2>/dev/null
echo "mirror clean: $NAME: freed about $(mb_r_gb $(( total - left ))) of build output; Mac free disk $(mb_r_gb "$free0") -> $(mb_r_gb "$(mb_r_free_kb)")"
true
REMOTE
)" | mb_ssh "MB_PROJ=$(printf '%q' "$MB_MAC_PROJECT") MB_WT_REL=$(printf '%q' "$wt_rel") MB_BDIRS=$(printf '%q' "$MB_BUILD_DIRS") MB_MDIRS=$(printf '%q' "$MB_MIRROR_BUILD_DIRS") MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_PROTECT=$(printf '%q' "$protect") MIRROR=$(printf '%q' "$mirror") NAME=$(printf '%q' "$name") CAP_KB=$cap_kb DRY=$dry bash -s" 2>&1
  return "${PIPESTATUS[1]}"
}

# Innermost worktree mirror holding a Mac-side path, else the main mirror.
mb_mirror_root_for() {
  local p="$1" root="$MB_MAC_PROJECT" wt_rel="${MB_WORKTREES_REL#/}" rest wt
  [ -n "$wt_rel" ] || { printf '%s' "$root"; return; }
  while :; do
    case "$p" in
      "$root/$wt_rel"/?*)
        rest="${p#"$root/$wt_rel"/}"; wt="${rest%%/*}"
        case "$wt" in ''|.|..) break ;; esac
        root="$root/$wt_rel/$wt" ;;
      *) break ;;
    esac
  done
  printf '%s' "$root"
}

mb_gb_kb() { local v="$1"; case "$v" in ''|*[!0-9]*) v=0;; esac; printf '%s' $(( v * 1048576 )); }

# Pre-build self-heal: caps mirrors' xcode-derived under MB_DISK_WARN_GB and
# auto-reclaims oldest rebuildable outputs below MB_DISK_AUTORECLAIM_GB.
mb_disk_self_heal() {
  local dry=0
  [ "${1:-}" = "--dry-run" ] && { dry=1; shift; }
  local skip="${1:-$MB_MAC_PROJECT}" wt_rel="${MB_WORKTREES_REL#/}"
  local keep="$MB_DERIVED_KEEP"; case "$keep" in ''|*[!0-9]*) keep=4;; esac
  local trigger="${MB_DISK_AUTORECLAIM_KB:-$(mb_gb_kb "$MB_DISK_AUTORECLAIM_GB")}"
  local target="${MB_DISK_AUTORECLAIM_TARGET_KB:-$(mb_gb_kb "$MB_DISK_AUTORECLAIM_TARGET_GB")}"
  [ "$target" -ge "$trigger" ] 2>/dev/null || target="$trigger"
  local capbelow="${MB_DERIVED_CAP_BELOW_KB:-$(mb_gb_kb "$MB_DISK_WARN_GB")}"
  local live="" prune=1
  live="$(mb_local_worktree_names)" || prune=0
  local protect; protect="$(mb_other_profile_projects)"

  local out rc
  out="$(printf '%s\n%s\n' "$(mb_remote_disk_lib)" "$(cat <<'REMOTE'
set +e
scope="$(mb_r_scope_problem)"
[ -z "$scope" ] || { echo "SKIP not cleaning up: $scope"; exit 0; }
busy="$(mb_r_build_running)"
if [ -n "$busy" ]; then
  [ "$DRY" = "1" ] || { echo "SKIP not cleaning up: a build is running on the Mac ($busy)"; exit 0; }
  echo "  note: a build is running ($busy) — a real run would skip cleaning up."
fi
verb() { [ "$DRY" = "1" ] && printf 'would delete' || printf 'deleted'; }
free0="$(mb_r_free_kb)"; case "$free0" in ''|*[!0-9]*) free0="";; esac
freed=0; capped=""

capnow=0
if [ "$KEEP" -gt 0 ] && [ -n "$free0" ]; then
  if [ "$free0" -lt "$CAPBELOW" ]; then capnow=1
  elif [ "$DRY" = "1" ]; then capnow=1; echo "  derived-data cap: $(mb_r_gb "$free0") free is above the $(mb_r_gb "$CAPBELOW") warning line, so a build would not cap now. What it would keep and delete:"
  fi
fi
if [ "$capnow" = "1" ]; then
  others="$(mb_r_derived_by_age "$SKIP" | sort -rn)"
  [ "$DRY" = "1" ] && echo "  derived-data cap: keeping $KEEP — this build's mirror ($SKIP) and the $(( KEEP - 1 )) most recently built others"
  n=1
  while IFS=$'\t' read -r t dd; do
    [ -n "$dd" ] || continue
    if [ "$n" -lt "$KEEP" ]; then
      n=$(( n + 1 ))
      [ "$DRY" = "1" ] && echo "  keep derived data (last built $(mb_r_date "$t")): $dd"
      continue
    fi
    kb="$(mb_r_kb "$dd")"; freed=$(( freed + kb )); capped="$capped$dd"$'\n'
    [ "$DRY" = "1" ] || rm -rf "$dd"
    echo "  $(verb) derived data over the cap of $KEEP ($(mb_r_gb "$kb"), last built $(mb_r_date "$t")): $dd"
  done <<< "$others"
fi

[ -n "$free0" ] || { echo "  could not read free space — skipping the auto-reclaim."; exit 0; }
est=$(( free0 + freed ))
if [ "$TRIGGER" -le 0 ] || { [ "$est" -ge "$TRIGGER" ] && [ "$DRY" != "1" ]; }; then exit 0; fi
if [ "$est" -ge "$TRIGGER" ]; then
  echo "  auto-reclaim: $(mb_r_gb "$est") free is above the $(mb_r_gb "$TRIGGER") trigger, so a build would not run it now. Order it would delete in, oldest first, until $(mb_r_gb "$TARGET") is free:"
  est=0
else
  echo "  auto-reclaim: $(mb_r_gb "$est") free, under $(mb_r_gb "$TRIGGER") — deleting rebuildable outputs oldest first until $(mb_r_gb "$TARGET") is free"
fi
cands="$(mb_r_auto_candidates "$SKIP" | sort -n)"
gone=0
while IFS=$'\t' read -r t path label; do
  [ -n "$path" ] || continue
  case "$capped" in *"$path"$'\n'*) continue;; esac
  if [ "$est" -ge "$TARGET" ]; then
    [ "$DRY" = "1" ] && echo "  would keep (target reached) $label (last used $(mb_r_date "$t")): $path"
    continue
  fi
  if mb_r_sim_now_busy "$path"; then echo "  kept $label: the simulator was booted since the listing"; continue; fi
  kb="$(mb_r_kb "$path")"; est=$(( est + kb )); gone=$(( gone + kb ))
  if [ "$DRY" != "1" ]; then
    if mb_r_in_sims "$path"; then mb_r_empty_dir "$path"; else rm -rf "$path"; fi
  fi
  echo "  $(verb) $label ($(mb_r_gb "$kb"), last used $(mb_r_date "$t")): $path"
done <<< "$cands"
if [ "$DRY" = "1" ]; then echo "  auto-reclaim would free about $(mb_r_gb "$gone")"
else echo "  auto-reclaim freed about $(mb_r_gb "$(( gone + freed ))"); free before: $(mb_r_gb "$free0") -> after: $(mb_r_gb "$(mb_r_free_kb)")"
  [ "$est" -ge "$TARGET" ] || echo "  auto-reclaim ran out of rebuildable outputs short of $(mb_r_gb "$TARGET") (this build's own mirror is never touched; $RECLAIM_HINT clears it too)"
fi
true
REMOTE
)" | mb_ssh "MB_PROJ=$(printf '%q' "$MB_MAC_PROJECT") MB_WT_REL=$(printf '%q' "$wt_rel") MB_BDIRS=$(printf '%q' "$MB_BUILD_DIRS") MB_STATE=$(printf '%q' "$MB_MAC_STATE_DIR") MB_PROTECT=$(printf '%q' "$protect") RECLAIM_HINT=$(printf '%q' "$MB_DISK_RECLAIM_HINT") LIVE=$(printf '%q' "$(printf '%s ' $live)") PRUNE=$prune SKIP=$(printf '%q' "$skip") KEEP=$keep TRIGGER=$trigger TARGET=$target CAPBELOW=$capbelow MB_AUTO_DEV_SUPPORT=${MB_DISK_AUTO_INCLUDE_DEVICESUPPORT:-0} DRY=$dry bash -s" 2>&1)"
  rc=$?
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      SKIP\ *) warn "pre-build disk cleanup: ${line#SKIP }" ;;
      *)       info "${line#  }" ;;
    esac
  done <<< "$out"
  [ "$rc" -eq 0 ] || warn "pre-build disk cleanup stopped part-way or did not run (exit $rc) — carrying on with the build."
  return 0
}

# Doctor's disk section: free-space verdict + truncated-module-file repair.
mb_doctor_disk() {
  local kb verdict wt_rel="${MB_WORKTREES_REL#/}"
  kb="$(mb_ssh "$(mb_remote_disk_probe)" </dev/null 2>/dev/null | tr -d '[:space:]')"
  verdict="$(mb_disk_verdict "$kb")"
  case "$verdict" in
    ok)      _pass "Mac free disk $(mb_kb_gb "$kb")" ;;
    warn)    _warn "Mac free disk $(mb_kb_gb "$kb") — under ${MB_DISK_WARN_GB} GB (builds stop below ${MB_DISK_MIN_GB} GB). Clear rebuildable caches: $MB_DISK_RECLAIM_HINT" ;;
    refuse)  _fail "Mac free disk $(mb_kb_gb "$kb") — under ${MB_DISK_MIN_GB} GB, builds are refused. Clear rebuildable caches: $MB_DISK_RECLAIM_HINT" ;;
    unknown) _warn "could not read Mac free disk space" ;;
  esac

  local out
  out="$(printf '%s\n%s\n' "$(mb_remote_disk_lib)" "$(cat <<'REMOTE'
set +e
bad="$(mb_r_mirror_roots | while IFS= read -r r; do mb_r_bad_pcm_caches "$r"; done)"
[ -n "$bad" ] || { echo "CLEAN"; exit 0; }
busy="$(mb_r_build_running)"
while IFS= read -r mc; do
  [ -n "$mc" ] || continue
  if [ -n "$busy" ]; then echo "BUSY $mc"
  else rm -rf "$mc" && echo "FIXED $mc" || echo "FAILED $mc"; fi
done <<< "$bad"
true
REMOTE
)" | mb_ssh "MB_PROJ=$(printf '%q' "$MB_MAC_PROJECT") MB_WT_REL=$(printf '%q' "$wt_rel") MB_BDIRS=$(printf '%q' "$MB_BUILD_DIRS") bash -s" 2>/dev/null)"
  local line
  while IFS= read -r line; do
    case "$line" in
      CLEAN)     _pass "no truncated Xcode module files in the mirrors" ;;
      FIXED\ *)  _warn "removed ${line#FIXED } — it held truncated .pcm files ('pcm is not a valid module file: file too small'); the next iOS build rebuilds it" ;;
      BUSY\ *)   _warn "truncated .pcm files in ${line#BUSY } — a build is running, so left in place; rerun doctor (or $MB_DISK_RECLAIM_HINT) once it finishes" ;;
      FAILED\ *) _fail "could not remove ${line#FAILED } (truncated .pcm files; iOS builds will keep failing on them)" ;;
      *)         _warn "unexpected reply while scanning for truncated Xcode module files: $line" ;;
    esac
  done <<< "$out"
  [ -n "$out" ] || _warn "could not scan the mirrors for truncated Xcode module files (rerun doctor; if iOS builds fail with 'pcm … file too small': $MB_DISK_RECLAIM_HINT)"
}
