# WeKnora (self-hosted RAG knowledge base) — design

Status: implemented (2026-12-19; later upgraded to v0.9.3; ambient enrollment recorded in `docs/istio-ambient-runbook.md`). Revised 2026-12-19 after implementation review and again after a plan review that checked each upstream claim against the `v0.9.1` tag.

## Purpose

Deploy [WeKnora](https://github.com/Tencent/WeKnora) `v0.9.1` on `vmubtkube-a` in namespace `weknora` for LAN-only use at `https://weknora.k8s.somemissing.info`. Use upstream images with cluster-owned, single-instance CNPG PostgreSQL 19 and Valkey. Serve TLS from one WeKnora UI nginx container, enforce required network flows with Calico, and back up all durable state off-site. No HA.

## Scope

- WeKnora chart `0.1.1`, appVersion `v0.9.1`, vendored from `Tencent/WeKnora` for app/docreader only. The chart frontend and bundled datastores stay off.
- One `wechatopenai/weknora-ui:v0.9.1` container serves static assets, terminates HTTPS on `8443`, and proxies API/MCP/file routes to `app:8080`. The design has no TLS sidecar and no second nginx proxy hop.
- CNPG PostgreSQL `19.0-minimal-trixie`, one instance and `20Gi`, with ParadeDB `pg_search` `0.28.2-19-trixie` and pgvector `1.0.0-19-trixie` image-volume extensions. Auto-migration remains enabled with a deliberately superuser application role: upstream migrations run `ALTER EXTENSION pg_search UPDATE`, which needs extension ownership, and only a superuser can create `pg_search` and so own it.
- Valkey chart `1.1.1`, Valkey `9.2.2`, one Deployment with a `2Gi` PVC, ACL authentication, Recreate strategy, and AOF enabled with `appendfsync everysec`.
- WeKnora local files use pre-created `20Gi` RWO PVC `weknora-data-files` on `zfs-generic-iscsi-csi`.
- `Service/weknora` is ClusterIP `443 → 8443` with `external-dns.kubernetes.io/hostname: weknora.k8s.somemissing.info`. No port 80, Ingress, HTTPProxy, or LoadBalancer.
- cert-manager issues `weknora-k8s-somemissing-info-tls` through `ClusterIssuer/cert-manager-webhook-dnsimple-production`.
- Ingress-only NetworkPolicies provide namespace default-deny plus explicit frontend, app, docreader, CNPG, metrics, operator, and Valkey flows. Egress remains unrestricted.
- CNPG barman WAL + daily backups and VolSync restic backups for both PVCs use buckets on `https://vmubthh01.s.nickv.me`.
- The design includes Prometheus alerts, promtool tests, a CNPG PodMonitor, Renovate tracking, image-reference checks, and two static checks (frontend template drift, extension versions) that run in pre-commit and Woodpecker.

## Out of scope

- HA, anti-affinity, PDBs, Sentinel, replication, or more than one app replica.
- Public `*.apps` exposure, Contour, client-certificate mTLS, OIDC, and `python-envoy-authz`.
- Plain HTTP or an HTTP→HTTPS redirect; users must use `https://`.
- Egress NetworkPolicies.
- MinIO, Neo4j, Qdrant, other vector stores, Langfuse, sandbox Docker, and sandbox/browser components.
- SMTP and model/embedding provider configuration; the owner configures providers in the UI.

## Approaches considered

| Area | Alternatives | Decision and trade-off |
|---|---|---|
| Migration privileges | (1) Runtime PostgreSQL superuser; (2) custom privileged migration Job with `AUTO_MIGRATE=false`; (3) custom trusted ParadeDB extension image; (4) non-superuser role/schema grants | **(1).** Upstream migrations `000008` and `000011` run `ALTER EXTENSION pg_search UPDATE`, which needs extension ownership or superuser. A non-superuser cannot become the owner: `pg_search` is not a trusted extension and its install script creates C-language functions. A superuser app role is the simplest reliable match and keeps auto-migration and stock images. (2) adds upgrade orchestration and (3) adds a custom image and trust boundary. A local run on 2026-12-19 confirmed (4) fails: with all four extensions pre-created by `postgres`, a non-superuser role stops at `000008` with `must be owner of extension pg_search`. |
| Frontend | (1) TLS sidecar → UI nginx → app; (2) one UI nginx terminating TLS; (3) Go static hosting plus a TLS sidecar | **(2).** One nginx hop, upstream UI routing retained, and `$scheme` is `https` when proxying to the app. The accepted trade-off is the upstream UI image's root nginx master process rather than a non-root TLS sidecar. (1) overwrites `X-Forwarded-Proto` with `http`; (3) requires app-pod customization and loses UI nginx behavior. |
| JWT/AES lifecycle | (1) mittwald generation plus manual Bitwarden escrow; (2) one-time local generation into Bitwarden, with ESO reading it thereafter | **(2).** Bitwarden is the source of truth from first deployment and is automatically reused on restore. Mittwald still generates the PostgreSQL and Valkey passwords in-cluster. |
| Extension management | (1) CNPG ensures all required extensions; (2) app creates them on first migration | **(1), with (2) as a valid race fallback.** CNPG declares all four extensions and pins the version of the two that ship as image volumes. Because the app is superuser, it can also create or alter any of them regardless of whether CNPG or the migration created them first. |

## Decisions

| Area | Choice |
|---|---|
| Repo layout | Root `application.weknora.yaml` manages `weknora/`: namespace, secrets, storage, CNPG, frontend, NetworkPolicies, VolSync, and child Applications `weknora-valkey` and `weknora-app`. Root `weknora-alerts.yaml` and its promtool test sit beside the other alerts. |
| Vendoring | `vendir.yml` fetches chart files into `vendored/weknora/base` and `frontend/nginx.conf` plus `frontend/docker-entrypoint.sh` into `vendored/weknora/frontend`, all at `v0.9.1`. The frontend template drift check uses the second directory. |
| Chart | `releaseName: weknora`, `fullnameOverride: weknora`; only ServiceAccount `weknora`, Deployments `weknora-app`/`weknora-docreader`, and Services `app`/`docreader`. `frontend.enabled: false`; bundled PostgreSQL/Redis/MinIO/Neo4j/Qdrant/Ingress disabled. |
| External datastores | `postgresql.service.name: weknora-rw` renders `DB_HOST=weknora-rw`; `redis.service.name: valkey` renders `REDIS_ADDR=valkey:6379`. `STORAGE_TYPE=local`, `RETRIEVE_DRIVER=postgres`, `STREAM_MANAGER_TYPE=redis`, and `dataFiles.persistence.existingClaim: weknora-data-files`. |
| Auto-migration | Leave `AUTO_MIGRATE` unset (enabled) and `AUTO_RECOVER_DIRTY=true`. The app runs at every startup as database owner `weknora` with `superuser: true`, matching upstream migration requirements. |
| CNPG bootstrap | `bootstrap.initdb` creates database `weknora`, owner `weknora`, using existing basic-auth Secret `postgres-weknora-user`. `postInitApplicationSQL` contains only `ALTER ROLE weknora SUPERUSER`, which avoids a privilege race at first app start. The managed role `weknora` declares `login: true`, `superuser: true`, and `passwordSecret: postgres-weknora-user`. CNPG managed roles default to `login: false` and the operator alters the initdb-created role to match, so a declaration without `login` would lock the app out. `enableSuperuserAccess: true` and the separate `postgres-superuser` Secret stay for CNPG operations. |
| Extensions | `Database/weknora` ensures `uuid-ossp`, `pg_trgm`, `pg_search` (`version: 0.28.2`), and `vector` (`version: 1.0.0`). Each pinned version equals the version in that extension's image tag, and `.ci/test/weknora-extension-versions.sh` fails when the two differ. An image bump then lands together with a version bump, and CNPG runs `ALTER EXTENSION ... UPDATE`; upstream migration `000115` warns that a catalog older than the shared library can crash the server. Extension ownership is not pinned: CNPG or the app's first migration may create them, and the superuser app can alter them in either case. |
| Why superuser | ParadeDB's installation script creates C-language functions, which only a superuser can do even though its control file says `superuser = false`, so a non-superuser can neither create `pg_search` nor own it. Upstream migrations then run `ALTER EXTENSION pg_search UPDATE`, which needs ownership or superuser. No upstream migration creates a C-language function itself. The runtime superuser choice avoids custom migration Jobs, trusted images, and catalog/ownership workarounds. |
| Secrets | A one-time `bws secret create -o none` creates Bitwarden secrets `weknora-jwt-secret` (64 hex characters) and `weknora-system-aes-key` (32 hex characters = 32 bytes). `ExternalSecret/weknora-bitwarden-auth` reads them through `ClusterSecretStore/default`. |
| Secret assembly | mittwald generates `postgres-weknora-user`, `postgres-superuser`, and `weknora-valkey-auth`. A same-namespace `SecretStore/k8s` lets `ExternalSecret/weknora-secrets` assemble `DB_USER`, `DB_PASSWORD`, `DB_NAME`, `REDIS_PASSWORD`, `JWT_SECRET`, and `SYSTEM_AES_KEY` from those Secrets plus `weknora-bitwarden-auth`. The chart consumes only `secrets.existingSecret: weknora-secrets` and renders no Secret. |
| JWT/AES meaning | `JWT_SECRET` signs 24-hour access tokens, seven-day refresh tokens, and OIDC state. Regeneration forces re-login and invalidates in-flight OIDC state. `SYSTEM_AES_KEY` encrypts stored provider/integration/vault credentials and is the fallback HMAC key for signed file URLs. Regeneration makes old ciphertext undecryptable and old signed URLs invalid; restoring the old value before new writes restores access. |
| Frontend | `weknora/frontend.yaml` contains ServiceAccount `weknora-frontend` (no API token), ConfigMap `weknora-frontend-nginx`, Certificate, one-container Deployment `weknora-frontend`, and Service `weknora`. The ConfigMap is upstream `frontend/nginx.conf` with only the active listener/server and added TLS directives changed. |
| Frontend runtime | Mount the template at `/etc/nginx/templates/default.conf.template` with `subPath` and the cert at `/etc/nginx/tls`. The upstream entrypoint generates runtime `config.js` and nginx config. Set `APP_HOST=app`, `APP_PORT=8080`, `MAX_FILE_SIZE_MB=50`; probes use HTTPS `/` on `8443`. Keep upstream upload limits, SPA/embed routes, WebSockets, MCP, caching, and security headers. |
| NetworkPolicies | Default-deny ingress; frontend `8443` from all sources; frontend→app `8080`; app→docreader `50051`; app→CNPG `5432`; monitoring Prometheus→CNPG `9187`; `cnpg-system`→CNPG `5432`/`8000`; app→Valkey `6379`. No frontend port 80 listener exists. Kubelet probes rely on the repo's existing Calico local-node behavior. |
| Resources | No CPU limits. The WeKnora chart defaults set CPU limits on app (`1`) and docreader (`500m`), so the values remove them with `cpu: null`. App/docreader `100m`/`512Mi` requests and `2Gi` memory limits; frontend `50m`/`64Mi` and `256Mi`; CNPG `100m`/`512Mi` and `1Gi`; Valkey `50m`/`128Mi` and `512Mi`. |
| Valkey | `fullnameOverride: valkey`, `deploymentStrategy: Recreate`, `usersExistingSecret: weknora-valkey-auth`, default ACL `~* &* +@all`, `extraConfig` containing `appendonly yes` and `appendfsync everysec`, and chart-managed PVC `valkey` with `Prune=confirm`. |
| Backups | CNPG `ObjectStore/weknora-s3` → `s3://cnpg-weknora/`, daily `0 0 4 * * *`, plugin `barman-cloud.cloudnative-pg.io`, serverName `weknora-pg19`, retention `30d`. VolSync every 30 minutes for `weknora-data-files` and `valkey`, using Clone, UID/GID/fsGroup `1000`, `1Gi` cache, and `6h/5d/4w/3m` retention. |
| Buckets | `cnpg-weknora`, `volsync-weknora`, and `volsync-weknora-valkey` are consumers in `rustfs-config/values.yaml` (namespace `weknora`, readwrite); the chart renders their `s3-*` Secrets plumbing plus the restic ExternalSecrets `volsync-restic-weknora-data-files` and `volsync-restic-valkey`, which feed restic and barman. `force_destroy=false` stays unchanged. |
| Monitoring | `PrometheusRule monitoring/weknora`: `WeKnoraUnavailable` (app, frontend, docreader, and Valkey Deployments), `WeKnoraRestartLooping`, and `WeKnoraPVCAlmostFull` (data files, Valkey, and the CNPG instance volume `weknora-<n>`), with dual-KSM dedupe and promtool tests. The repository has no cluster-wide PVC or CNPG alert, so the PVC rule is the only warning before PostgreSQL runs out of disk. CNPG PodMonitor carries `release: prom`. |
| Update tracking | Group vendir `Tencent/WeKnora` with `wechatopenai/weknora-ui`; disable conflicting helm managers on vendored inputs and the Application. Track Valkey through argocd, frontend/nginx through kubernetes, and the CNPG and extension images through `# renovate:` annotations placed directly above `imageName:` and each `reference:` line. The Database extension `version` fields carry annotations too, and a version-line regex manager extracts the leading X.Y.Z from suffixed Docker tags so Renovate bumps the image tag and Database version together. The extension-version check still fails on drift. Extend image verification to cover `imageName` and `image.reference`, and probe rendered chart images. |
| Static checks in CI | `.ci/test/weknora-frontend-template.sh` and `.ci/test/weknora-extension-versions.sh` run as pre-commit hooks and in a Woodpecker step after `vendir-sync`. Woodpecker runs no other `.ci/test/*` script, so without that step a WeKnora bump could sync a changed upstream `nginx.conf` while the ConfigMap template stays stale. |

## Architecture

```mermaid
flowchart LR
  LAN["LAN client"] -->|"HTTPS :443"| SVC["Service weknora (ClusterIP + external-dns)"]
  SVC -->|"8443"| UI["weknora-ui nginx: TLS + static SPA"]
  UI -->|"HTTP API/MCP/files :8080, X-Forwarded-Proto=https"| APP["weknora-app"]
  APP -->|"gRPC :50051"| DOC["weknora-docreader"]
  APP -->|"postgres :5432"| PG[("CNPG PG19: pg_search + pgvector")]
  APP -->|"Valkey :6379"| VK[("Valkey 9.2.2 + AOF")]
  APP -->|"local files"| DATA[("weknora-data-files PVC")]
  PG -. "barman WAL + daily" .-> S3A[("cnpg-weknora")]
  DATA -. "VolSync */30m" .-> S3B[("volsync-weknora")]
  VK -. "VolSync */30m" .-> S3C[("volsync-weknora-valkey")]
```

## Bootstrap and migration behavior

The chart has no separate migration identity or migration Job. At each app startup, `initDatabase()` runs pending migrations when `AUTO_MIGRATE` is unset, then logs migration errors and continues startup. Health alone does not prove schema completeness. The last migration at `v0.9.1` is `137` (upstream `main` is further along), and post-merge verification reads `schema_migrations` in database `weknora` directly.

CNPG `initdb` creates database `weknora` and its owner role. `Database/weknora` declares all four required extensions. If the app starts before that reconciliation finishes, its superuser role can create the same extensions; `CREATE EXTENSION IF NOT EXISTS` makes later reconciliation idempotent. `ALTER EXTENSION pg_search UPDATE` in migrations `000008` and `000011` succeeds regardless of which role created the extension. Migrations `000099` and `000115` also alter `pg_search` and `vector`, but only from the older release lines they name; on `pg_search` 0.28.2 and pgvector 1.0.0 both do nothing.

Two bootstrap effects are normal. The frontend restarts until Service `app` exists, because nginx resolves its upstream at startup. The app's first migration can race CNPG's extension creation; if migration still fails after the app's own dirty-state recovery, the app keeps running with a partial schema, and a restart of the app Deployment reruns the migrations.

### Version compatibility

Upstream `v0.9.1` validates `paradedb/paradedb:v0.25.11-pg17`: PostgreSQL 17 with `pg_search` 0.25.11, which migration `000115` pairs with pgvector 0.8.4. This design runs PostgreSQL 18.7, `pg_search` 0.28.2, and pgvector 1.0.0. A local run on 2026-12-19 applied all 138 `v0.9.1` migrations to that stack without error, as a superuser role with the extensions pre-created. That run covers schema and index creation, not BM25 or vector queries, so retrieval stays unverified until an embedding model exists (post-merge item 10). The upstream-validated extension versions also exist for PostgreSQL 18 (`paradedb-extension:0.25.11-18-trixie`, `pgvector:0.8.4-18-trixie`). Neither image ships a downgrade script, so a move to them means dropping and re-creating the two extensions and their indexes.

## Backups and restore

- **PostgreSQL:** restore a new CNPG Cluster from the existing ObjectStore using barman recovery, then reconcile `Database/weknora`. During a restore drill, disable WAL archiving and scheduled backups so the test cluster cannot write to the production ObjectStore. A real restore archives under a new `serverName` (for example `weknora-pg19-r1`), because the plugin refuses to archive into a path that already holds another cluster's WAL.
- **PVCs:** restore each restic snapshot with a `ReplicationDestination` into a fresh PVC, stop writers, swap the claims, and restart. Valkey clones are crash-consistent; AOF reduces the window for lost queued work but does not make a live file copy transactionally consistent.
- **Secrets:** restore needs no manual escrow step. Recreate `ExternalSecret/weknora-bitwarden-auth` and `ExternalSecret/weknora-secrets`; ESO retrieves the same Bitwarden values. Do not run the one-time `bws secret create` commands during restore.
- **Ordering:** keep app/docreader/frontend stopped; restore CNPG and both PVCs; let ESO assemble secrets; start Valkey and CNPG; verify clean migration state and required extensions; then start the app and remaining workloads. Reissue the certificate from its manifest.
- **Restore proof:** before relying on the deployment, perform a restore drill that verifies an existing login and an existing encrypted provider credential, not only backup object existence.

## Verification criteria

### Pre-merge

1. `sh .ci/validate.sh`, `sh .ci/validate-helm.sh`, and `sh .ci/validate-pluto.sh` pass.
2. `PROM_OBJECTS_OUT=/tmp/weknora-prom-objects.json sh .ci/validate-prom-selectors.sh` passes, followed by `PROM_OBJECTS=/tmp/weknora-prom-objects.json sh .ci/validate-prom-rules.sh`.
3. `tofu validate` and `tofu fmt -check -recursive` pass in `rustfs-config/tofu-vmubthh01/`.
4. Exact Helm assertions prove the five WeKnora resources, external DB/Valkey endpoints, existing Secret, no chart Secret/PVC/frontend/datastores, no CPU limit on either WeKnora Deployment, Valkey AOF/auth/PVC, and expected chart images. Output comparison uses `diff` or `yq -e`, not visual inspection. The Valkey render uses `--skip-tests`, because the chart also emits a Helm test Pod that ArgoCD ignores.
5. The frontend template drift check differs from vendored upstream only by the active `listen`/`server_name` lines and the four TLS directives. Deployment assertions prove one container, no initContainers, HTTPS probes, cert mounts, and Service `443 → 8443`.
6. CNPG assertions prove the bootstrap database/owner/secret, a managed application role with `login: true`, `superuser: true`, and its password Secret, all four Database-managed extensions with `pg_search` and `vector` pinned, and a Renovate annotation on all three image lines. `.ci/test/weknora-extension-versions.sh` passes, and fails when a pinned version differs from its image tag.
7. `.ci/test/verify-images-test.sh` covers `imageName` and `image.reference`; `.ci/verify-images.sh` and explicit `regctl manifest head` checks over rendered chart images find no missing references.
8. Secret assertions prove the two Bitwarden remote refs and six assembled keys without printing secret values.
9. Both static checks pass as pre-commit hooks, and the Woodpecker `weknora-static-checks` step runs after `vendir-sync` and passes on the pull request.

### Post-merge

1. Applications `weknora`, `weknora-valkey`, and `weknora-app` report Synced/Healthy; all workloads are Ready. Frontend has exactly one container and no initContainers.
2. `schema_migrations` in database `weknora` reports version `137`, `dirty=false`; `/health` returns 200 and recent logs contain no migration failure. If the version or dirty flag is wrong, restart the app Deployment and check again.
3. `weknora` has `rolsuper=true` and `rolcanlogin=true`; all four extensions exist, with `pg_search` at `0.28.2` and `vector` at `1.0.0`. Extension ownership may differ between fresh installs and restores.
4. `weknora-secrets` has six keys and a 32-byte AES key. `weknora-bitwarden-auth` continues to reconcile from the two named Bitwarden secrets; the deployment needs no post-sync manual escrow.
5. Authenticated Valkey `PING` returns `PONG`, and `CONFIG GET appendonly appendfsync` returns `yes` and `everysec`.
6. LAN DNS matches the Service ClusterIP; HTTPS returns 200 with a valid certificate; HTTP fails. UI registration, login, upload, and chat work.
7. Six NetworkPolicies exist, direct frontend pod port 80 is unreachable, required app/datastore/operator/metrics flows work, and CNPG Prometheus targets are up.
8. All three buckets exist, a CNPG backup completes with WAL archiving healthy, and both VolSync sources synchronize successfully.
9. A restore drill proves existing sessions and encrypted provider credentials survive through the Bitwarden-backed secrets, with clean migration state and all required extensions present.
10. After the owner configures an embedding provider, one uploaded document comes back from both keyword and vector retrieval, and the PostgreSQL log shows no `pg_search` or `vector` error. Items 1–9 do not cover retrieval; until this item passes, record retrieval as unverified.
