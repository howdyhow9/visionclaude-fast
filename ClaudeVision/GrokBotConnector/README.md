# VisionClaude ↔ Existing Grok Bot

Talk to a named Grok Bot from Meta glasses through **VisionClaude only** (no second glasses app).

```
Glasses → VisionClaude (“Hey Jarvis, ask my bot …” / “ask Research bot …”)
  → webhook routine on your Grok Bot
  → Bot calls openvision_reply on this Mac tunnel
  → VisionClaude speaks the answer
```

Keep action approvals on. Use only with your own trusted bot. Anyone nearby may hear a reply or trigger a request.

## Setup

1. Double-click **Install permanent relay.command**. It runs the relay at every login and gives it a fixed HTTPS address with Tailscale Funnel (the first time, Tailscale shows a link to enable Funnel for your tailnet; open it, approve, then run the script again). It prints the relay address.
   No Tailscale? **Start test.command** uses a temporary Cloudflare tunnel instead: it lasts two hours and the address changes every time.
2. For each bot, in Grok Bot: **Connect apps → Add a custom connector**. Name it `OpenVision`. Server URL = relay address ending in `/mcp`. Add the header `Authorization` with the value from **Copy Authorization.command** (includes `Bearer`). Give the bot access to `openvision_reply`.
3. Review **Grok Bot setup.txt**, send it to that bot, and create a **read-only** webhook routine with no approval step. Copy the routine POST URL and key.
4. On iPhone: VisionClaude → Settings → **Grok Bots → Add bot**. Enter a short name (e.g. Research), the webhook URL, key, and the relay **base** address (not `/mcp`). Save, then **Test connection**.
5. “Hey Jarvis, ask Grok …” goes to the first bot; “Hey Jarvis, ask Research bot …” goes to that bot. Each extra bot also gets a chip at the top of the app; with a bot’s chip selected, everything you say goes to it.

**Remove permanent relay.command** turns the Funnel address off and stops the relay.

Docs: [Custom connectors](https://docs.grok.com/grok-bot/computer-and-apps) · [Webhook triggers](https://docs.grok.com/grok-bot/routine-triggers)

Compatible with the OpenVision connector protocol (`openvision_reply`, health service `OpenVision`) so an existing bot setup keeps working.
