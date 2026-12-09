#!/usr/bin/env bash
# Regression test for the narrow reverse channel (`mb_pull`) run from a worktree.
#
# Invariant: a pull writes into the checkout the command ran in, from that
# checkout's Mac copy, and nowhere else (including nested worktrees).
# No Mac required: rsync's `<profile>:<path>` source is rewritten to a local sandbox.
#
# Run: tests/test-pull-worktree.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile
. "$MB_ROOT/lib/common.sh"
. "$MB_ROOT/lib/sync.sh"

SANDBOX="$(mktemp -d)"
trap '[ -n "$SANDBOX" ] && rm -rf "$SANDBOX"' EXIT
MB_LOCAL_ROOT="$SANDBOX/pc/myapp"
MB_MAC_PROJECT="$SANDBOX/mac/myapp"
WT_REL=.worktrees
MB_WORKTREES_REL="$WT_REL"

REAL_RSYNC="$(command -v rsync)" || { echo "rsync not installed"; exit 1; }
rsync() {
  local -a a=(); local x
  for x in "$@"; do case "$x" in "$MB_PROFILE":*) a+=("${x#"$MB_PROFILE":}") ;; *) a+=("$x") ;; esac; done
  "$REAL_RSYNC" "${a[@]}"
}

PASS=0 FAIL=0
ok()  { printf '  ok    %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }
put() { mkdir -p "$(dirname "$1")"; printf '%s' "$2" > "$1"; }
has() {
  if [ -f "$1" ] && [ "$(cat "$1")" = "$2" ]; then ok "$3"
  else bad "$3 (got: $( [ -f "$1" ] && cat "$1" || echo '<missing>'))"; fi
}
pull_in() { (cd "$1" && mb_pull "${@:2}") 2>/dev/null; }

SPEC=mobile/openapi-spec.json
GEN=mobile/shared/build/generated/openapi/
GENF=mobile/shared/build/generated/openapi/src/Api.kt

for t in "" "$WT_REL/wt-a/" "$WT_REL/wt-b/" "$WT_REL/wt-a/$WT_REL/inner/"; do
  name="${t:-main/}"; name="${name%/}"; name="${name##*/}"
  put "$MB_MAC_PROJECT/$t$SPEC" "mac-$name-spec"
  put "$MB_MAC_PROJECT/$t$GENF" "mac-$name-api"
  put "$MB_LOCAL_ROOT/$t$SPEC" "pc-$name-old"
  mkdir -p "$MB_LOCAL_ROOT/${t}mobile"
done

echo "mb_tree_root_for:"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT")" = "$MB_LOCAL_ROOT" ] && ok "main root -> main root" || bad "main root"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT/mobile/shared")" = "$MB_LOCAL_ROOT" ] && ok "main subdir -> main root" || bad "main subdir"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT/$WT_REL/wt-a/mobile/ios")" = "$MB_LOCAL_ROOT/$WT_REL/wt-a" ] && ok "worktree subdir -> worktree root" || bad "worktree subdir"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT/$WT_REL/wt-a")" = "$MB_LOCAL_ROOT/$WT_REL/wt-a" ] && ok "worktree root -> itself" || bad "worktree root"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT/$WT_REL")" = "$MB_LOCAL_ROOT" ] && ok "worktrees dir itself -> main root" || bad "worktrees dir itself"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT/$WT_REL/..")" = "$MB_LOCAL_ROOT" ] && ok "worktrees/.. -> main root" || bad "worktrees/.."
[ "$(mb_tree_root_for "/elsewhere/x")" = "$MB_LOCAL_ROOT" ] && ok "outside workspace -> main root" || bad "outside workspace"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT-other/x")" = "$MB_LOCAL_ROOT" ] && ok "sibling with root prefix -> main root" || bad "sibling prefix"
[ "$(mb_tree_root_for "$MB_LOCAL_ROOT/$WT_REL/wt-a/$WT_REL/inner/mobile")" = "$MB_LOCAL_ROOT/$WT_REL/wt-a/$WT_REL/inner" ] && ok "nested worktree -> innermost worktree" || bad "nested worktree"
[ "$(mac_path_for "$(mb_tree_root_for "$MB_LOCAL_ROOT/$WT_REL/wt-a/mobile")")" = "$MB_MAC_PROJECT/$WT_REL/wt-a" ] \
  && ok "worktree root maps to worktree's Mac copy" || bad "worktree Mac copy"

echo "pull from a worktree (file + directory entries):"
pull_in "$MB_LOCAL_ROOT/$WT_REL/wt-a/mobile" "$SPEC" "$GEN"
has "$MB_LOCAL_ROOT/$WT_REL/wt-a/$SPEC" "mac-wt-a-spec" "worktree gets its OWN Mac spec"
has "$MB_LOCAL_ROOT/$WT_REL/wt-a/$GENF" "mac-wt-a-api"  "worktree gets its OWN generated client"
has "$MB_LOCAL_ROOT/$SPEC"              "pc-main-old"   "main checkout's spec untouched"
[ -e "$MB_LOCAL_ROOT/$GENF" ] && bad "main checkout got a generated client" || ok "main checkout's generated tree untouched"
has "$MB_LOCAL_ROOT/$WT_REL/wt-b/$SPEC" "pc-wt-b-old"   "other worktree untouched"
[ -e "$MB_LOCAL_ROOT/$WT_REL/wt-b/$GENF" ] && bad "other worktree got a generated client" || ok "other worktree's generated tree untouched"

echo "pull from a nested worktree:"
pull_in "$MB_LOCAL_ROOT/$WT_REL/wt-a/$WT_REL/inner/mobile" "$SPEC"
has "$MB_LOCAL_ROOT/$WT_REL/wt-a/$WT_REL/inner/$SPEC" "mac-inner-spec" "inner worktree gets its OWN Mac spec"
has "$MB_LOCAL_ROOT/$WT_REL/wt-a/$SPEC"               "mac-wt-a-spec"  "outer worktree's spec untouched"

echo "pull from main checkout:"
pull_in "$MB_LOCAL_ROOT/mobile" "$SPEC" "$GEN"
has "$MB_LOCAL_ROOT/$SPEC"              "mac-main-spec" "main checkout gets main Mac spec"
has "$MB_LOCAL_ROOT/$GENF"              "mac-main-api"  "main checkout gets main generated client"
has "$MB_LOCAL_ROOT/$WT_REL/wt-b/$SPEC" "pc-wt-b-old"   "worktree untouched by main pull"
has "$MB_LOCAL_ROOT/$WT_REL/wt-a/$SPEC" "mac-wt-a-spec" "earlier worktree pull not overwritten"

echo "pull of missing output:"
out="$(cd "$MB_LOCAL_ROOT/$WT_REL/wt-b" && mb_pull mobile/nope.txt 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "missing output is not an error" || bad "missing output returned $rc"
case "$out" in *"reverse-pull skipped"*) ok "missing output is warned" ;; *) bad "no skip warning: $out" ;; esac

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
