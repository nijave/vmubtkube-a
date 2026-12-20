# rustfs-config

Declarative buckets, policies, users and consumer credentials for two rustfs
instances, managed in namespace `rustfs` by one ArgoCD Application
(`application.rustfs-config.yaml`) and a shared YAML-anchored `reconcile.yaml`.
Both OpenTofu configs use the
[`aminueza/minio`](https://registry.terraform.io/providers/aminueza/minio)
provider: rustfs serves MinIO's admin API.

Same layout as `homelab-pki/`. Each instance has its own OpenTofu config
directory (shipped as a kustomize-generated ConfigMap at `/config`), cache PVC,
ServiceAccount, Kubernetes-backend state Secret (which holds consumer secret
keys), Sync-hook Job, and staggered 6h CronJob running
`ghcr.io/opentofu/opentofu`:

| Instance | Config | Endpoint | Root Secret | ServiceAccount | State Secret | CronJob |
|---|---|---|---|---|---|---|
| In-cluster HA (`application.rustfs.yaml`) | `tofu/` | `https://s3.k8s.somemissing.info` | `rustfs-root` | `rustfs-config-reconciler` | `tfstate-default-rustfs-config` | `17 */6 * * *` |
| Off-site HostHatch (`vmubthh01`) | `tofu-vmubthh01/` | `https://vmubthh01.s.nickv.me` | `rustfs-vmubthh01-root` (`ExternalSecret`, Bitwarden) | `rustfs-vmubthh01-config-reconciler` | `tfstate-default-rustfs-vmubthh01-config` | `37 */6 * * *` |

Each reconciler reads its root Secret as `MINIO_USER` and `MINIO_PASSWORD`.

## Local validation

From `rustfs-config/tofu/` or `rustfs-config/tofu-vmubthh01/`:

```sh
tofu init -backend=false -lockfile=readonly
tofu validate
tofu fmt -check -recursive
```

## Adding a consumer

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
buckets or need rights per prefix gets a file of its own in `tofu/`, listed
in `kustomization.yaml`, with the same resources and the same Secret shape:
`tofu/sleep-analyzer.tf` (two buckets, three users, a lifecycle rule that
aborts unfinished multipart uploads). Its Secrets carry no `BUCKET`.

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

Delete its entry. The next run deletes the user, policy and Secret, then the
bucket if empty. A bucket that still holds objects stops the run with
`bucket "<key>" is not empty` (`force_destroy` stays off) and the Job fails
until one of these happens:

- Empty the bucket, and the next run deletes it.
- Keep the data without management:
  `tofu state rm 'minio_s3_bucket.consumer["<key>"]'` from a one-off Job (see
  `homelab-pki/README.md`, "Ad-hoc runs"). For a consumer with a file of its
  own, the address is the file's: `minio_s3_bucket.sleep["<bucket>"]`, or
  `minio_iam_user.sleep["<user>"]` for a user that holds an object.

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

### Adding a consumer (per-app credentials)

New buckets use per-app credentials by default.

1. In the consumer's namespace, add a Role with `create` on Secrets and
   `get`, `update`, `patch`, `delete` limited with `resourceNames` to the
   `s3-<key>` Secrets the reconciler writes, plus a RoleBinding to
   `ServiceAccount/rustfs-vmubthh01-config-reconciler` in namespace `rustfs`.
   See `weknora/secrets.yaml`.
2. Add `<key> = { namespace, access }` to `local.consumers` in
   `tofu-vmubthh01/consumers.tf`. The key is the bucket name and the rustfs
   user name.
3. Consume `s3-<key>` in that namespace:
   - Restic repositories merge it with the Bitwarden restic password through
     an ExternalSecret reading a namespace-local `SecretStore` (see
     `weknora/backup.yaml` and `paseo.yaml`).
   - CNPG barman `ObjectStore` references the Secret directly (see
     `weknora/cluster.weknora.yaml`).

The bucket must not already exist on the server. For an existing bucket, use
"Migrating a bucket to per-app credentials" below.

`force_destroy` stays `false`, so removing a non-empty bucket fails the apply
instead of deleting off-site backups.

`local.buckets` in `tofu-vmubthh01/buckets.tf` is for legacy buckets on the
shared root keys and takes no new entries.

### Migrating a bucket to per-app credentials

1. In the consumer's namespace, bind `ClusterRole/rustfs-config-secret-writer`
   (or a scoped Role) to `ServiceAccount`
   `rustfs/rustfs-vmubthh01-config-reconciler`.
2. Move the bucket name from `local.buckets` (`tofu-vmubthh01/buckets.tf`) to
   `local.consumers` (`tofu-vmubthh01/consumers.tf`), and add a `moved` block
   so OpenTofu re-addresses the bucket in state without recreating it:

   ```hcl
   moved {
     from = minio_s3_bucket.bucket["volsync-papra"]
     to   = minio_s3_bucket.consumer["volsync-papra"]
   }
   ```

3. Commit and push. After the sync, Secret `s3-<key>` in the consumer's
   namespace holds `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
   `AWS_ENDPOINT_URL` (`https://vmubthh01.s.nickv.me`), `AWS_REGION`, and
   `BUCKET`. Switch the workload to that Secret, then remove the `moved` block
   in a later cleanup if desired.

### Retiring `imports.tf`

`tofu-vmubthh01/imports.tf` declares `import` blocks for the 18 pre-existing
buckets using `setintersection(local.buckets, local.imported_buckets)`. That
way adding a brand-new bucket to `local.buckets` never tries to import a
non-existent remote bucket, and migrating a bucket to `consumers.tf` (or
removing an unused bucket from `local.buckets`) never fails with a dangling
import target. Once the first reconcile imports all 18 into
`tfstate-default-rustfs-vmubthh01-config`, retire `imports.tf` (delete the file
and remove `tofu-vmubthh01/imports.tf` from `kustomization.yaml` in the same
edit).

## Drift

Each CronJob restores a bucket, user, policy or Secret that someone changed or
deleted outside git (a console edit, a recreated namespace).
