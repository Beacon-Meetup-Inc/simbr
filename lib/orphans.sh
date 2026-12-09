#!/usr/bin/env bash
# Simbr — Mac-side builds whose owner on this PC is gone (orphans).
#
# When the local PC reboots, WSL restarts, or the client is SIGKILLed, an
# abrupt disconnect sends no FIN to the Mac, so sshd and exec-agent can keep a
# build (xcodebuild / Gradle + its simulator) running in the background.
#
# Every agent run token names its owner:
#   <prefix>-o2-<client>-<boot>-<pidns>-<pid>-<tick>-<epoch>-<rand>
#     client  8 hex of sha1(machine-id | hostname)
#     boot    12 hex of kernel boot_id when the build started
#     pidns   shell's PID-namespace inode
#     pid     waiting simbr process
#     tick    that process's start time in clock ticks since boot (monotonic)
#     epoch   creation timestamp (informational only; never used to decide)
#
# Before every `simbr make` and `simbr exec`, Simbr lists the agent's active
# runs and stops (SIGINT -> SIGTERM -> SIGKILL) ONLY this PC's runs whose owner
# cannot be alive. Foreign runs, live owners, other PID namespaces, unreadable
# (`unknown`) identities, and untagged runs are never stopped automatically.

_mb_proc() { printf '%s' "${MB_PROC_ROOT:-/proc}"; }

mb_client_id() {
  if [ -n "${MB_CLIENT_ID:-}" ]; then printf '%s' "$MB_CLIENT_ID"; return; fi
  local mid="" hn
  mid="$( { tr -d '[:space:]' <"${MB_MACHINE_ID_FILE:-/etc/machine-id}"; } 2>/dev/null )"
  hn="${MB_HOSTNAME-$(hostname 2>/dev/null)}"
  if [ -z "$mid" ] && [ -z "$hn" ]; then printf unknown; return; fi
  printf '%s|%s' "$mid" "$hn" | sha1sum 2>/dev/null | cut -c1-8
}

mb_boot_tag() {
  local b="${MB_BOOT_ID:-}"
  [ -n "$b" ] || b="$(cat "$(_mb_proc)/sys/kernel/random/boot_id" 2>/dev/null)"
  b="$(printf '%s' "$b" | tr -dc '0-9a-fA-F' | cut -c1-12)"
  [ "${#b}" -eq 12 ] && printf '%s' "$b" || printf unknown
}

mb_pidns_tag() {
  if [ -n "${MB_PIDNS:-}" ]; then printf '%s' "$MB_PIDNS"; return; fi
  local n; n="$(readlink "$(_mb_proc)/self/ns/pid" 2>/dev/null | tr -dc '0-9')"
  printf '%s' "${n:-unknown}"
}

# field 22 of /proc/<pid>/stat; `unknown` when unreadable.
mb_start_tick() {
  local stat st
  stat="$(cat "$(_mb_proc)/$1/stat" 2>/dev/null)"
  st="$(printf '%s' "${stat##*) }" | awk '{print $20}')"
  case "$st" in ''|*[!0-9]*) printf unknown;; *) printf '%s' "$st";; esac
}

mb_run_token() {
  local pid="${2:-$$}"
  printf '%s-o2-%s-%s-%s-%s-%s-%s-%s' "$1" "$(mb_client_id)" "$(mb_boot_tag)" "$(mb_pidns_tag)" \
    "$pid" "$(mb_start_tick "$pid")" "$(date +%s 2>/dev/null)" "${RANDOM}"
}

mb_pid_owns_since() {
  [ "$(mb_start_tick "$1")" = "$2" ]
}

# mb_orphan_class <token> -> legacy | unknown | foreign | prior-boot | other-ns | owner-gone | live
mb_orphan_class() {
  local tok="$1" f me x
  IFS=- read -r -a f <<< "$tok"
  [ "${#f[@]}" -ge 9 ] && [ "${f[1]}" = "o2" ] || { echo legacy; return; }
  for x in "${f[2]}" "${f[3]}" "${f[4]}" "${f[5]}" "${f[6]}"; do
    case "$x" in ''|unknown) echo unknown; return;; esac
  done
  me="$(mb_client_id)"; [ "$me" = unknown ] && { echo unknown; return; }
  [ "${f[2]}" = "$me" ] || { echo foreign; return; }
  me="$(mb_boot_tag)"; [ "$me" = unknown ] && { echo unknown; return; }
  [ "${f[3]}" = "$me" ] || { echo prior-boot; return; }
  me="$(mb_pidns_tag)"
  [ "$me" != unknown ] && [ "${f[4]}" = "$me" ] || { echo other-ns; return; }
  if [ ! -e "$(_mb_proc)/${f[5]}" ]; then echo owner-gone; return; fi
  me="$(mb_start_tick "${f[5]}")"
  [ "$me" = unknown ] && { echo unknown; return; }
  if mb_pid_owns_since "${f[5]}" "${f[6]}"; then echo live; else echo owner-gone; fi
}

mb_agent_home_remote() { local a; a="$(mb_agent_path)"; printf '%s' "${a%/bin/*}"; }

# Remote scan: "RUN<TAB>token<TAB>pgid<TAB>alive" plus "BUSY<TAB>names".
mb_orphan_scan() {
  cat <<'REMOTE' | mb_ssh "RUNDIR=$(printf '%q' "$(mb_agent_home_remote)/run") bash -s" 2>/dev/null
set +e
d="${RUNDIR/#\~/$HOME}"
for f in "$d"/*; do
  [ -f "$f" ] || continue
  t="${f##*/}"; case "$t" in ''|.|..|.*|*.tmp|screen-*|*[!A-Za-z0-9._-]*) continue;; esac
  g="$(tr -dc '0-9' <"$f" 2>/dev/null)"; [ -n "$g" ] || continue
  if kill -0 -- "-$g" 2>/dev/null; then a=1; else a=0; fi
  printf 'RUN\t%s\t%s\t%s\n' "$t" "$g" "$a"
done
u=$(id -u); hits=""
pgrep -u "$u" -x xcodebuild >/dev/null 2>&1 && hits="$hits xcodebuild"
pgrep -u "$u" -f GradleWrapperMain >/dev/null 2>&1 && hits="$hits gradle"
pgrep -u "$u" -f org.gradle.launcher.GradleMain >/dev/null 2>&1 && hits="$hits gradle"
printf 'BUSY\t%s\n' "${hits# }"
REMOTE
}

# Remote stop: INT -> TERM -> KILL after verifying run file still names pgid.
mb_orphan_stop_remote() { # token:pgid...
  local tp t g qargs=""
  for tp in "$@"; do
    t="${tp%%:*}"; g="${tp##*:}"
    case "$t" in ''|.|..|.*|*[!A-Za-z0-9._-]*) continue ;; esac
    case "$g" in ''|*[!0-9]*) continue ;; esac
    qargs="$qargs $(printf '%q' "$t:$g")"
  done
  [ -n "$qargs" ] || return 0
  local grace="${MB_ORPHAN_GRACE_S:-15}"
  case "$grace" in ''|*[!0-9]*) grace=15 ;; esac
  cat <<'REMOTE' | mb_ssh "RUNDIR=$(printf '%q' "$(mb_agent_home_remote)/run") GRACE=$grace bash -s$qargs" 2>/dev/null
set +e
d="${RUNDIR/#\~/$HOME}"
gone() { ! kill -0 -- "-$1" 2>/dev/null; }
for tp in "$@"; do
  t="${tp%%:*}"; g="${tp##*:}"
  case "$t" in ''|.|..|.*|*[!A-Za-z0-9._-]*) continue ;; esac
  case "$g" in ''|*[!0-9]*) continue ;; esac
  [ "$(tr -dc '0-9' <"$d/$t" 2>/dev/null)" = "$g" ] || { printf 'SKIP\t%s\trun file changed\n' "$t"; continue; }
  how=""
  for sig in INT TERM KILL; do
    kill -s "$sig" -- "-$g" 2>/dev/null
    n=0; while [ "$n" -lt "$GRACE" ] && ! gone "$g"; do sleep 1; n=$((n+1)); done
    gone "$g" && { how="$sig"; break; }
  done
  [ -n "$how" ] && printf 'STOPPED\t%s\t%s\n' "$t" "$how" || printf 'STUCK\t%s\t%s\n' "$t" "$g"
  rm -f "$d/$t" 2>/dev/null
done
REMOTE
}

_mb_report_stops() {
  local kind tok x
  while IFS=$'\t' read -r kind tok x; do
    case "$kind" in
      STOPPED) info "stopped Mac build $tok (SIG$x)." ;;
      STUCK)   warn "Mac build $tok (group $x) survived SIGKILL." ;;
      SKIP)    info "Mac build $tok: $x — left alone." ;;
    esac
  done
}

# mb_reap_orphans [--dry-run]   Stop this PC's Mac builds whose owner is dead.
mb_reap_orphans() {
  local dry=0; [ "${1:-}" = "--dry-run" ] && dry=1
  MB_MAC_BUSY=""; MB_MAC_RUNS=""; MB_MAC_LEGACY=""
  local out; out="$(mb_orphan_scan)" || { warn "orphan check: could not list Mac builds — carrying on."; return 0; }
  local -a stop=()
  local kind tok pgid alive cls
  while IFS=$'\t' read -r kind tok pgid alive; do
    case "$kind" in
      BUSY) MB_MAC_BUSY="$tok" ;;
      RUN)
        [ "$alive" = "1" ] || continue
        cls="$(mb_orphan_class "$tok")"
        case "$cls" in
          prior-boot|owner-gone)
            warn "Mac build $tok is still running but its owner on this PC is gone ($cls)$([ "$dry" = 1 ] && echo ' — would stop it' || echo ' — stopping it')."
            stop+=("$tok:$pgid") ;;
          *)
            MB_MAC_RUNS="${MB_MAC_RUNS:+$MB_MAC_RUNS }$tok ($cls)"
            [ "$cls" = legacy ] && MB_MAC_LEGACY="${MB_MAC_LEGACY:+$MB_MAC_LEGACY }$tok"
            info "Mac build $tok is running ($cls) — left alone." ;;
        esac ;;
    esac
  done <<< "$out"
  [ "${#stop[@]}" -gt 0 ] && [ "$dry" = 0 ] || return 0
  mb_orphan_stop_remote "${stop[@]}" | _mb_report_stops
  out="$(mb_orphan_scan)" || return 0
  MB_MAC_BUSY="$(printf '%s\n' "$out" | awk -F'\t' '$1=="BUSY"{print $2}')"
  return 0
}

# mb_stop_named <token> [--force]   Manual stop escape hatch (`simbr orphans --stop <token>`).
mb_stop_named() {
  local want="$1" force=0 out kind tok pgid alive cls
  [ "${2:-}" = "--force" ] && force=1
  out="$(mb_orphan_scan)" || { err "could not list Mac builds"; return 1; }
  while IFS=$'\t' read -r kind tok pgid alive; do
    [ "$kind" = RUN ] && [ "$tok" = "$want" ] || continue
    [ "$alive" = 1 ] || { info "Mac build $want is not running."; return 0; }
    cls="$(mb_orphan_class "$tok")"
    case "$cls" in
      live)
        err "Mac build $want belongs to a live process on this PC (pid $(IFS=-; set -- $tok; echo "$6")); stop that process instead."
        return 1 ;;
      prior-boot|owner-gone) ;;
      *)
        info "Mac build $want ($cls): started $(mb_ssh "ps -o lstart=,command= -p $pgid" </dev/null 2>/dev/null | head -1)"
        if [ "$force" -ne 1 ]; then
          err "not stopped: its owner cannot be checked from this PC ($cls) — it may be another machine's build. Confirm with its owner, then: simbr orphans --stop $want --force"
          return 1
        fi ;;
    esac
    warn "stopping Mac build $want ($cls) by hand ..."
    mb_orphan_stop_remote "$tok:$pgid" | _mb_report_stops
    return 0
  done <<< "$out"
  err "no Mac build named $want (list them: simbr orphans)"; return 1
}

# Strict/CI interference reporting: a caller needing clean pass/fail attribution
# sets SIMBR_INTERFERENCE_FILE (or MB_INTERFERENCE_FILE / GATE_INTERFERENCE_FILE).
# Simbr appends a line there whenever the environment (busy Mac, dropped SSH,
# sync timeout) could have caused a build failure.
mb_interference_file() { printf '%s' "${SIMBR_INTERFERENCE_FILE:-${MB_INTERFERENCE_FILE:-${GATE_INTERFERENCE_FILE:-}}}"; }
mb_gate_mode() { [ -n "$(mb_interference_file)" ]; }
mb_note_interference() {
  local f; f="$(mb_interference_file)"
  [ -n "$f" ] || return 0
  printf '%s\n' "$*" >> "$f" 2>/dev/null || true
}

# Strict mode only: wait (bounded) for builds this PC cannot stop to finish
# before starting; if still busy at the deadline, record and refuse.
mb_require_quiet_mac() {
  mb_gate_mode || return 0
  [ -n "${MB_MAC_BUSY:-}" ] || return 0
  local wait_s="${MB_QUIET_WAIT_S:-300}" t0 out
  t0="$(date +%s)"
  warn "another build is running on the Mac ($MB_MAC_BUSY); this build needs a quiet Mac — waiting up to ${wait_s}s ..."
  while [ -n "$MB_MAC_BUSY" ] && [ $(( $(date +%s) - t0 )) -lt "$wait_s" ]; do
    sleep "${MB_QUIET_POLL_S:-10}"
    out="$(mb_orphan_scan)" || continue
    MB_MAC_BUSY="$(printf '%s\n' "$out" | awk -F'\t' '$1=="BUSY"{print $2}')"
  done
  [ -z "$MB_MAC_BUSY" ] && { info "the Mac is quiet now."; return 0; }
  local hint=""
  [ -n "${MB_MAC_LEGACY:-}" ] && hint="; an untagged build ($MB_MAC_LEGACY) may be another machine's build: confirm with its owner first, then: simbr orphans --stop <token> --force"
  mb_note_interference "the Mac was busy with another build ($MB_MAC_BUSY) for ${wait_s}s; running Mac builds: ${MB_MAC_RUNS:-none started by simbr}$hint"
  return 1
}

# After the build (strict mode): record environmental causes of failure.
mb_note_build_interference() {
  local ssh_rc="$1" code="$2" rc="$3" why="" after
  mb_gate_mode || return 0
  [ "$rc" -ne 0 ] 2>/dev/null || return 0
  if [ "$ssh_rc" = 255 ]; then
    case "$code" in
      ''|*[!0-9]*) why="its exit code could not be read" ;;
      255) ;;   # build's own exit 255, relayed verbatim by ssh
      *) [ "$code" -ge 128 ] && why="it ended by signal (exit $code)" ;;
    esac
    [ -n "$why" ] && mb_note_interference "the SSH channel to the Mac dropped mid-build (ssh 255; $why)"
  fi
  after="$(mb_orphan_scan | awk -F'\t' '$1=="BUSY"{print $2}')"
  if [ -n "$after" ]; then
    warn "another build was running on the Mac when this one failed ($after) — this failure is not evidence about the code."
    mb_note_interference "another build was running on the Mac when this one failed ($after)"
  fi
  return 0
}
