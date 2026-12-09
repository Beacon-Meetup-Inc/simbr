#!/usr/bin/env bash
# Regression test for Mutagen ignore sets (built-in + project `.simbr.toml`
# `sync.extra_ignores` including `!` negations) and `mb_sync_drift`.
#
# Runs in a private Mutagen daemon (MUTAGEN_DATA_DIRECTORY in a temp sandbox)
# so it never touches any user sessions. No Mac required.
#
# Run: tests/test-sync-ignores.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile
. "$MB_ROOT/lib/common.sh"
. "$MB_ROOT/lib/sync.sh"
require_cmd mutagen

SANDBOX="$(mktemp -d)"
export MUTAGEN_DATA_DIRECTORY="$SANDBOX/mutagen-data"
export MB_HOME="$SANDBOX/home"
export MB_CONFIG="$MB_HOME/config.toml"
mkdir -p "$MB_HOME"
MB_NAME="synctest-$$"
OLD_NAME="synctest-old-$$"
PRIVATE=0
cleanup() {
  if [ "$PRIVATE" = 1 ]; then
    mutagen sync terminate --all >/dev/null 2>&1 || true
    mutagen daemon stop >/dev/null 2>&1 || true
  fi
  [ -n "$SANDBOX" ] && [ -d "$SANDBOX" ] && rm -rf "$SANDBOX"
}
trap cleanup EXIT

mutagen daemon start >/dev/null 2>&1 || { echo "could not start private Mutagen daemon"; exit 1; }
n0="$(mutagen sync list --template '{{len .}}' 2>/dev/null)"
if [ -d "$MUTAGEN_DATA_DIRECTORY" ] && [ "$n0" = 0 ]; then PRIVATE=1
else echo "ABORT: Mutagen daemon not isolated"; exit 1; fi

PASS=0 FAIL=0
ok()  { printf '  ok    %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }

ALPHA="$SANDBOX/alpha" BETA="$SANDBOX/beta"
MB_LOCAL_ROOT="$ALPHA"
WT=".worktrees/feat-1"
MB_WORKTREES_REL=".worktrees"
mkdir -p "$ALPHA" "$BETA"

# Project-level `.simbr.toml` adds extra_ignores + negation
cat > "$ALPHA/.simbr.toml" <<'TOML'
[sync]
extra_ignores = [
  "**/tests/results",
  "**/tests/out/*",
  "!**/tests/out/keep-plan.json",
]
TOML

KEEP=(
  src/App.swift
  Makefile
  tests/flows/smoke.yaml
  tests/out/keep-plan.json
)
DROP=(
  node_modules/pkg/index.js
  build/outputs/app.apk
  .build/xcode-derived/a.o
  dist/bundle.js
  .build-logs/build.log
  .turbo/daemon/turbo.log
  ios/App.xcodeproj/xcuserdata/dev.xcuserstate
  LocalDeveloper.xcconfig
  tests/results/run-1/report.html
  tests/out/render-frame.png
)
for base in "" "$WT/"; do
  for f in "${KEEP[@]}" "${DROP[@]}"; do
    mkdir -p "$ALPHA/$base$(dirname "$f")"; echo x > "$ALPHA/$base$f"
  done
done

create() {
  local name="$1" a="$2" b="$3"; shift 3
  mkdir -p "$b"
  mutagen sync create --name "$name" --sync-mode=one-way-replica \
    --watch-polling-interval="$MB_SYNC_POLL_INTERVAL" "$@" "$a" "$b" >/dev/null \
    && mutagen sync flush "$name" >/dev/null
}

echo "ignore set (built-in + .simbr.toml extra_ignores):"
ig=(); while IFS= read -r -d '' x; do ig+=("$x"); done < <(mb_sync_ignores)
create "mb-$MB_NAME" "$ALPHA" "$BETA" "${ig[@]}" || { bad "could not create test sync session"; exit 1; }
for f in "${KEEP[@]}"; do
  [ -f "$BETA/$f" ] && ok "mirrored  <root>/$f" || bad "NOT mirrored: <root>/$f"
done
for f in "${DROP[@]}"; do
  [ -e "$BETA/$f" ] && bad "mirrored but should be ignored: <root>/$f" || ok "ignored   <root>/$f"
done
if [ -e "$BETA/.worktrees" ]; then
  bad "checkout session mirrored .worktrees"
else ok "checkout session does not mirror .worktrees"; fi

create "mb-$MB_NAME--wt" "$ALPHA/$WT" "$BETA/$WT" "${ig[@]}" || { bad "could not create worktree session"; exit 1; }
for f in "${KEEP[@]}"; do
  [ -f "$BETA/$WT/$f" ] && ok "mirrored  $WT/$f (worktree)" || bad "NOT mirrored: $WT/$f"
done
for f in "${DROP[@]}"; do
  [ -e "$BETA/$WT/$f" ] && bad "mirrored but should be ignored: $WT/$f" || ok "ignored   $WT/$f (worktree)"
done
mutagen sync terminate "mb-$MB_NAME--wt" >/dev/null 2>&1

echo "drift check:"
if out="$(mb_sync_drift)"; then ok "fresh session reports no drift"
else bad "fresh session reports drift: $out"; fi

mutagen sync terminate "mb-$MB_NAME" >/dev/null 2>&1
old=(); for x in "${ig[@]}"; do
  case "$x" in --ignore=/.worktrees|--ignore=.turbo|--ignore='**/tests/results') ;; *) old+=("$x");; esac; done
create "mb-$OLD_NAME" "$ALPHA" "$SANDBOX/beta-old" "${old[@]}" || { bad "could not create old session"; exit 1; }
if out="$(MB_NAME="$OLD_NAME" mb_sync_drift)"; then bad "old-settings session reports no drift"
else
  case "$out" in *"/.worktrees"*) ok "old session flagged for missing /.worktrees ignore";; *) bad "drift missing /.worktrees: $out";; esac
  case "$out" in *"**/tests/results"*) ok "old session flagged for missing .simbr.toml extra_ignore";; *) bad "drift missing extra_ignore: $out";; esac
fi
if MB_NAME="$OLD_NAME" mb_sync_root_legacy; then ok "root session without worktree ignore reads as legacy"
else bad "root session without worktree ignore does not read as legacy"; fi
if MB_NAME="nosuch-$$" mb_sync_root_legacy; then bad "missing root session reads as legacy"
else ok "missing root session is not legacy"; fi

mutagen() { case "$*" in *--template*) echo 'not json';; *) command mutagen "$@";; esac; }
MB_NAME="$OLD_NAME" mb_sync_drift >/dev/null; rc=$?
unset -f mutagen
[ "$rc" -eq 2 ] && ok "unreadable session config returns 2 (not drift)" || bad "returned $rc, want 2"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
