# Changelog

All notable changes to Simbr are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project aims to
follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] — 2026-12-08

First public release — hardened from daily Windows/WSL2 + Apple Silicon Mac use,
with built-in resource and leak protections and an automated host-side regression
test suite.

### Added
- **Selective, auto-paused Mutagen sync (`simbr sync`):** One session per tree
  (root + automatic per-worktree sessions under `workspace.worktrees_dir`,
  supporting nested worktrees), flock-backed holder tracking with PID start-time
  pruning, automatic pause when idle, publish/archive freeze, `HaltedOnRootDeletion`
  recovery, `sync gc`, `sync drift`, `sync migrate`, `sync restart`, `sync pause`,
  `sync resume`, and `sync where`.
- **Built-in per-Mac build lock (`lib/lock.sh`):** Kernel-enforced `flock`
  serializing concurrent `make`, `reclaim-disk`, and `sync migrate` calls per
  target `host:port` across terminals and profiles, with re-entrancy, lock-free
  goals, fd non-inheritance, and `MB_NO_BUILD_LOCK=1` opt-out.
- **Mac disk guard, pre-build self-heal & `simbr reclaim-disk`:** Warn (<25 GB)
  and refuse (<8 GB) preflight, delete-only goal exemption, pre-build derived-data
  cap and oldest-first auto-reclaim (`--auto`), shut-down simulator symbol cache
  and XCTest attachment cleanup (double-checked against `simctl`), `*.xcarchive`
  preservation, atomic rename-to-trash per-worktree cleanup (`--mirror [--over-gb]`),
  and automatic truncated `.pcm` module-cache repair in `simbr doctor`.
- **Device ownership claims & 3-rule memory reclamation:** `simbr claims`,
  `simbr claim [ios|android] [<id>...] [--refresh SECS]`, `simbr release`, and
  scoped claim-aware `simbr cleanup [--ios|--android|--all] [--force]`, plus
  same-platform/unclaimed/duplicate-only pre-build memory pressure guard and
  post-build leave-as-found simulator sweep.
- **Orphaned Mac build reaping (`simbr orphans`):** Owner-tagged `o2` run tokens
  (client, boot ID, PID namespace, PID, monotonic start tick) automatically reap
  dead-owner Mac builds after reboots, WSL restarts, or `SIGKILL`, plus optional
  strict/CI interference reporting (`SIMBR_INTERFERENCE_FILE`).
- **Mac process-table guard:** Pre-build and `doctor` checks against
  `kern.maxprocperuid`, auto-reaping ppid-1 `socat` / `upload-symbols` leftovers.
- **Dedicated supervised `baguette` stream tunnel & window reuse:** Independent
  auto-reconnecting SSH port forward (immune to ControlMaster timeouts) with
  clean child-PID teardown, reused chromeless Edge/Chrome app window, and
  `MB_NO_WINDOW=1` opt-out.
- **On-demand Mac build logs (`simbr logs`):** List or stream `.build-logs/*.log`
  files from the Mac with automatic path rewriting in `simbr make` output.
- **Layered project config (`.simbr.toml`) & CWD profile auto-select:** Commit
  shared `[sync] extra_ignores`, `[reverse_pull]`, `[disk]`, `[make]`, `[android]`,
  and `workspace.worktrees_dir` in `<repo>/.simbr.toml`; auto-select among
  `~/.simbr` and `~/.simbr-*` profiles from `$PWD`.
- **Clean shutdown (`simbr stop`):** Tears down local stream tunnel, pauses idle
  sync sessions, releases workspace claims, and closes the SSH ControlMaster.
- **Worktree-aware `simbr pull`**, opt-in **`simbr ssh --sync`**, and
  **`examples/GNUmakefile.example`**.
- **Automated regression test suite (`make test`):** 9 suites with `tests/fake-mac/`
  stubs covering sync, disk, memory/claims, orphans, build lock, and agent leak
  prevention without requiring a Mac.

### Fixed
- `exec-agent`: auto-detect `JAVA_HOME` and add `$ANDROID_HOME/platform-tools` to
  `PATH`; stop writing unused exit-code files in PTY mode; automatically prune
  stale `exit/` markers (>24h) and dead `run/` markers; escalate `SIGINT ->
  SIGTERM -> SIGKILL` on `SIGHUP`/`SIGTERM` disconnects.
- `simbr-agentd` LaunchAgent: resolve `adb` from Android Studio SDK as well as
  Homebrew and idle cleanly with `ThrottleInterval=30` when `adb` is absent.
- `simbr android`: use `--tunnel-host=127.0.0.1`, gate `--no-audio` on scrcpy ≥ 2,
  and warn in `simbr doctor` on stale scrcpy 1.x packages.
- `simbr doctor`: detect halted or disconnected active Mutagen sessions and warn
  when `$PWD` is a different git checkout from the active profile's `local_root`.
- `mb-input`: add persistent low-latency `serve` channel and `simctl` awareness.
- `simbr init` / `setup`: set `mac_workspace` from the provided `--user`, support
  `--mac-workspace` and non-default `MB_PROFILE`, preserve `0600` permissions on
  `~/.ssh/config` under `umask 0002`, and honor flags on re-run.
- `simbr ios`: fix `pgrep -f "[b]aguette serve"` self-match bug, bind all SSH
  port forwards explicitly to `127.0.0.1`, and release build/sync locks before
  launching local viewer windows.
- `simbr doctor` / `reclaim-disk`: eliminate unquoted word splitting on paths
  with spaces, scope `reclaim-disk --mirror` trash deletion to its own run dir,
  and exclude global `iOS DeviceSupport` from automatic pre-build self-heal.

### Security
- Enforce a strict key allowlist and relative-path validator on repo-committed
  `.simbr.toml` files (`mac.*`, `transport.*`, `shims.*`, and `sync.migrate_guard`
  are read only from `~/.simbr/config.toml`; `..` / absolute paths rejected).
- Eliminate SSH and PowerShell command-injection paths in `simbr logs`,
  `simbr ios`, `lib/orphans.sh`, and remote claim/cleanup env forwarding.
- Pin Mutagen auto-install (`v0.18.1`) with verified SHA-256 digests and explicit
  SSPL binary-license disclosure before download.
- Clarify `agent-gate` experimental `exec`-only scope and reject `.`/`..`/dot
  tokens across `agent-gate`, `exec-agent`, and `mb_safe_ids`.

## [0.0.1-poc] — 2026-06-07

Initial proof-of-concept.

- Basic `simbr` CLI (`setup`, `init`, `doctor`, `exec`, `make`, `sync`, `shims`,
  `ios`, `android`, `bench`), `exec-agent`, `mb-input`, optional `agent-gate`,
  and initial architecture/legal/security docs.

[Unreleased]: https://github.com/Beacon-Meetup-Inc/simbr/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/Beacon-Meetup-Inc/simbr/releases/tag/v0.1.0
