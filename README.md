<p align="center">
  <img src="simbr-mark.svg" alt="simbr mark — a beaver felling a tree to bridge a gap" height="160">
  <br>
  <img src="simbr-wordmark.svg" alt="simbr wordmark — simulator bridge" height="120">
</p>

# Simbr

**Make a remote Mac feel local for Windows/WSL and Linux mobile developers.** *(simbr = "simulator bridge".)* Keep your git tree and editor on Windows/WSL2 or Linux; run `xcodebuild`, `swift`, `pod`, `fastlane`, or `make` targets transparently on your Mac on the same LAN; view iOS Simulators and Android Emulators as **native local windows**.

Simbr owns the **developer integration and Mac resource safety** — selective file sync, injection-proof command proxying, build serialization, disk/memory/orphan guards, and PATH shims. It deliberately wraps best-in-class streamers (**baguette** for iOS Simulator, **scrcpy** for Android Emulator) instead of reinventing video streaming.

> **Bring your own Mac.** Simbr ships **no Apple software** and is designed strictly **1:1** (one developer, one dedicated Mac on a trusted LAN). See [LEGAL.md](LEGAL.md) and [SECURITY.md](SECURITY.md).

---

## Architecture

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

- **One warm SSH ControlMaster** multiplexes command execution, Mutagen file sync, and the Android `adb`/scrcpy tunnel.
- **Dedicated supervised stream tunnel** carries `baguette`'s live iOS Simulator web UI independently so idle ControlMaster timeouts never kill your simulator window.
- **Selective, auto-paused sync** keeps Mutagen idle CPU at zero when no Mac command is running, with per-worktree sessions for git worktrees.
- **Built-in leak & resource guards** protect your Mac from simulator RAM pile-ups (OOM exit 255), full disks (including shut-down simulator caches & truncated `.pcm` module caches), leaked process tables, orphaned builds after a PC reboot, and concurrent build collisions.

---

## Requirements

**Mac (your own Apple hardware):**
- macOS with Remote Login (SSH) enabled
- Xcode (with license accepted: `sudo xcodebuild -license accept`)
- **`baguette`** for the iOS Simulator stream + iOS 26+ input: `brew install tddworks/tap/baguette` (Apple Silicon + Xcode 26)
- Optional: **`idb`** (`brew tap facebook/fb && brew install idb-companion && pipx install fb-idb`) for accessibility readback or iOS ≤ 18 input
- Optional (for Android): Android SDK / `adb` (`brew install android-platform-tools` or Android Studio) + JDK

**Windows (WSL2) or Linux:**
- Project tree on **WSL2 ext4** (`~/projects/...`), **never** under `/mnt/c` (`simbr doctor` hard-fails on `/mnt/`)
- `python3`, `ssh`, `rsync`, `flock` (util-linux, standard on Linux/WSL)
- **`mutagen`** (automatically installed into `~/.local/bin` by `simbr setup` if absent)
- Optional (for Android): **`scrcpy` 2.0+** (install from [Genymobile/scrcpy releases](https://github.com/Genymobile/scrcpy/releases) — many Linux distro apt packages ship 1.x which breaks on Android 12+)
- On native Windows, `install/install-windows.ps1` installs WSL2 + `scrcpy` + `mutagen` + `python3` via `winget`, then hands off to WSL2.

---

## Quickstart

```bash
# 1. Clone Simbr onto WSL2 ext4 (never /mnt/c) and link `simbr` onto PATH:
git clone https://github.com/Beacon-Meetup-Inc/simbr.git ~/simbr
cd ~/simbr && ./install/get.sh

# 2. One-shot pairing & setup (installs Mutagen if missing, generates an ED25519
#    keypair, authorizes it on the Mac, installs the Mac agent + baguette, starts
#    selective sync, and runs `simbr doctor`):
simbr setup --host studio.local --user <mac-user> --local-root ~/projects/myapp
#   …or run `simbr setup` interactively and answer the prompts.

# 3. Verify both ends:
simbr doctor

# 4. Build, run, and view simulators from Windows/WSL:
cd ~/projects/myapp
simbr exec xcodebuild -version          # transparent remote command
simbr make build-ios                    # sync -> build on Mac -> pull configured codegen
simbr ios                               # open the iOS Simulator window (reused chromeless app)
simbr android                           # open the Android Emulator window (scrcpy)
simbr logs latest                       # read the newest Mac-side build log
```

### Optional: transparent `xcodebuild` / `pod` shims and plain `make` routing

- **PATH shims:** Run `simbr shims install` and add `~/.simbr/shims` to the front of your `PATH` so typing `xcodebuild`, `xcrun`, `swift`, `pod`, or `fastlane` transparently executes on the Mac with path translation, sync flush, true exit codes, and `Ctrl-C` forwarding.
- **Plain `make` routing:** Copy [`examples/GNUmakefile.example`](examples/GNUmakefile.example) next to your project's `Makefile` so plain `make build-ios` routes through `simbr make` automatically on WSL/Linux while remaining a native passthrough on macOS (or with `MB_LOCAL=1`).
- **Team-shared project config (`.simbr.toml`):** Commit a [`.simbr.toml`](config/project.simbr.example.toml) at your repository root to share project-specific sync ignores, `[reverse_pull]` codegen mappings, `worktrees_dir`, and `[disk]` build directories across your team while keeping machine-local host/key details private in each developer's `~/.simbr/config.toml`.

---

## Key Features & Resource Safety

### Selective, auto-paused file sync (`simbr sync`)

One-way Mutagen sync (local → Mac) mirrors your repository without burning background CPU:

- **One session per tree:** The main checkout (`mb-<name>`) ignores `/<worktrees_dir>` (default `/.worktrees`, configurable via `workspace.worktrees_dir`). Running a command inside `<worktrees_dir>/<wt>` (including nested worktrees) automatically creates and uses its own session (`mb-<name>--<wt>`).
- **Resumed on use, paused when idle:** Commands (`exec`, `make`, `sync flush`) acquire a flock-backed holder count, resume the session, flush, and pause it again once the last user exits. Crashed (`SIGKILL`ed) holders are detected via PID + `/proc` start time and pruned automatically. Set `MB_SYNC_KEEP_ACTIVE=1` to opt out of pausing.
- **Publish/archive freeze:** Long archive/publish targets automatically freeze the mirror so the one-way watcher cannot delete transient files written into tracked paths on the Mac.
- **Halt recovery & GC:** If a worktree directory is deleted and recreated under a running session (`HaltedOnRootDeletion`), Simbr leaves the halted session visible to `simbr doctor` and auto-recreates it on the next command. `simbr sync gc` (also run automatically on every `simbr make`) terminates sessions for deleted worktrees and pauses idle leftovers.
- **Drift detection:** `simbr doctor` and `simbr sync drift` flag sessions whose ignore patterns predate your current built-in + `.simbr.toml` ignores; apply updates with `simbr sync migrate` (root) or `simbr sync restart` (worktree).
- **On-demand `ssh` sync:** `simbr ssh` does not sync by default; pass `simbr ssh --sync <cmd>` (or `MB_SSH_SYNC=1`) when your remote command reads synced source. `simbr sync where` prints the Mac path mirroring your current checkout.

### Built-in Mac build lock

Running two heavy builds concurrently on the same Mac causes OOM kills, DerivedData corruption, and simulator contention. Simbr includes a kernel-enforced (`flock`) per-Mac build lock shared across every terminal, worktree, and `~/.simbr-*` profile targeting the same `host:port`:

- Re-entrant across nested `simbr make` invocations (`MB_BUILD_LOCK_HELD`).
- Read-only / log targets (`help`, `logs-*`) are lock-free.
- Lock file descriptors are closed on every background daemon spawn (`ssh -fN`, `mutagen`, baguette tunnel, `scrcpy`) so daemons never hold the lock.
- Opt out with `MB_NO_BUILD_LOCK=1` if an external coordinator already serializes Mac builds.

### Memory reclamation & device claims (`simbr claims`, `simbr cleanup`)

Booted iOS Simulators pin several GB of RAM and ~150–200 daemons; left running across builds, they push a Mac into swap until heavy links die with an opaque **exit 255**. Simbr prevents this with three strict rules:

1. **Same-platform only:** An Android build never shuts down an iOS Simulator, an iOS build never kills an Android Emulator, and platform-neutral builds touch no devices.
2. **Unclaimed only:** Interactive commands (`simbr ios`, `simbr android`, `make run-*`, `relaunch-*`) automatically write a TTL'd claim (`~/.simbr/claims/` on the Mac, default 2h via `MB_CLAIM_TTL_SEC`). Reclamation never touches claimed devices.
3. **Duplicates only:** Automatic reclamation leaves one warm device booted so your next rebuild avoids a 30–60s cold boot. It only takes the last unclaimed device under critical memory pressure (`MB_MEM_CRIT_FREE_MB=400` or `MB_MEM_CRIT_SWAP_PCT=95`).

```bash
simbr claims                            # see active claims and ages
simbr claim ios <udid>                  # protect a simulator driven outside Simbr
simbr claim ios <udid> --refresh 600    # keep claim alive for a long external suite
simbr release                           # drop all claims owned by this workspace
simbr cleanup [--ios|--android|--all] [--force]
```

### Disk space guard, pre-build self-heal & `reclaim-disk`

Every `simbr make` protects the Mac from running out of disk mid-build:

- **Pre-build self-heal (`reclaim-disk --auto`):** Below `MB_DISK_WARN_GB` (25 GB) free, caps per-mirror `xcode-derived` folders to the `MB_DERIVED_KEEP` (4) most recently built mirrors; below `MB_DISK_AUTORECLAIM_GB` (15 GB) free, deletes rebuildable outputs oldest-first until `MB_DISK_AUTORECLAIM_TARGET_GB` (30 GB) is free — never touching the currently building mirror, booted simulators, or iOS release archives (`*.xcarchive`).
- **Hard disk guard:** Warns below 25 GB free and refuses to start builds below `MB_DISK_MIN_GB` (8 GB) free (delete-only `clean*` targets still run).
- **Truncated `.pcm` repair:** `simbr doctor` detects and removes `ModuleCache.noindex` directories containing truncated `<1 KB` `.pcm` files left behind by disk-full events.
- **Full & per-worktree reclaim:**
  ```bash
  simbr reclaim-disk [--dry-run]                       # Xcode DerivedData, DeviceSupport, shut-down sim
                                                       # symbol caches & XCTest attachments, mirror builds,
                                                       # deleted worktree mirrors, leftover trash
  simbr reclaim-disk --auto [--dry-run]                # preview/run pre-build self-heal
  simbr reclaim-disk --mirror <worktree> [--over-gb N] # clear ONE worktree mirror atomically via rename-to-trash
  ```

### Orphaned Mac build reaping (`simbr orphans`)

If your PC reboots, WSL restarts, or a client is `SIGKILL`ed mid-build, the Mac can keep running `xcodebuild` or Gradle. Every Simbr run token embeds its owner identity (`client-boot-pidns-pid-tick`), using monotonic kernel start ticks so wall-clock steps never cause false positives:

- Every `simbr make` and `simbr exec` automatically stops (`SIGINT` → `SIGTERM` → `SIGKILL`) only **this machine's** confirmed dead-owner Mac builds before starting.
- Live builds, other machines' builds, other PID namespaces, and unreadable identities are never stopped automatically.
- `simbr orphans [--stop [<token> [--force]]]` inspects or manually stops runs.
- CI / automation callers can set `SIMBR_INTERFERENCE_FILE=<path>` to enable quiet-Mac waiting (`MB_QUIET_WAIT_S=300`) and record environmental interruptions (dropped SSH, busy Mac, sync timeout) so infrastructure failures are never misattributed to code.

### Clean shutdown (`simbr stop`)

Run `simbr stop` when you finish a session to cleanly tear down local background state: stops the supervised baguette stream tunnel, pauses idle sync sessions, releases this workspace's device claims, and closes the SSH ControlMaster.

---

## Command Reference

| Command | Description |
|---|---|
| `simbr setup` | Guided first-time bring-up (Mutagen, keypair, Mac agent, baguette, sync, doctor) |
| `simbr init` | Create config, ED25519 keypair, and `~/.simbr/ssh_config` `Include` |
| `simbr doctor` | Full preflight (ext4, SSH, `flock`, Mac toolchain, process count, disk + `.pcm` repair, sync health & drift) |
| `simbr upgrade-agent` | Push/refresh the Mac-side agent (`~/.simbr-agent`) over SSH |
| `simbr shims install\|uninstall` | Generate PATH wrappers for remote Mac tools (`xcodebuild`, `pod`, …) |
| `simbr exec <tool> [args…]` | Run one Mac command with path translation, sync flush, true exit code, and Ctrl-C forwarding |
| `simbr make <target> [VAR=val]` | Run a Makefile target on the Mac with full guards, log path rewriting, streaming, and reverse-pull |
| `simbr logs [latest\|<name>]` | List or stream Mac-side `.build-logs/*.log` files on demand |
| `simbr pull <path>…` | Pull named files or directories (trailing `/`) from the active checkout's Mac copy |
| `simbr sync <subcommand>` | `start`, `flush`, `status`, `stop`, `restart`, `drift`, `pause`, `resume`, `gc`, `migrate`, `where` |
| `simbr ios [options]` | Open baguette's iOS Simulator UI (`--udid`, `--app`, `--browser`, `--print`, `--port`, `--list`, `--stop`) |
| `simbr android [options]` | Open scrcpy Android Emulator window (`--serial`, `--list`) |
| `simbr cleanup [options]` | Claim-aware Mac memory sweep (`--ios`, `--android`, `--all`, `--force`) |
| `simbr reclaim-disk [options]` | Reclaim rebuildable Mac disk (`--dry-run`, `--auto`, `--mirror <wt> [--over-gb N]`) |
| `simbr orphans [options]` | List or stop orphaned Mac builds (`--stop [<token> [--force]]`) |
| `simbr claims\|claim\|release` | Inspect, take (`--refresh SECS`), or drop Mac device claims |
| `simbr ssh [--sync] [args…]` | Raw SSH over the warm master (opt-in `--sync` flushes best-effort first) |
| `simbr status` / `simbr stop` | Show active transport/tunnel/lock/sync state, or cleanly stop all local background state |
| `simbr bench android` | Measure software-side `adb` input round-trip latency |

---

## Parallel Workspaces & Worktrees

- **Git worktrees in one repo:** Handled automatically by selective sync under `workspace.worktrees_dir` (default `.worktrees`).
- **Multiple repos or clones on one Mac:** Create additional profiles in `~/.simbr-<name>/config.toml` sharing the same SSH key and Mac `adb_port`. Simbr automatically selects the right profile based on `$PWD` in every shell. See [PARALLEL-WORKSPACES.md](PARALLEL-WORKSPACES.md).

---

## Repository Layout

| Path | Role |
|---|---|
| `bin/simbr` | Windows/WSL/Linux CLI |
| `lib/` | `common.sh`, `cfg.py`, `lock.sh`, `ssh.sh`, `sync.sh`, `doctor.sh`, `disk.sh`, `orphans.sh`, `shims.sh` |
| `mac-agent/` | `exec-agent`, `mb-input`, `agent-gate`, `com.simbr.agentd.plist`, `install-mac-agent.sh` |
| `clients/` | `android_window.sh` (standalone scrcpy reference) |
| `config/` | `simbr.example.toml` (user config), `project.simbr.example.toml` (repo-level `.simbr.toml`) |
| `examples/` | `GNUmakefile.example` (transparent `make` routing wrapper) |
| `install/` | `get.sh` (WSL/Linux), `install-windows.ps1` (Windows host prerequisites) |
| `tests/` | Host-side regression test suite (`make test`, no Mac required) + `fake-mac/` stubs |
| `bench/` | Software-side input latency benchmark |

---

## Documentation

- [ARCHITECTURE.md](ARCHITECTURE.md) — system design, wire protocol, sync lifecycle, and safety invariants
- [TESTING.md](TESTING.md) — running the automated test suite (`make test`) and hardware bring-up verification
- [PARALLEL-WORKSPACES.md](PARALLEL-WORKSPACES.md) — git worktrees and multi-checkout profiles on one Mac
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — known tool quirks, WSL2/Android/Xcode tips, and isolation commands
- [SECURITY.md](SECURITY.md) — threat model, SSH `agent-gate` hardening, and secret hygiene
- [LEGAL.md](LEGAL.md) & [DEPENDENCIES.md](DEPENDENCIES.md) — bring-your-own-Mac posture and runtime tool licenses
- [CONTRIBUTING.md](CONTRIBUTING.md), [ROADMAP.md](ROADMAP.md), [CHANGELOG.md](CHANGELOG.md)

---

## License

[Apache-2.0](LICENSE) © 2026 Beacon Meetup, Inc. Bring-your-own-Mac; see [LEGAL.md](LEGAL.md), [NOTICE](NOTICE), and [DEPENDENCIES.md](DEPENDENCIES.md).
