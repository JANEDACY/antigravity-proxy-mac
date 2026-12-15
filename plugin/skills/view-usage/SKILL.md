---
name: view-usage
description: Open and update the embedded View Usage & Proxy panel inside Antigravity to inspect real-time input tokens, prompt cache hits (cache_read_tokens), cache hit rate, output tokens, and macOS non-TUN proxy status/logs. Use whenever the user asks to view token usage, cache hit rate, model cost/usage, or check/configure the Antigravity proxy inside the side pane.
---

# View Usage & Proxy

When the user asks to view token usage, prompt cache hit rate, model token breakdown, or check/adjust the Antigravity non-TUN proxy:

1. Call `view_usage` on the `antigravity-proxy_usage_proxy` MCP server with:
   - `tab: "usage"` (for token & cache usage) or `tab: "proxy"` (for proxy ports, egress IP check, config, and logs)
   - optional `range`: `"current"`, `"today"`, `"7d"`, or `"all"`
2. Calling `view_usage` opens or refreshes the embedded **View Usage** side pane (`aux_pane`) directly inside Antigravity, where metrics auto-refresh every 2.5 seconds.
3. Also summarize the key numbers from the tool response concisely in chat.
