#!/bin/bash
# Installs the app to ~/Applications and starts it at login via launchd.
# Run from a clone, it builds from source. Piped from curl, it downloads the latest release:
#   curl -fsSL https://raw.githubusercontent.com/KishanBagaria/superhuman-open-notifier/main/install.sh | bash
# Set BUNDLE_ID to use your own app identifier.
set -euo pipefail

REPO="KishanBagaria/superhuman-open-notifier"
# The zip name must match the one .github/workflows/release.yml uploads.
RELEASE_URL="${RELEASE_URL:-https://github.com/$REPO/releases/latest/download/Superhuman-Open-Notifier.zip}"
APP_NAME="Superhuman Open Notifier.app"
DEST="$HOME/Applications/$APP_NAME"
LOG="$HOME/Library/Logs/SuperhumanOpenNotifier.log"
DOMAIN="gui/$(id -u)"

# Piped from curl, BASH_SOURCE is empty, so this resolves to /dev and the release is downloaded.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-/dev/null}")" && pwd)"

if [ -f "$SCRIPT_DIR/build.sh" ]; then
    "$SCRIPT_DIR/build.sh"
    SRC="$SCRIPT_DIR/build/$APP_NAME"
else
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    echo "Downloading $RELEASE_URL"
    curl -fsSL "$RELEASE_URL" -o "$TMP/app.zip"
    ditto -x -k "$TMP/app.zip" "$TMP"
    SRC="$TMP/$APP_NAME"
fi

# Stop a running copy, wait for launchd to finish unloading it, and remove its login item.
OLD_LABEL="$(plutil -extract CFBundleIdentifier raw "$DEST/Contents/Info.plist" 2>/dev/null || echo com.kishanbagaria.superhuman-open-notifier)"
launchctl bootout "$DOMAIN/$OLD_LABEL" 2>/dev/null || true
for _ in $(seq 1 50); do
    launchctl print "$DOMAIN/$OLD_LABEL" >/dev/null 2>&1 || break
    sleep 0.1
done
rm -f "$HOME/Library/LaunchAgents/$OLD_LABEL.plist"

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$DEST"
ditto "$SRC" "$DEST"

if [ -n "${BUNDLE_ID:-}" ]; then
    plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$DEST/Contents/Info.plist"
    codesign --force --sign - "$DEST"
fi

LABEL="$(plutil -extract CFBundleIdentifier raw "$DEST/Contents/Info.plist")"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$DEST/Contents/MacOS/SuperhumanOpenNotifier</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>30</integer>
    <key>ProcessType</key>
    <string>Background</string>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
PLIST

for attempt in 1 2 3 4 5; do
    launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null && break
    [ "$attempt" = 5 ] && { echo "launchctl bootstrap failed; try: launchctl bootstrap $DOMAIN \"$PLIST\"" >&2; exit 1; }
    sleep 1
done

echo "Installed and started ($LABEL). Log: $LOG"
echo "If macOS asks, allow notifications for Superhuman Open Notifier."
