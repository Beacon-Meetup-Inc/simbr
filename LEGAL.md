# Legal & Licensing

> This document describes Simbr's design posture and licensing; it is not legal
> advice. Each user and organization is responsible for ensuring their own use
> complies with Apple's macOS SLA and Xcode/SDK Agreements. Simbr is a
> **bring-your-own-Mac** orchestration layer and ships **no Apple software**.

## Compliance posture

| Apple constraint (macOS SLA / Xcode & SDK Agreement) | How Simbr is designed |
|---|---|
| Remote access / service-bureau / time-sharing restrictions | Simbr is built for a single developer driving their own dedicated Mac on a local network — running build/test commands (`exec-agent` / `make` / SSH) and viewing simulator output (`baguette` / `scrcpy`). It includes no multi-user desktop sharing or service-bureau features. |
| Apple SDKs must **not run on / be redistributed to** non-Apple hardware | Simbr installs and ships **zero** Xcode, iOS SDK, Simulator, or Apple binaries. You install Xcode on your **own Mac**. |
| Shared / multi-tenant Macs | **1:1 only** — one developer per dedicated Mac. No pool-provisioning or multi-tenant scheduling code exists. |
| Xcode license acceptance is the developer's own act | `simbr doctor` checks `xcodebuild -license status` read-only and **instructs** you to accept it yourself — it never bypasses or automates acceptance. |
| No implication of Apple endorsement | Neutral language only; Simbr is not affiliated with or endorsed by Apple. |

## What Simbr will never do

- Bundle, download, modify, or redistribute Xcode, the iOS SDK, the Simulator, or
  any Apple binary or provisioning profile.
- Patch or tamper with the Simulator.
- Provision or schedule multiple developers onto one Mac.
- Move your Apple signing keys off the Mac (they stay in the Mac keychain).

## License

Simbr is licensed under **Apache-2.0** ([`LICENSE`](LICENSE)).

All external tools are **invoked as separate, user-installed programs over a
process boundary; none are bundled or redistributed**:

- **baguette** (`tddworks/baguette`): **Apache-2.0** (Apple-Silicon iOS Simulator streamer; optional Homebrew install on your Mac).
- **scrcpy** (`Genymobile/scrcpy`): **Apache-2.0** (Android emulator mirror).
- **idb** (`facebook/idb`): **MIT** (optional accessibility / iOS ≤ 18 input).
- **Mutagen** (`mutagen-io/mutagen`): **MIT** source; official prebuilt **v0.17+ binaries are SSPL**. `simbr setup` discloses the SSPL license before downloading a pinned release verified by SHA-256 checksum (or you can install Mutagen yourself / build from MIT source).

See [DEPENDENCIES.md](DEPENDENCIES.md) for the full dependency table.
