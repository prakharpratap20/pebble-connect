#!/bin/zsh
# Builds build/Pebble Connect.app (ad-hoc signed) from Sources/.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Pebble Connect.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -parse-as-library -swift-version 5 -O \
  -target "$(uname -m)-apple-macos14.0" \
  Sources/*.swift -o "$APP/Contents/MacOS/PebbleConnect"

cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built: $PWD/$APP"

# Install to ~/Applications (the copy that opens at login) unless --no-install.
if [[ "${1:-}" != "--no-install" ]]; then
  mkdir -p "$HOME/Applications"
  osascript -e 'quit app "Pebble Connect"' 2>/dev/null || true
  sleep 1
  rm -rf "$HOME/Applications/Pebble Connect.app"
  ditto "$APP" "$HOME/Applications/Pebble Connect.app"
  echo "Installed: $HOME/Applications/Pebble Connect.app"
  open "$HOME/Applications/Pebble Connect.app"
fi
