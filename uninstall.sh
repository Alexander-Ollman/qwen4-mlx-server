#!/usr/bin/env bash
# Removes the QwenKV menu bar app and its config. Launch at Login is
# unregistered first if it was enabled.
set -euo pipefail

APP="$HOME/Applications/QwenKV.app"
CONFIG_DIR="$HOME/Library/Application Support/QwenKV"

pkill -x QwenKV 2>/dev/null || true
sleep 1

# Unregister login item if present
LOGIN_PLIST="$HOME/Library/LaunchAgents/local.alex.qwenkv.plist"
launchctl bootout "gui/$(id -u)/local.alex.qwenkv" 2>/dev/null || true
rm -f "$LOGIN_PLIST"

rm -rf "$APP" "$CONFIG_DIR"
echo "Removed $APP and $CONFIG_DIR"