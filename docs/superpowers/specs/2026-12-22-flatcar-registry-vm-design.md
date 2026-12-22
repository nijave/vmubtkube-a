# vmflatregistry01: replace vmcent74docker with a minimal Flatcar registry host

Status: proposed, 2026-12-22.

## Purpose

`vmcent74docker` (172.16.1.128) runs the homelab's private OCI registry plus a
pile of superseded services (legacy Prometheus/cAdvisor, Traefik, webhooks,
Datadog, etc.). Everything except the registry is being thrown out: the
webhooks are not being migrated, and the monitoring stack is superseded by the
cluster's Prometheus/Thanos.

The registry itself stays outside Kubernetes because the cluster nodes, CI
mirrors, and the golden-image build pull from it. Instead of migrating it into
Kubernetes (where CSI bootstrap would depend on the registry it is trying to
start), rebuild `vmcent74docker` as a fresh, minimal **Flatcar Container Linux**
VM that runs only `registry:2` plus a containerized `node-exporter`, with the
existing hostname/IP, certificate, and 38 GiB data volume unchanged.

## Goals

- Replace the AlmaLinux 8 Docker host with a fresh Flatcar Container Linux VM
  on the NAS named `vmflatregistry01` that runs only the registry and a
  containerized node-exporter.
- Keep host metrics working at `vmcent74docker.homelab.somemissing.info:9100`
  via a `node-exporter` container on host networking; no fluent-bit or other
  host agents.
- Keep the client-visible facts identical: `registry.apps.nickv.me` resolves to
  `172.16.1.128`; same hostname (`vmcent74docker.homelab.somemissing.info`); same
  self-signed certificate and key; anonymous pulls/pushes and delete-enabled
  behavior unchanged.
- Reuse the existing 250 GiB `docker-data01` disk (38 GiB registry data, 88
  repositories, 346 tags) with no bulk copy; keep the existing wyng 4-hour
  backup coverage.
- Provision the OS declaratively with Butane/Ignition and rely on Flatcar's
  automatic atomic OS updates and rollback.
- Keep the old VM defined, stopped, and without the data disk as a rollback
  target during the soak; delete it and prune the old Docker data only after
  the soak and verification.
- Remove the old host, services, DNS entries, monitoring targets, Ansible
  hosts/playbooks, stale dnsmasq CNAMEs, and old Docker volumes from active
  configuration.

## Non-goals

- **No webhook migration or replacement.** `webhook-sleep-as-android`,
  `webhook-dyn-dnsimple`, and `webhook-txt-dnsimple` are retired with the old
  VM. See "Webhook and web02 consequences" for the resulting loss of Sleep as
  Android alarms and dynamic-DNS updates.
- **No registry in Kubernetes.** No PVC, VolSync, or in-cluster registry;
  the single VM remains a deliberate single point of failure.
- **No log shipping or other host agents.** No fluent-bit, Datadog,
  Prometheus, or cAdvisor; only the `node-exporter` container for the existing
  node-exporter scrape target. Logs stay in journald/SSH.
- **No TLS rotation or DNS server change.** Reuse the existing certificate,
  key, private CA trust on nodes/CI, DNSimple/Route53 `A` record, and router
  dnsmasq override.
- **No registry image upgrade.** Pin the currently running image digest;
  upgrading `registry:2` is separate follow-up work.
- **No Ansible management of the Flatcar VM.** Existing package-based roles
  do not apply to an immutable Flatcar host; the host is configured by Ignition
  plus a one-time SSH copy of the existing TLS files.
- **No rewrite of historical specs/docs** that describe the old `docker01`
  Thanos tenant. Active cluster policy is unchanged: the PodCIDR remote-write
  rule also serves in-cluster Prometheus/OTel callers; the old Prometheus simply
  stops writing.
- **No changes to the web02 migration design** beyond sequencing (below).

## Anti-goals

- Never reformat, wipe, or replace `docker-data01`; never drop registry content
  or the TLS key/certificate.
- Never change the registry hostname, IP, port, certificate, or data path while
  clients still depend on them.
- Never put the TLS private key in git, Ignition/Butane YAML, world-readable
  files, or command output.
- Never boot the old and new VMs simultaneously with the same MAC/IP, and never
  attach `docker-data01` to both.
- Never mount `docker-data01` at `/var/lib/docker` on the new VM: it contains
  the old Docker root/container metadata, which could resurrect old containers.
  Mount it at a neutral path and bind only the registry data directory into the
  registry container. The new Docker root stays fresh on the OS disk.
- Never remove the router's `address=/registry.apps.nickv.me/172.16.1.128`
  override or the public DNS record; clients must resolve the same way during
  and after the cutover (DNS caching notwithstanding).
- Never run old webhooks on the new VM.
- Never delete the old VM's OS disk or data-disk Docker tree before the soak and
  a verified wyng backup of the new host.

## Current state

- **Host:** `vmcent74docker.homelab.somemissing.info` / `172.16.1.128` (also
  IPv6 `2600:1700:76f0:14b0::dddd:aa42`), AlmaLinux 8.10 (ELevate from CentOS
  7), libvirt domain `vmcentdocker01` on NAS (q35/BIOS, 8 vCPU, 32 GB RAM).
  `/etc/hostname` and `hostname -f` are the full
  `vmcent74docker.homelab.somemissing.info`. Router dnsmasq has
  `address=/registry.apps.nickv.me/172.16.1.128`; OPNsense has a static DHCP
  lease mapping MAC `00:15:5d:00:e2:0a` to `172.16.1.128`, hostname
  `vmcent74docker`. Public DNS `registry.apps.nickv.me` is an `A` record to
  `172.16.1.128` (Route53 mirror in
  `code/configuration/dnsimple/route53_nickv_me.tf`; also DNSimple).
- **Registry container:** `registry:2`, image ID
  `sha256:26b2eb03618e749084668eaff68cff8f81dda12d06ac641be7a6398b82a6f25b`,
  repo digest `registry@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373`.
  Runs with
  `REGISTRY_STORAGE_DELETE_ENABLED=true`,
  `REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt`,
  `REGISTRY_HTTP_TLS_KEY=/certs/registry.key`, `-p 443:5000`,
  `--restart unless-stopped`, journald logging. Bind-mounts
  `/etc/pki/tls/certs/registry.crt` and `/etc/pki/tls/private/registry.key`
  read-only; named volume `registry` is at
  `/var/lib/docker/volumes/registry/_data` (38 GiB, 88 repos, 346 tags).
- **Data disk:** LV `volume-high/docker-data01` (thin in `volume-high/thigh`,
  250 GiB; guest `/dev/sdb1`). Its partition 1 is ext4, filesystem UUID
  `adaa5ca2-6507-4de2-a232-35847a1d0efd`, old mount point `/var/lib/docker`. It
  contains the old Docker root (registry volume plus other dead volumes:
  `prometheus-data` 1.5G, `jellyfin-data2` 3.4G, `selfoss` 35M, etc.). Old VM
  OS disk is LV `volume01/vmcentdocker01` (40 GiB thin in `volume01/vms`).
- **Certificate:** self-signed `CN=registry.apps.nickv.me`, valid 2020-11-21 to
  2030-11-19, SHA-256 fingerprint
  `FF:A1:ED:78:6B:7A:6F:E7:BA:ED:89:D2:A3:AC:24:05:EB:28:73:52:1B:71:90:90:CE:12:94:A2:DC:3D:E1:92`.
  Certificate SHA-256 matches `infra/k8s/registry/registry.crt`; the private key
  exists only on the old VM at `/etc/pki/tls/private/registry.key` (SHA-256
  `824cceaf37bf8e9a8d45273d186e071afd20da51184da762202206292a205203`). Nodes,
  golden image, piiot, CI/release-api configs all trust this certificate; no
  client change is needed.
- **Other old-host services being discarded:** legacy Prometheus (tenant
  `docker01` remote-write), cAdvisor, Traefik on 80/443/8080 (plus unused
  514/601/5170 entrypoints), `webhook-txt-dnsimple`, `webhook-dyn-dnsimple`,
  `webhook-sleep-as-android`, Datadog agent, fluent-bit, the host's packaged
  node_exporter 1.3.1 (replaced by a container), postfix, firewalld, exited
  fluentd, old images/volumes. Root crontab is empty; cron.d selfoss entry is
  commented.
- **Old host references:** `prometheus-ext.yaml` static target
  `vmcent74docker.homelab.somemissing.info:9100` (retained for the new
  node-exporter container); Ansible `lab.yml` host `docker` in `centos`,
  `vmcent74docker.yml`, `log_shipping.yaml`, `metrics_exporter.yaml`,
  `hosts_down.yml`; docs `hosts.md`, `libvirt-vms.md`, `unattended-upgrades.md`,
  `UPGRADE.md`; router CNAMEs `telegraf.apps.somemissing.info`,
  `stats.apps.somemissing.info`, `jellyfin.apps.somemissing.info` and
  `infra/AGENTS.md`; `infra/docker/` start scripts; `backup-topology.md`.
- **Webhooks currently dropped:** `proxy_webhooks.yaml` in `vmubtkube-a` holds
  `Certificate/webhooks-somemissing-info-cert`,
  `HTTPProxy/webhooks-somemissing-info`, and `Service/webhooks` (ExternalName
  to this VM). OPNsense has two custom `dyndns2` accounts using
  `webhooks.somemissing.info` to update `clmb.dyn.nickv.me` and
  `somemissing.info`; `somemissing.info` also has a `freedns` account.
  `clmb.dyn.nickv.me` is the CNAME target for every public homelab alias
  (`*.apps.somemissing.info`, `smtp`, `web`, etc.) and is present as a static
  `A 23.112.30.168` in Route53 (`route53_nickv_me.tf`).
- **Backup:** `/usr/local/bin/lvm-backup` runs `wyng send $(virsh list --all
  --name)` for OS disks and sends every `volume-high/thigh` LV (including
  `docker-data01`) every 4 hours. New domain and LV must use the same name so
  the existing job picks up the OS disk.

## Approaches considered

| Approach | Summary | Trade-offs | Decision |
|---|---|---|---|
| **A. Minimal Flatcar VM, registry + node-exporter** | Fresh immutable Flatcar VM with Docker, one systemd-managed `registry:2` container, and a `node-exporter` container; keep IP/MAC/cert and reattach the existing data disk. | Keeps the registry independent of k8s/CSI bootstrap; no 38 GiB copy; continues wyng backup and node metrics; smallest OS/service surface; auto-updating OS; no package manager or non-container host agents. | **Chosen** |
| B. Minimal Ubuntu 24.04 cloud VM, registry + node-exporter | Same VM/data/cert plan, but Ubuntu + Docker CE + Ansible. | Familiar Ansible and package management; can keep native node_exporter/fluent-bit if wanted. Larger mutable surface, package maintenance, and retains an OS-specific playbook; does not meet "minimal container OS" as directly. | Rejected |
| C. Move registry into Kubernetes | `registry:2` Deployment/StatefulSet on a `zfs-generic-iscsi-csi` PVC + VolSync restic. | Matches app state patterns, but CSI provisioning/nodes/CI need the registry that is being created (bootstrap chicken-and-egg), requires pre-seeding the golden image, copying 38 GiB and a large initial restic upload; turns a simple always-on dependency into k8s coupling. | Rejected |
| D. Strip the existing AlmaLinux VM in place | Remove services from `vmcent74docker` and keep the existing OS. | Fastest initially, but keeps ELevate/Python 3.6 baggage, old Docker data/layout, and years of package drift; not a minimal rebuild. | Rejected |

Fedora CoreOS was also considered for A, but Flatcar ships Docker (matching the
existing `registry:2` run/volume model) with the same Ignition model and a
smaller operational change than pivoting to Podman/Quadlet.

## Decisions

| Area | Choice |
|---|---|
| Hypervisor/domain | New libvirt domain `vmflatregistry01` on NAS (the `vmflatregistry01` name also names the OS LV and wyng volume; the client-facing hostname remains `vmcent74docker.homelab.somemissing.info`), q35 (modeled on `vmcentdocker01`), 2 vCPU, 4 GiB RAM, autostart enabled after cutover. OS disk `volume01/vmflatregistry01`, 20 GiB thin LV, raw. Reuse NIC MAC `00:15:5d:00:e2:0a` so OPNsense keeps the existing `172.16.1.128` static lease. Old domain `vmcentdocker01` stays defined but stopped with autostart off. |
| OS image | Flatcar Container Linux **stable** channel, `flatcar_production_qemu_image.img` (download + verify the release signature, record the exact version/checksum); `qemu-img convert -O raw` into the 20 GiB LV. Flatcar grows the root partition to the disk on first boot. |
| Provisioning | Butane `variant: flatcar`, `version: 1.1.0`, transpiled to Ignition and delivered via libvirt/QEMU fw_cfg (`name=opt/org.flatcar-linux/config,file=/var/lib/libvirt/flatcar/vmflatregistry01/ignition.json`) as in Flatcar's libvirt guide. Store secret-free `registry.bu.yaml` and the provisioning script/runbook under `infra/flatcar/` on the workstation/NAS (like `infra/ubthv01/` and `infra/router/`). Ignition file lives on NAS root-owned, readable by `libvirt-qemu` (`0640`); it contains no private key/certificate. |
| Hostname/network | `/etc/hostname` = `vmcent74docker.homelab.somemissing.info`; DHCP on the `host-lan` host bridge; same MAC/static lease/IP; no static networkd config required. Keep router `address=/registry.apps.nickv.me/172.16.1.128` and all DNS A records unchanged. |
| SSH/access | Flatcar default `core` user (passwordless sudo), authorized key `~/.ssh/vmware.pub` (same key as the existing `docker` alias). Update workstation `~/.ssh/config`: `Host docker` keeps hostname/key but `User core`; remove/refresh stale known_hosts entries for the old host key. No root SSH, no Ansible host entry. |
| Storage | Reattach `volume-high/docker-data01` (whole disk, ext4 partition UUID `adaa5ca2-6507-4de2-a232-35847a1d0efd`) to `vmflatregistry01` as a second virtio-scsi disk. Mount it from Ignition/systemd at `/var/lib/registry-disk` via a `var-lib-registry-disk.mount` unit using `/dev/disk/by-uuid/...`; never put it in `storage.filesystems` (no formatting/wipe). New Docker root remains on the fresh OS disk. Registry container bind-mounts `/var/lib/registry-disk/volumes/registry/_data:/var/lib/registry`. |
| Registry service | Systemd unit `/etc/systemd/system/registry.service` (enabled via Ignition) runs `docker run --name registry --log-driver=journald -p 443:5000`, the same env flags and cert/key binds, and pinned image `registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373`; `Restart=always`, `RestartSec=5s`; requires `docker.service` and `var-lib-registry-disk.mount`; `ConditionPathExists` on the cert and key so boot is safe before the TLS files are copied. No custom registry config map (default registry storage root inside container `/var/lib/registry`). |
| TLS | Reuse the exact existing cert/key. Extract them from the running old VM over SSH into root-only staging on the workstation/NAS before shutdown; after the new VM boots, copy them to `/etc/registry/tls/registry.crt` (0644) and `registry.key` (0600) via stdin (`sudo install`/`tee`, never in a repo, Ignition, or shell argv); then `systemctl start registry`. Keep `/etc/registry/tls` root:root 0700. |
| Updates/reboot | Flatcar stable channel automatic updates enabled; `REBOOT_STRATEGY=reboot` with a low-traffic maintenance window (Sunday 03:00–04:00, matching kured's weekend window; set timezone/window in `/etc/flatcar/update.conf` and verify `locksmithd` uses it). Pin the registry and node-exporter container digests; OS updates remain automatic/atomic with Flatcar's rollback. |
| Firewall/listeners | Flatcar has no firewalld; only SSH 22, Docker-published registry 443, and node-exporter 9100 (via host networking) should listen. No port 80, 8080, 514, 601, 5170, or webhook ports. Docker's iptables rules expose 443 to the LAN like the previous firewalld rule; node-exporter binds `0.0.0.0:9100` on the host network. |
| Host agents | Only a containerized `node-exporter` (`quay.io/prometheus/node-exporter`, pinned digest) via `/etc/systemd/system/node-exporter.service`, `--network host`, `--log-driver=journald`, read-only binds `/proc:/host/proc`, `/sys:/host/sys`, `/:/host:ro,rslave`, flags `--path.procfs=/host/proc --path.sysfs=/host/sys --path.rootfs=/host`; host:9100 serves the existing `prometheus-ext` node-exporter job unchanged. No fluent-bit, Datadog, cAdvisor, Prometheus, or postfix. |
| Backup | Keep existing wyng coverage. New OS LV is `vmflatregistry01` (same as domain name so `virsh list --all --name` picks it up); `docker-data01` remains in `volume-high/thigh`. Verify a post-cutover wyng session records `vmflatregistry01` and `docker-data01` before cleanup. |
| Webhooks/DNS cleanup | Delete `proxy_webhooks.yaml` (Certificate/HTTPProxy/ExternalName Service), disable/delete OPNsense custom `dyndns2` accounts pointing at `webhooks.somemissing.info`, remove the `webhooks` CNAME from DNSimple/Route53 IaC, and delete the TLS secret if cert-manager leaves it behind. Keep `clmb.dyn.nickv.me`, the other CNAMEs, and `registry.apps.nickv.me` records. |
| Secrets | TLS private key only in the old VM, root-only staging, and the new VM's `/etc/registry/tls` (both OS disks covered by wyng). Never commit, never include in Butane/Ignition, never echo. |
| Old VM lifecycle | Cutover shuts down `vmcentdocker01`, detaches `docker-data01` from it, and attaches the disk to `vmflatregistry01`. Old VM remains stopped/defined without the data disk for rollback during a two-week soak (owner can extend/shorten). After soak: destroy old OS LV/domain, prune all old Docker directories on `docker-data01` except the registry data tree, and remove dead scripts/docs. |

### Boot configuration sketch

The secret-free Butane template configures the hostname, `core` SSH key,
directories, mount unit, registry unit, and update settings. The systemd units
created by Ignition are:

`/etc/systemd/system/var-lib-registry-disk.mount`:

```ini
[Unit]
Description=Registry data disk (docker-data01)
Before=local-fs.target

[Mount]
What=/dev/disk/by-uuid/adaa5ca2-6507-4de2-a232-35847a1d0efd
Where=/var/lib/registry-disk
Type=ext4
Options=defaults

[Install]
WantedBy=local-fs.target
```

`/etc/systemd/system/registry.service`:

```ini
[Unit]
Description=Local OCI registry
After=docker.service var-lib-registry-disk.mount
Requires=docker.service var-lib-registry-disk.mount
ConditionPathExists=/etc/registry/tls/registry.crt
ConditionPathExists=/etc/registry/tls/registry.key

[Service]
TimeoutStartSec=0
ExecStartPre=-/usr/bin/docker rm -f registry
ExecStart=/usr/bin/docker run --name registry --log-driver=journald -p 443:5000 -v /var/lib/registry-disk/volumes/registry/_data:/var/lib/registry -v /etc/registry/tls/registry.crt:/certs/registry.crt:ro -v /etc/registry/tls/registry.key:/certs/registry.key:ro -e REGISTRY_STORAGE_DELETE_ENABLED=true -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt -e REGISTRY_HTTP_TLS_KEY=/certs/registry.key registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
ExecStop=/usr/bin/docker stop registry
ExecStopPost=-/usr/bin/docker rm -f registry
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
```

The registry unit is enabled by Ignition and stays inactive until the cert/key
files exist, then `systemctl start registry` starts it. The node-exporter image
is pulled directly from quay.io (not from `registry.apps.nickv.me`) to avoid a
startup dependency on the registry it monitors.

`/etc/systemd/system/node-exporter.service` (pin the node-exporter tag/digest
at build time; this replaces the old host's packaged node_exporter 1.3.1):

```ini
[Unit]
Description=Prometheus node exporter
After=docker.service
Requires=docker.service

[Service]
TimeoutStartSec=0
ExecStartPre=-/usr/bin/docker rm -f node-exporter
ExecStart=/usr/bin/docker run --name node-exporter --network host --log-driver=journald -v /proc:/host/proc:ro -v /sys:/host/sys:ro -v /:/host:ro,rslave quay.io/prometheus/node-exporter:<tag>@sha256:<digest> --path.procfs=/host/proc --path.sysfs=/host/sys --path.rootfs=/host
ExecStop=/usr/bin/docker stop node-exporter
ExecStopPost=-/usr/bin/docker rm -f node-exporter
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
```

Ignition enables all three units. The node-exporter container replaces
the old host's package (version 1.3.1, defaults, no systemd collector); the
existing `prometheus-ext.yaml` target remains
`vmcent74docker.homelab.somemissing.info:9100`, so the scrape config is
unchanged. Metrics reset/relabel as expected for a rebuilt host (new uname,
mountpoint label `/var/lib/registry-disk`, etc.).

## Architecture

```mermaid
flowchart LR
  Clients["k8s nodes, CI mirrors, golden image, piiot"] -->|"HTTPS 443 registry.apps.nickv.me"| Registry["registry.service (Flatcar domain vmflatregistry01)"]
  DNS["Route53 A 172.16.1.128 + router dnsmasq address=..."] -.-> Registry
  Registry -->|"bind ro /etc/registry/tls"| TLS["Existing self-signed cert/key (2030)"]
  Registry -->|"bind /volumes/registry/_data"| Disk[("docker-data01 250G ext4 (wyng 4h)")]
  Registry -->|"journald"| Journal["journalctl / SSH"]
  NodeExp["node-exporter.service (host :9100)"] -->|"scrape node-exporter job"| PromExt["prometheus-ext (monitoring)"]
  NodeExp -->|"host /proc /sys /"| HostHost["Flatcar host metrics"]
  Backup["NAS wyng lvm-backup"] -.-> Disk
```

## Cutover, verification, and rollback

1. **Prepare (no user-visible change).**
   - Download and signature-verify the Flatcar stable image; create
     `volume01/vmflatregistry01` (20 GiB thin raw) and define the new domain
     `vmflatregistry01` with the Flatcar qcow2 config/fw_cfg, same MAC, no data
     disk yet (or boot a disposable/temporary-MAC test instance to validate
     Ignition, SSH, and the units without touching `172.16.1.128`).
   - Write the secret-free Butane template and transpile to Ignition on NAS;
     confirm registry, node-exporter, and mount units are present and enabled.
   - Extract `registry.crt` and `registry.key` from the running old VM over SSH
     into a root-only staging path on NAS/workstation; verify the cert SHA-256
     and fingerprint match the old host and repo copy.
   - Pre-pull `registry:2@sha256:a3d8...` and the pinned node-exporter image if
     testing/pre-staging, and record the old registry catalog/tags for
     comparison (`/v2/_catalog`, tags, a couple of manifest digests).
   - Update the workstation `Host docker` alias to `User core` after cutover
     (or use `ssh core@172.16.1.128`); remove stale known_hosts entry.
2. **Cutover (maintenance window; registry unavailable briefly).**
   - Shut down the old VM cleanly (`virsh shutdown vmcentdocker01`); confirm
     `domstate` is shut off so the data disk is not mounted.
   - Detach `docker-data01` from `vmcentdocker01` (domain XML offline), attach it
     to `vmflatregistry01` as a second disk, and start `vmflatregistry01`.
   - Wait for DHCP to assign `172.16.1.128` (same MAC/static lease), confirm
     Flatcar SSH (`core`) and verify `/dev/disk/by-uuid/...` mounted at
     `/var/lib/registry-disk`.
   - Copy cert/key into `/etc/registry/tls` via SSH stdin with root-only modes;
     `systemctl start registry`; confirm `systemctl is-enabled registry` and
     `docker ps` shows only `registry` and `node-exporter`.
   - Verify from a node/CI path and locally with the trusted cert:
     - `curl --resolve registry.apps.nickv.me:443:172.16.1.128 https://registry.apps.nickv.me/v2/` returns 200 with `Docker-Distribution-Api-Version` (and certificate fingerprint still `FF:A1:ED:78:6B:7A:6F:E7:BA:ED:89:D2:A3:AC:24:05:EB:28:73:52:1B:71:90:90:CE:12:94:A2:DC:3D:E1:92`).
     - `/v2/_catalog` count is 88 and representative tags/manifests match the pre-cutover record; a test push and pull of a small scratch tag succeeds (and deletion works if tested); a `crictl`/containerd pull on a node and a CI mirror run succeed.
     - `docker pull`/`push` from an existing client still trusts the registry without config changes (golden image trust unchanged).
     - Port 443 serves registry; port 9100 serves node-exporter metrics (`curl http://127.0.0.1:9100/metrics` or `node_uname_info`); port 80/old ports closed; SSH works; `findmnt` shows the data disk; `journalctl -u registry -u node-exporter` has no errors.
     - `prometheus-ext` still has the `vmcent74docker.homelab.somemissing.info:9100` node-exporter target and reports `up == 1` plus fresh host metrics after cutover; Thanos remote-write stops for `docker01` with no error loops.
3. **Soak.** Leave `vmcentdocker01` stopped, defined without `docker-data01`,
   and not autostarting. Verify `wyng` records the new OS LV
   (`vmflatregistry01`) and continuing `docker-data01` sessions. Keep old OS
   disk untouched as rollback.
4. **Rollback (during soak).** Stop `vmflatregistry01`, detach
   `docker-data01`, reattach it to `vmcentdocker01`, start `vmcentdocker01`;
   old certificate/OS/container startup script are intact. Registry data written
   after cutover lives on the same data disk and remains visible to the old VM.
   The new OS disk can be discarded; no DNS changes to revert.
5. **Post-soak cleanup.** See below.

## Webhook and web02 consequences (explicitly accepted unless owner says otherwise)

- **Sleep as Android** stops receiving alarm webhook calls; its HA action token
  was already returning 401. No replacement is included.
- **Dynamic DNS for `clmb.dyn.nickv.me` stops updating.** OPNsense's custom
  `dyndns2` accounts call `webhooks.somemissing.info`; once the webhook is gone
  and its OPNsense accounts are removed, the Route53/DNSimple `A 23.112.30.168`
  record becomes static (currently last changed 2024-11-15). Every public homelab
  CNAME depends on it; if the WAN IP changes, update the record manually or add
  a separate updater. `somemissing.info` still has its `freedns` account.
- **web02 certbot sequencing:** until web02's decommission cleanup removes its
  certbot DNS-01 hook, web02 renews `web.apps.somemissing.info` via
  `webhook-txt-dnsimple`. Shutting down the old VM stops that hook; complete the
  web02 cleanup first or accept that the `web.apps` certificate is no longer
  renewed (it expires 2027-02-04 and web02 is already out of the public
  `somemissing.info` path; only legacy probes reference `web.apps`).
- Remove `proxy_webhooks.yaml`, the OPNsense custom DynDNS accounts, the
  `webhooks` CNAME entries in `route53_somemissing_info.tf` /
  `somemissing_info.tf` / `dns_sync.py`, and the `webhooks-somemissing-info-tls`
  secret if left over. Do not remove `clmb.dyn.nickv.me` or unrelated CNAMEs.

## Decommission and repository cleanup (after soak)

### `vmubtkube-a` (this repo)

- Delete `proxy_webhooks.yaml`.
- Keep `prometheus-ext.yaml`'s
  `vmcent74docker.homelab.somemissing.info:9100` node-exporter target unchanged;
  no k8s target edit is needed (the containerized node-exporter preserves it).
- Remove `webhooks-somemissing-info-tls` secret if it survives Certificate
  deletion; no Thanos policy change (PodCIDR remote-write remains for in-cluster
  callers; old Prometheus is gone).
- DNS IaC (`~/Documents/workspace/code/configuration/dnsimple`): remove
  `"webhooks"` from the `somemissing_info_homelab_alias` CNAME sets in
  `route53_somemissing_info.tf` and `somemissing_info.tf` and from
  `tools/dns_sync.py`'s allowed-name list; run plan/apply through the repo's
  normal process. Leave `clmb.dyn` and all other records.

### Ansible repo (`~/Documents/workspace/misc/ansible`)

- `lab.yml`: remove the `docker` host entry from `centos` (web02 remains until
  its own cleanup).
- Delete `vmcent74docker.yml`.
- Remove `docker` from `log_shipping.yaml` (fluent-bit is not migrated) and
  from `metrics_exporter.yaml` (the node-exporter role cannot manage Flatcar;
  the host runs the containerized node-exporter instead; the `prometheus-ext`
  target remains). Also remove it from `hosts_down.yml`.
- Update docs: `docs/hosts.md` (active table/current docker section; note the
  registry is now a Flatcar VM outside Ansible), `docs/libvirt-vms.md`,
  `docs/unattended-upgrades.md`, `UPGRADE.md` (docker/Python 3.6 target notes),
  and any `common/base` host assumptions that mention docker. Do not remove
  web02 entries until its own decommission.
- Keep `files/piiot/registry.apps.nickv.me.crt` unchanged (same certificate).

### Router (`infra/router/`)

- Remove stale CNAMEs `telegraf.apps.somemissing.info` and
  `stats.apps.somemissing.info` from
  `usr/local/etc/dnsmasq.conf.d/auto.conf`, and
  `jellyfin.apps.somemissing.info` from `000_base.conf`. Keep
  `address=/registry.apps.nickv.me/172.16.1.128` and all live CNAMEs. Apply to
  the router and reload dnsmasq through the existing OPNsense workflow.
- Remove the two custom `dyndns2` accounts whose server is
  `webhooks.somemissing.info` (`clmb.dyn.nickv.me`, `somemissing.info`); keep
  the `freedns` account.

### Infra workspace (`~/Documents/workspace/infra`)

- Add `flatcar/` with the secret-free Butane template (`registry.bu.yaml`),
  provisioning script/runbook, and notes on the staging/key-copy procedure.
- `AGENTS.md`: replace `vmcent74docker` Alma/Docker references with the Flatcar
  registry host and updated repo file list.
- `backup-topology.md`: replace the `vmcentdocker01` entry with
  `vmflatregistry01` (20G OS + existing 250G data LV, wyng 4h) and note the old
  data-disk folders are pruned after soak.
- `docker/`: retire the old `4_registry.sh`, Traefik, Prometheus, webhook,
  fluentd, cadvisor, and ping-exporter scripts after soak; keep unrelated
  working-tree changes intact; do not copy any secrets from those scripts into
  the new setup.
- `libvirt-vms.md` and `unattended-upgrades.md` (Ansible docs) as above.

### NAS and old disks (after soak)

- Confirm `vmflatregistry01` has a successful wyng session covering the new OS
  LV and `docker-data01`; then `virsh undefine vmcentdocker01` (without storage
  removal) and explicitly `lvremove` the old OS LV `volume01/vmcentdocker01`
  plus its `.tick/.tock` snapshots after confirming `docker-data01` is detached
  and not referenced. Keep `volume-high/docker-data01`.
- On the new VM, stop registry briefly, delete all old Docker directories/other
  volumes on `/var/lib/registry-disk` except `volumes/registry/_data` (old
  containers/images/layers, `prometheus-data`, `jellyfin-data2`, `selfoss`,
  `kapacitor-data`, `telegraf-certs`, etc.); optionally `fstrim` the mount and
  verify `df`/registry catalog; restart registry and smoke-test.
- Remove old SSH config entries/known_hosts for the decommissioned root user;
  keep `Host docker` pointing at the new Flatcar `core` user.

## What is left to the builder

- Pick and record the exact Flatcar stable release/image version and signature
  verification steps; confirm fw_cfg delivery via libvirt on the NAS (q35,
  acpi enabled) and root auto-grow to 20 GiB. Verify the existing `docker-data01`
  ext4 disk mounts read-write at `/var/lib/registry-disk` by UUID and that no
  Ignition filesystem entry could format it.
- Write `infra/flatcar/registry.bu.yaml` (secret-free) and the provisioning
  script/runbook (`vmflatregistry01` domain XML/virt-install invocation, Ignition
  path, first-boot checks, key-copy procedure, SSH known_hosts cleanup). Include
  the pinned node-exporter image/tag/digest and its systemd unit; verify the
  existing `prometheus-ext` scrape target (`:9100`) reports `up == 1` and host
  metrics (node_uname_info, CPU/memory/filesystem/network) after cutover.
- Decide whether to stage a temporary-MAC boot to validate Ignition/units and
  pre-pull the pinned registry and node-exporter images before the maintenance
  window; record the exact pre-cutover catalog/tag/manifest baseline.
- Execute cutover with the key/cert extraction, disk detach/attach, and all
  verification checks above; record the commands/results in the implementation
  notes. Do not commit any TLS private key or secret.
- Confirm the accepted webhook/web02 consequences, especially static
  `clmb.dyn.nickv.me` and web02 certbot renewal timing, before running cleanup
  commits. Coordinate the `proxy_webhooks.yaml`/DNS/OPNsense removal with the
  web02 decommission cleanup if web02 renewal must remain functional until then.
- Land the cleanup changes in their repositories (this repo, Ansible, DNS IaC,
  router files, infra docs) after cutover; wait the soak; remove the old VM OS
  LV, prune old Docker data, verify wyng sessions, and re-run registry pull/push
  smoke tests after each cleanup step.
- The soak duration and final old-VM disk deletion remain the owner's call.
