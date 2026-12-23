#!/bin/bash
# Runs the reply relay at every login and gives it a fixed public HTTPS address with Tailscale Funnel.
# Replaces Start test.command (2-hour Cloudflare tunnel with a new address each time).
set -eu
cd "$(dirname "$0")"
umask 077
dir="$HOME/Library/Application Support/OpenVisionConnector"
label=local.visionclaude.grokrelay
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$dir" "$HOME/Library/LaunchAgents"
cp bridge.py "$dir/bridge.py"

# Stop the temporary test relay, if running.
for job in local.openvision.testtimeout local.openvision.testtunnel local.openvision.testbridge; do
  /bin/launchctl remove "$job" 2>/dev/null || true
done

cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/python3</string><string>$dir/bridge.py</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$dir/server.log</string>
</dict>
</plist>
PLIST
/bin/launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
/bin/launchctl bootstrap "gui/$(id -u)" "$plist"
for attempt in {1..15}; do
  /usr/bin/curl -fsS http://127.0.0.1:8787/health 2>/dev/null | grep -q OpenVision && break
  sleep 1
done
/usr/bin/curl -fsS http://127.0.0.1:8787/health | grep -q OpenVision

ts=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)
"$ts" funnel --bg 8787
host=$("$ts" status --json | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
echo
echo "Relay address (permanent): https://$host"
echo "Grok Bot connector URL:    https://$host/mcp"
echo "Phone: Settings → Grok Bots → any bot → Mac tunnel URL = https://$host"
