# Papra (private document archive) — design

Status: implemented (2026-12-03).

## Purpose

Deploy [Papra](https://github.com/papra-hq/papra) as a private, all-local document archive on `vmubtkube-a` using the [HelmForge `papra` chart](https://github.com/helmforgedev/charts/tree/main/charts/papra). The goal is a strong balance of OCR accuracy and minimal operating cost by keeping storage and extraction local (`docling` with built-in `internal` Tesseract fallback), protecting the public HTTPS/443 entrypoint with homelab mTLS, and backing up all application state to `vmubthh01.s.nickv.me` via VolSync.

### Out of scope (deferred follow-ups)

- **mTLS → OIDC federation via `python-envoy-authz`.** Initial deployment requires a homelab client cert at Contour followed by Papra's normal login. Adding federation later removes the second login step by: (1) adding a Papra provider to `nijave/python-envoy-authz`, (2) injecting `AUTH_PROVIDERS_CUSTOMS` via `envFrom` Secret (chart `extraEnv` intentionally forbids `AUTH_*`), (3) setting `server.trustedCaSecret: k8s-ca`, and (4) adding NetworkPolicy egress to `projectcontour/python-envoy-authz:5001`.
- **Mistral OCR and AI auto-tagging.** Cloud OCR (`mistral-ocr`) and LLM auto-tagging (`AI_IS_ENABLED=true`) stay off initially to keep cost at zero and documents local. If Docling's accuracy on specific scans is unsatisfactory, adding Mistral later is a small follow-up: sync `MISTRAL_API_KEY` from Bitwarden via `ExternalSecret`, switch `CONTENT_EXTRACTION_STRATEGY=mistral-ocr,docling,internal` (and optionally enable `AI_IS_ENABLED=true`), and open TCP `443` egress in Papra's NetworkPolicy.
- **App-level database/document encryption.** VolSync restic already encrypts backups at rest; omitting Papra's optional SQLite and envelope-encryption keys keeps disaster recovery simple with no separate key-preservation trap.
- **HA rustfs S3 document backend.** Cluster HA rustfs (`s3.k8s.somemissing.info`) is not backed up (see `README.md`), and Papra still requires a local PVC for `db.sqlite` and `tasks.sqlite` even when using S3. Keeping originals on the same `zfs-generic-iscsi-csi` PVC gives NAS ZFS snapshots/syncoid plus VolSync restic backups in one unit.
- **Outbound SMTP (`mail01`), intake email webhooks, and ingestion folders.** Not needed for the initial household archive.

## Decisions

| Area | Choice |
|---|---|
| Repo layout | App-of-apps directory matching `immich/`: root `application.papra.yaml` → `papra/` (`namespace`, `secrets`, `application.papra-app`, `docling`, `proxy`, `backup`), plus `papra-alerts.yaml` and `.ci/test/prom-rules/papra-alerts.test.yaml` |
| Chart & image | `helmforge/papra` `1.0.4` from `https://repo.helmforge.dev`, `releaseName: papra`, `fullnameOverride: papra`, namespace `papra`. Leave `image.tag` unset so the official rootless image (`ghcr.io/papra-hq/papra:26.7.1-rootless`) follows the chart's `appVersion` |
| Topology | Single-writer `Recreate` Deployment (`replicaCount: 1`); Papra uses SQLite (FTS5) + local libSQL task queue (`db/tasks.sqlite`), not PostgreSQL |
| Storage | `20Gi` `zfs-generic-iscsi-csi` PVC (`persistence.retain: true`), `storage.driver: filesystem`; holds `db/db.sqlite`, `db/tasks.sqlite`, and `documents/` |
| Backups | VolSync `ReplicationSource` (`papra`) to `s3:https://vmubthh01.s.nickv.me:/volsync-papra` every 30 minutes (`copyMethod: Clone` on `zfs-generic-iscsi-csi-ephemeral`, `moverSecurityContext` UID/GID/fsGroup `1000`, retain `6h/5d/4w/3m`) |
| OCR / Extraction | `CONTENT_EXTRACTION_STRATEGY=docling,internal` using in-namespace `quay.io/docling-project/docling-serve-cpu:v1.41.0` (`DOCLING_SERVE_DEFAULT_OCR_PRESET=rapidocr`, `DOCLING_OPTIONS='{"ocr_lang":["en"]}'`, `DOCUMENTS_OCR_LANGUAGES=eng` for Tesseract fallback), `AI_IS_ENABLED=false` |
| Docling idle footprint | `DOCLING_SERVE_LOAD_MODELS_AT_BOOT=false`, `DOCLING_SERVE_IDLE_UNLOAD_SECONDS=300`, `UVICORN_WORKERS=1`, `OMP_NUM_THREADS=4`, `DOCLING_SERVE_ENABLE_UI=false`, pre-bundled image models (no extra PVC) |
| Web GUI / TLS | Public HTTPS on **port 443** at `https://papra.apps.somemissing.info` via Contour `HTTPProxy` with Let's Encrypt cert (`cert-manager-webhook-dnsimple-production`). Papra's Node/Hono server has no native TLS listener and enforces `server.port >= 1024` as rootless UID `1000`, so TLS terminates at Contour Envoy and proxies to `papra:1221` inside the cluster |
| Edge mTLS | Contour `HTTPProxy` with `tls.clientValidation.caSecret: ca-ha-homelab-somemissing-info-tls`, `optionalClientCertificate: false`, and `authorization.extensionRef: projectcontour/python-envoy-authz` (verified in `nijave/python-envoy-authz` `grpc_service.py`: unclaimed hosts pass through untouched after client-cert verification + OTel span tagging) |
| Auth & Bootstrap | `auth.allowRegistration: false`, `bootstrap.enabled: true`, `bootstrap.email: nick@venenga.com`, `bootstrap.name: Nick`. Both `auth.existingSecret` (`papra-auth`) and `bootstrap.existingSecret` (`papra-bootstrap`) are supplied by mittwald `secret-generator` so ArgoCD's stateless `helm template` never re-randomizes them |
| Inter-service auth | Shared mittwald `secret-generator` Secret `papra-docling-api-key` wired to `DOCLING_SERVE_API_KEY` (Docling) and `DOCLING_API_KEY` (Papra) |
| Network isolation | Both Papra and Docling enforce default-deny Ingress and Egress NetworkPolicies. Papra accepts ingress only from `projectcontour/app=envoy` (and same namespace) and allows egress only to DNS (`kube-system/k8s-app=kube-dns`) and `docling:5001`. Docling accepts ingress only from `papra` on `5001` and allows egress only to DNS — zero internet egress from either pod |
| Resources | Memory-limit-only convention: Papra requests `100m` CPU / `384Mi` RAM, limit `1Gi` RAM; Docling requests `100m` CPU / `512Mi` RAM, limit `4Gi` RAM |
| Alerts & Renovate | `papra-alerts.yaml` (`PapraUnavailable`, `PapraRestartLooping`, `PapraPVCAlmostFull`) with promtool unit tests; existing `VolSyncVolumeOutOfSync` automatically covers `papra`; add `papra` to `renovate.json` `kubernetes.managerFilePatterns` |

## Architecture

```mermaid
flowchart LR
  User["Browser / Client (mTLS cert)"] -->|"HTTPS :443"| Envoy["Contour Envoy (projectcontour)"]
  Envoy -->|"ext_authz gRPC"| Authz["python-envoy-authz (cert check + OTel, no federation)"]
  Envoy -->|"HTTP :1221"| Papra["Papra pod (UID 1000, Recreate)"]
  Papra -->|"RWO mount"| PVC[("PVC papra 20Gi (db.sqlite, tasks.sqlite, documents/)")]
  Papra -->|"HTTP :5001 + X-Api-Key"| Docling["docling-serve-cpu pod (UID 1001, RapidOCR)"]
  PVC -. "VolSync Clone (every 30m)" .-> Restic[("vmubthh01.s.nickv.me:/volsync-papra")]
```

### Why `auth.existingSecret` and `bootstrap.existingSecret` are mandatory under ArgoCD

The `helmforge/papra` templates (`auth-secret.yaml`, `bootstrap-secret.yaml`) use Helm's `lookup` function to preserve auto-generated Secrets across upgrades. ArgoCD renders charts with `helm template` (no cluster access), so `lookup` always returns empty and the chart would emit a fresh random `AUTH_SECRET` and bootstrap password on every sync. Pre-declaring `papra-auth` (`auth-secret`, 64-char hex) and `papra-bootstrap` (`password`, 32-char hex) with `secret-generator.v1.mittwald.de/autogenerate` and referencing them via `existingSecret` avoids any ArgoCD drift and keeps secret material out of git.

Because Papra mounts `papra-auth`, `papra-bootstrap`, and `papra-docling-api-key` via required `secretKeyRef` / Secret volume mounts, Kubernetes holds the pod in `CreateContainerConfigError` until mittwald fills each Secret — Papra will never start with missing or empty credentials.

### OCR & Fallback Behavior

When a document is uploaded to Papra:
1. Papra stores the file on the PVC under `/app/app-data/documents` and enqueues an extraction job in `/app/app-data/db/tasks.sqlite`.
2. The in-process worker invokes `docling` first (`POST http://docling.papra.svc.cluster.local:5001/v1/convert/file` with `X-Api-Key` and `ocr_lang=["en"]`, timeout `300000` ms).
3. On demand, `docling-serve-cpu` loads its pre-bundled layout, tableformer, and RapidOCR (ONNX Runtime) models, extracts Markdown text, and returns it to Papra for SQLite FTS5 indexing. After 300 seconds with no active jobs, Docling releases its converter and allocator caches.
4. If Docling is restarting, OOM-killed, or returns an error, Papra automatically falls back to `internal` (`lecture` + bundled Tesseract `eng`) so uploads still become searchable. Documents extracted under fallback can be reprocessed later via Papra's UI (`DOCUMENT_REPROCESSING_ENABLED=true` by default).

### HTTPProxy Upload & Timeout Sizing

Papra's upload endpoint (`POST /api/organizations/:organizationId/documents`) uses a 5-minute route timeout. The Contour `HTTPProxy` sets `timeoutPolicy.response: 5m` and `idle: 300s` so large PDF uploads or synchronous waits do not hit Envoy's default 15-second response timeout.

### Security Contexts & Network Isolation

- **Papra:** Uses the chart's hardened defaults (`runAsNonRoot: true`, UID/GID `1000`, `fsGroup: 1000`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`). Writable runtime dirs are chart-managed `emptyDir` mounts (`tmp: 1Gi`, `home: 256Mi`).
- **Docling:** Runs rootless as UID `1001` (`runAsNonRoot: true`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`), with a `2Gi` `emptyDir` mounted at `/tmp` and `HOME=/tmp`, `XDG_CACHE_HOME=/tmp/cache`, `DOCLING_SERVE_SCRATCH_PATH=/tmp/docling-scratch`. If live verification shows any bundled Python/OCR library writes to another path, add a targeted `emptyDir` mount for that path rather than dropping `readOnlyRootFilesystem`.
- **NetworkPolicies:**
  - `papra` (chart-managed): Ingress from `namespaceSelector: { kubernetes.io/metadata.name: projectcontour }` + `podSelector: { app: envoy }` on `http` (`1221`). Egress to `kube-system/k8s-app=kube-dns` (53 UDP/TCP) and `papra` pods with `app.kubernetes.io/name: docling` (5001 TCP). No `webEgress`.
  - `docling` (manifest in `papra/docling.yaml`): Ingress from same-namespace pods with `app.kubernetes.io/name: papra` on `5001` TCP. Egress to `kube-system/k8s-app=kube-dns` (53 UDP/TCP) only.

### Backups & Disaster Recovery

- **Prerequisite (manual, one-time before first sync):** Create bucket `volsync-papra` on `https://vmubthh01.s.nickv.me` (per `docs/agent-memory/reference_rustfs_s3_server.md`).
- **Schedule:** VolSync clones PVC `papra` every 30 minutes via `zfs-generic-iscsi-csi-ephemeral`, backs up `/app/app-data` (`db/db.sqlite`, `db/tasks.sqlite`, `documents/`) with restic as UID/GID `1000`, and prunes every 14 days (`6h / 5d / 4w / 3m` retention).
- **Restore procedure:**
  1. Scale `papra` Deployment to 0 (or pause ArgoCD auto-sync) so no writer touches the PVC.
  2. Restore the desired restic snapshot via a VolSync `ReplicationDestination` into a fresh `20Gi` `zfs-generic-iscsi-csi` PVC (e.g., `papra-restored`).
  3. Point `persistence.existingClaim: papra-restored` in `papra/application.papra-app.yaml` (or replace the `papra` PVC) and resume sync.
  4. Because app-level encryption is disabled, no extra keys are required to read `db.sqlite` or `documents/`. Regenerating `papra-auth` only invalidates existing browser sessions.

### Monitoring & Alerts

Papra `26.7.1` does not expose a native Prometheus `/metrics` endpoint. Observability relies on:
- Native probes: Papra `/api/health` (startup/readiness, includes SQLite health) and `/api/ping` (liveness); Docling `/health` (startup/readiness/liveness).
- Contour + `python-envoy-authz` OTel traces/logs for every authenticated HTTP request to `papra.apps.somemissing.info`.
- `papra-alerts.yaml` (`PrometheusRule` `monitoring/papra`, label `release: prom`), aggregating `kube-state-metrics` series with `min by` / `max by` (two KSM replicas):
  - `PapraUnavailable` (`warning`, `for: 10m`): `min by (namespace, deployment) (kube_deployment_status_replicas_available{namespace="papra", deployment="papra"}) < 1`
  - `PapraRestartLooping` (`warning`): `max by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total{namespace="papra", container=~"papra|docling"}[30m])) > 2`
  - `PapraPVCAlmostFull` (`warning`, `for: 1h`): `max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_used_bytes{namespace="papra", persistentvolumeclaim="papra"} / kubelet_volume_stats_capacity_bytes{namespace="papra", persistentvolumeclaim="papra"}) > 0.8`
- Existing `VolSyncVolumeOutOfSync` (`volsync-alerts.yaml`) automatically alerts if `papra/papra` misses its 30-minute backup window for >1 hour.

## File Structure

| File | Responsibility |
|---|---|
| `application.papra.yaml` (create) | Root-level ArgoCD Application pointing at `papra/` |
| `papra/namespace.papra.yaml` (create) | Namespace `papra` |
| `papra/secrets.yaml` (create) | mittwald-generated Secrets: `papra-auth`, `papra-bootstrap`, `papra-docling-api-key` |
| `papra/application.papra-app.yaml` (create) | Child ArgoCD Helm Application (`helmforge/papra` `1.0.4`) |
| `papra/docling.yaml` (create) | `docling-serve-cpu` `v1.41.0` Deployment, Service `docling:5001`, NetworkPolicy |
| `papra/proxy.yaml` (create) | `ExternalSecret` `ca-ha-homelab-somemissing-info-tls`, `Certificate`, Contour mTLS `HTTPProxy` |
| `papra/backup.yaml` (create) | `ExternalSecret` `restic-repo` + VolSync `ReplicationSource` `papra` |
| `papra-alerts.yaml` (create) | `PrometheusRule` `monitoring/papra` |
| `.ci/test/prom-rules/papra-alerts.test.yaml` (create) | Promtool unit tests for `papra-alerts.yaml` |
| `renovate.json` (modify) | Add `papra` to `kubernetes.managerFilePatterns` so `docling-serve-cpu` receives Renovate PRs |

## Verification Criteria

### Pre-merge (CI / local)
1. `sh .ci/validate.sh` passes (strict kubeconform over all new manifests).
2. `sh .ci/validate-helm.sh` renders `papra/application.papra-app.yaml` against `helmforge/papra` `1.0.4` with zero schema or kubeconform errors.
3. `sh .ci/validate-pluto.sh` passes with zero removed APIs.
4. `sh .ci/validate-prom-rules.sh` passes including `.ci/test/prom-rules/papra-alerts.test.yaml`.

### Post-merge (live cluster)
1. Bucket `volsync-papra` exists on `https://vmubthh01.s.nickv.me`.
2. ArgoCD Applications `papra` and `papra-app` reach `Synced` + `Healthy`; both `papra` and `docling` pods are `Ready` with zero restarts and no `readOnlyRootFilesystem` write errors.
3. `Certificate` `papra-apps-somemissing-info-cert` is `Ready` and `HTTPProxy` `papra-apps-somemissing-info` status is `valid`.
4. **mTLS gate:** `https://papra.apps.somemissing.info/api/ping` fails TLS handshake without a client cert, and returns `200` with a valid homelab client cert.
5. **Bootstrap & auth:** Sign in at `https://papra.apps.somemissing.info` as `nick@venenga.com` using the generated `papra-bootstrap` password; verify registration is closed.
6. **Local OCR pipeline:** Upload a scanned PDF/image, verify `docling` logs a `200` on `/v1/convert/file` (authenticated with `X-Api-Key`), confirm the document's text is searchable in Papra, and observe Docling memory drop after >5 minutes idle.
7. **Fallback resilience:** Scale `docling` to 0 temporarily, upload a test image/PDF, verify Papra falls back to `internal` Tesseract extraction and indexes it, then scale `docling` back to 1.
8. **Backup:** Verify VolSync `ReplicationSource/papra` completes its first sync (`lastSyncTime` populated, `volsync_volume_out_of_sync{obj_namespace="papra",obj_name="papra"} == 0`).
