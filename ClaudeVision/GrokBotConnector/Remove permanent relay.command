#!/bin/bash
# Turns off the Funnel address and stops the relay from starting at login.
label=local.visionclaude.grokrelay
ts=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)
"$ts" funnel --https=443 off 2>/dev/null || "$ts" funnel reset 2>/dev/null || true
/bin/launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$label.plist"
echo "Relay stopped and Funnel address removed."
