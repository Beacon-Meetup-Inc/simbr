#!/usr/bin/env bash
# Regression tests for the built-in per-Mac build lock (`lib/lock.sh`).
#
# Invariants under test:
#   1. Concurrent Mac builds targeting the same host:port serialize cleanly;
#      the second waits until the first releases, then proceeds.
#   2. Re-entrancy: a nested call inheriting MB_BUILD_LOCK_HELD passes through
#      without deadlocking.
#   3. Different Macs (different host or port) do not block each other.
#   4. Timeout exits 75 (EX_TEMPFAIL) and names the current holder.
#   5. Opt-out (MB_NO_BUILD_LOCK=1 or MB_BUILD_LOCK=0) bypasses locking.
#   6. Background children that close fd 8 (`8>&-`) do not pin the lock after
#      the holding shell exits.
#
# Run: tests/test-build-lock.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile
. "$MB_ROOT/lib/common.sh"
. "$MB_ROOT/lib/lock.sh"
require_cmd flock

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export MB_LOCK_DIR="$SANDBOX/locks"
export MB_HOST="studio.local"
export MB_SSH_PORT="22"
unset MB_BUILD_LOCK_HELD MB_NO_BUILD_LOCK

PASS=0 FAIL=0
ok()  { printf '  ok    %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }

echo "== 1. basic acquire / status / release"
[ "$(mb_build_lock_status)" = "idle" ] && ok "initially idle" || bad "expected idle, got $(mb_build_lock_status)"
(
  mb_build_lock_acquire "make build-ios" || exit 1
  touch "$SANDBOX/held"
  while [ ! -f "$SANDBOX/release" ]; do sleep 0.1; done
  mb_build_lock_release
) &
H1=$!
for _ in $(seq 1 50); do [ -f "$SANDBOX/held" ] && break; sleep 0.05; done
st="$(mb_build_lock_status)"
case "$st" in busy*"make build-ios"*) ok "status shows busy holder ($st)" ;; *) bad "unexpected status: $st" ;; esac

echo "== 2. second caller waits until first releases, then succeeds"
(
  mb_build_lock_acquire "make test-ios" || exit $?
  echo "acquired" > "$SANDBOX/w2"
  mb_build_lock_release
) >"$SANDBOX/w2.log" 2>&1 &
H2=$!
sleep 0.3
[ ! -f "$SANDBOX/w2" ] && ok "second caller blocks while first holds the lock" || bad "second caller bypassed lock"
touch "$SANDBOX/release"
wait "$H1"; wait "$H2"
[ "$(cat "$SANDBOX/w2" 2>/dev/null)" = "acquired" ] && ok "second caller acquires once first releases" || bad "second caller did not acquire: $(cat "$SANDBOX/w2.log")"
[ "$(mb_build_lock_status)" = "idle" ] && ok "idle after both release" || bad "still busy: $(mb_build_lock_status)"

echo "== 3. timeout exits 75 and names holder"
rm -f "$SANDBOX/held" "$SANDBOX/release"
(
  mb_build_lock_acquire "long-build" || exit 1
  touch "$SANDBOX/held"
  while [ ! -f "$SANDBOX/release" ]; do sleep 0.1; done
) &
H3=$!
for _ in $(seq 1 50); do [ -f "$SANDBOX/held" ] && break; sleep 0.05; done
out="$(MB_BUILD_LOCK_WAIT_S=1 mb_build_lock_acquire "impatient" 2>&1)"; rc=$?
[ "$rc" -eq 75 ] && ok "timed-out waiter exits 75" || bad "expected rc 75, got $rc"
case "$out" in *"long-build"*) ok "timeout message names current holder" ;; *) bad "missing holder in: $out" ;; esac

echo "== 4. different Mac host does not block"
( MB_HOST="other-mac.local" MB_BUILD_LOCK_WAIT_S=1 mb_build_lock_acquire "other" && mb_build_lock_release ) 2>/dev/null \
  && ok "different host acquires independently" || bad "different host blocked"

echo "== 5. opt-out bypasses lock"
( MB_NO_BUILD_LOCK=1 MB_BUILD_LOCK_WAIT_S=1 mb_build_lock_acquire "bypass" ) 2>/dev/null \
  && ok "MB_NO_BUILD_LOCK=1 bypasses lock" || bad "MB_NO_BUILD_LOCK=1 blocked"
touch "$SANDBOX/release"; wait "$H3"

echo "== 6. re-entrancy (nested call does not deadlock)"
(
  mb_build_lock_acquire "outer" || exit 1
  ( MB_BUILD_LOCK_WAIT_S=1 mb_build_lock_acquire "inner" ) || exit 2
  mb_build_lock_release
) 2>/dev/null && ok "nested call passes straight through" || bad "nested call deadlocked"

echo "== 7. background child with 8>&- does not pin the lock"
(
  mb_build_lock_acquire "spawner" || exit 1
  sleep 30 8>&- >/dev/null 2>&1 &
  echo "$!" > "$SANDBOX/bg.pid"
  mb_build_lock_release
)
BGPID="$(cat "$SANDBOX/bg.pid" 2>/dev/null || true)"
[ "$(mb_build_lock_status)" = "idle" ] && ok "lock is free while background child (8>&-) lives" || bad "lock pinned by background child"
[ -n "$BGPID" ] && kill "$BGPID" 2>/dev/null || true

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
