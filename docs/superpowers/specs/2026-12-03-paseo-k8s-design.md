# Paseo Web-Research Agent Environment on `vmubtkube-a` — Design

> **Update 2026-12-20:** the `rustfs-config/` Kustomize layout and per-bucket
> VolSync RBAC/SecretStore flow described here were superseded by the local
> Helm chart whose `values.yaml` `consumers` list renders both the vmubthh01
> OpenTofu config and shared VolSync RBAC/`SecretStore/volsync-s3-creds`; see
> `rustfs-config/README.md`.

Status: implemented (2026-12-13); later WeKnora MCP and ambient-enrollment changes are in `2026-12-23-paseo-weknora-design.md`.

## Purpose

Deploy a persistent, internet-accessible **Paseo** daemon and bundled Web UI on
`vmubtkube-a` (`https://paseo.apps.somemissing.info`) tailored for web research.
The deployment runs **Claude Code** (using a personal Claude subscription) and
**Pi** (using OpenCode Go and OpenRouter) with shared skills, a unified
Exa + SearXNG + Scrapling MCP web-research stack, OpenTelemetry export to
`agents-otel.k8s.somemissing.info`, and a git-synced persistent knowledge base.

### Out of scope (initial deployment)

- Credential/login federation in `python-envoy-authz` (mTLS sits in front of
  Paseo's own password authentication).
- Self-hosting `getpaseo/paseo-relay` or `getpaseo/hub` (direct HTTPS/WebSocket
  through Contour mTLS; `PASEO_RELAY_ENABLED=false`).
- LAN-only `paseo.k8s.somemissing.info` endpoint (can be added later as an
  additional `HTTPProxy` and `PASEO_HOSTNAMES` entry).
- Kubernetes API access from inside the pod (`automountServiceAccountToken: false`).
- Multi-user or multi-replica operation (single-user personal deployment;
  required for Claude subscription ToS compliance per
  `claude-code-k8s-subscription-tos.md`).

## Decisions

| Area | Choice |
|---|---|
| Workload | Single-replica `Deployment` (`paseo`) in namespace `default`, `strategy: Recreate`, `automountServiceAccountToken: false` |
| Exposure | `https://paseo.apps.somemissing.info` via Contour `HTTPProxy` with mandatory client-cert mTLS (`ca-ha-homelab-somemissing-info-tls`, `optionalClientCertificate: false`) and `projectcontour/python-envoy-authz`, `enableWebsockets: true`, `timeoutPolicy.response: 24h` |
| Daemon auth & relay | `PASEO_PASSWORD` from Bitwarden (`ExternalSecret`), `PASEO_HOSTNAMES=paseo.apps.somemissing.info`, `PASEO_WEB_UI_ENABLED=true`, `PASEO_RELAY_ENABLED=false` |
| Custom image repo | Private GitHub repo `nijave/paseo-runner` (authored cleanly for future public release — no homelab hostnames or secrets baked in), built on Woodpecker via `buildkitd.woodpecker.svc.cluster.local:1234`, pushed to `registry.apps.nickv.me` |
| Images | `registry.apps.nickv.me/nijave/paseo-runner:latest` (digest-pinned, from `ghcr.io/getpaseo/paseo:0.19.0`), `registry.apps.nickv.me/nijave/searxng-mcp:latest` (digest-pinned, from `python:3.12-slim`), and upstream `ghcr.io/d4vinci/scrapling:v0.5.2` |
| Agents | Claude Code (`@anthropic-ai/claude-code`, `CLAUDE_CODE_OAUTH_TOKEN` via `claude setup-token`) and Pi (`@earendil-works/pi-coding-agent` + `@amaster.ai/pi-telemetry`, `OPENROUTER_API_KEY` + `OPENCODE_GO_API_KEY`) |
| MCP topology | Exa remote Streamable HTTP (`https://mcp.exa.ai/mcp`), Scrapling loopback sidecar (`http://127.0.0.1:8000/mcp`), SearXNG MCP loopback sidecar (`http://127.0.0.1:8001/mcp`) talking to `https://searxng.k8s.somemissing.info` |
| Skills | Canonical `/home/paseo/.agents/skills` (wired from KB repo if present, with seeded web-research defaults), symlinked into `/home/paseo/.claude/skills` and `/home/paseo/.pi/agent/skills` |
| Telemetry | Claude Code OTLP gRPC → `https://agents-otel.k8s.somemissing.info:4317`; Pi `@amaster.ai/pi-telemetry` OTLP HTTP → `https://agents-otel.k8s.somemissing.info:4318` |
| Persistence | Single `25Gi` `ReadWriteOncePod` PVC (`paseo-data`, `zfs-generic-iscsi-csi`, `Prune=confirm`), mounted via `subPath` at `/home/paseo` (`home`) and `/workspace` (`workspace`); backed up every 30m by VolSync (`volsync-paseo`) |
| KB storage | Persistent `/workspace/kb` directory on `paseo-data` PVC (backed up every 30m by VolSync); optional git repo clone (`KB_GIT_REPO_URL` / `KB_GIT_SSH_KEY`) deferred until needed |
| VolSync bucket | Declarative `"volsync-paseo"` consumer in `rustfs-config/tofu-vmubthh01/consumers.tf` (managed by `application.rustfs-config.yaml`), writing per-bucket credentials to `Secret/s3-volsync-paseo` in `default` via `paseo-rustfs-secret-writer` RBAC |
| Secret & config reload | `ExternalSecret` `paseo-secrets` (Bitwarden via `ClusterSecretStore/default`), existing `searxng-bearer-token` Secret in `default`, plus `reloader.stakater.com/auto: "true"` |
| Dependency updates | Renovate in `nijave/paseo-runner` bumps base images, npm CLIs, and Python deps; Renovate in `vmubtkube-a` tracks `paseo-runner` and `searxng-mcp` digests via `datasource=custom.private-registry` and upstream `scrapling` via `kubernetes` |

## Architecture and Data Flow

```text
Browser (mobile / desktop, client cert)
  │ HTTPS + WebSocket (mTLS)
  ▼
Contour / Envoy (paseo.apps.somemissing.info)
  ├─ client cert + CRL check via python-envoy-authz (projectcontour)
  ▼ HTTP + WebSocket (port 6767)
Service: paseo (ClusterIP, default)
  ▼
Pod: paseo (default, strategy: Recreate, automountServiceAccountToken: false)
  ├── initContainer: paseo-bootstrap (uid 1000)
  │     ├─ merges ConfigMap agent/MCP/OTel settings into /home/paseo
  │     ├─ writes git SSH deploy key (0600) + gitconfig
  │     ├─ clones private KB repo to /workspace/kb if absent
  │     └─ wires ~/.agents/skills symlinks for Claude Code and Pi
  │
  ├── container: paseo (paseo-runner, uid 1000, :6767)
  │     ├─ serves Paseo daemon + bundled Web UI
  │     ├─ spawns `claude` (Claude Code) and `pi` (Pi) in /workspace
  │     ├─ MCP: Exa ───────────► https://mcp.exa.ai/mcp
  │     ├─ MCP: Scrapling ─────► http://127.0.0.1:8000/mcp
  │     ├─ MCP: SearXNG ───────► http://127.0.0.1:8001/mcp
  │     └─ OTel: Claude :4317 / Pi :4318 ──► agents-otel.k8s.somemissing.info
  │
  ├── sidecar: scrapling-mcp (ghcr.io/d4vinci/scrapling:v0.5.2, 127.0.0.1:8000)
  │     └─ headless Patchright Chromium + HTTP fetchers (own 2Gi RAM limit + 512Mi /dev/shm)
  │
  └── sidecar: searxng-mcp (registry.apps.nickv.me/nijave/searxng-mcp, 127.0.0.1:8001)
        └─ HTTPS + Bearer token (searxng-bearer-token) ──► https://searxng.k8s.somemissing.info
```

### Why namespace `default`

`ca-ha-homelab-somemissing-info-tls` (used by Contour `HTTPProxy` `clientValidation`)
and `searxng-bearer-token` (mittwald-generated bearer secret for SearXNG) both
already live in `default`, alongside other single-instance user apps
(`searxng.yaml`, `mumble.yaml`, `vikunja.yaml`, `proxy_vikunja_apps_somemissing_info.yaml`).
Placing `paseo` in `default` avoids cross-namespace secret mirroring and matches
the repository's layout for app manifests.

### Why loopback sidecars for Scrapling and SearXNG MCP

- **Isolation of failure and updates:** `ghcr.io/d4vinci/scrapling` ships
  Patchright Chromium and OS browser dependencies (~1.5 GB). Running it as a
  separate sidecar keeps `paseo-runner` small and fast to rebuild, lets
  Renovate bump Scrapling independently, and confines browser OOMs to the
  sidecar container rather than terminating Paseo or active agent sessions.
- **No cluster-network exposure:** Both `scrapling-mcp` (`127.0.0.1:8000`) and
  `searxng-mcp` (`127.0.0.1:8001`) bind strictly to pod loopback, so neither
  accepts traffic from other pods in the cluster and neither requires
  extra internal TLS or bearer-token plumbing between containers in the same pod.
- **No duplicate per-session MCP processes:** Both Claude Code and Pi connect
  over Streamable HTTP to the single long-lived sidecar processes instead of
  spawning fresh Python/browser processes for every agent session.

## Component 1: Custom Image Repository (`nijave/paseo-runner`)

A dedicated private GitHub repository (`nijave/paseo-runner`) built cleanly with
no homelab-specific hostnames, credentials, or internal URLs so it can be made
public later without history scrubbing.

### Repository structure

```text
paseo-runner/
├── Dockerfile                  # Paseo + Claude Code + Pi + research CLI tools
├── searxng-mcp/
│   ├── Dockerfile              # Thin Python image for SearXNG Streamable HTTP MCP
│   ├── server.py               # Env-var + Streamable HTTP capable SearXNG MCP
│   ├── requirements.txt        # Pinned Python dependencies (no desktop keyring)
│   └── test_server.py          # Unit tests for env config, auth header, highlights
├── .woodpecker.yaml            # Buildkit build, smoke test, push to registry.apps.nickv.me
├── renovate.json               # Automated PRs for base images, npm CLIs, Python deps
└── README.md
```

### `Dockerfile` (`paseo-runner`)

- Base: pinned `ghcr.io/getpaseo/paseo:0.19.0` (multi-arch `node:22-bookworm-slim`
  base with `tini`, `bash`, `curl`, `git`, `openssh-client`, `procps`, and `paseo`
  user `1000:1000`).
- Installs system packages: `ripgrep`, `jq`, `gh` (GitHub CLI), `ca-certificates`.
- Installs pinned global npm packages (Renovate-managed):
  - `@anthropic-ai/claude-code@2.1.336` (`claude`)
  - `@earendil-works/pi-coding-agent@1.8.0` (`pi`)
  - `@amaster.ai/pi-telemetry@0.1.46` (installed globally and referenced by
    local path/package in Pi's `settings.json` so Pi loads telemetry without
    hitting npm on pod start)
- Keeps the upstream entrypoint (`/usr/bin/tini -- /usr/local/bin/paseo-docker-entrypoint`).
  Because the pod runs with `runAsNonRoot: true`, `runAsUser: 1000`,
  `runAsGroup: 1000`, `fsGroup: 1000`, the entrypoint skips `gosu`/`chown` and
  launches `node /etc/paseo-server-entry` directly as `paseo`.

### `searxng-mcp/server.py` and `searxng-mcp/Dockerfile`

Adapts the existing workstation `~/.local/lib/searxng-mcp/server.py` for
containerized Streamable HTTP operation:

- Reads configuration from environment variables (with clean startup errors if
  missing):
  - `SEARXNG_URL` (required, e.g. `https://searxng.k8s.somemissing.info`)
  - `SEARXNG_BEARER_TOKEN` (required; replaces desktop `keyring` lookup, dropping
    `keyring`, `secretstorage`, and `jeepney` from `requirements.txt`)
  - `MCP_TRANSPORT` (default `streamable-http`; also supports `stdio` for reuse)
  - `MCP_HOST` (default `127.0.0.1`), `MCP_PORT` (default `8001`)
- Instantiates `FastMCP("searxng", host=MCP_HOST, port=MCP_PORT)` and runs
  `mcp.run(transport=MCP_TRANSPORT)`, serving Streamable HTTP at `/mcp`.
- Retains the existing `search(query, max_results, categories, time_range, fetch_top)`
  and `fetch(urls, max_chars, start_char)` tools, parallel `trafilatura` +
  `html2text` extraction, and query-relevant highlight scoring.
- `searxng-mcp/Dockerfile`: `python:3.12-slim`, non-root user `1000:1000`,
  installs pinned `requirements.txt`, `ENTRYPOINT ["python", "/app/server.py"]`.

### Woodpecker CI & Renovate in `nijave/paseo-runner`

- Matches the cluster's rootless BuildKit pattern (`moby/buildkit:v0.32.0` with
  `BUILDKIT_HOST=tcp://buildkitd.woodpecker.svc.cluster.local:1234`, no
  `docker.sock`, no privileged pods).
- **On PRs (`event: pull_request`):**
  - Runs `pytest searxng-mcp/test_server.py`.
  - Runs `buildctl build` for both Dockerfiles without pushing (`--output type=cacheonly`
    or image export smoke test), plus a container smoke check verifying
    `claude --version`, `pi --version`, `rg --version`, `jq --version`,
    `gh --version`, and `node --check "$(cat /etc/paseo-server-entry)"`.
- **On `main` push and manual runs:**
  - Builds and pushes:
    - `registry.apps.nickv.me/nijave/paseo-runner:$SHORT_SHA` and `:latest`
    - `registry.apps.nickv.me/nijave/searxng-mcp:$SHORT_SHA` and `:latest`
  - Unauthenticated in-cluster push to `registry.apps.nickv.me` (same as
    `democratic-csi`).
- **`renovate.json` in `nijave/paseo-runner`:**
  - Tracks `dockerfile` (`ghcr.io/getpaseo/paseo`, `python`), `pip_requirements`
    (`searxng-mcp/requirements.txt`), `custom.regex` for pinned npm CLIs in
    `Dockerfile` (`@anthropic-ai/claude-code`, `@earendil-works/pi-coding-agent`,
    `@amaster.ai/pi-telemetry`) and `moby/buildkit` in `.woodpecker.yaml`.

## Component 2: Kubernetes Manifests (`vmubtkube-a`)

Two root-level files (applied by `application.vmubtkube-a.yaml`), plus updates
to `renovate.json`:

1. `paseo.yaml` — `ExternalSecret` (`paseo-secrets`, `restic-repo-paseo`),
   least-privilege RBAC (`paseo-rustfs-secret-writer` for `s3-volsync-paseo`
   and `paseo-s3-reader` + `SecretStore/paseo-s3-creds`),
   `PersistentVolumeClaim`, VolSync `ReplicationSource`, `ConfigMap`
   (`paseo-agent-config`), `Deployment` (`paseo`), and `Service` (`paseo`).
2. `proxy_paseo_apps_somemissing_info.yaml` — `Certificate` and Contour
   `HTTPProxy` (matching `proxy_vikunja_apps_somemissing_info.yaml` and
   `proxy_homeassistant.yaml`).
3. `renovate.json` — `custom.private-registry` packageRules for
   `registry.apps.nickv.me/nijave/paseo-runner` and
   `registry.apps.nickv.me/nijave/searxng-mcp`, plus disabling duplicate
   `kubernetes` manager tracking for both self-built repos.

### Exposure & mTLS (`proxy_paseo_apps_somemissing_info.yaml`)

- `Certificate` `paseo-apps-somemissing-info-cert` in `default`, issuer
  `cert-manager-webhook-dnsimple-production`, `commonName`/`dnsNames`:
  `paseo.apps.somemissing.info`, `secretName: paseo-apps-somemissing-info-tls`.
- `HTTPProxy` `paseo-apps-somemissing-info` in `default`:
  - `virtualhost.fqdn: paseo.apps.somemissing.info`
  - `virtualhost.tls.secretName: paseo-apps-somemissing-info-tls`
  - `virtualhost.tls.clientValidation`:
    - `caSecret: ca-ha-homelab-somemissing-info-tls`
    - `optionalClientCertificate: false` (requests without a valid client cert
      fail TLS handshake before reaching Envoy routing)
  - `virtualhost.authorization.extensionRef`: `projectcontour/python-envoy-authz`
    (validates client cert against CA and CRL; no host-specific federation
    config needed)
  - Single route (`prefix: /`) to `Service` `paseo:6767` with
    `enableWebsockets: true` and `timeoutPolicy.response: 24h`.

### Pod & Containers (`paseo.yaml`)

- `Deployment` `paseo` in `default`:
  - Annotation: `reloader.stakater.com/auto: "true"`
  - `replicas: 1`, `strategy: { type: Recreate }`
  - `automountServiceAccountToken: false`
  - Pod `securityContext`: `fsGroup: 1000`, `fsGroupChangePolicy: OnRootMismatch`
  - Container `securityContext`: `runAsNonRoot: true`, `runAsUser: 1000`,
    `runAsGroup: 1000`, `allowPrivilegeEscalation: false` on `paseo-bootstrap`,
    `paseo`, and `searxng-mcp`. `scrapling-mcp` sets `runAsNonRoot: false`,
    `runAsUser: 0`, `allowPrivilegeEscalation: false`, `capabilities: { drop: ["ALL"] }`
    because upstream `ghcr.io/d4vinci/scrapling:v0.5.2` installs Patchright
    Chromium under `/root/.cache/ms-playwright`; it mounts neither `/home/paseo`
    nor `/workspace` and has no access to application secrets.
- **Container `paseo`:**
  - Image: `registry.apps.nickv.me/nijave/paseo-runner:latest` pinned by digest
    once built by Woodpecker CI (with `# renovate: datasource=custom.private-registry depName=registry.apps.nickv.me/nijave/paseo-runner`)
  - Env:
    - `HOME=/home/paseo`, `PASEO_HOME=/home/paseo/.paseo`, `PASEO_LISTEN=0.0.0.0:6767`
    - `PASEO_WEB_UI_ENABLED=true`, `PASEO_RELAY_ENABLED=false`
    - `PASEO_HOSTNAMES=paseo.apps.somemissing.info`
    - `PASEO_LOG_FORMAT=json`, `PASEO_LOG_LEVEL=info`
    - `ENABLE_CLAUDEAI_MCP_SERVERS=false`
    - `OTEL_RESOURCE_ATTRIBUTES=host.name=paseo,deployment.environment=k8s`
    - From `Secret/paseo-secrets`: `PASEO_PASSWORD`, `CLAUDE_CODE_OAUTH_TOKEN`,
      `OPENROUTER_API_KEY`, `OPENCODE_GO_API_KEY`
  - Probes: `readinessProbe` and `livenessProbe` on `HTTP GET /api/health:6767`
    (`initialDelaySeconds: 10` / `30`, `periodSeconds: 15`, `timeoutSeconds: 5`).
  - Volume mounts: `paseo-data` (`subPath: home` → `/home/paseo`,
    `subPath: workspace` → `/workspace`), plus `/tmp` `emptyDir`.
  - Resources: requests `250m` CPU / `512Mi` RAM, limits `2` CPU / `3Gi` RAM.
- **Sidecar `scrapling-mcp`:**
  - Image: `ghcr.io/d4vinci/scrapling:v0.5.2` (pinned, Renovate `kubernetes` managed)
  - Command/args: `["uv", "run", "scrapling", "mcp", "--http", "--host", "127.0.0.1", "--port", "8000", "--no-auth"]`
  - Volume mount: `dshm` (`emptyDir: { medium: Memory, sizeLimit: 512Mi }`) → `/dev/shm`
    so Chromium does not crash on k8s's default `64Mi` `/dev/shm`.
  - Readiness probe: `tcpSocket` on port `8000` (`initialDelaySeconds: 5`, `periodSeconds: 15`).
  - Resources: requests `100m` CPU / `256Mi` RAM, limits `1` CPU / `2Gi` RAM.
- **Sidecar `searxng-mcp`:**
  - Image: `registry.apps.nickv.me/nijave/searxng-mcp:latest` pinned by digest
    once built by Woodpecker CI (with `# renovate: datasource=custom.private-registry depName=registry.apps.nickv.me/nijave/searxng-mcp`)
  - Env:
    - `SEARXNG_URL=https://searxng.k8s.somemissing.info`
    - `SEARXNG_BEARER_TOKEN` from `Secret/searxng-bearer-token` (key `token`)
    - `MCP_TRANSPORT=streamable-http`, `MCP_HOST=127.0.0.1`, `MCP_PORT=8001`
  - Readiness probe: `tcpSocket` on port `8001` (`initialDelaySeconds: 3`, `periodSeconds: 15`).
  - Resources: requests `25m` CPU / `64Mi` RAM, limits `250m` CPU / `256Mi` RAM.

## Component 3: Agents, MCP Config, Skills, Telemetry, and KB Sync

### Bootstrap initContainer (`paseo-bootstrap`)

Runs `paseo-runner` as `uid/gid 1000` with `paseo-data` (`home` and `workspace`),
`ConfigMap/paseo-agent-config` (read-only), and `Secret/paseo-secrets` mounted.
Executes an idempotent Node/bash bootstrap script from `paseo-agent-config`:

1. **Claude Code configuration (`/home/paseo/.claude/settings.json`, `/home/paseo/.claude.json`, `/home/paseo/.claude/CLAUDE.md`):**
   - Writes `/home/paseo/.claude/settings.json` with:
     - `env`: `DISABLE_TELEMETRY=1`, `DISABLE_FEEDBACK_COMMAND=1`,
       `CLAUDE_CODE_ENABLE_TELEMETRY=1`, `CLAUDE_CODE_ENHANCED_TELEMETRY_BETA=1`,
       `CLAUDE_CODE_PROPAGATE_TRACEPARENT=1`, `OTEL_LOGS_EXPORTER=otlp`,
       `OTEL_METRICS_EXPORTER=otlp`, `OTEL_TRACES_EXPORTER=otlp`,
       `OTEL_EXPORTER_OTLP_PROTOCOL=grpc`,
       `OTEL_EXPORTER_OTLP_ENDPOINT=https://agents-otel.k8s.somemissing.info:4317`.
     - `permissions.deny`: `["WebSearch", "WebFetch"]`.
     - `permissions.allow`: `mcp__exa__*`, `mcp__searxng__*`, `mcp__scrapling__*`
       (explicit tool allowlist matching `claude-code/setup.md`).
   - Deep-merges `mcpServers` (`exa`, `searxng`, `scrapling`, all Streamable HTTP)
     and `hasCompletedOnboarding: true` into `/home/paseo/.claude.json` while
     preserving existing runtime state (project trust, history metadata).
   - Writes `/home/paseo/.claude/CLAUDE.md` directing Claude Code to invoke the
     `web-research` skill before web searches/fetches and to write persistent
     research notes in `/workspace/kb`.
2. **Pi configuration (`/home/paseo/.pi/agent/settings.json`, `models.json`, `mcp.json`, `APPEND_SYSTEM.md`):**
   - Writes `settings.json`:
     - `defaultProvider: "opencode-go"`, `defaultModel: "deepseek-v4.1-flash"`
     - `retry` and `compaction.reserveTokens: 32768`
     - `packages`: reference to preinstalled `@amaster.ai/pi-telemetry`
     - `pi-telemetry`: `{ "serviceName": "pi", "otel": { "enabled": true, "endpoint": "https://agents-otel.k8s.somemissing.info:4318" } }`
   - Writes `models.json`:
     - `opencode-go` with `"apiKey": "${OPENCODE_GO_API_KEY}"` and `modelOverrides`
       for `deepseek-v4.1-flash` and `glm-5.3-flash`.
     - `openrouter` with `"apiKey": "${OPENROUTER_API_KEY}"` and `modelOverrides`
       for `z-ai/glm-5.3-flash` and `deepseek/deepseek-v4.1-flash`.
   - Writes `mcp.json` using Pi's native Streamable HTTP schema:
     ```json
     {
       "mcpServers": {
         "exa": { "url": "https://mcp.exa.ai/mcp" },
         "searxng": { "url": "http://127.0.0.1:8001/mcp" },
         "scrapling": { "url": "http://127.0.0.1:8000/mcp" }
       }
     }
     ```
   - Writes `APPEND_SYSTEM.md` with the same web-research skill pointer and
     `/workspace/kb` note convention.
3. **Git-synced KB (`/workspace/kb`):**
   - Writes `/home/paseo/.ssh/id_ed25519` (`0600`) from `KB_GIT_SSH_KEY`, sets
     `GIT_SSH_COMMAND` / `~/.ssh/config` with `github.com` host key pinned in
     `known_hosts` (no blind `StrictHostKeyChecking=no`), and configures git
     `user.name` / `user.email`.
   - If `/workspace/kb/.git` does not exist and `KB_GIT_REPO_URL` is non-empty,
     clones `KB_GIT_REPO_URL` into `/workspace/kb`.
   - If `/workspace/kb/.git` already exists, leaves the working tree untouched
     so local edits or unpushed commits are never overwritten. Syncing back and
     forth with the workstation happens via explicit `git pull` / `git commit`
     / `git push` from agents or Paseo's terminal.
4. **Shared skills wiring:**
   - Creates `/home/paseo/.agents/skills`.
   - Seeds default web-research skills (`web-research`, `reddit-research`,
     `hacker-news-api`) from `ConfigMap/paseo-agent-config` when not overridden
     by `/workspace/kb/skills/<name>`. If `/workspace/kb/skills` exists, links
     every skill directory inside it into `/home/paseo/.agents/skills/<name>` so
     adding/updating skills in the KB repo propagates on restart.
   - Symlinks every skill in `/home/paseo/.agents/skills/*` into both
     `/home/paseo/.claude/skills/` and `/home/paseo/.pi/agent/skills/` (matching
     `common/delegation.md`).

### Persistence, Backups, and Secrets

- **PVC (`paseo-data`):** `25Gi`, `ReadWriteOncePod`, default storage class
  (`zfs-generic-iscsi-csi`), annotation `argocd.argoproj.io/sync-options: Prune=confirm`.
- **VolSync (`ReplicationSource` `paseo-data`):**
  - `ExternalSecret` `restic-repo-paseo` targeting
    `s3:https://vmubthh01.s.nickv.me:/volsync-paseo`, pulling
    `RESTIC_PASSWORD` from Bitwarden (`volsync-restic-password-1` via
    `ClusterSecretStore/default`) and per-bucket `AWS_ACCESS_KEY_ID` /
    `AWS_SECRET_ACCESS_KEY` from `Secret/s3-volsync-paseo` via
    `SecretStore/paseo-s3-creds`.
  - Schedule `*/30 * * * *`, `copyMethod: Clone`,
    `storageClassName: zfs-generic-iscsi-csi-ephemeral`,
    `cacheStorageClassName: zfs-generic-iscsi-csi-ephemeral`,
    `moverSecurityContext: { runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000 }`,
    retention `hourly: 6, daily: 5, weekly: 4, monthly: 3`.
- **Application secrets (`ExternalSecret` `paseo-secrets`):**
  - Pulls from `ClusterSecretStore/default` (Bitwarden Secrets Manager) with
    `refreshInterval: 300s`:
    - `paseo-password` → `PASEO_PASSWORD`
    - `paseo-claude-oauth-token` → `CLAUDE_CODE_OAUTH_TOKEN`
    - `paseo-openrouter-api-key` → `OPENROUTER_API_KEY`
    - `paseo-opencode-go-api-key` → `OPENCODE_GO_API_KEY`
  - Prerequisite operator step: populate those four Bitwarden items.
    `rustfs-config/tofu-vmubthh01/consumers.tf` declaratively provisions the
    `volsync-paseo` S3 bucket, dedicated `readwrite` IAM user/policy, and
    `Secret/s3-volsync-paseo` in `default` (using the scoped
    `paseo-rustfs-secret-writer` Role/RoleBinding in `paseo.yaml`). Git-based KB
    sync (`KB_GIT_SSH_KEY`, `KB_GIT_REPO_URL`) is supported by
    `paseo-bootstrap` and deferred for now.

## Failure Modes and Mitigations

| Failure mode | Behaviour & mitigation |
|---|---|
| Scrapling browser OOM or Chromium crash | Contained to `scrapling-mcp` (`2Gi` limit, `512Mi` `/dev/shm`). Kubernetes restarts only the sidecar; Paseo and active Claude/Pi sessions stay alive and can fall back to `exa` / `searxng` fetch while it restarts. |
| RWO PVC lock contention on rollout | `strategy: Recreate` + `ReadWriteOncePod` ensures the outgoing pod terminates and detaches the iSCSI volume before the replacement starts. |
| Claude subscription OAuth token expiry (1 year) | Active sessions finish; new sessions surface an auth error. Rotating `paseo-claude-oauth-token` in Bitwarden updates `paseo-secrets` within 5m and Reloader rolls the pod. |
| Unpushed research notes in `/workspace/kb` during pod restart | `paseo-bootstrap` only clones when `/workspace/kb/.git` is absent and never runs `git reset` or `git checkout --`. Notes survive restarts on `paseo-data` and are backed up every 30m by VolSync. |
| `403 Host not allowed` or idle WebSocket drops | `PASEO_HOSTNAMES=paseo.apps.somemissing.info` satisfies Paseo's Host allowlist; Contour sets `enableWebsockets: true` and `timeoutPolicy.response: 24h`. |
| Unauthenticated cluster access to MCP sidecars | Both `scrapling-mcp` and `searxng-mcp` bind to `127.0.0.1` only; `paseo` itself requires `PASEO_PASSWORD` even from inside the cluster. |
| Claude Code onboarding prompt blocking headless sessions | `paseo-bootstrap` sets `hasCompletedOnboarding: true` in `/home/paseo/.claude.json` while preserving other runtime fields. |
| Scrapling HTTP refusal without auth flag | Explicitly passes `--no-auth` alongside `--host 127.0.0.1`, avoiding Scrapling v0.5.2's default refusal to start HTTP transport without a token. |
| Scrapling non-root `/root/.cache/ms-playwright` access failure | `scrapling-mcp` runs as uid 0 with `capabilities.drop: ["ALL"]`, `allowPrivilegeEscalation: false`, and zero workspace/secret mounts, while `paseo`, `paseo-bootstrap`, and `searxng-mcp` enforce `runAsNonRoot: true` (uid 1000). |

## Verification and Testing

### 1. `nijave/paseo-runner` CI (Woodpecker)
- Unit tests (`pytest searxng-mcp/test_server.py`) verify `SEARXNG_URL` and
  `SEARXNG_BEARER_TOKEN` env-var handling, missing-env failure, Bearer header
  injection, and Streamable HTTP config.
- Image build and smoke checks verify `claude --version`, `pi --version`,
  `rg --version`, `jq --version`, `gh --version`, `@amaster.ai/pi-telemetry`
  loadability, and `node --check` on `/etc/paseo-server-entry`.

### 2. `vmubtkube-a` validation (pre-commit + Woodpecker)
- `.ci/validate.sh` passes (`kubeconform` strict + `pluto`) on `paseo.yaml` and
  `proxy_paseo_apps_somemissing_info.yaml`.
- `renovate.json` validates as valid JSON and passes Renovate config check.

### 3. Post-deploy live cluster verification
- `kubectl -n default get pod -l app.kubernetes.io/name=paseo` shows `3/3 Running`
  and `paseo-bootstrap` completed cleanly.
- External mTLS check: `curl -I https://paseo.apps.somemissing.info` fails TLS
  handshake without a client certificate; with a valid client certificate it
  returns HTTP 200 for the bundled Paseo Web UI.
- Web UI check: opening `https://paseo.apps.somemissing.info` in a browser with
  client cert and entering `PASEO_PASSWORD` connects over WebSocket and lists
  both **Claude** and **Pi** as available providers.
- MCP check:
  - Inside pod (`kubectl exec -c paseo`): `pi mcp list` shows `exa`, `searxng`,
    and `scrapling` connected with tools discovered.
  - Run one web-research prompt in **Claude Code** and one in **Pi** exercising
    search (Exa/SearXNG) and fetch (Scrapling), confirming `WebSearch`/`WebFetch`
    remain blocked in Claude Code.
- Telemetry check: query HyperDX/ClickHouse (`otel.otel_traces` / `otel.otel_logs`)
  for `host.name = 'paseo'` (Claude Code) and `service.name = 'pi'` to confirm
  ingestion via `agents-otel.k8s.somemissing.info`.
- Persistence & KB check: create/commit/push a test note in `/workspace/kb`,
  delete the `paseo` pod to force recreation, and confirm the note, daemon
  identity, and session history persist; confirm `ReplicationSource/paseo-data`
  completes a backup snapshot.
