# rustfs-config

Declarative buckets, policies, users and consumer credentials for two rustfs
instances, managed in namespace `rustfs` by one ArgoCD Application
(`application.rustfs-config.yaml`). The directory is a local Helm chart
(`Chart.yaml`): Argo renders it with the release name and destination
namespace from the Application, and `.ci/validate-helm.sh` renders and
validates it the same way. Both OpenTofu configs use the
[`aminueza/minio`](https://registry.terraform.io/providers/aminueza/minio)
provider: rustfs serves MinIO's admin API.

The same two-instance shape as `homelab-pki/`. Each instance has its own OpenTofu config
directory (shipped as a ConfigMap at `/config` by
`templates/tofu-configmaps.yaml`), cache PVC, ServiceAccount,
Kubernetes-backend state Secret (which holds consumer secret keys),
Sync-hook Job, and staggered 6h CronJob running `ghcr.io/opentofu/opentofu`:

| Instance | Config | Endpoint | Root Secret | ServiceAccount | State Secret | CronJob |
|---|---|---|---|---|---|---|
| In-cluster HA (`application.rustfs.yaml`) | `tofu/` | `https://s3.k8s.somemissing.info` | `rustfs-root` | `rustfs-config-reconciler` | `tfstate-default-rustfs-config` | `17 */6 * * *` |
| Off-site HostHatch (`vmubthh01`) | `tofu-vmubthh01/` | `https://vmubthh01.s.nickv.me` | `rustfs-vmubthh01-root` (`ExternalSecret`, Bitwarden) | `rustfs-vmubthh01-config-reconciler` | `tfstate-default-rustfs-vmubthh01-config` | `37 */6 * * *` |

Each reconciler reads its root Secret as `MINIO_USER` and `MINIO_PASSWORD`.

The two `Job`/`CronJob` pairs in `templates/reconcile.yaml` share one pod
spec through a Helm helper (`rustfs-config.reconcile.podSpec`), pinned with a
checksum annotation of `templates/tofu-configmaps.yaml` so any config change
rolls the pods. A `tofu/.terraform.lock.hcl` or `.tf` change, a
`values.yaml` consumer change, or an image tag bump re-renders the Job and
Argo re-runs the hook.

## The consumer list (`values.yaml`)

For the vmubthh01 instance, `values.yaml`'s `consumers` map is the single
list of consumers. Each entry renders both:

- the OpenTofu consumer map: `templates/tofu-configmaps.yaml` embeds
  `.Values.consumers` as `volsync-consumers.json` in the
  `rustfs-vmubthh01-config-tofu-config` ConfigMap, and
  `tofu-vmubthh01/consumers.tf` reads it with
  `jsondecode(file("${path.module}/volsync-consumers.json"))`; and
- the shared VolSync credential plumbing for the consumer's namespace
  (`templates/volsync-creds.yaml`): the writer ClusterRole
  `volsync-vmubthh01-secret-writer` and reader ClusterRole `volsync-s3-reader`
  grow a `resourceNames` entry `s3-<key>`, and each unique consumer namespace
  gets a writer RoleBinding (`volsync-rustfs-secret-writer`, binding
  `ClusterRole/volsync-vmubthh01-secret-writer` to
  `ServiceAccount rustfs/rustfs-vmubthh01-config-reconciler`), a
  `ServiceAccount/volsync-s3-reader` with its RoleBinding, and a
  `SecretStore/volsync-s3-creds` scoped to that namespace. All namespaces
  render identically — there is no special case per namespace.
- an optional restic ExternalSecret
  (`templates/volsync-restic-externalsecrets.yaml`): when the entry sets
  `resticSource`, the chart renders
  `ExternalSecret/volsync-restic-<resticSource>` in the consumer's
  namespace, whose target Secret carries `RESTIC_REPOSITORY`
  (`s3:https://vmubthh01.s.nickv.me:/<key>`), `RESTIC_PASSWORD`,
  `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`. `resticSource` is
  optional: omit it for non-VolSync consumers, which render nothing extra.
  Point the app's VolSync `spec.restic.repository` at
  `volsync-restic-<resticSource>`.

The in-cluster instance (`tofu/consumers.tf`) does not read the chart's
consumer list; its `local.consumers` stays a hand-maintained map.

## Local validation

From the repository root:

```sh
sh .ci/validate.sh      # kubeconform over every manifest
sh .ci/validate-helm.sh # renders this chart the way Argo does, kubeconform + pluto
```

To validate the OpenTofu configs, render the chart and extract the ConfigMap
files into a scratch directory (the rendered ConfigMaps are the source of
truth; generated files are not checked in):

```sh
helm template rustfs-config rustfs-config --namespace rustfs > /tmp/rustfs-config.yaml
# extract both ConfigMaps' data keys into /tmp/tofu/ and /tmp/tofu-vmubthh01/
# (yq, or by hand), then from each extracted directory:
tofu init -backend=false -lockfile=readonly
tofu validate
tofu fmt -check -recursive
```

For quick checks of files that do not consume the generated JSON
(`tofu-vmubthh01/consumers.tf` needs `volsync-consumers.json` next to it),
running against the chart directory directly also works once
`volsync-consumers.json` is written there by hand — delete it afterwards.

## Adding a consumer (in-cluster instance)

1. In the consumer's manifests, bind the reconciler to its namespace, so it
   can write the credentials Secret there:

   ```yaml
   apiVersion: rbac.authorization.k8s.io/v1
   kind: RoleBinding
   metadata:
     name: rustfs-config-secret-writer
     namespace: <consumer namespace>
   subjects:
     - kind: ServiceAccount
       name: rustfs-config-reconciler
       namespace: rustfs
   roleRef:
     apiGroup: rbac.authorization.k8s.io
     kind: ClusterRole
     name: rustfs-config-secret-writer
   ```

2. Add an entry to `local.consumers` in `tofu/consumers.tf`:

   ```hcl
   immich = { namespace = "immich", access = "readwrite" } # or "readonly"
   ```

   The key becomes the bucket name and the rustfs user name (its access key).
3. Commit and push. After the sync, Secret `s3-<key>` in the consumer
   namespace holds `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
   `AWS_ENDPOINT_URL`, `AWS_REGION` and `BUCKET`.

If the namespace and its RoleBinding arrive after the Sync-hook Job's pod
has started, the pod fails writing the Secret and Kubernetes retries it. The
Job retries a failed pod up to 8 times, about 25 minutes with the default pod
back-off (10 s, 20 s, 40 s, and so on), so a consumer's namespace that syncs
late still gets its Secret with no manual step.

The policy allows the consumer's own bucket only, and not `CreateBucket`.
Clients that create the bucket before an upload (rclone by default) need that
turned off: `--s3-no-check-bucket` for rclone, `no_check_bucket = true` in its
config.

### A consumer with a shape of its own

`local.consumers` gives one user one bucket. A consumer whose users share
buckets or need rights per prefix gets a file of its own in `tofu/`, added to
the `rustfs-config-tofu-config` ConfigMap in `templates/tofu-configmaps.yaml`,
with the same resources and the same Secret shape: `tofu/sleep-analyzer.tf`
(two buckets, three users, a lifecycle rule that aborts unfinished multipart
uploads). Its Secrets carry no `BUCKET`.

The recipes below take the file's own addresses for it too:
`random_password.sleep["<user>"]`, `minio_iam_user.sleep["<user>"]` and
`minio_s3_bucket.sleep["<bucket>"]`.

`sleep-analyzer/` binds the reconciler to a Role of its own rather than the
ClusterRole of step 1: `create` on Secrets, and `get`, `update`, `patch`,
`delete` limited with `resourceNames` to `s3-sleep-capture`, `s3-sleep-worker`
and `s3-sleep-stager`. The provider reads, patches and deletes each Secret by
name and never lists, so no `list` verb is needed, and the namespace's other
Secrets, its NATS client keys included, stay unreadable to the reconciler.

## Removing a consumer

Delete its entry (`values.yaml` for vmubthh01, `local.consumers` in
`tofu/consumers.tf` in-cluster). The next run deletes the user, policy and
Secret, then the bucket if empty. A bucket that still holds objects stops the
run with `bucket "<key>" is not empty` (`force_destroy` stays off) and the
Job fails until one of these happens:

- Empty the bucket, and the next run deletes it.
- Keep the data without management:
  `tofu state rm 'minio_s3_bucket.consumer["<key>"]'` from a one-off Job (see
  `homelab-pki/README.md`, "Ad-hoc runs"). For a consumer with a file of its
  own, the address is the file's: `minio_s3_bucket.sleep["<bucket>"]`, or
  `minio_iam_user.sleep["<user>"]` for a user that holds an object.

Removing a vmubthh01 consumer entry also removes that namespace's RoleBindings,
reader ServiceAccount and SecretStore, and the `s3-<key>` entries from both
ClusterRoles, on the next Argo sync. If the entry set `resticSource`, the
chart-rendered `ExternalSecret/volsync-restic-<resticSource>` is pruned too,
and the app's ReplicationSource becomes invalid (its restic repository Secret
disappears) until the app's manifests are updated or removed.

## Rotating a consumer key

Run a one-off Job with:

```sh
tofu -chdir=/config apply -input=false -auto-approve -no-color \
  -replace='random_password.consumer["<key>"]'
```

The user's secret and the `s3-<key>` Secret update in the same run. Restart
the consumer so it reads the new key. For a consumer with a file of its own
the address is `random_password.sleep["<user>"]`; its Deployments carry
`reloader.stakater.com/auto`, so Reloader restarts them (a LAN client such as
the capture box still needs a restart of its own).

## Off-site `vmubthh01` (`tofu-vmubthh01/`)

`tofu-vmubthh01/` manages the off-site backup rustfs at
`https://vmubthh01.s.nickv.me`. Its root keys come from Bitwarden
(`volsync-restic-repo-id-1` / `volsync-restic-repo-secret-1`) via
`ExternalSecret/rustfs-vmubthh01-root`.

### Adding a VolSync consumer (brand new)

Add the entry directly to `values.yaml` (`consumers`) — the single consumer
list from the section above. Do **not** add it to `tofu-vmubthh01/buckets.tf`
or `tofu-vmubthh01/imports.tf`, and no `moved` block is needed: OpenTofu
creates the bucket, user, policy and `s3-<key>` Secret from scratch, and the
chart renders the namespace's VolSync RBAC, `SecretStore/volsync-s3-creds`
and — when the entry sets `resticSource` — the restic ExternalSecret
`volsync-restic-<resticSource>` in the same sync. Step 3 of the migration
recipe below describes pointing the app's ReplicationSource at the rendered
Secret; a brand-new consumer targets it from the start. No app-owned restic
ExternalSecret is needed.

### Adding a bucket (shared root credentials)

Add the bucket name to `local.buckets` in `tofu-vmubthh01/buckets.tf`.
`force_destroy` stays `false`, so removing a non-empty bucket fails the apply
instead of deleting off-site backups.

### Migrating a bucket to per-app credentials

One entry in `values.yaml` (`consumers`) is the whole consumer configuration:
the chart generates the OpenTofu consumer map and the namespace's VolSync
credential plumbing (writer RoleBinding, reader ServiceAccount/RoleBinding,
`SecretStore/volsync-s3-creds`) together.

This applies only to a bucket that already lives in `local.buckets`
(`tofu-vmubthh01/buckets.tf`) with shared root credentials; a brand-new
consumer skips straight to step 1 (see "Adding a VolSync consumer (brand
new)" above).

1. Add the entry to `values.yaml`:

   ```yaml
   volsync-papra:
     namespace: papra
     access: readwrite # or readonly
     resticSource: papra # the restic backup source; omit for non-VolSync consumers
   ```

   The key becomes the bucket name and the rustfs user name (its access
   key); the chart renders `s3-<key>` into both ClusterRole `resourceNames`
   lists and the namespace's RoleBindings, reader ServiceAccount and
   SecretStore. `access` feeds the OpenTofu policy generation only.
   `resticSource` makes the chart also render
   `ExternalSecret/volsync-restic-<resticSource>` in the consumer's
   namespace (see the consumer-list section above); no app-owned restic
   ExternalSecret is needed.
2. Remove the bucket name from `local.buckets`
   (`tofu-vmubthh01/buckets.tf`) and add a transitional `moved` block in
   `tofu-vmubthh01/consumers.tf` so OpenTofu re-addresses the bucket in
   state without recreating it:

   ```hcl
   moved {
     from = minio_s3_bucket.bucket["volsync-papra"]
     to   = minio_s3_bucket.consumer["volsync-papra"]
   }
   ```

   (Transitional; remove the block in a later cleanup if desired.)
3. Set `resticSource` on the entry (step 1) so the chart renders the restic
   ExternalSecret `volsync-restic-<resticSource>`, and delete the app's
   app-owned restic ExternalSecret from its manifests. Point the app's
   ReplicationSource `spec.restic.repository` at
   `volsync-restic-<resticSource>`.
4. Commit and push. After the sync, Secret `s3-<key>` in the consumer's
   namespace holds `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
   `AWS_ENDPOINT_URL` (`https://vmubthh01.s.nickv.me`), `AWS_REGION`, and
   `BUCKET`, and Secret `volsync-restic-<resticSource>` holds the restic
   repository, password and S3 credentials. Switch the workload to that
   Secret.

The chart renders the restic ExternalSecrets themselves
(`templates/volsync-restic-externalsecrets.yaml`); app manifests keep only
the ReplicationSource pointing at the rendered Secret.

### Retiring `imports.tf`

`tofu-vmubthh01/imports.tf` declares `import` blocks for the 18 pre-existing
buckets using `setintersection(local.buckets, local.imported_buckets)`. That
way adding a brand-new bucket to `local.buckets` never tries to import a
non-existent remote bucket, and migrating a bucket to `consumers.tf` (or
removing an unused bucket from `local.buckets`) never fails with a dangling
import target. Once the first reconcile imports all 18 into
`tfstate-default-rustfs-vmubthh01-config`, retire `imports.tf` (delete the
file and its entry in `templates/tofu-configmaps.yaml` in the same edit).

## Drift

Each CronJob restores a bucket, user, policy or Secret that someone changed or
deleted outside git (a console edit, a recreated namespace).
