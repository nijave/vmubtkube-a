# Gickup hourly git mirror CronJob Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deploy a gickup CronJob that mirrors the explicit repository list (initially only `https://github.com/teogabrielofc/miragem`) into a bare-mirror tree on a 5 GiB cluster PVC every hour.

**Architecture:** A new `gickup` ArgoCD Application applies a namespace, PVC, ConfigMap, deny-ingress NetworkPolicy, and hourly CronJob. gickup runs once per Job (`gitcmd: true`) with a static `source.any` allowlist and a local bare-mirror destination; a PrometheusRule alerts on failed Jobs, stale last-success time, and high PVC usage.

**Tech Stack:** Kubernetes 1.37, ArgoCD Application (directory source), `batch/v1` CronJob, `zfs-generic-iscsi-csi` (democratic-csi over ZFS `midline`), gickup `v0.10.48` rootless image via `registry.apps.nickv.me`, Prometheus Operator `PrometheusRule`, `promtool`, `yq`, kubeconform, pluto.

**Spec:** `docs/superpowers/specs/2026-12-25-gickup-git-mirror-design.md`

> **Status: completed (2026-12-25); merged in PRs #2000 (docs) and #2001 (implementation), live verification done 2026-12-26.**

### Execution record

- **Deviations:** `GickupJobFailed` uses `kube_job_failed{..., condition="true"}`
  (the KSM v2.21.0 terminal JobFailed-condition metric) instead of `status.failed`
  or an unscoped `kube_job_failed`. `GickupPVCAlmostFull` was removed in a
  follow-up because kubelet only exports `kubelet_volume_stats` while a pod
  mounts the PVC, so the hourly short-lived Job never produced the series and the
  alert could never fire; disk exhaustion surfaces through `GickupJobFailed`.
- **Live verification (2026-12-26):** ArgoCD Application `gickup`
  Synced/Healthy; PVC `gickup-mirror` Bound 5Gi; first scheduled Job cloned
  `/mirror/github.com/teogabrielofc/miragem.git` (83.6M) with matching heads/tags;
  second run reported already up-to-date; `GickupJobFailed` fired and cleared on
  a disposable failed Job.

## Global Constraints

- **Explicit one-entry scope.** The gickup ConfigMap has exactly one `source.any` entry: `url: https://github.com/teogabrielofc/miragem` with `user: teogabrielofc`. Do not add other repos, remotes, `3rd` origins, or discovery sources.
- **Mirror layout and flags.** `destination.local[0]`: `path: /mirror`, `structured: true`, `bare: true`, `mirror: true`, `lfs: false`. Top-level `gitcmd: true`. No `cron:`, `issues`, `wiki`, `zip`, or `keep` keys.
- **Names and namespace.** Namespace `gickup`; ArgoCD Application `gickup`; ConfigMap `gickup-config`; PVC `gickup-mirror`; CronJob `gickup`; NetworkPolicy `deny-ingress`; PrometheusRule `monitoring/gickup`.
- **Storage.** PVC `gickup-mirror` requests `5Gi`, `ReadWriteOnce`, `storageClassName: zfs-generic-iscsi-csi`, annotation `argocd.argoproj.io/sync-options: Prune=confirm`. No VolSync.
- **Image.** `registry.apps.nickv.me/buddyspencer/gickup:0.10.48-rootless@sha256:2def44cb8572de754ea5bb44d30f2d38cfe40140d79010ce86c937d9ec3cd54a`, annotated `# renovate: datasource=docker depName=buddyspencer/gickup`, `imagePullPolicy: IfNotPresent`.
- **CronJob values.** `schedule: "0 * * * *"`, `concurrencyPolicy: Forbid`, `startingDeadlineSeconds: 300`, `successfulJobsHistoryLimit: 3`, `failedJobsHistoryLimit: 3`, `backoffLimit: 1`, `activeDeadlineSeconds: 3300`, `ttlSecondsAfterFinished: 86400`, `restartPolicy: Never`.
- **Security.** No Service, ServiceAccount, Secret, RBAC, or `HTTPProxy`. Pod: `runAsNonRoot: true`, UID/GID/fsGroup `65532`, `fsGroupChangePolicy: OnRootMismatch`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`. Container: `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, drop `ALL` capabilities, `HOME=/tmp`, writable `/tmp` `emptyDir` with `sizeLimit: 1Gi`, config read-only at `/config`, PVC at `/mirror`. Resources: requests `100m`/`256Mi`, limits `2`/`2Gi` (cpu/memory).
- **Alerts.** `GickupJobFailed` (warning, `for: 5m`), `GickupMirrorStale` (warning, `for: 30m`, >2h or absent), `GickupPVCAlmostFull` (warning, `for: 1h`, >80%). Exact rule text and tests are in Task 2.
- **Git hygiene.** Work in a feature branch/worktree off `main` after the docs PR (spec + plan) is merged; stage explicit paths only, never `git add -A`; run `git diff --cached --check`; commit per task.
- **Validation commands.** Stage new paths before running validators: `.ci/validate.sh`, `.ci/validate-prom-rules.sh`, and `.ci/validate-pluto.sh` enumerate `git ls-files`. Do not print secrets (none are expected in this change).

## Review Focus

1. **Scope drift in the ConfigMap.** A stray `source.any` entry, comment, or copied second repo would silently mirror an unintended repository; pinned by Task 1's exact one-entry `yq` assertion.
2. **Mirror semantics drift.** Losing `gitcmd: true`, `structured: true`, `bare: true`, `mirror: true`, or setting a cron/token/keep key changes where or how repos are mirrored; pinned by Task 1's fan-out assertions on `conf.yml`.
3. **Rootless write failure.** The rootless image runs as UID 65532 and the root filesystem is read-only; a missing writable `/tmp`, wrong fsGroup, or non-writable PVC mount makes every run fail; pinned by Task 1's security-context assertions and Task 3's live Job/mirror-pod checks.
4. **Unreachable listed repo or stale schedule.** A listed repo that 404s makes gickup exit 1 and must fire `GickupJobFailed`; a CronJob that stops succeeding without leaving a failed Job (suspended/stuck) must fire `GickupMirrorStale`; pinned by Task 2's promtool tests.
5. **PVC capacity exhaustion.** Mirror growth beyond 80% must alert while there is still room for expansion; pinned by Task 2's `GickupPVCAlmostFull` test and Task 3's `df`/alert checks.

---

## File Structure

| File | Responsibility |
|---|---|
| `application.gickup.yaml` (create) | ArgoCD Application pointing at `gickup/` |
| `gickup/namespace.gickup.yaml` (create) | Namespace `gickup` |
| `gickup/pvc.gickup.yaml` (create) | 5 GiB mirror PVC on `zfs-generic-iscsi-csi` |
| `gickup/configmap.gickup.yaml` (create) | gickup `conf.yml`: one explicit source, local mirror destination |
| `gickup/networkpolicy.gickup.yaml` (create) | Namespace deny-ingress policy |
| `gickup/cronjob.gickup.yaml` (create) | Hourly CronJob mounting config, PVC, and `/tmp` |
| `gickup-alerts.yaml` (create) | PrometheusRule `monitoring/gickup` |
| `.ci/test/prom-rules/gickup-alerts.test.yaml` (create) | promtool unit tests for the three alerts |
| `renovate.json` (modify) | Add `gickup/` to the `kubernetes` manager file patterns |

---

### Task 1: Deploy the gickup Application, PVC, ConfigMap, NetworkPolicy, and CronJob

**Files:**
- Create: `application.gickup.yaml`
- Create: `gickup/namespace.gickup.yaml`
- Create: `gickup/pvc.gickup.yaml`
- Create: `gickup/configmap.gickup.yaml`
- Create: `gickup/networkpolicy.gickup.yaml`
- Create: `gickup/cronjob.gickup.yaml`
- Modify: `renovate.json`

**Interfaces:**
- Consumes: existing ArgoCD Application shape in `application.sleep-analyzer.yaml`; default StorageClass `zfs-generic-iscsi-csi`; existing `kubernetes` Renovate manager patterns; CI image-mirror conventions (`.ci/mirror-images.sh`).
- Produces: ArgoCD Application `argocd/gickup`; namespace `gickup`; PVC `gickup/gickup-mirror`; ConfigMap `gickup/gickup-config`; NetworkPolicy `gickup/deny-ingress`; CronJob `gickup/gickup`; image ref `registry.apps.nickv.me/buddyspencer/gickup:0.10.48-rootless@sha256:2def44cb8572de754ea5bb44d30f2d38cfe40140d79010ce86c937d9ec3cd54a`; Renovate matching for `gickup/*.yaml`.

- [ ] **Step 1: Create the ArgoCD Application and namespace/storage/network resources**

Create `application.gickup.yaml` with the same shape as `application.sleep-analyzer.yaml`, changing only:
- `metadata.name: gickup`
- `spec.destination.namespace: gickup`
- `spec.source.path: gickup/`

Keep `metadata.namespace: argocd`, the `resources-finalizer.argocd.argoproj.io` finalizer, `spec.project: default`, `repoURL: ssh://git@github.com/nijave/vmubtkube-a.git`, `targetRevision: HEAD`, the automated sync policy, and the existing `syncOptions`/`retry` blocks.

Create `gickup/namespace.gickup.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    kubernetes.io/metadata.name: gickup
  name: gickup
```

Create `gickup/pvc.gickup.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  annotations:
    argocd.argoproj.io/sync-options: Prune=confirm
  name: gickup-mirror
  namespace: gickup
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 5Gi
  storageClassName: zfs-generic-iscsi-csi
```

Create `gickup/networkpolicy.gickup.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-ingress
  namespace: gickup
spec:
  podSelector: {}
  policyTypes:
    - Ingress
```

- [ ] **Step 2: Create the gickup ConfigMap with the explicit one-entry source list**

Create `gickup/configmap.gickup.yaml` with exactly this data:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: gickup-config
  namespace: gickup
data:
  conf.yml: |
    gitcmd: true
    source:
      any:
        - url: https://github.com/teogabrielofc/miragem
          user: teogabrielofc
    destination:
      local:
        - path: /mirror
          structured: true
          bare: true
          mirror: true
          lfs: false
```

- [ ] **Step 3: Create the hourly CronJob**

Create `gickup/cronjob.gickup.yaml` with the following exact pod/job fields (use labels `app.kubernetes.io/name: gickup` and `app.kubernetes.io/component: git-mirror` on the CronJob metadata, Job template metadata, and pod template metadata):

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: gickup
  namespace: gickup
  labels:
    app.kubernetes.io/name: gickup
    app.kubernetes.io/component: git-mirror
spec:
  schedule: "0 * * * *"
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 300
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: 3300
      ttlSecondsAfterFinished: 86400
      template:
        metadata:
          labels:
            app.kubernetes.io/name: gickup
            app.kubernetes.io/component: git-mirror
        spec:
          restartPolicy: Never
          automountServiceAccountToken: false
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            fsGroup: 65532
            fsGroupChangePolicy: OnRootMismatch
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: gickup
              # renovate: datasource=docker depName=buddyspencer/gickup
              image: registry.apps.nickv.me/buddyspencer/gickup:0.10.48-rootless@sha256:2def44cb8572de754ea5bb44d30f2d38cfe40140d79010ce86c937d9ec3cd54a
              imagePullPolicy: IfNotPresent
              args:
                - /config/conf.yml
              env:
                - name: HOME
                  value: /tmp
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop:
                    - ALL
              resources:
                requests:
                  cpu: 100m
                  memory: 256Mi
                limits:
                  cpu: "2"
                  memory: 2Gi
              volumeMounts:
                - name: config
                  mountPath: /config
                  readOnly: true
                - name: mirror
                  mountPath: /mirror
                - name: tmp
                  mountPath: /tmp
          volumes:
            - name: config
              configMap:
                name: gickup-config
            - name: mirror
              persistentVolumeClaim:
                claimName: gickup-mirror
            - name: tmp
              emptyDir:
                sizeLimit: 1Gi
```

- [ ] **Step 4: Add gickup to Renovate's kubernetes manager patterns**

In `renovate.json`, add `"/^gickup/.+\\.yaml$/"` to `kubernetes.managerFilePatterns`. Do not change `registryAliases`, `packageRules`, or any other manager pattern.

- [ ] **Step 5: Stage the new paths and run manifest validation plus targeted static checks**

```bash
git add -- application.gickup.yaml gickup/namespace.gickup.yaml gickup/pvc.gickup.yaml \
  gickup/configmap.gickup.yaml gickup/networkpolicy.gickup.yaml gickup/cronjob.gickup.yaml \
  renovate.json
sh .ci/validate.sh
sh .ci/validate-pluto.sh
yq -r 'select(.kind == "ConfigMap" and .metadata.name == "gickup-config") | .data["conf.yml"]' \
  gickup/configmap.gickup.yaml > /tmp/gickup-conf.yml
yq -e '.source.any | length == 1' /tmp/gickup-conf.yml
yq -e '.source.any[0].url == "https://github.com/teogabrielofc/miragem" and .source.any[0].user == "teogabrielofc"' /tmp/gickup-conf.yml
yq -e '.gitcmd == true and (.cron == null)' /tmp/gickup-conf.yml
yq -e '.destination.local[0].path == "/mirror" and .destination.local[0].structured == true and .destination.local[0].bare == true and .destination.local[0].mirror == true and .destination.local[0].lfs == false' /tmp/gickup-conf.yml
yq -e 'select(.kind == "PersistentVolumeClaim") | .metadata.annotations["argocd.argoproj.io/sync-options"] == "Prune=confirm" and .spec.resources.requests.storage == "5Gi" and .spec.storageClassName == "zfs-generic-iscsi-csi"' gickup/pvc.gickup.yaml
yq -e 'select(.kind == "CronJob") | .spec.schedule == "0 * * * *" and .spec.concurrencyPolicy == "Forbid"' gickup/cronjob.gickup.yaml
yq -e 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.securityContext.runAsUser == 65532 and .spec.jobTemplate.spec.template.spec.securityContext.fsGroup == 65532' gickup/cronjob.gickup.yaml
yq -e 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem == true' gickup/cronjob.gickup.yaml
git diff --cached --check
```

Expected: both validation scripts print success (`All manifests valid.` / `All … pass promtool check rules`/`No deprecated APIs found`), every `yq -e` exits 0, and `git diff --cached --check` exits 0. `sh .ci/verify-images.sh` is run by CI and skips `registry.apps.nickv.me/*` refs; CI `mirror-images.sh` copies the new gickup ref from Docker Hub.

- [ ] **Step 6: Commit Task 1**

```bash
git add -- application.gickup.yaml gickup/namespace.gickup.yaml gickup/pvc.gickup.yaml \
  gickup/configmap.gickup.yaml gickup/networkpolicy.gickup.yaml gickup/cronjob.gickup.yaml \
  renovate.json
git commit -m "feat(gickup): add hourly git mirror CronJob"
```

---

### Task 2: Add gickup Prometheus alerts and promtool tests

**Files:**
- Create: `.ci/test/prom-rules/gickup-alerts.test.yaml`
- Create: `gickup-alerts.yaml`

**Interfaces:**
- Consumes: kube-state-metrics series `kube_job_failed`, `kube_cronjob_status_last_successful_time`, and kubelet volume series `kubelet_volume_stats_used_bytes` / `kubelet_volume_stats_capacity_bytes`; repo PrometheusRule conventions (`monitoring` namespace, `release: prom` label).
- Produces: PrometheusRule `monitoring/gickup` with alerts `GickupJobFailed`, `GickupMirrorStale`, `GickupPVCAlmostFull`; test file `rule_files: [monitoring/gickup.yaml]`.

- [ ] **Step 1: Write the failing promtool test file**

Create `.ci/test/prom-rules/gickup-alerts.test.yaml` with exactly:

```yaml
# Unit tests for gickup-alerts.yaml (PrometheusRule monitoring/gickup).
# Feeds series from two kube-state-metrics replicas (distinct instance labels)
# and a decoy namespace to verify aggregation deduplication and scoping.
# Run: sh .ci/validate-prom-rules.sh
rule_files:
  - monitoring/gickup.yaml
evaluation_interval: 1m
tests:
  - name: healthy gickup, nothing fires
    interval: 1m
    input_series:
      - series: 'kube_job_failed{namespace="gickup",job_name="gickup-29123456",instance="10.0.0.1:8080"}'
        values: '0+0x180'
      - series: 'kube_job_failed{namespace="gickup",job_name="gickup-29123456",instance="10.0.0.2:8080"}'
        values: '0+0x180'
      - series: 'kube_cronjob_status_last_successful_time{namespace="gickup",cronjob="gickup",instance="10.0.0.1:8080"}'
        values: '-1800+60x180'
      - series: 'kube_cronjob_status_last_successful_time{namespace="gickup",cronjob="gickup",instance="10.0.0.2:8080"}'
        values: '-1800+60x180'
      - series: 'kubelet_volume_stats_used_bytes{namespace="gickup",persistentvolumeclaim="gickup-mirror"}'
        values: '10e6+0x180'
      - series: 'kubelet_volume_stats_capacity_bytes{namespace="gickup",persistentvolumeclaim="gickup-mirror"}'
        values: '5e9+0x180'
      - series: 'kube_job_failed{namespace="other",job_name="gickup-999",instance="10.0.0.1:8080"}'
        values: '1+0x180'
      - series: 'kubelet_volume_stats_used_bytes{namespace="other",persistentvolumeclaim="gickup-mirror"}'
        values: '10e9+0x180'
      - series: 'kubelet_volume_stats_capacity_bytes{namespace="other",persistentvolumeclaim="gickup-mirror"}'
        values: '5e9+0x180'
    alert_rule_test:
      - {eval_time: 3h, alertname: GickupJobFailed, exp_alerts: []}
      - {eval_time: 3h, alertname: GickupMirrorStale, exp_alerts: []}
      - {eval_time: 3h, alertname: GickupPVCAlmostFull, exp_alerts: []}

  - name: failed job fires once across dual KSM replicas
    interval: 1m
    input_series:
      - series: 'kube_job_failed{namespace="gickup",job_name="gickup-29123556",instance="10.0.0.1:8080"}'
        values: '1+0x20'
      - series: 'kube_job_failed{namespace="gickup",job_name="gickup-29123556",instance="10.0.0.2:8080"}'
        values: '1+0x20'
    alert_rule_test:
      - {eval_time: 4m, alertname: GickupJobFailed, exp_alerts: []}
      - eval_time: 6m
        alertname: GickupJobFailed
        exp_alerts:
          - exp_labels: {severity: warning, namespace: gickup, job_name: gickup-29123556}
            exp_annotations:
              summary: "Gickup CronJob has a failed run"
              description: "Job gickup/gickup-29123556 failed. Check its pod logs for the failing repository: kubectl -n gickup logs job/gickup-29123556. Fix or remove the entry in the gickup-config ConfigMap; the mirror stays on the PVC."

  - name: stale last success fires; recent success stays quiet
    interval: 1m
    input_series:
      - series: 'kube_cronjob_status_last_successful_time{namespace="gickup",cronjob="gickup",instance="10.0.0.1:8080"}'
        values: '0+0x200'
      - series: 'kube_cronjob_status_last_successful_time{namespace="gickup",cronjob="gickup",instance="10.0.0.2:8080"}'
        values: '0+0x200'
    alert_rule_test:
      - {eval_time: 2h20m, alertname: GickupMirrorStale, exp_alerts: []}
      - eval_time: 2h40m
        alertname: GickupMirrorStale
        exp_alerts:
          - exp_labels: {severity: warning, namespace: gickup, cronjob: gickup}
            exp_annotations:
              summary: "Gickup git mirror has not synced for over 2 hours"
              description: "CronJob gickup/gickup has not completed successfully for over 2 hours. Check recent Jobs and pod logs: kubectl -n gickup get jobs."

  - name: missing last success metric fires after 30m
    interval: 1m
    input_series:
      - series: 'kube_cronjob_status_last_successful_time{namespace="other",cronjob="gickup",instance="10.0.0.1:8080"}'
        values: '0+60x100'
    alert_rule_test:
      - {eval_time: 20m, alertname: GickupMirrorStale, exp_alerts: []}
      - eval_time: 45m
        alertname: GickupMirrorStale
        exp_alerts:
          - exp_labels: {severity: warning, namespace: gickup, cronjob: gickup}
            exp_annotations:
              summary: "Gickup git mirror has not synced for over 2 hours"
              description: "CronJob gickup/gickup has not completed successfully for over 2 hours. Check recent Jobs and pod logs: kubectl -n gickup get jobs."

  - name: PVC over 80 percent for 1h fires; below threshold stays quiet
    interval: 1m
    input_series:
      - series: 'kubelet_volume_stats_used_bytes{namespace="gickup",persistentvolumeclaim="gickup-mirror"}'
        values: '4.5e9+0x70'
      - series: 'kubelet_volume_stats_capacity_bytes{namespace="gickup",persistentvolumeclaim="gickup-mirror"}'
        values: '5e9+0x70'
    alert_rule_test:
      - {eval_time: 59m, alertname: GickupPVCAlmostFull, exp_alerts: []}
      - eval_time: 61m
        alertname: GickupPVCAlmostFull
        exp_alerts:
          - exp_labels: {severity: warning, namespace: gickup, persistentvolumeclaim: gickup-mirror}
            exp_annotations:
              summary: "Gickup mirror PVC is over 80% full"
              description: "PVC gickup/gickup-mirror is 90% full. Expand the PVC or remove entries from the gickup-config ConfigMap."
```

- [ ] **Step 2: Run the test to verify it fails before the rule exists**

Run: `sh .ci/validate-prom-rules.sh`
Expected: FAIL — promtool cannot open/load `monitoring/gickup.yaml` (the PrometheusRule does not exist yet).

- [ ] **Step 3: Add the PrometheusRule**

Create `gickup-alerts.yaml` with exactly the rule structure and expressions that the test expects:

- `apiVersion: monitoring.coreos.com/v1`, `kind: PrometheusRule`, `metadata.name: gickup`, `metadata.namespace: monitoring`, `metadata.labels.release: prom`.
- Group name `gickup` with these rules:
  - `GickupJobFailed`:
    - `expr: max by (namespace, job_name) (kube_job_failed{namespace="gickup", job_name=~"gickup-.*"}) > 0`
    - `for: 5m`
    - `labels.severity: warning`
    - `annotations.summary: "Gickup CronJob has a failed run"`
    - `annotations.description: >-` with exact text:
      `Job gickup/{{ $labels.job_name }} failed. Check its pod logs for the failing repository: kubectl -n gickup logs job/{{ $labels.job_name }}. Fix or remove the entry in the gickup-config ConfigMap; the mirror stays on the PVC.`
  - `GickupMirrorStale`:
    - `expr: |-\n  (time() - max by (namespace, cronjob) (kube_cronjob_status_last_successful_time{namespace="gickup", cronjob="gickup"})) > 2 * 3600\n  or\n  absent(kube_cronjob_status_last_successful_time{namespace="gickup", cronjob="gickup"})`
    - `for: 30m`
    - `labels.severity: warning`
    - `annotations.summary: "Gickup git mirror has not synced for over 2 hours"`
    - `annotations.description: >-` with exact text:
      `CronJob gickup/gickup has not completed successfully for over 2 hours. Check recent Jobs and pod logs: kubectl -n gickup get jobs.`
  - `GickupPVCAlmostFull`:
    - `expr: >-` with exact expression:
      ```promql
      max by (namespace, persistentvolumeclaim) (
        kubelet_volume_stats_used_bytes{namespace="gickup", persistentvolumeclaim="gickup-mirror"}
        /
        kubelet_volume_stats_capacity_bytes{namespace="gickup", persistentvolumeclaim="gickup-mirror"}
      ) > 0.8
      ```
    - `for: 1h`
    - `labels.severity: warning`
    - `annotations.summary: "Gickup mirror PVC is over 80% full"`
    - `annotations.description: >-` with exact text:
      `PVC gickup/gickup-mirror is {{ $value | humanizePercentage }} full. Expand the PVC or remove entries from the gickup-config ConfigMap.`

- [ ] **Step 4: Stage the rule and test, then verify they pass**

```bash
git add -- gickup-alerts.yaml .ci/test/prom-rules/gickup-alerts.test.yaml
sh .ci/validate-prom-rules.sh
```

Expected: `ok monitoring/gickup (gickup-alerts.yaml)` and `All rule unit tests passed.`

- [ ] **Step 5: Commit Task 2**

```bash
git add -- gickup-alerts.yaml .ci/test/prom-rules/gickup-alerts.test.yaml
git commit -m "feat(gickup): alert on mirror job failure and staleness"
```

---

### Task 3: Full pre-merge validation, local mirror-semantics check, rollout, and live verification

**Files:** none (verification only; no follow-up commit for live evidence).

**Interfaces:**
- Consumes: Task 1 resources `gickup/*` and `application.gickup.yaml`; Task 2 `gickup-alerts.yaml` and its promtool tests; live cluster access (`kubectl`), Prometheus service `monitoring/prom-kp-prometheus`.
- Produces: verification evidence reported to the owner; no code changes.

- [ ] **Step 1: Run the full pre-merge validation set**

From the implementation worktree, with all new paths staged:

```bash
git status --short
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-prom-rules.sh
sh .ci/validate-pluto.sh
```

Expected: all three validation scripts exit 0; `git diff --cached --check` exits 0; `git status --short` shows only the planned files/modifications. Also confirm the PR CI `verify-images`/`mirror-images` steps passed and the gickup manifest digest matches Task 1's pinned digest.

- [ ] **Step 2: Verify mirror no-prune behavior with a disposable local repo**

Do not delete any branch of `teogabrielofc/miragem`. Use temporary directories and clean them up:

```bash
set -eu
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
git init -q --bare "$TMP/upstream.git"
git clone -q "$TMP/upstream.git" "$TMP/work"
git -C "$TMP/work" config user.email test@example.com
git -C "$TMP/work" config user.name test
echo one > "$TMP/work/file"; git -C "$TMP/work" add file; git -C "$TMP/work" commit -qm one
git -C "$TMP/work" branch -M main; git -C "$TMP/work" push -q origin main
git -C "$TMP/work" checkout -qb feat; echo two > "$TMP/work/other"; git -C "$TMP/work" add other; git -C "$TMP/work" commit -qm two
git -C "$TMP/work" push -q origin feat
git clone -q --bare --mirror "$TMP/upstream.git" "$TMP/mirror.git"
git -C "$TMP/work" push -q origin :feat
git -C "$TMP/mirror.git" fetch --all
git -C "$TMP/mirror.git" show-ref --verify --quiet refs/heads/feat
echo "feat retained after upstream deletion"
```

Expected: prints `feat retained after upstream deletion` and exits 0 (mirrors gickup's `gitcmd: true`, `bare+mirror`, `fetch --all` behavior with no prune).

- [ ] **Step 3: Confirm merge, Argo sync, PVC, and CronJob objects**

After the implementation PR merges to `main`:

```bash
kubectl -n argocd get application gickup -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
kubectl -n gickup get pvc gickup-mirror
kubectl -n gickup get cronjob gickup
kubectl -n gickup get networkpolicy deny-ingress
```

Expected: Application reports `Synced Healthy`; PVC is `Bound` with capacity `5Gi`; CronJob exists with schedule `0 * * * *`; NetworkPolicy `deny-ingress` exists.

- [ ] **Step 4: Run and inspect the first mirror Job**

Wait for the next scheduled Job, or if none is active/completed, trigger one from the CronJob and wait (do not start a second pod while another Job is mounting the RWO PVC):

```bash
kubectl -n gickup get jobs
# If no Job is running/pending and none has completed yet:
JOB="gickup-verify-$(date +%s)"
kubectl -n gickup create job "$JOB" --from=cronjob/gickup
kubectl -n gickup wait --for=condition=complete "job/$JOB" --timeout=900s
kubectl -n gickup logs "job/$JOB" --tail=30
```

Expected: the Job completes within 15 minutes (the repo is ~82 MiB); logs show the backup finishing without a failing-repository error; no `GickupJobFailed` condition.

- [ ] **Step 5: Inspect the mirror on the PVC with a temporary read-only Pod**

Ensure no Job pod is currently using the RWO PVC, then create, wait for success, read logs, and delete the check pod:

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: gickup-mirror-check
  namespace: gickup
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: check
      image: registry.apps.nickv.me/buddyspencer/gickup:0.10.48-rootless@sha256:2def44cb8572de754ea5bb44d30f2d38cfe40140d79010ce86c937d9ec3cd54a
      command: ["sh", "-c"]
      args:
        - |
          set -eu
          test -d /mirror/github.com/teogabrielofc/miragem.git
          echo "origin=$(git -C /mirror/github.com/teogabrielofc/miragem.git config --get remote.origin.url)"
          echo "mirror_config=$(git -C /mirror/github.com/teogabrielofc/miragem.git config --get remote.origin.mirror)"
          git -C /mirror/github.com/teogabrielofc/miragem.git show-ref
          du -sh /mirror
          df -h /mirror
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - name: mirror
          mountPath: /mirror
          readOnly: true
  volumes:
    - name: mirror
      persistentVolumeClaim:
        claimName: gickup-mirror
EOF
kubectl -n gickup wait --for=condition=Succeeded pod/gickup-mirror-check --timeout=120s
kubectl -n gickup logs gickup-mirror-check
kubectl -n gickup delete pod gickup-mirror-check
```

Expected:
- `origin=https://github.com/teogabrielofc/miragem`
- `mirror_config=true`
- `show-ref` includes `refs/heads/main`, `refs/heads/feat/privacy-elf-integrated`, `refs/heads/fix/pr4-both-targets`, and tags matching `git ls-remote --heads --tags https://github.com/teogabrielofc/miragem` (compare `main` SHA with `git ls-remote https://github.com/teogabrielofc/miragem main`).
- `df -h /mirror` shows about 5G capacity and very low usage; `du -sh /mirror` is well under 1 GiB.

- [ ] **Step 6: Confirm the next hourly run, fresh metrics, and no firing gickup alerts**

After the next top-of-hour run (allow up to 1 hour after Step 4), check that a new completed Job exists and query Prometheus:

```bash
kubectl -n gickup get jobs
( kubectl -n monitoring port-forward svc/prom-kp-prometheus 19096:9090 >/tmp/gickup-pf.log 2>&1 &
  pf=$!; trap 'kill "$pf" 2>/dev/null || true; rm -f /tmp/gickup-pf.log' EXIT
  sleep 1
  curl -fsSG http://127.0.0.1:19096/api/v1/query \
    --data-urlencode 'query=kube_cronjob_status_last_successful_time{namespace="gickup",cronjob="gickup"}' |
    jq -r '.data.result[]? | [.metric.instance,.value[1]] | @tsv'
  curl -fsSG http://127.0.0.1:19096/api/v1/query \
    --data-urlencode 'query=ALERTS{alertname=~"Gickup.*",alertstate="firing"}' |
    jq -r '.data.result[]? | [.metric.alertname,.metric.severity] | @tsv'
)
```

Expected: two completed Jobs (the verification/manual one and the scheduled one) and a `kube_cronjob_status_last_successful_time` result with a recent Unix timestamp; the `ALERTS` query returns no results.

- [ ] **Step 7: Verify the failure alert live with a disposable failing Job**

Create a tiny failed Job named with the `gickup-` prefix, wait for `GickupJobFailed` (`for: 5m`) to fire, then delete it and confirm the alert clears:

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: gickup-failcheck
  namespace: gickup
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: fail
          image: registry.apps.nickv.me/buddyspencer/gickup:0.10.48-rootless@sha256:2def44cb8572de754ea5bb44d30f2d38cfe40140d79010ce86c937d9ec3cd54a
          command: ["/bin/false"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
EOF
sleep 420
( kubectl -n monitoring port-forward svc/prom-kp-prometheus 19097:9090 >/tmp/gickup-pf2.log 2>&1 &
  pf=$!; trap 'kill "$pf" 2>/dev/null || true; rm -f /tmp/gickup-pf2.log' EXIT
  sleep 1
  curl -fsSG http://127.0.0.1:19097/api/v1/query \
    --data-urlencode 'query=ALERTS{alertname="GickupJobFailed",alertstate="firing"}' |
    jq -r '.data.result[]? | [.metric.namespace,.metric.job_name] | @tsv'
)
kubectl -n gickup delete job gickup-failcheck
```

Expected: after the 6-minute wait, `GickupJobFailed` appears with namespace `gickup` and job_name `gickup-failcheck`; after deleting the Job it clears on the next Prometheus evaluation. No PVC or ConfigMap change is involved.

- [ ] **Step 8: Record the verification outcome**

Do not create a follow-up commit for verification-only evidence. If a check fails, fix in the owning task's files, rerun that task's validation, and add a fix commit with an issue-specific subject; do not paper over a failed live check. Report the final branch name, commit list, and observed statuses, mirror refs/size, and alert queries to the owner.

---

## Execution Handoff

Plan complete and saved to `docs/superpowers/plans/2026-12-25-gickup-git-mirror.md`.
Implementers must read the spec and this plan before Task 1; all live/rollout checks happen only after the implementation PR merges to `main`.
