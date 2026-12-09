# Testing Simbr

Simbr has two layers of verification:

1. **Automated host-side regression suite (`make lint && make test`)** — runs on
   Linux/WSL in seconds with **no Mac required** (uses `tests/fake-mac/` stubs
   and an isolated private Mutagen daemon).
2. **Real-hardware bring-up** — validates each layer in order on a live
   Windows/WSL2 (or Linux) + Mac pair on the same LAN.

---

## 1. Automated Regression Suite (No Mac Required)

```bash
cd ~/simbr
make lint    # bash -n + python3 -m py_compile across every script and test
make test    # runs all suites under tests/test-*.sh
```

What `make test` covers:

| Suite | Coverage |
|---|---|
| `tests/test-agent-leaks.sh` | `exec-agent` pipe exit codes, zero PTY exit-file leaks, stale `exit/` & dead `run/` pruning, `SIGHUP` `INT -> TERM -> KILL` escalation |
| `tests/test-build-lock.sh` | Per-Mac `flock` build serialization, queueing, timeout (exit 75), multi-host isolation, re-entrancy, opt-out, fd non-inheritance |
| `tests/test-disk-guard.sh` | Disk warn/refuse bands, delete-only exemption, pre-build self-heal (derived-data cap + oldest-first auto-reclaim), shut-down sim cache safety, `*.xcarchive` preservation, truncated `.pcm` repair, atomic `--mirror` trash-move, symlink safety |
| `tests/test-orphan-reap.sh` | Owner-tagged `o2` tokens, wall-clock step immunity, unreadable identity safety, `INT -> TERM -> KILL` reaping, manual `--stop [--force]`, strict/CI interference reporting |
| `tests/test-pull-worktree.sh` | Worktree- and nested-worktree-scoped `rsync` reverse-pull isolation |
| `tests/test-reclaim-scoping.sh` | Same-platform reclamation, device claims + expiry, duplicate-only floor, critical override, leave-as-found sweep, `simbr cleanup` scoping |
| `tests/test-sync-ignores.sh` | Built-in + project `.simbr.toml` `extra_ignores` + `!` negations + `simbr sync drift` (isolated Mutagen daemon) |
| `tests/test-sync-selective.sh` | Per-tree session creation, auto-pause on idle, flock holder counting, crash/recycled-PID pruning, publish freeze, GC, halted worktree recovery, legacy migration + guard hook, `cmd_make`/`cmd_ssh` end-to-end |
| `tests/test-sync-target.sh` | Path-to-session routing for root, worktrees, nested worktrees, custom `worktrees_dir`, and out-of-workspace paths |

*Note:* `test-sync-ignores.sh` and `test-sync-selective.sh` require `mutagen`
and `flock` locally and prove their test Mutagen daemon is private
(`MUTAGEN_DATA_DIRECTORY` inside a temp sandbox) before touching any session.

---

## 2. Real-Hardware Bring-Up (Layer by Layer)

Test the layers **in order** — a transparent proxy is easy to verify in stages.

### Prerequisites on the Mac

```bash
xcode-select --install && sudo xcodebuild -license accept
brew install tddworks/tap/baguette                    # Apple Silicon + Xcode 26 (iOS stream + input)
brew install android-platform-tools                   # optional: Android adb (or Android Studio)
# Optional (iOS <= 18 input or accessibility readback):
#   brew tap facebook/fb && brew install idb-companion && pipx install fb-idb
# Enable SSH: System Settings ▸ General ▸ Sharing ▸ Remote Login = ON
```

### Bootstrap & pair from Windows/WSL2 (or Linux)

Keep both `simbr` and your project tree on **WSL2 ext4** (`~/...`), never `/mnt/c`:

```bash
cd ~/simbr && ./install/get.sh
simbr setup --host studio.local --user <mac-user> --local-root ~/projects/myapp
simbr doctor
```

If using Android builds/emulators on the Mac, load the shared localhost-only adb
LaunchAgent on the Mac:

```bash
simbr ssh 'launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.simbr.agentd.plist'
```

### Smoke-test each layer

```bash
# (a) Transport
simbr ssh true && echo "SSH master OK"

# (b) Selective sync — flush, verify on Mac, verify auto-pause
touch ~/projects/myapp/PING && simbr sync flush
simbr ssh 'ls /Users/<mac-user>/simbr-workspaces/myapp/PING'
rm ~/projects/myapp/PING && simbr sync flush
simbr sync status                      # session should show STATE=paused, USERS=0

# (c) Transparent exec + PATH shims
simbr exec xcodebuild -version ; echo "exit=$?"
simbr shims install                    # then add ~/.simbr/shims to PATH

# (d) Disk, orphans, and claims diagnostics (read-only)
simbr reclaim-disk --dry-run
simbr orphans
simbr claims

# (e) iOS Simulator window (baguette web UI over dedicated tunnel)
simbr ios --list
simbr ios                              # opens reused chromeless window
simbr ios --stop                       # tears down tunnel + baguette serve + claims

# (f) Android Emulator window (scrcpy over forwarded Mac adb server)
simbr android --list
simbr android

# (g) Clean shutdown of all local background state
simbr stop
simbr status
```

---

## 3. Isolating a Failing Layer

Run the raw command over `simbr ssh` to distinguish a Mac toolchain issue from
Simbr wiring:

```bash
simbr ssh 'export PATH=/opt/homebrew/bin:$PATH; baguette list'
simbr ssh '~/.simbr-agent/bin/mb-input caps --udid <UDID>'
simbr ssh '~/.simbr-agent/bin/mb-input selftest --udid <UDID>'
simbr ssh 'adb devices'
simbr sync status
simbr doctor
```

See [TROUBLESHOOTING.md](TROUBLESHOOTING.md) for common fixes.
