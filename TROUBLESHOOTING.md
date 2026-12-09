# Troubleshooting & Operational Notes

Simbr bridges two operating systems and wraps fast-moving mobile toolchains
(`Xcode`, `baguette`, `scrcpy`, `adb`, `Mutagen`). This guide documents the
real-world failure modes observed in day-to-day use and how to isolate or fix
them.

## Isolate a failing layer first

Run the raw command over `simbr ssh` to see whether a failure is in the **Mac
toolchain** or in **Simbr's wiring** (see [TESTING.md](TESTING.md) §3):

```bash
simbr doctor
simbr status
simbr ssh 'xcodebuild -version'
simbr ssh 'export PATH=/opt/homebrew/bin:$PATH; baguette list'
simbr ssh 'adb devices'
```

## Common issues & fixes

### Non-interactive SSH misses Homebrew, JDK, or Android SDK
`ssh mac <cmd>` runs a non-interactive shell that does not source `~/.zshrc`.
`exec-agent` automatically prepends `/opt/homebrew/bin`, `/usr/local/bin`,
`~/.local/bin`, and auto-detects `ANDROID_HOME` (+ `platform-tools`) and
`JAVA_HOME` (Homebrew OpenJDK, Android Studio JBR, `/usr/libexec/java_home`).
For raw `simbr ssh` commands that bypass `exec-agent`, add your tool paths to
`~/.zshenv` on the Mac if needed.

### Build fails with exit 255 on the Mac
Exit 255 has two distinct resource causes — check which one before blaming code:
1. **Memory / simulator pressure (OOM):** Build logs stop abruptly mid-link with
   no compiler error block. Check `simbr claims` and run `simbr cleanup` (or
   `simbr cleanup --all`). For smaller-RAM Macs (16 GB), relax thresholds via
   `MB_MEM_MIN_FREE_MB` / `MB_MEM_MAX_SWAP_PCT`. Also make sure build-only
   Xcode targets pass `-destination 'generic/platform=iOS Simulator'` so builds
   don't boot a simulator unnecessarily.
2. **Process-table exhaustion (`Resource temporarily unavailable`):** The Mac
   hit `kern.maxprocperuid` (e.g. runaway `socat ...,fork` relays). Check
   `simbr doctor` ("Process pressure") and recover with
   `simbr ssh 'killall -9 socat upload-symbols'`.

### Xcode fails with `pcm is not a valid module file: file too small`
A prior disk-full event left a truncated `.pcm` file in `ModuleCache.noindex`,
which Xcode never repairs automatically. Run `simbr doctor` (it detects and
removes affected `ModuleCache.noindex` directories automatically when idle) or
`simbr reclaim-disk`.

### Mac disk fills up across worktrees or simulator runs
Run `simbr reclaim-disk --dry-run` to inspect rebuildable space (Xcode
DerivedData, iOS DeviceSupport, **shut-down simulators' `coresymbolicationd`
symbol caches and XCTest `Attachments`**, mirror build folders, and mirrors of
deleted worktrees), then `simbr reclaim-disk` to free it. To clear one worktree
mirror while other builds run, use `simbr reclaim-disk --mirror <worktree>`.
iOS release archives (`*.xcarchive`) are always preserved.

### `scrcpy` opens no window or fails with `SurfaceControl` / `Demuxer error`
- **Ubuntu/Debian `apt` ships scrcpy 1.x**, which fails on Android 12+ due to
  Android private-API changes. Install **scrcpy 2.0+** from
  [Genymobile/scrcpy releases](https://github.com/Genymobile/scrcpy/releases).
- On WSL2 (no ALSA audio device), scrcpy 2.0+ requires `--no-audio`, which
  `simbr android` passes automatically when scrcpy ≥ 2 is detected.
- If `simbr make run-android` opened no window, inspect
  `${TMPDIR:-/tmp}/simbr-scrcpy.log`.

### WSL2 mirrored-mode `adb` port 5037 collision (when running Android locally)
If you run Android locally in WSL2 against a Windows-hosted emulator over
mirrored loopback (`ADB_SERVER_SOCKET=tcp:127.0.0.1:5037`), make sure Windows'
`adb.exe start-server` claims port 5037 before Linux `adb` does, and keep
Windows and WSL `platform-tools` on the **exact same `adb` version**. If a
Linux `adb` server squatted on 5037, run `adb kill-server` inside WSL and start
Windows' `adb.exe start-server`.

### Mutagen sync shows `HaltedOnRootDeletion` or drift
- **Worktree session halted** (after deleting and re-creating a worktree): the
  next `simbr` command in that worktree automatically recreates the session, or
  run `simbr sync restart`.
- **Root session halted:** run `mutagen sync terminate mb-<name>` and let the
  next `simbr` command recreate it.
- **Ignore drift after editing `.simbr.toml` or upgrading Simbr:** run
  `simbr sync drift`, then `simbr sync migrate` (root) or `simbr sync restart`
  (worktree).

### SwiftPM re-clones packages on every build (`safe.bareRepository=explicit`)
Some hardened git environments inject `GIT_CONFIG_KEY_n=safe.bareRepository` /
`explicit`, which causes `xcodebuild` / SwiftPM to reject its own bare-repo
cache mirrors under `~/Library/Caches/org.swift.swiftpm` and re-fetch every
package over the network. Pin `-clonedSourcePackagesDirPath` outside your
derived-data dir and ensure `safe.bareRepository=all` for `xcodebuild`.

### `simbr ssh` inside a `while read` loop only runs once
Like standard `ssh`, `simbr ssh` reads stdin so piped commands (`tar`, etc.)
work. Inside a `while IFS= read -r ...; do ...; done` loop, redirect stdin per
call: `simbr ssh "..." < /dev/null`.

### `baguette` requirements & flag style
- `baguette` links Apple Simulator frameworks and requires **Apple Silicon +
  Xcode 26**. On Intel Macs or older Xcode, the Android window (`scrcpy`) and
  command proxy still work.
- `baguette` uses kebab-case CLI flags (`--start-x`, `--start-y`, `--end-x`,
  `--end-y`, `--code <W3C key>`). Confirm with `baguette <verb> --help`.
- `fb-idb` (optional) breaks on some very new Python releases; pin it with e.g.
  `pipx install --python /opt/homebrew/bin/python3.11 fb-idb`.

### SSH auth-burst throttling
Some LAN routers/firewalls throttle rapid SSH auth bursts (such as looping
`ssh-copy-id`). Pair once and reuse the warm `ControlMaster`.

### WSL2 ext4 mandate
Always keep your repository on WSL2 **ext4** (`~/projects/...`), never `/mnt/c`
— inotify does not fire on `/mnt/c` (sync degrades to slow polling) and git is
5–25× slower. `simbr doctor` hard-fails if `workspace.local_root` is under `/mnt/`.
