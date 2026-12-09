# Simbr — Windows host prerequisites (PowerShell). Run in an elevated prompt.
#   Run locally in an elevated PowerShell after cloning the repo (see README).
#
# Installs the Windows-side tools (WSL2 + optional native scrcpy), then hands
# off to the WSL bootstrap where Simbr, Mutagen, and Python live. Installs NO
# Apple software (bring-your-own-Mac; see LEGAL.md).
$ErrorActionPreference = "Stop"
function Info($m) { Write-Host "[simbr] $m" -ForegroundColor Cyan }
function Warn($m) { Write-Host "[simbr:warn] $m" -ForegroundColor Yellow }

# 1) WSL2 (the source-of-truth lives on WSL2 ext4).
if (-not (Get-Command wsl -ErrorAction SilentlyContinue)) {
    Info "installing WSL2 (reboot may be required)..."
    wsl --install
    if ($LASTEXITCODE -ne 0) { throw "wsl --install failed (exit $LASTEXITCODE)" }
}

# 2) Optional Windows-side scrcpy (Apache-2.0) for native Android mirroring.
#    Mutagen and Python run inside WSL2 (installed via install/get.sh and
#    `simbr setup` with explicit SSPL disclosure for Mutagen binaries).
if (Get-Command winget -ErrorAction SilentlyContinue) {
    Info "installing scrcpy via winget (Apache-2.0)..."
    winget install --id Genymobile.scrcpy -e -h
    if ($LASTEXITCODE -ne 0) {
        Warn "winget exited with code $LASTEXITCODE (scrcpy may already be installed or require interactive acceptance). Scoop alternative: scoop install scrcpy"
    }
} else {
    Warn "winget not found — install scrcpy 2.0+ manually (https://github.com/Genymobile/scrcpy/releases) or inside WSL2"
}

# 3) Hand off to the WSL bootstrap (where the client, Mutagen, and shims live).
Info "now, inside your WSL2 distro, clone the repo onto ext4 (~/simbr) and run:"
Write-Host "    ./install/get.sh" -ForegroundColor Green
Write-Host "    simbr setup --host <mac-host> --user <mac-user> --local-root ~/projects/<app>" -ForegroundColor Green
Info "Simbr keeps your git tree on WSL2 ext4 — never under /mnt/c."
