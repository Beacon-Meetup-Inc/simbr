# Simbr Architecture

Simbr makes a remote Mac on your LAN feel local to a Windows/WSL2 or Linux
mobile developer. Your git tree and editor stay on WSL2/Linux ext4 (single
source of truth); the Apple/Android toolchain runs on your Mac; iOS Simulators
and Android Emulators appear as native local windows. One developer, one
dedicated Mac, one trusted LAN (**1:1**).

Simbr owns **developer integration, synchronization, and resource safety** — it
deliberately wraps best-in-class streamers (**baguette** for iOS Simulator,
**scrcpy** for Android Emulator) instead of reinventing screen streaming.

```
 Windows / WSL2 (ext4, source of truth)                 Mac (1:1, same LAN)
 ┌────────────────────────────────────┐                 ┌──────────────────────────────┐
 │ PATH shims (xcodebuild, pod, …)   ─┼──exec───┐       │ exec-agent (pipe/pty, own    │
 │ Selective Mutagen sync (auto-pause)┼──sync───┤  SSH  │   pgrp, true exit, env auto) │
 │ Per-Mac build lock (flock)        ─┼──guard──┤ Master│ Device claims & disk guards  │
 │ baguette web UI (dedicated tunnel) ─┼──video──┼──────►│ baguette serve (iOS stream)  │
 │ scrcpy (Android emulator window)  ─┼──adb────┘       │ adb server (127.0.0.1 only)  │
 └────────────────────────────────────┘                 │ Xcode · Android SDK          │
                                                        └──────────────────────────────┘
```

## 1. Transport Topology

- **Command & sync master:** Every CLI command, Mutagen sync, reverse-pull
  `rsync`, and `scrcpy`/`adb` forward shares a single authenticated OpenSSH
  `ControlMaster` defined in `~/.simbr/ssh_config` and `Include`d from
  `~/.ssh/config`. Lock file descriptors (`8`, `9`) and stdin are closed before
  spawning `ssh -fN` so the `ControlPersist` background master can never pin
  locks or consume piped input.
- **Dedicated iOS stream tunnel:** The `baguette` web UI runs on its own
  supervised SSH port-forward (`ControlMaster=no`, `ControlPath=none`,
  `ExitOnForwardFailure=yes`, gentler keepalives). A disposable command master's
  `ControlPersist` timeout or heavy sync/build traffic can never drop an active
  simulator window. The supervisor traps `TERM`/`INT`/`HUP` and terminates its
  exact child `ssh` PID on `simbr ios --stop` or `simbr stop`.

## 2. Layered Configuration & CWD Profile Routing

- **CWD auto-selection (`lib/common.sh`):** When `MB_PROFILE` is unset, Simbr
  scans `~/.simbr/config.toml` and `~/.simbr-*/config.toml` and selects the
  profile whose `workspace.local_root` is the longest prefix of `$PWD`. Every
  shell — interactive, scripted, or IDE-spawned — automatically targets the
  matching Mac workspace.
- **User vs. project config:** Machine-specific settings (Mac host, user, SSH
  key, `local_root`, `name`) live privately in `~/.simbr/config.toml`. Optional
  team-shared project settings (`workspace.worktrees_dir`, `sync.extra_ignores`,
  `reverse_pull.*`, `disk.*`, `make.*`, `android.*`) can be committed to
  `<repo>/.simbr.toml`. Precedence is: **environment variable > user
  `config.toml` > project `.simbr.toml` > built-in default**.

## 3. Injection-Proof Command Proxy (`exec-agent`)

The client never sends a shell string to the Mac for `exec` or `make`. It
encodes `base64(JSON {mode, token, cwd, cmd:[tool, args…]})` and invokes:

```
~/.simbr-agent/bin/exec-agent runb64 <base64>
```

The wire form is a single space-free, metacharacter-free token (safe under the
optional `agent-gate` forced command). On the Mac, `exec-agent`:

1. Augments `PATH` (Homebrew, `~/.local/bin`, `$ANDROID_HOME/platform-tools`),
   `ANDROID_HOME`/`ANDROID_SDK_ROOT`, and `JAVA_HOME` (Homebrew OpenJDK, Android
   Studio JBR, `/usr/libexec/java_home`) so non-interactive SSH shells find
   installed toolchains without hand-editing `~/.zshenv`.
2. Prunes stale exit markers (`>24h`) and dead-pgid run markers so
   `~/.simbr-agent/{run,exit}` cannot grow unboundedly.
3. Executes `cmd` directly (`subprocess.Popen(..., shell=False)`):
   - **pipe mode:** Starts a new session/process-group (`start_new_session=True`)
     with binary-clean inherited fds, records its pgid under `run/<token>`,
     relays client `Ctrl-C` via `exec-agent kill <token>`, escalates
     `SIGINT -> SIGTERM -> SIGKILL` if SSH disconnects (`SIGHUP`/`SIGTERM`), and
     atomically records the true exit code in `exit/<token>` (disambiguating
     from SSH's overloaded `255`).
   - **pty mode:** Attaches to the SSH PTY (`ssh -tt`) for interactive prompts
     and skips writing an unused exit marker.

## 4. Selective Per-Tree File Sync (`lib/sync.sh`)

Mutagen runs in `one-way-replica` mode (local → Mac). On Linux/WSL, polling
watchers scale CPU linearly with synced file count, so Simbr isolates and pauses
sessions:

- **Per-tree sessions:** The root session (`mb-<name>`) ignores
  `/<worktrees_dir>`. Any command run inside `<worktrees_dir>/<wt>` (including
  nested worktrees) resolves via `mb_tree_root_for()` to that worktree's own
  session (`mb-<name>--<wt>`), created on first use and aimed at the matching
  Mac mirror path.
- **Flock-backed holder counting:** Each command registers `<pid> <start-tick>
  <token>` under a per-session `flock` (fd 9). The session is resumed on acquire
  and paused when the last live holder releases. Dead or recycled PIDs are
  pruned automatically. Every `mutagen` invocation closes fds 8 and 9 so the
  daemon never inherits locks.
- **Freeze, halt recovery & GC:** Archive/publish targets freeze the session
  paused while the Mac writes transient build files. Halted worktree sessions
  (`HaltedOnRootDeletion`) stay unpaused for `simbr doctor` visibility and
  auto-recreate on the next command. `simbr sync gc` terminates sessions for
  deleted worktrees (leaving Mac copies for `reclaim-disk`).
- **Narrow reverse channel (`mb_pull`):** Named Mac-generated outputs listed
  under `[reverse_pull]` are pulled back via additive `rsync` into the active
  checkout (`mb_tree_root_for "$PWD"`), never clobbering the main checkout from
  a worktree build.

## 5. Resource Safety & Leak Prevention

| Layer | Mechanism |
|---|---|
| **Build concurrency** (`lib/lock.sh`) | Per-Mac (`host:port`) kernel `flock` on fd 8 serializes `make`, `reclaim-disk`, and `sync migrate` across all local terminals/profiles. Re-entrant via `MB_BUILD_LOCK_HELD`; opt-out via `MB_NO_BUILD_LOCK=1`. |
| **Orphaned Mac builds** (`lib/orphans.sh`) | Owner-tagged `o2` tokens (`client-boot-pidns-pid-tick`) let every `make`/`exec` automatically stop dead-owner builds from this PC after a reboot, WSL restart, or `SIGKILL`, without touching live or foreign builds. |
| **Mac disk** (`lib/disk.sh`) | Pre-build self-heal caps per-mirror `xcode-derived` under 25 GB free and auto-reclaims oldest rebuildable outputs below 15 GB free (DerivedData, DeviceSupport, shut-down sim symbol caches & XCTest attachments, mirror builds minus `*.xcarchive`, deleted worktree mirrors, leftover trash). Hard refusal below 8 GB free. `reclaim-disk --mirror` uses instant rename-to-trash before delete. `simbr doctor` repairs truncated `<1 KB` `.pcm` module caches. |
| **Mac RAM & simulators** (`lib/common.sh`) | TTL'd device claims (`~/.simbr/claims/` on the Mac, atomic writes) + 3-rule pre-build memory guard (same-platform only, unclaimed only, keep 1 warm device unless critical) + post-build leave-as-found simulator sweep (minus 1 survivor). |
| **Mac process table** (`lib/common.sh`) | Pre-build `kern.maxprocperuid` check reaps ppid-1 `socat` / `upload-symbols` leftovers at ≥ 80%. |
| **Mac LaunchAgent** (`mac-agent/`) | `simbr-agentd` binds `adb` to `127.0.0.1` only, resolves Android Studio and Homebrew SDK paths, and sleeps cleanly with `ThrottleInterval=30` if `adb` is absent instead of crash-looping `launchd`. |

## 6. Trust Model

LAN-only, 1:1. See [SECURITY.md](SECURITY.md) for the full threat model and
`agent-gate` hardening instructions, and [ROADMAP.md](ROADMAP.md) for planned
post-0.1 capabilities.
