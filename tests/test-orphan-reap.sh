#!/usr/bin/env bash
# Regression tests for orphaned Mac builds (`lib/orphans.sh`).
#
# Tests owner-tagged `o2` tokens, monotonic start-tick check (immune to wall-
# clock steps), unreadable (`unknown`) safety, foreign/other-ns/legacy safety,
# process-group escalation (INT -> TERM -> KILL), `--stop <token> [--force]`,
# and strict/CI interference reporting (SIMBR_INTERFERENCE_FILE / MB_ / GATE_).
#
# No Mac required: mb_ssh runs against a sandboxed $HOME with real setsid
# process groups.
# Run: tests/test-orphan-reap.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile
. "$MB_ROOT/lib/common.sh"
. "$MB_ROOT/lib/disk.sh"
. "$MB_ROOT/lib/orphans.sh"

SANDBOX="$(mktemp -d)"
PIDS=()
cleanup() { local p; for p in "${PIDS[@]}"; do kill -KILL -- "-$p" 2>/dev/null; done; rm -rf "$SANDBOX"; }
trap cleanup EXIT
export FAKE_STATE="$SANDBOX/state"; mkdir -p "$FAKE_STATE"; : > "$FAKE_STATE/running"
FAKE_HOME="$SANDBOX/machome"
FAKE_BIN="$MB_ROOT/tests/fake-mac"
RUN="$FAKE_HOME/.simbr-agent/run"; mkdir -p "$RUN"
export MB_ORPHAN_GRACE_S=1 MB_QUIET_POLL_S=1
unset SIMBR_INTERFERENCE_FILE GATE_INTERFERENCE_FILE MB_INTERFERENCE_FILE

mb_ssh() { env PATH="$FAKE_BIN:$PATH" HOME="$FAKE_HOME" FAKE_STATE="$FAKE_STATE" bash -c "$*"; }

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[0;32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[0;31mFAIL\033[0m %s\n'   "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; return 0; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }

export MB_CLIENT_ID=aaaa1111 MB_BOOT_ID=11111111-2222-3333-4444-555555555555
ME_NS="$(mb_pidns_tag)"; BOOT="$(mb_boot_tag)"; NOW="$(date +%s)"
MYTICK="$(mb_start_tick $$)"
DEAD="$(bash -c 'echo $$')"
tok() { printf 'mbmk-o2-%s-%s-%s-%s-%s-%s-123' "$@" "$NOW"; }

start_build() {
  setsid bash -c 'echo $$ > "$0"; exec sleep 300' "$RUN/$1" </dev/null >/dev/null 2>&1 & disown $!
  local i; for i in $(seq 1 50); do [ -s "$RUN/$1" ] && break; sleep 0.1; done
  PIDS+=("$(cat "$RUN/$1")")
}
alive() { kill -0 -- "-$(cat "$SANDBOX/pg-$1")" 2>/dev/null; }
fake_proc() {
  mkdir -p "$1/$2" "$1/sys/kernel/random"
  local f="$2 (sleep) S" i; for i in $(seq 4 52); do [ "$i" = 22 ] && f="$f $3" || f="$f 0"; done
  printf '%s\n' "$f" > "$1/$2/stat"
  printf 'cpu 0\nbtime %s\n' "${4:-$NOW}" > "$1/stat"
}

echo "== 1. tokens name their owner"
T="$(mb_run_token mbmk)"
IFS=- read -r -a F <<< "$T"
check "prefix, version, client, boot" "${F[0]}-${F[1]}-${F[2]}-${F[3]}" "mbmk-o2-aaaa1111-$BOOT"
check "pidns, waiting pid, start tick" "${F[4]}:${F[5]}:${F[6]}" "$ME_NS:$$:$MYTICK"
[[ "$T" =~ ^[A-Za-z0-9._-]{1,128}$ ]] && ok "fits agent token charset and length" || bad "rejected token: $T"
check "fresh token of this shell is live" "$(mb_orphan_class "$T")" "live"

echo "== 2. classification"
check "earlier boot of this PC -> prior-boot" "$(mb_orphan_class "$(tok aaaa1111 999999999999 "$ME_NS" $$ "$MYTICK")")" "prior-boot"
check "this boot, owner pid gone -> owner-gone" "$(mb_orphan_class "$(tok aaaa1111 "$BOOT" "$ME_NS" "$DEAD" 5)")" "owner-gone"
check "this boot, pid reused (different start tick) -> owner-gone" "$(mb_orphan_class "$(tok aaaa1111 "$BOOT" "$ME_NS" $$ $((MYTICK + 1)))")" "owner-gone"
check "another PC's run -> foreign" "$(mb_orphan_class "$(tok bbbb2222 999999999999 "$ME_NS" "$DEAD" 5)")" "foreign"
check "another PID namespace -> other-ns" "$(mb_orphan_class "$(tok aaaa1111 "$BOOT" 1 "$DEAD" 5)")" "other-ns"
check "untagged token -> legacy" "$(mb_orphan_class "mbmk-4242-1794700000-77")" "legacy"
check "o1 form -> legacy" "$(mb_orphan_class "mbmk-o1-aaaa1111-$BOOT-$ME_NS-$DEAD-1000-123")" "legacy"

echo "== 2b. wall-clock step safety"
FP="$SANDBOX/proc-step"
fake_proc "$FP" 4242 777 $((NOW + 3600))
check "live owner stays live after forward clock step" \
  "$(MB_PROC_ROOT="$FP" MB_PIDNS="$ME_NS" mb_orphan_class "$(tok aaaa1111 "$BOOT" "$ME_NS" 4242 777)")" "live"
check "same pid with another start tick is still owner-gone" \
  "$(MB_PROC_ROOT="$FP" MB_PIDNS="$ME_NS" mb_orphan_class "$(tok aaaa1111 "$BOOT" "$ME_NS" 4242 778)")" "owner-gone"

echo "== 2c. unreadable identity is never kill-eligible"
EMPTY="$SANDBOX/proc-empty"; mkdir -p "$EMPTY"
check "unreadable boot id leaves live build alone" \
  "$( (unset MB_BOOT_ID; MB_PROC_ROOT="$EMPTY" MB_PIDNS="$ME_NS" mb_orphan_class "$(tok aaaa1111 "$BOOT" "$ME_NS" $$ "$MYTICK")") )" "unknown"
check "unreadable boot tag -> unknown" "$( (unset MB_BOOT_ID; MB_PROC_ROOT="$EMPTY" mb_boot_tag) )" "unknown"
check "token with unknown boot -> unknown" \
  "$(mb_orphan_class "$(tok aaaa1111 unknown "$ME_NS" "$DEAD" 5)")" "unknown"
check "unreadable PID namespace -> other-ns" \
  "$( (unset MB_PIDNS; MB_PROC_ROOT="$EMPTY" mb_orphan_class "$(tok aaaa1111 "$BOOT" "$ME_NS" "$DEAD" 5)") )" "other-ns"
check "token with unknown PID namespace -> unknown" \
  "$(mb_orphan_class "$(tok aaaa1111 "$BOOT" unknown "$DEAD" 5)")" "unknown"
FP2="$SANDBOX/proc-nons"; fake_proc "$FP2" 4243 5
T2="$( (unset MB_PIDNS; MB_PROC_ROOT="$FP2" mb_run_token mbmk 4243) )"; rm -rf "$FP2/4243"
check "build minted & judged without readable pidns -> unknown" \
  "$( (unset MB_PIDNS; MB_PROC_ROOT="$FP2" mb_orphan_class "$T2") )" "unknown"
check "token with unknown start tick -> unknown" \
  "$(mb_orphan_class "$(tok aaaa1111 "$BOOT" "$ME_NS" "$DEAD" unknown)")" "unknown"
MID="$SANDBOX/machine-id"; echo 0123456789abcdef0123456789abcdef > "$MID"
A="$( (unset MB_CLIENT_ID; MB_MACHINE_ID_FILE="$MID" MB_HOSTNAME=pc-one mb_client_id) )"
B="$( (unset MB_CLIENT_ID; MB_MACHINE_ID_FILE="$MID" MB_HOSTNAME=pc-two mb_client_id) )"
[ -n "$A" ] && [ "$A" != "$B" ] && ok "cloned machine-id on another host -> distinct client" || bad "client collision: $A vs $B"
check "clone's build is foreign, not orphan" \
  "$( (unset MB_CLIENT_ID; MB_MACHINE_ID_FILE="$MID" MB_HOSTNAME=pc-two mb_orphan_class "$(tok "$A" 999999999999 "$ME_NS" "$DEAD" 5)") )" "foreign"
check "unknown client stops nothing" \
  "$( (unset MB_CLIENT_ID; MB_MACHINE_ID_FILE="$SANDBOX/none" MB_HOSTNAME= mb_orphan_class "$(tok aaaa1111 999999999999 "$ME_NS" "$DEAD" 5)") )" "unknown"

echo "== 3. reaper stops only orphans"
ORPH="$(tok aaaa1111 999999999999 "$ME_NS" 4242 777)"
GONE="$(tok aaaa1111 "$BOOT" "$ME_NS" "$DEAD" 5)"
LIVE="$(tok aaaa1111 "$BOOT" "$ME_NS" $$ "$MYTICK")"
FORN="$(tok bbbb2222 999999999999 "$ME_NS" 4242 777)"
UNKN="$(tok aaaa1111 unknown "$ME_NS" 4242 777)"
LEGC="mbmk-4242-1794700000-77"
for t in ORPH GONE LIVE FORN UNKN LEGC; do start_build "${!t}"; cp "$RUN/${!t}" "$SANDBOX/pg-$t"; done
mb_reap_orphans > "$SANDBOX/reap.out" 2>&1; out="$(cat "$SANDBOX/reap.out")"
alive ORPH && bad "pre-reboot orphan survived" "$out" || ok "pre-reboot orphan stopped"
alive GONE && bad "dead-client orphan survived" "$out" || ok "dead-client orphan stopped"
alive LIVE && ok "live owner kept running" || bad "live owner stopped" "$out"
alive FORN && ok "foreign build kept running" || bad "foreign build stopped" "$out"
alive UNKN && ok "unknown identity kept running" || bad "unknown build stopped" "$out"
alive LEGC && ok "untagged build kept running" || bad "untagged build stopped" "$out"
case "$out" in *"stopped Mac build $ORPH (SIGTERM)"*) ok "escalated INT -> TERM and reported it";; *) bad "escalation message" "$out";; esac
[ -e "$RUN/$ORPH" ] && bad "orphan run file not removed" || ok "orphan run file removed"

start_build "$ORPH"; cp "$RUN/$ORPH" "$SANDBOX/pg-ORPH"
out="$(mb_reap_orphans --dry-run 2>&1)"
alive ORPH && ok "--dry-run stops nothing" || bad "--dry-run stopped build" "$out"
DECOY="decoy-not-a-run"; start_build "$DECOY"; cp "$RUN/$DECOY" "$SANDBOX/pg-DECOY"; rm -f "$RUN/$DECOY"
out="$(MB_ORPHAN_GRACE_S=1 mb_orphan_stop_remote "$ORPH:$(cat "$SANDBOX/pg-DECOY")" 2>&1)"
alive DECOY && ok "group not named by run file never killed" || bad "decoy killed" "$out"
kill -KILL -- "-$(cat "$SANDBOX/pg-ORPH")" "-$(cat "$SANDBOX/pg-DECOY")" 2>/dev/null; rm -f "$RUN/$ORPH"

echo "== 3b. manual --stop <token>"
OTNS="$(tok aaaa1111 "$BOOT" 1 "$DEAD" 5)"; start_build "$OTNS"; cp "$RUN/$OTNS" "$SANDBOX/pg-OTNS"
for t in FORN OTNS UNKN LEGC; do
  out="$(mb_stop_named "${!t}" 2>&1)"; rc=$?
  if alive "$t" && [ "$rc" = 1 ]; then ok "--stop without --force refuses $(mb_orphan_class "${!t}") build"
  else bad "--stop without --force did not refuse $t" "rc=$rc $out"; fi
done
out="$(mb_stop_named "$LEGC" 2>&1)"
case "$out" in *"started "*"sleep 300"*"Confirm with its owner"*"--force"*) ok "refusal shows Mac start time, command, and --force";; *) bad "refusal format" "$out";; esac
out="$(mb_stop_named "$LIVE" --force 2>&1)"; rc=$?
alive LIVE && [ "$rc" = 1 ] && ok "live owner refused even with --force" || bad "live owner killed" "rc=$rc $out"
start_build "$ORPH"; cp "$RUN/$ORPH" "$SANDBOX/pg-ORPH"
out="$(mb_stop_named "$ORPH" 2>&1)"; rc=$?
alive ORPH && bad "dead-owner build not stopped" "$out" || ok "dead-owner build stops without --force"
check "rc=0" "$rc" "0"

echo "== 4. strict/CI interference mode"
EV="$SANDBOX/evidence"
echo xcodebuild > "$FAKE_STATE/running"
mb_reap_orphans >/dev/null 2>&1
check "busy probe reports xcodebuild" "$MB_MAC_BUSY" "xcodebuild"
: > "$EV"
SIMBR_INTERFERENCE_FILE="$EV" MB_QUIET_WAIT_S=2 mb_require_quiet_mac 2>/dev/null; rc=$?
check "Mac busy past wait refused in strict mode" "$rc" "1"
grep -q "the Mac was busy with another build (xcodebuild)" "$EV" && ok "refusal recorded as interference" || bad "missing evidence" "$(cat "$EV")"
grep -q "simbr orphans --stop <token> --force" "$EV" && ok "untagged build offers owner-checked --force hint" || bad "missing hint" "$(cat "$EV")"
: > "$EV"; MB_MAC_BUSY=xcodebuild
MB_INTERFERENCE_FILE="$EV" MB_QUIET_WAIT_S=2 mb_require_quiet_mac 2>/dev/null
check "MB_INTERFERENCE_FILE alias works" "$(grep -c 'busy with another build' "$EV")" "1"
: > "$EV"; MB_MAC_BUSY=xcodebuild
( sleep 1; : > "$FAKE_STATE/running" ) & QUIETER=$!
SIMBR_INTERFERENCE_FILE="$EV" MB_QUIET_WAIT_S=20 mb_require_quiet_mac 2>/dev/null; rc=$?; wait "$QUIETER"
check "build finishing inside wait proceeds" "$rc" "0"
[ -s "$EV" ] && bad "unexpected evidence" "$(cat "$EV")" || ok "nothing recorded when Mac went quiet"
echo make > "$FAKE_STATE/running"
mb_reap_orphans >/dev/null 2>&1
check "bare make (e.g. log tail) is not busy" "$MB_MAC_BUSY" ""
echo GradleWrapperMain > "$FAKE_STATE/running"
mb_reap_orphans >/dev/null 2>&1
check "Gradle client is busy" "$MB_MAC_BUSY" "gradle"

for t in LEGC FORN OTNS UNKN; do
  mb_stop_named "${!t}" --force >/dev/null 2>&1
  alive "$t" && bad "--force did not stop $t" || ok "--force stopped $t"
done
: > "$FAKE_STATE/running"

echo "== 5. post-build interference attribution"
note_case() {
  : > "$EV"; printf '%s\n' "$5" > "$FAKE_STATE/running"
  SIMBR_INTERFERENCE_FILE="$EV" mb_note_build_interference "$2" "$3" "$4" 2>/dev/null
  if [ -n "$6" ]; then grep -q "$6" "$EV" && ok "$1" || bad "$1" "evidence: $(cat "$EV")"
  else [ -s "$EV" ] && bad "$1" "evidence: $(cat "$EV")" || ok "$1"; fi
}
note_case "failure while another build ran is recorded" 0 1 1 xcodebuild "another build was running on the Mac when this one failed (xcodebuild)"
note_case "failure on idle Mac records nothing" 0 1 1 "" ""
note_case "pass next to another build records nothing" 0 0 0 xcodebuild ""
note_case "SSH drop mid-build (signal exit) recorded" 255 130 130 "" "the SSH channel to the Mac dropped mid-build"
note_case "SSH drop with unreadable exit code recorded" 255 "" 255 "" "its exit code could not be read"
note_case "build exiting 255 itself is code's fault" 255 255 255 "" ""

echo "== 6. CLI wiring"
MBSRC="$MB_ROOT/bin/simbr"
mk="$(sed -n '/^cmd_make()/,/^}/p' "$MBSRC")"; ex="$(sed -n '/^cmd_exec()/,/^}/p' "$MBSRC")"
pos() { printf '%s\n' "$1" | grep -n -m1 -- "$2" | cut -d: -f1; }
RUNL="$(pos "$mk" 'mb_ssh "$agent runb64')"
[ -n "$(pos "$mk" mb_reap_orphans)" ] && [ "$(pos "$mk" mb_reap_orphans)" -lt "$RUNL" ] && ok "make reaps orphans before build" || bad "make reap order"
[ -n "$(pos "$mk" mb_require_quiet_mac)" ] && [ "$(pos "$mk" mb_require_quiet_mac)" -lt "$RUNL" ] && ok "make checks quiet Mac before build" || bad "quiet check order"
NB="$(pos "$mk" 'mb_note_build_interference "$ssh_rc" "$code" "$rc"')"
[ -n "$NB" ] && [ "$NB" -gt "$RUNL" ] && ok "make records interference after build" || bad "post-build interference order"
printf '%s\n' "$mk" | grep -q 'token="$(mb_run_token mbmk)"' && ok "make uses owner-tagged token" || bad "make token"
printf '%s\n' "$ex" | grep -q 'token="$(mb_run_token mb)"' && ok "exec uses owner-tagged token" || bad "exec token"
printf '%s\n' "$ex" | grep -q mb_reap_orphans && ok "exec reaps orphans first" || bad "exec reap"

echo
echo "orphan reap: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
