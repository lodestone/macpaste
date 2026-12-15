#!/usr/bin/env bash
#
# Build macpaste, install it to ~/.local/bin, and (re)create the
# /Applications/MacPaste.app wrapper that runs it.
#
# Usage: ./setup.sh [macpaste options, e.g. -n or -np]

set -euo pipefail
cd "$(dirname "$0")"

BIN_DIR="$HOME/.local/bin"
APP="/Applications/MacPaste.app"
ARGS="${*:-}"

# compile and install
make macpaste
mkdir -p "$BIN_DIR"
cp macpaste "$BIN_DIR/macpaste"

# remove the LaunchAgent used by older versions, so only one instance runs
OLD_AGENT="$HOME/Library/LaunchAgents/local.macpaste.plist"
if [ -f "$OLD_AGENT" ]; then
  launchctl bootout "gui/$(id -u)/local.macpaste" 2>/dev/null || true
  rm -f "$OLD_AGENT"
  echo "Removed old LaunchAgent $OLD_AGENT"
fi

# create the app wrapper
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>MacPaste</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.macpaste</string>
    <key>CFBundleName</key>
    <string>MacPaste</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF
cat > "$APP/Contents/MacOS/MacPaste" <<EOF
#!/bin/zsh
exec "$BIN_DIR/macpaste" $ARGS
EOF
chmod +x "$APP/Contents/MacOS/MacPaste"
codesign --force --sign - "$APP"

echo ""
echo "    Installed $BIN_DIR/macpaste and $APP"
echo ""
echo "    Go to System Settings -> Privacy & Security, and under both"
echo "    Accessibility and Input Monitoring allow $BIN_DIR/macpaste"
echo "    (the app only launches it; macOS checks the binary itself)."
echo "    After every rebuild, remove and re-add it in both lists."
echo ""
echo "    Add MacPaste to System Settings -> General -> Login Items,"
echo "    then open it:  open $APP"
echo ""
