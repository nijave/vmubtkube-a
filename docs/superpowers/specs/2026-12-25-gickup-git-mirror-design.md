# Gickup hourly git mirror on a cluster PVC — Design

Status: implemented (2026-12-25, PRs #2000/#2001). Follow-up: `GickupPVCAlmostFull`
removed after live verification (see "Monitoring and alerts").

## Intent and Why

Keep an automatically refreshed, separate copy of an explicit list of git
repositories/remotes in the cluster, so a repository disappearing or being
rewritten upstream does not leave only a working copy on one desktop.

The first and currently only entry is
`https://github.com/teogabrielofc/miragem`. The list lives in a committed
ConfigMap and grows only by explicit edits; it does not discover repos from
`~/Documents/workspace/3rd`, GitHub accounts, or extra remotes. The `3rd`
working clones and `3rd/fetch-all.sh` remain on `nick-desktop` and continue to
be covered by `borgmatic`.

The cluster is the chosen location because it already has ZFS-backed
persistent storage (`zfs-generic-iscsi-csi` on `midline`, with sanoid
snapshots and recursive syncoid to the `backups` pool) and ArgoCD-managed
CronJobs. The mirror is reproducible from upstream, so it is not a second
VolSync/restic backup of the desktop.

## Goals

- Run gickup hourly as a Kubernetes CronJob and clone/mirror the explicit
  repository list into a 5 GiB RWO PVC.
- Store each repository as a bare mirror at
  `/mirror/<host>/<owner>/<repo>.git`, updated incrementally in place.
  Initially: `/mirror/github.com/teogabrielofc/miragem.git`.
- Keep the list explicit and small: adding a repo or another remote is one
  `source.any` entry in the ConfigMap.
- Use public HTTPS URLs only: no tokens, SSH keys, or write credentials in
  the cluster.
- Surface failures: a failed run or a stale last-success time raises a
  Prometheus alert, and the pod log names the failing repository.

## Non-Goals

- Automatic discovery of repos from `3rd`, GitHub/GitLab accounts, forks, or
  non-origin remotes. The mirror set is exactly what the ConfigMap lists.
- Mirroring the 148 `3rd` origins or the 37 non-origin remotes found there.
  Nested repositories inside checkouts and submodules are also not mirrored.
- `gh repo sync` / fork synchronization; those remain the existing weekly
  `gh repo sync` cron jobs on `nick-desktop`.
- Cloning, updating, or cleaning working trees on `nick-desktop`.
- Archiving issues, PRs, releases, wikis, or other GitHub/GitLab metadata;
  only git objects are mirrored.
- LFS objects (`lfs: false`). Enable per destination only if a listed repo
  turns out to need LFS.
- WORM history retention. A mirror is not an archive: force-push moves refs,
  and unreachable objects may eventually be collected by git. Deleted
  branches/tags are retained (update does not prune), but old rewritten
  commits are not guaranteed.
- A second offsite copy via VolSync/restic for this PVC.

## Anti-Goals

- Never touch or delete `~/Documents/workspace/3rd`.
- Do not put a GitHub/GitLab token, deploy key, or SSH private key in git or
  in a Secret for this workload.
- Do not run a long-lived gickup daemon with its own internal cron.
- Do not prune refs that disappear upstream.

## Current State and Constraints

Verified 2026-12-25:

- Initial repo `https://github.com/teogabrielofc/miragem` is public and
  answers anonymous `git ls-remote` over HTTPS. Default branch is `main`;
  it has three heads (`main`, `feat/privacy-elf-integrated`,
  `fix/pr4-both-targets`) and multiple release tags. GitHub reports
  `size: 84476` KB (~82 MiB); the mirror is expected to be roughly that size.
- `~/Documents/workspace/3rd` contains 149 top-level git clones with 148
  unique origins (147 reachable over HTTPS), plus 37 non-origin remotes.
  These are deliberately **not** in the initial mirror list; the list starts
  with only `teogabrielofc/miragem`.
- A 5 GiB PVC leaves more than 50x headroom for the initial repo and modest
  room for a few more entries; `zfs-generic-iscsi-csi` supports volume
  expansion if the explicit list grows.
- The user crontab has no `git fetch`/`git pull`; it has four weekly
  `gh repo sync` jobs for `nijave` forks. `3rd/fetch-all.sh` exists and is
  unscheduled.
- `zfs-generic-iscsi-csi` is the default StorageClass
  (`org.democratic-csi.iscsi`), RWO, dynamic, reclaim `Delete`, expansion
  enabled. Its volumes live on `midline`, which `sanoid` snapshots and
  `syncoid` replicates recursively to `backups/*`. The
  `zfs-generic-iscsi-csi-ephemeral` class is for clone/cache volumes that must
  stay out of snapshots/syncoid.
- gickup latest release is `v0.10.48` (2026-12-15). The upstream image is
  published on Docker Hub as `buddyspencer/gickup`, with rootless tags such as
  `0.10.48-rootless` running as UID/GID `65532:65532` and including `git`,
  `git-lfs`, and `openssh`. The cluster pulls mirror images from
  `registry.apps.nickv.me` (CI `mirror-images.sh` copies new mirror refs from
  Docker Hub).
- Repository conventions: root `application.<name>.yaml` points at an app
  directory; namespaces are plain `Namespace` objects; unmeshed workloads use
  Calico `NetworkPolicy`; alerts are root-level `<name>-alerts.yaml`
  `PrometheusRule`s with promtool tests under `.ci/test/prom-rules/`.
- gickup exit behavior: any error-level log sets exit code 1. A single
  unreachable repository therefore fails the Job (after retries); the mirror
  on disk is left as-is. A successful run exits 0.
- Verified mirror-fetch behavior locally: `git clone --mirror` followed by
  `git -C <mirror> fetch --all` updates refs and retains a branch deleted
  upstream (no implicit prune). `git clone --bare --mirror` is accepted and
  produces a mirror-configured bare repo.

## Approaches Considered

1. **Kubernetes CronJob running gickup once per hour, explicit `source.any`
   list in a ConfigMap, local bare mirrors on a `zfs-generic-iscsi-csi` PVC
   (Selected).**
   Kubernetes owns the schedule, overlap prevention, retries, job history, and
   logs. gickup runs once with no internal `cron:` and exits. The app needs
   only a ConfigMap, PVC, CronJob, namespace, and deny-ingress NetworkPolicy;
   no Secret or RBAC. Tag+digest image pinning and Renovate follow existing
   patterns. Trade-off: adding repos is a manual ConfigMap edit; the mirror is
   one RWO PVC rather than a distributed S3 copy.
2. **Long-lived Deployment using gickup's built-in `cron:` schedule.**
   One pod runs the scheduler internally. Rejected: no Kubernetes Job history
   or failure objects, restarting the pod resets scheduling, and overlap
   handling is the process's responsibility instead of
   `concurrencyPolicy: Forbid`.
3. **gickup `s3` destination into RustFS or `hh` instead of a PVC.**
   gickup's S3 destination temp-clones each repo and uploads it each run;
   there is no incremental on-disk mirror, so every mirrored byte would be
   re-uploaded hourly. Rejected: the PVC's local `git fetch --all` is
   incremental and avoids turning the mirror into a bandwidth/storage churn
   problem.
4. **VolSync restic backup of the gickup PVC.**
   Would add a second copy offsite, but the mirror is derived from public
   upstreams and already lives on `midline` with sanoid snapshots plus
   `syncoid` to `backups/*`. Rejected for now as extra machinery for
   reproducible data; revisit only if the mirror becomes authoritative.

## Design

### Scope and source list

The source list is an explicit allowlist in ConfigMap `gickup-config`. It
starts with one entry:

```yaml
- url: https://github.com/teogabrielofc/miragem
  user: teogabrielofc
```

Adding a repository (or a second remote of an already-listed repo) means
adding another `url` entry with its owner as `user`. URLs are public HTTPS.
The list is not derived from `3rd`, fork relationships, or account discovery,
and no credentials are used.

### Namespace and app layout

Namespace `gickup` with labels `kubernetes.io/metadata.name: gickup`. The
namespace is unmeshed (no `istio.io/dataplane-mode` label): the workload has no
inbound traffic, so a Calico `NetworkPolicy` denying all ingress is enough.
Egress is left open, matching the repository convention for unmeshed
namespaces that only dial out; the job needs DNS and TCP 443 to the forge
hosts.

| File | Responsibility |
|---|---|
| `application.gickup.yaml` (create) | ArgoCD Application for `gickup/` with automated prune/selfHeal and ServerSideApply |
| `gickup/namespace.gickup.yaml` (create) | Namespace `gickup` |
| `gickup/pvc.gickup.yaml` (create) | PVC `gickup-mirror`, 5 GiB RWO, `zfs-generic-iscsi-csi`, `argocd.argoproj.io/sync-options: Prune=confirm` |
| `gickup/configmap.gickup.yaml` (create) | ConfigMap `gickup-config` holding `conf.yml` with the explicit `source.any` list and local destination |
| `gickup/cronjob.gickup.yaml` (create) | Hourly CronJob `gickup` mounting config and PVC |
| `gickup/networkpolicy.gickup.yaml` (create) | Deny-ingress NetworkPolicy for the namespace |
| `gickup-alerts.yaml` (create) | PrometheusRule `monitoring/gickup` with failure, staleness, and PVC-full alerts |
| `.ci/test/prom-rules/gickup-alerts.test.yaml` (create) | promtool unit tests for the three alerts |
| `renovate.json` (modify) | Add `gickup` to the `kubernetes` manager file patterns so the mirrored image is tracked and digest-pinned |

No `application.gickup-app.yaml`, Service, ServiceAccount, Secret, RBAC, or
`HTTPProxy` is created. The root `vmubtkube-a` Application discovers
`application.gickup.yaml` and `gickup-alerts.yaml` at the repo root; the
`gickup/` directory is applied by the child Application.

### gickup configuration

```yaml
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

- `gitcmd: true` uses the system `git` in the image instead of go-git, giving
  standard `git clone --bare --mirror` and `git fetch --all` behavior and
  SHA-256 repo support.
- `source.any[].user` provides the owner component for `structured: true`, so
  the path is `/mirror/github.com/teogabrielofc/miragem.git`. Keeping the
  owner in the path avoids collisions when more repos are added later.
- `bare: true` and `mirror: true` create `git clone --bare --mirror` repos and
  update with `git fetch --all`. There is no `prune`, so refs deleted upstream
  remain in the mirror; force-pushed refs are updated.
- No `cron:` key, so gickup processes the list once and exits. No GitHub token
  or other secret is configured: the list uses public HTTPS URLs.
- No `issues`, `wiki`, `zip`, or `keep`: the destination is a live mirror,
  not timestamped exports.
- The ConfigMap is data-only (`conf.yml`), mounted read-only at
  `/config/conf.yml`; gickup is invoked with `/config/conf.yml`.

### CronJob

- `schedule: "0 * * * *"` (hourly at minute 0), `concurrencyPolicy: Forbid`,
  `startingDeadlineSeconds: 300`, `successfulJobsHistoryLimit: 3`,
  `failedJobsHistoryLimit: 3`.
- Job: `backoffLimit: 1`, `activeDeadlineSeconds: 3300` (55 minutes, leaving
  time inside the hour for the next run and enough room if the explicit list
  grows), `ttlSecondsAfterFinished: 86400`, `restartPolicy: Never`.
- A per-repo error or a 404 makes gickup exit 1; the job fails and the alert
  fires. The packaged mirror remains on the PVC; removing or fixing the URL in
  the ConfigMap is the operator action. Warnings (empty remote) do not set
  exit 1.
- Pod security context: `runAsNonRoot: true`, `runAsUser/runAsGroup/fsGroup:
  65532` (matching the `-rootless` image), `fsGroupChangePolicy:
  OnRootMismatch`, `seccompProfile: RuntimeDefault`,
  `automountServiceAccountToken: false`.
- Container security context: `allowPrivilegeEscalation: false`,
  `readOnlyRootFilesystem: true`, drop `ALL` capabilities. `HOME=/tmp` plus an
  `emptyDir` mounted at `/tmp` gives git a writable temp/home; the config is
  read-only and the PVC is writable at `/mirror`.
- Resources: requests `100m` CPU / `256Mi` memory; limits `2` CPU / `2Gi`
  memory. Repos are processed sequentially; memory is driven by the largest
  fetch.
- Image: `registry.apps.nickv.me/buddyspencer/gickup:0.10.48-rootless` pinned
  by digest (resolve the digest of the mirrored ref during implementation).
  The rootless image already includes `git` and `git-lfs`. Renovate's
  `kubernetes` manager tracks the mirror ref through the existing
  `registryAliases` mapping and pins digests; CI `mirror-images.sh` copies the
  added ref from Docker Hub.

### Storage and backup

PVC `gickup-mirror` is 5 GiB, `ReadWriteOnce`, `storageClassName:
zfs-generic-iscsi-csi`, mounted at `/mirror`. It is a normal `midline` zvol,
so sanoid snapshots it and syncoid replicates it to `backups/*`. The
`Prune=confirm` annotation matches other PVCs and prevents an accidental
ArgoCD prune from deleting the volume. No VolSync `ReplicationSource` is
added: the mirror is reproducible from upstream, and `midline` already has
ZFS snapshot/replication coverage.

Capacity check: `teogabrielofc/miragem` is about 82 MiB per the GitHub API,
so a 5 GiB PVC is mostly empty headroom; expand the PVC if the explicit list
grows past the 80% alert threshold.

### Monitoring and alerts

`gickup-alerts.yaml` (namespace `monitoring`, label `release: prom`) defines:

- `GickupJobFailed` (`warning`, `for: 5m`): a failed gickup Job exists, e.g.
  `max by (namespace, job_name) (kube_job_failed{namespace="gickup",
  job_name=~"gickup-.*", condition="true"}) > 0`. The annotation points at
  `kubectl -n gickup logs -l job-name=<job>` and the failed pod's logs, which
  name the failing repository.
- `GickupMirrorStale` (`warning`, `for: 30m`): no successful run for more
  than 2 hours, using `time() - max by (namespace, cronjob)
  (kube_cronjob_status_last_successful_time{namespace="gickup",
  cronjob="gickup"}) > 2 * 3600` with `absent(...)` handled, following the
  `PkiCrlRefreshStale` pattern.

A `GickupPVCAlmostFull` rule (`kubelet_volume_stats` used/capacity > 0.8) was
planned and removed after live verification: kubelet only exports volume stats
while a pod mounts the PVC, and the hourly Job mounts it for seconds, so
the series never appeared and the alert could never fire. Disk exhaustion
surfaces through `GickupJobFailed` (git clone/fetch fails) with 5 GiB against
~84 MiB of mirror.

Each alert gets promtool tests covering firing, quiet, and cross-namespace
isolation, following the existing alert test pattern.

### Runtime behavior and failure handling

The first run clones `teogabrielofc/miragem` (about 82 MiB). If a run hits
`activeDeadlineSeconds`, partial mirrors and any incomplete clones are retried
on the next hourly schedule; gickup retries individual clone/fetch operations
internally (5 attempts) before marking a repo failed. Subsequent hourly runs
only fetch changed objects and should finish well inside the deadline.

A listed repo that becomes unreachable or removed upstream causes a nonzero
exit and a `GickupJobFailed` alert until its ConfigMap entry is removed or
fixed; the existing mirror stays on disk. A new repo or remote is not mirrored
until an entry is added to the ConfigMap and ArgoCD syncs it.

## Verification Criteria

### Pre-merge (CI / local)

1. `sh .ci/validate.sh` passes with the new manifests.
2. `sh .ci/validate-prom-rules.sh` passes including
   `.ci/test/prom-rules/gickup-alerts.test.yaml`.
3. The rendered ConfigMap parses as a valid gickup config and contains exactly
   one `source.any` entry:
   `https://github.com/teogabrielofc/miragem` with `user: teogabrielofc`, and
   no other repo/remote entries. No secret/token/SSH key appears in any new
   file.
4. `sh .ci/verify-images.sh` passes (the new mirror ref is skipped as a local
   mirror ref); `mirror-images.sh` copies
   `buddyspencer/gickup:0.10.48-rootless` into
   `registry.apps.nickv.me/buddyspencer/gickup` and the manifest is pinned by
   digest.

### Post-merge (live cluster)

1. ArgoCD Application `gickup` is `Synced` and `Healthy`; PVC
   `gickup/gickup-mirror` is `Bound` and 5 GiB; NetworkPolicy denies ingress.
2. First CronJob completes and its log ends with a successful backup summary;
   `/mirror/github.com/teogabrielofc/miragem.git` exists as a bare mirror,
   its remote origin URL matches the source, and its `main`, feature/fix
   heads, and tags match upstream `git ls-remote` output.
3. Second hourly run succeeds, updates the mirror if upstream changed, and
   `kube_cronjob_status_last_successful_time` advances. A branch deleted
   upstream in a disposable test entry remains in the mirror after the next
   run (no prune).
4. PVC usage is far below capacity (initial repo ~82 MiB); no writes outside
   `/mirror` and `/tmp` (pod runs with a read-only root filesystem).
5. `GickupJobFailed` and `GickupMirrorStale` series are present/evaluable; a
   forced failing run alerts within 5m and a normal run leaves both quiet.
   (`GickupPVCAlmostFull` was removed after live verification showed
   `kubelet_volume_stats` is absent while no pod mounts the PVC.)
6. `kubectl -n gickup delete job`/pod cleanup leaves the CronJob scheduled
   and the PVC untouched; deleting the PVC would require the `Prune=confirm`
   annotation check.
