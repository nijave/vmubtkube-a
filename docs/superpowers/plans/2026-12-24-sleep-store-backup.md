# Chart-driven bucket replication (`buckets` + `replicate: true`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `rustfs-config/values.yaml`'s `buckets` map the single declaration of in-cluster RustFS buckets, and make `replicate: true` generate source versioning/lifecycle, RustFS bucket replication, the matching `vmubthh01` target bucket/versioning/lifecycle, a dedicated target replication user/policy and Secret, and the alert for a stalled replication queue.

**Architecture:** The shared `rustfs-config` Helm chart renders a new `buckets.json` from `.Values.buckets` into both OpenTofu ConfigMaps. `tofu/buckets.tf` creates and lifecycle-manages every declared cluster bucket (moving the three existing sleep bucket/lifecycle state addresses), adds versioning and `minio_s3_bucket_replication` for entries with `replicate: true`, and reads `rustfs/s3-replication-target` for the target credentials. `tofu-vmubthh01/replicated-buckets.tf` filters the same JSON for `replicate: true` and creates the same-named target buckets, versioning, target lifecycle, one generated `replication-target` IAM user/policy scoped to those buckets, and the `s3-replication-target` Secret in namespace `rustfs`. Existing sleep users/policies/Secrets stay in `tofu/sleep-analyzer.tf`, pointing at the moved bucket resources; existing `hh` VolSync/CNPG `consumers` stay unchanged.

**Tech Stack:** Helm 3 (local chart in `rustfs-config/`), OpenTofu `>= 1.11.0`, `aminueza/minio ~> 3.38.6` (pinned in PR #1974), `hashicorp/kubernetes ~> 3.0`, `hashicorp/random ~> 3.7`, Kubernetes backend state in namespace `rustfs`, RustFS 1.1.0 (cluster) and `latest` (`vmubthh01`), ArgoCD Sync-hook Jobs + 6-hourly CronJobs, Prometheus Operator `PrometheusRule`/`promtool`.

**Spec:** `docs/superpowers/specs/2026-12-24-sleep-store-backup-design.md`

> **Status: completed (2026-12-23); all steps are checked below.** Merged in PR #1965 (`07b282a`) with the follow-up provider pin in PR #1974 (`abcb135`); live reconcilers verified 2026-12-25.

### Execution record

- **Merged work:** `62036e7` (values `buckets` + `tofu/buckets.tf` move),
  `cb294b4` (replicated resources + source rules), `fdb22ef`
  (`RustfsReplicationBacklog` rule + tests), `432ff7d` (README docs),
  `318b266` (plan recipe fix), `af4e0f9` (target lifecycle shape fix), merged
  as PR #1965 (`07b282a`); follow-up PR #1974 (`abcb135`) pinned the provider
  and added the two RustFS-required version actions.
- **Deviations:** `aminueza/minio` is pinned to `~> 3.38.6` (madmin-go v3)
  because 3.39+ sends an `insecureTLS` field that RustFS 1.1.0 rejects
  (`rustfs/rustfs#10932`). The target policy also grants
  `s3:ListBucketVersions` and `s3:DeleteObjectVersion`. Target lifecycle uses
  one `expiration` block with either `days` or `expired_object_delete_marker`.
- **Live verification (2026-12-25):** `Application/rustfs-config` is
  Synced/Healthy; completed Sync-hook Jobs and 6-hourly CronJobs on both
  instances; `rustfs/s3-replication-target` has `AWS_ACCESS_KEY_ID`,
  `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINT_URL`, `AWS_REGION`; cluster OpenTofu
  reports no changes with `minio_s3_bucket.managed` and
  `minio_s3_bucket_replication.managed` for both replicated buckets, and the
  off-site config is applied.

## Global Constraints

- **One bucket list.** `rustfs-config/values.yaml` gains a top-level `buckets` map with exactly these current entries: `sleep-recordings` (`replicate: true`, `targetLifecycle: [{prefix: snapshots/, expirationDays: 30, noncurrentDays: 1}]`), `sleep-private` (`replicate: true`), `sleep-results: {}`. `replicate` defaults to `false`; no other bucket names or flags are added in this plan.
- **Generated Terraform names.** In `tofu/`: `local.declared_buckets`, `local.replicated_buckets`, `minio_s3_bucket.managed`, `minio_s3_bucket_versioning.managed`, `minio_s3_bucket_lifecycle.managed`, `data.kubernetes_secret_v1.replication_target`, `minio_s3_bucket_replication.managed`. In `tofu-vmubthh01/`: `local.declared_buckets`, `local.replicated_buckets`, `minio_s3_bucket.replicated`, `minio_s3_bucket_versioning.replicated`, `minio_s3_bucket_lifecycle.replicated`, `random_password.replication_target`, `minio_iam_user.replication_target`, `minio_iam_policy.replication_target`, `minio_iam_user_policy_attachment.replication_target`, `kubernetes_secret_v1.replication_target`. Use `declared_buckets` rather than `buckets` because `tofu-vmubthh01/buckets.tf` already defines `local.buckets`; duplicate locals are a validation error.
- **Exact replication values.** `resync_version = 1`; one rule: `enabled = true`, `priority = 1`, `existing_object_replication = true`, `delete_replication = false`, `delete_marker_replication = false`; target `bucket` = source bucket name, `host = "vmubthh01.s.nickv.me"`, `secure = true`, `path_style = "on"`, `region = "us-east-1"`, `health_check_period = "60s"`, credentials from `data.kubernetes_secret_v1.replication_target[0].data`.
- **Exact target identity.** IAM user `replication-target`; policy `consumer-replication-target`; Secret `s3-replication-target` in namespace `rustfs`, label `app.kubernetes.io/managed-by: rustfs-config`, fields `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINT_URL = "https://vmubthh01.s.nickv.me"`, `AWS_REGION = "us-east-1"`. No root key in either Terraform config beyond the existing reconcile Job root env vars.
- **Lifecycle rules.** Every `buckets` entry keeps `abort-unfinished-uploads` (`days_after_initiation = 1`). Replicated source buckets add `expire-noncurrent-versions` (`noncurrent_version_expiration { noncurrent_days = 7 }` + `expiration { expired_object_delete_marker = true }`). Target replicated buckets add `targetLifecycle` rules: for `snapshots/` in `sleep-recordings`, `expire-snapshots` (`filter { prefix = "snapshots/" }`, `expiration { days = 30 }`, `noncurrent_version_expiration { noncurrent_days = 1 }`) and `cleanup-snapshots` (`filter { prefix = "snapshots/" }`, `expiration { expired_object_delete_marker = true }`); `sleep-private` has no target expiry. Rule IDs must be unique per bucket.
- **No destructive state change.** Add `moved` blocks for `minio_s3_bucket.sleep["<bucket>"]` → `minio_s3_bucket.managed["<bucket>"]` and `minio_s3_bucket_lifecycle.sleep["<bucket>"]` → `minio_s3_bucket_lifecycle.managed["<bucket>"]` for all three existing buckets. `force_destroy` stays false. No bucket/user/policy/Secret is to be deleted or replaced.
- **No RBAC or consumer changes.** Do not edit `rustfs-config/templates/rbac.yaml`, `rustfs-config/templates/volsync-creds.yaml`, `tofu/consumers.tf`, or `tofu-vmubthh01/consumers.tf`. Do not expose `s3-replication-target` through the VolSync reader ClusterRole. Both reconcilers already have Secret access in namespace `rustfs`.
- **Providers and images unchanged.** Keep the existing `aminueza/minio ~> 3.38.6` (pinned in PR #1974; the initial `~> 3.49.0` bump was rejected live), `kubernetes ~> 3.0`, `random ~> 3.7` lockfiles and `ghcr.io/opentofu/opentofu:1.13.13`; do not add dependencies or bump images.
- **Do not print secrets.** Never echo, paste, or commit Secret data, generated passwords, kubeconfigs, or credential files. Live checks use mode-0600 temp files removed by traps and print only counts, statuses, and booleans.
- **Git hygiene.** Work in a feature branch/worktree off `main`; stage explicit paths only (`git add <paths>`), run `git diff --cached --check`, and commit per task. The docs PR (this spec + plan) is separate from implementation; implementation starts only after both are merged.
- **Validation commands.** Stage new paths before validators (`.ci/validate.sh` and `.ci/validate-prom-rules.sh` enumerate `git ls-files`). Run the chart/OpenTofu render recipe below for every chart change. For every alert change run `sh .ci/validate-prom-rules.sh`. Do not run `git add -A`.

## Common validation recipe

Run from the repository root after any change to `rustfs-config/values.yaml`,
`rustfs-config/templates/tofu-configmaps.yaml`, or a `.tf` file. It renders the
chart, extracts both ConfigMaps' data keys to scratch directories, and runs
OpenTofu without a remote backend or state:

```bash
TMP=$(mktemp -d)
helm template rustfs-config rustfs-config --namespace rustfs > "$TMP/rendered.yaml"
mkdir -p "$TMP/tofu" "$TMP/tofu-vmubthh01"
for pair in rustfs-config-tofu-config:tofu rustfs-vmubthh01-config-tofu-config:tofu-vmubthh01; do
  cm=${pair%%:*}; dir=${pair#*:}
  keys=$(yq -r "select(.kind == \"ConfigMap\" and .metadata.name == \"$cm\") | .data | keys | .[]" "$TMP/rendered.yaml")
  for key in $keys; do
    yq -r "select(.kind == \"ConfigMap\" and .metadata.name == \"$cm\") | .data[\"$key\"]" "$TMP/rendered.yaml" > "$TMP/$dir/$key"
  done
done
( cd "$TMP/tofu" && tofu init -backend=false -lockfile=readonly && tofu validate && tofu fmt -check -recursive )
( cd "$TMP/tofu-vmubthh01" && tofu init -backend=false -lockfile=readonly && tofu validate && tofu fmt -check -recursive )
echo "rendered ConfigMaps at $TMP/rendered.yaml"
```

Expected: both `tofu validate` runs print
`Success! The configuration is valid.`, both `tofu fmt -check -recursive`
commands exit 0, and `tofu init` does not change either lockfile.

## Review Focus

1. **A bucket is recreated instead of moved.** The three existing `sleep` buckets and their lifecycle resources have Terraform state under `minio_s3_bucket.sleep["<name>"]` / `minio_s3_bucket_lifecycle.sleep["<name>"]`; removing those resources without `moved` blocks would plan destroy/create (deleting buckets only if expressions/state were mishandled) and lose bucket identity. Pinned by the six `moved` blocks in Task 1 and the live no-destroy check in Task 5.
2. **Cold-start missing `s3-replication-target`.** The in-cluster apply reads the Secret that the `hh` apply writes. If the in-cluster Sync-hook Job starts first it errors on the missing Secret; the existing `backoffLimit: 8` retry (~25 min) and staggered CronJobs (`:17`/`:37`) must converge, and the source rule must wait until target buckets are versioned. Pinned by the `count` guard/data dependency in Task 2, the hh Secret `depends_on`, and the Task 5 ordering check.
3. **Replicated buckets are versioned but noncurrent versions grow unbounded.** `sleep-recordings/snapshots/` deletes create delete markers and leave old snapshot versions on the cluster; source lifecycle must expire noncurrent versions at 7 days and refresh delete markers, while target lifecycle must expire snapshots at 30 days. Pinned by exact lifecycle rule assertions in Tasks 1 and 2 and the post-apply lifecycle/version check in Task 5.
4. **Snapshots are replicated accidentally without cleanup or raw/manifests are expired by mistake.** The provider configures one whole-bucket rule per target host; `sleep-recordings/snapshots/` therefore replicates and must be bounded on `hh`, while `raw/`, `manifests/` and `models/` must never be expired. Pinned by the `filter { prefix = "snapshots/" }` assertions on both target rules, the absence of target expiry for `sleep-private`/raw/manifests, and the size/count check in Task 5.
5. **Deletes propagate or the target user can touch other `hh` buckets.** A rule with `delete_replication = true` or `delete_marker_replication = true` would remove backup history on source cleanup; a target policy missing the RustFS-required delete actions fails validation, while one scoped too broadly reaches VolSync/CNPG buckets. Pinned by the `delete_replication = false` / `delete_marker_replication = false` assertions, the policy resource list built only from `minio_s3_bucket.replicated`, and the source-delete/target-keeps probe in Task 5.

---

## File Structure

| File | Responsibility |
|---|---|
| `rustfs-config/values.yaml` (modify) | Single `buckets` map with `sleep-recordings`, `sleep-private`, `sleep-results`, optional `replicate` and `targetLifecycle` fields |
| `rustfs-config/templates/tofu-configmaps.yaml` (modify) | Render `buckets.json` into both ConfigMaps; ship `tofu/buckets.tf` and `tofu-vmubthh01/replicated-buckets.tf` |
| `rustfs-config/tofu/buckets.tf` (create) | Cluster bucket/lifecycle/versioning resources, `moved` blocks, target Secret data source, replication rules |
| `rustfs-config/tofu/sleep-analyzer.tf` (modify) | Remove bucket/lifecycle definitions; keep sleep users/policies/Secrets and point ARNs at `minio_s3_bucket.managed` |
| `rustfs-config/tofu-vmubthh01/replicated-buckets.tf` (create) | Target buckets/versioning/lifecycle, generated `replication-target` user/policy/Secret for `replicate: true` entries |
| `rustfs-ha-alerts.yaml` (modify) | Add `RustfsReplicationBacklog` rule |
| `.ci/test/prom-rules/rustfs-alerts.test.yaml` (modify) | promtool tests for backlog firing, healthy quiet, and namespace isolation |
| `README.md` (modify) | Update HA rustfs backup statement to the actual replicated/not-replicated state |
| `rustfs-config/README.md` (modify) | Document `buckets`, `replicate`, generated JSON/resources, lifecycle, `moved`, Secret/RBAC, validation recipes |

No files are created under `sleep-analyzer/`, `rustfs-config/templates/rbac.yaml`, or the existing `consumers` config.

---

### Task 1: Add the single `buckets` list and move cluster buckets/lifecycle into generated Terraform

**Files:**
- Modify: `rustfs-config/values.yaml`
- Modify: `rustfs-config/templates/tofu-configmaps.yaml`
- Create: `rustfs-config/tofu/buckets.tf`
- Modify: `rustfs-config/tofu/sleep-analyzer.tf`

**Interfaces:**
- Consumes: existing OpenTofu state addresses `minio_s3_bucket.sleep["sleep-recordings"|"sleep-private"|"sleep-results"]` and `minio_s3_bucket_lifecycle.sleep["..."]`; `rustfs-config/values.yaml` existing `consumers` map; `rustfs-config/tofu/sleep-analyzer.tf` existing `sleep_users` and Secrets.
- Produces: `buckets.json` in both ConfigMaps (`rustfs-config-tofu-config` and `rustfs-vmubthh01-config-tofu-config`); `tofu/buckets.tf` resources listed in Global Constraints with `moved` blocks; `sleep-analyzer.tf` policy ARNs referencing `minio_s3_bucket.managed["..."]`. Task 2 adds replication/data source resources to `tofu/buckets.tf` and adds `replicated-buckets.tf` to the `hh` ConfigMap.

- [x] **Step 1: Create the implementation branch**

From the repository root after the docs PR is merged:

```bash
git switch main
git pull --ff-only
git switch -c feat/rustfs-bucket-replication
test -f docs/superpowers/specs/2026-12-24-sleep-store-backup-design.md
test -f docs/superpowers/plans/2026-12-24-sleep-store-backup.md
```

Expected: branch is `main` and both docs files exist (exit 0).

- [x] **Step 2: Add the `buckets` map to `rustfs-config/values.yaml`**

Insert this block before `consumers:` (keep the existing `consumers` entries unchanged):

```yaml
# Buckets on the in-cluster HA rustfs. The key is the bucket name. Optional:
#   replicate: true - enable versioning and replicate the whole bucket to the
#     same-named bucket on vmubthh01 through RustFS bucket replication. The
#     target bucket, target versioning, target lifecycle, a generated
#     replication-target user/policy and Secret rustfs/s3-replication-target
#     are created from the same entry. Defaults to false.
#   targetLifecycle: optional rules applied to the replicated target bucket
#     only: list of {prefix, expirationDays, noncurrentDays}.
buckets:
  sleep-recordings:
    replicate: true
    targetLifecycle:
      - prefix: snapshots/
        expirationDays: 30
        noncurrentDays: 1
  sleep-private:
    replicate: true
  sleep-results: {}
```

- [x] **Step 3: Render `buckets.json` in both ConfigMaps and ship `tofu/buckets.tf`**

In `rustfs-config/templates/tofu-configmaps.yaml`:

- Add to `data` of `rustfs-config-tofu-config`, after `sleep-analyzer.tf`:
  ```yaml
    buckets.tf: |
  {{ .Files.Get "tofu/buckets.tf" | indent 4 }}
    buckets.json: |
  {{ .Values.buckets | toJson | indent 4 }}
  ```
  (Indentation must match the sibling entries: 2 spaces for the key, no leading spaces before `{{ ... | indent 4 }}`.)
- Add to `data` of `rustfs-vmubthh01-config-tofu-config`, after `consumers.tf`:
  ```yaml
    buckets.json: |
  {{ .Values.buckets | toJson | indent 4 }}
  ```
  Leave `volsync-consumers.json` and all other entries unchanged. (`replicated-buckets.tf` is added in Task 2.)

- [x] **Step 4: Create `rustfs-config/tofu/buckets.tf` (cluster buckets, lifecycle, versioning, moves)**

Use this exact structure and values:

```hcl
locals {
  # Single bucket list rendered from rustfs-config/values.yaml (buckets.json).
  # Key is the bucket name; optional replicate/targetLifecycle fields come from
  # the values file. Every declared bucket is managed here; sleep users stay
  # in sleep-analyzer.tf.
  declared_buckets   = jsondecode(file("${path.module}/buckets.json"))
  replicated_buckets = { for name, cfg in local.declared_buckets : name => cfg if try(cfg.replicate, false) }
}

resource "minio_s3_bucket" "managed" {
  for_each = local.declared_buckets
  bucket   = each.key
}

resource "minio_s3_bucket_versioning" "managed" {
  for_each = local.replicated_buckets
  bucket   = minio_s3_bucket.managed[each.key].bucket

  versioning_configuration {
    status = "Enabled"
  }
}

resource "minio_s3_bucket_lifecycle" "managed" {
  for_each = local.declared_buckets
  bucket   = minio_s3_bucket.managed[each.key].bucket

  rule {
    id = "abort-unfinished-uploads"
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  dynamic "rule" {
    for_each = contains(keys(local.replicated_buckets), each.key) ? [1] : []
    content {
      id = "expire-noncurrent-versions"
      noncurrent_version_expiration {
        noncurrent_days = 7
      }
      expiration {
        expired_object_delete_marker = true
      }
    }
  }
}

# Existing cluster buckets and lifecycle resources keep their state across the
# move from sleep-analyzer.tf; these blocks must accompany every resource below.
moved {
  from = minio_s3_bucket.sleep["sleep-recordings"]
  to   = minio_s3_bucket.managed["sleep-recordings"]
}
moved {
  from = minio_s3_bucket.sleep["sleep-private"]
  to   = minio_s3_bucket.managed["sleep-private"]
}
moved {
  from = minio_s3_bucket.sleep["sleep-results"]
  to   = minio_s3_bucket.managed["sleep-results"]
}
moved {
  from = minio_s3_bucket_lifecycle.sleep["sleep-recordings"]
  to   = minio_s3_bucket_lifecycle.managed["sleep-recordings"]
}
moved {
  from = minio_s3_bucket_lifecycle.sleep["sleep-private"]
  to   = minio_s3_bucket_lifecycle.managed["sleep-private"]
}
moved {
  from = minio_s3_bucket_lifecycle.sleep["sleep-results"]
  to   = minio_s3_bucket_lifecycle.managed["sleep-results"]
}
```

`force_destroy` is left unset (false) on `minio_s3_bucket.managed`, matching
the removed `sleep` resource.

- [x] **Step 5: Update `rustfs-config/tofu/sleep-analyzer.tf` to reference the moved buckets**

- Delete the `sleep_buckets = toset(["sleep-recordings", "sleep-results", "sleep-private"])` local.
- Change the three ARN locals to use `minio_s3_bucket.managed`:
  ```hcl
  sleep_recordings = "arn:aws:s3:::${minio_s3_bucket.managed["sleep-recordings"].bucket}"
  sleep_results    = "arn:aws:s3:::${minio_s3_bucket.managed["sleep-results"].bucket}"
  sleep_private    = "arn:aws:s3:::${minio_s3_bucket.managed["sleep-private"].bucket}"
  ```
- Delete the entire `resource "minio_s3_bucket" "sleep"` and `resource "minio_s3_bucket_lifecycle" "sleep"` blocks.
- Update the file header comment to say buckets and lifecycle come from
  `buckets.json`/`buckets.tf`; this file owns the sleep users, per-prefix
  policies and `s3-sleep-*` Secrets.
- Leave `sleep_users`, `minio_iam_policy.sleep`,
  `minio_iam_user.sleep`, `minio_iam_user_policy_attachment.sleep`,
  `random_password.sleep`, and `kubernetes_secret_v1.sleep` unchanged.

- [x] **Step 6: Render and validate the chart and cluster Terraform**

Run the Common validation recipe above, then these targeted assertions:

```bash
helm template rustfs-config rustfs-config --namespace rustfs > /tmp/rustfs-config-rendered.yaml
yq -r 'select(.kind == "ConfigMap" and .metadata.name == "rustfs-config-tofu-config") | .data["buckets.json"]' /tmp/rustfs-config-rendered.yaml |
  jq -e 'length == 3 and .["sleep-recordings"].replicate == true and .["sleep-private"].replicate == true and (.["sleep-results"].replicate // false) == false'
yq -r 'select(.kind == "ConfigMap" and .metadata.name == "rustfs-vmubthh01-config-tofu-config") | .data | has("buckets.json")' /tmp/rustfs-config-rendered.yaml
rg -q 'resource "minio_s3_bucket" "managed"' rustfs-config/tofu/buckets.tf
rg -q 'moved \{' rustfs-config/tofu/buckets.tf
test "$(rg -c 'from = minio_s3_bucket\.sleep\[' rustfs-config/tofu/buckets.tf)" = 3
test "$(rg -c 'from = minio_s3_bucket_lifecycle\.sleep\[' rustfs-config/tofu/buckets.tf)" = 3
test -z "$(rg 'minio_s3_bucket\.sleep|minio_s3_bucket_lifecycle\.sleep|resource "minio_s3_bucket"' rustfs-config/tofu/sleep-analyzer.tf)"
sh .ci/validate-helm.sh
```

Expected: `jq -e` exits 0; both ConfigMap checks print `true`/pass; the six
`moved` assertions pass; no old bucket resource references remain in
`sleep-analyzer.tf`; both OpenTofu directories validate and format-check; and
`.ci/validate-helm.sh` renders the chart (if the known local immich Helm
render abort occurs, record it and rely on CI, per repo practice).
`git diff --exit-code -- rustfs-config/tofu/.terraform.lock.hcl` must exit 0.

- [x] **Step 7: Commit Task 1**

```bash
git add rustfs-config/values.yaml rustfs-config/templates/tofu-configmaps.yaml rustfs-config/tofu/buckets.tf rustfs-config/tofu/sleep-analyzer.tf
git diff --cached --check
git commit -m "feat(rustfs-config): declare cluster buckets in chart values"
```

Expected: commit succeeds with only the four explicit paths.

---

### Task 2: Generate replicated target buckets/user/Secret and source replication rules

**Files:**
- Create: `rustfs-config/tofu-vmubthh01/replicated-buckets.tf`
- Modify: `rustfs-config/templates/tofu-configmaps.yaml`
- Modify: `rustfs-config/tofu/buckets.tf`

**Interfaces:**
- Consumes: `buckets.json` (`local.declared_buckets`/`local.replicated_buckets`) from Task 1; `minio_s3_bucket.managed` and `minio_s3_bucket_versioning.managed` from Task 1; Kubernetes namespace `rustfs`; existing `rustfs-vmubthh01-config-reconciler` ServiceAccount Role for Secrets in namespace `rustfs`.
- Produces: target resources on `hh` (`minio_s3_bucket.replicated`, `minio_s3_bucket_versioning.replicated`, `minio_s3_bucket_lifecycle.replicated`, `replication-target` user/policy, Secret `rustfs/s3-replication-target`); source `data.kubernetes_secret_v1.replication_target` and `minio_s3_bucket_replication.managed`. Task 3/4/5 consume these names.

- [x] **Step 1: Create `rustfs-config/tofu-vmubthh01/replicated-buckets.tf`**

Read the same rendered `buckets.json` into `local.declared_buckets` and
filter into `local.replicated_buckets = { for name, cfg in
local.declared_buckets : name => cfg if try(cfg.replicate, false) }`. Do not
use `local.buckets`: `tofu-vmubthh01/buckets.tf` already defines it for the
retired shared-root bucket set. Create these resources, keyed/guarded so an
empty replicated set creates nothing:

1. `minio_s3_bucket.replicated` (`for_each = local.replicated_buckets`,
   `bucket = each.key`, `force_destroy` unset/false).
2. `minio_s3_bucket_versioning.replicated` (`for_each = local.replicated_buckets`,
   `bucket = minio_s3_bucket.replicated[each.key].bucket`,
   `versioning_configuration { status = "Enabled" }`).
3. `minio_s3_bucket_lifecycle.replicated` (`for_each = minio_s3_bucket.replicated`,
   `bucket = each.value.bucket`). Build its `rule` blocks from a local rule map:
   - every bucket: `id = "abort-unfinished-uploads"`,
     `abort_incomplete_multipart_upload { days_after_initiation = 1 }`;
   - for each entry in `try(local.replicated_buckets[each.key].targetLifecycle, [])`:
     - `id = "expire-<slug>"`, `filter { prefix = r.prefix }`,
       `expiration { days = r.expirationDays }`, and when
       `try(r.noncurrentDays, null) != null`:
       `noncurrent_version_expiration { noncurrent_days = r.noncurrentDays }`;
     - `id = "cleanup-<slug>"`, same `filter { prefix = r.prefix }`,
       `expiration { expired_object_delete_marker = true }`.
     - `<slug>` is the prefix with `/` replaced by `-` and trailing `-`
       trimmed, so `snapshots/` becomes `expire-snapshots` and
       `cleanup-snapshots`. Rule IDs must be unique per bucket.
   - Expected rendered rules: `sleep-recordings`: `abort-unfinished-uploads`,
     `expire-snapshots` (`prefix: "snapshots/"`, `days: 30`,
     `noncurrent_days: 1`), `cleanup-snapshots` (`prefix: "snapshots/"`,
     `expired_object_delete_marker: true`); `sleep-private`: only
     `abort-unfinished-uploads`. Never add a whole-bucket expiry.
4. `random_password.replication_target`:
   `count = length(local.replicated_buckets) > 0 ? 1 : 0`,
   `length = 40`, `special = false`.
5. `minio_iam_user.replication_target` (`count` as above):
   `name = "replication-target"`,
   `secret = random_password.replication_target[0].result`.
6. `minio_iam_policy.replication_target` (`count` as above),
   `name = "consumer-replication-target"`, JSON policy:
   - bucket statement `Resource = [for b in minio_s3_bucket.replicated : "arn:aws:s3:::${b.bucket}"]`, actions:
     `s3:ListBucket`, `s3:ListBucketVersions`, `s3:ListBucketMultipartUploads`,
     `s3:GetBucketLocation`, `s3:GetBucketVersioning`,
     `s3:GetBucketObjectLockConfiguration`, `s3:GetEncryptionConfiguration`,
     `s3:GetReplicationConfiguration`;
   - object statement `Resource = [for b in minio_s3_bucket.replicated : "arn:aws:s3:::${b.bucket}/*"]`, actions:
     `s3:GetObject`, `s3:GetObjectVersion`, `s3:GetObjectVersionTagging`,
     `s3:PutObject`, `s3:ReplicateObject`, `s3:ReplicateDelete`,
     `s3:ReplicateTags`, `s3:AbortMultipartUpload`, `s3:ListMultipartUploadParts`,
     `s3:DeleteObject`, `s3:DeleteObjectVersion`, `s3:PutObjectRetention`,
     `s3:PutObjectLegalHold`, `s3:PutBucketObjectLockConfiguration`.
   - The resource lists are built only from `minio_s3_bucket.replicated`;
     never include `sleep-results` or existing VolSync/CNPG buckets.
7. `minio_iam_user_policy_attachment.replication_target` (`count` as above):
   `user_name = minio_iam_user.replication_target[0].id`,
   `policy_name = minio_iam_policy.replication_target[0].id`.
8. `kubernetes_secret_v1.replication_target` (`count` as above):
   ```hcl
   metadata {
     name      = "s3-replication-target"
     namespace = "rustfs"
     labels = {
       "app.kubernetes.io/managed-by" = "rustfs-config"
     }
   }
   data = {
     AWS_ACCESS_KEY_ID     = minio_iam_user.replication_target[0].name
     AWS_SECRET_ACCESS_KEY = random_password.replication_target[0].result
     AWS_ENDPOINT_URL      = "https://vmubthh01.s.nickv.me"
     AWS_REGION            = "us-east-1"
   }
   depends_on = [
     minio_s3_bucket_versioning.replicated,
     minio_iam_user_policy_attachment.replication_target,
   ]
   ```

- [x] **Step 2: Ship `replicated-buckets.tf` in the off-site ConfigMap**

In `rustfs-config/templates/tofu-configmaps.yaml`, add under
`rustfs-vmubthh01-config-tofu-config.data` (next to `buckets.json`):

```yaml
  replicated-buckets.tf: |
{{ .Files.Get "tofu-vmubthh01/replicated-buckets.tf" | indent 4 }}
```

- [x] **Step 3: Add source replication data source and rules to `rustfs-config/tofu/buckets.tf`**

Append:

```hcl
data "kubernetes_secret_v1" "replication_target" {
  count = length(local.replicated_buckets) > 0 ? 1 : 0

  metadata {
    name      = "s3-replication-target"
    namespace = "rustfs"
  }
}

resource "minio_s3_bucket_replication" "managed" {
  for_each = local.replicated_buckets
  bucket   = minio_s3_bucket.managed[each.key].bucket

  resync_version = 1

  rule {
    enabled                     = true
    priority                    = 1
    existing_object_replication = true
    delete_replication          = false
    delete_marker_replication   = false

    target {
      bucket             = each.key
      host               = "vmubthh01.s.nickv.me"
      secure             = true
      path_style         = "on"
      region             = "us-east-1"
      health_check_period = "60s"
      access_key         = data.kubernetes_secret_v1.replication_target[0].data["AWS_ACCESS_KEY_ID"]
      secret_key         = data.kubernetes_secret_v1.replication_target[0].data["AWS_SECRET_ACCESS_KEY"]
    }
  }

  depends_on = [minio_s3_bucket_versioning.managed]
}
```

Keep `local.replicated_buckets` and the Task 1 versioning/lifecycle resources
unchanged. No source IAM user, policy attachment, or secret is added for
replication.

- [x] **Step 4: Validate both OpenTofu configurations and the rendered chart**

Run the Common validation recipe above, then:

```bash
helm template rustfs-config rustfs-config --namespace rustfs > /tmp/rustfs-config-rendered.yaml
test "$(yq -r 'select(.kind == "ConfigMap" and .metadata.name == "rustfs-vmubthh01-config-tofu-config") | .data["replicated-buckets.tf"] | length > 0' /tmp/rustfs-config-rendered.yaml)" = "true"
test "$(yq -r 'select(.kind == "ConfigMap" and .metadata.name == "rustfs-vmubthh01-config-tofu-config") | .data | has("buckets.json")' /tmp/rustfs-config-rendered.yaml)" = "true"
rg -q 'data "kubernetes_secret_v1" "replication_target"' rustfs-config/tofu/buckets.tf
rg -q 'resource "minio_s3_bucket_replication" "managed"' rustfs-config/tofu/buckets.tf
rg -q 'existing_object_replication = true' rustfs-config/tofu/buckets.tf
rg -q 'delete_replication          = false' rustfs-config/tofu/buckets.tf
rg -q 'delete_marker_replication   = false' rustfs-config/tofu/buckets.tf
rg -q 'resource "kubernetes_secret_v1" "replication_target"' rustfs-config/tofu-vmubthh01/replicated-buckets.tf
! rg -q 'sleep-results|volsync-|cnpg-' rustfs-config/tofu-vmubthh01/replicated-buckets.tf
test -z "$(rg 'minio_iam_user|minio_iam_policy|kubernetes_secret' rustfs-config/tofu/sleep-analyzer.tf | rg 'replication' || true)"
git diff --exit-code -- rustfs-config/tofu/.terraform.lock.hcl rustfs-config/tofu-vmubthh01/.terraform.lock.hcl
```

Expected: the Common validation recipe succeeds in both directories; the ConfigMap
assertions pass; all grep assertions exit 0; neither bucket-name literal is in
the generic `replicated-buckets.tf`; no replication IAM/Secret resources were
added to `sleep-analyzer.tf`; both lockfiles are unchanged.

- [x] **Step 5: Commit Task 2**

```bash
git add rustfs-config/tofu-vmubthh01/replicated-buckets.tf rustfs-config/templates/tofu-configmaps.yaml rustfs-config/tofu/buckets.tf
git diff --cached --check
git commit -m "feat(rustfs-config): generate replicated buckets and source replication rules"
```

---

### Task 3: Alert on a persistent RustFS replication backlog and add promtool tests

**Files:**
- Modify: `rustfs-ha-alerts.yaml`
- Modify: `.ci/test/prom-rules/rustfs-alerts.test.yaml`

**Interfaces:**
- Consumes: existing metric `rustfs_replication_average_queued_count{namespace="rustfs"}` exported by `rustfs-metrics`; existing HA alert group `rustfs-ha`.
- Produces: `RustfsReplicationBacklog` warning alert with labels `{severity: warning, namespace: rustfs}` and exact annotations; additional promtool test cases; no changes to existing alerts.

- [x] **Step 1: Add the rule to `rustfs-ha-alerts.yaml`**

Append to the existing `rustfs-ha` group, after `RustfsHACapacity` and before
`RustfsHAMetricsMissing`:

```yaml
        - alert: RustfsReplicationBacklog
          expr: >-
            max by (namespace) (
              rustfs_replication_average_queued_count{namespace="rustfs"}
            ) > 0
          for: 30m
          labels:
            severity: warning
          annotations:
            summary: HA rustfs has a persisting replication backlog
            description: >-
              Replicated buckets on HA rustfs have had queued replication work
              for over 30 minutes. sleep-recordings and sleep-private replicate
              to vmubthh01; check the target's health and reachability, the
              s3-replication-target credential and the rustfs pod logs.
```

- [x] **Step 2: Add the promtool test series and cases**

In `.ci/test/prom-rules/rustfs-alerts.test.yaml`:

- In the `both healthy, nothing fires` test's `input_series`, add:
  ```yaml
      - series: 'rustfs_replication_average_queued_count{namespace="rustfs",exported_instance="10.0.0.1"}'
        values: '0+0x180'
  ```
  and in its `alert_rule_test` list add
  `- {eval_time: 3h, alertname: RustfsReplicationBacklog, exp_alerts: []}`.
- Add a new top-level test case:
  ```yaml
  - name: HA replication backlog fires once across nodes
    interval: 1m
    input_series:
      - series: 'rustfs_replication_average_queued_count{namespace="rustfs",rustfs_node="10.0.0.1"}'
        values: '4+0x120'
      - series: 'rustfs_replication_average_queued_count{namespace="rustfs",rustfs_node="10.0.0.2"}'
        values: '4+0x120'
      - series: 'rustfs_replication_average_queued_count{namespace="woodpecker",exported_job="rustfs-ci-cache"}'
        values: '4+0x120'
    alert_rule_test:
      - eval_time: 35m
        alertname: RustfsReplicationBacklog
        exp_alerts:
          - exp_labels: {severity: warning, namespace: rustfs}
            exp_annotations:
              summary: HA rustfs has a persisting replication backlog
              description: "Replicated buckets on HA rustfs have had queued replication work for over 30 minutes. sleep-recordings and sleep-private replicate to vmubthh01; check the target's health and reachability, the s3-replication-target credential and the rustfs pod logs."
  ```
  Expected: the one alert fires after the 30-minute `for` at `35m`; the two
  `rustfs_node` series collapse under `max by (namespace)` to one alert; the
  woodpecker namespace copy is excluded by the selector.

- [x] **Step 3: Run promtool validation and tests**

```bash
sh .ci/validate-prom-rules.sh
```

Expected: `All N PrometheusRules pass promtool check rules.` and
`All rule unit tests passed.` (exit 0). The new test must appear; a failure
means fix the expression/annotations, not the test.

- [x] **Step 4: Commit Task 3**

```bash
git add rustfs-ha-alerts.yaml .ci/test/prom-rules/rustfs-alerts.test.yaml
git diff --cached --check
git commit -m "feat(monitoring): alert on RustFS replication backlog"
```

---

### Task 4: Update the root and chart documentation

**Files:**
- Modify: `README.md`
- Modify: `rustfs-config/README.md`

**Interfaces:**
- Consumes: Task 1/2/3 names (`buckets`, `replicate`, `targetLifecycle`, `buckets.json`, `tofu/buckets.tf`, `tofu-vmubthh01/replicated-buckets.tf`, `rustfs/s3-replication-target`, `RustfsReplicationBacklog`).
- Produces: reader-facing documentation matching the implemented chart and alert names; no runtime resources.

- [x] **Step 1: Update `README.md` HA rustfs backup statement**

Replace the bullet at `README.md` "HA rustfs (S3)":

```markdown
- **Not backed up.** NAS snapshots and replication skip the zvols. A consumer that needs a backup copies its bucket elsewhere.
```

with:

```markdown
- **Backups.** NAS snapshots and replication still skip the zvols. The
  `rustfs-config/values.yaml` `buckets` map is the single declaration of every
  cluster bucket; `sleep-recordings` and `sleep-private` set `replicate: true`
  and RustFS bucket replication copies their versions to the same-named
  buckets on `vmubthh01` (`hh`), including objects that existed before the
  rule, without propagating deletes. Source versioned buckets keep 7 days of
  noncurrent versions; `hh` expires `sleep-recordings/snapshots/` after 30
  days. `sleep-results` is deliberately not versioned or replicated; see
  `rustfs-config/README.md`.
```

- [x] **Step 2: Document the `buckets` map and generated resources in `rustfs-config/README.md`**

Add a section after the intro/table and before "The consumer list (`values.yaml`)"
covering:

- `buckets` is the single declaration of every in-cluster RustFS bucket; key
  is bucket name; optional `replicate` (default false) and `targetLifecycle`
  (`[{prefix, expirationDays, noncurrentDays}]` applied to the target only).
- `replicate: true` generates: source versioning; source lifecycle abort rule
  plus 7-day noncurrent-version expiration and expired-delete-marker cleanup;
  `minio_s3_bucket_replication` whole-bucket rule with
  `existing_object_replication = true`, delete/delete-marker replication false,
  `resync_version = 1`, target `vmubthh01.s.nickv.me` HTTPS path-style; target
  bucket/versioning/lifecycle; one generated `replication-target` user/policy
  scoped to `minio_s3_bucket.replicated`; Secret `rustfs/s3-replication-target`
  consumed by the cluster reconciler; cold-start retry ordering.
- `sleep-recordings`: `replicate: true`, `targetLifecycle` `snapshots/` 30
  days + noncurrent 1 day; `sleep-private`: `replicate: true`, no target
  expiry; `sleep-results`: `{}` no versioning/replication.
- `buckets.json` is rendered into both ConfigMaps alongside `tofu/buckets.tf`
  and `tofu-vmubthh01/replicated-buckets.tf`; `sleep-analyzer.tf` now owns only
  sleep users/policies/`s3-sleep-*` Secrets and references
  `minio_s3_bucket.managed[...]`.
- Update all stale in-cluster bucket resource addresses in this file:
  - `minio_s3_bucket.sleep["<bucket>"]` → `minio_s3_bucket.managed["<bucket>"]`
  - `minio_s3_bucket_lifecycle.sleep[...]` → `minio_s3_bucket_lifecycle.managed[...]`
  - remove text saying in-cluster buckets are all hand-written in
    `sleep-analyzer.tf`; describe `buckets` as their source of truth.
- Update the off-site section: `tofu-vmubthh01/replicated-buckets.tf` is
  generated from the same `buckets.json`; `consumers` remains the single list
  for `hh`-only VolSync/CNPG buckets; adding a future replicated bucket is one
  `buckets` entry with `replicate: true` (no new user/Secret).
- Keep the existing validation and local commands accurate; mention
  `buckets.json` extraction in the rendered-ConfigMap recipe.

After editing, run:

```bash
rg -n 'minio_s3_bucket\.sleep|minio_s3_bucket_lifecycle\.sleep' rustfs-config/README.md
```

Expected: no matches (exit 1 from `rg`, no stale addresses). Keep all existing
consumer/RBAC/rotation content that still applies.

- [x] **Step 3: Commit Task 4**

```bash
git add README.md rustfs-config/README.md
git diff --cached --check
git commit -m "docs(rustfs): document chart-driven bucket replication"
```

---

### Task 5: Full pre-merge validation, rollout and replication verification

**Files:**
- None expected; fix in-place and amend/add commits only if a check fails.

**Interfaces:**
- Consumes: all Task 1-4 commits, both reconcilers, `hh` RustFS, cluster RustFS, Prometheus `prom-kp`, existing Secrets `rustfs/rustfs-root`, `rustfs/rustfs-vmubthh01-root`, `sleep-analyzer/s3-sleep-worker`, `sleep-analyzer/s3-sleep-model`, `rustfs/s3-replication-target`.
- Produces: evidence that the change is valid, reconciled without bucket recreation, and replicating existing and new writes without propagating deletes.

- [x] **Step 1: Run the complete local validation suite**

```bash
git status --short
sh .ci/validate.sh
sh .ci/validate-helm.sh
sh .ci/validate-pluto.sh
PROM_OBJECTS_OUT=/tmp/rustfs-prom-objects.json sh .ci/validate-prom-selectors.sh
PROM_OBJECTS=/tmp/rustfs-prom-objects.json sh .ci/validate-prom-rules.sh
```

Run the Common validation recipe above as the final static check.

Expected: every command exits 0; `All manifests valid.`, all Helm
applications rendered (record the known immich abort if it occurs locally and
rely on CI), `All ... PrometheusRules pass promtool check rules.`, and
`All rule unit tests passed.`; both OpenTofu directories validate and
format-check; `git status --short` contains no unexpected files.

- [x] **Step 2: Watch the ArgoCD reconcilers after merge**

After the implementation PR is merged to `main`:

```bash
kubectl config current-context   # expect kubernetes-admin@kubernetes
kubectl -n argocd get application rustfs-config -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n rustfs get jobs --sort-by=.metadata.creationTimestamp | tail -8
kubectl -n rustfs logs job/rustfs-vmubthh01-config-reconcile --tail=-1
kubectl -n rustfs logs job/rustfs-config-reconcile --tail=-1
```

Expected:
- Application reaches `Synced Healthy`; both Sync-hook Jobs Complete (or the
  in-cluster Job has retried and its CronJob/manual retry completed after the
  `hh` Job wrote `s3-replication-target`). If the in-cluster Job failed first
  with the missing Secret and is still retrying, wait for its backoff or let
  the next:`17`/`:37` CronJob run; do not change the manifests to reorder.
- `hh` log shows creation of `minio_s3_bucket.replicated` for
  `sleep-recordings` and `sleep-private`, their versioning/lifecycle,
  `minio_iam_user.replication_target`, policy/attachment and
  `kubernetes_secret_v1.replication_target`; no changes to existing
  `consumers`.
- cluster log shows `moved` state messages (or import/move addresses) for the
  six `sleep` bucket/lifecycle resources, creation of `versioning` and
  `minio_s3_bucket_replication` for the two replicated buckets; **no destroy or
  replace of any bucket**. Search for `must be replaced`/`Destroy complete` on
  bucket resources; stop and roll back if any bucket is slated to be destroyed
  or replaced.
- Neither log contains a printed secret value.

- [x] **Step 3: Verify live S3 state for the buckets and target user**

On the controller (`kubectl`, `aws`, `jq`), build a temporary mode-0600 AWS
credentials file from the Secrets without printing any value. It holds five
profiles: `[src-root]` from `rustfs/rustfs-root` (`RUSTFS_ACCESS_KEY`,
`RUSTFS_SECRET_KEY`), `[target-root]` from `rustfs/rustfs-vmubthh01-root`
(`RUSTFS_ACCESS_KEY`/`RUSTFS_SECRET_KEY`, synced by ExternalSecret),
`[worker]` from `sleep-analyzer/s3-sleep-worker`, `[model]` from
`sleep-analyzer/s3-sleep-model`, and `[target]` from
`rustfs/s3-replication-target` (each `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`;
`target-root` is only for probe cleanup in Step 4). Use a trap and print only
counts, statuses, and booleans:

```bash
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT; umask 077
add_profile() {
  ns=$1 secret=$2 profile=$3 ak_key=$4 sk_key=$5
  body=$(kubectl -n "$ns" get secret "$secret" -o json)
  ak=$(printf '%s' "$body" | jq -r --arg k "$ak_key" '.data[$k] | @base64d')
  sk=$(printf '%s' "$body" | jq -r --arg k "$sk_key" '.data[$k] | @base64d')
  printf '[%s]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "$profile" "$ak" "$sk" >> "$TMP/credentials"
}
add_profile rustfs rustfs-root src-root RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY
add_profile rustfs rustfs-vmubthh01-root target-root RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY
add_profile sleep-analyzer s3-sleep-worker worker AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
add_profile sleep-analyzer s3-sleep-model model AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
add_profile rustfs s3-replication-target target AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
chmod 600 "$TMP/credentials"
```

Then run read-only checks:

```bash
export AWS_SHARED_CREDENTIALS_FILE="$TMP/credentials" AWS_EC2_METADATA_DISABLED=true AWS_DEFAULT_REGION=us-east-1
# Versioning: Enabled on both replicated source buckets and both targets; absent on sleep-results.
for p in src-root; do for b in sleep-recordings sleep-private; do printf '%s ' "$b"; aws --profile "$p" --endpoint-url https://s3.k8s.somemissing.info s3api get-bucket-versioning --bucket "$b" --query Status --output text; done; done
for b in sleep-recordings sleep-private; do printf 'target %s ' "$b"; aws --profile target --endpoint-url https://vmubthh01.s.nickv.me s3api get-bucket-versioning --bucket "$b" --query Status --output text; done
aws --profile src-root --endpoint-url https://s3.k8s.somemissing.info s3api get-bucket-versioning --bucket sleep-results --query Status --output text  # expect None
# Current object counts/sizes: source worker/model vs target.
for spec in "worker sleep-recordings" "model sleep-private"; do set -- $spec; echo "source $2:"; aws --profile "$1" --endpoint-url https://s3.k8s.somemissing.info s3api list-objects-v2 --bucket "$2" --query '[length(Contents), sum(Contents[].Size)]' --output text; echo "target $2:"; aws --profile target --endpoint-url https://vmubthh01.s.nickv.me s3api list-objects-v2 --bucket "$2" --query '[length(Contents), sum(Contents[].Size)]' --output text; done
```

Expected: `Enabled` for both source buckets and both target buckets; `None`
(exit 0 or documented missing) for `sleep-results` (no versioning); after the
initial backfill `sleep-recordings` is `150` current objects / `3075573529`
bytes on both sides and `sleep-private` is `2` / `9020190` bytes on both sides
(target may briefly lag while the queue drains).

- [x] **Step 4: Verify no-delete-propagation and replication health**

Continue in the same shell/session with `$TMP/credentials` and the root
profiles. Use a throwaway zero-byte object under `sleep-private/models/` and
remove all source/target versions afterward; never echo object contents or
credentials:

```bash
export AWS_SHARED_CREDENTIALS_FILE="$TMP/credentials" AWS_EC2_METADATA_DISABLED=true AWS_DEFAULT_REGION=us-east-1
KEY="models/replication-probe-$(date -u +%Y%m%dT%H%M%SZ)"
printf '' | aws --profile model --endpoint-url https://s3.k8s.somemissing.info s3api put-object --bucket sleep-private --key "$KEY" --body /dev/stdin >/dev/null
# Wait up to 5 minutes for the async copy on hh.
for i in $(seq 1 60); do
  aws --profile target --endpoint-url https://vmubthh01.s.nickv.me s3api head-object --bucket sleep-private --key "$KEY" --query ContentLength --output text >/dev/null 2>&1 && break
  sleep 5
done
aws --profile target --endpoint-url https://vmubthh01.s.nickv.me s3api head-object --bucket sleep-private --key "$KEY" --query ContentLength --output text
# Source delete creates a delete marker; target-root is used only for cleanup.
aws --profile src-root --endpoint-url https://s3.k8s.somemissing.info s3api delete-object --bucket sleep-private --key "$KEY" >/dev/null
aws --profile target --endpoint-url https://vmubthh01.s.nickv.me s3api head-object --bucket sleep-private --key "$KEY" --query ContentLength --output text
# Cleanup every version/delete marker under KEY on both sides with root profiles.
for side in "src-root https://s3.k8s.somemissing.info" "target-root https://vmubthh01.s.nickv.me"; do
  set -- $side
  for kind in Versions DeleteMarkers; do
    for v in $(aws --profile "$1" --endpoint-url "$2" s3api list-object-versions --bucket sleep-private --prefix "$KEY" --query "$kind[].VersionId" --output text); do
      aws --profile "$1" --endpoint-url "$2" s3api delete-object --bucket sleep-private --key "$KEY" --version-id "$v" >/dev/null
    done
  done
done
```

Expected: the `head-object` matching the first wait returns `0`; after the
source delete, `head-object` on `hh` still returns `0`; the cleanup loop
removes source versions/delete markers and the target version. If
`rustfs/rustfs-vmubthh01-root` is unexpectedly absent, stop after verifying
the copy and record the leftover zero-byte probe; do not print any key.

Then check queue metrics in Prometheus after backfill; expect 0. Use a subshell
so the outer `$TMP` trap is preserved:

```bash
( kubectl -n monitoring port-forward svc/prom-kp-prometheus 19095:9090 >/tmp/rustfs-pf.log 2>&1 &
  pf=$!; trap 'kill "$pf" 2>/dev/null || true; rm -f /tmp/rustfs-pf.log' EXIT
  sleep 1
  curl -fsSG http://127.0.0.1:19095/api/v1/query \
    --data-urlencode 'query=max by (namespace) (rustfs_replication_average_queued_count{namespace="rustfs"})' |
    jq -r '.data.result[]? | [.metric.namespace,.value[1]] | @tsv'
)
```

Expected: the probe appears on `hh`; the source delete does not remove the
`hh` copy; the queue gauge is `rustfs 0` after backfill; the
`RustfsReplicationBacklog` alert expression evaluates true on the test data
(covered by promtool) and does not fire for healthy zero.

- [x] **Step 5: Record the verification outcome**

Do not create a follow-up commit for verification-only evidence. If a check
fails, fix in the owning task's files, rerun the relevant task validation, and
add a fix commit with the issue-specific subject; do not paper over a failed
live check. Report the final branch name, commit list, and observed counts/status
to the human partner.

---

## Execution Handoff

Plan complete and saved to `docs/superpowers/plans/2026-12-24-sleep-store-backup.md`.
Implementers must read the spec and this plan before Task 1; all live/Sync-hook
checks happen only after the implementation PR merges to `main`.
