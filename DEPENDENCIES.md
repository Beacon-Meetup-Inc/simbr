# Dependencies & Licenses

Simbr is licensed under **Apache-2.0** (see [`LICENSE`](LICENSE),
[`NOTICE`](NOTICE)).

**Simbr bundles and redistributes no third-party software and no Apple
software.** Everything below is **invoked as a separate, user-installed tool** (or
fetched at your request from the tool's own official release). Invoking a
separately-installed program over a process boundary does not make Simbr a
derivative work of it. See [`LEGAL.md`](LEGAL.md) for the Apple-SLA /
bring-your-own-Mac posture.

## Runtime tools (user-installed)

| Tool | Role | Upstream license | How Simbr uses it |
|---|---|---|---|
| **baguette** (`tddworks/baguette`) | iOS Simulator streaming + iOS 26+ input (default iOS path) | Apache-2.0 (links local Apple Simulator frameworks on your Mac; Apple Silicon + Xcode 26). | Launched on the Mac (`baguette serve` / `input`); its web UI is opened locally over a dedicated SSH tunnel. |
| **scrcpy** (Genymobile) | Android Emulator window (v2.0+ recommended) | Apache-2.0 | Launched locally on Windows/WSL/Linux against the SSH-forwarded Mac `adb` server. |
| **Mutagen** (mutagen-io) | Selective one-way file sync | **MIT (source).** Official **binaries v0.17+ are SSPL.** | `simbr setup` discloses the SSPL binary license and downloads a pinned, SHA-256-verified official release from Mutagen's GitHub releases at your request; Simbr does not redistribute it. |
| **idb** / `idb_companion` (facebook) | Optional: accessibility readback & iOS ≤ 18 input | MIT | Invoked over SSH on the Mac by `mb-input` when installed. |
| **adb** (Android platform-tools) | Android device bridge (optional; Android only) | Apache-2.0 | Server runs on the Mac bound to `127.0.0.1` only. |
| **Xcode / iOS SDK / Simulator** (Apple) | Build & simulate | Apple SLA — **bring-your-own**, never shipped | Installed by you on your own Mac. |
| **OpenSSH**, **rsync**, **git**, **flock**, **python3** | Transport, reverse-pull, locks, glue | BSD / GPL-2.0+ / GPL-2.0+ / Public Domain / PSF | Standard system tools, invoked as subprocesses. |

## Notes

- License labels above are recorded in good faith from upstream repositories;
  verify upstream licenses directly as versions evolve.
- Because nothing third-party is bundled, Simbr has **no NOTICE-propagation
  obligation** from these dependencies; [`NOTICE`](NOTICE) covers only Simbr's
  own copyright.
