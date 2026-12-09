# Roadmap

Simbr is at **v0.1.0** — tested in daily Windows/WSL2 + Apple Silicon Mac
workflows with automated host-side regression tests. This roadmap is indicative,
not a commitment.

## v0.1 (current) — reliable daily-driver foundation

- ✅ One warm SSH `ControlMaster`, injection-proof `exec-agent` (`runb64`,
  binary-clean pipe + PTY modes, true exit codes, `Ctrl-C` forwarding, SIGHUP
  escalation, automatic PATH / JDK / Android SDK detection).
- ✅ Selective, auto-paused Mutagen sync (per-worktree sessions, nested worktrees,
  flock holder tracking, crash pruning, publish freeze, halt recovery, GC, drift
  checks, migration).
- ✅ Built-in per-Mac build lock (`flock`), Mac disk guard + pre-build self-heal
  + `reclaim-disk [--mirror]`, truncated `.pcm` repair, process-table guard,
  owner-tagged orphan reaping, device ownership claims + 3-rule memory guard,
  and `simbr stop` clean teardown.
- ✅ `simbr make` with layered `.simbr.toml` config, worktree-aware
  `[reverse_pull]`, on-demand `simbr logs`, and `examples/GNUmakefile.example`.
- ✅ iOS Simulator window via **baguette** over a dedicated supervised tunnel
  with reused chromeless window; Android Emulator window via **scrcpy** 2.0+
  over localhost-only `adb`.
- ✅ Automated host-side regression test suite (`make test`, no Mac required).

## v0.2 / v1 — tighter IDE & workflow integration

- Hardening: extend `agent-gate` to allowlist Mutagen sync and streaming tunnels
  so full workflows run under forced-command SSH keys.
- Live log streaming + crash symbolication helpers.
- Lightweight `git`-metadata shim so Mac build scripts needing branch/SHA info
  do not require syncing `.git`.
- Reverse tunnels / hot-reload port forwarding for local dev servers.
- Packaging: Homebrew / Scoop / winget packages with signed release checksums.

## Later

- Off-LAN operation over a private encrypted overlay (1:1 preserved).
- Step-debugging: Android JDWP and iOS DAP bridged to local IDEs.

## Explicit non-goals

- Never bundle, download, or redistribute Apple software (bring-your-own-Mac;
  see [`LEGAL.md`](LEGAL.md)).
- Never provision or schedule multiple developers onto one Mac (1:1 only).
- Not a general remote-desktop tool — Simbr streams **per-app** simulator and
  emulator windows, not the Mac desktop.
