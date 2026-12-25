# web02 static webroot: vmcent74web02 → Kubernetes

Status: implemented (cutover live); VM is shut off; final decommission cleanup is pending (undefined `vmcentweb02` domain and workstation `web02` SSH alias).

## Purpose

Move the static web root on `vmcent74web02` (172.16.1.117, AlmaLinux 8) into
`vmubtkube-a` and retire the VM. The public name `https://somemissing.info`
already enters through the cluster's Contour edge; today the HTTPProxy hands
every request to the VM over an `ExternalName` Service. After this migration a
one-replica nginx Deployment serves the same files from a PVC, `0-upload-contrib.sh`
and ad-hoc uploads write to that PVC instead of the VM, and web02 leaves the
inventory along with its Apache, PHP-FPM, certbot, dnsmasq CNAME and host
monitoring.

### Goals

- Serve the existing 2.7 GB `/var/www/html` tree at `https://somemissing.info`
  with the same paths, directory listings, `robots.txt`, `wpad.dat` content
  type and checksums; no PHP runtime.
- Webroot on a `zfs-generic-iscsi-csi` PVC backed up by VolSync restic to
  `vmubthh01.s.nickv.me:/volsync-web` on the same 30-minute schedule and
  retention as the other app state.
- Keep `https://somemissing.info/kubernetes/contrib.tar.zst` as the
  golden-image build source (`k8s/k8s-base-image.sh`, unchanged), and rewrite
  `k8s/0-upload-contrib.sh` to upload into the cluster webroot.
- Reuse the existing `Certificate/somemissing-info-cert` and
  `Secret/somemissing-info-tls` unchanged; keep `HTTPProxy/somemissing-info`
  and only retarget its route at `Service/web`. cert-manager DNS-01 replaces
  certbot.
- Retire everything host-only with the VM: Ansible playbook/inventory entry,
  fluent-bit and node-exporter plays, static Prometheus scrape target,
  `web.apps.somemissing.info` probes and dnsmasq CNAME, certbot DNS-01 mapping.

### Non-goals

- **No PHP.** The only `.php` file is the `/` debug page (`index.php`); it is
  not copied. nginx `autoindex` keeps `/` at 200 for the blackbox probe and
  directory listings working for every directory (Apache currently runs
  `Options Indexes FollowSymLinks`).
- **No content pruning.** All 2.7 GB moves as-is (2.1 GB `/v/`, 625 MB
  `haos-linux-6.12`, ~10 MB the rest). Pruning is a later file operation on
  the PVC, not part of this design.
- **No replacement for `web.apps.somemissing.info`.** It is a LAN-only dnsmasq
  CNAME with a certbot DNS-01 certificate; the only consumers found are the
  blackbox HTTP/DNS probes. Retire it and keep probing `somemissing.info`
  (already present in `application.blackbox-exporter.yaml`).
- **No auth change.** `somemissing.info` is public today (robots.txt disallow
  only) and stays public; no mTLS, no `python-envoy-authz`.
- **No dedicated namespace, child ArgoCD Application, or NetworkPolicy.** Matches
  the `snappymail.yaml` / `searxng.yaml` / `selfoss.yaml` pattern in `default`.
- **No change to `k8s/k8s-base-image.sh` or the golden-image bootstrap path.**
- **No TLS listener in the pod.** Contour terminates TLS, as it already does
  for the apex hostname.
- **No changes to the stale `../vmubtkube-a-sleep-images` worktree**, which is
  a separate branch not applied by Argo.

### Anti-goals

- Never break or serve a stale `https://somemissing.info/kubernetes/contrib.tar.zst`
  after a golden-image change: `0-upload-contrib.sh` must target the cluster
  webroot from cutover onward.
- Never copy `index.php` (or any `.php`) into the webroot.
- Never move the webroot into a rustfs bucket: the cluster HA rustfs is not
  backed up.
- Never delete the VM, its domain XML or disk before the soak completes.

## Current state

- **Host:** `vmcent74web02.homelab.somemissing.info` (172.16.1.117, IPv6
  `2600:1700:76f0:14b0::dddd:480f`), AlmaLinux 8.10 (ELevate from CentOS 7),
  libvirt domain `vmcentweb02` (q35, i6300esb watchdog) on the NAS. Managed by
  `~/Documents/workspace/misc/ansible/vmcent74web02.yml` (`centos` group).
- **Web:** Apache httpd + PHP-FPM serving `/var/www/html` (2.7 GB);
  `Options Indexes FollowSymLinks` makes directory listings active; Apache
  autoindex is on for every directory. `/` is an `index.php` debug page
  (dumps request headers) that also answers 200. `wpad.dat` is served as
  `application/x-ns-proxy-autoconfig` via `conf.d/wpad.conf`. `robots.txt`
  disallows all. `.well-known/` is a certbot leftover. Access logs are almost
  entirely blackbox probes and bot scans.
- **Public path:** `somemissing.info` (A 23.112.30.168, public router IP) →
  Contour edge → `HTTPProxy/somemissing-info` in `default` with
  `Certificate/somemissing-info-cert` (`cert-manager-webhook-dnsimple-production`)
  and `Secret/somemissing-info-tls` → Service `somemissing-info` (currently
  `ExternalName: vmcent74web02.homelab.somemissing.info`, port 80 → 80). All
  of this lives in `proxy_somemissing_info.yaml`.
- **LAN path:** dnsmasq CNAME `web.apps.somemissing.info` →
  `vmcent74web02.homelab.somemissing.info` in
  `infra/router/usr/local/etc/dnsmasq.conf.d/000_base.conf`; certbot cert
  for that name (DNS-01 via `_acme-challenge.web.apps.somemissing.info` in
  `infra/docker/99_webhook_txt_dnsimple.sh`). Not present in public DNS.
  Blackbox probes both HTTP and DNS for it in
  `application.blackbox-exporter.yaml` (`dns-web` target + module).
- **Write path:** `k8s/0-upload-contrib.sh` builds `contrib.tar.zst` from
  `k8s/setup_scripts/`, scps it to `web02:/var/www/html/kubernetes`, and rsyncs
  the `k8s/` directory to the NAS. `k8s/k8s-base-image.sh` downloads
  `https://somemissing.info/kubernetes/contrib.tar.zst` while building the
  golden image.
- **Host monitoring:** static node-exporter target
  `vmcent74web02.homelab.somemissing.info:9100` in `prometheus-ext.yaml`;
  fluent-bit and node-exporter roles listed for `web02` in
  `log_shipping.yaml` / `metrics_exporter.yaml`.
- **Consumers:** no other service or host points at web02; only the URLs
  above and the router CNAME.

## Approaches considered

| Approach | Summary | Trade-offs | Decision |
|---|---|---|---|
| **A. PVC + VolSync restic, nginx in `default`** | 10 Gi `zfs-generic-iscsi-csi` PVC holds the webroot; VolSync restic backs it up to `vmubthh01.s.nickv.me:/volsync-web` every 30 min; nginx Deployment serves it; `kubectl` tar-pipe helper replaces `scp`. | Matches every other stateful workload in the repo; no NAS export changes; self-contained backup and retention. Uploads move from `scp web02:…` to a small shell helper; one 2.7 GB copy. | **Chosen** |
| **B. NAS NFS export served by nginx** | Static PV (like the media apps) pointing at a new NAS export; content updated over the share; NAS snapshots/sync cover it. | Closest to today's "put files somewhere" habit, but needs a new export and ownership/ACL work on the NAS (outside this repo), no in-cluster backup record, and mixes hand-managed NAS state into a small app. | Rejected |
| **C. rustfs bucket + gateway** | Upload to `s3.k8s.somemissing.info` and serve through nginx/a gateway. | Rustfs HA is not backed up, erasure adds 2× storage for 2.7 GB, and a second moving part; no static-site frontend exists. | Rejected |

Upload mechanism under approach A:

| Option | Trade-offs | Decision |
|---|---|---|
| **Tar pipe into the running pod (`webroot-put.sh`)** | `tar -cf -` locally piped to `kubectl -n default exec -i deploy/web -- tar -xf - -C …`; runs as the pod's UID 101; no new network surface; Alpine image already has busybox `tar`. Requires the pod to be running. | **Chosen** |
| SFTP/rsync sidecar or Deployment | Keeps `scp`/`rsync` UX but adds a login/SSH service, credentials and port exposure for a home static site. | Rejected |
| `kubectl cp` only, one-liners | Works, but is awkward for directories and hidden in shell history; a thin helper keeps the upload workflow discoverable. | Rejected (helper wraps the same tar mechanism) |

## Decisions

| Area | Choice |
|---|---|
| Repo layout | Root-level `web.yaml` (namespace `default`, no child Application): `ConfigMap/web-nginx`, `PersistentVolumeClaim/web-data`, `ReplicationSource/web-data`, `Deployment/web`, `Service/web`. `proxy_somemissing_info.yaml` keeps `Certificate` + `HTTPProxy`; the cutover commit points its route at `Service/web` and removes the `ExternalName` `Service/somemissing-info`. `web-alerts.yaml` (`PrometheusRule monitoring/web`) + `.ci/test/prom-rules/web-alerts.test.yaml`, and `renovate.json` update. `infra/k8s/webroot-put.sh` + `infra/k8s/0-upload-contrib.sh` update. |
| Image | `registry.apps.nickv.me/nginxinc/nginx-unprivileged:<tag>-alpine` (no PHP runtime; mirror path equals Docker Hub path; Alpine base has busybox `tar`, runs as UID/GID 101 on port 8080). Tag/digest chosen at build time and tracked by Renovate. Add `web` to `renovate.json` `kubernetes.managerFilePatterns`; `.ci/mirror-images.sh` mirrors the new ref. |
| Topology | Single-replica `Recreate` Deployment `web` (`replicas: 1`), `reloader.stakater.com/auto: "true"`, `automountServiceAccountToken: false`. `Recreate` because the PVC is `ReadWriteOncePod`. |
| Storage | `10Gi` `ReadWriteOncePod` PVC `web-data` (default SC `zfs-generic-iscsi-csi`, annotation `argocd.argoproj.io/sync-options: Prune=confirm`), mounted at `/usr/share/nginx/html`. |
| Backups | `volsync-web` consumer added to `rustfs-config/values.yaml` (`namespace: default`, `access: readwrite`, `resticSource: web-data`); chart renders RBAC/`SecretStore`/`ExternalSecret/volsync-restic-web-data`, OpenTofu creates bucket/user `volsync-web` on `vmubthh01`. `ReplicationSource/web-data`: schedule `*/30 * * * *`, restic repository `volsync-restic-web-data`, `copyMethod: Clone`, `cacheCapacity: 1Gi`, `pruneIntervalDays: 14`, retain `6h/5d/4w/3m/yearly 0`, `moverSecurityContext` UID/GID/fsGroup `101`, clone/cache SC `zfs-generic-iscsi-csi-ephemeral`. |
| nginx config | `ConfigMap/web-nginx` mounted over `/etc/nginx/conf.d/default.conf`: `listen 8080; root /usr/share/nginx/html; autoindex on; autoindex_exact_size off; charset utf-8;`; `location = /wpad.dat { default_type application/x-ns-proxy-autoconfig; try_files $uri =404; }`; `location / { try_files $uri $uri/ =404; }`. No PHP location, no TLS. Directory listing replaces Apache's `Options Indexes` and the `index.php` debug page. |
| Service / exposure | `Service/web` (ClusterIP, port `80` → `targetPort: http` (8080), selector `app.kubernetes.io/name: web, app.kubernetes.io/component: web`) lives in `web.yaml` from the prepare PR. The cutover commit edits `HTTPProxy/somemissing-info` in place: route service `somemissing-info` → `web` (same port 80), and removes the now-unused `Service/somemissing-info` (`ExternalName`) stanza from `proxy_somemissing_info.yaml`. The ExternalName Service object is pruned by Argo after the route update; no Service type mutation (ExternalName → ClusterIP) is attempted. `Certificate`/`Secret` are untouched. |
| Pre-cutover testing | `Deployment/web` and `Service/web` are rolled out and populated before the cutover flip; test with `kubectl -n default port-forward svc/web 8080:80` and `curl` against `http://127.0.0.1:8080/…` (plus `kubectl exec` from a debug pod). Public traffic still reaches the VM until the cutover commit. |
| Security context | Pod: `seccompProfile: RuntimeDefault`, `runAsNonRoot: true`, `runAsUser: 101`, `runAsGroup: 101`, `fsGroup: 101`, `fsGroupChangePolicy: OnRootMismatch`. Container: `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `readOnlyRootFilesystem: true`. `emptyDir` at `/tmp` for nginx pid/temp paths (builder verifies the image's temp paths; add an emptyDir if any remain outside `/tmp`). ConfigMap mounted read-only. |
| Probes | `startupProbe`/`readinessProbe`/`livenessProbe` HTTP GET `/` on `http` (8080); `/` is a 200 directory listing with `autoindex on`. |
| Resources (builder's call, memory-limit-only) | Requests `cpu: 10m`, `memory: 32Mi`; limit `memory: 128Mi` (no CPU limit). |
| Upload workflow | `infra/k8s/webroot-put.sh <remote-dir> <file-or-dir>...` tar-pipes sources into `/usr/share/nginx/html/<remote-dir>` via `kubectl -n default exec -i deploy/web -- tar -xf - -C …`, creating the remote directory first; runs inside the container as UID/GID 101, writing files owned 101:101. `0-upload-contrib.sh` replaces the scp line with a call for `contrib.tar.zst` into `kubernetes/`; the rsync-to-NAS line stays. `k8s-base-image.sh` is unchanged. |
| Labels & alerts | `app.kubernetes.io/name: web`, `app.kubernetes.io/component: web`. `web-alerts.yaml` (`PrometheusRule monitoring/web`, label `release: prom`): `WebUnavailable` (min available replicas `< 1` for 10m, dual-KSM deduplicated), `WebRestartLooping` (restarts `> 2` in 30m), `WebPVCAlmostFull` (`> 0.8` for 1h) — same shape/thresholds as `snappymail-alerts.yaml`, with promtool unit tests. Existing `VolSyncVolumeOutOfSync` covers `default/web-data` automatically. Existing blackbox probe of `https://somemissing.info` covers the public endpoint. |
| Renovate | Add `web.yaml` to `kubernetes.managerFilePatterns` (mirror `nginxinc/nginx-unprivileged` resolves via `registryAliases` to `index.docker.io`). |

## Architecture

```mermaid
flowchart LR
  Client["Browser / curl"] -->|"HTTPS :443 somemissing.info"| Envoy["Contour Envoy (projectcontour)"]
  Envoy -->|"HTTP :8080 (Service web:80)"| Web["web pod (default, UID 101, Recreate)"]
  Web -->|"RWO mount /usr/share/nginx/html"| PVC[("PVC web-data 10Gi")]
  PVC -. "VolSync restic Clone every 30m (UID 101)" .-> Restic[("vmubthh01.s.nickv.me:/volsync-web")]
  Updater["webroot-put.sh / 0-upload-contrib.sh"] -. "kubectl exec tar pipe" .-> Web
```

```mermaid
sequenceDiagram
  participant W as Workstation
  participant A as ArgoCD
  participant E as Contour Envoy
  participant P as web pod
  participant V as vmcent74web02
  W->>A: PR 1: web.yaml (Deployment/PVC/VolSync/ConfigMap), rustfs consumer, alerts, Renovate
  A->>P: sync (Service still ExternalName → VM)
  W->>P: content copy via ssh web02 | kubectl exec tar
  W->>P: verify port-forward / listings / checksums
  W->>A: PR 2: HTTPProxy route somemissing-info → web; drop ExternalName Service
  A->>E: update endpoints
  E->>P: production traffic (somemissing.info)
  Note over V: untouched; rollback = revert PR 2
  W->>A: PR 3 after soak: decommission VM + web.apps cleanup
```

## Manifest detail

`web.yaml` (namespace `default`) contains, in order:

1. `ConfigMap/web-nginx` — `default.conf` with the server block from the
   Decisions table.
2. `PersistentVolumeClaim/web-data` — 10 Gi, `ReadWriteOncePod`,
   `argocd.argoproj.io/sync-options: Prune=confirm`.
3. `ReplicationSource/web-data` — restic repository `volsync-restic-web-data`.
4. `Deployment/web` — mounts `web-data` at `/usr/share/nginx/html`,
   `web-nginx` over `/etc/nginx/conf.d/default.conf` (key `default.conf`,
   read-only), `emptyDir` at `/tmp`; port `http` 8080.
5. `Service/web` — ClusterIP, port `80` → `targetPort: http` (8080), selector
   `app.kubernetes.io/name: web` / `app.kubernetes.io/component: web`.

`proxy_somemissing_info.yaml` keeps its `Certificate` and `HTTPProxy`; the
cutover commit edits the `HTTPProxy` route service name from `somemissing-info`
to `web` and deletes its `Service` (`ExternalName`) stanza, which Argo then
prunes.

The nginx pod serves only regular files and generated directory indexes:
`try_files $uri $uri/ =404` handles files and directories; `autoindex on`
keeps Apache's listings; `/wpad.dat` keeps its `application/x-ns-proxy-autoconfig`
content type; `robots.txt` moves as a normal file. Nothing needs a PHP handler.

## Content migration and cutover

1. **PR 1 (prepare, no public change).** Add `web.yaml` (ConfigMap, PVC,
   ReplicationSource, Deployment, `Service/web`), the `volsync-web` consumer in
   `rustfs-config/values.yaml`, `web-alerts.yaml` + promtool tests, and the
   `renovate.json` entry. Merge, let Argo sync, and wait for the pod to become
   Ready and the bucket/secret to reconcile (`volsync-web`).
   Infra directory: add `k8s/webroot-put.sh` (can land before cutover; it only
   touches the pod).
2. **Copy content.** From the workstation:
   `ssh web02 'sudo tar -C /var/www/html --exclude=./index.php --exclude=./.well-known -cf - .' | kubectl -n default exec -i deploy/web -- tar -xf - -C /usr/share/nginx/html`.
   Copy includes the current `kubernetes/contrib.tar.zst`; `index.php` and
   `.well-known` are excluded. Extraction runs as UID 101, so file ownership
   becomes 101:101 while modes/timestamps are preserved. The 2.7 GB stream
   takes a few minutes over the LAN; the pod may be restarted
   (`Recreate`) without harm, re-run the copy if interrupted.
3. **Verify before cutover.** Compare total size and file count with the VM
   (excluding the two excluded entries); check HTTP 200 and listing at `/`,
   `/v/`, `/haos-linux-6.12/`, `/robots.txt`, `/wpad.dat` content type, and a
   few multi-MB files; compare `sha256sum` of `/kubernetes/contrib.tar.zst`
   with the VM's copy. Confirm a restic snapshot appears for `web-data`.
4. **PR 2 (cutover).** In one commit, change `HTTPProxy/somemissing-info`'s
   route service from `somemissing-info` to `web` and remove the `ExternalName`
   `Service/somemissing-info` stanza from `proxy_somemissing_info.yaml`.
   `Service/web` already exists and has endpoints, so the route update needs no
   new Service; Argo prunes the ExternalName Service after applying the markup
   manifest changes. Contour re-resolves endpoints within seconds. Verify
   `curl -sI https://somemissing.info/robots.txt` (no `x-powered-by: PHP`),
   `/v/` listing, `/kubernetes/contrib.tar.zst` checksum, blackbox `up` for
   `somemissing.info`, and `WebUnavailable` green.
5. **Infra directory cutover edit.** Rewrite `k8s/0-upload-contrib.sh` to push
   `contrib.tar.zst` via `webroot-put.sh` (or the equivalent tar pipe) into
   `kubernetes/`; document `webroot-put.sh` as the replacement for
   `scp web02:/var/www/html/…` for ad-hoc files.
6. **Soak.** Leave the VM running, untouched, for at least two weeks (or the
   owner's chosen window). Public traffic is served by the pod; the VM is the
   rollback target.

### Rollback

During the soak, revert PR 2: the HTTPProxy route returns to the
`somemissing-info` `ExternalName` Service (`vmcent74web02.homelab.somemissing.info:80`)
and Contour routes back to the VM (the VM's webroot was never modified). Content additions made only on the PVC
after cutover are not on the VM; copy them back with `kubectl exec … tar -cf -`
| `ssh web02 'sudo tar -xf - -C /var/www/html'` if needed.

## Monitoring and alerts

- Keep `application.blackbox-exporter.yaml`'s `somemissing.info` HTTP
  `http_2xx` probe; it exercises the new backend as soon as the route flips.
- Add `web-alerts.yaml` mirroring `snappymail-alerts.yaml`:
  `WebUnavailable` (`min by (namespace, deployment) (kube_deployment_status_replicas_available{namespace="default", deployment="web"}) < 1`, `for: 10m`),
  `WebRestartLooping` (`max by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total{namespace="default", pod=~"web-.*", container="web"}[30m])) > 2`),
  `WebPVCAlmostFull` (`max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_used_bytes{namespace="default", persistentvolumeclaim="web-data"} / kubelet_volume_stats_capacity_bytes{…}) > 0.8`, `for: 1h`),
  all with `severity: warning`, `release: prom`, and promtool tests in
  `.ci/test/prom-rules/web-alerts.test.yaml`.
- `VolSyncVolumeOutOfSync` already covers `default/web-data` once the
  ReplicationSource exists.

## Decommission (PR 3, after soak)

Cluster repo:

- `application.blackbox-exporter.yaml`: remove the `web.apps.somemissing.info`
  HTTP target, the `dns-web` DNS target and its `web.apps.somemissing.info`
  DNS module (keep `somemissing.info` HTTP probe).
- `prometheus-ext.yaml`: remove
  `vmcent74web02.homelab.somemissing.info:9100` from the `node-exporter` job.

Ansible repo (`~/Documents/workspace/misc/ansible`):

- `lab.yml`: comment out the `web02` host entry (the `centos` group then holds
  only `docker`).
- Delete `vmcent74web02.yml`; remove `web02` from `log_shipping.yaml` and
  `metrics_exporter.yaml` host lists.
- Update docs that mention web02: `docs/hosts.md` (move to Powered off),
  `docs/unattended-upgrades.md`, `docs/libvirt-vms.md`, `docs/piiot.md`,
  `UPGRADE.md`, and the `apb11.sh` comment (Python 3.6 targets: docker only).
  `roles/common/certbot` stays (mail01, nickv.me, vmubthh01 use it).
- NAS (`ssh nas`): `sudo virsh shutdown vmcentweb02`, confirm
  `domstate` is shut off; once the owner is comfortable, undefine the domain and
  remove its disk volume (domain XML is not in this repo; check
  `virsh dominfo`/pool volumes before undefining).

Infra directory (`~/Documents/workspace/infra`) and workstation:

- `router/usr/local/etc/dnsmasq.conf.d/000_base.conf`: remove the
  `cname=web.apps.somemissing.info,…` line and apply/reload dnsmasq on the
  router.
- `docker/99_webhook_txt_dnsimple.sh`: remove the
  `_acme-challenge.web.apps.somemissing.info` entry (and redeploy the webhook
  container if it is still the DNS-01 hook).
- `k8s/docs/outstanding.md` and `k8s/control-plane-rebuild.md`: update
  "web02 serves the contrib tarball" wording to the in-cluster pod/Service
  (same URL).
- Remove the `web02` SSH alias on the workstation (out of repository).

## What is left to the builder

- Pick the `nginxinc/nginx-unprivileged` Alpine tag, confirm it mirrors via
  `.ci/mirror-images.sh`, add `web.yaml` to Renovate `kubernetes.managerFilePatterns`,
  and verify `.ci/validate.sh` passes with the new manifests.
- Write the exact `web-nginx` `default.conf`, verify `autoindex`/`wpad.dat`
  content type and that `/tmp` covers all writable nginx paths under
  `readOnlyRootFilesystem: true` (add emptyDirs if the image writes elsewhere).
- Write `infra/k8s/webroot-put.sh` (and rewrite `0-upload-contrib.sh` to use
  it), handling single files, directories and remote subdirectory creation;
  ensure it works with busybox `tar`/`mkdir` in the pod and exits non-zero on
  failure.
- Execute the content copy, compare size/count/checksums, and record the
  verification commands/results in the implementation notes.
- Write `web-alerts.yaml` + `.ci/test/prom-rules/web-alerts.test.yaml` and run
  `sh .ci/validate-prom-rules.sh`.
- Confirm the `volsync-web` consumer reconciles in rustfs-config and a restic
  snapshot appears for `web-data`.
- The soak length and the final VM disk removal are the owner's call.
