#!/bin/bash
# Stops the notifier and removes the app and login item. Keeps config, state and log.
set -euo pipefail

APP="$HOME/Applications/Superhuman Open Notifier.app"
LABEL="$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null || echo com.kishanbagaria.superhuman-open-notifier)"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$APP"
echo "Uninstalled. Config and state remain in ~/Library/Application Support/Superhuman Open Notifier"
