#!/usr/bin/env bash
# Simbr — Android Emulator window (Windows/WSL client), standalone reference.
#
# `simbr android` already does this; this script documents the raw mechanism:
# point local scrcpy at the Mac's localhost-only adb server over SSH.
#
# Usage: clients/android_window.sh [--serial emulator-5554]
set -euo pipefail

if command -v simbr >/dev/null 2>&1; then
  exec simbr android "$@"
fi

ALIAS="${MB_PROFILE:-default}"
ADB_PORT="${SIMBR_ADB_PORT:-5037}"
SERIAL=""
[ "${1:-}" = "--serial" ] && SERIAL="${2:-}"

command -v scrcpy >/dev/null || { echo "scrcpy not installed" >&2; exit 1; }

ssh -O check "$ALIAS" 2>/dev/null || ssh -fN "$ALIAS" || { echo "cannot open SSH master to '$ALIAS'" >&2; exit 1; }
ssh -O forward -L "127.0.0.1:5038:localhost:$ADB_PORT" "$ALIAS" 2>/dev/null || true
ssh -O forward -L "127.0.0.1:27183:localhost:27183"     "$ALIAS" 2>/dev/null || true
export ADB_SERVER_SOCKET="tcp:localhost:5038"
adb devices >/dev/null 2>&1 || { echo "cannot reach the Mac's adb server on :$ADB_PORT (load com.simbr.agentd on the Mac)" >&2; exit 1; }
[ -n "$SERIAL" ] || SERIAL="$(adb devices | awk 'NR>1 && $2=="device"{print $1; exit}')"
[ -n "$SERIAL" ] || { echo "no emulator/device visible via the Mac's adb" >&2; exit 1; }

scrcpy_major="$(scrcpy --version 2>/dev/null | sed -n '1s/^scrcpy[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
audio_flag=""
if [ -n "$scrcpy_major" ] && [ "$scrcpy_major" -ge 2 ] 2>/dev/null; then
  audio_flag="--no-audio"
fi
# shellcheck disable=SC2086
exec scrcpy --tunnel-host=127.0.0.1 --force-adb-forward --serial "$SERIAL" \
     $audio_flag --max-fps=60 --window-title="Simbr: $SERIAL"
