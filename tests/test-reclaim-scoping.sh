#!/usr/bin/env bash
# Regression tests for Simbr's device reclamation guardrails.
#
# Invariant: memory reclamation may only shut down an UNCLAIMED device of the
# SAME platform the build targets, keeping 1 warm device booted unless free RAM
# or swap hits the critical band.
#
# No Mac required: tests/fake-mac/ stubs vm_stat, sysctl, xcrun, adb, pkill,
# and osascript, and mb_ssh runs locally against a sandboxed $HOME.
#
# Run: tests/test-reclaim-scoping.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile
. "$MB_ROOT/lib/common.sh"

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export FAKE_STATE="$SANDBOX/state"
FAKE_HOME="$SANDBOX/machome"
FAKE_BIN="$MB_ROOT/tests/fake-mac"
chmod +x "$FAKE_BIN"/* 2>/dev/null

mb_ssh() {
  env PATH="$FAKE_BIN:$PATH" HOME="$FAKE_HOME" \
      FAKE_STATE="$FAKE_STATE" \
      FAKE_FREE_PAGES="${FAKE_FREE_PAGES:-6400}" \
      FAKE_SWAP_USED_MB="${FAKE_SWAP_USED_MB:-4000}" \
      bash -c "$*"
}

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[0;32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[0;31mFAIL\033[0m %s\n'   "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }

reset_mac() {
  rm -rf "$FAKE_STATE" "$FAKE_HOME"; mkdir -p "$FAKE_STATE" "$FAKE_HOME/.simbr/claims"
  cat > "$FAKE_STATE/booted_sims" <<'EOF'
== Devices ==
-- iOS 26.0 --
    iPhone 16 Pro (AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE) (Booted)
EOF
  printf 'List of devices attached\nemulator-5554\tdevice\n' > "$FAKE_STATE/adb_devices"
  : > "$FAKE_STATE/sim_shutdowns"; : > "$FAKE_STATE/emu_kills"
  : > "$FAKE_STATE/pkills"; : > "$FAKE_STATE/osascripts"
}
SIM=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE
SIM2=BBBBBBBB-BBBB-CCCC-DDDD-EEEEEEEEEEEE
EMU=emulator-5554
EMU2=emulator-5556

reset_mac_pileup() {
  reset_mac
  cat > "$FAKE_STATE/booted_sims" <<EOF
== Devices ==
-- iOS 26.0 --
    iPhone 16 Pro ($SIM) (Booted)
    iPhone 16 ($SIM2) (Booted)
EOF
  printf 'List of devices attached\n%s\tdevice\n%s\tdevice\n' "$EMU" "$EMU2" > "$FAKE_STATE/adb_devices"
}

MOD_PAGES=38400;  MOD_SWAP=3400
CRIT_PAGES=6400;  CRIT_SWAP=4000

sims_killed() { wc -l < "$FAKE_STATE/sim_shutdowns" | tr -d ' '; }
emus_killed() { wc -l < "$FAKE_STATE/emu_kills"     | tr -d ' '; }
write_claim() {
  local ts; ts=$(( $(date +%s) - ${4:-0} ))
  printf '%s\t%s\t%s\n' "$ts" "$3" "$2" > "$FAKE_HOME/.simbr/claims/$1.claim"
}

echo
echo "mb_goal_platform — a build only ever owns one platform"
check "run-ios-simulator -> ios"           "$(mb_goal_platform run-ios-simulator)" "ios"
check "compile-android -> android"         "$(mb_goal_platform compile-android)"   "android"
check "build-ios-framework-release -> ios"  "$(mb_goal_platform build-ios-framework-release)" "ios"
check "compile-shared -> (none)"           "$(mb_goal_platform compile-shared)"    ""
check "publish-beta -> (none)"             "$(mb_goal_platform publish-beta)"      ""
check "mixed ios+android goals -> (none)"  "$(mb_goal_platform compile-ios compile-android)" ""
check "test-ui-smoke-ios -> ios"           "$(mb_goal_platform test-ui-smoke-ios)" "ios"
check "run-android -> android"             "$(mb_goal_platform run-android)"       "android"

echo
echo "mb_check_mem_pressure — cross-platform kills prevented"
reset_mac
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure android 2>/dev/null
check "android build under pressure does NOT shut down the iOS simulator" "$(sims_killed)" "0"

reset_mac
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure ios 2>/dev/null
check "iOS build under pressure does NOT kill the Android emulator"       "$(emus_killed)" "0"

reset_mac
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure "" 2>/dev/null
check "platformless build kills no simulator"                             "$(sims_killed)" "0"
check "platformless build kills no emulator"                              "$(emus_killed)" "0"

echo
echo "mb_check_mem_pressure — same-platform reclamation (critical band)"
reset_mac
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure ios 2>/dev/null
check "iOS build reclaims its own unclaimed leftover simulator"           "$(sims_killed)" "1"

reset_mac
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure android 2>/dev/null
check "android build reclaims its own unclaimed leftover emulator"        "$(emus_killed)" "1"

echo
echo "mb_check_mem_pressure — claims veto same-platform reclamation"
reset_mac; write_claim "$SIM" ios "other@box" 60
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure ios 2>/dev/null
check "a CLAIMED simulator survives another session's iOS build"          "$(sims_killed)" "0"

reset_mac; write_claim "$EMU" android "other@box" 60
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure android 2>/dev/null
check "a CLAIMED emulator survives another session's Android build"       "$(emus_killed)" "0"

reset_mac; write_claim "$SIM" ios "other@box" 99999
FAKE_FREE_PAGES=6400 FAKE_SWAP_USED_MB=4000 mb_check_mem_pressure ios 2>/dev/null
check "an EXPIRED claim does not pin memory forever"                      "$(sims_killed)" "1"
check "the expired claim file is garbage-collected"                       "$([ -f "$FAKE_HOME/.simbr/claims/$SIM.claim" ] && echo present || echo gone)" "gone"

echo
echo "mb_duplicate_devices — duplicate-only floor"
check "no devices -> nothing spare"        "$(mb_duplicate_devices)"                ""
check "one device is never a duplicate"    "$(mb_duplicate_devices "$SIM")"         ""
check "two devices -> the first is spare"  "$(mb_duplicate_devices "$SIM" "$SIM2")" "$SIM"
check "three devices -> two are spare"     "$(mb_duplicate_devices a b c)"          "a b"

echo
echo "mb_check_mem_pressure — lone device kept booted for reuse"
reset_mac
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure ios 2>/dev/null
check "the only booted simulator survives a rebuild's memory check"  "$(sims_killed)" "0"

reset_mac
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure android 2>/dev/null
check "the only running emulator survives a rebuild's memory check"  "$(emus_killed)" "0"

reset_mac
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure ios 2>/dev/null
check "sparing the last simulator still reaps orphaned helpers" \
      "$(grep -c socat "$FAKE_STATE/pkills" 2>/dev/null | tr -d ' ')" "1"

echo
echo "mb_check_mem_pressure — duplicates reclaimed"
reset_mac_pileup
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure ios 2>/dev/null
check "two booted simulators -> exactly one is reclaimed"            "$(sims_killed)" "1"
check "the surviving simulator is the stable (last-sorted) one"      "$(cat "$FAKE_STATE/sim_shutdowns")" "$SIM"

reset_mac_pileup
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure android 2>/dev/null
check "two running emulators -> exactly one is reclaimed"            "$(emus_killed)" "1"

reset_mac; write_claim "$SIM2" ios "other@box" 60
cat > "$FAKE_STATE/booted_sims" <<EOF
== Devices ==
-- iOS 26.0 --
    iPhone 16 Pro ($SIM) (Booted)
    iPhone 16 ($SIM2) (Booted)
EOF
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure ios 2>/dev/null
check "a claimed device satisfies the floor — the spare one still goes" "$(cat "$FAKE_STATE/sim_shutdowns")" "$SIM"

echo
echo "mb_check_mem_pressure — critical Mac takes the last device too"
reset_mac
FAKE_FREE_PAGES=$CRIT_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure ios 2>/dev/null
check "critically low free memory alone reclaims the lone simulator" "$(sims_killed)" "1"

reset_mac
FAKE_FREE_PAGES=$CRIT_PAGES FAKE_SWAP_USED_MB=$CRIT_SWAP mb_check_mem_pressure ios 2>/dev/null
check "both bands critical reclaims the lone simulator"              "$(sims_killed)" "1"

reset_mac
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$CRIT_SWAP mb_check_mem_pressure ios 2>/dev/null
check "a critically full swap reclaims the lone simulator"           "$(sims_killed)" "1"

reset_mac; write_claim "$SIM" ios "other@box" 60
FAKE_FREE_PAGES=$CRIT_PAGES FAKE_SWAP_USED_MB=$CRIT_SWAP mb_check_mem_pressure ios 2>/dev/null
check "even critical pressure does not touch a claimed simulator"    "$(sims_killed)" "0"

echo
echo "mb_build_sweep_targets — rebuild never tears down the only simulator"
SIM3=CCCCCCCC-BBBB-CCCC-DDDD-EEEEEEEEEEEE
check "nothing booted, build booted one -> left running" \
      "$(mb_build_sweep_targets "" "$SIM")" ""
check "nothing booted, build booted two -> one torn down, one kept" \
      "$(mb_build_sweep_targets "" "$(printf '%s\n%s' "$SIM" "$SIM2")")" "$SIM"
check "stray sim already up -> our own boot kept" \
      "$(mb_build_sweep_targets "$SIM" "$(printf '%s\n%s' "$SIM" "$SIM2")")" ""
check "stray sim up, build booted two -> one of ours kept" \
      "$(mb_build_sweep_targets "$SIM" "$(printf '%s\n%s\n%s' "$SIM" "$SIM2" "$SIM3")")" "$SIM2"
check "build booted nothing -> nothing to tear down" \
      "$(mb_build_sweep_targets "$SIM" "$SIM")" ""
check "sim disappeared mid-build -> nothing to tear down" \
      "$(mb_build_sweep_targets "$(printf '%s\n%s' "$SIM" "$SIM2")" "$SIM")" ""

reset_mac
FAKE_FREE_PAGES=$MOD_PAGES FAKE_SWAP_USED_MB=$MOD_SWAP mb_check_mem_pressure ios 2>/dev/null
check "keeping a device raises MB_MEM_FLOOR_HELD"      "${MB_MEM_FLOOR_HELD:-unset}" "1"
reset_mac
FAKE_FREE_PAGES=$CRIT_PAGES FAKE_SWAP_USED_MB=$CRIT_SWAP mb_check_mem_pressure ios 2>/dev/null
check "reclaiming everything leaves flag down"         "${MB_MEM_FLOOR_HELD:-unset}" "0"

echo
echo "cmd_make wiring"
SWEEP_BLOCK="$(sed -n '/Leave-as-found, minus one/,/^  fi$/p' "$MB_ROOT/bin/simbr")"
check "sweep block located in bin/simbr" "$([ -n "$SWEEP_BLOCK" ] && echo found || echo missing)" "found"
check "teardown receives floor output" "$(printf '%s' "$SWEEP_BLOCK" | grep -c 'mb_shutdown_unclaimed ios \$spare')" "1"
check "spare list comes from mb_build_sweep_targets" "$(printf '%s' "$SWEEP_BLOCK" | grep -c 'spare="\$(mb_build_sweep_targets')" "1"
check "launch-only targets exempt from sweep" "$(grep -c 'hand_over" -eq 0 \] && \[ "\$plat" = "ios" \] && sim_guard=1' "$MB_ROOT/bin/simbr")" "1"
check "launch target claims only sole device" "$(grep -c 'hand_over" -eq 1 \] && \[ -n "\$plat" \]; then mb_claim_sole_active_device' "$MB_ROOT/bin/simbr")" "1"

echo
echo "mb_claim_sole_active_device"
reset_mac
mb_claim_sole_active_device ios >/dev/null 2>&1
check "one booted sim -> claimed" "$([ -f "$FAKE_HOME/.simbr/claims/$SIM.claim" ] && echo yes || echo no)" "yes"

reset_mac_pileup
mb_claim_sole_active_device ios >/dev/null 2>&1
check "two booted sims -> neither claimed" "$(ls "$FAKE_HOME/.simbr/claims" 2>/dev/null | wc -l | tr -d ' ')" "0"

reset_mac
mb_claim_sole_active_device android >/dev/null 2>&1
check "one running emulator -> claimed" "$([ -f "$FAKE_HOME/.simbr/claims/$EMU.claim" ] && echo yes || echo no)" "yes"

reset_mac_pileup
mb_claim_sole_active_device android >/dev/null 2>&1
check "two running emulators -> neither claimed" "$(ls "$FAKE_HOME/.simbr/claims" 2>/dev/null | wc -l | tr -d ' ')" "0"

echo
echo "mb_check_mem_pressure — healthy Mac left alone"
reset_mac
FAKE_FREE_PAGES=256000 FAKE_SWAP_USED_MB=100 mb_check_mem_pressure ios 2>/dev/null
check "no pressure -> no simulator shutdown" "$(sims_killed)" "0"
check "no pressure -> no helper reaping"     "$(wc -l < "$FAKE_STATE/pkills" | tr -d ' ')" "0"

echo
echo "claim / release round-trip"
reset_mac
mb_device_claim ios "$SIM"
check "claim file written"        "$([ -f "$FAKE_HOME/.simbr/claims/$SIM.claim" ] && echo yes || echo no)" "yes"
check "claim records our owner"   "$(awk -F'\t' '{print $2}' "$FAKE_HOME/.simbr/claims/$SIM.claim")" "$(mb_claim_owner)"
mb_device_release "$SIM"
check "explicit release removes it" "$([ -f "$FAKE_HOME/.simbr/claims/$SIM.claim" ] && echo yes || echo no)" "no"

reset_mac
mb_device_claim ios "$SIM"; write_claim "$EMU" android "someone-else@box" 10
mb_device_release
check "bare release drops our claim"      "$([ -f "$FAKE_HOME/.simbr/claims/$SIM.claim" ] && echo yes || echo no)" "no"
check "bare release spares other owners'" "$([ -f "$FAKE_HOME/.simbr/claims/$EMU.claim" ] && echo yes || echo no)" "yes"

reset_mac
mb_device_claim ios 'evil; rm -rf /tmp/pwned'
check "injection-shaped id rejected" "$(ls "$FAKE_HOME/.simbr/claims" | wc -l | tr -d ' ')" "0"

echo
echo "mb_shutdown_unclaimed — respects claims"
reset_mac
mb_shutdown_unclaimed ios "$SIM" >/dev/null 2>&1
check "unclaimed sim torn down" "$(sims_killed)" "1"

reset_mac; write_claim "$SIM" ios "other@box" 30
mb_shutdown_unclaimed ios "$SIM" >/dev/null 2>&1
check "claimed sim spared" "$(sims_killed)" "0"

echo
echo "cmd_cleanup — scoped and claim-aware"
MB_SOURCE_ONLY=1 . "$MB_ROOT/bin/simbr" >/dev/null 2>&1
mb_ssh() {
  env PATH="$FAKE_BIN:$PATH" HOME="$FAKE_HOME" \
      FAKE_STATE="$FAKE_STATE" \
      FAKE_FREE_PAGES="${FAKE_FREE_PAGES:-6400}" \
      FAKE_SWAP_USED_MB="${FAKE_SWAP_USED_MB:-4000}" \
      bash -c "$*"
}
load_profile()   { :; }
mb_ssh_ensure()  { :; }
gradle_reaped()  { grep -qc GradleDaemon "$FAKE_STATE/pkills" 2>/dev/null && echo yes || echo no; }

reset_mac; cmd_cleanup >/dev/null 2>&1
check "default sweep shuts down simulators"       "$(sims_killed)" "1"
check "default sweep spares Android emulator"     "$(emus_killed)" "0"

reset_mac; cmd_cleanup --ios >/dev/null 2>&1
check "--ios shuts down simulators"               "$(sims_killed)" "1"
check "--ios does not touch emulator"             "$(emus_killed)" "0"
check "--ios does not kill Gradle daemons"        "$(gradle_reaped)" "no"

reset_mac; cmd_cleanup --android >/dev/null 2>&1
check "--android kills emulator"                  "$(emus_killed)" "1"
check "--android does not touch simulators"       "$(sims_killed)" "0"

reset_mac; cmd_cleanup --all >/dev/null 2>&1
check "--all covers simulators"                   "$(sims_killed)" "1"
check "--all covers emulator"                     "$(emus_killed)" "1"

reset_mac; write_claim "$SIM" ios "other@box" 60; write_claim "$EMU" android "other@box" 60
cmd_cleanup --all >/dev/null 2>&1
check "--all spares claimed simulator"            "$(sims_killed)" "0"
check "--all spares claimed emulator"             "$(emus_killed)" "0"

reset_mac; write_claim "$SIM" ios "other@box" 60; write_claim "$EMU" android "other@box" 60
cmd_cleanup --all --force >/dev/null 2>&1
check "--force overrides claimed simulator"       "$(sims_killed)" "1"
check "--force overrides claimed emulator"        "$(emus_killed)" "1"

reset_mac; write_claim "$SIM" ios "other@box" 60
cmd_cleanup --ios >/dev/null 2>&1
check "Simulator.app not quit while claimed sim is up" \
      "$(grep -c quit "$FAKE_STATE/osascripts" 2>/dev/null | tr -d ' ')" "0"

echo
printf 'total: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
