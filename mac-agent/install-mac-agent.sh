#!/usr/bin/env bash
# Simbr — install the Mac-side agent. Run this ON THE MAC (or let `simbr setup`
# push and execute it over SSH). Installs exec-agent, agent-gate, mb-input,
# a localhost-only adb-server keepalive script, and a LaunchAgent plist.
# Installs NO Apple software (bring-your-own-Xcode; see LEGAL.md).
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
AGENT_HOME="${SIMBR_AGENT_HOME:-$HOME/.simbr-agent}"
BIN="$AGENT_HOME/bin"
ADB_PORT="${SIMBR_ADB_PORT:-5037}"

echo "[simbr] installing agent into $AGENT_HOME"
mkdir -p "$BIN" "$AGENT_HOME/run" "$AGENT_HOME/exit"

install_file() { cp "$SRC_DIR/$1" "$BIN/$1"; chmod +x "$BIN/$1"; echo "  installed $BIN/$1"; }
install_file exec-agent
install_file agent-gate
install_file mb-input

# adb-server keepalive (foreground; launchd KeepAlive restarts it).
# Binds 127.0.0.1 only (never -a); clients reach it over an SSH forward.
# Resolves adb from Homebrew or Android Studio's SDK, and idles cleanly if
# Android platform-tools are not installed so launchd never crash-loops.
cat > "$BIN/simbr-agentd" <<EOF
#!/usr/bin/env bash
export PATH="/opt/homebrew/bin:/usr/local/bin:\$HOME/Library/Android/sdk/platform-tools:/opt/homebrew/share/android-sdk/platform-tools:/usr/local/share/android-sdk/platform-tools:\$PATH"
ADB="\$(command -v adb 2>/dev/null || true)"
if [ -z "\$ADB" ]; then
  echo "[simbr-agentd] adb not found — install Android platform-tools (sleeping 300s to avoid launchd respawn churn)" >&2
  exec sleep 300
fi
exec "\$ADB" -P ${ADB_PORT} nodaemon server
EOF
chmod +x "$BIN/simbr-agentd"
echo "  installed $BIN/simbr-agentd (adb server on 127.0.0.1:$ADB_PORT)"

# LaunchAgent (optional; recommended for Android builds/emulators).
LA_DIR="$HOME/Library/LaunchAgents"
mkdir -p "$LA_DIR"
sed "s#__HOME__#$HOME#g" "$SRC_DIR/com.simbr.agentd.plist" > "$LA_DIR/com.simbr.agentd.plist"
echo "  installed $LA_DIR/com.simbr.agentd.plist"

echo
echo "[simbr] toolchain check (this installer adds NO Apple software):"
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/Library/Android/sdk/platform-tools:$PATH"
for t in xcodebuild xcrun baguette idb idb_companion adb git; do
  if command -v "$t" >/dev/null 2>&1; then echo "  ok   $t"; else echo "  MISS $t"; fi
done
command -v baguette >/dev/null || cat <<'EOF'
  -> install baguette (iOS Simulator streamer + input for Xcode 26+ on Apple Silicon):
       brew install tddworks/tap/baguette
EOF
command -v idb_companion >/dev/null || cat <<'EOF'
  -> optional: install idb (accessibility readback / older iOS <= 18 input):
       brew tap facebook/fb && brew install idb-companion && pipx install fb-idb
EOF
command -v adb >/dev/null || echo "  -> optional (for Android): install Android platform-tools (adb)"

cat <<EOF

[simbr] next steps on the Mac:
  1. Start the shared adb server now (and on login) if using Android:
       launchctl bootstrap gui/\$(id -u) "$LA_DIR/com.simbr.agentd.plist"
  2. Authorize your Windows/Linux machine's key (printed by 'simbr init'):
       echo 'from="<your-lan-cidr>" <paste public key>' >> ~/.ssh/authorized_keys
     (Note: $BIN/agent-gate is experimental / exec-only — see SECURITY.md.)
  3. Ensure Xcode + its license are accepted:  sudo xcodebuild -license accept
Then on Windows/WSL run:  simbr doctor
EOF
