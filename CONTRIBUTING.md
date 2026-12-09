# Contributing to Simbr

Contributions are welcome — bug reports with tool versions, test additions,
documentation improvements, and fixes for mobile toolchain quirks.

## Ground rules

- **Bring-your-own-Mac.** Never add code that downloads, bundles, or redistributes
  Apple software, or that provisions multiple developers onto one Mac. See
  [`LEGAL.md`](LEGAL.md).
- **No hidden resource leaks.** Every background process, lock fd, temp file,
  simulator boot, or sync session must have a deterministic cleanup path and a
  regression test.
- **ext4 mandate.** Keep source trees on WSL2/Linux ext4, never `/mnt/c`.
- **Shared transport.** Reuse the existing SSH `ControlMaster` for commands/sync/adb,
  and keep persistent video streams isolated on their own cleanly-supervised tunnel.
- **Honesty over polish.** If a measurement or check is an approximation (e.g.
  software-side input RTT vs. camera-measured glass-to-glass latency), state that
  explicitly in code and docs.

## Dev loop

```bash
make lint          # bash -n + py_compile across every script and test
make test          # run the full host-side regression suite (no Mac needed)
make install       # symlink `simbr` onto ~/.local/bin
```

Please keep `make lint && make test` green in every PR. Add regression tests
under `tests/` using `tests/fake-mac/` stubs (and isolated Mutagen daemons for
sync tests) whenever adding or fixing operational behavior.

## Where to look

- Architecture & invariants: [`ARCHITECTURE.md`](ARCHITECTURE.md)
- Testing & hardware bring-up: [`TESTING.md`](TESTING.md)
- Parallel worktrees & profiles: [`PARALLEL-WORKSPACES.md`](PARALLEL-WORKSPACES.md)
- Roadmap: [`ROADMAP.md`](ROADMAP.md)
- Troubleshooting & tool-version notes: [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md)

When reporting a break, please include your OS/WSL, macOS, Xcode, `baguette`,
`mutagen`, `scrcpy`, and `adb` versions.
