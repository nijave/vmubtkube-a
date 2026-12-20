# coding-agent usage insights (HyperDX dashboard)

Export and notes for the **`coding-agent usage insights`** dashboard in the
HyperDX/ClickStack instance in the `hyperdx` namespace. It covers cost, turns,
tools, prompt caching, reasoning, subagents, and repositories. Model latency
and token trends live on the sibling dashboards
[`coding-agent model metrics`](./coding-agent-model-metrics.md),
[`coding-agent model trends`](./coding-agent-model-trends.md), and
[`coding-agent agent token trends`](./coding-agent-agent-token-trends.md).

- **Live location:** MongoDB `hyperdx` database, `dashboards` collection.
- **Dashboard `_id`:** `6aefc65df403d377a532a03c`
- **Export snapshot:**
  [`coding-agent-usage-insights.json`](./coding-agent-usage-insights.json)
- **Data source:** canonical spans from the
  [otel-agent-trace-connector](../../otel-agent-trace-connector.yaml)
  (`ResourceAttributes['telemetry.source'] = 'coding-agent'`), plus raw
  sources where the canonical spans lack the data. See the source notes below.
- **Filters:** none. The cost and subagent tiles use `UNION ALL` across
  tables, so one `$__filter` expression does not fit every tile.
- **Harness coverage:** the canonical dashboards cover `claude_code`,
  `codex`, `pi`, and `antigravity` (`agy`). opencode remains supported by the
  connector though not currently active in the data.

## Tiles

| id | type | what it shows | source |
| --- | --- | --- | --- |
| `kpi-cost` | number | reported cost $ | claude_code + pi + codex (see the cost note) |
| `kpi-turns` | number | `invoke_agent` spans | canonical |
| `kpi-tools` | number | `execute_tool` spans | canonical |
| `kpi-tool-err` | number | tool error % | canonical (see the tool errors note) |
| `kpi-cache-hit` | number | prompt cache hit % | canonical |
| `kpi-llm-err` | number | failed LLM requests | canonical |
| `ln-cost-day` | line | daily cost per agent | as `kpi-cost` |
| `tbl-cost-model` | table | cost and $/request per agent × model (`requests`, `cost_events`, `cost_usd`, `usd_per_request`) | as `kpi-cost` (see the cost note) |
| `tbl-turns` | table | turns, conversations, turn p50/p95, LLM calls and tools per turn | canonical, grouped by `TraceId` |
| `tbl-tools` | table | top 50 tools: calls, error %, p50/p95, total time | canonical |
| `tbl-errors` | table | failed LLM requests by model, provider, `StatusMessage` | canonical |
| `ln-cache-hit` | line | hourly cache hit % per agent | canonical |
| `tbl-cache` | table | prompt, cache-read, cache-write tokens and ratios per model | canonical |
| `tbl-reasoning` | table | requests, output and reasoning tokens per model × reasoning level | canonical |
| `tbl-delegation` | table | main agent vs subagent requests and tokens (claude_code, pi) | canonical; raw pi spans before the cutover |
| `tbl-repo` | table | per-repository requests, sessions, tokens, and reported cost, with `agent` and `repo` columns covering `claude_code` and `antigravity` | Claude Code `api_request` logs + canonical chat spans (other repo-emitting agents) |

## Source notes

- **Cost.** Three harnesses report cost. pi sets
  `coding_agent.usage.cost` on canonical chat spans. Claude Code reports
  `cost_usd` on its `api_request` log events in `otel.otel_logs`. Since
  connector v0.9 (`claude_code.chat_source: logs`, rolled out
  2026-11-09 01:41:14 UTC) its canonical chat spans
  (`coding_agent.source.event = 'claude_code.api_request'`) carry the same
  value as `coding_agent.usage.cost`. The cost tiles split at that cutover
  time: Claude Code cost comes from the chat spans at or after it and from
  the `api_request` logs before it, so long ranges keep the history and no
  request counts twice. A span starts up to about a minute before its log
  event, so a request at the edge of the selected range can fall on the
  other side of it.
- **Codex cost.** Codex now appears in the cost tiles via
  `codex.turn_cost` log events (`usage.estimated_usd`, `model`) from
  `ServiceName LIKE 'codex%'`, filtered to
  `ResourceAttributes['telemetry.source'] = 'coding-agent'` and non-empty
  `usage.estimated_usd`. This is turn-level estimated cost reported in
  logs; the canonical Codex chat spans still have no
  `coding_agent.usage.cost`. Coverage is partial: over the checked 7-day
  window there were 24 `codex.turn_cost` events across 146 Codex turns
  (685 chat requests), totaling $25.02 — so Codex reported cost is a lower
  bound. Codex cost is not double-counted with chat spans.
- **Prompt tokens and cache hit %.** Codex follows OpenAI usage:
  `gen_ai.usage.input_tokens` already includes cached tokens. claude_code
  and pi report input, cache read, and cache write separately. The tiles
  use `input` for codex and `input + cache_read + cache_write` for
  the others. Hit % is `cache_read / prompt`.
- **Tool errors.** pi and codex set `StatusCode = 'Error'` on failed
  `execute_tool` spans. Since connector v0.9, a failed
  `claude_code.tool.execution` also marks its canonical `execute_tool`
  parent as Error, but only when both spans arrive in the same OTLP batch,
  so claude_code tool error % is a lower bound. The tile covers every
  harness.
- **Turns.** A turn is one canonical trace with an `invoke_agent` root. pi
  and codex chat or tool spans stay in the trace of their parent turn.
- **Reasoning.** codex and pi report
  `gen_ai.usage.reasoning.output_tokens`. claude_code reports the effort
  level but not reasoning tokens, so its reasoning columns are 0.
- **Subagents.** claude_code marks subagent requests with
  `gen_ai.agent.id` on the canonical chat span. Since connector v0.9 (the
  same cutover as cost), pi subagent chat and tool spans carry the same
  marker (plus `coding_agent.agent.parent_id`), and the tile reads it.
  Before the cutover pi spans have no marker, so the tile joins each earlier
  canonical pi chat span to its raw pi-telemetry `llm-generation [main]` /
  `[subagent]` span on `gen_ai.response.id` = `responseId`. pi-delegate
  child runs started from a pi session count as subagents. `tbl-delegation`
  includes only `claude_code` and `pi`; Codex and Antigravity chat spans
  have no `gen_ai.agent.id`, so they are absent from the main/subagent
  split.
- **Cost table (`tbl-cost-model`).** The tile now reports `requests`,
  `cost_events`, `cost_usd`, and `usd_per_request`. For pi and claude_code
  each request row carries a cost report (`cost_events == requests`).
  Codex requests are counted from canonical `chat %` spans while
  `cost_events` counts `codex.turn_cost` log events, so `usd_per_request`
  is reported cost divided by total Codex chat requests — a lower-bound
  average, not per-turn cost.
- **Repository.** Claude Code's `api_request` logs carry
  `vcs.repository.name`, and `tbl-repo` keeps Claude Code on those logs:
  that preserves the full repository and cost history and avoids double
  counting now that canonical Claude Code chat spans can also carry the
  same resource key. The connector preserves resource
  `vcs.repository.name` on canonical spans
  ([PR #148](https://github.com/nijave/otel-agent-trace-connector/pull/148);
  it is not gated by `capture_identity`), so canonical chat spans
  from non-Claude agents with a non-empty `vcs.repository.name` are
  aggregated alongside Claude Code — Antigravity today, and any future
  repo-emitting agent. Other `vcs.*` resource keys and
  `process.working_directory` remain raw-only. Deployment dependency:
  until the connector release containing #148 is deployed, canonical
  Antigravity spans carry no repository resource attribute, so no
  Antigravity rows appear in this tile; raw Antigravity spans still carry
  the attribute. `(none)` means a Claude Code session started outside a
  git repository; the canonical branch excludes spans without a
  repository name. Antigravity reports no cost, so its `cost_usd` is 0.

## Applying / re-exporting

Same procedure as the sibling dashboards: see
[`coding-agent-model-trends.md`](./coding-agent-model-trends.md#applying--re-exporting),
including the BSON-type gotcha on insert.
