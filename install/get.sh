#!/usr/bin/env bash
# Simbr — Windows/WSL/Linux bootstrap. Run from the repo root:
#     ./install/get.sh
# Links `simbr` onto ~/.local/bin, checks prerequisites, and points you at
# `simbr setup`. Installs NO Apple software (bring-your-own-Mac; see LEGAL.md).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
say() { printf '\033[0;36m[simbr]\033[0m %s\n' "$*"; }

# 0) WSL2 ext4 sanity (the single highest-leverage precondition).
case "$ROOT" in
  /mnt/*) echo "WARNING: repo is on /mnt ($ROOT). Put your PROJECT tree on WSL2 ext4 (~/projects)."
          echo "         git + Mutagen are 5-25x slower on /mnt and inotify won't fire.";;
esac

# 1) Put `simbr` on PATH first so the CLI works immediately.
mkdir -p "$HOME/.local/bin"
ln -sf "$ROOT/bin/simbr" "$HOME/.local/bin/simbr"
chmod +x "$ROOT/bin/simbr"
say "linked simbr -> ~/.local/bin/simbr"
case ":$PATH:" in *":$HOME/.local/bin:"*) : ;; *)
  echo 'add ~/.local/bin to PATH:  echo '\''export PATH="$HOME/.local/bin:$PATH"'\'' >> ~/.bashrc' ;;
esac

# 2) python3 is required by the CLI (TOML parsing + injection-proof wire form).
command -v python3 >/dev/null || { echo "install python3 first (sudo apt install python3)"; exit 1; }

command -v mutagen >/dev/null || say "NOTE: Mutagen not found yet — \`simbr setup\` can install it automatically, or see https://mutagen.io"
command -v rsync   >/dev/null || say "NOTE: install rsync for reverse-pull of Mac-generated files -> sudo apt install rsync"
command -v scrcpy  >/dev/null || say "NOTE: install scrcpy 2.0+ for the Android window -> https://github.com/Genymobile/scrcpy/releases"

cat <<EOF

Next — ONE command does the rest (installs Mutagen if missing, pairs the Mac,
installs the Mac agent + baguette, starts selective file sync, runs preflight):

    simbr setup --host <mac-ip-or-hostname> --user <you> --local-root "\$PWD"
    # …or just 'simbr setup' and answer the prompts.

Then verify and build from here — commands run on the Mac:

    simbr doctor                      # preflight (ext4, SSH, Mac toolchain, disk, sync)
    simbr exec xcodebuild -version    # verify remote Apple toolchain
    simbr make build-ios              # run a Makefile target on the Mac
    simbr ios                         # open the iOS Simulator stream
    simbr android                     # open the Android Emulator window
EOF
