# Bucket replication from the shared `rustfs-config` chart — Design

Status: implemented (2026-12-23). Merged in PR #1965 (`07b282a`); provider pinned in PR #1974 (`abcb135`) to `aminueza/minio ~> 3.38.6` because 3.39+ (madmin-go v4) sends an `insecureTLS` field RustFS 1.1.0 rejects (rustfs/rustfs#10932). The target policy also grants `s3:ListBucketVersions` and `s3:DeleteObjectVersion`. Live reconcilers verified 2026-12-25.

## Intent and Why

The in-cluster HA RustFS has no backup: its four erasure-coded zvols are
deliberately excluded from NAS snapshots and replication, and the only copy of
the sleep buckets is on the cluster. The off-site RustFS on `vmubthh01` (`hh`)
has ~6.0 TiB free and already holds the cluster's VolSync and CloudNativePG
backups.

This design adds a single bucket definition list to the shared `rustfs-config`
Helm chart. An entry with `replicate: true` makes the chart set up everything
on both sides: the source bucket, versioning, source lifecycle cleanup,
replication rule, target bucket, target versioning, target lifecycle, a
dedicated replication target user/policy and the Secret that carries its
credentials. `sleep-recordings` and `sleep-private` are marked
`replicate: true`; `sleep-results` is declared without the flag and stays
unversioned and unreplicated.

## Goals, Non-Goals, and Anti-Goals

**Goals**

- One place defines every bucket on the in-cluster RustFS: a `buckets` map in
  `rustfs-config/values.yaml`. Each entry carries an optional `replicate: true`
  flag.
- The existing shared Helm chart renders the bucket list into both OpenTofu
  configs (`tofu/` and `tofu-vmubthh01/`); no duplicated bucket names or
  hand-written target configuration in Terraform.
- `replicate: true` automatically creates and configures:
  - source bucket versioning (`Enabled`) and source lifecycle cleanup;
  - one RustFS bucket replication rule per source bucket, including existing
    objects, without delete or delete-marker propagation;
  - the matching target bucket on `hh` with versioning (`Enabled`) and optional
    target lifecycle rules;
  - one generated replication-target user and policy scoped to all replicated
    target buckets;
  - Secret `rustfs/s3-replication-target`; the in-cluster config reads it to
    configure the source rules.
- Keep `sleep-results` excluded from versioning/replication, and keep existing
  sleep clients' per-prefix IAM policies and Secrets (`tofu/sleep-analyzer.tf`)
  working.
- Migrate existing bucket/lifecycle state addresses with `moved` blocks so the
  first apply updates in place and never recreates or deletes buckets.

**Non-Goals**

- Replicating `sleep-results`.
- Rewriting the `hh`-only VolSync/CNPG consumers (`values.yaml` `consumers`) or
  the in-cluster `local.consumers` map into the new `buckets` map.
- Restic-style point-in-time snapshots, restore automation, or site replication.
- Changing the sleep applications or the capture box.

**Anti-Goals**

- Propagating deletes or delete markers (`delete_replication = false`,
  `delete_marker_replication = false`).
- Root credentials in the replication rule, in git, or in a running pod's
  environment.
- Snapshotting the four EC zvols independently.
- Site replication (it synchronizes IAM and deletes and is not a backup).

## Current State and Constraints

Verified live on 2026-12-24:

- **Cluster RustFS** (`https://s3.k8s.somemissing.info`, RustFS `1.1.0`) has
  exactly three buckets, currently all in `rustfs-config/tofu/sleep-analyzer.tf`:
  - `sleep-recordings`: 150 objects, 3,075,573,529 B (~2.9 GiB). `raw/` = 87
    `.txt.zst` objects, 2,887.2 MiB (53 are 13-byte empty/placeholder
    recordings); `snapshots/` = 1 object, 45.9 MiB; `manifests/` = 62 JSON
    objects, 31,387 B.
  - `sleep-private`: 2 objects, 9,020,190 B; contains
    `models/tf_validated_sleep_stage_classifier.tflite` (9,020,190 B).
  - `sleep-results`: 3,093 objects, 24,244,989,809 B (~22.6 GiB).
- `rustfs-config` is one local Helm chart with two OpenTofu configs:
  - `tofu/` (cluster, `aminueza/minio` 3.49.0) reconciled by
    `rustfs-config-reconciler` (Sync Job + CronJob `17 */6 * * *`);
  - `tofu-vmubthh01/` (off-site, same provider) reconciled by
    `rustfs-vmubthh01-config-reconciler` (Sync Job + CronJob `37 */6 * * *`).
  - `templates/tofu-configmaps.yaml` renders `.tf` files and a generated JSON
    file (`volsync-consumers.json`) into the two ConfigMaps; a checksum of
    that template pins the reconcile pods so any change rolls both Jobs.
  - `values.yaml`'s `consumers` map is a single list for the **`hh`-only**
    VolSync/CNPG buckets (currently 22 entries, including `cnpg-weknora`).
    In-cluster buckets are split between `tofu/sleep-analyzer.tf` (sleep
    buckets/users/lifecycle) and `tofu/consumers.tf` (empty map).
- **`hh`** (`https://vmubthh01.s.nickv.me`, RustFS `latest` via Podman
  auto-update) has 6,515,926,286,336 B free; its buckets/users are managed by
  `tofu-vmubthh01/` (`consumers.tf` and a retired `buckets.tf` with
  `local.buckets = []`). No `sleep-*` bucket exists on `hh` today.
- **RBAC:** `rustfs-config/templates/rbac.yaml` gives both reconciler
  ServiceAccounts `get/list/watch/create/update/patch/delete` on Secrets in
  namespace `rustfs` (state Secrets plus root secrets). It does not grant
  access to other namespaces; none is needed if the replication target Secret
  lives in namespace `rustfs`.
- The cluster RustFS zvols (`data-rustfs-0..3`) carry
  `homelab:sanoid-skip=true` and `syncoid:sync=false`; ZFS snapshots and
  syncoid skip them.
- **RustFS bucket replication** (1.1.0) is asynchronous and object-version
  based; both source and target buckets must have versioning enabled. It
  supports `ExistingObjectReplication` (including pre-versioning `null`
  versions, fixed in 1.1.0) and disables delete replication independently of
  overwrite replication.
- **Provider:** `aminueza/minio` 3.49.0 has `minio_s3_bucket_versioning` and
  `minio_s3_bucket_replication`. The replication resource creates a remote
  target via the MinIO admin API and then writes the bucket replication
  configuration; RustFS serves `/minio/admin` as an alias of `/rustfs/admin`
  and implements `SetRemoteTarget`/`ListRemoteTarget`/`RemoveRemoteTarget`
  (only per-object replication diff is listed as missing in RustFS's
  compatibility notes). The resource accepts one rule per destination endpoint
  per bucket, with `existing_object_replication`, `delete_replication`,
  `delete_marker_replication`, `resync_version`, and target
  host/secure/path_style/region/credentials.
- **Versioning side effect:** `sleep-recordings/snapshots/` objects are deleted
  by the capture box after the completed raw file is verified. With versioning
  on, a delete creates a delete marker and leaves the noncurrent snapshot
  version on the cluster until a lifecycle rule removes it. Delete markers are
  not replicated, so the target keeps the snapshot object until target
  lifecycle removes it. Normal clients use `ListObjectsV2`/GET/PUT and see the
  same behaviour; version listing shows delete markers and old versions.
- `hh` is a single VPS with no host snapshots (per `vmubthh01.md`); replication
  to it is one off-site copy.

## Approaches Considered

1. **Chart-owned `buckets` list with `replicate: true` (Selected)**
   - `values.yaml` holds the bucket map; the chart renders `buckets.json` into
     both ConfigMaps; new `tofu/buckets.tf` and
     `tofu-vmubthh01/replicated-buckets.tf` consume it. A flag turns on
     versioning, lifecycle, replication, target bucket/user/Secret.
   - *Trade-offs:* moves the existing sleep bucket/lifecycle resources to new
     Terraform addresses (requires `moved` blocks) and adds a small amount of
     chart templating/validation; in exchange every bucket is declared once and
     replication is declarative and reusable for future buckets.
2. **Dedicated `tofu-vmubthh01/sleep-backup.tf` plus sleep-specific source code**
   - Would work but duplicates bucket names between `tofu/sleep-analyzer.tf`
     and a new `hh` file, and only the sleep pair gets replication.
   - Rejected per the single-place requirement.
3. **Imperative `rc` replication configuration**
   - RustFS's documented CLI path; supports multiple prefix rules per target.
   - *Trade-offs:* state lives outside GitOps/OpenTofu and needs its own
     credential handling. Held only as a fallback if the provider cannot drive
     RustFS's admin API; the bucket list remains the source of truth either way.
4. **Hourly `rclone copy` CronJob / restic / EC zvol snapshots**
   - rclone is a scheduled client copy, not bucket replication; restic adds
     unnecessary dedupe/encryption machinery; EC zvol snapshots are not
     consistent across the four drives. Rejected.

## Design

### Single bucket definition (`rustfs-config/values.yaml`)

Add a `buckets` map alongside `consumers`. The key is the bucket name; every
bucket on the in-cluster RustFS is declared here, including those that are not
replicated:

```yaml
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

- `replicate` defaults to `false`. A false/omitted entry creates only the
  source bucket and the standard abort-incomplete-multipart lifecycle (today's
  behaviour for `sleep-results`): no versioning, no replication, no `hh`
  resources.
- `replicate: true` implies all of the following without extra fields:
  - source `minio_s3_bucket_versioning` `Enabled`;
  - source lifecycle adds `noncurrent_version_expiration` (7 days, not
    configurable unless needed) and expired-delete-marker cleanup;
  - one `minio_s3_bucket_replication` rule to `hh` for the whole bucket, with
    `existing_object_replication = true`, `delete_replication = false`,
    `delete_marker_replication = false`, and initial `resync_version = 1`;
  - a same-named versioned target bucket on `hh`, with abort-incomplete-multipart
    lifecycle;
  - the bucket is included in the generated replication-target user's policy;
  - the target Secret exists before source rules reference it.
- `targetLifecycle` is optional and only valid when `replicate: true`; each
  rule has a prefix, `expirationDays` (and optional `noncurrentDays`); it
  renders lifecycle rules on the target bucket only. For `sleep-recordings`,
  snapshots are expired on `hh` after 30 days and their noncurrent versions /
  delete markers cleaned up the next day. `sleep-private` has no target expiry,
  so old model versions remain as backup history.
- The existing `consumers` map remains the single list for `hh`-only
  VolSync/CNPG buckets (keys are consumer/bucket names). `buckets` keys must not
  collide with a `consumers` key on `hh`; validation/plan checks this.

### Chart rendering (`rustfs-config/templates/tofu-configmaps.yaml`)

- Render `buckets.json` (`{{ .Values.buckets | toJson | indent 4 }}`) into both
  ConfigMaps:
  - `rustfs-config-tofu-config` (in-cluster) alongside `main.tf`,
    `consumers.tf`, `sleep-analyzer.tf`, `buckets.tf`, lock file;
  - `rustfs-vmubthh01-config-tofu-config` (off-site) alongside the existing
    files plus `replicated-buckets.tf` and `buckets.json`.
- The existing checksum annotation on `reconcile.yaml` pod specs changes when
  any `.tf`, `values.yaml`, or generated JSON changes, so both Jobs/CronJobs
  roll and re-render automatically.
- Keep `volsync-consumers.json` unchanged in the `hh` ConfigMap.

### In-cluster Terraform (`rustfs-config/tofu/buckets.tf`, new)

Reads `buckets.json`:

```hcl
locals {
  defined_buckets    = jsondecode(file("${path.module}/buckets.json"))
  replicated_buckets = { for k, v in local.defined_buckets : k => v if try(v.replicate, false) }
}
```

- `minio_s3_bucket.managed` for every entry (`force_destroy = false`).
- `moved` blocks move the three existing buckets from
  `minio_s3_bucket.sleep["<name>"]` to `minio_s3_bucket.managed["<name>"]`.
- `minio_s3_bucket_lifecycle.managed` for every entry:
  - base rule `abort-unfinished-uploads` (`abort_incomplete_multipart_upload`
    `days_after_initiation = 1`) as today;
  - for `replicate: true` entries, an additional rule with
    `noncurrent_version_expiration { noncurrent_days = 7 }` and
    `expiration { expired_object_delete_marker = true }`.
  - `moved` blocks move `minio_s3_bucket_lifecycle.sleep["<name>"]` to
    `minio_s3_bucket_lifecycle.managed["<name>"]` for all three existing
    buckets; the two replicated buckets are updated in place with the new
    cleanup rule.
- `minio_s3_bucket_versioning.managed` for `replicate: true` entries only
  (`status = "Enabled"`).
- `data "kubernetes_secret_v1" "replication_target"` reads
  `rustfs/s3-replication-target` (created by the off-site config; guarded with
  `count` so an empty replicated set does not require it). Fields
  `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` feed the replication target.
- `minio_s3_bucket_replication.managed` for `replicate: true` entries:
  - `bucket = minio_s3_bucket.managed[each.key].bucket`
  - `resync_version = 1`
  - one `rule`: `enabled = true`, `priority = 1`,
    `existing_object_replication = true`, `delete_replication = false`,
    `delete_marker_replication = false`
  - `target`: `bucket = each.key` (same target bucket name),
    `host = "vmubthh01.s.nickv.me"`, `secure = true`,
    `path_style = "on"`, `region = "us-east-1"`,
    `health_check_period = "60s"`, target credentials from the data source.
  - `depends_on = [minio_s3_bucket_versioning.managed]` (target versioning is
    guaranteed by the Secret's dependency in the off-site config).
- `tofu/sleep-analyzer.tf` keeps its sleep users, per-prefix policies and
  `s3-sleep-*` Secrets; remove its `minio_s3_bucket.sleep` and
  `minio_s3_bucket_lifecycle.sleep` resources, point the policy ARNs at
  `minio_s3_bucket.managed["sleep-recordings"]` etc., and keep the existing
  `s3-sleep-*` Secrets untouched. No new source IAM user is created:
  replication reads source objects as the RustFS server itself and uses the
  existing root-key admin provider only to configure the rule.
- `tofu/consumers.tf` and `tofu/main.tf` are unchanged.

No changes are needed to the in-cluster reconciler RBAC: its ServiceAccount
already has read/write on Secrets in namespace `rustfs` via
`templates/rbac.yaml`.

### Off-site Terraform (`rustfs-config/tofu-vmubthh01/replicated-buckets.tf`, new)

Reads the same `buckets.json` and filters `replicate: true`. Its resources are
keyed by the same bucket map; if the replicated set is empty, none are created.

- `minio_s3_bucket.replicated`: one target bucket per replicated entry, same
  name, `force_destroy = false`.
- `minio_s3_bucket_versioning.replicated`: `Enabled` per target bucket.
- `minio_s3_bucket_lifecycle.replicated`: abort-incomplete-multipart base rule
  per bucket plus each entry's `targetLifecycle` rules (e.g.
  `sleep-recordings` expires `snapshots/` after 30 days and cleans noncurrent
  versions and delete markers thereafter; no rule for `sleep-private`).
- One replication target identity for the whole replicated set:
  - `random_password.replication_target` (40 characters, no specials) and
    `minio_iam_user.replication_target` named `replication-target`;
  - `minio_iam_policy.replication_target` / attachment scoped only to
    `minio_s3_bucket.replicated[*].bucket`:
    - bucket-level: `s3:ListBucket`, `s3:ListBucketMultipartUploads`,
      `s3:GetBucketLocation`, `s3:GetBucketVersioning`,
      `s3:GetBucketObjectLockConfiguration`,
      `s3:GetEncryptionConfiguration`, `s3:GetReplicationConfiguration`;
    - object-level on each replicated bucket `/*`: `s3:GetObject`,
      `s3:GetObjectVersion`, `s3:GetObjectVersionTagging`, `s3:PutObject`,
      `s3:ReplicateObject`, `s3:ReplicateDelete`, `s3:ReplicateTags`,
      `s3:AbortMultipartUpload`, `s3:ListMultipartUploadParts`,
      `s3:DeleteObject`, `s3:PutObjectRetention`, `s3:PutObjectLegalHold`,
      `s3:PutBucketObjectLockConfiguration`.
    - The delete actions are required by RustFS target validation even though
      the source rule has delete propagation disabled; the user is not root
      and can only touch the replicated buckets.
  - `kubernetes_secret_v1.replication_target` in namespace `rustfs`, name
    `s3-replication-target`, label
    `app.kubernetes.io/managed-by: rustfs-config`:
    `AWS_ACCESS_KEY_ID = replication-target`,
    `AWS_SECRET_ACCESS_KEY = <generated>`,
    `AWS_ENDPOINT_URL = https://vmubthh01.s.nickv.me`,
    `AWS_REGION = us-east-1`.
    It `depends_on` the `minio_s3_bucket_versioning.replicated` resources and
    the policy attachment, so the Secret only appears once the target buckets
    are versioned and the user can write them.
- Existing `tofu-vmubthh01/consumers.tf`, `buckets.tf`, and `main.tf` stay as
  they are. Replicated bucket names (`sleep-recordings`, `sleep-private`) do
  not collide with the current `consumers` keys; a plan-time check catches a
  future collision before apply.
- Both reconcilers share the namespace `rustfs` Role, so the off-site
  reconciler can write `s3-replication-target` and the in-cluster reconciler
  can read it without new RBAC manifests.

### Ordering and cold start

- On a cold start the off-site reconcile Job must create the target buckets,
  versioning, user and `s3-replication-target` before the in-cluster reconcile
  Job reads that Secret. Both are Argo sync-hook Jobs in the same chart and run
  concurrently; if the in-cluster Job runs first it fails on the missing Secret
  and retries via its existing `backoffLimit: 8` (~25 min). The staggered
  CronJobs (`:17` and `:37`, every 6 h) converge if a sync misses. When seeding
  by hand, run the `rustfs-vmubthh01-config-reconcile` Job first, then
  `rustfs-config-reconcile`.
- On first apply, existing cluster objects become `null` versions when
  versioning is enabled. `existing_object_replication = true` together with
  `resync_version = 1` copies them to `hh`; verify the initial backfill.

### Runtime behaviour

- Every cluster RustFS pod replicates outbound to
  `vmubthh01.s.nickv.me:443` (TLS; `hh` nginx serves a public certificate;
  path-style matches `hh`'s endpoint). Egress is open in the repository; no
  NetworkPolicy covers namespace `rustfs`.
- First copy is one-time: ~3.07 GiB for `sleep-recordings` and ~9 MB for
  `sleep-private`, including the 53 empty raw objects and current snapshot.
  Afterwards each new object version replicates asynchronously: raw recordings
  at rotation (~tens to ~185 MB per file), tiny manifests, snapshots (~46 MiB
  while they exist), and the model when re-uploaded.
- **Deletes and overwrites:** delete replication is off, so a source
  `DeleteObject` (snapshot cleanup) creates a source delete marker and leaves
  the target copy as a current object until the target 30-day lifecycle
  removes it. Source noncurrent versions are removed after 7 days, so the
  cluster does not accumulate old snapshots. A re-uploaded model produces a
  new version on both sides; old model versions remain on `hh` as backup
  history, while the source drops its noncurrent copy after 7 days.
- Ordinary S3 clients see no change (`ListObjectsV2`, GET, PUT); only
  version-listing tools see delete markers and historical versions.

### Documentation updates

- Root `README.md` "HA rustfs (S3)": replace "Not backed up" with the actual
  state — NAS snapshots/replication still skip the zvols; `sleep-recordings` and
  `sleep-private` replicate to `hh`; `sleep-results` is deliberately not
  backed up.
- `rustfs-config/README.md`: document the new `buckets` map and `replicate`
  flag, the generated `buckets.json` in both ConfigMaps, the `hh` replication
  user/Secret and its dependency order, source/target lifecycle defaults, the
  `moved` state migrations, and how to add a future replicated bucket (one
  `values.yaml` entry with `replicate: true`).
- Note that snapshots are retained on `hh` for 30 days while source snapshots
  are transient.

### Monitoring

RustFS already emits replication telemetry through `rustfs-metrics` to
Prometheus (`rustfs_replication_average_queued_count`,
`rustfs_replication_recent_backlog_count`, `rustfs_replication_average_queued_bytes`,
labelled `namespace="rustfs"`, `rustfs_node`). Add one rule to
`rustfs-ha-alerts.yaml` in namespace `monitoring` (`release: prom`):

- `RustfsReplicationBacklog` — `severity: warning`, `for: 30m`:
  `max by (namespace) (rustfs_replication_average_queued_count{namespace="rustfs"}) > 0`
  (verify against `recent_backlog_count` during the pilot). Annotation:
  replication to `hh` has a persisted backlog; check `hh` health/reachability,
  the `s3-replication-target` credential and the rustfs pod logs.
  `RustfsHAMetricsMissing` already covers loss of all RustFS metrics.

No periodic external replication-status job is added; status is checked with
`minio_s3_bucket_replication_status` / the RustFS admin API/console and the
exported metrics.

### Restore

The `hh` buckets are ordinary versioned S3 buckets with the same key layout:

- Fetch a missing/replaced object with the `replication-target` credential (it
  has `GetObject`/`GetObjectVersion` on the replicated buckets) and write it
  with an appropriate cluster key (`sleep-capture` for recordings,
  `sleep-worker` for manifests, `sleep-model` for models) or the cluster root
  key; use the target version ID to recover an overwritten model.
- A whole-bucket restore recreates the cluster buckets via
  `rustfs-config/tofu/` (same `buckets` entries) and copies back from `hh`;
  raw/manifests and current models are present, snapshots only for 30 days.
- No long-lived restore key is stored outside OpenTofu state; the
  `replication-target` key has no write access to the cluster.

## Risks and Trade-offs

- **Versioning is a live semantic change.** Required by RustFS replication;
  `DeleteObject` becomes a delete marker and noncurrent versions consume source
  space until the 7-day lifecycle. Clients use `ListObjectsV2` and unaffected
  operations. Known RustFS lifecycle caveats (`#5951`: noncurrent expiration
  removes data but leaves the latest delete marker visible in version listing;
  `#8620`: expiration can continue after a rule is deleted) mean the lifecycle
  rule should be tested and not deleted casually.
- **Replication is a new RustFS feature in this homelab.** RustFS 1.1.0 is
  required on both ends for the existing-object/null-version fixes; `hh` runs
  `latest` with Podman auto-update, cluster chart/image is 1.1.0. If the
  `aminueza/minio` provider's admin-API calls do not line up with RustFS, fall
  back to configuring the same replication rules with `rc` (Approach 3) before
  declaring success.
- **State moves must be verified.** Adding `moved` blocks changes Terraform
  addresses for the three sleep buckets and their lifecycle resources. The
  first `tofu plan` must show in-place lifecycle updates/creation of versioning
  and replication only — no replacement, delete, or recreate of any bucket.
  Terraform OpenTofu 1.11+ is already used here.
- **Provider rule limitation.** One rule per target endpoint per bucket and no
  multi-prefix filter means `sleep-recordings/snapshots/` replicates with the
  whole bucket; target lifecycle bounds it (30 days). A future need to exclude
  snapshots needs `rc` rules or a separate bucket.
- **Target credentials in source metadata.** RustFS stores the replication
  target credentials in the source bucket's `bucket-targets.json` metadata
  (unencrypted on the source drives in 1.1.0; remote credential sealing is
  tracked upstream). The credential is a dedicated `hh` user scoped to the
  replicated buckets, not root; rotation goes through the two OpenTofu configs.
  Delete actions are present in its target policy because RustFS validation
  requires them, while rule propagation is disabled.
- **Async and single-copy off-site.** Replication lag under a `hh` outage is
  bounded by the replication queue, not guaranteed RPO; the backlog alert
  surfaces stalls. `hh` has no host snapshots, so this is a two-copy
  arrangement, not 3-2-1. Capacity: current copy ~3.1 GB, raw growth ~80–100
  MB/night, snapshots bounded at ~30 days.
- **Chart coupling.** Adding `buckets` to values and `buckets.json` to both
  ConfigMaps means any bucket change rolls both reconcile Jobs; that is the
  existing checksum behaviour. The `hh` reconciler still cannot apply until
  reachable, same as today.

## Verification

- Validate chart/manifests: `sh .ci/validate.sh`, `sh .ci/validate-helm.sh`;
  extract both rendered ConfigMaps per `rustfs-config/README.md` and run
  `tofu init -backend=false -lockfile=readonly`, `tofu validate`,
  `tofu fmt -check -recursive` for each directory.
- Render with `helm template` and confirm both ConfigMaps carry `buckets.json`
  with the three buckets (`sleep-recordings`/`sleep-private` with
  `"replicate": true`, `sleep-results` without) and that `volsync-consumers.json`
  is unchanged.
- First plan must show **no bucket replace/delete** from the `moved` blocks
  (three bucket + three lifecycle moves); only lifecycle updates, versioning
  and replication creation on the cluster, and target bucket/versioning/user/
  Secret creation on `hh`.
- Apply the off-site reconciler first (or let the retrying in-cluster Job
  converge); confirm `rustfs/s3-replication-target` exists with the four S3
  fields, `hh` has `sleep-recordings` and `sleep-private` versioned and
  `replication-target` policy scoped to them.
- Confirm source versioning, lifecycle rules (abort + 7-day noncurrent + delete
  marker cleanup) and replication rules on both buckets; `sleep-results` has
  no versioning/replication and still has only the abort lifecycle.
- Verify initial backfill and steady state:
  - `minio_s3_bucket_replication_status` / RustFS admin status reports the
    target healthy and queue drained;
  - compare object-version counts/sizes on both sides for
    `sleep-recordings` and `sleep-private` (initial expectation ~150 objects /
    3,075,573,529 B and 2 objects / 9,020,190 B, plus version accounting);
  - write a small throwaway object under a test prefix (or wait for the next
    snapshot/raw upload), confirm it appears on `hh` within the async window;
  - delete a test source object and confirm the source copy is hidden/deleted
    via `ListObjectsV2` while the `hh` copy remains (delete propagation off).
- Confirm the new alert expression evaluates with current metrics and
  `rustfs_replication_average_queued_count` returns to 0 after backfill.
