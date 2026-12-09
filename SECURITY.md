# Security Policy

Simbr executes build/test commands on a paired Mac over SSH and ships a
bootstrap script. Treat it as security-sensitive and review this threat model
before using it outside a trusted LAN.

## Supported versions

| Version | Supported |
|---|---|
| `0.1.x` | Best-effort security fixes |
| `< 0.1.0` | Unsupported |

## Reporting a vulnerability

Please report suspected vulnerabilities **privately** — do not open a public issue.

- Preferred: GitHub **Security Advisories** ("Report a vulnerability") on this repo.
- Or email: `nick@beaconmeetup.com`

We aim to acknowledge reports within a few business days.

## Threat model

- **Designed for a trusted, isolated LAN, 1:1.** One developer, one dedicated Mac.
  Not for shared/multi-tenant Macs or hostile networks.
- **The paired SSH key is equivalent to a login on the Mac.** By default
  (plain-key mode) the key grants a normal shell. Treat it like any Mac credential:
  use a dedicated, non-admin service account, a passphrase-protected key, and
  `from="<cidr>"` to restrict source addresses.
- **Remote command execution is the feature.** `exec-agent` runs the toolchain
  commands the client sends. The `runb64` wire form is injection-proof by
  construction (base64-JSON argv, `shell=False`, no `sh -c`/`eval`).
  An experimental **`agent-gate`** forced-command wrapper is included in
  `mac-agent/agent-gate` for `exec`-only keys — note that it currently blocks
  raw SSH helper commands used by `make`, `sync`, `doctor`, `ios`, `logs`, and
  `reclaim-disk`, so do **not** attach it to your primary interactive Simbr key.
- **Untrusted repository `.simbr.toml` boundary.** Repo-committed `.simbr.toml`
  files can only configure an explicit allowlist of workspace/build/sync keys
  (`workspace.worktrees_dir`, `workspace.make_dir`, `sync.extra_ignores`,
  `disk.*`, `android.*`, `make.*`, `reverse_pull.*`). Auth/transport/execution
  keys (`mac.*`, `transport.*`, `shims.*`, `sync.migrate_guard`) are read **only**
  from your machine-local `~/.simbr/config.toml`, and every repo-relative path
  is validated against absolute paths, `..` traversal, symlinks, and shell
  metacharacters before `rm -rf` or `rsync`.
- **Mutagen sync copies your source tree to the Mac.** Any secrets inside your
  working tree (`.env`, local keys) are mirrored to the Mac unless excluded via
  `[sync] extra_ignores`. Keep secrets out of the synced tree or add them to your
  ignore list, and remember the Mac holds a copy of mirrored files.
- **Loopback-only daemons and tunnels.** The Mac agent runs `adb` bound to
  `127.0.0.1` only (never `-a` / `0.0.0.0`), and all SSH `-L` forwards bind
  explicitly to `127.0.0.1` so `GatewayPorts yes` cannot expose `adb` or
  `baguette` on the LAN.
- **Input allowlisting & path confinement.** Device IDs, run tokens, log
  patterns, and worktree names are strictly allowlisted (`[A-Za-z0-9._-]`,
  rejecting `.`/`..` and leading dots) before travelling over SSH or PowerShell,
  and `reclaim-disk` refuses any path outside canonical `$HOME`, any symlinked
  parent, or any path overlapping another configured profile.
- **Host-key trust** uses trust-on-first-use (`accept-new`); `simbr init`
  prints the Mac's host-key fingerprint so you can verify it out-of-band before the
  first connection (defeats a first-connection LAN MITM).

## Hardening checklist

- [ ] Dedicated, non-admin Mac service account.
- [ ] Passphrase-protected SSH key (+ `ssh-agent`), scoped with `from="<your-cidr>"` in `~/.ssh/authorized_keys`.
- [ ] Verify the Mac host-key fingerprint out-of-band at pairing time.
- [ ] Keep secrets out of the synced tree (or exclude them via `[sync] extra_ignores`).
- [ ] Don't expose the Mac's SSH or adb ports beyond the LAN.

## Installer trust

The bootstrap downloads Mutagen (if absent) from Mutagen's official GitHub
releases over TLS, pinned to a tested version and verified against hardcoded
SHA-256 checksums before extraction (disclosing Mutagen's SSPL prebuilt-binary
license first). Prefer cloning this repo and running `./install/get.sh` locally
over piping a remote script into a shell.
