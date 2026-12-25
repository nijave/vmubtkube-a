# `vmubthh01` RustFS OpenTofu IaC Implementation Plan

> **Update 2026-12-20:** the `rustfs-config/` Kustomize layout and per-bucket
> VolSync RBAC/SecretStore flow described here were superseded by the local
> Helm chart whose `values.yaml` `consumers` list renders both the vmubthh01
> OpenTofu config and shared VolSync RBAC/`SecretStore/volsync-s3-creds`; see
> `rustfs-config/README.md`.

> **For agentic workers: REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Extend `rustfs-config/` in namespace `rustfs` with a YAML-anchored OpenTofu reconciler for the off-site RustFS instance at `https://vmubthh01.s.nickv.me`, importing all 18 existing buckets cleanly into state and preparing `consumers.tf` for future per-app credentials.

**Architecture:** Keep the single ArgoCD Application (`application.rustfs-config.yaml`) and leave `rustfs-config/tofu/` untouched. Add `rustfs-config/tofu-vmubthh01/` (separate Kubernetes backend state Secret), `external-secret-vmubthh01.yaml` (Bitwarden root keys via ESO), a dedicated `ServiceAccount` and 1Gi RWO cache PVC, and refactor `rustfs-config/reconcile.yaml` into a YAML-anchored `v1 List` running both the in-cluster and `vmubthh01` Job/CronJob pairs in namespace `rustfs`.

**Tech Stack:** OpenTofu (`>= 1.11.0`, container image `ghcr.io/opentofu/opentofu:1.13.11`), providers `aminueza/minio ~> 3.48.0`, `hashicorp/kubernetes ~> 3.0`, `hashicorp/random ~> 3.7`, Kubernetes (Kustomize, External Secrets Operator `external-secrets.io/v1`), ArgoCD, `kubeconform`, `pluto`.

**Spec:** `docs/superpowers/specs/2026-12-04-rustfs-vmubthh01-config-design.md`. Read it first. This plan argues from it and does not repeat its reasoning.

**Status:** completed; the layout was later refactored to the local `rustfs-config` Helm chart (see `rustfs-config/README.md`).

## Global Constraints

- Work inside the isolated git worktree `.worktrees/rustfs-vmubthh01-config` on branch `feat/rustfs-vmubthh01-config` (branched from `main`). Stage explicit file paths only; never `git add -A`.
- Namespace: `rustfs`. ArgoCD Application remains `application.rustfs-config.yaml` (no new `.ci/` exclusion regex edits needed).
- Existing `rustfs-config/tofu/` must not be modified, and rendered `Job/rustfs-config-reconcile` and `CronJob/rustfs-config-reconcile` must stay functionally identical to `main`.
- Root credentials: Bitwarden keys `volsync-restic-repo-id-1` and `volsync-restic-repo-secret-1` from `ClusterSecretStore/default`, synced into `Secret/rustfs-vmubthh01-root` (`RUSTFS_ACCESS_KEY`, `RUSTFS_SECRET_KEY`). Never print credential values in commands, logs, or docs.
- No ArgoCD `sync-wave` annotations anywhere in `rustfs-config/`.
- OpenTofu safety: `force_destroy` stays `false` (default) on every `minio_s3_bucket`; never destroy, replace, or alter any of the 18 live buckets on `vmubthh01`.
- Separate state (`secret_suffix = "rustfs-vmubthh01-config"`), separate 1Gi RWO cache PVC (`rustfs-vmubthh01-config-tofu-cache`), and separate ServiceAccount (`rustfs-vmubthh01-config-reconciler`) from the in-cluster reconciler.
- Single `# renovate: datasource=docker depName=ghcr.io/opentofu/opentofu` + `image: ghcr.io/opentofu/opentofu:1.13.11` declaration shared via YAML anchor in `rustfs-config/reconcile.yaml`.

## Review Focus

Failure modes implied by the spec most likely to cause data loss or break reconciliation. Each one is pinned by a concrete check in its owning task:

- **Provider drift or destructive action when importing live `vmubthh01` buckets.** Any replace/destroy risks 114 GiB of off-site backups. Pinned in Task 1, Step 6 (read-only live `tofu plan` proving `18 to import, 0 to add, 0 to change, 0 to destroy`).
- **Adding a brand-new bucket later while `imports.tf` still exists.** Coupling `import` to `local.buckets` would break creation of new buckets. Pinned in Task 1, Step 4 and Step 7 (`local.imported_buckets` kept independent of `local.buckets`).
- **YAML anchor refactor silently alters the live in-cluster `rustfs-config-reconcile` Job/CronJob.** Pinned in Task 2, Step 7 (normalized YAML diff of rendered `rustfs-config-reconcile` objects against `main`).
- **Kustomize fails to hash-rewrite `configMap.name` inside YAML-merged containers/volumes or produces schema errors under `kubeconform -strict`.** Pinned in Task 2, Step 6 (`kubectl kustomize` + `kubeconform` + explicit assertions on both hashed ConfigMap refs and zero `sync-wave` annotations).
- **RWO PVC Multi-Attach deadlock or cross-instance RBAC leak in namespace `rustfs`.** Pinned in Task 2, Step 6 (rendered manifest checks confirming distinct PVCs and ServiceAccounts across the two reconcilers).

---

## File Structure

| File | Responsibility |
|---|---|
| `rustfs-config/tofu-vmubthh01/.terraform.lock.hcl` (create) | Provider lockfile matching `rustfs-config/tofu/.terraform.lock.hcl` |
| `rustfs-config/tofu-vmubthh01/main.tf` (create) | OpenTofu version floor, Kubernetes backend (`rustfs-vmubthh01-config`), `minio`/`kubernetes`/`random` providers targeting `vmubthh01.s.nickv.me` |
| `rustfs-config/tofu-vmubthh01/buckets.tf` (create) | 18 existing `vmubthh01` buckets managed via `minio_s3_bucket.bucket` (`force_destroy = false`) |
| `rustfs-config/tofu-vmubthh01/imports.tf` (create) | Decoupled `local.imported_buckets` + `import` block for the 18 pre-existing buckets |
| `rustfs-config/tofu-vmubthh01/consumers.tf` (create) | Empty `local.consumers = {}` scaffold matching `tofu/consumers.tf` for future per-app credentials |
| `rustfs-config/.gitignore` (modify) | Ignore `tofu-vmubthh01/.terraform/` |
| `rustfs-config/external-secret-vmubthh01.yaml` (create) | `ExternalSecret/rustfs-vmubthh01-root` syncing Bitwarden root keys |
| `rustfs-config/rbac.yaml` (modify) | Add `ServiceAccount/rustfs-vmubthh01-config-reconciler` to `RoleBinding/rustfs-config-reconciler` |
| `rustfs-config/pvc.yaml` (modify) | Add 1Gi RWO `PersistentVolumeClaim/rustfs-vmubthh01-config-tofu-cache` |
| `rustfs-config/reconcile.yaml` (modify) | YAML-anchored `v1 List` for both in-cluster and `vmubthh01` Job + CronJob pairs |
| `rustfs-config/kustomization.yaml` (modify) | Register `external-secret-vmubthh01.yaml` and `rustfs-vmubthh01-config-tofu-config` ConfigMap generator |
| `rustfs-config/README.md` (modify) | Document both instances, adding `vmubthh01` buckets, `moved {}` migration to per-app credentials, and retiring `imports.tf` |
| `README.md` (modify) | Note `rustfs-config/` manages both in-cluster HA RustFS and off-site `vmubthh01` |

---

### Task 1: OpenTofu configuration and read-only live import dry-run

**Files:**
- Create: `rustfs-config/tofu-vmubthh01/.terraform.lock.hcl`
- Create: `rustfs-config/tofu-vmubthh01/main.tf`
- Create: `rustfs-config/tofu-vmubthh01/buckets.tf`
- Create: `rustfs-config/tofu-vmubthh01/imports.tf`
- Create: `rustfs-config/tofu-vmubthh01/consumers.tf`
- Modify: `rustfs-config/.gitignore`

**Interfaces:**
- Consumes: Live `https://vmubthh01.s.nickv.me` S3/Admin API; existing lockfile `rustfs-config/tofu/.terraform.lock.hcl`; existing cluster Secret `immich/restic-repo` (read-only into env vars for Step 6 dry-run only).
- Produces: Complete `rustfs-config/tofu-vmubthh01/` module expecting `MINIO_USER`/`MINIO_PASSWORD` env vars and Kubernetes backend state Secret `tfstate-default-rustfs-vmubthh01-config` in namespace `rustfs`; five files (`main.tf`, `buckets.tf`, `imports.tf`, `consumers.tf`, `.terraform.lock.hcl`) consumed by `rustfs-config/kustomization.yaml` in Task 2.

- [ ] **Step 1: Copy provider lockfile and update `.gitignore`**

Copy `rustfs-config/tofu/.terraform.lock.hcl` verbatim to `rustfs-config/tofu-vmubthh01/.terraform.lock.hcl`.
Add `tofu-vmubthh01/.terraform/` to `rustfs-config/.gitignore`.

- [ ] **Step 2: Create `rustfs-config/tofu-vmubthh01/main.tf`**

Mirror `rustfs-config/tofu/main.tf` with these exact values:
- `required_version = ">= 1.11.0"`
- `backend "kubernetes"` with `secret_suffix = "rustfs-vmubthh01-config"`, `namespace = "rustfs"`, `in_cluster_config = true`
- `required_providers`: `hashicorp/kubernetes ~> 3.0`, `aminueza/minio ~> 3.48.0`, `hashicorp/random ~> 3.7`
- `provider "kubernetes" {}`
- `provider "minio"` with `minio_server = "vmubthh01.s.nickv.me"`, `minio_ssl = true`, `minio_region = "us-east-1"` and a comment noting root keys arrive via `MINIO_USER` / `MINIO_PASSWORD` from `Secret/rustfs-vmubthh01-root`.

- [ ] **Step 3: Create `rustfs-config/tofu-vmubthh01/buckets.tf`**

Declare `local.buckets = toset([...])` containing all 18 buckets in alphabetical order:
`cnpg-default`, `cnpg-immich`, `cnpg-woodpecker`, `logs`, `volsync`, `volsync-cross-seed`, `volsync-deluge`, `volsync-immich`, `volsync-jellyfin`, `volsync-mumble`, `volsync-papra`, `volsync-postgres-immich`, `volsync-prowlarr`, `volsync-radarr`, `volsync-rtorrent`, `volsync-sabnzbd`, `volsync-sonarr`, `volsync-vikunja`.

Declare `resource "minio_s3_bucket" "bucket"` with `for_each = local.buckets` and `bucket = each.key`, with a comment documenting that `force_destroy` stays `false` (default) so non-empty buckets cannot be deleted.

- [ ] **Step 4: Create `rustfs-config/tofu-vmubthh01/imports.tf` and `consumers.tf`**

In `imports.tf`, declare a separate `local.imported_buckets = toset([...same 18 names...])` (NOT referencing `local.buckets`) and:

```hcl
import {
  for_each = local.imported_buckets
  to       = minio_s3_bucket.bucket[each.key]
  id       = each.key
}
```

Include a comment explaining why `imported_buckets` is decoupled from `local.buckets` (so newly added buckets create normally before `imports.tf` is retired) and that `imports.tf` can be deleted after the first successful reconcile.

In `consumers.tf`, mirror `rustfs-config/tofu/consumers.tf` (`local.consumers = {}`, `policy_actions`, `minio_s3_bucket.consumer`, `minio_iam_policy.consumer`, `random_password.consumer`, `minio_iam_user.consumer`, `minio_iam_user_policy_attachment.consumer`, `kubernetes_secret_v1.consumer`) with:
- `"app.kubernetes.io/managed-by" = "rustfs-vmubthh01-config"`
- `AWS_ENDPOINT_URL = "https://vmubthh01.s.nickv.me"`
- Comment noting the RoleBinding subject for `vmubthh01` consumers is `ServiceAccount/rustfs-vmubthh01-config-reconciler` and migrating an existing bucket from `buckets.tf` uses a `moved {}` block.

- [ ] **Step 5: Run local OpenTofu formatting and static validation**

Run from `.worktrees/rustfs-vmubthh01-config`:

```bash
tofu fmt -check -recursive rustfs-config/
tofu -chdir=rustfs-config/tofu-vmubthh01 init -backend=false -lockfile=readonly
tofu -chdir=rustfs-config/tofu-vmubthh01 validate
rm -rf rustfs-config/tofu-vmubthh01/.terraform
```

Expected: `tofu fmt` exits 0 with no diff, `tofu init` succeeds using the lockfile without modifying it, and `tofu validate` prints `Success! The configuration is valid.`

- [ ] **Step 6: Run read-only live `tofu plan` dry-run against `https://vmubthh01.s.nickv.me`**

Using a disposable `/tmp` directory (never modifying the repo or writing real state, and never printing credentials):

```bash
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT
cp rustfs-config/tofu-vmubthh01/*.tf rustfs-config/tofu-vmubthh01/.terraform.lock.hcl "$TMPDIR/"
# Strip the kubernetes backend block in the temp copy only so plan runs read-only against empty local state
python3 -c '
import pathlib, re
p = pathlib.Path("'"$TMPDIR"'/main.tf")
p.write_text(re.sub(r"\n  backend \"kubernetes\" \{[^}]*\}\n", "\n", p.read_text(), count=1))
'
tofu -chdir="$TMPDIR" init -input=false -lockfile=readonly
MINIO_USER="$(kubectl -n immich get secret restic-repo -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)" \
MINIO_PASSWORD="$(kubectl -n immich get secret restic-repo -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)" \
tofu -chdir="$TMPDIR" plan -input=false -no-color
```

Expected: Plan succeeds with `Plan: 18 to import, 0 to add, 0 to change, 0 to destroy.` (Zero creates, zero in-place updates, zero replacements, zero destroys. If `aminueza/minio` reports any attribute drift on import—such as `acl` or `object_locking`—adjust `buckets.tf` to match the live attribute and re-run until the plan is strictly `18 to import, 0 to add, 0 to change, 0 to destroy`.)

- [ ] **Step 7: Verify `imports.tf` decoupling and untouched `tofu/`**

Run:

```bash
! grep -q 'local\.buckets' rustfs-config/tofu-vmubthh01/imports.tf
git diff --exit-code main -- rustfs-config/tofu/
```

Expected: Both commands exit 0.

- [ ] **Step 8: Commit Task 1**

```bash
git add rustfs-config/.gitignore \
  rustfs-config/tofu-vmubthh01/.terraform.lock.hcl \
  rustfs-config/tofu-vmubthh01/main.tf \
  rustfs-config/tofu-vmubthh01/buckets.tf \
  rustfs-config/tofu-vmubthh01/imports.tf \
  rustfs-config/tofu-vmubthh01/consumers.tf
git commit -m "feat(rustfs-config): add OpenTofu config and bucket imports for vmubthh01"
```

---

### Task 2: Kubernetes manifests with YAML-anchored `reconcile.yaml`

**Files:**
- Create: `rustfs-config/external-secret-vmubthh01.yaml`
- Modify: `rustfs-config/rbac.yaml`
- Modify: `rustfs-config/pvc.yaml`
- Modify: `rustfs-config/reconcile.yaml`
- Modify: `rustfs-config/kustomization.yaml`

**Interfaces:**
- Consumes: `rustfs-config/tofu-vmubthh01/{main.tf,buckets.tf,imports.tf,consumers.tf,.terraform.lock.hcl}` from Task 1; Bitwarden keys `volsync-restic-repo-id-1` and `volsync-restic-repo-secret-1` in `ClusterSecretStore/default`.
- Produces: Rendered Kustomize bundle in namespace `rustfs` with `ExternalSecret/rustfs-vmubthh01-root` (creating `Secret/rustfs-vmubthh01-root` with keys `RUSTFS_ACCESS_KEY`, `RUSTFS_SECRET_KEY`), `ServiceAccount/rustfs-vmubthh01-config-reconciler`, `PersistentVolumeClaim/rustfs-vmubthh01-config-tofu-cache`, hashed `ConfigMap/rustfs-vmubthh01-config-tofu-config-*`, `Job/rustfs-vmubthh01-config-reconcile`, and `CronJob/rustfs-vmubthh01-config-reconcile`, while keeping `rustfs-config-reconcile` rendered output unchanged.

- [ ] **Step 1: Create `rustfs-config/external-secret-vmubthh01.yaml`**

Create `ExternalSecret` (`apiVersion: external-secrets.io/v1`, `metadata.name: rustfs-vmubthh01-root`, no `sync-wave` annotation):
- `refreshInterval: 300s`
- `secretStoreRef`: `name: default`, `kind: ClusterSecretStore`
- `target`: `name: rustfs-vmubthh01-root`, `creationPolicy: Owner`
- `data`:
  - `secretKey: RUSTFS_ACCESS_KEY` <- `remoteRef.key: volsync-restic-repo-id-1` (`conversionStrategy: Default`, `decodingStrategy: None`, `metadataPolicy: None`)
  - `secretKey: RUSTFS_SECRET_KEY` <- `remoteRef.key: volsync-restic-repo-secret-1` (`conversionStrategy: Default`, `decodingStrategy: None`, `metadataPolicy: None`)

- [ ] **Step 2: Update `rustfs-config/rbac.yaml`**

Add `ServiceAccount` `rustfs-vmubthh01-config-reconciler` and add it as a second subject in `RoleBinding/rustfs-config-reconciler`. Leave `Role/rustfs-config-reconciler` and `ClusterRole/rustfs-config-secret-writer` unchanged, and update the top comment to reflect both reconcilers sharing the namespace state/lock Role while keeping separate ServiceAccounts for consumer-namespace RBAC isolation.

- [ ] **Step 3: Update `rustfs-config/pvc.yaml`**

Append a second `PersistentVolumeClaim` (`---`) named `rustfs-vmubthh01-config-tofu-cache` with identical spec (`ReadWriteOnce`, `1Gi`, `storageClassName: zfs-generic-iscsi-csi`). Add a short comment explaining each reconciler gets its own RWO cache PVC so concurrent Sync-hook Jobs cannot Multi-Attach deadlock.

- [ ] **Step 4: Refactor `rustfs-config/reconcile.yaml` with YAML anchors**

Keep `apiVersion: v1`, `kind: List` with 4 items in order:
1. `Job/rustfs-config-reconcile`
2. `CronJob/rustfs-config-reconcile` (`schedule: "17 */6 * * *"`)
3. `Job/rustfs-vmubthh01-config-reconcile`
4. `CronJob/rustfs-vmubthh01-config-reconcile` (`schedule: "37 */6 * * *"`)

Anchor the shared fields once inside the document:
- `&sync-hook-annotations`: `argocd.argoproj.io/hook: Sync`, `argocd.argoproj.io/hook-delete-policy: BeforeHookCreation`
- `&reconcile-container`: `name: reconcile`, `# renovate: datasource=docker depName=ghcr.io/opentofu/opentofu`, `image: ghcr.io/opentofu/opentofu:1.13.11`, `imagePullPolicy: IfNotPresent`, `command`, `args`, `volumeMounts`, `resources`
- `&reconcile-job-defaults`: `backoffLimit: 8`, `ttlSecondsAfterFinished: 86400`
- `&cronjob-defaults`: `concurrencyPolicy: Forbid`, `successfulJobsHistoryLimit: 3`, `failedJobsHistoryLimit: 3`
- `&k8s-reconcile` and `&vmubthh01-reconcile` for each Job's `spec`, aliased by each CronJob's `jobTemplate.spec`

In `Job/rustfs-vmubthh01-config-reconcile`:
- `serviceAccountName: rustfs-vmubthh01-config-reconciler`
- container uses `<<: *reconcile-container` and overrides `env` with `TF_DATA_DIR`, `TF_PLUGIN_CACHE_DIR`, and `MINIO_USER`/`MINIO_PASSWORD` from `secretKeyRef.name: rustfs-vmubthh01-root` (`RUSTFS_ACCESS_KEY`/`RUSTFS_SECRET_KEY`)
- volumes mount `configMap.name: rustfs-vmubthh01-config-tofu-config` and `persistentVolumeClaim.claimName: rustfs-vmubthh01-config-tofu-cache`

- [ ] **Step 5: Update `rustfs-config/kustomization.yaml`**

Add `external-secret-vmubthh01.yaml` to `resources`.
Add a second `configMapGenerator` entry named `rustfs-vmubthh01-config-tofu-config` with files:
- `tofu-vmubthh01/main.tf`
- `tofu-vmubthh01/buckets.tf`
- `tofu-vmubthh01/imports.tf`
- `tofu-vmubthh01/consumers.tf`
- `tofu-vmubthh01/.terraform.lock.hcl`

- [ ] **Step 6: Validate rendered manifests, schemas, isolation, and Renovate marker**

Run from `.worktrees/rustfs-vmubthh01-config`:

```bash
sh .ci/validate.sh
sh .ci/validate-pluto.sh
RENDERED="$(kubectl kustomize rustfs-config/)"
echo "$RENDERED" | grep -q 'name: rustfs-config-tofu-config-'
echo "$RENDERED" | grep -q 'name: rustfs-vmubthh01-config-tofu-config-'
echo "$RENDERED" | grep -q 'claimName: rustfs-config-tofu-cache'
echo "$RENDERED" | grep -q 'claimName: rustfs-vmubthh01-config-tofu-cache'
echo "$RENDERED" | grep -q 'serviceAccountName: rustfs-config-reconciler'
echo "$RENDERED" | grep -q 'serviceAccountName: rustfs-vmubthh01-config-reconciler'
! echo "$RENDERED" | grep -q 'sync-wave'
test "$(grep -c 'ghcr.io/opentofu/opentofu:' rustfs-config/reconcile.yaml)" -eq 1
```

Expected: `.ci/validate.sh` reports `All manifests valid.`, `.ci/validate-pluto.sh` exits 0, all isolation and hashed-ConfigMap assertions pass, zero `sync-wave` occurrences exist, and `reconcile.yaml` contains exactly 1 OpenTofu image line.

- [ ] **Step 7: Verify zero regression on rendered in-cluster `rustfs-config-reconcile` objects**

Diff the rendered `Job/rustfs-config-reconcile` and `CronJob/rustfs-config-reconcile` against `main`:

```bash
TMPMAIN="$(mktemp -d)"
trap 'rm -rf "$TMPMAIN"' EXIT
git archive main rustfs-config | tar -x -C "$TMPMAIN"
diff -u \
  <(kubectl kustomize "$TMPMAIN/rustfs-config" | yq 'select(.metadata.name == "rustfs-config-reconcile")') \
  <(kubectl kustomize rustfs-config | yq 'select(.metadata.name == "rustfs-config-reconcile")')
```

Expected: Empty diff (exit code 0).

- [ ] **Step 8: Commit Task 2**

```bash
git add rustfs-config/external-secret-vmubthh01.yaml \
  rustfs-config/rbac.yaml \
  rustfs-config/pvc.yaml \
  rustfs-config/reconcile.yaml \
  rustfs-config/kustomization.yaml
git commit -m "feat(rustfs-config): add YAML-anchored vmubthh01 reconciler and root ExternalSecret"
```

---

### Task 3: Documentation and final verification

**Files:**
- Modify: `rustfs-config/README.md`
- Modify: `README.md`

**Interfaces:**
- Consumes: Final directory layout, resource names, and workflows established in Tasks 1 and 2.
- Produces: Operator documentation for both RustFS instances and a verified PR-ready branch.

- [ ] **Step 1: Update `rustfs-config/README.md`**

Update the overview to explain that `rustfs-config/` manages two RustFS instances in namespace `rustfs` through one ArgoCD Application and a shared YAML-anchored `reconcile.yaml`:
- `tofu/` — in-cluster HA RustFS (`s3.k8s.somemissing.info`, root `Secret/rustfs-root`, SA `rustfs-config-reconciler`, state `tfstate-default-rustfs-config`, CronJob `17 */6 * * *`).
- `tofu-vmubthh01/` — off-site HostHatch VPS RustFS (`vmubthh01.s.nickv.me`, root `ExternalSecret/rustfs-vmubthh01-root` from Bitwarden, SA `rustfs-vmubthh01-config-reconciler`, state `tfstate-default-rustfs-vmubthh01-config`, CronJob `37 */6 * * *`).

Add a concise `vmubthh01` section covering:
- Local validation for `tofu-vmubthh01/`.
- Adding a new bucket (`buckets.tf`) while root credentials are shared.
- Migrating an existing bucket to per-app credentials (`consumers.tf` + `moved { from = minio_s3_bucket.bucket["<name>"]; to = minio_s3_bucket.consumer["<name>"] }` + namespace RoleBinding to `rustfs-vmubthh01-config-reconciler`).
- Retiring `tofu-vmubthh01/imports.tf` (optional cleanup after the first successful reconcile; remove from `kustomization.yaml` in the same edit).

- [ ] **Step 2: Update root `README.md`**

Under `## HA rustfs (S3)` -> `### Adding a consumer` (around lines 149-156), add one sentence noting that `rustfs-config/` also manages the off-site `vmubthh01.s.nickv.me` RustFS instance (`rustfs-config/tofu-vmubthh01/`).

- [ ] **Step 3: Run full local validation suite**

Run from `.worktrees/rustfs-vmubthh01-config`:

```bash
tofu fmt -check -recursive rustfs-config/
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-prom-selectors.sh
git status --short
```

Expected: All validation scripts pass with exit code 0, and `git status --short` shows only `rustfs-config/README.md` and `README.md` modified.

- [ ] **Step 4: Commit Task 3**

```bash
git add rustfs-config/README.md README.md
git commit -m "docs(rustfs-config): document vmubthh01 OpenTofu setup and migration path"
```

- [ ] **Step 5: Post-merge live verification (after PR merge to `main`)**

Once the user merges the PR and ArgoCD syncs `application.rustfs-config.yaml`:

```bash
kubectl -n rustfs get externalsecret rustfs-vmubthh01-root
kubectl -n rustfs get secret rustfs-vmubthh01-root tfstate-default-rustfs-vmubthh01-config
kubectl -n rustfs get jobs,cronjobs
kubectl -n rustfs logs job/rustfs-vmubthh01-config-reconcile --tail=40
kubectl -n rustfs logs job/rustfs-config-reconcile --tail=20
```

Expected:
- `ExternalSecret/rustfs-vmubthh01-root` reports `READY=True` / `SecretSynced`.
- `Job/rustfs-vmubthh01-config-reconcile` completes `1/1`, logs `Apply complete! Resources: 18 imported, 0 added, 0 changed, 0 destroyed.`, and creates `Secret/tfstate-default-rustfs-vmubthh01-config`.
- `Job/rustfs-config-reconcile` completes `1/1` with `No changes.`
- All 18 buckets remain listed on `https://vmubthh01.s.nickv.me` via `rclone lsd`.
