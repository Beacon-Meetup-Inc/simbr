#!/usr/bin/env bash
# Regression tests for the Mac disk guard, pre-build self-heal, truncated .pcm
# module cache repair, and `simbr reclaim-disk [--mirror]`.
#
# No Mac required: tests/fake-mac/ stubs df, pgrep, lsof, and xcrun; mb_ssh
# runs against a sandboxed $HOME.
# Run: tests/test-disk-guard.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile
export MB_WORKTREES_REL=".worktrees"
. "$MB_ROOT/lib/common.sh"
. "$MB_ROOT/lib/doctor.sh"
. "$MB_ROOT/lib/disk.sh"

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export FAKE_STATE="$SANDBOX/state"
FAKE_HOME="$SANDBOX/machome"
FAKE_BIN="$MB_ROOT/tests/fake-mac"
chmod +x "$FAKE_BIN"/* 2>/dev/null
export HOME="$SANDBOX/pchome"; mkdir -p "$HOME"
MB_CONFIG="$HOME/.simbr/config.toml"

mb_ssh() {
  env PATH="$FAKE_BIN:$PATH" HOME="$FAKE_HOME" FAKE_STATE="$FAKE_STATE" \
      FAKE_DF_AVAIL_KB="${FAKE_DF_AVAIL_KB:-104857600}" FAKE_DF_BROKEN="${FAKE_DF_BROKEN:-0}" \
      ${FAKE_DF_CAPACITY_KB:+FAKE_DF_CAPACITY_KB=$FAKE_DF_CAPACITY_KB} \
      bash -c "$*"
}

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[0;32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[0;31mFAIL\033[0m %s\n'   "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }
has()  { case "$2" in *"$3"*) ok "$1";; *) bad "$1" "missing [$3] in: $2";; esac; }
lacks(){ case "$2" in *"$3"*) bad "$1" "unexpected [$3] in: $2";; *) ok "$1";; esac; }
exists(){ [ -e "$2" ] && ok "$1" || bad "$1" "deleted: $2"; }
gone() { [ -e "$2" ] && bad "$1" "still there: $2" || ok "$1"; }
GB=1048576

echo "== preflight threshold (mb_check_disk_space)"
run_check() { out="$(FAKE_DF_AVAIL_KB="$1" mb_check_disk_space 2>&1)"; rc=$?; }
run_check $(( 120 * GB )); check "healthy disk (120 GB): proceeds" "$rc" 0; check "healthy disk: quiet" "$out" ""
run_check $(( 25 * GB ));  check "exactly 25 GB: quiet" "$out" ""
run_check $(( 20 * GB ));  check "low disk (20 GB): proceeds" "$rc" 0; has "low disk: warns" "$out" "20.0 GB free"; has "low disk: names reclaim" "$out" "simbr reclaim-disk"
run_check $(( 5 * GB ));   check "almost full (5 GB): refuses" "$rc" 2; has "almost full: reason" "$out" "No space left on device"
run_check $(( 8 * GB ));   check "exactly 8 GB: warns and proceeds" "$rc" 0
out="$(FAKE_DF_BROKEN=1 mb_check_disk_space 2>&1)"; rc=$?
check "unreadable df: never blocks" "$rc" 0; has "unreadable df: warns" "$out" "could not read"
out="$(MB_DISK_MIN_GB=30 MB_DISK_WARN_GB=40; FAKE_DF_AVAIL_KB=$(( 20 * GB )) mb_check_disk_space 2>&1)"; rc=$?
check "thresholds env-overridable" "$rc" 2

echo "== cmd_make preflight (real bin/simbr make, fake ssh)"
MK="$SANDBOX/mk"; MKBIN="$MK/bin"; MKHOME="$MK/pchome"; MKMAC="$MK/mac"
mkdir -p "$MKBIN" "$MKHOME/.simbr" "$MK/pc/mobile" "$MKMAC/myapp/mobile" "$MKMAC/.simbr-agent/bin"
cat > "$MKHOME/.simbr/config.toml" <<CFG
[mac.default]
host = "fakemac"
mac_workspace = "$MKMAC"
[workspace]
local_root = "$MK/pc"
name = "myapp"
CFG
cat > "$MKBIN/ssh" <<'SSH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in
  -O|-fN) exit 0 ;;
  -o) shift 2 ;; -tt|-t) shift ;; -*) shift ;;
  *) shift; break ;;
esac; done
printf '%s\n' "$*" >> "$MK_SSH_LOG"
exec env PATH="$MK_FAKE_BIN:$PATH" HOME="$MK_MAC" bash -c "$*"
SSH
printf '#!/usr/bin/env bash\nexit 1\n' > "$MKBIN/mutagen"
printf '#!/usr/bin/env bash\ncase "$1" in exitcode) echo 0;; *) echo "agent $1";; esac\n' > "$MKMAC/.simbr-agent/bin/exec-agent"
chmod +x "$MKBIN"/* "$MKMAC/.simbr-agent/bin/exec-agent"
run_make() {
  local kb="$1"; shift; : > "$MK/ssh.log"
  out="$(cd "$MK/pc/mobile" && env -u MB_PROFILE -u MB_HOME -u MB_CONFIG HOME="$MKHOME" \
         PATH="$MKBIN:/usr/bin:/bin" MK_SSH_LOG="$MK/ssh.log" MK_FAKE_BIN="$FAKE_BIN" MK_MAC="$MKMAC" \
         MB_NO_BUILD_LOCK=1 FAKE_STATE="$FAKE_STATE" FAKE_DF_AVAIL_KB="$kb" ${MK_CAPACITY_KB:+FAKE_DF_CAPACITY_KB=$MK_CAPACITY_KB} \
         "$MB_ROOT/bin/simbr" make "$@" 2>&1)"; rc=$?
  sent=$(grep -c 'runb64' "$MK/ssh.log")
}
mkdir -p "$FAKE_STATE"
run_make $(( 120 * GB )) test-shared; check "healthy disk: build sent" "$sent" 1
run_make $(( 5 * GB )) test-shared; [ "$rc" -ne 0 ] && ok "almost full: exits non-zero" || bad "exited 0"; check "almost full: build not sent" "$sent" 0
run_make $(( 20 * GB )) test-shared; check "low disk: build sent" "$sent" 1; has "low disk: warns" "$out" "Mac disk is getting full"
run_make $(( 5 * GB )) clean-ios; check "almost full: delete-only clean-ios still runs" "$sent" 1
run_make $(( 5 * GB )) clean-ios test-shared; check "almost full: clean-ios + build refused" "$sent" 0

# Pre-build auto-reclaim frees space below refusal threshold so build runs
mkdir -p "$MK/pc/.worktrees/old-wt" "$MKMAC/myapp/.worktrees/old-wt/mobile/src" \
         "$MKMAC/myapp/.worktrees/old-wt/mobile/.build/xcode-derived/Logs/Build" \
         "$MKMAC/myapp/mobile/.build/xcode-derived/Logs/Build"
echo src > "$MKMAC/myapp/.worktrees/old-wt/mobile/src/App.kt"
head -c 409600 /dev/zero > "$MKMAC/myapp/.worktrees/old-wt/mobile/.build/xcode-derived/big.o"
head -c 409600 /dev/zero > "$MKMAC/myapp/mobile/.build/xcode-derived/own.o"
touch -d @1700000000 "$MKMAC/myapp/.worktrees/old-wt/mobile/.build/xcode-derived/Logs/Build"
touch -d @1600000000 "$MKMAC/myapp/mobile/.build/xcode-derived/Logs/Build"
mkused=$(du -sk "$MKMAC" | awk '{print $1}')
export MK_CAPACITY_KB=$(( 8 * GB + mkused - 200 ))
export MB_DISK_AUTORECLAIM_TARGET_KB=$(( 8 * GB + 100 ))
run_make 0 test-shared
check "auto-reclaim freed space so build runs" "$sent" 1
gone   "old worktree derived data deleted" "$MKMAC/myapp/.worktrees/old-wt/mobile/.build/xcode-derived"
exists "old worktree source kept" "$MKMAC/myapp/.worktrees/old-wt/mobile/src/App.kt"
exists "building mirror's own derived data kept" "$MKMAC/myapp/mobile/.build/xcode-derived/own.o"
unset MK_CAPACITY_KB MB_DISK_AUTORECLAIM_TARGET_KB

# Fake Mac + PC world
reset_world() {
  rm -rf "$FAKE_STATE" "$FAKE_HOME" "$SANDBOX/pc"; mkdir -p "$FAKE_STATE"
  : > "$FAKE_STATE/running"
  local H="$FAKE_HOME"
  mkdir -p "$H/myapp/mobile/src" "$H/myapp/mobile/.build/xcode-derived" \
           "$H/myapp/.worktrees/live-a/mobile/src" "$H/myapp/.worktrees/live-a/mobile/.build/xcode-derived" \
           "$H/myapp/.worktrees/gone-b/mobile/.build" "$H/myapp/.worktrees/gone-b/mobile/src" \
           "$H/myapp2/mobile/.build" "$H/myapp2/mobile/src" \
           "$H/Library/Developer/Xcode/DerivedData/MyApp-abc" \
           "$H/Library/Developer/Xcode/iOS DeviceSupport/18.0 (22A)" \
           "$H/Library/Developer/CoreSimulator/Devices/SIM-1" \
           "$H/.android/avd/Pixel.avd" \
           "$H/.simbr/trash/leftover"
  echo src > "$H/myapp/mobile/src/App.kt"
  echo src > "$H/myapp/.worktrees/live-a/mobile/src/App.kt"
  echo src > "$H/myapp/.worktrees/gone-b/mobile/src/App.kt"
  echo out > "$H/myapp/mobile/.build/xcode-derived/big.o"
  echo out > "$H/myapp/.worktrees/gone-b/mobile/.build/out.o"
  echo out > "$H/myapp/.worktrees/live-a/mobile/.build/xcode-derived/big.o"
  echo out > "$H/myapp2/mobile/.build/keep.o"
  echo dd  > "$H/Library/Developer/Xcode/DerivedData/MyApp-abc/x"
  echo ds  > "$H/Library/Developer/Xcode/iOS DeviceSupport/18.0 (22A)/sym"
  echo sim > "$H/Library/Developer/CoreSimulator/Devices/SIM-1/data"
  echo avd > "$H/.android/avd/Pixel.avd/config.ini"
  echo tr  > "$H/.simbr/trash/leftover/junk"
  mkdir -p "$SANDBOX/pc/.worktrees/live-a"
  MB_LOCAL_ROOT="$SANDBOX/pc"; MB_MAC_PROJECT="$H/myapp"
}
H="$FAKE_HOME"

echo "== reclaim-disk: dry run & real run"
reset_world
out="$(mb_reclaim_disk --dry-run 2>&1)"; rc=$?
check "dry run succeeds" "$rc" 0
exists "dry run deletes nothing" "$H/myapp/.worktrees/gone-b"

reset_world
out="$(mb_reclaim_disk 2>&1)"; rc=$?
check "reclaim succeeds" "$rc" 0
gone   "Xcode DerivedData emptied" "$H/Library/Developer/Xcode/DerivedData/MyApp-abc"
exists "Xcode DerivedData folder kept" "$H/Library/Developer/Xcode/DerivedData"
gone   "iOS DeviceSupport emptied" "$H/Library/Developer/Xcode/iOS DeviceSupport/18.0 (22A)"
gone   "Simbr leftover trash emptied" "$H/.simbr/trash/leftover"
gone   "main mirror mobile/.build emptied" "$H/myapp/mobile/.build/xcode-derived"
gone   "live worktree mobile/.build emptied" "$H/myapp/.worktrees/live-a/mobile/.build/xcode-derived"
gone   "deleted worktree mirror removed" "$H/myapp/.worktrees/gone-b"
exists "main source kept" "$H/myapp/mobile/src/App.kt"
exists "live worktree source kept" "$H/myapp/.worktrees/live-a/mobile/src/App.kt"
exists "other workspace untouched" "$H/myapp2/mobile/.build/keep.o"
exists "simulator without plist untouched" "$H/Library/Developer/CoreSimulator/Devices/SIM-1/data"
exists "emulator AVD untouched" "$H/.android/avd/Pixel.avd/config.ini"

echo "== reclaim-disk: standalone project without mobile/ dir works"
reset_world
mkdir -p "$H/standalone/.build/xcode-derived" "$H/standalone/Sources"
echo swift > "$H/standalone/Sources/Main.swift"
echo obj   > "$H/standalone/.build/xcode-derived/a.o"
MB_MAC_PROJECT="$H/standalone" out="$(mb_reclaim_disk 2>&1)"; rc=$?
check  "standalone project reclaim succeeds" "$rc" 0
gone   "standalone .build cleared" "$H/standalone/.build/xcode-derived"
exists "standalone source kept" "$H/standalone/Sources/Main.swift"

echo "== reclaim-disk: nested worktree mirror"
reset_world
IN="$H/myapp/.worktrees/live-a/.worktrees/inner"
mkdir -p "$IN/mobile/src" "$IN/mobile/.build/xcode-derived"
echo src > "$IN/mobile/src/App.kt"
echo out > "$IN/mobile/.build/xcode-derived/big.o"
out="$(mb_reclaim_disk 2>&1)"; rc=$?
check  "reclaim with nested mirror succeeds" "$rc" 0
gone   "nested worktree build cleared" "$IN/mobile/.build/xcode-derived"
exists "nested worktree source kept" "$IN/mobile/src/App.kt"
check  "mb_mirror_root_for nested -> innermost" "$(mb_mirror_root_for "$IN/mobile/ios")" "$IN"

echo "== reclaim-disk: iOS release archives preserved"
reset_world
mkdir -p "$H/myapp/mobile/.build/MyApp-Prod.xcarchive/dSYMs" "$H/myapp/mobile/.build/export-prod" \
         "$H/myapp/.worktrees/gone-b/mobile/.build/MyApp-Beta.xcarchive/dSYMs"
echo sym > "$H/myapp/mobile/.build/MyApp-Prod.xcarchive/dSYMs/MyApp.dSYM"
echo ipa > "$H/myapp/mobile/.build/export-prod/MyApp.ipa"
echo sym > "$H/myapp/.worktrees/gone-b/mobile/.build/MyApp-Beta.xcarchive/dSYMs/MyApp.dSYM"
out="$(mb_reclaim_disk 2>&1)"
exists "main archive kept" "$H/myapp/mobile/.build/MyApp-Prod.xcarchive/dSYMs/MyApp.dSYM"
gone   "exported ipa removed" "$H/myapp/mobile/.build/export-prod"
exists "deleted worktree mirror kept when holding archive" "$H/myapp/.worktrees/gone-b/mobile/.build/MyApp-Beta.xcarchive/dSYMs/MyApp.dSYM"
gone   "...other build outputs cleared" "$H/myapp/.worktrees/gone-b/mobile/.build/out.o"

echo "== reclaim-disk: shut-down simulators' symbol cache & UI-test attachments"
fake_sim() {
  local d="$H/Library/Developer/CoreSimulator/Devices/$1"
  mkdir -p "$d/data/Library/Caches/com.apple.coresymbolicationd/sym" \
           "$d/data/Containers/Data/InternalDaemon/TM/Attachments/run1" \
           "$d/data/Containers/Data/InternalDaemon/OTHER/Attachments" \
           "$d/data/Containers/Data/Application/APP/Documents"
  printf '<?xml version="1.0"?>\n<plist version="1.0">\n<dict>\n\t<key>name</key>\n\t<string>%s</string>\n\t<key>state</key>\n\t<integer>%s</integer>\n</dict>\n</plist>\n' "$3" "$2" > "$d/device.plist"
  echo sym > "$d/data/Library/Caches/com.apple.coresymbolicationd/sym/cache"
  echo png > "$d/data/Containers/Data/InternalDaemon/TM/Attachments/run1/shot.png"
  echo other > "$d/data/Containers/Data/InternalDaemon/OTHER/Attachments/keep"
  echo app > "$d/data/Containers/Data/Application/APP/Documents/user.db"
  printf 'bplist00\x01MCMMetadataIdentifier_\x10\x16com.apple.testmanagerd' > "$d/data/Containers/Data/InternalDaemon/TM/.com.apple.mobile_container_manager.metadata.plist"
  printf 'bplist00\x01MCMMetadataIdentifier_\x10\x0ecom.apple.swcd' > "$d/data/Containers/Data/InternalDaemon/OTHER/.com.apple.mobile_container_manager.metadata.plist"
}
reset_world; fake_sim OFF 1 "iPhone 17 Pro"; fake_sim ON 3 "Active-Sim"
SIMS="$H/Library/Developer/CoreSimulator/Devices"
out="$(mb_reclaim_disk 2>&1)"
gone   "shut-down sim symbol cache emptied" "$SIMS/OFF/data/Library/Caches/com.apple.coresymbolicationd/sym"
gone   "shut-down sim UI-test attachments emptied" "$SIMS/OFF/data/Containers/Data/InternalDaemon/TM/Attachments/run1"
exists "other daemon's Attachments kept" "$SIMS/OFF/data/Containers/Data/InternalDaemon/OTHER/Attachments/keep"
exists "app data kept" "$SIMS/OFF/data/Containers/Data/Application/APP/Documents/user.db"
exists "booted sim caches kept" "$SIMS/ON/data/Library/Caches/com.apple.coresymbolicationd/sym/cache"

reset_world; fake_sim OFF 1 "iPhone 17 Pro"
echo "1 iPhone 17 Pro (OFF) (Booted)" > "$FAKE_STATE/booted_later"
out="$(mb_reclaim_disk 2>&1)"
has    "sim booted after listing is spared" "$out" "the simulator was booted since the listing"
exists "spared sim symbol cache kept" "$SIMS/OFF/data/Library/Caches/com.apple.coresymbolicationd/sym/cache"

echo "== reclaim-disk: refuses during build & protects other profiles"
reset_world; echo xcodebuild > "$FAKE_STATE/running"
out="$(mb_reclaim_disk 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "refuses while xcodebuild runs" || bad "ran during build"

reset_world
mkdir -p "$HOME/.simbr-other"
printf '[mac.other]\nhost = "h"\nmac_workspace = "%s/myapp"\n[workspace]\nlocal_root = "/x"\nname = "wt"\n' "$H" > "$HOME/.simbr-other/config.toml"
out="$(mb_reclaim_disk 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "refuses when another profile lives inside target" || bad "ran over other profile"
rm -rf "$HOME/.simbr-other"

echo "== doctor: truncated .pcm repair"
reset_world
MC_BAD="$H/myapp/.worktrees/live-a/mobile/.build/xcode-derived/ModuleCache.noindex"
MC_OK="$H/myapp/mobile/.build/xcode-derived/ModuleCache.noindex"
mkdir -p "$MC_BAD/ABC" "$MC_OK/DEF"
head -c 200   /dev/zero > "$MC_BAD/ABC/Foundation-1.pcm"
head -c 50000 /dev/zero > "$MC_OK/DEF/Foundation-1.pcm"
out="$(FAKE_DF_AVAIL_KB=$(( 100 * GB )) mb_doctor_disk 2>&1)"
gone   "ModuleCache with truncated .pcm removed" "$MC_BAD"
exists "healthy ModuleCache kept" "$MC_OK/DEF/Foundation-1.pcm"

echo "== reclaim-disk --mirror: one worktree's build output"
mirror_world() {
  reset_world
  M="$H/myapp/.worktrees/wt-1"; PCW="$SANDBOX/pc/.worktrees/wt-1"
  mkdir -p "$PCW/mobile" "$M/mobile/src" "$M/mobile/shared/src/commonMain" "$M/mobile/android/app/src/main" \
           "$M/mobile/.build/xcode-derived" "$M/mobile/shared/build/bin" "$M/mobile/android/app/build/intermediates" \
           "$H/myapp/.worktrees/live-a/mobile/shared/build"
  echo src > "$M/mobile/src/App.kt"
  echo src > "$M/mobile/shared/build.gradle.kts"
  head -c 300000 /dev/zero > "$M/mobile/.build/xcode-derived/big.o"
  head -c 300000 /dev/zero > "$M/mobile/shared/build/bin/shared.klib"
  head -c 300000 /dev/zero > "$M/mobile/android/app/build/intermediates/app.dex"
  echo out > "$H/myapp/.worktrees/live-a/mobile/shared/build/x"
  : > "$FAKE_STATE/procs"
}
mb_ssh_ensure() { :; }
clean() { out="$(mb_reclaim_mirror "$@" 2>&1)"; rc=$?; }

mirror_world; clean --mirror "$PCW"
check "mirror clean succeeds" "$rc" 0
gone  "mobile/.build cleared" "$M/mobile/.build/xcode-derived"
gone  "mobile/shared/build deleted" "$M/mobile/shared/build"
gone  "mobile/android/app/build deleted" "$M/mobile/android/app/build"
exists "source survives" "$M/mobile/src/App.kt"
exists "sibling worktree untouched" "$H/myapp/.worktrees/live-a/mobile/shared/build/x"
# Scoped cleanup: this run's own trash dir is removed without racing/deleting
# another concurrent --mirror run's in-flight trash directory (`leftover`).
check "own trash removed, concurrent run's leftover spared" "$(ls -A "$H/.simbr/trash" 2>/dev/null)" "leftover"

# Build running in THIS mirror refuses; build in another mirror allows
sleep 300 & LIVE_PID=$!
mirror_world; printf '%s\txcodebuild\t%s\n' "$LIVE_PID" "$M/mobile" > "$FAKE_STATE/procs"
clean --mirror "$PCW"
check "build in THIS mirror refused" "$rc" 3
mirror_world; printf '%s\txcodebuild\t%s\n' "$LIVE_PID" "$H/myapp/.worktrees/live-a/mobile" > "$FAKE_STATE/procs"
clean --mirror "$PCW"
check "build in another mirror allowed" "$rc" 0
kill "$LIVE_PID" 2>/dev/null; wait "$LIVE_PID" 2>/dev/null

# Symlinked parent refuses without deleting anything
mirror_world; mv "$M/mobile/shared" "$SANDBOX/outside-shared"; ln -s "$SANDBOX/outside-shared" "$M/mobile/shared"
clean --mirror "$PCW"
exists "symlinked parent never followed" "$SANDBOX/outside-shared/build/bin/shared.klib"
has    "reports symlink refusal" "$out" "left everything in place"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
