#!/usr/bin/env bash
# Regression test for which Mutagen session serves a path (`mb_sync_target` in
# lib/sync.sh).
#
# Invariant: a command syncs the checkout it builds (the innermost worktree
# holding $PWD, or the main checkout). Supports custom worktrees_dir as well as
# nested worktrees. Pure path logic: no Mac, no Mutagen daemon.
#
# Run: tests/test-sync-target.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile          # skip cwd-based profile autodetect
. "$MB_ROOT/lib/common.sh"
. "$MB_ROOT/lib/sync.sh"

MB_NAME=myapp
MB_LOCAL_ROOT=/pc/myapp
MB_MAC_PROJECT=/mac/myapp
WT=.worktrees
MB_WORKTREES_REL="$WT"

PASS=0 FAIL=0
ok()  { printf '  ok    %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }
expect() {
  local label="$1" got want
  mb_sync_target "$2"
  got="$MB_SYNC_KIND|$MB_SYNC_NAME|$MB_SYNC_ALPHA|$MB_SYNC_BETA"
  want="$3|$4|$5|$6"
  [ "$got" = "$want" ] && ok "$label" || bad "$label
          want $want
          got  $got"
}

echo "main checkout:"
expect "root itself"            "$MB_LOCAL_ROOT"            root mb-myapp "$MB_LOCAL_ROOT" "$MB_MAC_PROJECT"
expect "root subdir"            "$MB_LOCAL_ROOT/mobile/ios" root mb-myapp "$MB_LOCAL_ROOT" "$MB_MAC_PROJECT"
expect "worktrees dir itself"   "$MB_LOCAL_ROOT/$WT"        root mb-myapp "$MB_LOCAL_ROOT" "$MB_MAC_PROJECT"

echo "worktree checkout:"
expect "worktree root"   "$MB_LOCAL_ROOT/$WT/feat-a" \
  worktree mb-myapp--feat-a "$MB_LOCAL_ROOT/$WT/feat-a" "$MB_MAC_PROJECT/$WT/feat-a"
expect "worktree subdir" "$MB_LOCAL_ROOT/$WT/feat-a/mobile/shared" \
  worktree mb-myapp--feat-a "$MB_LOCAL_ROOT/$WT/feat-a" "$MB_MAC_PROJECT/$WT/feat-a"
expect "worktree's own worktrees dir" "$MB_LOCAL_ROOT/$WT/feat-a/$WT" \
  worktree mb-myapp--feat-a "$MB_LOCAL_ROOT/$WT/feat-a" "$MB_MAC_PROJECT/$WT/feat-a"
expect "name sanitised ('.' and '_' -> '-')" "$MB_LOCAL_ROOT/$WT/branch_a.1/x" \
  worktree mb-myapp--branch-a-1 "$MB_LOCAL_ROOT/$WT/branch_a.1" "$MB_MAC_PROJECT/$WT/branch_a.1"

echo "nested worktree:"
N="$WT/feat-a/$WT/inner"
expect "nested worktree root"   "$MB_LOCAL_ROOT/$N" \
  worktree mb-myapp--feat-a--worktrees-inner "$MB_LOCAL_ROOT/$N" "$MB_MAC_PROJECT/$N"
expect "nested worktree subdir" "$MB_LOCAL_ROOT/$N/mobile/ios" \
  worktree mb-myapp--feat-a--worktrees-inner "$MB_LOCAL_ROOT/$N" "$MB_MAC_PROJECT/$N"
mb_sync_target "$MB_LOCAL_ROOT/$N/mobile"
[ "$MB_SYNC_ALPHA" = "$(mb_tree_root_for "$MB_LOCAL_ROOT/$N/mobile")" ] && [ "$MB_SYNC_BETA" = "$(mac_path_for "$MB_LOCAL_ROOT/$N/mobile" | sed "s#/mobile\$##")" ] \
  && ok "nested: syncs the same checkout the build runs in" || bad "nested: sync folder differs ($MB_SYNC_ALPHA)"

echo "nested worktree synced once (parent session ignores /$WT):"
ign="$(mb_sync_ignores | tr '\0' '\n')"
printf '%s\n' "$ign" | grep -qx -- "--ignore=/$WT" \
  && ok "every session ignores the root-anchored /$WT" || bad "no root-anchored /$WT ignore"
mb_sync_target "$MB_LOCAL_ROOT/$WT/feat-a/mobile"; outer="$MB_SYNC_ALPHA"
mb_sync_target "$MB_LOCAL_ROOT/$N/mobile";         inner="$MB_SYNC_ALPHA"
case "$inner" in "$outer/$WT"/*) ok "nested tree sits under parent session's ignored /$WT" ;;
                 *) bad "nested tree ($inner) not under $outer/$WT" ;; esac

echo "custom worktrees_dir (e.g. .custom/worktrees):"
( MB_WORKTREES_REL=".custom/worktrees"
  mb_sync_target "$MB_LOCAL_ROOT/.custom/worktrees/w1/src"
  [ "$MB_SYNC_KIND|$MB_SYNC_NAME" = "worktree|mb-myapp--w1" ] ) \
  && ok "custom worktrees_dir routes cleanly" || bad "custom worktrees_dir failed"

echo "outside workspace (falls back to root):"
expect "unrelated path"           /elsewhere/x                 root mb-myapp "$MB_LOCAL_ROOT" "$MB_MAC_PROJECT"
expect "sibling with root prefix" "$MB_LOCAL_ROOT-other/$WT/x" root mb-myapp "$MB_LOCAL_ROOT" "$MB_MAC_PROJECT"
expect "a '..' worktree name"     "$MB_LOCAL_ROOT/$WT/../x"    root mb-myapp "$MB_LOCAL_ROOT" "$MB_MAC_PROJECT"
( MB_LOCAL_ROOT=""; mb_sync_target "/pc/myapp/$WT/feat-a"; [ "$MB_SYNC_KIND|$MB_SYNC_NAME" = "root|mb-myapp" ] ) \
  && ok "no local_root configured -> root session" || bad "no local_root configured"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
