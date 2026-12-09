#!/usr/bin/env bash
# Regression test for selective sync (`lib/sync.sh`): one Mutagen session per
# tree, resumed on use and paused when idle, crash-pruned holder counts, freeze,
# gc, halted session recovery, legacy migration + optional guard hook, and
# end-to-end `cmd_make` / `cmd_ssh` / `cmd_exec` behavior.
#
# Runs in a private Mutagen daemon (MUTAGEN_DATA_DIRECTORY in a temp sandbox)
# proven isolated before any destructive call. No Mac required.
#
# Run: tests/test-sync-selective.sh
set -uo pipefail

MB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MB_ROOT
export MB_PROFILE=testprofile
unset SIMBR_INTERFERENCE_FILE GATE_INTERFERENCE_FILE MB_INTERFERENCE_FILE
. "$MB_ROOT/lib/common.sh"
. "$MB_ROOT/lib/sync.sh"
require_cmd mutagen
require_cmd flock

SANDBOX="$(mktemp -d)"
export MUTAGEN_DATA_DIRECTORY="$SANDBOX/mutagen-data"
export MB_NAME="seltest$$"
export MB_WORKTREES_REL=".worktrees"
PRIVATE=0
foreign_sessions() { mutagen sync list --template '{{range .}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null | grep -v -e '^$' -e "^mb-$MB_NAME\$" -e "^mb-$MB_NAME--"; }
guard_private() {
  [ "$PRIVATE" = 1 ] || { echo "REFUSING: Mutagen daemon was not proven private"; return 1; }
  local f; f="$(foreign_sessions)"
  [ -z "$f" ] || { echo "REFUSING: daemon shows unrelated sessions: $f"; return 1; }
}
safe_terminate_all() { guard_private && mutagen sync terminate --all >/dev/null 2>&1; }
safe_daemon_stop()   { guard_private && mutagen daemon stop >/dev/null 2>&1; }
cleanup() {
  touch "$SANDBOX/stop" 2>/dev/null
  if [ "$PRIVATE" = 1 ]; then safe_terminate_all || true; safe_daemon_stop || true
  else
    local p; for p in $(pgrep -f "mutagen daemon run" 2>/dev/null); do
      tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -qx "MUTAGEN_DATA_DIRECTORY=$MUTAGEN_DATA_DIRECTORY" && kill "$p" 2>/dev/null
    done
  fi
  [ -n "$SANDBOX" ] && [ -d "$SANDBOX" ] && rm -rf "$SANDBOX"
}
trap cleanup EXIT
mutagen daemon start >/dev/null 2>&1 || { echo "could not start private Mutagen daemon"; exit 1; }
n0="$(mutagen sync list --template '{{len .}}' 2>/dev/null)"
if [ -d "$MUTAGEN_DATA_DIRECTORY" ] && [ "$n0" = 0 ]; then PRIVATE=1
else echo "ABORT: not a private Mutagen daemon"; exit 1; fi

export MB_HOME="$SANDBOX/home"
export MB_CONFIG="$MB_HOME/config.toml"
export MB_LOCAL_ROOT="$SANDBOX/pc/myapp" MB_MAC_PROJECT="$SANDBOX/mac/myapp"
export MB_SYNC_READY_WAIT_S=20 MB_SYNC_RETRY_S=1 MB_SYNC_LOCK_WAIT_S=15
export MB_NO_BUILD_LOCK=1
mkdir -p "$MB_HOME" "$MB_MAC_PROJECT"
mb_sync_beta_url()   { printf '%s' "$1"; }
mb_sync_mkdir_beta() { mkdir -p "$1"; }
mb_ssh_ensure()      { :; }

PASS=0 FAIL=0
ok()  { printf '  ok    %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }
state() { local i; i="$(mb_sync_info "$1" 2>/dev/null)" || { echo none; return; }; echo "${i%%|*}"; }
expect_state() { local got; got="$(state "$1")"; [ "$got" = "$2" ] && ok "$3 ($1 $got)" || bad "$3: $1 is $got, want $2"; }
n_sessions() { mutagen sync list --template '{{range .}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null | grep -c .; }

for d in "" ".worktrees/wt1/" ".worktrees/wt2/" ".worktrees/wt3/"; do
  mkdir -p "$MB_LOCAL_ROOT/${d}mobile"; echo "src ${d:-root}" > "$MB_LOCAL_ROOT/${d}mobile/App.kt"
done
ROOT_S="mb-$MB_NAME" WT1_S="mb-$MB_NAME--wt1" WT2_S="mb-$MB_NAME--wt2"

cat > "$SANDBOX/user.sh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
. "$MB_ROOT/lib/common.sh"; . "$MB_ROOT/lib/sync.sh"
mb_sync_beta_url()   { printf '%s' "$1"; }
mb_sync_mkdir_beta() { mkdir -p "$1"; }
cd "$1" || exit 2
mb_sync_target; mb_sync_acquire || exit 3
trap 'mb_sync_release' EXIT
[ "$MB_SYNC_FROZEN" = 1 ] || mb_sync_flush_ready || exit 4
[ "$2" = freeze ] && mb_sync_freeze
echo "$MB_SYNC_FROZEN" > "$SANDBOX/$3.frozen"
touch "$SANDBOX/$3.ready"
[ "$2" = crash ] && kill -9 $$
while [ ! -f "$SANDBOX/$3.stop" ] && [ ! -f "$SANDBOX/stop" ]; do sleep 0.2; done
EOF
chmod +x "$SANDBOX/user.sh"
export SANDBOX
start_user() {
  rm -f "$SANDBOX/$3.ready" "$SANDBOX/$3.stop"
  "$SANDBOX/user.sh" "$1" "$2" "$3" >"$SANDBOX/$3.log" 2>&1 &
  eval "PID_$3=$!"
  local i; for i in $(seq 1 150); do [ -f "$SANDBOX/$3.ready" ] && return 0; sleep 0.2; done
  echo "    (user $3 never got ready: $(tail -3 "$SANDBOX/$3.log"))"; return 1
}
stop_user() { local p; touch "$SANDBOX/$1.stop"; p="$(eval echo "\${PID_$1:-}")"; [ -n "$p" ] && wait "$p" 2>/dev/null; }
one_shot() {
  ( cd "$1" && mb_sync_target && mb_sync_acquire && { mb_sync_flush_ready; rc=$?; mb_sync_release; exit $rc; } )
}

echo "checkout session: covers checkout, never worktrees"
one_shot "$MB_LOCAL_ROOT/mobile" >/dev/null 2>&1 && ok "checkout command flushed" || bad "checkout acquire+flush failed"
[ -f "$MB_MAC_PROJECT/mobile/App.kt" ] && ok "checkout source reached Mac copy" || bad "checkout source missing"
[ -e "$MB_MAC_PROJECT/.worktrees" ] && bad "checkout session mirrored .worktrees" || ok "checkout session excluded .worktrees"
expect_state "$ROOT_S" paused "checkout session paused once idle"

echo "worktree session: created on first use, paused after"
before="$(n_sessions)"
one_shot "$MB_LOCAL_ROOT/.worktrees/wt1/mobile" >/dev/null 2>&1 && ok "wt1 flushed" || bad "wt1 failed"
[ "$(n_sessions)" -eq $((before + 1)) ] && ok "one new session for wt1" || bad "unexpected session count"
[ -f "$MB_MAC_PROJECT/.worktrees/wt1/mobile/App.kt" ] && ok "wt1 source reached Mac copy" || bad "wt1 source missing"
[ -e "$MB_MAC_PROJECT/.worktrees/wt2" ] && bad "wt2 synced prematurely" || ok "wt2 not synced"
expect_state "$WT1_S" paused "wt1 paused once idle"

echo "resume on use: edit while paused flushes next run"
echo "edit-2" > "$MB_LOCAL_ROOT/.worktrees/wt1/mobile/App.kt"
one_shot "$MB_LOCAL_ROOT/.worktrees/wt1" >/dev/null 2>&1
[ "$(cat "$MB_MAC_PROJECT/.worktrees/wt1/mobile/App.kt" 2>/dev/null)" = "edit-2" ] && ok "edit flushed after resume" || bad "stale after resume"
expect_state "$WT1_S" paused "paused again"

echo "lock: Mutagen daemon never inherits lock fd"
lk="$MB_HOME/sync-use/$WT1_S.lock"
safe_daemon_stop || exit 1
one_shot "$MB_LOCAL_ROOT/.worktrees/wt1" >/dev/null 2>&1 && ok "command restarted daemon" || bad "daemon restart failed"
flock -n "$lk" true && ok "session lock free after daemon start" || { bad "fd 9 leaked to daemon"; safe_daemon_stop; }

echo "use count: never paused while another command uses it"
start_user "$MB_LOCAL_ROOT/.worktrees/wt1" hold A && ok "A holds wt1" || bad "A failed"
expect_state "$WT1_S" active "A resumed it"
one_shot "$MB_LOCAL_ROOT/.worktrees/wt1" >/dev/null 2>&1
expect_state "$WT1_S" active "B ending while A runs leaves active"
start_user "$MB_LOCAL_ROOT/.worktrees/wt1" hold C
stop_user A
expect_state "$WT1_S" active "A ending while C runs leaves active"
stop_user C
expect_state "$WT1_S" paused "last user out pauses it"

echo "crashed user: pruned by pid + start time"
start_user "$MB_LOCAL_ROOT/.worktrees/wt1" crash K; wait "$PID_K" 2>/dev/null
expect_state "$WT1_S" active "SIGKILLed command leaves active"
(mb_sync_gc) >/dev/null 2>&1
expect_state "$WT1_S" paused "gc prunes dead user and pauses"
(MB_SYNC_NAME="$WT1_S"; mb_sync_resume) >/dev/null 2>&1
printf '%s 1 tfake 0\n' "$$" >> "$MB_HOME/sync-use/$WT1_S.holders"
(MB_SYNC_KIND=worktree; mb_sync_gc) >/dev/null 2>&1
expect_state "$WT1_S" paused "recycled pid (wrong start time) pruned"

echo "freeze: publish run keeps session paused for everyone"
start_user "$MB_LOCAL_ROOT/.worktrees/wt1" freeze P
expect_state "$WT1_S" paused "publish paused it"
start_user "$MB_LOCAL_ROOT/.worktrees/wt1" hold Q
[ "$(cat "$SANDBOX/Q.frozen" 2>/dev/null)" = 1 ] && ok "second command sees freeze" || bad "freeze missed"
expect_state "$WT1_S" paused "second command did not resume"
stop_user P
expect_state "$WT1_S" active "unfreezing with waiting user resumes it"
stop_user Q
expect_state "$WT1_S" paused "last user out pauses it"

echo "gc: deleted worktree session terminated, Mac copy kept"
one_shot "$MB_LOCAL_ROOT/.worktrees/wt2" >/dev/null 2>&1
rm -rf "$MB_LOCAL_ROOT/.worktrees/wt2"
(mb_sync_gc) >/dev/null 2>&1
expect_state "$WT2_S" none "gc terminated deleted worktree session"
[ -f "$MB_MAC_PROJECT/.worktrees/wt2/mobile/App.kt" ] && ok "gc kept Mac copy for reclaim-disk" || bad "gc deleted Mac copy"

echo "halted worktree session: unpaused at release, auto-recreated on next command"
mstat() { mutagen sync list "$1" --template '{{range .}}{{.Status}}|{{.Paused}}{{end}}' 2>/dev/null; }
halt_wt1() {
  start_user "$MB_LOCAL_ROOT/.worktrees/wt1" hold H || return 1
  rm -rf "$MB_LOCAL_ROOT/.worktrees/wt1"
  local i s; for i in $(seq 1 40); do s="$(mstat "$WT1_S")"; case "$s" in Halted*) break ;; esac; sleep 0.5; done
  mkdir -p "$MB_LOCAL_ROOT/.worktrees/wt1/mobile"; echo "$1" > "$MB_LOCAL_ROOT/.worktrees/wt1/mobile/App.kt"
  case "$s" in Halted*) return 0 ;; *) return 1 ;; esac
}
halt_wt1 "readded-1" && ok "deleting worktree under running session halts it" || bad "could not halt session"
stop_user H
s="$(mstat "$WT1_S")"
case "$s" in Halted*"|false") ok "release leaves halted session unpaused ($s)" ;; *) bad "release paused halted session: $s" ;; esac
out="$(one_shot "$MB_LOCAL_ROOT/.worktrees/wt1" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "next command on halted session succeeds" || bad "next command failed ($rc)"
[ "$(cat "$MB_MAC_PROJECT/.worktrees/wt1/mobile/App.kt" 2>/dev/null)" = "readded-1" ] && ok "re-added content reached Mac" || bad "stale after halt recovery"
expect_state "$WT1_S" paused "recreated session paused after command"

echo "legacy mode + migrate (+ optional guard hook)"
safe_terminate_all || exit 1
rm -rf "$MB_HOME/sync-use"
old=(); while IFS= read -r -d '' x; do [ "$x" = "--ignore=$(mb_sync_wt_ignore)" ] || old+=("$x"); done < <(mb_sync_ignores)
mutagen sync create --name "$ROOT_S" --sync-mode=one-way-replica --watch-polling-interval="$MB_SYNC_POLL_INTERVAL" \
  "${old[@]}" "$MB_LOCAL_ROOT" "$MB_MAC_PROJECT" >/dev/null 2>&1 && mutagen sync flush "$ROOT_S" >/dev/null 2>&1
one_shot "$MB_LOCAL_ROOT/.worktrees/wt3" >/dev/null 2>&1
[ "$(n_sessions)" -eq 1 ] && ok "pre-migration: worktree uses root session" || bad "created extra session before migration"
expect_state "$ROOT_S" active "legacy root stays active"
mb_sync_root_legacy && ok "root reads as legacy" || bad "root did not read as legacy"

# Guard hook refusal
printf '#!/usr/bin/env bash\necho "guard refused" >&2; exit 1\n' > "$SANDBOX/guard-deny"
chmod +x "$SANDBOX/guard-deny"
out="$(MB_SYNC_MIGRATE_GUARD="$SANDBOX/guard-deny" mb_sync_migrate 2>&1)" && bad "migrate ignored failing guard hook" \
  || ok "failing MB_SYNC_MIGRATE_GUARD hook blocks migrate"
mb_sync_root_legacy && ok "refused migrate left legacy root untouched" || bad "refused migrate modified root"

# Guard hook pass + idempotency
printf '#!/usr/bin/env bash\nexit 0\n' > "$SANDBOX/guard-ok"
chmod +x "$SANDBOX/guard-ok"
(MB_SYNC_MIGRATE_GUARD="$SANDBOX/guard-ok" mb_sync_migrate) >"$SANDBOX/migrate.log" 2>&1 && ok "migrate succeeds when guard allows" || bad "migrate failed: $(tail -3 "$SANDBOX/migrate.log")"
mb_sync_root_legacy && bad "still legacy after migrate" || ok "root now ignores worktrees"
expect_state "$ROOT_S" paused "migrated root is paused"
(mb_sync_migrate) >"$SANDBOX/migrate2.log" 2>&1 && grep -q "nothing to migrate" "$SANDBOX/migrate2.log" \
  && ok "migrate is idempotent" || bad "second migrate not a no-op"

echo "real cmd_make / cmd_ssh / cmd_exec (Mac stubbed)"
WT1_MAC="$MB_MAC_PROJECT/.worktrees/wt1/mobile/App.kt"
cat > "$SANDBOX/mkstubs.sh" <<'EOF'
load_profile() { :; }; mb_ssh_ensure() { :; }; mb_reap_orphans() { :; }; mb_disk_self_heal() { :; }
mb_check_disk_space() { return 0; }; mb_check_proc_pressure() { :; }; mb_check_mem_pressure() { :; }
mb_require_quiet_mac() { return 0; }; mb_note_build_interference() { :; }
mb_sync_beta_url() { printf '%s' "$1"; }
[ -n "${MK_MKDIR_FAILS:-}" ] && mb_sync_mkdir_beta() { return 1; } || mb_sync_mkdir_beta() { mkdir -p "$1"; }
mb_ssh() {
  case "$*" in
    *exitcode*) echo 0 ;;
    *runb64*|"$MK_SSH_MARK"*)
      { local i; i="$(mb_sync_info "$MK_S" 2>/dev/null)" || i=none
        printf 'state=%s frozen=%s mac=%s stdin=%s\n' "${i%%|*}" "$([ -f "$(mb_sync_state freeze "$MK_S")" ] && echo 1 || echo 0)" \
          "$(cat "$MK_MAC" 2>/dev/null)" "$( [ -t 0 ] && echo tty || head -c 40 2>/dev/null | tr -d '\n')"
      } >> "$SANDBOX/mk.during"; echo "remote ran" ;;
    *) : ;;
  esac
}
EOF
mk() {
  local dir="$1" s="$2"; shift 2
  : > "$SANDBOX/mk.during"; : > "$SANDBOX/mk.after"
  ( cd "$dir" || exit 2
    MB_SOURCE_ONLY=1 . "$MB_ROOT/bin/simbr"
    export MK_S="$s" MK_MAC="$WT1_MAC" MK_SSH_MARK="probe-mac" MB_USER=tester MB_HOST=fakemac
    . "$SANDBOX/mkstubs.sh"
    [ -n "${MK_FLUSH_FAILS:-}" ] && mb_sync_flush_ready() { return 1; }
    "$@" > "$SANDBOX/mk.out" 2>&1 < "${MK_STDIN:-/dev/null}"; rc=$?
    i="$(mb_sync_info "$s" 2>/dev/null)" || i=none
    echo "rc=$rc after=${i%%|*} users=$(mb_sync_holder_count "$s") frozen=$([ -f "$(mb_sync_state freeze "$s")" ] && echo 1 || echo 0)" > "$SANDBOX/mk.after"
  )
  echo "exit=$?" >> "$SANDBOX/mk.after"
}
during() { cat "$SANDBOX/mk.during" 2>/dev/null; }
after()  { cat "$SANDBOX/mk.after" 2>/dev/null | tr '\n' ' '; }

echo "make-edit-1" > "$MB_LOCAL_ROOT/.worktrees/wt1/mobile/App.kt"
mk "$MB_LOCAL_ROOT/.worktrees/wt1/mobile" "$WT1_S" cmd_make test-shared
case "$(during)" in *"state=active frozen=0 mac=make-edit-1"*) ok "cmd_make flushed edit on resumed session" ;; *) bad "cmd_make during: $(during) / $(tail -3 "$SANDBOX/mk.out")" ;; esac
case "$(after)" in *"rc=0 after=paused users=0"*) ok "cmd_make released and paused session" ;; *) bad "cmd_make after: $(after)" ;; esac

mk "$MB_LOCAL_ROOT/.worktrees/wt1/mobile" "$WT1_S" cmd_make publish-beta-ios
case "$(during)" in *"state=paused frozen=1"*) ok "publish target froze session" ;; *) bad "publish during: $(during)" ;; esac
case "$(after)" in *"rc=0 after=paused users=0 frozen=0"*) ok "publish unfroze and released" ;; *) bad "publish after: $(after)" ;; esac

echo "ssh-edit-1" > "$MB_LOCAL_ROOT/.worktrees/wt1/mobile/App.kt"
echo "piped-input" > "$SANDBOX/stdin.txt"
before_mac="$(cat "$WT1_MAC" 2>/dev/null)"
MK_STDIN="$SANDBOX/stdin.txt" mk "$MB_LOCAL_ROOT/.worktrees/wt1/mobile" "$WT1_S" cmd_ssh probe-mac
case "$(during)" in *"state=paused frozen=0 mac=$before_mac stdin=piped-input"*) ok "plain ssh skips sync and preserves stdin" ;; *) bad "plain ssh: $(during)" ;; esac
MK_STDIN="$SANDBOX/stdin.txt" mk "$MB_LOCAL_ROOT/.worktrees/wt1/mobile" "$WT1_S" cmd_ssh --sync probe-mac
case "$(during)" in *"state=active frozen=0 mac=ssh-edit-1 stdin=piped-input"*) ok "ssh --sync flushed and preserved stdin" ;; *) bad "ssh --sync: $(during)" ;; esac

echo "sync where:"
w="$(cd "$MB_LOCAL_ROOT/.worktrees/wt1/mobile" && mb_sync_target && mb_sync_where)"
[ "$w" = "$MB_MAC_PROJECT/.worktrees/wt1" ] && ok "sync where -> worktree Mac copy" || bad "where: $w"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
