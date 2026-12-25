---
name: gluetun-fork-for-userns
description: "gluetun fork history: previously removed the unconditional /dev/net/tun check for hostUsers:false; retired 2026-10 in favor of upstream gluetun"
metadata: 
  node_type: memory
  type: project
  originSessionId: f172211b-5ef8-4420-bf69-3fb2d3bb7b61
---

Historically, the repo's gluetun pods ran a forked image at `registry.apps.nickv.me/qdm12/gluetun:latest` (mirror of a local patch). The patch removed gluetun's unconditional `tun.Check`/`tun.Create` on `/dev/net/tun` in `cmd/gluetun/main.go`, which fails with `operation not permitted` when the pod has `hostUsers: false` because mknod of device nodes is forbidden inside an unprivileged user namespace.

**Why:** Wants kernel-mode WireGuard (`WIREGUARD_IMPLEMENTATION=kernelspace`) running inside a userns-isolated pod. Kernel WG goes through netlink (`setupKernelSpace` in `internal/wireguard/run.go`) and never opens the TUN device, but upstream gluetun's main.go forces the check regardless of VPN backend. The standard bind-mount-from-host workaround would defeat the userns isolation goal.

**Update (2026-10):** the fork is retired and no repo manifest uses it. The
deluge and rtorrent pods run upstream `ghcr.io/qdm12/gluetun:v3.41.3` with
`hostUsers` left at the default (`true`): their NFS media mounts rule out user
namespaces, and upstream gluetun >= v3.41 no longer needs `/dev/net/tun` for
kernel-mode WireGuard. Keep this note as fallback history only; if a future
manifest reintroduces `hostUsers: false`, the unconditional TUN check problem
and the forked image remain an option. Grant `NET_ADMIN` (and `NET_RAW` for
ICMP/healthchecks) either way. Related: [[private-registry-nickv]].
