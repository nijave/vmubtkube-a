# SnappyMail (remote webmail) — design

Status: implemented (2026-12-04).

## Purpose

Deploy [SnappyMail](https://github.com/the-djmaze/snappymail) on `vmubtkube-a` as a private, mTLS-protected remote webmail client at `https://mail.apps.somemissing.info`, connecting to `vmubt1604mail01` (`172.16.1.125`) over `imap.somemissing.info` and `smtp.somemissing.info` via router NAT hairpinning.

### Goals

- Remote HTTPS webmail access at `https://mail.apps.somemissing.info` gated behind homelab mTLS (`optionalClientCertificate: false`) and `python-envoy-authz` OTel tracing.
- Declarative IMAP (`imap.somemissing.info:143` STARTTLS), SMTP (`smtp.somemissing.info:587` STARTTLS + AUTH), and ManageSieve (`imap.somemissing.info:4190` STARTTLS) configuration for `vmubt1604mail01` managed in Git, with strict TLS certificate verification (`verify_peer: true`, `verify_peer_name: true`).
- Full-text body search enabled (`fast_simple_search: false`) to use `vmubt1604mail01`'s Dovecot 2.4 `flatcurve` FTS index, and `authserv_ids: ["smtp.somemissing.info"]` so DMARC/SPF badges trust only `mail01`'s own `Authentication-Results` headers.
- Persistent application state (user preferences, SQLite contacts, `application.ini`, `admin_password.txt`) on a `zfs-generic-iscsi-csi` PVC backed up every 30 minutes via VolSync restic to `vmubthh01.s.nickv.me:/volsync-snappymail`.
- Renovate tracking for the upstream image and Prometheus alerting with promtool unit tests.

### Non-goals (deferred follow-ups)

- **mTLS → SnappyMail SSO / auto-login federation.** Users pass Contour mTLS and then authenticate with their `mail01` mailbox credentials.
- **External database (MySQL/PostgreSQL) for contacts.** SnappyMail's built-in SQLite contacts DB inside `/var/lib/snappymail` suffices for single-instance personal use and rides the same VolSync backup.
- **Dedicated namespace or NetworkPolicy isolation.** Single-container app follows the `default` namespace pattern (`selfoss.yaml`, `mumble.yaml`, `searxng.yaml`).
- **Managing `mail01` / OPNsense routing in this repo.** Enabling `imap.somemissing.info:4190` reachability and removing the legacy internal DNS CNAME for `mail.apps.somemissing.info` are handled out-of-band by the owner (documented under Prerequisites).

### Anti-goals

- Never mount read-only ConfigMaps directly inside `/var/lib/snappymail`: upstream's `entrypoint.sh` runs `chown -R www-data:www-data /var/lib/snappymail/` and `find ... -exec chmod 750` under `set -eu`, so a read-only mount beneath that tree fails container startup.
- Never expose `mail.apps.somemissing.info` without `optionalClientCertificate: false` mTLS enforcement.
- Never disable IMAP/SMTP/Sieve TLS verification (`verify_peer` / `verify_peer_name` stay `true`).
- Never commit mailbox passwords or the SnappyMail admin password to Git.

## Approaches Considered

| Approach | Summary | Trade-offs | Decision |
|---|---|---|---|
| **A. Single manifest in `default` + official GHCR image + `initContainer` domain seed** | `snappymail.yaml` in `default` using `ghcr.io/the-djmaze/snappymail:v3.2.1` + `busybox` `initContainer` writing `domains/default.json` and `domains/disabled`; reuses `default/ca-ha-homelab-somemissing-info-tls` from `proxy_homeassistant.yaml`. | Official image starts as root (cannot set `runAsNonRoot` or `readOnlyRootFilesystem`); no namespace-level NetworkPolicy; matches `selfoss.yaml` / `mumble.yaml` conventions with minimal boilerplate. | **Chosen** |
| **B. Dedicated `snappymail/` app-of-apps & namespace with default-deny NetworkPolicies** | `application.snappymail.yaml` + `snappymail/{namespace,deployment,proxy,backup}.yaml` matching `papra/`. | Stronger pod network isolation, at the cost of a child ArgoCD Application, duplicated CA `ExternalSecret`, and 5–6 files for one container. | Rejected (overkill for a single stateless-plus-PVC PHP container) |
| **C. Rootless community image (`ajanvier/snappymail`) or custom fork** | Third-party or self-built rootless nginx + PHP-FPM image allowing `runAsNonRoot: true`. | Lags upstream `v3.2.1` or adds custom image maintenance on `registry.apps.nickv.me` for minimal gain behind mTLS with no cluster RBAC. | Rejected (prefer official upstream image) |

## Decisions

| Area | Choice |
|---|---|
| Repo layout | Root-level `snappymail.yaml` (namespace `default`), `snappymail-alerts.yaml` (namespace `monitoring`), `.ci/test/prom-rules/snappymail-alerts.test.yaml`, plus `renovate.json` update |
| Image | Official multi-arch `ghcr.io/the-djmaze/snappymail:v3.2.1` (PHP 8.5-FPM + nginx + APCu/imagick/gnupg/pdo_sqlite on Alpine, listens on port `8888`). `initContainer` uses `registry.apps.nickv.me/library/busybox:1.38.0` (already mirrored and Renovate-tracked in `searxng.yaml`). No standalone upstream Helm chart exists. |
| Topology | Single-replica `Recreate` Deployment (`replicas: 1`) with `reloader.stakater.com/auto: "true"` and `automountServiceAccountToken: false` |
| Storage | `5Gi` `ReadWriteOncePod` PVC `snappymail-data` (default StorageClass `zfs-generic-iscsi-csi`, `argocd.argoproj.io/sync-options: Prune=confirm`) mounted at `/var/lib/snappymail` |
| Backups | `ExternalSecret` `restic-repo-snappymail` + VolSync `ReplicationSource` `snappymail-data` to `s3:https://vmubthh01.s.nickv.me:/volsync-snappymail` every 30 minutes (`copyMethod: Clone`, `zfs-generic-iscsi-csi-ephemeral`, `cacheCapacity: 1Gi`, `moverSecurityContext` UID/GID/fsGroup `82` matching Alpine `www-data`, prune every 14d, retain `6h/5d/4w/3m`) |
| Domain config | `ConfigMap` `snappymail-domains` holds `default.json` (`*` wildcard domain) and empty `disabled`; `initContainer` `seed-domains` copies both into `/var/lib/snappymail/_data_/_default_/domains/` on every pod start. Keeps mail server settings declarative in Git without tripping `entrypoint.sh`'s `chown -R` on read-only mounts, and prevents `setup.php` from generating a stale `<pod-hostname>.json` pointing at `localhost`. |
| Mail server endpoints | `IMAP`: `imap.somemissing.info:143` (`type: 2` STARTTLS, `shortLogin: false`, `lowerLogin: true`, `fast_simple_search: false`, `authserv_ids: ["smtp.somemissing.info"]`, strict SSL). `SMTP`: `smtp.somemissing.info:587` (`type: 2` STARTTLS, `useAuth: true`, `setSender: false`, `shortLogin: false`, `lowerLogin: true`, strict SSL). `Sieve`: `enabled: true`, `imap.somemissing.info:4190` (`type: 2` STARTTLS, `shortLogin: false`, `lowerLogin: true`, strict SSL). |
| Container runtime env | `UPLOAD_MAX_SIZE=25M`, `MEMORY_LIMIT=256M`, `SECURE_COOKIES=true` (HTTPS terminated at Contour) |
| Web GUI / TLS / mTLS | `Service` `snappymail` (`ClusterIP`, port `80` → `8888`), `Certificate` `mail-apps-somemissing-info-cert` (`cert-manager-webhook-dnsimple-production`, Secret `mail-apps-somemissing-info-tls`), Contour `HTTPProxy` `mail-apps-somemissing-info` (`fqdn: mail.apps.somemissing.info`, `clientValidation.caSecret: ca-ha-homelab-somemissing-info-tls`, `optionalClientCertificate: false`, `authorization.extensionRef: projectcontour/python-envoy-authz`, `timeoutPolicy: { response: 5m, idle: 300s }`) |
| Security context | Pod `securityContext`: `seccompProfile.type: RuntimeDefault`, `fsGroup: 82`, `fsGroupChangePolicy: OnRootMismatch`. Container stays root because upstream `entrypoint.sh` runs `chown -R www-data:www-data`, patches `/etc/nginx/nginx.conf` and `/usr/local/etc/php*`, and starts `supervisord` (which drops workers to `nginx`/`www-data`). |
| Resources (builder's call, memory-limit-only) | `seed-domains`: requests `10m` CPU / `16Mi` RAM, limit `64Mi` RAM. `snappymail`: requests `50m` CPU / `128Mi` RAM, limit `512Mi` RAM. |
| Probes | `startupProbe`: TCP `8888` (`periodSeconds: 5`, `failureThreshold: 12` to cover first-boot `chown` + `php index.php`). `readinessProbe`: HTTP GET `/` on `8888` (`periodSeconds: 10`, `failureThreshold: 3`). `livenessProbe`: HTTP GET `/` on `8888` (`initialDelaySeconds: 15`, `periodSeconds: 30`, `failureThreshold: 3`). |
| Labels & Alerts | Standard `app.kubernetes.io/name: snappymail` + `app.kubernetes.io/component: snappymail` labels. `snappymail-alerts.yaml` (`PrometheusRule` `monitoring/snappymail`, label `release: prom`) with dual-KSM deduplicated `SnappyMailUnavailable`, `SnappyMailRestartLooping`, and `SnappyMailPVCAlmostFull` + promtool unit tests. Existing `VolSyncVolumeOutOfSync` automatically covers `default/snappymail-data`. |
| Renovate | Add `snappymail` to `kubernetes.managerFilePatterns` in `renovate.json` so `ghcr.io/the-djmaze/snappymail` (`v3.x.y`) and `registry.apps.nickv.me/library/busybox` stay tracked automatically. |

## Architecture

```mermaid
flowchart LR
  User["Remote Browser (homelab mTLS cert)"] -->|"HTTPS :443"| Envoy["Contour Envoy (projectcontour)"]
  Envoy -->|"ext_authz gRPC"| Authz["python-envoy-authz (cert check + OTel)"]
  Envoy -->|"HTTP :8888"| SM["SnappyMail pod (default, Recreate)"]
  SM -->|"RWO mount"| PVC[("PVC snappymail-data 5Gi (/var/lib/snappymail)")]
  PVC -. "VolSync Clone (every 30m, UID 82)" .-> Restic[("vmubthh01.s.nickv.me:/volsync-snappymail")]
  SM -->|"IMAP STARTTLS :143 (hairpin)"| Mail["vmubt1604mail01 (imap/smtp.somemissing.info)"]
  SM -->|"SMTP STARTTLS :587 (hairpin)"| Mail
  SM -->|"ManageSieve STARTTLS :4190"| Mail
```

### Upstream Startup & Declarative Domain Seeding

Upstream's `.docker/release/files/entrypoint.sh` executes on every container start:
1. Rewrites `<UPLOAD_MAX_SIZE>` and `<MEMORY_LIMIT>` in nginx/php-fpm configs and writes `/usr/local/etc/php/conf.d/cookies.ini` when `SECURE_COOKIES=true`.
2. Runs `chown -R www-data:www-data /var/lib/snappymail/`, `chmod 550 /var/lib/snappymail/`, and `find /var/lib/snappymail/ -type d -exec chmod 750 {} \;`.
3. If `/var/lib/snappymail/_data_/_default_/configs/application.ini` is absent, runs `php /snappymail/index.php` as `www-data`, which invokes `setup.php` to create the data tree (`configs`, `domains`, `plugins`, `storage`) and copy stock `app/domains/*` **only when each target file does not already exist** — skipping the whole block (including generating `<pod-hostname>.json`) when `domains/disabled` already exists.
4. Patches `application.ini` in place to direct logs to `stderr` and enable auth logging.
5. Starts `supervisord` (nginx on `8888` + php-fpm on `9000`) and, on first boot, hits `/?/AdminAppData/0/12345/` to generate `/var/lib/snappymail/_data_/_default_/admin_password.txt`.

Because `seed-domains` runs first as an `initContainer`:
- It runs `mkdir -p /var/lib/snappymail/_data_/_default_/domains` and copies `default.json` and `disabled` from the `snappymail-domains` ConfigMap into that directory, leaving `application.ini`, `admin_password.txt`, `storage/` (SQLite contacts & user preferences), and any non-wildcard domain files untouched.
- When `entrypoint.sh` runs immediately afterward, it sets `www-data:www-data` ownership on the seeded files, sees `domains/disabled` already present, and preserves the seeded `default.json`.
- Any ConfigMap edit to `snappymail-domains` triggers a pod restart via Stakater Reloader (`reloader.stakater.com/auto: "true"`), re-syncing `default.json` cleanly.
- **Trade-off:** Manual edits to the wildcard `*` domain in the SnappyMail Admin UI are overwritten on the next pod start; domain server parameters belong in `snappymail-domains` in Git.

### `default.json` Schema (verified against SnappyMail `v3.2.1`)

In `MailSo\Net\Enumerations\ConnectionSecurityType`, `0 = NONE`, `1 = SSL`, `2 = STARTTLS`, `9 = AUTO_DETECT`. In `RainLoop\Providers\Domain\DefaultDomain`, `default.json` encodes the `*` wildcard domain so every virtual mailbox hosted on `vmubt1604mail01` (`venenga.com`, `somemissing.info`, `newbieworks.org`, etc.) routes through `imap.somemissing.info` / `smtp.somemissing.info` while Dovecot rejects unknown accounts.

Key settings pinned in `snappymail-domains`:
- `IMAP`: `host: "imap.somemissing.info"`, `port: 143`, `type: 2`, `timeout: 300`, `shortLogin: false`, `lowerLogin: true`, `fast_simple_search: false` (uses Dovecot `flatcurve` FTS for body search), `authserv_ids: ["smtp.somemissing.info"]`, `ssl: { verify_peer: true, verify_peer_name: true, allow_self_signed: false, SNI_enabled: true, disable_compression: true, security_level: 1 }`.
- `SMTP`: `host: "smtp.somemissing.info"`, `port: 587`, `type: 2`, `timeout: 60`, `shortLogin: false`, `lowerLogin: true`, `useAuth: true`, `setSender: false` (lets aliases like `me@nickv.me` pass `mail01`'s `smtpd_sender_login_maps`), `usePhpMail: false`, same strict `ssl` block.
- `Sieve`: `enabled: true`, `host: "imap.somemissing.info"`, `port: 4190`, `type: 2`, `timeout: 10`, `shortLogin: false`, `lowerLogin: true`, same strict `ssl` block.
- `whiteList`: `""`.

### Backups & Disaster Recovery

- **VolSync mover UID/GID:** SnappyMail's `setup.php` creates subdirectories at `0700` owned by `www-data` (`82:82`), and `entrypoint.sh` enforces `chown -R www-data:www-data` + `0750` dirs. Setting `moverSecurityContext: { runAsUser: 82, runAsGroup: 82, fsGroup: 82 }` ensures the restic mover can read every file in the cloned volume.
- **Restore procedure:** Scale `deploy/snappymail` to `0` (or pause ArgoCD auto-sync), restore a restic snapshot via a VolSync `ReplicationDestination` into a fresh `5Gi` `zfs-generic-iscsi-csi` PVC, swap the PVC, and scale back to `1`. Even if the PVC is lost completely, mail itself lives on `vmubt1604mail01` — only SnappyMail UI preferences, local SQLite contacts, and the admin password live on the PVC.

### Monitoring & Alerts

SnappyMail does not expose a native Prometheus `/metrics` endpoint. Observability relies on:
- Native HTTP/TCP probes on port `8888`.
- Contour + `python-envoy-authz` OTel traces/logs for every request to `mail.apps.somemissing.info`.
- `snappymail-alerts.yaml` (`PrometheusRule` `monitoring/snappymail`, label `release: prom`), aggregating `kube-state-metrics` series with `min by` / `max by` (two KSM replicas):
  - `SnappyMailUnavailable` (`warning`, `for: 10m`): `min by (namespace, deployment) (kube_deployment_status_replicas_available{namespace="default", deployment="snappymail"}) < 1`
  - `SnappyMailRestartLooping` (`warning`): `max by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total{namespace="default", pod=~"snappymail-.*", container="snappymail"}[30m])) > 2`
  - `SnappyMailPVCAlmostFull` (`warning`, `for: 1h`): `max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_used_bytes{namespace="default", persistentvolumeclaim="snappymail-data"} / kubelet_volume_stats_capacity_bytes{namespace="default", persistentvolumeclaim="snappymail-data"}) > 0.8`
- Existing `VolSyncVolumeOutOfSync` (`volsync-alerts.yaml`) covers `default/snappymail-data` automatically.

## Prerequisites & Operational Gotchas (Owner / Out-of-Band)

1. **Create VolSync S3 bucket (before first sync):** Create bucket `volsync-snappymail` on `https://vmubthh01.s.nickv.me` (per `docs/agent-memory/reference_rustfs_s3_server.md`).
2. **Stale internal DNS CNAME for `mail.apps.somemissing.info`:** Verified 2026-12-03:
   - Public DNS (`1.1.1.1`) already resolves `mail.apps.somemissing.info` → `clmb.dyn.nickv.me` (`23.112.30.168`, Contour edge), matching `vikunja.apps.somemissing.info`.
   - Internal LAN DNS currently has a manual `CNAME mail.apps.somemissing.info -> vmubt1604mail01.homelab.somemissing.info` (`172.16.1.125`). Because `external-dns` enforces TXT ownership records (`--txt-prefix=external-dns-`), it will not overwrite this manual CNAME. Verify no LAN mail client relies on `mail.apps.somemissing.info`, then delete the manual internal CNAME so `external-dns` publishes `mail.apps.somemissing.info` → Contour (`192.168.240.13`) for LAN access too.
3. **ManageSieve (`imap.somemissing.info:4190`):** Currently `4190` is not forwarded at the edge (and hairpin NAT SNATs to `172.16.3.253`/`.254`, outside `mail01`'s current UFW allowlist for `4190`). Owner will adjust routing/DNS/UFW so `imap.somemissing.info:4190` is reachable from the cluster. IMAP (`143`) and SMTP (`587`) work immediately without waiting for this fix. Note also that only `nick@venenga.com` currently uses the ManageSieve directory layout (`~/sieve/main.sieve`); the other four mailboxes on `mail01` still have plain-file `~/.dovecot.sieve`.
4. **Admin panel password:** Generated on first boot at `/var/lib/snappymail/_data_/_default_/admin_password.txt`. Read it once with `kubectl -n default exec deploy/snappymail -- cat /var/lib/snappymail/_data_/_default_/admin_password.txt` to sign in at `https://mail.apps.somemissing.info/?admin` and optionally store/rotate it in Bitwarden.

## File Structure

| File | Responsibility |
|---|---|
| `snappymail.yaml` (create) | `ConfigMap` (`snappymail-domains`), `PersistentVolumeClaim` (`snappymail-data`), `ExternalSecret` (`restic-repo-snappymail`), VolSync `ReplicationSource` (`snappymail-data`), `Service` (`snappymail`), `Deployment` (`snappymail` + `seed-domains` initContainer), `Certificate` (`mail-apps-somemissing-info-cert`), Contour mTLS `HTTPProxy` (`mail-apps-somemissing-info`) |
| `snappymail-alerts.yaml` (create) | `PrometheusRule` `monitoring/snappymail` (`SnappyMailUnavailable`, `SnappyMailRestartLooping`, `SnappyMailPVCAlmostFull`) |
| `.ci/test/prom-rules/snappymail-alerts.test.yaml` (create) | Promtool unit tests covering dual-KSM deduplication, scoping, and thresholds |
| `renovate.json` (modify) | Add `snappymail` to `kubernetes.managerFilePatterns` |

## What's Left to the Builder

- Exact YAML formatting, probe timing tweaks if needed during validation, and promtool test fixture series values.
- Creating a clean branch (or worktree) off `main` before committing manifests (do not mix into `feat/papra`).

## Verification Criteria

### Pre-merge (CI / local)
1. `sh .ci/validate.sh` passes (strict kubeconform over `snappymail.yaml` and `snappymail-alerts.yaml`).
2. `sh .ci/validate-pluto.sh` passes with zero removed APIs.
3. `sh .ci/validate-prom-rules.sh` passes including `.ci/test/prom-rules/snappymail-alerts.test.yaml`.
4. `sh .ci/verify-images.sh` confirms `ghcr.io/the-djmaze/snappymail:v3.2.1` exists upstream.

### Post-merge (live cluster)
1. Bucket `volsync-snappymail` exists on `https://vmubthh01.s.nickv.me` and stale internal CNAME for `mail.apps.somemissing.info` is removed so `external-dns` owns it.
2. ArgoCD `vmubtkube-a` syncs all SnappyMail resources; `deploy/snappymail` reaches `Ready` with zero restarts, `seed-domains` completes cleanly, and `/var/lib/snappymail/_data_/_default_/domains/default.json` matches the ConfigMap.
3. `Certificate/mail-apps-somemissing-info-cert` is `Ready` and `HTTPProxy/mail-apps-somemissing-info` is `valid`.
4. **mTLS gate:** `https://mail.apps.somemissing.info/` rejects connections without a homelab client cert at TLS handshake, and returns `200` with a valid client cert (with `Set-Cookie` carrying `Secure; HttpOnly`).
5. **Mail end-to-end:** Sign in as `nick@venenga.com` at `https://mail.apps.somemissing.info`, verify folders load and body search uses `mail01` FTS, send a test message via `smtp.somemissing.info:587` (and verify sending as an alias works), and verify Sieve filter editing once `imap.somemissing.info:4190` routing is fixed.
6. **Backup:** Verify VolSync `ReplicationSource/snappymail-data` completes its first sync (`lastSyncTime` populated, `volsync_volume_out_of_sync{obj_namespace="default",obj_name="snappymail-data"} == 0`).
