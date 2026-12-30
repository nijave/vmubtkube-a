# Project agent guidance

Follow the shared knowledge base at
`/home/nick/Documents/workspace/docs/AGENTS.md` in addition to these
project instructions.

Migrated historical context is indexed in `docs/agent-memory/README.md`. Read
only the topics relevant to the task, and verify current-state claims against
the repository before relying on them.

When a mesh workload starts to call a mesh workload in another namespace whose
`AuthorizationPolicy` names principals, add the destination to
`istio-sidecar-scope.yaml`. Without the entry the call is denied. See
"Sidecar scope" in `docs/istio-sidecar-runbook.md`.
