#!/bin/sh
# Installs or reinstalls Claude Duck into /Applications and opens it.
# Usage: curl -fsSL https://github.com/matesinc/claude-duck/releases/latest/download/install.sh | sh
set -e
echo "Installing Claude Duck..."
pkill -x ClaudeDuck 2>/dev/null || true
TMP="$(mktemp -d)"
curl -fsSL "https://github.com/matesinc/claude-duck/releases/latest/download/ClaudeDuck.zip" -o "$TMP/ClaudeDuck.zip"
rm -rf "/Applications/Claude Duck.app"
/usr/bin/ditto -x -k "$TMP/ClaudeDuck.zip" /Applications
xattr -dr com.apple.quarantine "/Applications/Claude Duck.app" 2>/dev/null || true
rm -rf "$TMP"
open "/Applications/Claude Duck.app"
echo "Done. Claude Duck is in the menu bar (the music note)."
echo "The first time Claude talks, macOS asks two things: allow it to control Spotify, and to hear system audio. Say yes to both."
