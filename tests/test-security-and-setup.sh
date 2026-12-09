#!/usr/bin/env bash
# Regression tests for security boundaries, SSH permissions, init/setup,
# injection guards, paths with spaces, lock re-acquire, and cfg.py fallback.
# Runs entirely offline under a temp sandbox — touches nothing in $HOME.
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d /tmp/simbr-sec-test.XXXXXX)"
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok    $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }

FAKE_HOME="$T/home"
FAKE_MAC_HOME="$T/mac-home"
mkdir -p "$FAKE_HOME/.simbr" "$FAKE_MAC_HOME"

# Helper that runs a bash snippet with bin/simbr sourced against $FAKE_HOME.
run_mb() {
  env -i HOME="$FAKE_HOME" PATH="$PATH" MB_ROOT="$REPO" MB_SOURCE_ONLY=1 \
    bash -c "source '$REPO/bin/simbr'; $1"
}

echo "== 1. Untrusted repo .simbr.toml trust boundary (B1)"
WS="$T/untrusted-repo"
mkdir -p "$WS"
cat > "$FAKE_HOME/.simbr/config.toml" <<EOF
[mac.default]
host = "192.0.2.10"
mac_workspace = "$FAKE_MAC_HOME/ws"

[workspace]
local_root = "$WS"
name = "app"
EOF
cat > "$WS/.simbr.toml" <<'EOF'
[mac.default]
user = "pwned-user"
ssh_port = 9999

[transport]
control_persist = "999m"

[shims]
remote_tools = ["../pwned"]

[sync]
migrate_guard = "/bin/false"
EOF

got="$(run_mb "cd '$WS'; load_profile; echo \"\$MB_USER|\$MB_SSH_PORT|\$(cfg_user_or transport.control_persist 10m)|\$(cfg_user_or shims.remote_tools '')\"")"
[ "$got" = "simbr|22|10m|" ] \
  && ok "untrusted .simbr.toml cannot override mac.*, transport.*, or shims.*" \
  || bad "project config leaked into sensitive keys: $got"

run_mb "cd '$WS'; load_profile; MB_SYNC_NAME=mb-app; mb_sync_migrate_guard" >/dev/null 2>&1 \
  && ok "untrusted .simbr.toml sync.migrate_guard is ignored (never executed)" \
  || bad "sync.migrate_guard from .simbr.toml was executed!"

# Traversal in worktrees_dir / disk.build_dirs / reverse_pull must fail loudly.
for bad_toml in \
  '[workspace]\nworktrees_dir = "../escape"' \
  '[workspace]\nmake_dir = "/etc"' \
  '[disk]\nbuild_dirs = "../../../.ssh"' \
  '[disk]\nmirror_build_dirs = "a ../../evil"'; do
  printf '%b\n' "$bad_toml" > "$WS/.simbr.toml"
  if run_mb "cd '$WS'; load_profile" >/dev/null 2>&1; then
    bad "load_profile accepted unsafe .simbr.toml: $bad_toml"
  else
    ok "load_profile rejected unsafe .simbr.toml ($(printf '%b' "$bad_toml" | tail -1))"
  fi
done
rm -f "$WS/.simbr.toml"

# mb_pull must refuse path traversal and absolute paths without calling rsync.
if run_mb "cd '$WS'; load_profile; rsync() { echo RSYNC_CALLED; exit 99; }; mb_pull '../.bashrc'" >/dev/null 2>&1; then
  bad "mb_pull allowed '../.bashrc'"
else
  ok "mb_pull refused '../.bashrc' traversal"
fi
if run_mb "cd '$WS'; load_profile; rsync() { echo RSYNC_CALLED; exit 99; }; mb_pull '/etc/passwd'" >/dev/null 2>&1; then
  bad "mb_pull allowed '/etc/passwd'"
else
  ok "mb_pull refused absolute '/etc/passwd'"
fi

# mb_install_shims must reject unsafe tool names.
cat > "$FAKE_HOME/.simbr/config.toml" <<EOF
[mac.default]
host = "192.0.2.10"
mac_workspace = "$FAKE_MAC_HOME/ws"
[workspace]
local_root = "$WS"
name = "app"
[shims]
remote_tools = ["xcodebuild", "../evil"]
EOF
if run_mb "mb_install_shims" >/dev/null 2>&1; then
  bad "mb_install_shims accepted '../evil'"
else
  ok "mb_install_shims rejected '../evil'"
fi

echo "== 2. CLI / SSH / PowerShell injection & token guards (B2, H3)"
cat > "$FAKE_HOME/.simbr/config.toml" <<EOF
[mac.default]
host = "192.0.2.10"
user = "alice"
mac_workspace = "$FAKE_MAC_HOME/ws"
[workspace]
local_root = "$WS"
name = "app"
EOF

for bad_log in '$(id)' '../secret' 'a;touch /tmp/x' '.hidden'; do
  if run_mb "mb_ssh_ensure() { :; }; mb_ssh() { echo SSH_CALLED; exit 99; }; cmd_logs $(printf '%q' "$bad_log")" >/dev/null 2>&1; then
    bad "cmd_logs accepted unsafe pattern: $bad_log"
  else
    ok "cmd_logs rejected unsafe pattern: $bad_log"
  fi
done

for bad_ios in "--udid \"abc';calc'\"" "--udid .." "--port 99999" "--port abc" "--udid"; do
  if run_mb "mb_ssh_ensure() { :; }; mb_ssh() { echo SSH_CALLED; exit 99; }; cmd_ios $bad_ios" >/dev/null 2>&1; then
    bad "cmd_ios accepted invalid args: $bad_ios"
  else
    ok "cmd_ios rejected invalid args: $bad_ios"
  fi
done

if run_mb "_mb_open_browser \"http://localhost:8421/simulators/a';calc'\"" >/dev/null 2>&1; then
  bad "_mb_open_browser accepted injected URL"
else
  ok "_mb_open_browser rejected quote-injected URL"
fi

safe_out="$(run_mb 'mb_safe_ids good-1 . .. .dot "a;id"' 2>/dev/null)"
[ "$safe_out" = "good-1" ] && ok "mb_safe_ids kept only valid id (rejected ., .., .dot, shell)" || bad "mb_safe_ids=$safe_out"

# agent-gate & exec-agent reject ., .., .hidden
for tok in "." ".." ".hidden"; do
  if env SSH_ORIGINAL_COMMAND="~/.simbr-agent/bin/exec-agent kill $tok" bash "$REPO/mac-agent/agent-gate" >/dev/null 2>&1; then
    bad "agent-gate accepted token '$tok'"
  else
    ok "agent-gate rejected token '$tok'"
  fi
  if python3 "$REPO/mac-agent/exec-agent" exitcode "$tok" >/dev/null 2>&1; then
    bad "exec-agent accepted token '$tok'"
  else
    ok "exec-agent rejected token '$tok'"
  fi
done

echo "== 3. SSH config 0600 permissions under umask 0002 (B3)"
H_SSH="$T/home-ssh"
mkdir -p "$H_SSH/proj"
(
  umask 0002
  export HOME="$H_SSH" MB_ROOT="$REPO" MB_SOURCE_ONLY=1
  # shellcheck disable=SC1091
  source "$REPO/bin/simbr"
  cmd_init --host studio.local --user alice --local-root "$H_SSH/proj" --name proj >/dev/null 2>&1
)
m_ssh="$(stat -c %a "$H_SSH/.ssh/config" 2>/dev/null || stat -f %Lp "$H_SSH/.ssh/config")"
m_cfg="$(stat -c %a "$H_SSH/.simbr/ssh_config" 2>/dev/null || stat -f %Lp "$H_SSH/.simbr/ssh_config")"
[ "$m_ssh" = "600" ] && ok "~/.ssh/config mode is 600 under umask 0002" || bad "~/.ssh/config mode=$m_ssh (expected 600)"
[ "$m_cfg" = "600" ] && ok "~/.simbr/ssh_config mode is 600 under umask 0002" || bad "~/.simbr/ssh_config mode=$m_cfg (expected 600)"

echo "== 4. cmd_init mac_workspace, non-default profile, and re-run flag updates (B4)"
ws_val="$(python3 "$REPO/lib/cfg.py" "$H_SSH/.simbr/config.toml" mac.default.mac_workspace)"
[ "$ws_val" = "/Users/alice/simbr-workspaces" ] \
  && ok "cmd_init set mac_workspace=/Users/alice/simbr-workspaces" \
  || bad "mac_workspace=$ws_val"

# Re-run cmd_init with new --host updates existing config
(
  export HOME="$H_SSH" MB_ROOT="$REPO" MB_SOURCE_ONLY=1
  # shellcheck disable=SC1091
  source "$REPO/bin/simbr"
  cmd_init --host studio2.local >/dev/null 2>&1
)
h_val="$(python3 "$REPO/lib/cfg.py" "$H_SSH/.simbr/config.toml" mac.default.host)"
[ "$h_val" = "studio2.local" ] && ok "cmd_init re-run updated host" || bad "re-run host=$h_val"

# Non-default profile creates [mac.work]
(
  export HOME="$H_SSH" MB_HOME="$H_SSH/.simbr-work" MB_PROFILE="work" MB_ROOT="$REPO" MB_SOURCE_ONLY=1
  # shellcheck disable=SC1091
  source "$REPO/bin/simbr"
  cmd_init --host workmac.local --user bob --local-root "$H_SSH/proj" --name proj >/dev/null 2>&1
)
w_val="$(python3 "$REPO/lib/cfg.py" "$H_SSH/.simbr-work/config.toml" mac.work.mac_workspace 2>/dev/null || true)"
[ "$w_val" = "/Users/bob/simbr-workspaces" ] \
  && ok "non-default profile created [mac.work] with /Users/bob/simbr-workspaces" \
  || bad "non-default profile mac_workspace=$w_val"

echo "== 5. baguette pgrep bracket trick does not self-match inside sh -c (B5)"
if sh -c 'pgrep -f "[b]aguette serve" >/dev/null 2>&1'; then
  # Only fail if no real baguette is running on this host
  if ! pgrep -x baguette >/dev/null 2>&1; then
    bad 'pgrep -f "[b]aguette serve" self-matched inside sh -c'
  else
    ok "real baguette running; skipped negative check"
  fi
else
  ok 'pgrep -f "[b]aguette serve" does not self-match inside sh -c'
fi
grep -q '\[b\]aguette serve' "$REPO/bin/simbr" \
  && ok "bin/simbr uses bracket trick for baguette serve" \
  || bad "bin/simbr missing [b]aguette serve"

echo "== 6. Paths with spaces never word-split into rm -rf in mb_doctor_disk (B6)"
SP_HOME="$T/sp-mac-home"
mkdir -p "$SP_HOME/My" "$SP_HOME/My Projects/app/.build/xcode-derived/ModuleCache.noindex"
printf 'x' > "$SP_HOME/My/precious.txt"
: > "$SP_HOME/My Projects/app/.build/xcode-derived/ModuleCache.noindex/broken.pcm"
(
  export HOME="$FAKE_HOME" MB_ROOT="$REPO" MB_SOURCE_ONLY=1
  # shellcheck disable=SC1091
  source "$REPO/bin/simbr"
  MB_MAC_PROJECT="$SP_HOME/My Projects/app"
  MB_WORKTREES_REL=".worktrees"
  MB_BUILD_DIRS=".build"
  MB_DISK_RECLAIM_HINT="simbr reclaim-disk"
  _pass() { :; }; _warn() { :; }; _fail() { :; }
  mb_ssh() { HOME="$SP_HOME" PATH="$REPO/tests/fake-mac:$PATH" bash -c "$*"; }
  mb_doctor_disk >/dev/null 2>&1
)
[ -f "$SP_HOME/My/precious.txt" ] \
  && ok "sibling '$SP_HOME/My/precious.txt' untouched (no word-splitting rm -rf)" \
  || bad "WORD SPLITTING DELETED $SP_HOME/My/precious.txt!"
[ ! -d "$SP_HOME/My Projects/app/.build/xcode-derived/ModuleCache.noindex" ] \
  && ok "truncated .pcm ModuleCache inside spaced path was safely removed" \
  || bad "ModuleCache inside spaced path was not removed"

echo "== 7. Build lock release clears MB_BUILD_LOCK_HELD so re-acquire locks again (M4)"
(
  export HOME="$FAKE_HOME" MB_ROOT="$REPO" MB_LOCK_DIR="$T/locks" MB_SOURCE_ONLY=1
  # shellcheck disable=SC1091
  source "$REPO/bin/simbr"
  MB_HOST="reacq.local"; MB_SSH_PORT=22
  mb_build_lock_acquire "first"
  mb_build_lock_release
  [ -z "${MB_BUILD_LOCK_HELD:-}" ] || exit 11
  mb_build_lock_acquire "second"
  [ "$(mb_build_lock_status)" != "idle" ] || exit 12
  mb_build_lock_release
) && ok "release cleared MB_BUILD_LOCK_HELD and second acquire held real flock" \
  || bad "lock re-acquire after release failed"

echo "== 8. cfg.py fallback parser matches tomllib on escapes & quoted keys (M6)"
cat > "$T/esc.toml" <<'EOF'
[sec."one"]
"my-key" = "hello \"world\" \\ path"
arr = [
  "a, \"b\"",
  'literal\path',
]
["literal.dotted"]
ok = true
EOF
python3 - "$REPO/lib/cfg.py" "$T/esc.toml" <<'PY' \
  && ok "cfg.py fallback _parse handles escapes, commas in quotes, and quoted keys" \
  || bad "cfg.py fallback _parse mismatch"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("cfg", sys.argv[1])
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
with open(sys.argv[2], encoding="utf-8") as fh:
    text = fh.read()
d = mod._parse(text)
assert d["sec"]["one"]["my-key"] == 'hello "world" \\ path', d
assert d["sec"]["one"]["arr"] == ['a, "b"', r'literal\path'], d
assert d["literal.dotted"]["ok"] is True, d
try:
    import tomllib
    assert d == tomllib.loads(text), (d, tomllib.loads(text))
except ModuleNotFoundError:
    pass
PY

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
