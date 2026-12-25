# SnappyMail Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deploy SnappyMail `v3.2.1` to `vmubtkube-a` in namespace `default` as an mTLS-protected remote webmail client at `https://mail.apps.somemissing.info` pointing at `vmubt1604mail01` (`imap.somemissing.info`, `smtp.somemissing.info`) with VolSync backups, Prometheus alerts, and Renovate tracking.

**Architecture:** Single root manifest `snappymail.yaml` in `default` running the official `ghcr.io/the-djmaze/snappymail:v3.2.1` image behind Contour `HTTPProxy` + homelab mTLS (`ca-ha-homelab-somemissing-info-tls` + `python-envoy-authz`). A `busybox` `initContainer` seeds `/var/lib/snappymail/_data_/_default_/domains/{default.json,disabled}` on every boot so upstream `entrypoint.sh`'s `chown -R` never hits a read-only ConfigMap mount, while user state, `application.ini`, `admin_password.txt`, and SQLite contacts persist on a `5Gi` `zfs-generic-iscsi-csi` PVC backed up every 30 minutes via VolSync.

**Tech Stack:** Kubernetes manifests (ArgoCD GitOps, ServerSideApply), Contour `HTTPProxy`, cert-manager (`cert-manager-webhook-dnsimple-production`), External Secrets Operator, VolSync (restic → `vmubthh01.s.nickv.me`), Prometheus Operator (`PrometheusRule` + `promtool`), kubeconform, pluto, Renovate.

**Spec:** `docs/superpowers/specs/2026-12-03-snappymail-design.md`

**Status:** completed — SnappyMail is live in namespace `default`.

## Global Constraints

- Execute from a clean git branch or worktree based on `main` (never commit SnappyMail changes onto `feat/papra`; copy/preserve `docs/superpowers/specs/2026-12-03-snappymail-design.md` onto the new branch and stage explicit paths only — never blanket `git add`).
- Namespace: `default` for all workload/storage/proxy/backup resources; `monitoring` for `PrometheusRule/snappymail` (`labels.release: prom`).
- Images: `ghcr.io/the-djmaze/snappymail:v3.2.1` (main container) and `registry.apps.nickv.me/library/busybox:1.38.0` (`seed-domains` initContainer).
- Security & runtime: `automountServiceAccountToken: false`, pod `seccompProfile.type: RuntimeDefault`, `fsGroup: 82`, `fsGroupChangePolicy: OnRootMismatch`; main container runs as root (required by upstream `entrypoint.sh` `chown -R` + `supervisord`); never mount a ConfigMap inside `/var/lib/snappymail`.
- Resources (memory-limit-only convention, no CPU limits): `seed-domains` requests `10m`/`16Mi`, limit `64Mi`; `snappymail` requests `50m`/`128Mi`, limit `512Mi`.
- Labels on workload resources (`Service`, `Deployment`, Pod template): `app.kubernetes.io/name: snappymail` and `app.kubernetes.io/component: snappymail`.
- TLS & mTLS: `HTTPProxy` enforces `optionalClientCertificate: false` with existing `default/ca-ha-homelab-somemissing-info-tls` and `authorization.extensionRef: projectcontour/python-envoy-authz`; all IMAP/SMTP/Sieve connections keep `verify_peer: true` and `verify_peer_name: true`.
- Never commit mailbox passwords, admin passwords, or Bitwarden secret values to Git.

## Review Focus

1. **Untracked-file false pass in CI scripts:** `.ci/validate.sh`, `.ci/validate-pluto.sh`, and `.ci/validate-prom-rules.sh` enumerate manifests via `git ls-files '*.yaml'`; an untracked new file is silently skipped. Pinned in Tasks 1 and 2 via `git add -N` and checking `git ls-files` output before running validation.
2. **Read-only mount inside `/var/lib/snappymail` breaks startup:** Upstream `entrypoint.sh` runs `chown -R www-data:www-data /var/lib/snappymail/` and `find ... -exec chmod 750` under `set -eu`; any ConfigMap mounted under `/var/lib/snappymail` crashes the pod. Pinned in Task 1's structural `yq` check asserting `snappymail` mounts only `data` at `/var/lib/snappymail` while `domains` mounts only on `seed-domains` at `/seed`.
3. **VolSync mover permission denied on `www-data` `0700` dirs:** SnappyMail's `setup.php` creates `0700` dirs owned by Alpine `www-data` (`82:82`); a mismatched `moverSecurityContext` breaks backups silently. Pinned in Task 1's `yq` assertion verifying `runAsUser`, `runAsGroup`, and `fsGroup` all equal `82`.
4. **Shared `default` namespace alert noise:** Putting `snappymail` in `default` alongside `selfoss`, `mumble`, `searxng`, `vikunja`, and VolSync mover pods risks cross-app false alerts if PromQL selectors are too loose. Pinned in Task 2's promtool tests with decoy `default` pods (`selfoss-*`, `volsync-src-snappymail-data`), decoy `seed-domains` initContainer, and decoy `selfoss-data` PVC.
5. **Dual kube-state-metrics replica duplicate alerts:** Two KSM replicas emit duplicate series with distinct `instance` labels; unaggregated expressions double-fire. Pinned in Task 2's promtool tests supplying both `10.0.0.1:8080` and `10.0.0.2:8080` and asserting a single alert fires.

---

### Task 1: Create `snappymail.yaml` workload, storage, VolSync backup, and mTLS proxy

**Files:**
- Create: `snappymail.yaml`
- Reference: `selfoss.yaml`, `mumble.yaml`, `searxng.yaml`, `proxy_homeassistant.yaml`

**Interfaces:**
- Consumes: existing `default/ca-ha-homelab-somemissing-info-tls` Secret (from `proxy_homeassistant.yaml`), `ClusterSecretStore/default`, `ClusterIssuer/cert-manager-webhook-dnsimple-production`, `ExtensionService/projectcontour/python-envoy-authz`, StorageClasses `zfs-generic-iscsi-csi` (default) and `zfs-generic-iscsi-csi-ephemeral`.
- Produces: `Deployment/snappymail` (namespace `default`, container `snappymail`, pods `snappymail-*`), `PersistentVolumeClaim/snappymail-data` (namespace `default`), `ReplicationSource/snappymail-data` (namespace `default`), `Service/snappymail` (port `80` → `8888`), `HTTPProxy/mail-apps-somemissing-info`. Task 2's Prometheus alerts select on these exact resource/container names; Task 3 registers `snappymail.yaml` in `renovate.json`.

- [ ] **Step 1: Verify clean branch/worktree based on `main`**

Confirm the working branch is a new feature branch (e.g. `feat/snappymail`) created off `main` (not `feat/papra`) and contains `docs/superpowers/specs/2026-12-03-snappymail-design.md` and `docs/superpowers/plans/2026-12-04-snappymail.md`.

Run:
```bash
git branch --show-current && git merge-base --is-ancestor main HEAD && test -f docs/superpowers/specs/2026-12-03-snappymail-design.md
```
Expected: branch name is not `feat/papra` or `main`, exit code `0`.

- [ ] **Step 2: Author `snappymail.yaml` in namespace `default`**

Create `snappymail.yaml` containing these 8 resources in order:

1. **`ConfigMap/snappymail-domains`** (`namespace: default`):
   - `data.disabled`: `""` (empty string; its existence tells upstream `setup.php` to skip copying stock domains and generating `<pod-hostname>.json`).
   - `data["default.json"]`: valid JSON wildcard (`*`) domain config matching SnappyMail `v3.2.1` `RainLoop\Model\Domain::fromArray`:
     - `IMAP`: `host: "imap.somemissing.info"`, `port: 143`, `type: 2`, `timeout: 300`, `shortLogin: false`, `lowerLogin: true`, `sasl: ["SCRAM-SHA3-512", "SCRAM-SHA-512", "SCRAM-SHA-256", "SCRAM-SHA-1", "PLAIN", "LOGIN"]`, `ssl: { verify_peer: true, verify_peer_name: true, allow_self_signed: false, SNI_enabled: true, disable_compression: true, security_level: 1 }`, `authserv_ids: ["smtp.somemissing.info"]`, `disabled_capabilities: ["METADATA", "OBJECTID", "PREVIEW", "STATUS=SIZE"]`, `use_expunge_all_on_delete: false`, `fast_simple_search: false`, `force_select: false`, `message_all_headers: false`, `message_list_limit: 10000`, `search_filter: ""`.
     - `SMTP`: `host: "smtp.somemissing.info"`, `port: 587`, `type: 2`, `timeout: 60`, `shortLogin: false`, `lowerLogin: true`, same `sasl` and strict `ssl` blocks, `useAuth: true`, `setSender: false`, `usePhpMail: false`.
     - `Sieve`: `enabled: true`, `host: "imap.somemissing.info"`, `port: 4190`, `type: 2`, `timeout: 10`, `shortLogin: false`, `lowerLogin: true`, same `sasl` and strict `ssl` blocks.
     - `whiteList: ""`.
2. **`PersistentVolumeClaim/snappymail-data`** (`namespace: default`):
   - `metadata.annotations["argocd.argoproj.io/sync-options"]: Prune=confirm`
   - `spec.accessModes: [ReadWriteOncePod]`, `spec.resources.requests.storage: 5Gi` (uses default StorageClass `zfs-generic-iscsi-csi`).
3. **`ExternalSecret/restic-repo-snappymail`** (`namespace: default`, `external-secrets.io/v1`):
   - Mirrors `mumble.yaml` / `vikunja.yaml`: `refreshInterval: 300s`, `ClusterSecretStore/default`, target template with `RESTIC_REPOSITORY: s3:https://vmubthh01.s.nickv.me:/volsync-snappymail`, `RESTIC_PASSWORD`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` from Bitwarden keys `volsync-restic-password-1`, `volsync-restic-repo-id-1`, `volsync-restic-repo-secret-1`.
4. **`ReplicationSource/snappymail-data`** (`namespace: default`, `volsync.backube/v1alpha1`):
   - `sourcePVC: snappymail-data`, `trigger.schedule: "*/30 * * * *"`, `restic.repository: restic-repo-snappymail`, `pruneIntervalDays: 14`, `cacheCapacity: 1Gi`, `moverSecurityContext: { runAsUser: 82, runAsGroup: 82, fsGroup: 82 }`, `retain: { hourly: 6, daily: 5, weekly: 4, monthly: 3, yearly: 0 }`, `copyMethod: Clone`, `storageClassName: zfs-generic-iscsi-csi-ephemeral`, `cacheStorageClassName: zfs-generic-iscsi-csi-ephemeral`.
5. **`Service/snappymail`** (`namespace: default`):
   - `ClusterIP`, labels + selector `app.kubernetes.io/name: snappymail` and `app.kubernetes.io/component: snappymail`, port `http` (`80` → `targetPort: http`).
6. **`Deployment/snappymail`** (`namespace: default`):
   - `annotations["reloader.stakater.com/auto"]: "true"`, `replicas: 1`, `strategy.type: Recreate`, `selector.matchLabels` matching `app.kubernetes.io/name: snappymail` and `app.kubernetes.io/component: snappymail`.
   - `template.spec`: `automountServiceAccountToken: false`, `securityContext: { seccompProfile: { type: RuntimeDefault }, fsGroup: 82, fsGroupChangePolicy: OnRootMismatch }`.
   - `initContainers[0]` (`seed-domains`): `image: registry.apps.nickv.me/library/busybox:1.38.0`, `command: ["/bin/sh", "-eu", "-c"]`, args creating `/var/lib/snappymail/_data_/_default_/domains` and copying `/seed/default.json` and `/seed/disabled` into it, mounts `data` at `/var/lib/snappymail` and `domains` (`readOnly: true`) at `/seed`, resources requests `10m`/`16Mi`, limit `64Mi`.
   - `containers[0]` (`snappymail`): `image: ghcr.io/the-djmaze/snappymail:v3.2.1`, port `http` (`containerPort: 8888`, TCP), env `UPLOAD_MAX_SIZE: "25M"`, `MEMORY_LIMIT: "256M"`, `SECURE_COOKIES: "true"`, `startupProbe` (TCP `http`, `periodSeconds: 5`, `failureThreshold: 12`), `readinessProbe` (HTTP GET `/` on `http`, `periodSeconds: 10`, `failureThreshold: 3`), `livenessProbe` (HTTP GET `/` on `http`, `initialDelaySeconds: 15`, `periodSeconds: 30`, `failureThreshold: 3`), mounts ONLY `data` at `/var/lib/snappymail`, resources requests `50m`/`128Mi`, limit `512Mi`.
   - `volumes`: `data` (`persistentVolumeClaim.claimName: snappymail-data`) and `domains` (`configMap.name: snappymail-domains`).
7. **`Certificate/mail-apps-somemissing-info-cert`** (`namespace: default`, `cert-manager.io/v1`):
   - `secretName: mail-apps-somemissing-info-tls`, `issuerRef: { name: cert-manager-webhook-dnsimple-production, kind: ClusterIssuer }`, `commonName: &cn mail.apps.somemissing.info`, `dnsNames: [*cn]`.
8. **`HTTPProxy/mail-apps-somemissing-info`** (`namespace: default`, `projectcontour.io/v1`):
   - `virtualhost.fqdn: mail.apps.somemissing.info`, `tls.secretName: mail-apps-somemissing-info-tls`, `tls.clientValidation: { caSecret: ca-ha-homelab-somemissing-info-tls, optionalClientCertificate: false }`, `authorization.extensionRef: { name: python-envoy-authz, namespace: projectcontour }`.
   - Single route matching `prefix: /` → `snappymail:80`, `timeoutPolicy: { response: 5m, idle: 300s }`.

- [ ] **Step 3: Run structural and JSON config assertions (pins Review Focus #2 and #3)**

Run:
```bash
yq 'select(.kind == "ConfigMap") | .data["default.json"]' snappymail.yaml | jq -e '
  .IMAP.host == "imap.somemissing.info" and .IMAP.port == 143 and .IMAP.type == 2 and
  .IMAP.fast_simple_search == false and .IMAP.authserv_ids == ["smtp.somemissing.info"] and
  .IMAP.ssl.verify_peer == true and .IMAP.ssl.verify_peer_name == true and
  .SMTP.host == "smtp.somemissing.info" and .SMTP.port == 587 and .SMTP.type == 2 and
  .SMTP.useAuth == true and .SMTP.setSender == false and
  .SMTP.ssl.verify_peer == true and .SMTP.ssl.verify_peer_name == true and
  .Sieve.enabled == true and .Sieve.host == "imap.somemissing.info" and .Sieve.port == 4190 and .Sieve.type == 2 and
  .Sieve.ssl.verify_peer == true and .Sieve.ssl.verify_peer_name == true
' >/dev/null
yq -e 'select(.kind == "Deployment") | .spec.template.spec.containers[0].volumeMounts | length == 1 and .[0].mountPath == "/var/lib/snappymail"' snappymail.yaml >/dev/null
yq -e 'select(.kind == "ReplicationSource") | .spec.restic.moverSecurityContext | .runAsUser == 82 and .runAsGroup == 82 and .fsGroup == 82' snappymail.yaml >/dev/null
yq -e 'select(.kind == "HTTPProxy") | .spec.virtualhost.tls.clientValidation.optionalClientCertificate == false' snappymail.yaml >/dev/null
```
Expected: all four commands exit `0`.

- [ ] **Step 4: Register with Git index and run schema, deprecation, and image checks (pins Review Focus #1)**

Run:
```bash
git add -N snappymail.yaml
git ls-files snappymail.yaml | grep -qx 'snappymail.yaml'
env KUBECONFORM_CACHE=.tmp/kubeconform-cache SCHEMA_MIRROR=.tmp/schemas sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/verify-images.sh
```
Expected: `snappymail.yaml` appears in `git ls-files`; `validate.sh` prints `All manifests valid.`; `validate-pluto.sh` prints `No removed APIs for target version.`; `verify-images.sh` prints `ok      ghcr.io/the-djmaze/snappymail:v3.2.1` and `missing=0`.

- [ ] **Step 5: Commit `snappymail.yaml` (and the design spec if untracked on this branch)**

```bash
git add docs/superpowers/specs/2026-12-03-snappymail-design.md docs/superpowers/plans/2026-12-04-snappymail.md snappymail.yaml
git commit -m "feat(snappymail): deploy SnappyMail webmail behind mTLS"
```

---

### Task 2: Add Prometheus alerts and promtool unit tests (`snappymail-alerts.yaml`)

**Files:**
- Create: `.ci/test/prom-rules/snappymail-alerts.test.yaml`
- Create: `snappymail-alerts.yaml`
- Reference: `papra-alerts.yaml`, `.ci/test/prom-rules/papra-alerts.test.yaml`

**Interfaces:**
- Consumes: `Deployment/snappymail` (namespace `default`, container `snappymail`, pods `snappymail-*`) and `PersistentVolumeClaim/snappymail-data` (namespace `default`) from Task 1.
- Produces: `PrometheusRule/snappymail` in namespace `monitoring` (`labels.release: prom`, extracted by `.ci/validate-prom-rules.sh` as `monitoring/snappymail.yaml`) and unit test suite `.ci/test/prom-rules/snappymail-alerts.test.yaml`.

- [ ] **Step 1: Write failing promtool unit tests in `.ci/test/prom-rules/snappymail-alerts.test.yaml` (pins Review Focus #4 and #5)**

Model directly on `.ci/test/prom-rules/papra-alerts.test.yaml` with `rule_files: [monitoring/snappymail.yaml]` and `evaluation_interval: 1m`. Include four test cases:
1. `healthy snappymail deployment, pod, and PVC stay quiet`: dual KSM replicas (`10.0.0.1:8080`, `10.0.0.2:8080`), 1 available replica, 0 restarts, PVC at `2e9 / 5e9` → at `eval_time: 2h`, `exp_alerts: []` for all three alerts.
2. `snappymail unavailable for 10m fires once across dual KSM replicas; decoys ignored`: dual KSM series for `default/snappymail` at `0+0x30`, plus decoy `default/selfoss` at `0+0x30` → silent at `5m`, fires exactly once at `15m` with `severity: warning`, `namespace: default`, `deployment: snappymail`, summary `SnappyMail deployment has no available replicas`.
3. `snappymail restart looping fires once across dual KSM replicas; decoys in default ignored`: dual KSM series for `default/snappymail-abc` container `snappymail` at `0 0 1 2 3 4+0x30`, plus decoys in `default`: `snappymail-abc` container `seed-domains`, `selfoss-xyz` container `selfoss`, and `volsync-src-snappymail-data-1` container `restic` all restarting `0 1 2 3 4 5+0x30` → at `10m`, fires exactly once for `pod: snappymail-abc`, `container: snappymail`, `severity: warning`.
4. `snappymail PVC over 80 percent for 1h fires; 80 percent and decoy PVCs stay quiet`: `default/snappymail-data` at `4.0e9+0x30 4.2e9+0x90` over `5.0e9+0x121` capacity, plus decoy `default/selfoss-data` at `9.5e9 / 10e9` → silent at `30m` and `1h`, fires once at `2h` for `persistentvolumeclaim: snappymail-data` (`84%` full, `severity: warning`).

- [ ] **Step 2: Run `.ci/validate-prom-rules.sh` to verify the new test fails before the rule exists**

Run: `sh .ci/validate-prom-rules.sh`
Expected: FAIL because `monitoring/snappymail.yaml` does not exist yet.

- [ ] **Step 3: Create `snappymail-alerts.yaml`**

Create `PrometheusRule` `monitoring/snappymail` (`apiVersion: monitoring.coreos.com/v1`, `labels.release: prom`, group `name: snappymail`) with the three rules from the spec (all `labels.severity: warning`):
- `SnappyMailUnavailable` (`for: 10m`):
  `min by (namespace, deployment) (kube_deployment_status_replicas_available{namespace="default", deployment="snappymail"}) < 1`
- `SnappyMailRestartLooping`:
  `max by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total{namespace="default", pod=~"snappymail-.*", container="snappymail"}[30m])) > 2`
- `SnappyMailPVCAlmostFull` (`for: 1h`):
  `max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_used_bytes{namespace="default", persistentvolumeclaim="snappymail-data"} / kubelet_volume_stats_capacity_bytes{namespace="default", persistentvolumeclaim="snappymail-data"}) > 0.8`

Match annotations word-for-word with the expected assertions in `.ci/test/prom-rules/snappymail-alerts.test.yaml` (using `{{ $value }}`, `{{ $labels.pod }}`, and `{{ $value | humanizePercentage }}` as in `papra-alerts.yaml`).

- [ ] **Step 4: Register with Git index and run Prometheus and schema validation (pins Review Focus #1)**

Run:
```bash
git add -N snappymail-alerts.yaml
git ls-files snappymail-alerts.yaml | grep -qx 'snappymail-alerts.yaml'
sh .ci/validate-prom-rules.sh
sh .ci/validate-prom-selectors.sh
env KUBECONFORM_CACHE=.tmp/kubeconform-cache SCHEMA_MIRROR=.tmp/schemas sh .ci/validate.sh
sh .ci/validate-pluto.sh
```
Expected: `All ... PrometheusRules pass promtool check rules.`, `All rule unit tests passed.`, selector check passes, `All manifests valid.`, `No removed APIs for target version.`.

- [ ] **Step 5: Commit alerts and unit tests**

```bash
git add snappymail-alerts.yaml .ci/test/prom-rules/snappymail-alerts.test.yaml
git commit -m "feat(snappymail): add Prometheus alerts and promtool tests"
```

---

### Task 3: Register `snappymail.yaml` in Renovate and run full pre-merge checks

**Files:**
- Modify: `renovate.json:24-31`

**Interfaces:**
- Consumes: `snappymail.yaml` from Task 1.
- Produces: Renovate `kubernetes` manager coverage for `ghcr.io/the-djmaze/snappymail` and `registry.apps.nickv.me/library/busybox` in `snappymail.yaml`.

- [ ] **Step 1: Add `snappymail` to `kubernetes.managerFilePatterns` in `renovate.json`**

Insert `snappymail` in alphabetical order between `selfoss` and `snmp-exporter` in the root-manifest regex on line 27 of `renovate.json`:
`...|selfoss|snappymail|snmp-exporter|...`

- [ ] **Step 2: Validate `renovate.json` syntax, pattern match, and full CI suite**

Run:
```bash
jq -e '.kubernetes.managerFilePatterns | map(select(contains("snappymail"))) | length == 1' renovate.json >/dev/null
env KUBECONFORM_CACHE=.tmp/kubeconform-cache SCHEMA_MIRROR=.tmp/schemas sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-prom-rules.sh
sh .ci/validate-prom-selectors.sh
sh .ci/verify-images.sh
```
Expected: all six commands exit `0`.

- [ ] **Step 3: Commit `renovate.json`**

```bash
git add renovate.json
git commit -m "chore(renovate): track snappymail.yaml images"
```

---

### Task 4: Out-of-band prerequisites & post-merge live cluster verification

> **Note:** Run Step 1–2 before (or alongside) merging the PR; run Step 3–6 after ArgoCD syncs `main`. No repository edits are made in this task.

- [ ] **Step 1: Create VolSync S3 bucket on `vmubthh01.s.nickv.me`**

Create bucket `volsync-snappymail` on `https://vmubthh01.s.nickv.me` using the repo's rustfs S3 workflow (`docs/agent-memory/reference_rustfs_s3_server.md`). Verify the bucket exists.

- [ ] **Step 2: Resolve stale internal DNS CNAME for `mail.apps.somemissing.info`**

Verify no LAN mail client depends on `mail.apps.somemissing.info` resolving to `172.16.1.125`, then remove the manual internal `CNAME mail.apps.somemissing.info -> vmubt1604mail01.homelab.somemissing.info` in OPNsense/DNS so `external-dns` can publish `mail.apps.somemissing.info` → Contour (`192.168.240.13`) once the `HTTPProxy` syncs.

- [ ] **Step 3: Verify ArgoCD sync, pod startup, and seeded domain config**

Run:
```bash
kubectl -n default rollout status deploy/snappymail --timeout=3m
kubectl -n default get pod -l app.kubernetes.io/name=snappymail
kubectl -n default logs deploy/snappymail -c seed-domains
kubectl -n default exec deploy/snappymail -- cat /var/lib/snappymail/_data_/_default_/domains/default.json
```
Expected: pod `1/1 Running` with `0` restarts; `default.json` matches `ConfigMap/snappymail-domains`; no `chown`/`chmod` errors in `snappymail` logs.

- [ ] **Step 4: Verify Certificate, HTTPProxy, and mTLS gate**

Run:
```bash
kubectl -n default get certificate mail-apps-somemissing-info-cert
kubectl -n default get httpproxy mail-apps-somemissing-info
dig +short mail.apps.somemissing.info
```
Expected: `Certificate` `READY=True`, `HTTPProxy` `STATUS=valid`, internal DNS resolves to Contour (`192.168.240.13`). Verify via `curl` or browser that `https://mail.apps.somemissing.info/` fails TLS handshake without a homelab client cert and returns `200` (with `Secure; HttpOnly` session cookie) with a valid client cert.

- [ ] **Step 5: Verify mail end-to-end and admin panel bootstrap**

1. Retrieve the first-boot admin password (do not log to transcripts/git):
   `kubectl -n default exec deploy/snappymail -- cat /var/lib/snappymail/_data_/_default_/admin_password.txt`
   and confirm `https://mail.apps.somemissing.info/?admin` loads.
2. Sign in at `https://mail.apps.somemissing.info` as `nick@venenga.com`:
   - Confirm folders list over `imap.somemissing.info:143` (STARTTLS) and a body search returns fast FTS results.
   - Send a test message over `smtp.somemissing.info:587` (STARTTLS + AUTH) and confirm alias sending works.
   - Once `imap.somemissing.info:4190` routing/UFW is fixed out-of-band, open Filters in SnappyMail and confirm `main` sieve script loads from `mail01`.

- [ ] **Step 6: Verify VolSync backup completion**

Run:
```bash
kubectl -n default get replicationsource snappymail-data -o yaml | yq '.status | {lastSyncTime, lastSyncDuration, latestMoverStatus}'
```
Expected: `lastSyncTime` populated and `latestMoverStatus.result == "Successful"` (and Prometheus `volsync_volume_out_of_sync{obj_namespace="default",obj_name="snappymail-data"} == 0`).
