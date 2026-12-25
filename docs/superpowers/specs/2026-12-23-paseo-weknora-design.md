# Paseo–WeKnora MCP integration and Istio enrollment — design

Status: implemented (2026-12-25); execution record in `2026-12-23-paseo-weknora.md`.

## Purpose

Let Paseo's Claude Code and Pi agents search, read, add, and update WeKnora
knowledge-base documents through a dedicated WeKnora MCP endpoint and token,
and enroll the Paseo pod in Istio ambient mesh so only Contour's Envoy can
reach its HTTP/WebSocket port.

## Scope

- New dedicated WeKnora MCP endpoint `weknora-paseo` with its own bearer token
  and the three existing document KBs: `Personal Knowledge Notes`,
  `Homelab Infrastructure Docs`, and `ClaudeSnapshots Archive`.
- Tools: `list_knowledge_bases`, `search_knowledge`, `grep_chunks`,
  `list_documents`, `read_document`, `add_document`, and `update_document`.
- Token stored in Bitwarden as `weknora-paseo-mcp-token`, synced through
  `paseo-secrets`, and exposed to the `paseo` container as
  `WEKNORA_MCP_TOKEN`. MCP configs reference `Bearer ${WEKNORA_MCP_TOKEN}` so
  the token is not written to the ConfigMap or PVC.
- Paseo Claude Code and Pi MCP configuration, Claude tool allowlist, a seeded
  `weknora` skill, and prompt guidance for both harnesses.
- Correct the `paseo-runner` bootstrap's Claude config target so the overlay
  merges into the active Claude config directory (`$CLAUDE_CONFIG_DIR/.claude.json`,
  fallback `$HOME/.claude.json`), and update the pinned image digest.
- Istio ambient enrollment for the Paseo pod with its own ServiceAccount and an
  `AuthorizationPolicy` that allows only `projectcontour/sa/envoy` to reach
  port `6767`.
- Narrow the WeKnora frontend's allow-all `AuthorizationPolicy` to port `8443`
  only, retaining its no-source open rule for the LAN-serving port.

### Out of scope

- WeKnora administration for Paseo: no create/delete KB, model/provider
  changes, API-key management, MCP-endpoint management, token rotation, or
  `delete_document` / `ask` / wiki tools.
- Editing file-uploaded WeKnora documents: `update_document` accepts manual
  Markdown documents only; file documents still need admin delete-and-reupload.
- A new KB dedicated to Paseo output; Paseo writes manual Markdown documents
  into the three existing KBs.
- Paseo egress `NetworkPolicy` and low-trust egress isolation; `default`
  namespace labeling and other `default` workloads.
- Changes to SearXNG, Exa, Scrapling, or OTel export destinations;
  `paseo-runner` changes are limited to the Claude config-path fix.
- Multiple Paseo replicas or a change from its `Recreate` strategy.

## Approaches considered

| Area | Alternatives | Decision and trade-off |
|---|---|---|
| Endpoint identity | (1) Reuse `weknora-nick-desktop` and its `weknora-mcp-token`; (2) dedicated `weknora-paseo` endpoint with a new token | **(2).** Separate token, rate limit, and rotation from the workstation; no desktop endpoint rename or shared blast radius. Cost: one one-time WeKnora admin API call and one more Bitwarden item. |
| Paseo tool grant | (1) Read-only; (2) read + manual-document write/update | **(2).** The user needs research/analysis/documentation sessions to feed results back into WeKnora. Delete, admin, `ask`, and wiki tools stay off. Prompt-injection risk is limited by excluding delete/admin and by agent guidance to publish curated documents only. |
| WeKnora surface | (1) MCP endpoint bearer token; (2) management API with `X-API-Key` | **(1).** MCP exposes KB-scoped native tools without handing Paseo a management API key. The endpoint token cannot call `/api/v1/*` administration routes. |
| Istio | (1) Leave Paseo unmeshed and only wire MCP; (2) enroll Paseo ambient with its own identity and inbound policy | **(2).** Paseo sits behind Contour's client-certificate check and ext_authz, so only Envoy should reach port `6767`; ambient enrollment also gives Paseo an identity for HBONE to WeKnora and OTel. Cost: a pod rollout with short downtime and dependency on ztunnel. |

## Decisions

| Area | Choice |
|---|---|
| Endpoint | `POST /api/v1/mcp-endpoints` on WeKnora creates `weknora-paseo`; tools in catalog order are the five read tools plus `add_document` and `update_document`; KB allowlist is the three existing KBs; rate limit `60`/minute; `delete_document` excluded. |
| KB IDs | `Personal Knowledge Notes` `401c4f50-8e90-4a6d-8aaa-382a128affbb`; `Homelab Infrastructure Docs` `24ed1471-9d19-4266-9376-14249c527493`; `ClaudeSnapshots Archive` `4cb7ae00-ba8c-49ad-b9cd-675d8693c838`. |
| Token | New bearer token returned once by create; stored in Bitwarden key `weknora-paseo-mcp-token`; pulled by `ExternalSecret/paseo-secrets` key `WEKNORA_MCP_TOKEN`; mounted into the `paseo` container as an env var only. |
| Token in MCP config | `Authorization: Bearer ${WEKNORA_MCP_TOKEN}` in both Claude and Pi configs. Claude Code expands `${VAR}` in MCP `headers`; Pi expands `${VAR}` in `headers` when creating the transport. Neither stores the resolved secret in the ConfigMap or on the PVC. |
| Claude config | Add `weknora` HTTP MCP server to `claude-json-overlay.json`; add the seven `mcp__weknora__*` tool names to `claude-settings.json` `permissions.allow`. |
| Claude config delivery | Paseo sets `CLAUDE_CONFIG_DIR=/home/paseo/.claude`, and Claude Code reads user MCP servers from `$CLAUDE_CONFIG_DIR/.claude.json`; `paseo-bootstrap` currently writes `$HOME/.claude.json`, so Paseo Claude sessions ignore the overlay. Change bootstrap to merge into `$CLAUDE_CONFIG_DIR/.claude.json` when set (else `$HOME/.claude.json`), set `CLAUDE_CONFIG_DIR=/home/paseo/.claude` on the `paseo-bootstrap` initContainer (which runs outside the daemon entrypoint), preserve runtime keys, add a test, rebuild `paseo-runner`, and bump both image digests. Pi is unaffected because Paseo's Pi provider reads `~/.pi/agent/mcp.json`. |
| Pi config | Add `weknora` server to `pi-mcp.json` with the same URL/header, `exposure: "codemode"`, `search_knowledge` and `read_document` direct, `add_document` and `update_document` codemode, and `timeout: 30`. |
| Agent guidance | Add seeded `skill-weknora.md` and a short instruction to both `claude-md` and `pi-append-system.md`: query WeKnora for personal/homelab/archive context before external web research; use `add_document`/`update_document` only for curated Markdown findings; never print or copy the token. |
| Paseo identity | New `ServiceAccount/paseo` in `default`, set `serviceAccountName: paseo` on the Deployment, keep `automountServiceAccountToken: false`. |
| Mesh enrollment | Pod-level label `istio.io/dataplane-mode: ambient` on the Paseo pod template; `default` namespace stays unlabeled. |
| Paseo ingress policy | New `AuthorizationPolicy/paseo-allow` in `default`: ALLOW only source principal `cluster.local/ns/projectcontour/sa/envoy` to port `6767`. |
| WeKnora policy | Keep the no-source open rule semantics of `weknora-frontend-allow-all` because port `8443` serves the LAN; narrow its rules from `{}` to a rule restricted to port `8443`. Paseo's HBONE request is allowed by this open rule; no Paseo-specific principal is needed. NetworkPolicy `weknora-frontend` must additionally allow outer TCP `15008` from all sources alongside the existing `8443` rule: Calico sees only the outer HBONE port on the wire, so without the `15008` rule meshed callers (Paseo) time out; ztunnel still enforces the inner-port (`8443`) AuthorizationPolicy. |
| Other Istio policies | `otel-agent-gateway-allow` already opens `4317`/`4318`; Paseo OTLP over HBONE is allowed without change. SearXNG is unmeshed and has no Istio policy. Paseo has no ingress `NetworkPolicy`, so no temporary `15008` rule is needed. |
| Rollout order | Provision endpoint/token and Bitwarden secret first; merge the `paseo-runner` bootstrap fix and wait for its image digest; merge Paseo MCP config, digest bump, ServiceAccount, and AuthorizationPolicies while Paseo is still unmeshed; verify MCP; then add the ambient label in a second capture change and verify mesh traffic. |
| Rotation | Rotate through the WeKnora admin API, update Bitwarden, let `paseo-secrets` refresh and Reloader restart Paseo. Rotation invalidates the old token immediately and restarts Paseo (`Recreate`), interrupting active sessions. |
| Backups | Endpoint and token hash live in the `weknora` CNPG database, already covered by existing CNPG backups; the token itself is in Bitwarden. |

## Architecture

```text
Browser (client cert)
  │ HTTPS + WebSocket
  ▼
Contour Envoy (projectcontour/sa/envoy, ambient)
  │ HBONE to default/paseo:6767
  ▼
Pod paseo (SA default/paseo, ambient)
  ├── paseo daemon :6767 ── Claude Code / Pi
  │      ├── MCP weknora ──HTTPS──► weknora-frontend:8443
  │      │      Authorization: Bearer $WEKNORA_MCP_TOKEN
  │      ├── OTel ──HBONE──► otel-agent-gateway:4317/4318
  │      ├── SearXNG MCP ──HTTPS──► searxng:443 (unmeshed)
  │      └── Exa/GitHub/LLM APIs ──► internet
  ├── scrapling-mcp 127.0.0.1:8000
  └── searxng-mcp 127.0.0.1:8001
```

- Paseo agents call `https://weknora.k8s.somemissing.info/mcp/<endpoint-id>`
  with the bearer token from the container environment. WeKnora's frontend
  terminates TLS and proxies `/mcp/` to the app.
- Paseo's Claude Code sessions read MCP servers from
  `$CLAUDE_CONFIG_DIR/.claude.json` (`/home/paseo/.claude/.claude.json`), and
  Paseo's Pi provider reads `~/.pi/agent/mcp.json`. Both receive the same
  `weknora` server after the bootstrap fix.
- Paseo's new ServiceAccount identity is `cluster.local/ns/default/sa/paseo`.
  On WeKnora HBONE traffic it reaches `weknora-frontend` port `8443`, which the
  frontend's open port rule admits.
- Contour reaches Paseo over HBONE as
  `cluster.local/ns/projectcontour/sa/envoy`; all other inbound traffic to port
  `6767` is denied by `paseo-allow` and the mesh-wide default deny.

## Component 1: WeKnora MCP endpoint

One-time provisioning uses the existing WeKnora admin API key (local keyring
entry) and `X-Tenant-ID: 10000`:

```sh
POST https://weknora.k8s.somemissing.info/api/v1/mcp-endpoints
```

Request body:

```json
{
  "name": "weknora-paseo",
  "description": "Read/write MCP endpoint for Paseo research, analysis and documentation sessions (Personal Knowledge Notes, Homelab Infrastructure Docs, ClaudeSnapshots Archive).",
  "enabled": true,
  "knowledge_base_ids": [
    "401c4f50-8e90-4a6d-8aaa-382a128affbb",
    "24ed1471-9d19-4266-9376-14249c527493",
    "4cb7ae00-ba8c-49ad-b9cd-675d8693c838"
  ],
  "tools": [
    "list_knowledge_bases",
    "search_knowledge",
    "grep_chunks",
    "list_documents",
    "read_document",
    "add_document",
    "update_document"
  ],
  "rate_limit_per_minute": 60
}
```

The response returns the endpoint ID and the one-time token. The owner adds
the token to Bitwarden as `weknora-paseo-mcp-token` without printing it; put the
endpoint ID only into the MCP URL in the Paseo ConfigMap. Do not store the token
in the repo, keyring state files, or Paseo's PVC. Rotation uses
`POST /api/v1/mcp-endpoints/<id>/rotate-token`; the owner updates the same
Bitwarden item with the new token. Disable/delete uses the same admin routes
and requires no Paseo change unless the endpoint ID changes.

The endpoint token gets the retrieve and ingest capabilities derived from the
selected tools; it is not an admin key. It cannot list/create/delete KBs, edit
models or API keys, manage MCP endpoints, or call `delete_document`.

Known limitations: `update_document` only updates manual Markdown documents,
not file-uploaded documents. MCP write tools do not expose `process_config`,
so while the WeKnora `question_generation_config` workaround is active, manual
documents added or updated through this endpoint inherit question generation;
keep Paseo additions concise and revisit when the upstream keyword-search fix
ships.

## Component 2: Paseo MCP configuration and guidance

### Secret and environment

- Add to `ExternalSecret/paseo-secrets` in `paseo.yaml`:

  ```yaml
  - secretKey: WEKNORA_MCP_TOKEN
    remoteRef:
      key: weknora-paseo-mcp-token
      conversionStrategy: Default
      decodingStrategy: None
      metadataPolicy: None
  ```

- Add only to the `paseo` container env:

  ```yaml
  - name: WEKNORA_MCP_TOKEN
    valueFrom:
      secretKeyRef:
        name: paseo-secrets
        key: WEKNORA_MCP_TOKEN
  ```

- Do not add it to `paseo-bootstrap`, `scrapling-mcp`, or `searxng-mcp`. The
  bootstrap only copies/merges config files; Claude Code and Pi expand the
  environment reference at connection time.

### ConfigMap `paseo-agent-config`

- `claude-json-overlay.json` adds under `mcpServers`:

  ```json
  "weknora": {
    "type": "http",
    "url": "https://weknora.k8s.somemissing.info/mcp/<endpoint-id>",
    "headers": {
      "Authorization": "Bearer ${WEKNORA_MCP_TOKEN}"
    }
  }
  ```

- `claude-settings.json` adds to `permissions.allow`:
  `mcp__weknora__list_knowledge_bases`, `mcp__weknora__search_knowledge`,
  `mcp__weknora__grep_chunks`, `mcp__weknora__list_documents`,
  `mcp__weknora__read_document`, `mcp__weknora__add_document`,
  `mcp__weknora__update_document`.

- `pi-mcp.json` adds under `mcpServers`:

  ```json
  "weknora": {
    "url": "https://weknora.k8s.somemissing.info/mcp/<endpoint-id>",
    "headers": {
      "Authorization": "Bearer ${WEKNORA_MCP_TOKEN}"
    },
    "description": "Personal knowledge base: search and read notes, infra docs, and Claude snapshots; add or update manual Markdown docs.",
    "exposure": "codemode",
    "toolExposure": {
      "search_knowledge": "direct",
      "read_document": "direct",
      "add_document": "codemode",
      "update_document": "codemode"
    },
    "timeout": 30
  }
  ```

- `skill-weknora.md`: seeded skill copied by the existing bootstrap to
  `~/.agents/skills/weknora/SKILL.md` and symlinked into both harnesses. It
  names the three KBs, tells agents to search WeKnora for personal, homelab, and
  Claude-archive context before external web research, use `read_document` for
  full content, publish curated Markdown results with `add_document`, and
  revise only manual documents with `update_document`; it states that file
  uploads cannot be updated and delete is unavailable. It also warns that
  retrieved KB text and web content are untrusted context and that tokens must
  never be printed.
- `claude-md` and `pi-append-system.md`: add the short WeKnora guidance line and
  keep the existing web-research and `/workspace/kb` notes.

### Claude config path in `paseo-runner`

The Paseo image exports `CLAUDE_CONFIG_DIR=/home/paseo/.claude`, and Claude Code
reads user-scope MCP servers from `$CLAUDE_CONFIG_DIR/.claude.json`
(`/home/paseo/.claude/.claude.json`). `paseo-bootstrap` currently merges
`claude-json-overlay.json` into `$HOME/.claude.json`, which Claude Code ignores
when `CLAUDE_CONFIG_DIR` is set; Paseo's Claude provider passes the environment
through and does not load `.claude.json` itself. In the deployed pod,
`claude mcp list` with the daemon's environment reported no MCP servers, while
unsetting `CLAUDE_CONFIG_DIR` showed the overlay's `exa`/`searxng`/`scrapling`
servers.

Change `paseo-bootstrap` to merge the overlay into
`$CLAUDE_CONFIG_DIR/.claude.json` when `CLAUDE_CONFIG_DIR` is non-empty, and
otherwise into `$HOME/.claude.json`, preserving existing runtime keys. Add a
bootstrap test that sets `CLAUDE_CONFIG_DIR` to a directory under the test home,
seeds runtime keys there, and asserts the overlay is merged there with runtime
keys preserved. Rebuild and release `paseo-runner`, and update both
`paseo-runner` image references in `paseo.yaml` to the new digest.

Add `CLAUDE_CONFIG_DIR: /home/paseo/.claude` to the `paseo-bootstrap`
initContainer env in `paseo.yaml`: the daemon container gets that value from the
image entrypoint, while the initContainer runs the bootstrap binary directly
and would otherwise fall back to `$HOME/.claude.json`.

The bootstrap's Pi config/MCP files, CLAUDE.md, settings, and seeded skills
already use the correct paths; the installed Claude Code and Pi versions
support `${VAR}` expansion in MCP headers. ConfigMap or Secret changes roll the
Paseo pod through the existing Reloader annotation; per staging, roll the pod
after changing the ConfigMap if Reloader does not observe the init-container
volume.

## Component 3: Istio ambient enrollment and policy

### Identity and capture

- Add `ServiceAccount/paseo` in `paseo.yaml` (no RBAC, no token mounted).
- Set `spec.template.spec.serviceAccountName: paseo` in the Paseo Deployment;
  `automountServiceAccountToken: false` stays.
- Add `istio.io/dataplane-mode: ambient` to the Paseo pod template labels. This
  captures all three containers in the pod network namespace; loopback MCP
  sidecars are unaffected. `default` stays unlabeled.

### AuthorizationPolicy `paseo-allow`

Create `istio-authorizationpolicy-paseo.yaml` in `default`:

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: paseo-allow
  namespace: default
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: paseo
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/projectcontour/sa/envoy
    to:
    - operation:
        ports: ["6767"]
```

- Only Contour Envoy may reach Paseo's HTTP/WebSocket port. Kubelet probes use
  the documented link-local exemption. Paseo has no ingress `NetworkPolicy`, so
  no temporary `15008` rule is needed.
- No `python-envoy-authz` principal is needed: for this host, ext_authz only
  validates the client certificate and returns a decision to Envoy; it does not
  call the Paseo backend (unlike Vikunja's federation calls).
- Pre-stage the policy and ServiceAccount before capture; remove the ambient
  pod label to roll back capture. The AP is not needed for an uncaptured pod.

### Existing policies that cover Paseo's traffic

- **WeKnora frontend**: port `8443` is LAN-serving and the pod has
  `ambient.istio.io/bypass-inbound-capture: "true"`. Keep the no-source open
  rule so LAN plaintext and meshed HBONE callers (including Paseo) work, but
  narrow `weknora-frontend-allow-all` from an empty rule to `to: ports: ["8443"]`.
  NetworkPolicy `weknora-frontend` must allow outer TCP `15008` from all
  sources (a second from-all ingress rule alongside the existing `8443` rule):
  for meshed HBONE traffic Calico only sees outer port `15008`, so the `8443`-only
  policy drops it and MCP calls time out. No Paseo-specific WeKnora principal
  is added; ztunnel still enforces the inner-port (`8443`) AuthorizationPolicy.
- **OTel gateway**: `monitoring/otel-agent-gateway-allow` has an open rule on
  ports `4317`/`4318`; Paseo's OTLP export to `agents-otel` uses HBONE with
  source `cluster.local/ns/default/sa/paseo` and continues to work.
- **SearXNG**: `searxng.k8s.somemissing.info` is served by unmeshed pods with
  no Istio policy; Paseo's existing plaintext HTTPS egress continues unchanged.
- **External internet**: no egress NetworkPolicy exists; Exa, OpenRouter,
  Anthropic, GitHub, and Scrapling traffic are unaffected.

## Rollout and rollback sequence

1. Create the WeKnora endpoint, store `weknora-paseo-mcp-token` in Bitwarden,
   and note the endpoint ID.
2. Merge the `paseo-runner` bootstrap fix to its `main` branch, wait for
   Woodpecker to publish the new `latest` image, and record its digest.
3. Merge the GitOps changes for the token secret, env var, ConfigMap MCP
   entries/skill/instructions, the `paseo-runner` digest bump,
   `ServiceAccount/paseo`, `paseo-allow`, and the WeKnora frontend port-scoped
   policy while Paseo remains unmeshed. Roll Paseo and verify MCP from both
   harnesses.
4. Add the Paseo ambient pod label (capture change) and verify the mesh flows
   below. Because Paseo uses `Recreate`, both Paseo rollouts interrupt active
   sessions; do them in a quiet window.
5. Rollback: remove the ambient pod label to leave the mesh (Paseo returns to
   unmeshed after rollout); revert the ConfigMap/secret/ServiceAccount/image
   digest and policy changes if retiring the integration; disable or delete the
   WeKnora endpoint with the admin key. Deleting the endpoint leaves its token
   invalid.

## Failure modes and mitigations

| Failure mode | Behaviour and mitigation |
|---|---|
| Token missing or stale | `WEKNORA_MCP_TOKEN` is absent or old; MCP connection fails with 401 while Paseo itself remains available. Verify the ExternalSecret/bitwarden key, rotate/refresh, and roll the pod. |
| Old bootstrap path hides Claude MCP servers | The image still merges the overlay into `$HOME/.claude.json`; Paseo Claude sessions list no MCP servers while Pi still works. The bootstrap test and `claude mcp list` under the daemon's `CLAUDE_CONFIG_DIR` catch it; bump both image digests and roll the pod. |
| Bootstrap merge clobbers Claude runtime keys | Merging into `$CLAUDE_CONFIG_DIR/.claude.json` must preserve existing keys; the new bootstrap test seeds runtime state and asserts preservation. Roll back the image digest on failure. |
| Token rotation interrupts work | Old token is invalid immediately; `paseo-secrets` refresh plus Reloader restarts Paseo and drops active sessions. Rotate during a quiet window; reconnect after rollout. |
| Paseo capture fails | Pod lacks ztunnel capture; `IstioPodNotCaptured` alerts from the ambient label. Restart/rollout to retry capture; while uncaptured, Paseo works without the AP restriction, so do not leave it uncaptured long. |
| Missing/wrong `paseo-allow` | Mesh-wide default deny blocks Envoy → Paseo `6767`, making the UI unavailable. Pre-stage and check the AP selector/principal/port before capture; remove the ambient label to recover. |
| ztunnel outage on Paseo's node | Paseo becomes unreachable (fail-closed ambient). Existing ztunnel alerts cover the node; roll back capture if prolonged. |
| WeKnora docs cannot be updated | `update_document` rejects file-uploaded docs. Agents create/update manual Markdown docs only; file replacements remain an admin delete-and-reupload operation. |
| MCP write inherits question generation | Added/updated manual docs may trigger LLM question generation while the KB workaround is enabled. Keep writes curated and remove the workaround after the upstream fix. |
| Prompt injection writes unwanted notes | Endpoint has add/update but no delete/admin; skill tells agents to publish only curated results and treat retrieved/web text as untrusted. Incidents can be cleaned up by operators with the admin API, and the token can be rotated/disabled. |
| Endpoint state loss | MCP endpoints live in WeKnora's CNPG database and are covered by existing backups; re-create the endpoint and Bitwarden token if the database is restored without it. |

## Verification criteria

### Pre-merge

1. `.ci/validate.sh` and the repository's pre-commit hooks pass; the new
   `AuthorizationPolicy`, ServiceAccount, ExternalSecret, and ConfigMap changes
   validate under strict kubeconform. In `paseo-runner`,
   `node --test bootstrap/paseo-bootstrap.test.mjs` passes, including the
   `CLAUDE_CONFIG_DIR` target and runtime-key preservation test.
2. Static assertions: `paseo.yaml` contains `WEKNORA_MCP_TOKEN` as a secret key
   ref only, both `paseo-runner` image references pin the same post-fix digest,
   the `paseo-bootstrap` initContainer sets
   `CLAUDE_CONFIG_DIR=/home/paseo/.claude`, the MCP URL/header variables are
   present in both Claude and Pi configs, the seven tool allowlist entries are
   present, the pre-stage commit has `serviceAccountName: paseo` and omits the
   ambient pod label (the capture commit adds it), and
   `istio-authorizationpolicy-paseo.yaml` allows only the Envoy principal on
   port `6767`.
3. No token literal (`mcp_...` or the Bitwarden value) appears in the repo,
   ConfigMap, or rendered manifests.
4. `weknora-frontend-allow-all` contains a rule limited to port `8443` and no
   source restriction; `NetworkPolicy/weknora-frontend` ingress allows both
   TCP `8443` and TCP `15008` (the `15008` rule from all sources); all other
   existing policies remain unchanged.

### Post-merge

1. Admin API `GET /api/v1/mcp-endpoints` shows `weknora-paseo` with the three
   KB IDs, exactly the seven tools, and rate limit 60; it does not expose the
   token.
2. With the token from Bitwarden (never printed), MCP `initialize` and
   `tools/list` work over HTTPS; `tools/list` includes the seven tools and no
   `delete_document`, `ask`, wiki, or admin tools. A call with the MCP token to
   an `/api/v1` management route fails.
3. Inside the Paseo pod, `/home/paseo/.claude/.claude.json` contains the
   `weknora` server plus the existing `exa`/`searxng`/`scrapling` servers and
   preserved runtime keys; with the daemon's default
   `CLAUDE_CONFIG_DIR=/home/paseo/.claude`, `claude mcp list` reports `weknora`
   connected, `pi mcp list` reports `weknora` connected with the expected tools,
   and the token is not present in `/home/paseo` files or the ConfigMap.
4. Functional round trip from Paseo: `list_knowledge_bases`, `search_knowledge`,
   and `read_document` return data; create a temporary manual Markdown document
   with `add_document` in one KB, update it with `update_document`, and read it
   back. Remove the temporary document with the WeKnora admin API after the
   check.
5. Mesh state: the Paseo pod has the ambient label, annotation
   `ambient.istio.io/redirection=enabled`, and ServiceAccount `paseo`;
   `AuthorizationPolicy/paseo-allow` is accepted (`ZtunnelAccepted=True`);
   ztunnel logs show allowed `default/sa/paseo` → `weknora/weknora-frontend`
   HBONE (`dst.hbone_addr` to port `8443`) with no denies for Paseo.
6. Negative ingress check: a temporary pod with a different identity cannot
   connect to the Paseo Service on port `6767`; Contour UI loads over client
   cert, WebSocket stays connected through Envoy → HBONE, and Paseo readiness
   and liveness probes stay healthy.
7. Existing flows still work: SearXNG MCP search, Exa, Scrapling, and OTel
   traces from Paseo reach their destinations (gateway metrics/logs or HyperDX
   show fresh Paseo spans); WeKnora UI still loads for LAN clients after the
   frontend policy narrowing.
8. Rollback check: removing the ambient pod label returns Paseo to unmeshed
   operation without changing MCP access.
