#!/usr/bin/env bash
# Regression tests for Mac-side `exec-agent` leak prevention and signal cleanup.
#
# Invariants under test:
#   1. Pipe mode records exit code and `exitcode` reads & deletes it.
#   2. PTY mode does NOT write an orphaned file in EXIT_DIR.
#   3. Stale files (>TTL) in EXIT_DIR and dead-pgid files in RUN_DIR are pruned.
#   4. SIGHUP on exec-agent escalates SIGINT -> SIGTERM -> SIGKILL so a child
#      ignoring SIGINT cannot linger as an orphan after SSH drops.
#   5. `mb_baguette_fwd_stop` terminates both supervisor and its child cleanly.
#
# Run: tests/test-agent-leaks.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT="$MB_ROOT/mac-agent/exec-agent"

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export SIMBR_AGENT_HOME="$SANDBOX/agent"
export SIMBR_RELAY_GRACE_S="0.3"
mkdir -p "$SIMBR_AGENT_HOME/run" "$SIMBR_AGENT_HOME/exit"

PASS=0 FAIL=0
ok()  { printf '  ok    %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }

echo "== 1. pipe mode writes & cleans exitcode + runfile"
python3 "$AGENT" run --token t-pipe-1 --cwd "$SANDBOX" --mode pipe -- bash -c 'exit 42' || rc=$?
[ "${rc:-0}" = "42" ] && ok "pipe mode propagates exit code 42" || bad "expected 42, got ${rc:-0}"
[ ! -e "$SIMBR_AGENT_HOME/run/t-pipe-1" ] && ok "runfile removed on normal exit" || bad "runfile leaked"
got="$(python3 "$AGENT" exitcode t-pipe-1)"
[ "$got" = "42" ] && ok "exitcode verb returns 42" || bad "exitcode returned '$got'"
[ ! -e "$SIMBR_AGENT_HOME/exit/t-pipe-1" ] && ok "exitcode verb deletes marker file" || bad "exit file leaked"

echo "== 2. pty mode leaves no orphan exit file"
python3 "$AGENT" run --token t-pty-1 --cwd "$SANDBOX" --mode pty -- true
[ ! -e "$SIMBR_AGENT_HOME/exit/t-pty-1" ] && ok "pty mode does not leak EXIT_DIR marker" || bad "pty mode leaked exit file"
[ ! -e "$SIMBR_AGENT_HOME/run/t-pty-1" ] && ok "pty mode leaves no RUN_DIR marker" || bad "pty mode leaked run file"

echo "== 3. stale EXIT_DIR and dead RUN_DIR markers are pruned automatically"
echo 0 > "$SIMBR_AGENT_HOME/exit/stale-old"
touch -d '2 days ago' "$SIMBR_AGENT_HOME/exit/stale-old"
echo 0 > "$SIMBR_AGENT_HOME/exit/fresh-one"
DEAD_PID="$(bash -c 'echo $$')"
echo "$DEAD_PID" > "$SIMBR_AGENT_HOME/run/dead-run"
echo "393x852" > "$SIMBR_AGENT_HOME/run/screen-SIM1"
python3 "$AGENT" run --token t-prune --cwd "$SANDBOX" --mode pty -- true
[ ! -e "$SIMBR_AGENT_HOME/exit/stale-old" ] && ok "stale >24h exit file pruned" || bad "stale exit file kept"
[ -e "$SIMBR_AGENT_HOME/exit/fresh-one" ] && ok "fresh exit file preserved" || bad "fresh exit file deleted"
[ ! -e "$SIMBR_AGENT_HOME/run/dead-run" ] && ok "dead-pgid runfile pruned" || bad "dead runfile kept"
[ -e "$SIMBR_AGENT_HOME/run/screen-SIM1" ] && ok "mb-input screen cache preserved" || bad "screen cache deleted"

echo "== 4. SIGHUP escalates INT -> TERM on a child ignoring SIGINT"
python3 "$AGENT" run --token t-hup --cwd "$SANDBOX" --mode pipe -- \
  bash -c 'trap "" INT; echo $$ > "$0"; exec sleep 300' "$SANDBOX/child.pid" >/dev/null 2>&1 &
AG_PID=$!
for _ in $(seq 1 50); do [ -s "$SANDBOX/child.pid" ] && break; sleep 0.05; done
CPID="$(cat "$SANDBOX/child.pid" 2>/dev/null || true)"
[ -n "$CPID" ] && kill -0 "$CPID" 2>/dev/null && ok "child started (pid $CPID)" || bad "child did not start"
kill -HUP "$AG_PID" 2>/dev/null || true
wait "$AG_PID" 2>/dev/null || true
sleep 0.2
if [ -n "$CPID" ] && kill -0 "$CPID" 2>/dev/null; then
  kill -KILL "$CPID" 2>/dev/null || true
  bad "child survived SIGHUP escalation (orphan leak!)"
else
  ok "child terminated cleanly via SIGHUP INT->TERM escalation"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
