---
name: searxng-stack
description: "SearXNG search stack layout — braveapi key via ExternalSecret, initContainer placeholder injection, MCP server on host"
metadata: 
  node_type: memory
  type: project
  originSessionId: 023f987f-5023-46b9-b392-bd99464fe25b
---

SearXNG (searxng.yaml) is the fallback web search for Claude Code when Z.ai's quota is exhausted. Key non-obvious facts:

- Engine API keys come from Bitwarden Secrets Manager via ExternalSecret `searxng-engine-keys` (ClusterSecretStore `default`); settings.yml can't expand env vars, so an initContainer sed-replaces `*_PLACEHOLDER` tokens into the rendered config. Extend that pattern for any new engine key.
- The MCP client lives outside the repo at `~/.local/lib/searxng-mcp/server.py` (bearer token from host keyring). Changes require a Claude Code restart.
- Google/Bing scraping stays disabled (home-IP CAPTCHA risk). Google PSE is not an option: whole-web search removed for new engines Jan 2026, Custom Search JSON API dies 2027-01-01. Startpage (weight 1.5) was the Google-index source but is off since 2026-12-23 (upstream block, searxng/searxng#7047); official Brave API (`braveapi`) is the paid-API engine.
- SearXNG dedupes results across engines, so per-result `engine` attribution understates braveapi's contribution — judge engines by the Prometheus per-engine metrics, not result labels. The VPN-egress idea to re-enable Google scraping is shelved; the old gluetun fork is retired (see [[gluetun-fork]]).
- prometheus-operator silently rejects a whole ServiceMonitor if `basicAuth` lacks a `username` secret ref (`resource name may not be empty` in operator logs; target never appears). A metrics endpoint that ignores the username still needs a dummy one in the Secret. Check `serviceMonitor/<ns>/<name>` exists in active scrape pools, not just that curl works.
- To rotate `searxng-bearer-token`, annotate the Secret with `secret-generator.v1.mittwald.de/regenerate=token` (the field name). With v3.4.1, `regenerate=true` is accepted but regenerates nothing. Reloader restarts searxng and paseo; then update the desktop keyring entry `searxng` / `bearer-token` by hand.
- An engine that fails every request loses its `searxng_engines_reliability_total` series, and upstream can mark engines inactive without a log line. `searxng-alerts.yaml` covers both.
