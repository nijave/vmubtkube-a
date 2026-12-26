# claude-code model metrics (HyperDX dashboard)

Export and notes for the **`claude-code model metrics`** dashboard that lives in
the HyperDX/ClickStack instance in the `hyperdx` namespace.

- **Live location:** MongoDB `hyperdx` database, `dashboards` collection.
- **Dashboard `_id`:** `6a519951318e69d22b7658fd`
- **Export snapshot:** [`claude-code-model-metrics.json`](./claude-code-model-metrics.json)
  (full dashboard document as stored in Mongo).
- **Data source:** ClickHouse `otel.otel_traces`, filtered to
  `SpanName = 'claude_code.llm_request'` and `ServiceName = 'claude-code'`.
  Metrics come from `SpanAttributes` on those spans.

## Tiles

| id | type | what it shows |
| --- | --- | --- |
| `kpi-reqs` | number | total LLM requests |
| `kpi-retry` | number | retry rate % (`attempt` > 1) |
| `kpi-ttft` | number | TTFT p95 (ms) |
| `kpi-lat` | number | latency p95 (ms) |
| `tbl-models` | table | per-model × repo metrics (one row per `gen_ai.request.model` and repo) |
| `tbl-daily` | table | daily trend per repo |

## Token columns (2026-07-22 change)

The per-model table (`tbl-models`) previously reported **average** tokens per
request under the column names `in_tok`, `cache_read`, `out_tok`. These were
renamed and switched from averages (`avg`) to **sums** (`sum`), so they now
report total tokens over the selected time window:

| old column | old aggregate | new column | new aggregate | attribute |
| --- | --- | --- | --- | --- |
| `in_tok` | `avg(...)` | `tok_in` | `sum(...)` | `input_tokens` |
| `cache_read` | `avg(...)` | `tok_cache` | `sum(...)` | `cache_read_tokens` |
| `out_tok` | `avg(...)` | `tok_out` | `sum(...)` | `output_tokens` |

Each remains wrapped in `round(..., 0)`. No other tiles or columns were changed;
`gen_toks` (generation tokens/sec) already used `sum(...)` and is unrelated.

## Known limitations

- **Retry rate can read 0 despite errors.** The `kpi-retry` metric reads
  `attempt > 1`, but observed raw `claude_code.llm_request` spans only carry
  `attempt = 1` (plus one span with `0`), including on failed spans — so
  `kpi-retry`/`retry_pct` can read 0 even when an error occurs. Use the error
  rate (`success`) instead.

## Applying / re-exporting

Dashboards are stored in the Mongo replica set backing HyperDX. The connection
string is in the `hyperdx-mongo-app-connection` secret (namespace `hyperdx`);
do not print it — feed it straight into `mongosh` from inside a mongod pod.

```sh
CONN=$(kubectl get secret -n hyperdx hyperdx-mongo-app-connection \
  -o jsonpath='{.data.connectionString\.standard}' | base64 -d)

# Export the live dashboard
kubectl exec -n hyperdx hyperdx-0 -c mongod -i -- \
  mongosh "$CONN" --quiet --eval \
  'JSON.stringify(db.getSiblingDB("hyperdx").dashboards.findOne({name:"claude-code model metrics"}), null, 2)'
```

Edits are made directly against the `dashboards` collection (e.g. `updateOne`
with an `arrayFilters` matching the tile `id`). Changes are picked up by the
HyperDX app without a restart. The `_id` in the JSON export is informational —
the live document is matched by `name`.

## Project attribution

These spans carry no project/repo dimension by default. See
[`../claude-code-otel-project-attribution.md`](../claude-code-otel-project-attribution.md)
for the shell wrapper that adds `vcs.*` / `process.working_directory` resource
attributes and the upstream issue status.

### Repo dimension (added 2026-12-26)

The `tbl-models` and `tbl-daily` tiles group by
`ResourceAttributes['vcs.repository.name']` as a `repo` column, mapping empty
values to `(none)`. Live data as of 2026-12-26 showed non-empty repos for
`vmubtkube-a`, `OpenMuse`, `python-envoy-authz`, `roku`, and `sleep`; spans from
sessions without the wrapper or predating it land in `(none)` (about half of
claude-code spans over the prior 30 days). The attribute still requires the
shell wrapper on each client, and non-login-shell launchers (Zed/ACP,
JetBrains, cron) need the env set separately.
