# Enroll the Thanos stack in Istio ambient — design

Status: proposed, 2026-12-21.

## Purpose

Extend the existing Istio 1.32.2 ambient enrollment on `vmubtkube-a` to
the complete `thanos` namespace stack managed by ArgoCD: `thanos-query`,
`thanos-receive-router`, the five `thanos-receive-ingestor-default`
pods, `thanos-store`, `thanos-compact`, `thanos-receive-controller`, and
the two Helm-managed memcached caches (`caching-bucket` and
`index-cache`). Today no `thanos` pod carries the ambient label, the
namespace has no NetworkPolicy, and there are no Istio policies for it.
The stack has dedicated ServiceAccounts, but its intra-stack gRPC and
memcached traffic is plaintext and has no L4 identity allowlist.

The design uses pod-level enrollment only (never a namespace label),
keeps the monitoring and external callers unmeshed, pre-stages complete
ALLOW AuthorizationPolicies as the primary allowlist for internal L4
traffic and source-specific Calico NetworkPolicies limited to gaps Istio
cannot enforce (link-local probes, HBONE outer `15008`, and unmeshed or
plaintext boundary/metrics clients), and enrolls workloads in dependency
order so every meshed-to-meshed flow uses HBONE with a principal rule
and every remaining plaintext flow has an explicit narrow rule. This
follows the cluster's "Policy selection guidance" in
`docs/istio-ambient-runbook.md`.

## Goals

- Enroll all pods in namespace `thanos` with pod-level
  `istio.io/dataplane-mode: ambient`:
  - `thanos-query` Deployment (2 replicas today, HPA-controlled)
  - `thanos-receive-router` Deployment (2 replicas today, HPA 2–10)
  - `thanos-receive-ingestor-default` StatefulSet (5 replicas)
  - `thanos-store` StatefulSet (2 replicas)
  - `thanos-compact` StatefulSet (1 replica)
  - `thanos-receive-controller` Deployment (1 replica)
  - `caching-bucket-memcached` Deployment (1 replica, Helm release
    `caching-bucket`)
  - `index-cache-memcached` Deployment (1 replica, Helm release
    `index-cache`)
- Use the existing dedicated ServiceAccounts as SPIFFE identities:
  `cluster.local/ns/thanos/sa/thanos-query`,
  `.../sa/thanos-receive-router`, `.../sa/thanos-receive-ingestor`,
  `.../sa/thanos-store`, `.../sa/thanos-compact`,
  `.../sa/thanos-receive-controller`,
  `.../sa/caching-bucket-memcached`, and
  `.../sa/index-cache-memcached`.
- Set `automountServiceAccountToken: false` on the Thanos pods that do
  not call the Kubernetes API (`query`, `router`, `ingestor`, `store`,
  `compact`); keep the receive-controller's token because it watches
  StatefulSets/pods and writes `ConfigMap/thanos-receive-generated`; the
  memcached chart already sets `automountServiceAccountToken: false`.
- Add source-specific Kubernetes NetworkPolicies in
  `thanos/networkpolicies.yaml` for every workload. Each policy selects
  only ambient-labeled pods (`istio.io/dataplane-mode: ambient` plus
  workload labels) so it activates only when that workload is enrolled,
  and covers only the gaps Istio cannot enforce: kubelet probe SNAT
  `169.254.7.127/32` on probe ports, HBONE outer TCP `15008` from
  intended internal peers, and unmeshed/plaintext boundary/metrics
  clients (query `9090`/router `19291` PodCIDR; monitoring Prometheus
  metrics). Do not duplicate internal `10901`/`11211` allowlists in
  Calico.
- Add complete L4 `AuthorizationPolicy` ALLOW allowlists in
  `thanos/istio-authorizationpolicies.yaml`:
  - mesh-authenticated principal rules for internal flows:
    query → store/ingestor gRPC `10901`;
    router → ingestor gRPC `10901`;
    store → each memcached `11211`;
  - explicit `source.ipBlocks: 192.168.224.0/20` rules for the plaintext
    ports read by unmeshed monitoring/external callers:
    query HTTP `9090`, router remote-write `19291` and metrics `10902`,
    store/compact/ingestor metrics `10902`, receive-controller metrics
    `8080`, memcached exporter metrics `9150`.
- Preserve every current flow:
  - Prometheus remote write from `prom-kp-prometheus`,
    `prometheus-ext`, and `otel-agent-trace-connector`;
  - external tenant `docker01` remote write through
    `prom-remote-write.k8s.somemissing.info:19291`;
  - Grafana's Thanos datasource and direct LAN `thanos-query:9090`
    access;
  - Prometheus ServiceMonitor/PodMonitor scraping of query, router,
    ingestors, store, compact, receive-controller, and both memcached
    caches;
  - Thanos query reads from store and ingestors, router forwarding writes
    to ingestors (replication factor 3), store caching/index-cache
    connections to memcached, S3 access to the NAS endpoint, tracing to
    the central OTel collector, and receive-controller API writes.
- Follow the cluster "Policy selection guidance" and exposure defaults:
  keep internal Thanos listeners plaintext/no-auth and rely on Istio
  `AuthorizationPolicy` for L4 identity/access control; do not add new
  ad-hoc ClusterIP, pod-IP, or unmanaged-hostname exposure. Existing
  direct LAN `thanos-query` ClusterIP access and the plaintext
  `prom-remote-write.k8s.somemissing.info` endpoint predate the current
  external-dns/TLS/auth defaults; preserve them only as legacy boundary
  flows during this mesh work and record the migration to external-dns
  hostnames (`k8s` local; `apps` internet defaulting to the mTLS pattern
  plus a matching dnsimple CNAME), cert-manager Let's Encrypt TLS, and
  authentication (unless explicitly public) as follow-up in the runbook.
- Roll out in staged PRs, one PR per phase, verifying live traffic after
  each merge, then audit and update
  `docs/istio-ambient-runbook.md`.

## Non-goals

- Do not enroll the `monitoring` namespace or any monitoring pod:
  `prom-kp-prometheus`, `prometheus-ext`, `prom-grafana`,
  `otel-agent-trace-connector`, the OTel collectors, or the Prometheus
  Operator. Do not enroll the external `docker01` host.
- Do not enroll namespaces `default`, `projectcontour`, `immich`,
  `weknora`, or any other namespace; do not modify their existing
  Istio policies.
- Do not add waypoints, Gateway API CRDs, L7 policy,
  `RequestAuthentication`, `PeerAuthentication: STRICT`, sidecar mode,
  or an Istio ingress gateway/HTTPProxy for Thanos.
- Do not change Thanos flags, image tags, tenant headers, replication
  factor, retention, object storage, tracing config, HPA/PDB, Service
  definitions, ServiceMonitors/PodMonitors, or alert rules.
- Do not change Calico Felix configuration (`workloadSourceSpoofing`,
  IPIP/natOutgoing), IP pools, node tunnel addresses, or Kubernetes
  Service types.
- Do not create new ServiceAccounts or RBAC. Do not add egress policy;
  egress remains unrestricted as elsewhere in this repository.
- Do not add external-dns hostnames, cert-manager TLS/authentication,
  authentication/TLS to the remote-write endpoint, or move
  query/remote-write behind Contour in this work. The existing direct
  query ClusterIP access and plaintext remote-write endpoint are
  pre-existing legacy boundary flows preserved during mesh enrollment
  only; do not add any new ad-hoc ClusterIP, pod-IP, or unmanaged
  hostname exposure, and record the TLS/auth/external-dns migration as
  follow-up in the runbook.

## Anti-goals

- Never apply an ALLOW `AuthorizationPolicy` to a Thanos pod before its
  NetworkPolicy and complete principal/ipBlock rules are staged: an ALLOW
  policy denies every unmatched request, including plaintext
  connections from unmeshed sources, which carry no principal.
- Never duplicate an internal workload-port allowlist (`10901`, `11211`)
  in Calico `NetworkPolicy`: `AuthorizationPolicy` principal rules are
  the primary allowlist for ambient peers, and Calico `NetworkPolicy` is
  limited to probes, outer `15008`, and unmeshed/plaintext boundary or
  metrics clients. Calico must not allow inner `10901`/`11211` for
  ambient peers; keep `15008` attached only to rules whose source
  selector is an intended meshed peer and whose destination selector
  requires the ambient label; never add a `from`-less or open `15008`
  rule.
- Never put an `ipBlock` rule on the internal gRPC port `10901` or on
  memcached `11211`: those ports must require workload principals so
  plaintext/wrong-identity clients are rejected even when NetworkPolicy
  labels are matched.
- Never use bare Pods for probes that reuse workload labels (controllers
  such as the Envoy DaemonSet or Thanos StatefulSets could adopt them);
  use short-lived Job-owned pods with a never-true readinessGate,
  `automountServiceAccountToken: false`, a bounded deadline, and explicit
  cleanup. Never print or persist client keys, tokens, or Secret values.
- Never revert an earlier enrollment PR while a later one is live;
  rollback order is strict reverse dependency order (see Rollout and
  rollback).
- Never claim a policy denial from connect latency or a successful TCP
  connect (`time_connect`); ambient outbound accepts the local TCP
  connection before the destination policy check. The authoritative
  ambient denial signal is the destination ztunnel
  `allow policies exist, but none allowed` log line, with the source
  identity/port recorded. NetworkPolicy/Calico denials happen before
  ztunnel and produce no ztunnel denial log; record the denying layer.

## Constraints and current state (2026-12-21)

### Cluster and CNI facts

- Kubernetes `v1.37.3`, 8 nodes (`vmubtkube-a01`..`a03`, `a20`..`a24`),
  IPv4 single-stack. Calico `3.33.1` from the Tigera operator with
  `bpfEnabled: false`; IPPool `default-ipv4-ippool`:
  `cidr: 192.168.224.0/20`, `ipipMode: Always`, `natOutgoing: true`,
  `vxlanMode: Never`, `blockSize: 26`, `allowedUses: [Workload, Tunnel]`.
- Calico node IPIP tunnel addresses (annotation
  `projectcalico.org/IPv4IPIPTunnelAddr`, all inside the PodCIDR):
  `a01 192.168.228.64`, `a02 192.168.225.192`,
  `a03 192.168.224.64`, `a20 192.168.231.192`,
  `a21 192.168.237.192`, `a22 192.168.230.128`,
  `a23 192.168.226.128`, `a24 192.168.232.128`.
- External clients reach LAN-routable ClusterIP Services through BGP
  and are **SNATed to the ingress node's Calico IPIP tunnel address**,
  not preserved as the external host IP. Observed directly: the
  `docker01` Prometheus container (`172.17.0.6` inside the docker
  bridge; host `vmcent74docker.homelab.somemissing.info` =
  `172.16.1.128`) has an established socket to Service `192.168.212.175:19291`,
  and the two router pods see that connection from
  `192.168.231.192:8758` (node `vmubtkube-a20`'s IPIP tunnel address).
  A `source.ipBlocks`/NetworkPolicy CIDR of `192.168.224.0/20`
  therefore matches both cluster pods and SNATed external clients.
- Istio `1.32.2` ambient control plane is already installed in
  `istio-system` (`istio-base`, `istiod`, `istio-cni`, `ztunnel`);
  pod-level enrollment is the established pattern. Nodes run
  `ztunnel`/`istio-cni-node`; Calico is chained with Istio CNI
  (`10-calico.conflist`). Existing ambient workloads do not include any
  Thanos pod.
- Existing AuthorizationPolicy form in this repo: `security.istio.io/v1`,
  `action: ALLOW`, workload selector labels, `source.principals`
  (`cluster.local/ns/<ns>/sa/<sa>`) and port matching against workload
  container ports (not Service ports). Pre-staged ALLOW policies show
  `ZtunnelAccepted=True` and are inert until the selected pod is
  ambient.
- Cluster policy and exposure defaults updated 2026-12-21
  (`docs/istio-ambient-runbook.md` "Policy selection guidance",
  `README.md` "DNS zones and TLS"): prefer Istio `AuthorizationPolicy`
  over Calico `NetworkPolicy` whenever Istio can enforce the rule; do
  not duplicate application-level allowlists in Calico; use Calico only
  for link-local probes, HBONE outer `15008`, or unmeshed/plaintext
  boundary clients with no SPIFFE identity. Keep internal listeners
  plaintext/no-auth when the vendor permits and rely on Istio L4
  identity. External/mixed traffic should use external-dns-managed
  hostnames (`k8s.somemissing.info` for local; `apps.somemissing.info`
  for internet, defaulting to the Contour mTLS pattern and requiring a
  matching CNAME in `~/Documents/workspace/code/configuration/dnsimple`),
  cert-manager Let's Encrypt server TLS, and authentication unless
  explicitly public; do not expose via ad-hoc ClusterIPs, pod IPs, or
  unmanaged hostnames.

### Thanos workloads, identities, and ports

All workloads are in namespace `thanos`, managed by the `thanos` ArgoCD
Application (`application.thanos.yaml`, source path `thanos/`, prune
and selfHeal enabled) except the two memcached Deployments, which are
separate ArgoCD Helm Applications:

| Workload | Kind / replicas today | ServiceAccount | Workload ports | Probes (kubelet) | Current automount |
|---|---|---|---|---|---|
| `thanos-query` | Deployment / 2 (HPA) | `thanos-query` | `10901` gRPC, `9090` HTTP | HTTP `/‑/ready`, `/-/healthy` on `9090` | default true (field unset) |
| `thanos-receive-router` | Deployment / 2 (HPA 2–10) | `thanos-receive-router` | `10901` gRPC, `10902` HTTP, `19291` remote-write | HTTP on `10902` | default true |
| `thanos-receive-ingestor-default` | StatefulSet / 5 | `thanos-receive-ingestor` | `10901` gRPC, `10902` HTTP, `19291` remote-write/stats | startup/readiness/liveness HTTP on `10902` | default true |
| `thanos-store` | StatefulSet / 2 (HPA 2–5) | `thanos-store` | `10901` gRPC, `10902` HTTP | HTTP on `10902` | default true |
| `thanos-compact` | StatefulSet / 1 | `thanos-compact` | `10902` HTTP | HTTP on `10902` | default true |
| `thanos-receive-controller` | Deployment / 1 | `thanos-receive-controller` | `8080` internal HTTP | none | default true (API client) |
| `caching-bucket-memcached` | Deployment / 1 (Helm) | `caching-bucket-memcached` | `11211` memcached, `9150` exporter | TCP `11211`, HTTP `9150` | `false` (chart) |
| `index-cache-memcached` | Deployment / 1 (Helm) | `index-cache-memcached` | `11211` memcached, `9150` exporter | TCP `11211`, HTTP `9150` | `false` (chart) |

Service facts:

- `thanos-query` Service: ClusterIP ports `10901`→`10901` (gRPC),
  `9090`→`9090` (HTTP).
- `thanos-receive-router` Service: ClusterIP ports `10901`, `10902`,
  `19291`, and `80`→`19291`; annotation
  `external-dns.kubernetes.io/hostname: prom-remote-write.k8s.somemissing.info`.
  NetworkPolicy and AuthorizationPolicy ports are the container/workload
  port `19291`, so both Service ports `80` and `19291` map to the same
  policy rule.
- `thanos-receive-ingestor-default`, `thanos-store`, `thanos-compact`
  are headless Services exposing their HTTP/gRPC ports. The ingestor
  Service also exposes `19291`, but no production client calls it; the
  TSDB stats API is documented for ad-hoc `port-forward` diagnostics
  only (`docs/thanos-receive-memory-optimization.md`).
- `caching-bucket-memcached` and `index-cache-memcached` are headless
  Services on `11211`; their `*-metrics` Services expose `9150`; the
  memcached Helm chart renders ServiceMonitors with label `release: prom`.
- No HTTPProxy/Contour route exists for Thanos. ClusterIP service IPs
  are routable from the LAN through BGP; `prom-remote-write.k8s.somemissing.info`
  resolves to the router Service ClusterIP. Direct `thanos-query`
  ClusterIP access from the workstation is documented in
  `docs/thanos-receive-memory-optimization.md`.

Pod/container label selectors (all in namespace `thanos`):

- query: `app.kubernetes.io/component: query-layer`,
  `app.kubernetes.io/instance: thanos-query`,
  `app.kubernetes.io/name: thanos-query`
- router: `app.kubernetes.io/component: thanos-receive-router`,
  `app.kubernetes.io/instance: thanos-receive`,
  `app.kubernetes.io/name: thanos-receive`
- ingestor: `app.kubernetes.io/component: database-write-hashring`,
  `app.kubernetes.io/instance: thanos-receive-ingestor-default`,
  `app.kubernetes.io/name: thanos-receive`
- store: `app.kubernetes.io/component: object-store-gateway`,
  `app.kubernetes.io/instance: thanos-store`,
  `app.kubernetes.io/name: thanos-store`
- compact: `app.kubernetes.io/component: database-compactor`,
  `app.kubernetes.io/instance: thanos-compact`,
  `app.kubernetes.io/name: thanos-compact`
- receive-controller: `app.kubernetes.io/name: thanos-receive-controller`
- memcached: `app.kubernetes.io/name: memcached` plus
  `app.kubernetes.io/instance: caching-bucket` or `instance: index-cache`

Helm chart facts: `application.thanos-caching-bucket.yaml` and
`application.thanos-index-cache.yaml` use `registry-1.docker.io/cloudpirates`
chart `memcached` `0.14.15`, release names `caching-bucket` and
`index-cache`. Chart `0.14.15` exposes `podLabels` (verified from
`helm show values`), creates the per-release ServiceAccount, sets
`automountServiceAccountToken: false` default, and renders the metrics
ServiceMonitor with `release: prom`.

### Observed traffic flows

| Flow | Sources | Destination workload port | Current transport | Notes |
|---|---|---|---|---|
| Thanos query read | `thanos-query` pods | store `10901`, ingestors `10901` | plaintext gRPC | Query logs show 5 ingestor + 2 store established connections per replica |
| Router write fan-out | `thanos-receive-router` pods | ingestors `10901` | plaintext gRPC | Router has established connections to all 5 ingestors; replication factor 3 configured on router |
| Receive peer traffic | none observed | ingestor `10901` | — | Ingestor pods have no peer connections (only outbound OTel); router performs fan-out. No self rule planned; verify before PR 4 |
| Store cache/index cache | `thanos-store` pods | each memcached `11211` | plaintext memcached | ~157–184 established connections per store to both caches; no other memcached clients |
| Object storage | store, compact, ingestors | `nas.apps.somemissing.info:9001` | S3 over HTTP (`insecure: true`; external/unmeshed) | Outbound only; egress unrestricted |
| Tracing | query, router, ingestors, store, compact | `otel-collector.k8s.somemissing.info:4317` → ClusterIP `192.168.216.88` (monitoring, unmeshed) | gRPC/OTLP | Outbound only; destination unmeshed, passthrough |
| Prometheus scrapes | `prom-kp-prometheus` pods (`app.kubernetes.io/name: prometheus`, namespace `monitoring`) | query `9090`; router/ingestor/store/compact `10902`; controller `8080`; memcached `9150` | plaintext HTTP | `prom-kp-prometheus` selects `release: prom` ServiceMonitors/PodMonitor; `prometheus-ext` has no Thanos scrape configs but shares the `app.kubernetes.io/name: prometheus` label |
| Query API (Grafana) | `prom-grafana` pod (`app.kubernetes.io/name: grafana`, namespace `monitoring`) | query `9090` | plaintext HTTP | Datasource URL `http://thanos-query.thanos.svc.cluster.local.:9090` |
| Query API (direct LAN) | workstation/LAN clients | query `9090` | plaintext HTTP via ClusterIP | Documented in `docs/thanos-receive-memory-optimization.md`; external traffic SNATed into PodCIDR node tunnel address |
| Remote write `vmubtkube-a` | `prom-kp-prometheus-*` (2 pods, pod IPs `192.168.230.208`, `192.168.232.177`) | router `19291` | plaintext HTTP | tenant header `THANOS-TENANT: vmubtkube-a` |
| Remote write `ext` | `prometheus-ext-*` (2 pods, `192.168.237.194`, `192.168.232.158`) | router `19291` | plaintext HTTP | tenant `ext` |
| Remote write OTel connector | `otel-agent-trace-connector-*` (2 pods, `192.168.232.178`, `192.168.237.238`) | router `19291` | plaintext HTTP | metrics exporter; no auth header |
| Remote write `docker01` | external docker host `vmcent74docker` (`172.16.1.128`; container `172.17.0.6`) | router `19291` | plaintext HTTP via ClusterIP, SNATed to node IPIP tunnel address | Observed source `192.168.231.192:8758` on router; tenant `docker01`; Service also exposes port 80→19291 |
| Query gRPC / router gRPC inbound | none observed | query/router `10901` | — | No established inbound clients; do not allow in policy. Audit again before enrollment |
| Ingestor stats/remote-write `19291` | no production clients; only ad-hoc port-forward | ingestor `19291` | plaintext | No ingress allow rule (network clients denied); ad-hoc `kubectl port-forward` via kubelet bypasses NetworkPolicy/ambient policy, so diagnostics remain available; document in runbook |

Unmeshed remote-write source facts (all sent to
`http://thanos-receive-router.thanos.svc.cluster.local.:19291/api/v1/receive`,
except docker01 via `http://prom-remote-write.k8s.somemissing.info:19291/api/v1/receive`):

- `prom-kp-prometheus` (kube-prometheus-stack, 2 replicas): remote write
  tenant `vmubtkube-a`, headers `THANOS-TENANT: vmubtkube-a`.
- `prometheus-ext` (Prometheus CR `ext`, 2 replicas): tenant `ext`.
- `otel-agent-trace-connector` (2 replicas): Prometheus remote-write
  exporter, endpoint `thanos-receive-router.thanos.svc.cluster.local:19291`.
- external `docker01` Prometheus container on `vmcent74docker`:
  tenant `docker01`; container network `172.17.0.6` → host
  `172.16.1.128` → cluster node IPIP SNAT `192.168.231.192`.

## Approaches considered

| Approach | What changes | Trade-offs | Decision |
|---|---|---|---|
| **A. Enroll all `thanos` workloads including both memcached caches; keep monitoring/external unmeshed; stage policies first** | Pod labels on 8 workload kinds, existing SAs, source-specific NetworkPolicies, ALLOW policies with principal rules for internal HBONE and PodCIDR ipBlocks only for plaintext boundary/metrics ports; PRs in dependency order. | Complete stack coverage; leaves monitoring/external callers on explicit ipBlock allowances (needed because they are unmeshed and external traffic is SNATed inside PodCIDR); no changes to monitoring/control plane. | **Chosen** |
| B. Enroll only query/router/store/ingestors; leave compact, controller, and memcached unmeshed | Smaller blast radius; fewer pods in mesh. | Store-to-memcached stays plaintext; compact/controller have no identity; incomplete stack and misses cache isolation. | Rejected |
| C. Also enroll Prometheus, Grafana, and otel-agent-trace-connector to replace plaintext ipBlocks with principals | Full mesh identity across Thanos and monitoring clients. | Expands scope to monitoring namespace/control plane, affects all scrapes/remote writes and Grafana, requires its own staging and rollback; external `docker01` still cannot join mesh and would still need a boundary rule. | Rejected for this phase; follow-up |
| D. Namespace-level ambient label on `thanos` | One label enrolls all pods in namespace. | Enrolls any future/job pod automatically and removes per-workload rollout control; conflicts with repo pattern of pod-level enrollment and staged blast radius. | Rejected |
| E. Sidecar mode instead of ambient | Istio sidecars injected into Thanos pods. | Not the established repo architecture; requires pod restarts and different policy/probe behavior; ambient ztunnel already deployed. | Rejected |
| F. Keep Thanos unmeshed | No changes. | No L4 workload identity or allowlists; intra-stack plaintext remains; does not meet goal. | Rejected |

## Decisions

| Area | Choice |
|---|---|
| Enrollment scope | Pod-level `istio.io/dataplane-mode: ambient` on all eight Thanos workload templates in the `thanos` namespace (query, router, ingestor, store, compact, receive-controller, and both memcached Deployments via chart `podLabels`). No namespace label; no other namespace or monitoring pod enrolled. |
| ServiceAccounts and token posture | Reuse existing ServiceAccounts (no new SAs/RBAC). Add `automountServiceAccountToken: false` to query/router/ingestor/store/compact pod templates while enrolling; keep `thanos-receive-controller` token (API watch/ConfigMap writer). Memcached chart already has `automountServiceAccountToken: false`; chart ServiceAccount names stay `caching-bucket-memcached` / `index-cache-memcached`. |
| Policy files and ownership | Create `thanos/networkpolicies.yaml` and `thanos/istio-authorizationpolicies.yaml`. They live under the existing `thanos/` ArgoCD Application path, use namespace `thanos`, and require no Application change. |
| NetworkPolicy shape | One `NetworkPolicy` per workload selector; every `podSelector` includes workload labels plus `istio.io/dataplane-mode: ambient`, so a pre-staged policy applies only to enrolled pods. Ingress only (`policyTypes: [Ingress]`), no egress restriction, no from-less rules. Cover only Calico gaps: `ipBlock 169.254.7.127/32` on probe ports; HBONE outer TCP `15008` from source-specific internal peer `podSelector`s (query/router → store/ingestor, store → memcached); unmeshed/plaintext boundary/metrics clients (`ipBlock 192.168.224.0/20` on query `9090` and router `19291`; monitoring namespace + `app.kubernetes.io/name: prometheus` on metrics `10902`/`8080`/`9150`). Do not put inner `10901`/`11211` in NetworkPolicy; AuthorizationPolicy principals enforce those. |
| AuthorizationPolicy shape | One ALLOW policy per workload and the primary allowlist for internal ambient L4 traffic: `thanos-query-allow`, `thanos-receive-router-allow`, `thanos-store-allow`, `thanos-compact-allow`, `thanos-receive-controller-allow`, `thanos-receive-ingestor-default-allow`, `thanos-caching-bucket-memcached-allow`, `thanos-index-cache-memcached-allow`. Principal rules on `10901`/`11211` only; PodCIDR ipBlock rules on plaintext boundary/metrics ports only (`9090`, `19291`, `10902`, `8080`, `9150`). No ipBlock on `10901` or `11211`. No PeerAuthentication/RequestAuthentication. |
| Query/router plaintext boundary | Preserve current boundary traffic during migration only. External LAN clients (Grafana is in-cluster; direct workstation/ClusterIP query and docker01 remote write) are SNATed to a node Calico IPIP tunnel address inside `192.168.224.0/20`, so plaintext query `9090` and router `19291` (and metrics `10902` in authz) use `source.ipBlocks: 192.168.224.0/20`; query/router NetworkPolicy allows the same PodCIDR only on those boundary ports as an unmeshed/plaintext-client gap. Current direct query ClusterIP access and plaintext remote-write are pre-existing legacy flows, not new exposure; under current Policy selection guidance they should move to external-dns-managed hostnames with TLS/auth. That migration is follow-up outside this mesh work; do not broaden this boundary. |
| Metrics scraping | Unmeshed `prom-kp-prometheus` (and the shared-label `prometheus-ext`) stay on plaintext. NetworkPolicy allows only monitoring pods labeled `app.kubernetes.io/name: prometheus` to metrics ports (`10902`, `8080`, `9150`); AuthorizationPolicy allows those read-only ports via `source.ipBlocks: 192.168.224.0/20`. This matches the CNPG default pattern and the Policy selection guidance gap for unmeshed plaintext clients with no SPIFFE identity: NetworkPolicy is the source gate, AuthorizationPolicy's ipBlock is the explicit unmeshed exception. Leave all compactor metrics ports unchanged. |
| Internal identities and ports | Internal Thanos listeners stay plaintext/no-auth (vendor protocol design; no application TLS/API keys added) and rely on Istio `AuthorizationPolicy` as the primary L4 allowlist: `principal cluster.local/ns/thanos/sa/thanos-query` → store/ingestor `10901`; `principal cluster.local/ns/thanos/sa/thanos-receive-router` → ingestor `10901`; `principal cluster.local/ns/thanos/sa/thanos-store` → both memcached `11211`. `thanos-query` has no inbound gRPC rule; router has no inbound gRPC rule; ingestors have no peer/self rule unless PR 4 pre-check detects peer traffic (stop and amend rather than broadening). |
| Ingestor `19291` | No inbound NetworkPolicy or AuthorizationPolicy rule, so network clients on `19291` are denied. Remote write reaches router, not ingestor; ad-hoc `kubectl port-forward` goes via kubelet/CRI and bypasses NetworkPolicy and ambient policy, so TSDB stats diagnostics remain available. Document this in the runbook; do not add a plaintext allow rule on a write/stats port. |
| Kubelet probes | Link-local SNAT `169.254.7.127/32` ingress rules on each NetworkPolicy for `9090` (query), `10902` (router/ingestor/store/compact), `8080` (controller), and `11211`+`9150` (both memcached). Probes bypass Istio AuthorizationPolicy but not Calico NetworkPolicy. |
| Chart changes | Add `podLabels: {istio.io/dataplane-mode: ambient}` under `valuesObject` in `application.thanos-caching-bucket.yaml` and `application.thanos-index-cache.yaml`; leave chart versions, serviceAccount config, resources, ServiceMonitor labels, and release names unchanged. |
| Staged rollout | PR 1 pre-stages all policies; NetworkPolicies select only ambient-labeled pods, so they are inert until enrollment, and AuthorizationPolicies are inert until the selected pod is ambient. PR 2 enrolls `thanos-query` + `thanos-receive-router` (their boundary/metrics/probe NetworkPolicies activate; outbound to unmeshed store/ingestors remains plaintext). PR 3 enrolls store + compact + receive-controller: new ambient store pods selected by NetworkPolicy allow only query `15008` plus metrics/probes; old unmeshed store pods stay unselected and accept query plaintext until replaced. PR 4 enrolls the ingestor StatefulSet (all 5 pods; query/router→ingestor becomes HBONE `15008` verified by AuthorizationPolicy principal; old unmeshed pods stay unselected; no memcached client). PR 5 enrolls both memcached caches via chart `podLabels` (store→memcached becomes HBONE `15008` verified by AuthorizationPolicy principal; old unmeshed caches stay unselected). PR 6 audits live traffic and updates the runbook. One PR per task; wait for merge, ArgoCD sync, and verification before the next. |
| Exposure/TLS follow-up | Existing direct LAN query ClusterIP access and plaintext remote-write endpoint are legacy exceptions to the current external-dns/TLS/auth defaults; this mesh work preserves them without adding new unmanaged exposure. Follow-up: publish query/remote-write via external-dns-managed hostnames adapted to audience — local `k8s` with cert-manager Let's Encrypt TLS and software authentication, or internet-facing `apps` with the default mTLS pattern (`HTTPProxy` client validation plus `python-envoy-authz` where needed) and a matching CNAME in `~/Documents/workspace/code/configuration/dnsimple` — or record an explicit public exception; do not silently broaden this scope. |
| Rollback | Strict reverse order: PR 6 (docs only) → PR 5 (memcached) → PR 4 (ingestor) → PR 3 (store/compact/controller) → PR 2 (query/router) → PR 1 (policies). For an enrollment rollback, remove the ambient label/automount edit (or chart `podLabels`), wait for the workload rollout to complete on unenrolled pods, and keep all policies until the last enrolled workload is out of mesh; then revert PR 1. Removing a sole ALLOW policy restores default-allow (a security relaxation), not deny. No ServiceAccount data migration is needed (SAs pre-exist; memcached chart SAs stay). |
| Validation | Manifest assertions with `yq`/`kubectl` plus `.ci/validate.sh`, `.ci/validate-pluto.sh`, and `.ci/validate-helm.sh` for the chart-value PRs; live per-PR checks below including ztunnel workload dump, access/deny logs, Prometheus targets, remote-write freshness for all tenants, query reads, cache/compaction checks, and Job-owned positive/negative probes. Stage explicit paths before validators because they enumerate `git ls-files`. |

## Traffic/policy matrix

### NetworkPolicy ingress

| Destination workload | Allowed sources | Ports |
|---|---|---|
| query | `ipBlock 192.168.224.0/20` (Grafana, PodCIDR, external SNAT); `ipBlock 169.254.7.127/32` (probes) | `9090` (both) |
| router | `ipBlock 192.168.224.0/20` (remote-write clients incl. external SNAT); monitoring namespace + `app.kubernetes.io/name: prometheus`; `ipBlock 169.254.7.127/32` | `19291` (PodCIDR); `10902` (Prometheus/probes) |
| store | thanos `query` podSelector; monitoring Prometheus; link-local | `15008` (query HBONE outer); `10902` (Prometheus/probes) |
| compact | monitoring Prometheus; link-local | `10902` |
| receive-controller | monitoring Prometheus; link-local | `8080` |
| ingestor | thanos `query` podSelector; thanos `router` podSelector; monitoring Prometheus; link-local | `15008` (query/router HBONE outer); `10902` (Prometheus/probes) |
| caching-bucket-memcached | thanos `store` podSelector; monitoring Prometheus; link-local | `15008` (store HBONE outer); `9150` (Prometheus); `11211`,`9150` (probes) |
| index-cache-memcached | same as caching-bucket-memcached | same |

All eight NetworkPolicy `podSelector`s include `istio.io/dataplane-mode: ambient`
in addition to workload labels, so pre-staged policies select no pod until its
ambient label is applied. They cover only Calico gaps: probes, outer `15008`
from intended peers, and unmeshed/plaintext boundary or monitoring clients.
Inner application ports `10901` (store/ingestor) and `11211` (memcached) are
not in NetworkPolicy and are enforced solely by AuthorizationPolicy principal
rules; `15008` is only on source-specific internal peer rules.

### AuthorizationPolicy ALLOW rules

| Policy / selector | Rules |
|---|---|
| `thanos-query-allow` (query labels) | `source.ipBlocks: 192.168.224.0/20` → ports `9090` |
| `thanos-receive-router-allow` (router labels) | `source.ipBlocks: 192.168.224.0/20` → ports `19291`, `10902` |
| `thanos-store-allow` (store labels) | principal `cluster.local/ns/thanos/sa/thanos-query` → port `10901`; `source.ipBlocks: 192.168.224.0/20` → port `10902` |
| `thanos-compact-allow` (compact labels) | `source.ipBlocks: 192.168.224.0/20` → port `10902` |
| `thanos-receive-controller-allow` (controller labels) | `source.ipBlocks: 192.168.224.0/20` → port `8080` |
| `thanos-receive-ingestor-default-allow` (ingestor labels) | principals `cluster.local/ns/thanos/sa/thanos-query` and `cluster.local/ns/thanos/sa/thanos-receive-router` → port `10901`; `source.ipBlocks: 192.168.224.0/20` → port `10902` |
| `thanos-caching-bucket-memcached-allow` (memcached + caching-bucket labels) | principal `cluster.local/ns/thanos/sa/thanos-store` → port `11211`; `source.ipBlocks: 192.168.224.0/20` → port `9150` |
| `thanos-index-cache-memcached-allow` (memcached + index-cache labels) | principal `cluster.local/ns/thanos/sa/thanos-store` → port `11211`; `source.ipBlocks: 192.168.224.0/20` → port `9150` |

No `15008` appears in AuthorizationPolicy (Istio matches the inner
workload port, not HBONE's outer port); `15008` is a NetworkPolicy port
only.

## Rollout and rollback phases

### PR 1 — Pre-stage all NetworkPolicies and AuthorizationPolicies

Files: create `thanos/networkpolicies.yaml` and
`thanos/istio-authorizationpolicies.yaml`. Nothing is enrolled. The
NetworkPolicies select only ambient-labeled pods and AuthorizationPolicies
are inert while target pods are unmeshed, so no policy changes production
traffic yet. Verify all production remote-write, query, scrape,
store/memcached, compaction, controller, S3, and tracing flows still work;
verify AuthorizationPolicies are accepted (`ZtunnelAccepted=True`); audit
query/router logs for unexpected inbound gRPC `10901` callers before
enrollment; assert every NetworkPolicy podSelector includes the ambient
label and no NetworkPolicy contains inner `10901`/`11211` peer rules.
Live negative probes are deferred to enrollment because the pre-staged
NetworkPolicies do not select unmeshed pods.

Rollback (only before later PRs): revert PR 1; NetworkPolicies and
AuthorizationPolicies are removed; default-allow returns; no pods had
been enrolled, no SAs/data changed.

### PR 2 — Enroll query and router

Files: modify `thanos/thanos-query-deployment.yaml` and
`thanos/thanos-receive-router-deployment.yaml` (pod template ambient
label + `automountServiceAccountToken: false`). Their NetworkPolicies
activate once the ambient label is present, allowing current plaintext
boundary/metrics/probe traffic (query `9090` PodCIDR + probes; router
`19291` PodCIDR + monitoring Prometheus `10902` + probes); inbound
plaintext from monitoring/external continues through the PodCIDR ipBlocks;
outbound to unmeshed store/ingestors stays plaintext passthrough because
those destination pods are not yet selected by their NetworkPolicies.
Verify rollouts, HBONE workload entries for both, query API/Grafana/LAN
access, Prometheus scrape, fresh remote write from all tenants including
docker01, and no new inbound gRPC callers. Negative probes confirm
query/router port `10901` is denied by the active NetworkPolicy (no
`10901`/`15008` rule exists on those destinations); destination ztunnel
logs are not expected because traffic never reaches ztunnel—record the
denying layer.

Rollback (after later PRs are reverted): remove the ambient label and
restore the original automount field; wait for both Deployments to roll
back to unmeshed pods; removing the ambient label unselects them from
the gap-only NetworkPolicies and AuthorizationPolicies are inert, so
traffic continues.

### PR 3 — Enroll store, compact, and receive-controller

Files: modify `thanos/thanos-store-statefulSet.yaml`,
`thanos/thanos-compact-statefulSet.yaml` (ambient + automount false),
and `thanos/thanos-receive-controller-deploy.yaml` (ambient only; leave
the controller's ServiceAccount token). New ambient store pods are
selected by NetworkPolicy, which allows only query `15008` (HBONE outer),
metrics `10902`, and probes; old unmeshed store pods stay unselected and
continue accepting query plaintext `10901` until replaced. Query→store
becomes HBONE `15008` with AuthorizationPolicy principal `thanos-query`
on inner `10901`; compact/controller have only Prometheus scrape plaintext
via PodCIDR ipBlock; store→memcached stays plaintext passthrough. Verify
old-data reads through store, store/memcached cache traffic and metrics,
compactor health, controller ConfigMap updates/API access, Prometheus
target `up`, and negative wrong-SA/plaintext probes to store `10901`:
wrong-SA ambient probe is admitted on `15008` and denied by ztunnel
principal policy; plaintext probe is denied by Calico NetworkPolicy (no
`10901` rule; no ztunnel log).

Rollback: remove ambient labels (restore automount fields) and wait for
store/compact/controller rollouts; removing the ambient label unselects
store/compact/controller from NetworkPolicies, so unmeshed store accepts
plaintext query `10901` again while policies remain for other workloads.

### PR 4 — Enroll all receive-ingestor-default pods

Files: modify
`thanos/thanos-receive-ingestor-default-statefulSet.yaml` (ambient +
automount false). All five pods roll one at a time in reverse ordinal
order (`podManagementPolicy: Parallel` applies only to scaling); query/router are
already meshed, so during the rollout old unmeshed ingestors stay
unselected by NetworkPolicy and accept query/router plaintext `10901`,
while new meshed ingestors are selected by NetworkPolicy (query/router →
`15008` outer only, plus metrics/probes) and AuthorizationPolicy
principals on inner `10901`; no ingestor→ingestor peer traffic is
expected. Verify rollout completion, all 5 pods HBONE identity, router
and query connections to all 5 ingestors, fresh remote write for all
tenants, query reads from all ingestors, Prometheus scrape `up`,
link-local probes, and negative wrong-SA/plaintext probes to ingestor
`10901`: wrong-SA ambient probe reaches ztunnel via allowed `15008` and
is denied by principal policy; plaintext probe is denied by Calico
NetworkPolicy (no `10901` rule; no ztunnel log).
Ingestor `19291` has no network ingress allow rule (non-port-forward clients denied); ad-hoc `kubectl port-forward` diagnostics remain available via kubelet/CRI bypass.

Rollback (after PR 5 reverted): remove the ambient label/automount
field and wait for the StatefulSet rolling update to recreate all five
pods unmeshed; removing ambient labels unselects ingestors from
NetworkPolicy, so query/router fall back to plaintext `10901`.

### PR 5 — Enroll both memcached caches

Files: modify `application.thanos-caching-bucket.yaml` and
`application.thanos-index-cache.yaml` (add chart `podLabels:
{istio.io/dataplane-mode: ambient}`). Store is already meshed; new
ambient cache pods are selected by NetworkPolicy (store → `15008` outer
only, plus metrics/probes) and AuthorizationPolicy principal
`thanos-store` on inner `11211`; old unmeshed caches stay unselected and
accept plaintext `11211` during the Deployment rollout. Verify both
Deployments roll to ambient pods with their existing SAs/automount false,
store cache/index-cache connections survive/reconnect and cache hit
metrics are normal, memcached exporter ServiceMonitors are `up`, probes
pass, and negative wrong-SA/plaintext probes to memcached `11211`:
wrong-SA ambient probe reaches ztunnel via allowed `15008` and is denied
by principal policy; plaintext probe is denied by Calico NetworkPolicy
(no `11211` peer rule; no ztunnel log).

Rollback: remove `podLabels` from both chart Applications; wait for
both Deployments to recreate unmeshed pods; removing ambient labels
unselects cache pods from NetworkPolicy, so store (still meshed) falls
back to plaintext `11211`; keep policies until PR 4/PR 3/PR 2 rollback
completes.

### PR 6 — Audit and update runbook

Files: modify `docs/istio-ambient-runbook.md`. Record actual enrolled
pods/identities, observed traffic matrix, policy tables, validation
commands, rollback sequence, SNAT/PodCIDR rationale, adherence to the
existing "Policy selection guidance" (AuthorizationPolicy primary;
NetworkPolicies select ambient pods and cover only gap flows), legacy
exposure exceptions/follow-up (direct LAN query ClusterIP + plaintext
remote-write vs external-dns/TLS/auth defaults, with mTLS pattern + dnsimple
CNAME if published under `apps`), stale AuthorizationPolicy inventory fix
(runbook §2 currently claims only two policies exist; replace with live
inventory and merge with the parallel CNPG cleanup if it also rewrites §2),
and operational notes (port 19291 network ingress has no allow rule while
kubectl port-forward diagnostics bypass policy; query/router boundary
plaintext remains PodCIDR-scoped; follow-up candidates: enroll monitoring
clients, external-dns hostname + TLS/auth for query/remote-write). Audit must find only expected callers; if an
unexpected caller appears, stop and report rather than broadening a rule.
No manifest changes in this PR.

## Risks, failure modes, and verification notes

- **Wrong/missing `15008` or source selector during staged enrollment:**
  gRPC/memcached HBONE connections fail while plaintext worked before.
  Mitigate by pre-staging exact source-specific `15008` NetworkPolicy
  rules with the ambient destination selector, enrolling callers before
  destinations (query/router before store/ingestor; store before
  memcached), relying on AuthorizationPolicy principals for inner ports,
  and verifying each step with actual production flows plus negative
  Job-owned probes and ztunnel deny logs.
- **Unmeshed caller denied after a destination becomes ambient:**
  Prometheus scrape, Grafana/query, remote-write clients, probes, and
  memcached exporter are unmeshed and have no principal. NetworkPolicies
  select only ambient-labeled pods, leaving old unmeshed destination pods
  unselected during rollouts; after enrollment, mitigate with PodCIDR
  ipBlock authorization rules on boundary/metrics ports, monitoring
  podSelector NetworkPolicy gap rules for metrics, link-local probe rules,
  and pre-merge/live verification of all four remote-write sources
  (including external docker01 SNAT) and every ServiceMonitor.
- **External traffic SNAT changes the source to a node IPIP tunnel
  address:** observed `docker01` source is `192.168.231.192` (node
  `vmubtkube-a20`), not `172.16.1.128`, and all node IPIP tunnel
  addresses live inside `192.168.224.0/20`. The PodCIDR ipBlocks are
  intentional and must not be replaced with `172.16.1.128/32` alone;
  if a different SNAT behavior appears, stop and record evidence before
  changing policy.
- **Legacy boundary exposure differs from current policy defaults:**
  direct LAN `thanos-query` ClusterIP access and the plaintext
  `prom-remote-write.k8s.somemissing.info` endpoint predate the current
  external-dns hostname + cert-manager TLS/auth defaults (`apps` public
  hostnames default to the mTLS pattern and need a dnsimple CNAME).
  Preserve them for migration parity only, do not add new unmanaged
  exposure, and record explicit follow-up/exception in the PR 6 runbook
  update.
- **Ztunnel resource pressure on the high-volume path:** Thanos moves
  continuous remote write, query fan-out to 7 gRPC endpoints, and
  ~180 persistent memcached connections per store plus large S3 reads.
  Check ztunnel CPU/memory/throttling and restarts on all 8 nodes during
  each rollout; limits stay `500m`/`512Mi` unless evidence says
  otherwise. Do not silently raise limits in a policy PR.
- **Ingestor StatefulSet / memcached rolling behavior:** StatefulSet
  updates roll one pod at a time in reverse ordinal order (the Parallel
  podManagementPolicy affects scaling only); mixed old/new pods are expected and
  must both be reachable (plaintext for old, HBONE for new). Memcached
  has one replica per cache; a brief cache restart/reconnect is expected.
  Take baseline metrics, watch readiness, and do not roll multiple
  phases simultaneously. `thanos-receive-controller` has no probes and
  must retain its ServiceAccount token for `ConfigMap/thanos-receive-generated`
  updates.
- **Unexpected callers or ports:** query/router gRPC `10901` and
  ingestor `19291` have no production inbound callers today. If a live
  audit finds one, stop and amend this design rather than adding a
  broad rule. Removing the sole ALLOW policy restores default-allow,
  not deny, so rollback of policies is a security relaxation.
- **Probe safety and evidence discipline:** use Job-owned temporary
  probes with a never-true readinessGate
  (`test.somemissing.info/never-ready`), `automountServiceAccountToken: false`,
  bounded deadline, explicit cleanup, and no secret/private-key output.
  Wrong-SA/plaintext probes against store/ingestor/memcached must run as
  Jobs in namespace `thanos` with the caller's exact source labels (plus
  `istio.io/dataplane-mode=ambient` for HBONE probes) so the active
  NetworkPolicy admits the ambient probe's outer `15008` and ztunnel can
  deny the wrong principal; plaintext probes to inner `10901`/`11211` are
  denied by Calico NetworkPolicy because those internal ports are not in
  NetworkPolicy (record Calico layer, no ztunnel log). Use destination
  ztunnel deny logs as the authoritative ambient enforcement signal when
  traffic reaches ztunnel; NetworkPolicy/Calico denials have no ztunnel
  log—record the denying layer. Never treat a successful TCP connect as
  allowed.
- **Calico RPF/source spoofing:** no `allowedSourcePrefixes` annotation
  is expected on enrolled pods. Do not change Felix configuration in
  these PRs; if enrollment produces RPF-related drops, stop, capture
  evidence, and handle as a separate documented decision.
