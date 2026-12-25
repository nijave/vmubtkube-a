# OpenTofu IaC for `vmubthh01` RustFS — Design

> **Update 2026-12-20:** the `rustfs-config/` Kustomize layout and per-bucket
> VolSync RBAC/SecretStore flow described here were superseded by the local
> Helm chart whose `values.yaml` `consumers` list renders both the vmubthh01
> OpenTofu config and shared VolSync RBAC/`SecretStore/volsync-s3-creds`; see
> `rustfs-config/README.md`.

Status: implemented; the layout was later refactored to the local `rustfs-config` Helm chart (see `rustfs-config/README.md`).

## Intent and Why

The off-site RustFS instance at `https://vmubthh01.s.nickv.me` (HostHatch VPS, managed by Ansible in `~/Documents/workspace/misc/ansible/vmubthh01.yml`) holds the cluster's off-site VolSync restic repositories and CloudNativePG WAL/base backups (~114 GiB across 18 buckets). Today every bucket is created by hand and every cluster backup client shares the root credentials stored in Bitwarden (`volsync-restic-repo-id-1` / `volsync-restic-repo-secret-1`).

This change brings `vmubthh01` under declarative OpenTofu management inside the existing `rustfs` namespace alongside the in-cluster HA RustFS reconciler (`rustfs-config/`), importing all existing manually created buckets into state without disrupting live backups and putting the `consumers.tf` scaffolding in place for per-app credentials in a later pass.

## Goals, Non-Goals, and Anti-Goals

**Goals**
- Manage `vmubthh01` buckets (and future users/policies/consumer Secrets) declaratively with OpenTofu using the `aminueza/minio` provider.
- Import all 18 existing buckets on `vmubthh01` automatically on first reconcile, with zero manual `tofu import` CLI commands and zero data disruption.
- Pull `vmubthh01` root credentials from Bitwarden via External Secrets Operator (`ClusterSecretStore/default`).
- Reuse the existing `rustfs-config/reconcile.yaml` structure via YAML anchors inside namespace `rustfs`.
- Keep OpenTofu state, cache PVC, and ServiceAccount isolated from the in-cluster HA RustFS reconciler.
- Leave clean scaffolding (`consumers.tf`) and migration guidance (`moved` blocks) for adopting per-app credentials later.

**Non-Goals**
- Migrating existing VolSync `ReplicationSource` or CNPG `ObjectStore` manifests off the shared Bitwarden root keys in this change.
- Modifying `vmubthh01` host configuration (podman Quadlet, nginx, UFW, or Ansible vault).
- Adding bucket versioning, lifecycle rules, or tags to existing buckets (none are configured today).
- Deleting or cleaning up the two older buckets (`logs`, `volsync`) during initial import.

**Anti-Goals**
- Any bucket deletion, recreation, or modification during import or subsequent reconciles.
- `ReadWriteOnce` PVC Multi-Attach deadlocks between the in-cluster and `vmubthh01` reconcile Jobs.
- Unintended behavioral changes to the existing in-cluster `rustfs-config-reconcile` Job/CronJob.
- Exposing or printing root credentials in manifests, logs, or transcripts.

## Current State and Constraints

Verified read-only against `https://vmubthh01.s.nickv.me` and cluster namespace `rustfs` on 2026-12-04:

- **Endpoint & Admin API:** `https://vmubthh01.s.nickv.me` (nginx TLS on 443 proxying to `[::1]:9000`). MinIO Admin API endpoints (`user`, `policy`, `group`) respond cleanly through nginx with the Bitwarden root keys.
- **IAM state:** 0 custom IAM users, 0 custom policies (only the 8 built-ins), 0 groups.
- **Buckets (18 total):** All `private`, un-versioned, no lifecycle rules, no tags:
  - CNPG (3): `cnpg-default`, `cnpg-immich`, `cnpg-woodpecker`
  - VolSync (13): `volsync-cross-seed`, `volsync-deluge`, `volsync-immich`, `volsync-jellyfin`, `volsync-mumble`, `volsync-papra`, `volsync-postgres-immich`, `volsync-prowlarr`, `volsync-radarr`, `volsync-rtorrent`, `volsync-sabnzbd`, `volsync-sonarr`, `volsync-vikunja`
  - Older buckets from 2026-01-04 (2): `logs` (0 objects, 0 B) and `volsync` (2,245 objects, 36.8 GiB)
- **Root credentials:** Bitwarden keys `volsync-restic-repo-id-1` and `volsync-restic-repo-secret-1` (accessible via `ClusterSecretStore/default`) are the `vmubthh01` RustFS root credentials.
- **Existing in-cluster reconciler:** `application.rustfs-config.yaml` deploys `rustfs-config/` into namespace `rustfs` using OpenTofu `ghcr.io/opentofu/opentofu:1.13.11`, `aminueza/minio ~> 3.48.0`, state Secret `tfstate-default-rustfs-config`, and a 1Gi RWO cache PVC `rustfs-config-tofu-cache`.
- **CI & Renovate:** `.ci/validate.sh`, `.ci/validate-prom-rules.sh`, and `.ci/validate-prom-selectors.sh` already exclude `rustfs-config/` from direct manifest validation and validate it via `kustomize build | kubeconform -strict`. Renovate's built-in `terraform` manager auto-discovers all `**/*.tf` and `.terraform.lock.hcl` files without extra entries in `renovate.json`.

## Approaches Considered

1. **Extend `rustfs-config/` with shared YAML anchors in `reconcile.yaml` (Selected)**
   - Keep `application.rustfs-config.yaml` and `rustfs-config/tofu/` unchanged, add `rustfs-config/tofu-vmubthh01/`, and anchor common container/job/cronjob fields across both reconcilers in `rustfs-config/reconcile.yaml`'s `v1 List`.
   - *Trade-offs:* Directly achieves cross-instance YAML anchor reuse (anchors only resolve within a single YAML document), requires zero `.ci/` script edits, and keeps a single OpenTofu image reference for Renovate. Accepted trade-off: both Sync-hook Jobs belong to one ArgoCD Application, so a change to either config runs both Sync hooks and a WAN outage to `vmubthh01` fails the `rustfs-config` Application sync until connectivity returns (staggered CronJobs remain independent).
2. **Sibling ArgoCD Application (`rustfs-vmubthh01-config/`) mirroring `rustfs-config/`**
   - Separate `application.rustfs-vmubthh01-config.yaml` and `rustfs-vmubthh01-config/` in namespace `rustfs`, copying `reconcile.yaml`'s Job/CronJob anchor pattern and updating the 3 `.ci/validate*.sh` exclusion lists.
   - *Trade-offs:* Full ArgoCD sync/failure isolation between local HA RustFS and the off-site VPS, at the cost of duplicating the reconcile manifest and touching CI scripts.
3. **Shared Kustomize base + two overlays (`rustfs-config/base` + `overlays/{k8s,vmubthh01}`)**
   - Two ArgoCD Applications with kustomize patches instead of cross-instance YAML anchors.
   - *Trade-offs:* DRY and sync-isolated, but restructures existing `rustfs-config/` paths and relies on kustomize patches rather than YAML anchors.

**Why Approach 1:** Matches the explicit goal of running in the existing `rustfs` namespace while reusing `rustfs-config/reconcile.yaml` as a YAML-anchored template, with minimal repo churn.

## Design

### Directory Layout (`rustfs-config/`)

Existing `rustfs-config/tofu/` stays untouched so in-cluster HA RustFS paths and state are unaffected.

```text
rustfs-config/
├── .gitignore                        # add tofu-vmubthh01/.terraform/
├── README.md                         # document both instances + vmubthh01 bucket/migration workflow
├── external-secret-vmubthh01.yaml    # NEW: ExternalSecret syncing Bitwarden root keys
├── kustomization.yaml                # add external-secret + second configMapGenerator entry
├── pvc.yaml                          # add rustfs-vmubthh01-config-tofu-cache (1Gi RWO)
├── rbac.yaml                         # add ServiceAccount rustfs-vmubthh01-config-reconciler
├── reconcile.yaml                    # YAML-anchored List with both Job + CronJob pairs
├── tofu/                             # existing in-cluster HA rustfs (unchanged)
└── tofu-vmubthh01/                   # NEW: OpenTofu config for vmubthh01
    ├── .terraform.lock.hcl           # matches tofu/.terraform.lock.hcl
    ├── main.tf                       # kubernetes backend + minio/kubernetes/random providers
    ├── buckets.tf                    # 18 buckets managed with force_destroy = false
    ├── imports.tf                    # declarative import blocks for the 18 pre-existing buckets
    └── consumers.tf                  # empty local.consumers = {} scaffold for future per-app creds
```

Root `README.md` also gets a short cross-reference noting that `rustfs-config/` manages both in-cluster HA RustFS and off-site `vmubthh01`.

### Root Credentials (`external-secret-vmubthh01.yaml`)

Syncs `volsync-restic-repo-id-1` and `volsync-restic-repo-secret-1` from `ClusterSecretStore/default` into `Secret/rustfs-vmubthh01-root` in namespace `rustfs` with keys `RUSTFS_ACCESS_KEY` and `RUSTFS_SECRET_KEY` (matching `rustfs-root`):

- `refreshInterval: 300s`
- No ArgoCD `sync-wave` annotation (matching the existing `rustfs-config/` manifests). Required `secretKeyRef` holds the Job pod in `CreateContainerConfigError` until ESO populates `rustfs-vmubthh01-root` without consuming `backoffLimit` retries.

### RBAC (`rbac.yaml`)

Add a dedicated `ServiceAccount` named `rustfs-vmubthh01-config-reconciler` and include it as a second subject in `RoleBinding/rustfs-config-reconciler` (namespace `rustfs`).

- *Our call:* Separate ServiceAccount rather than sharing `rustfs-config-reconciler`. Both need the same `secrets`/`leases` Role inside namespace `rustfs` for their Kubernetes backend state Secrets (`tfstate-default-rustfs-config` vs `tfstate-default-rustfs-vmubthh01-config`), but a separate ServiceAccount ensures the `vmubthh01` reconciler has zero access to in-cluster consumer namespaces (such as `sleep-analyzer`) today, and lets future `vmubthh01` consumer namespaces grant least-privilege secret-write bindings specifically to `rustfs-vmubthh01-config-reconciler`.

### Cache PVC (`pvc.yaml`)

Add a second `PersistentVolumeClaim` (`rustfs-vmubthh01-config-tofu-cache`, `1Gi`, `ReadWriteOnce`, `storageClassName: zfs-generic-iscsi-csi`, matching `rustfs-config-tofu-cache`).

- *Why separate:* Both Sync-hook Jobs run concurrently during an ArgoCD sync; sharing one `ReadWriteOnce` PVC across pods scheduled on different nodes would deadlock with Multi-Attach errors and corrupt `TF_DATA_DIR`.

### YAML-Anchored Reconciler (`reconcile.yaml`)

Keep a single `apiVersion: v1`, `kind: List` containing four items:
1. `Job/rustfs-config-reconcile`
2. `CronJob/rustfs-config-reconcile` (`schedule: "17 */6 * * *"`)
3. `Job/rustfs-vmubthh01-config-reconcile`
4. `CronJob/rustfs-vmubthh01-config-reconcile` (`schedule: "37 */6 * * *"`, staggered 20 minutes — our call)

Shared YAML anchors inside the document (verified compatible with `kubectl kustomize` + `configMapGenerator` hash rewriting):
- `&sync-hook-annotations` (`argocd.argoproj.io/hook: Sync`, `argocd.argoproj.io/hook-delete-policy: BeforeHookCreation`)
- `&reconcile-job-defaults` (`backoffLimit: 8`, `ttlSecondsAfterFinished: 86400`)
- `&reconcile-container` (`name: reconcile`, `# renovate:` + `image: ghcr.io/opentofu/opentofu:1.13.11`, `imagePullPolicy`, `command`, `args`, `volumeMounts`, `resources`) — overridden via `<<: *reconcile-container` solely for `env` (`rustfs-root` vs `rustfs-vmubthh01-root`)
- `&cronjob-defaults` (`concurrencyPolicy: Forbid`, `successfulJobsHistoryLimit: 3`, `failedJobsHistoryLimit: 3`)
- `&k8s-reconcile` and `&vmubthh01-reconcile` Job specs referenced by each corresponding CronJob's `jobTemplate.spec`

The rendered YAML for `Job/rustfs-config-reconcile` and `CronJob/rustfs-config-reconcile` must remain functionally identical to `main`.

### Kustomization (`kustomization.yaml`)

- Add `external-secret-vmubthh01.yaml` to `resources`.
- Add a second `configMapGenerator` entry:
  - `name: rustfs-vmubthh01-config-tofu-config`
  - `files`: `tofu-vmubthh01/main.tf`, `tofu-vmubthh01/buckets.tf`, `tofu-vmubthh01/imports.tf`, `tofu-vmubthh01/consumers.tf`, `tofu-vmubthh01/.terraform.lock.hcl`

### OpenTofu Configuration (`tofu-vmubthh01/`)

- **`main.tf`:**
  - `required_version = ">= 1.11.0"`
  - `backend "kubernetes"` with `secret_suffix = "rustfs-vmubthh01-config"`, `namespace = "rustfs"`, `in_cluster_config = true`
  - `required_providers`: `hashicorp/kubernetes ~> 3.0`, `aminueza/minio ~> 3.48.0`, `hashicorp/random ~> 3.7` (matching `tofu/main.tf` and `.terraform.lock.hcl`)
  - `provider "kubernetes" {}`
  - `provider "minio"` with `minio_server = "vmubthh01.s.nickv.me"`, `minio_ssl = true`, `minio_region = "us-east-1"` (credentials from `MINIO_USER` / `MINIO_PASSWORD`)
- **`buckets.tf`:**
  - `local.buckets = toset([...])` listing all 18 existing buckets (`cnpg-default`, `cnpg-immich`, `cnpg-woodpecker`, `logs`, `volsync`, `volsync-cross-seed`, `volsync-deluge`, `volsync-immich`, `volsync-jellyfin`, `volsync-mumble`, `volsync-papra`, `volsync-postgres-immich`, `volsync-prowlarr`, `volsync-radarr`, `volsync-rtorrent`, `volsync-sabnzbd`, `volsync-sonarr`, `volsync-vikunja`).
  - `resource "minio_s3_bucket" "bucket"` with `for_each = local.buckets`, `bucket = each.key`, `force_destroy` left at default `false` (explicit comment noting non-empty buckets cannot be deleted).
- **`imports.tf`:**
  - Separate `local.imported_buckets = toset([...same 18 names...])` with:
    ```hcl
    import {
      for_each = local.imported_buckets
      to       = minio_s3_bucket.bucket[each.key]
      id       = each.key
    }
    ```
  - *Why separate from `local.buckets`:* Decoupling `imported_buckets` from `buckets` guarantees that adding a new bucket to `local.buckets` before `imports.tf` is retired creates the new bucket normally instead of failing with a missing remote object error. Once imported into `tfstate-default-rustfs-vmubthh01-config`, `import` blocks become harmless no-ops and `imports.tf` can be deleted in a follow-up cleanup PR.
- **`consumers.tf`:**
  - Same resource structure as `tofu/consumers.tf` with `local.consumers = {}`, `AWS_ENDPOINT_URL = "https://vmubthh01.s.nickv.me"`, and label `"app.kubernetes.io/managed-by" = "rustfs-vmubthh01-config"`.
  - Future per-app credential migration path (documented in `rustfs-config/README.md`): move an entry from `local.buckets` to `local.consumers` together with a `moved { from = minio_s3_bucket.bucket["<name>"]; to = minio_s3_bucket.consumer["<name>"] }` block (and the consumer namespace's RoleBinding to `rustfs-vmubthh01-config-reconciler`) so the bucket transfers to per-app management with zero recreation.

## Verification Strategy

1. **Static validation:** `tofu init -backend=false`, `tofu validate`, and `tofu fmt -check -recursive` in `rustfs-config/tofu-vmubthh01/` (and `rustfs-config/tofu/`).
2. **Manifest & schema validation:** `kubectl kustomize rustfs-config/ | kubeconform -strict -summary ...` (plus `.ci/validate.sh` and `.ci/validate-pluto.sh`), and diffing the rendered in-cluster `rustfs-config-reconcile` Job/CronJob against `main` to confirm zero unintended drift.
3. **Read-only live import dry-run (before merge):** Run `tofu plan` locally against `https://vmubthh01.s.nickv.me` using a disposable temporary directory (local backend override, credentials loaded into env vars without printing) to confirm `aminueza/minio` `3.48.0` plans `18 to import, 0 to add, 0 to change, 0 to destroy` with no provider hangs or attribute drift.
4. **Post-merge live verification:** Confirm `ExternalSecret/rustfs-vmubthh01-root` syncs `Ready`, `Job/rustfs-vmubthh01-config-reconcile` completes cleanly, `Secret/tfstate-default-rustfs-vmubthh01-config` exists in `rustfs`, and all 18 buckets remain intact on `vmubthh01`.

## Left to the Builder

- Exact YAML anchor naming and key ordering inside `reconcile.yaml` (provided `kubectl kustomize` expands cleanly and passes `kubeconform -strict`).
- Whether to copy `.terraform.lock.hcl` verbatim from `tofu/` or regenerate via `tofu providers lock` (both produce the same pinned hashes for linux_amd64).
- Commit granularity and PR description in the `feat/rustfs-vmubthh01-config` worktree.
- Optional removal of `imports.tf` in a follow-up commit after the first production reconcile succeeds.
