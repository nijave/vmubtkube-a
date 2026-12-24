# Istio ambient mesh runbook — Vikunja stack (Istio 1.32.2, cluster vmubtkube-a)

Durable runbook and audit record for the ambient rollout on `vmubtkube-a`
(spec: `docs/superpowers/specs/2026-12-20-istio-ambient-design.md`; plan:
`docs/superpowers/plans/2026-12-20-istio-ambient.md`). The stack audit in
section 3 ran read-only on 2026-12-21, after PR #1807 (Vikunja
AuthorizationPolicy) merged and the ArgoCD root app `vmubtkube-a` was
Synced/Healthy. No manifest changes came out of the audit.

This runbook originally documented the Vikunja stack; it now also covers the
later ambient enrollments: the CNPG default cluster (section 7), Immich,
WeKnora, and the completed Thanos stack (section 8). The Phase 0 inventory
and policy lists were refreshed by the 2026-12-22T20:26–20:38Z Phase 0 audit;
section 3 keeps the original 2026-12-21 Vikunja-stack audit rows, adds the
CNPG and Thanos rows, and points to sections 7–8 for detail.

**Phase 1 shared-caller rollout (spec:
`docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md`;
plan:
`docs/superpowers/plans/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers.md`)**
completed on 2026-12-23 and is recorded from the live read-only audit at
2026-12-23T05:27–05:28Z (verification re-run 05:28:15–05:28:29Z, context
`kubernetes-admin@kubernetes`): 56 ambient-labeled pods (55 Running + 1
completed hook pod), 31 AuthorizationPolicies all `ZtunnelAccepted=True`, zero
live `ipBlocks`, and 11 Phase 1 NetworkPolicies deleted. Sections 1–2, 4,
6–9 reflect that live state; the earlier Phase 0 figures (35/34 ambient pods,
21 AuthorizationPolicies, transitional NetworkPolicies/`ipBlocks`, unmeshed
CNPG operator/Prometheus/OTel, and the external `docker01` remote writer) are
historical where superseded. Full Phase 1 identities, final policies, audit
evidence, accepted risks, rollback, and deferred items are in section 9.

## Policy selection guidance

Use these defaults when adding or refactoring policy on this cluster:

- **Istio `AuthorizationPolicy` is the only access policy on a meshed
  workload; Calico `NetworkPolicy` has narrow, defined roles.** See
  "NetworkPolicy and AuthorizationPolicy pattern" at the end of this section.
- **Prefer Istio for service-to-service communication, especially between
  services/microservices in the same application.** A service may support
  pod-to-pod communication for internal clustering through plaintext, an API
  key, mTLS, TLS plus an API key, or similar modes. When the vendor does not
  require application-level protection for in-cluster traffic, prefer leaving
  the internal listener plaintext/no-auth and relying on Istio
  `PeerAuthentication`/`AuthorizationPolicy` for transport identity and L4
  access control, instead of configuring application TLS or credentials just
  for internal hops. If the vendor specifies otherwise — for example, its
  documentation says plaintext is only for development/testing, or production
  requires mTLS or API keys — defer to the vendor's direction and add Istio
  policy on top rather than weakening it.
- **Use external-dns-managed hostnames for cluster-external or mixed
  internal/external traffic.** Every externally reachable or mixed
  internal/external service must be published through an external-dns managed
  hostname: use the `k8s.somemissing.info` zone for "local" access (LAN,
  client-access VPN, site-to-site VPN) and the `apps.somemissing.info` zone for
  "internet" access. Do not expose these services through ad-hoc ClusterIPs,
  pod IPs, or unmanaged hostnames.
- **Internet-facing traffic uses the mTLS pattern by default.** Services on
  `apps.somemissing.info` must use the established mTLS pattern (Contour
  `HTTPProxy` `tls.clientValidation` against the homelab CA/CRL, plus
  `python-envoy-authz` where needed) unless the service is explicitly
  requested to be public or to not require mTLS. Because
  `apps.somemissing.info` uses split-horizon DNS and the router also performs
  NAT hairpin, every public hostname also needs a matching CNAME in
  `~/Documents/workspace/code/configuration/dnsimple` to resolve from the
  internet; the external-dns record alone is not sufficient.
- **Use server TLS and authentication on both zones.** Every hostname in
  `k8s.somemissing.info` or `apps.somemissing.info` must serve TLS using a
  Let's Encrypt certificate managed by cert-manager, and must have
  authentication enabled when supported by the software unless explicitly
  requested to be public.
- **Keep boundary constraints intact.** This preference applies to
  service-to-service paths and does not change the external-ingress rules in
  section 6: Envoy ingress must keep accepting non-mesh traffic from
  `envoy-lb` under Contour/application TLS and client-certificate protection,
  so do not add a restrictive `AuthorizationPolicy` to Envoy ingress (its
  `envoy-allow-all` policy only keeps meshed callers working under the
  mesh-wide default deny) or a namespace-wide
  `PeerAuthentication: STRICT` where unmeshed external traffic must pass.

### NetworkPolicy and AuthorizationPolicy pattern

These are rules, not preferences. Apply them to every new or refactored
policy on this cluster.

1. **One policy layer per workload.** A workload is either meshed or it is
   not.
2. **Meshed workload** (ambient-enrolled, inbound captured by ztunnel): an
   Istio `AuthorizationPolicy` with action `ALLOW`, source `principals`, and
   destination `ports` is the only access policy. It gets no Kubernetes or
   Calico `NetworkPolicy`. Why: NetworkPolicy is enforced on the host outside
   the pod, so for meshed traffic Calico sees only the outer HBONE port
   `15008` — never the workload port or the identity. A pod-label selector is
   not an identity. And a rule that pairs the app port with `15008` lets
   plaintext through to the app port of a pod that is not captured, so the
   second layer fails open exactly where it was meant to help. An uncaptured
   pod is a label mistake or a rare enrollment failure, not something a
   running pod drifts into (section 6).
3. **Mesh-wide default deny.** An `AuthorizationPolicy` with an empty spec in
   the root namespace `istio-system` (`allow-nothing`) makes every enrolled
   workload deny by default. A workload that is enrolled but matched by no
   ALLOW policy is therefore closed, not open. Every enrolled workload needs
   its own ALLOW policy before or with enrollment. Removing a workload's
   ALLOW policy now denies its traffic instead of opening it.
4. **NetworkPolicy remains only in these cases:**
   - **(a) Unmeshed workload:** NetworkPolicy is its only layer; write it as
     before.
   - **(b) Transitional:** a meshed workload that still has an unmeshed caller
     admitted through a PodCIDR-wide `ipBlocks` rule (`192.168.224.0/20`;
     historically Prometheus scrapes and the CNPG operator status API). The
     NetworkPolicy source selector is the only thing narrowing that port to
     the real caller, so keep the NetworkPolicy until the caller is enrolled
     and the `ipBlock` is replaced by a principal. No Phase 1 transitional
     NetworkPolicy remains after the 2026-12-23 retirement. While such a
     NetworkPolicy exists it must also allow TCP `15008` from the meshed
     callers and `169.254.7.127/32` (the kubelet probe SNAT address), or
     meshed traffic and probes break.
   - **(c) Boundary workload** with the
     `ambient.istio.io/bypass-inbound-capture: "true"` annotation (Contour
     Envoy, the WeKnora frontend): plaintext inbound from clients outside
     the mesh skips ztunnel, so Istio policy does not apply to it; a
     NetworkPolicy is the only way to restrict its ports. Inbound HBONE from
     meshed callers is still policy-checked by ztunnel, so these workloads
     carry an allow-all `AuthorizationPolicy` (one empty rule) to stay
     reachable under the mesh-wide default deny. If meshed callers use HBONE,
     the NetworkPolicy must also allow outer TCP `15008` (from-all is
     acceptable; ztunnel still enforces the AuthorizationPolicy inner port).
5. **Order for moving a workload off NetworkPolicy:** enroll every caller,
   then make the `AuthorizationPolicy` principal-only (no `ipBlocks`), then
   delete the NetworkPolicy. Never delete the NetworkPolicy while an
   `ipBlock` rule is the only Istio rule for a port.
6. **Enrollment target: namespace label for the common case, pod-level
   opt-in for the exception.** Label the Namespace
   `istio.io/dataplane-mode: ambient` when most of its pods have a reason to
   be meshed, opt individual pods out with `istio.io/dataplane-mode: none`,
   or use pod-level opt-in when only a small part of the namespace qualifies.
   Every pod in a labeled namespace must either have its own ALLOW policy (or
   be opted out) because of mesh-wide default deny. A namespace label also
   captures CronJobs, VolSync movers and other short-lived pods, so each
   phase must account for them. With pod-level labels, a chart or template
   change can silently drop the label and un-enroll a pod. Phase 0 remains
   pod-level with no namespace labels; later design phases perform the
   namespace switches. `hostNetwork` pods are never captured by ambient.
7. **When Istio is unhealthy:** if ztunnel is down on a node, the in-pod
   redirect rules stay in place with nothing listening, so traffic to and
   from enrolled pods on that node fails closed. On new nodes, istiod's node
   untaint controller removes the `cni.istio.io/not-ready` taint only once
   istio-cni and ztunnel are Ready on the node; the controller never adds the
   taint, so nodes must register with it through kubelet configuration, which
   is managed outside this repository. Residual accepted risk: loss of the
   in-pod capture rules on an already-running pod after an unplanned node
   reboot leaves that pod unmeshed until it is recreated;
   `application.istio-cni.yaml` pins `ambient.reconcileIptablesOnStartup:
   true` (PR #1868), which the cni 1.32.2 chart renders as
   `AMBIENT_RECONCILE_POD_RULES_ON_STARTUP: "true"` in
   `ConfigMap/istio-cni-config` to repair this. Kured drains nodes for
   planned reboots.

| Workload | AuthorizationPolicy | NetworkPolicy |
|---|---|---|
| Meshed, only meshed callers | `ALLOW` with `principals` + `ports` | None |
| Meshed, unmeshed `ipBlock` caller (rule 4b) | `ALLOW` with `principals` + `ports`, plus the transitional `ipBlock` rule | Kept until the caller is enrolled; must allow `15008` from meshed callers and `169.254.7.127/32` |
| Boundary, `bypass-inbound-capture` (rule 4c) | Allow-all (one empty rule) | Restricts the plaintext ports |
| Unmeshed | None | Only layer; write as before |

## 1. Enrolled workloads and identities

Phase 1 enrollment is pod-level (`istio.io/dataplane-mode: ambient` on the
pod template). **No namespace is labeled yet** (`monitoring`, `cnpg-system`,
`projectcontour`, `default` and the rest stay off; later design phases perform
namespace switches under rule 6), and there are **no waypoints and no Gateway
API CRDs** — L4 ztunnel policy only.

Live state at the 2026-12-23T05:27–05:28Z Phase 1 audit (verification re-run
05:28:15–05:28:29Z, context `kubernetes-admin@kubernetes`): **56
ambient-labeled pods = 55 Running + 1 Succeeded** (completed
`default/vikunja-bootstrap-user-2mvwv` hook pod), **zero namespace labels**.
All 55 Running ambient pods carry `ambient.istio.io/redirection=enabled` and
no pod carries `cni.projectcalico.org/allowedSourcePrefixes`. The 55 Running
pods are the 34 prior Phase 0 Running pods plus the **21 new Phase 1
Running pods across 10 workloads** below. Counts are dated observations (HPAs
and node count can change them); re-audit the live inventory and verify the
full UID set rather than treating 55 as fixed:

- `projectcontour`: 5 Envoy DaemonSet pods (SA `envoy`), 2
  `python-envoy-authz` pods (SA `python-envoy-authz`), and the Phase 1
  `otel-collector` pod (SA `otel-collector`, automount false).
- `default`: Vikunja `vikunja-7494b945bf-bx58m` at audit time (SA `vikunja`,
  automount false); the completed `vikunja-bootstrap-user-2mvwv` hook Job pod
  (Succeeded, SA `vikunja`, ambient, component
  `app.kubernetes.io/component: vikunja-bootstrap`, automount false); CNPG
  `default-1` and `default-2`, both SA `cnpg-default`, automount false
  (section 7).
- `immich`: 5 pods (`immich-1`, `immich-2` SA `immich`;
  `immich-machine-learning`, `immich-server`, `immich-valkey`).
- `weknora`: 4 pods (`valkey` SA `valkey`; `weknora-app`, `weknora-docreader`
  SA `weknora`; `weknora-frontend` SA `weknora-frontend`).
- `thanos`: 15 pods — query 2, receive-router 2, store 2, compact 1,
  receive-controller 1, receive-ingestor-default 5, and one memcached pod
  for each of `caching-bucket-memcached` and `index-cache-memcached`. All
  eight Thanos workload kinds are enrolled (section 8).

Phase 1 new callers/identities at the 2026-12-23T05:27–05:28Z audit
(21 Running pods across 10 workloads; all ambient, redirection enabled):

| Namespace / workload | Pods | ServiceAccount (SPIFFE identity) | Automount | Notes |
|---|---|---|---|---|
| `cnpg-system` Deployment `cnpg-controller-manager` | 1 | `cnpg-manager` → `cluster.local/ns/cnpg-system/sa/cnpg-manager` | unset (API default true) | Kubernetes API, leader election, webhooks |
| `monitoring` StatefulSet `prometheus-ext` | 2 | `prometheus-ext` → `cluster.local/ns/monitoring/sa/prometheus-ext` | false | Static scrape config, no Kubernetes SD |
| `monitoring` StatefulSet `prometheus-prom-kp-prometheus` | 2 | `prom-kp-prometheus` → `cluster.local/ns/monitoring/sa/prom-kp-prometheus` | true | Kubernetes SD needs the token |
| `monitoring` StatefulSet `prom-grafana` | 1 | `prom-grafana` → `cluster.local/ns/monitoring/sa/prom-grafana` | true | Config sidecars watch configmaps/secrets |
| `monitoring` StatefulSet `alertmanager-prom-kp-alertmanager` | 1 | `prom-kp-alertmanager` → `cluster.local/ns/monitoring/sa/prom-kp-alertmanager` | false | No API calls |
| `monitoring` Deployment `otel-agent-gateway` | 2 | `otel-agent-gateway` → `cluster.local/ns/monitoring/sa/otel-agent-gateway` | unset (API default true) | EndpointSlice resolver watch |
| `monitoring` Deployment `otel-agent-trace-connector` | 2 | `otel-agent-trace-connector` → `cluster.local/ns/monitoring/sa/otel-agent-trace-connector` | false | New SA split; no Kubernetes API calls |
| `monitoring` Deployment `otel-collector-opentelemetry-collector` (central) | 1 | `otel-collector-opentelemetry-collector` → `cluster.local/ns/monitoring/sa/otel-collector-opentelemetry-collector` | true | `k8s_attributes` processor and API reads |
| `projectcontour` Deployment `otel-collector` | 1 | `otel-collector` → `cluster.local/ns/projectcontour/sa/otel-collector` | false | No Kubernetes API use |
| `monitoring` DaemonSet `otel-logs-opentelemetry-collector-agent` | 8 | `otel-logs-opentelemetry-collector` → `cluster.local/ns/monitoring/sa/otel-logs-opentelemetry-collector` | true | `k8s_attributes` processor |

**Historical Phase 0 snapshot (2026-12-22T20:26–20:38Z):** Phase 0
enrollment was pod-level. No namespace was labeled (`projectcontour` and
`default` labels stayed off). Live state then was 35 ambient-labeled pods =
34 Running plus the completed Vikunja bootstrap hook pod; every Running
ambient pod carried `ambient.istio.io/redirection=enabled` and no pod carried
`cni.projectcalico.org/allowedSourcePrefixes` (the 35-pod count was the
plan-time HPA-minimum observation — query 2–5, router 2–10, store 2–5 HPAs
could raise it):

Original Vikunja-stack audit table (2026-12-21; 8 ambient pods total at that
time, no namespaces labeled):

| Workload | Namespace / workload | Pods | ServiceAccount (SPIFFE identity) | Notes |
|---|---|---|---|---|
| Envoy DaemonSet | `projectcontour/envoy` | 5 (DaemonSet 5/5) | `envoy` → `cluster.local/ns/projectcontour/sa/envoy` | Also carries the Alpha annotation `ambient.istio.io/bypass-inbound-capture: "true"` on the pod template |
| `python-envoy-authz` Deployment | `projectcontour/python-envoy-authz` | 2 (Deployment 2/2) | `python-envoy-authz` → `cluster.local/ns/projectcontour/sa/python-envoy-authz` | `automountServiceAccountToken: false` |
| Vikunja Deployment | `default/vikunja` | 1 (`vikunja-7494b945bf-k7n6m` at audit time) | `vikunja` → `cluster.local/ns/default/sa/vikunja` | Chart `vikunja.podLabels`; `automountServiceAccountToken: false` |

At the original Vikunja-stack audit all three workloads ran with
`automountServiceAccountToken: false` (Envoy's SA already had automount off
before enrollment).

Unmeshed after Phase 1 (2026-12-23): `cnpg-system/barman-cloud` plugin
Deployment (SA `plugin-barman-cloud`; `cnpg-system` namespace label deferred),
the rest of `monitoring` (blackbox-exporter, event-exporter,
fluent-bit-journald, kubeadm-cert-exporter, prom-kp-operator,
kube-state-metrics, node-exporter, snmp-exporter and others; `monitoring`
namespace label deferred), HyperDX/rustfs and other unmeshed components, plus
the `weknora`/`woodpecker` CNPG clusters. The external `docker01` Prometheus
was retired on 2026-12-23. At the Phase 0 audit those callers (CNPG operator,
OTel collectors, all of `monitoring`) were also listed as not enrolled;
Phase 1 captured the 10 workloads in the table above.

Changes relative to the original 2026-12-21 Vikunja-stack audit (before the
later Phase 0/1 enrollments recorded above): the `vikunja-bootstrap-user` hook
Job now runs as SA `vikunja`, ambient, with the
`app.kubernetes.io/component: vikunja-bootstrap` label and automount false
(section 7), and the CNPG Postgres pods (`default-1`, `default-2`) are
enrolled with their own identity (section 7).

Every enrolled workload also carries the standard app labels the
AuthorizationPolicies select on: Vikunja has `app.kubernetes.io/name=vikunja` +
`app.kubernetes.io/instance=vikunja`; authz has `app=python-envoy-authz`;
Envoy has `app=envoy`.

## 2. Policies and rollout order

### AuthorizationPolicies (31 live at the 2026-12-23 Phase 1 audit; all `ZtunnelAccepted=True`)

The two policies below were the entire set at the original 2026-12-21
Vikunja-stack audit; the live cluster had 21 at the 2026-12-22 Phase 0 audit
(historical) and now has **31 AuthorizationPolicies**, all
`ZtunnelAccepted=True` and all active on their enrolled selectors (none are
pre-staged or inert), grouped by namespace:

- `cnpg-system` (1): `cnpg-operator-allow`
- `default` (2): `cnpg-default-allow` (CNPG, section 7), `vikunja-allow`
- `immich` (4): `immich-machine-learning-allow`, `immich-postgres-allow`,
  `immich-server-allow`, `immich-valkey-allow`
- `istio-system` (1): `allow-nothing` (mesh-wide default deny)
- `monitoring` (8): `alertmanager-allow`, `grafana-allow`,
  `otel-agent-gateway-allow`, `otel-agent-trace-connector-allow`,
  `otel-collector-allow`, `otel-logs-allow`, `prometheus-ext-allow`,
  `prometheus-prom-kp-prometheus-allow`
- `projectcontour` (3): `envoy-allow-all` (boundary), `otel-collector-allow`,
  `python-envoy-authz-allow`
- `thanos` (8): `thanos-caching-bucket-memcached-allow`, `thanos-compact-allow`,
  `thanos-index-cache-memcached-allow`, `thanos-query-allow`,
  `thanos-receive-controller-allow`, `thanos-receive-ingestor-default-allow`,
  `thanos-receive-router-allow`, `thanos-store-allow`
- `weknora` (4): `valkey-allow`, `weknora-app-allow`, `weknora-docreader-allow`,
  `weknora-frontend-allow-all`

Zero live AuthorizationPolicies contain a source `ipBlocks` rule, and none in
the repo AP manifests do either (Phase 1 retirement). Phase 1 added the 10
new policies and converted the existing destination policies to final
principal-only / design-rule-2 rules; the complete rule matrix is in section
9.

| Policy | Namespace | Selector | Action | Rules |
|---|---|---|---|---|
| `AuthorizationPolicy/vikunja-allow` | `default` | `app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja` | `ALLOW` | Port `3456` only: principals `cluster.local/ns/projectcontour/sa/envoy` and `cluster.local/ns/projectcontour/sa/python-envoy-authz` |
| `AuthorizationPolicy/python-envoy-authz-allow` | `projectcontour` | `app: python-envoy-authz` | `ALLOW` | Port `5000`: principal `cluster.local/ns/projectcontour/sa/envoy`; port `5001`: principal `cluster.local/ns/default/sa/vikunja` |

Files: `istio-authorizationpolicy-vikunja.yaml` (PR 6) and
`istio-authorizationpolicy-python-envoy-authz.yaml` (PR 4, inert until PR 5
enrolled authz).

### NetworkPolicy allowances (ambient-specific, final Phase 1 state)

One policy layer per meshed workload: every Phase 1 destination is governed
only by its AuthorizationPolicy (and the design rule 2/3 open rules where
noted). **All 11 Phase 1 NetworkPolicies were deleted in the retirement PR
(2026-12-23):** the 10 transitional destination policies
(`default/cnpg-default`, `immich/immich-server`, `immich/immich-postgres`,
and the seven `thanos/*` policies `thanos-receive-router`, `thanos-store`,
`thanos-compact`, `thanos-receive-controller`,
`thanos-receive-ingestor-default`, `thanos-caching-bucket-memcached`,
`thanos-index-cache-memcached`) plus the trace connector's own
`monitoring/otel-agent-trace-connector` policy. The files
`thanos/networkpolicies.yaml` and `immich/networkpolicies.yaml` were deleted,
and NetworkPolicy documents were removed from `cluster.default.yaml` and
`otel-agent-trace-connector.yaml`. **No paired inner-port + `15008` rules
remain in `default`, `immich`, or `thanos`.** Vikunja, `python-envoy-authz`,
CNPG, Immich, Thanos, the trace connector and the other Phase 1 destinations
have no NetworkPolicy; probes on those meshed workloads bypass ztunnel
(link-local `169.254.7.127/32`) and the broad link-local reach after NP
deletion is recorded as an accepted risk in sections 6 and 9.

Design rule 2 LAN-open ports now stay reachable through from-less ALLOW rules
(no source restriction): `thanos-query` `9090`, `prometheus-prom-kp-prometheus`
`9090`, `prometheus-ext` `9090`, `prom-grafana` `3000`, OTel gateway
`4317`/`4318`, central `monitoring/otel-collector` `4317`/`4318`/`5140`, plus
the kube-apiserver admission webhook exception `cnpg-operator` `9443`
(design rule 3). Metrics/admin/peer ports (for example Thanos `10902`,
`8080`, `9150`, `19291`, and OTel `8888`) are principal-only. No PodCIDR
`ipBlocks` remain. `thanos-receive-router` `19291` is principal-only for the
three captured writers (`prom-kp-prometheus`, `prometheus-ext`,
`otel-agent-trace-connector`); its Service lost the
`prom-remote-write.k8s.somemissing.info` hostname and port-80 alias after the
external `docker01` Prometheus retired (section 8).

**16 unrelated NetworkPolicies remain** (unmeshed workloads, unchanged): 5
in `argocd` (`application-controller`, `notifications-controller`, `redis`,
`repo-server`, `server`), `nats/nats`, `papra/docling`, `papra/papra`, two in
`rustfs` (`rustfs` + `rustfs-metrics`), two in `sleep-analyzer`
(`allow-contour-to-sleep-web` + `deny-ingress`), two in `weknora`
(`weknora-frontend` + `weknora-postgres`), and two in `woodpecker`
(`buildkitd` + `rustfs`). `169.254.7.127/32` link-local rules now matter only
where one of these unrelated NetworkPolicies exists.

### Safe enrollment/rollout order (Vikunja stack, historical)

1. **PR 1** — Istio control plane (base/istiod/cni/ztunnel apps), nothing enrolled.
2. **PR 2** — enroll Envoy DaemonSet (ambient label + bypass-inbound-capture annotation).
3. **PR 3** — enroll Vikunja (dedicated SA `default/vikunja`, NetworkPolicy `15008` + link-local rule); authz stays unmeshed so Calico still enforces the `5000`/`5001` split.
4. **PR 4** — pre-stage `AuthorizationPolicy/python-envoy-authz-allow` (inert while authz is unmeshed).
5. **PR 5** — enroll `python-envoy-authz` (dedicated SA, NetworkPolicy `15008` + link-local rule); policy activates immediately with both allowed sources already meshed.
6. **PR 6** — add `AuthorizationPolicy/vikunja-allow` after both callers are enrolled.
7. **PR 7** — audit + this runbook.

The CNPG default cluster was enrolled later in four PRs: PR 1 pre-staged the
`cnpg-default` ServiceAccount, NetworkPolicy, AuthorizationPolicy, and the
enrolled bootstrap Job; PR 2 migrated CNPG to the dedicated ServiceAccount;
PR 3 enrolled the CNPG pods with a controlled rolling restart; PR 4 narrowed
the NetworkPolicy to the target shape, removed the rollout-only restart
annotation, and recorded the audit. Details, validation, and rollback:
section 7.

Phase 1 shared callers (CNPG operator, Prometheus, Grafana, OTel, Alertmanager)
were enrolled later in 2026-12-22/23; their capture order, final policies,
retirement, audit evidence, and rollback are in section 9.

This ordering avoids the interim gap where HBONE on `15008` would let an
enrolled source reach the other authz port, because Calico cannot see inside
HBONE. Note: the base app (`application.istio-base.yaml`) has
`prune: false` **and** no `resources-finalizer.argocd.argoproj.io` finalizer,
so base-owned CRDs, the reader ServiceAccount, and
`ValidatingWebhookConfiguration/istiod-default-validator` are deliberately
orphaned on app deletion (see section 5).

## 3. Traffic matrix and audit result

Observed matrix (ztunnel access/deny logs, Job probes, and repo inventory
across root YAML, `vendored/`, and rendered `vendored/contour` +
`vendored/vikunja` chart). Rows 1–24 started from the 2026-12-21/22 audits;
rows marked **Updated 2026-12-23** show final Phase 1 state, while unmarked
rows retain their original historical observation context. New Phase 1 flows
are in rows 25–33:

| # | Source | Destination | Port | Meshed? | Enforcement / observation |
|---|---|---|---|---|---|
| 1 | Envoy (`projectcontour/sa/envoy`) | Vikunja (`default/sa/vikunja`) | `3456` | HBONE | Allowed by `vikunja-allow`; ztunnel log shows `dst.hbone_addr ...:3456`. Client-cert end-to-end: `/api/v1/info` 200, `/api/v1/projects` 200 (2 projects, DB-backed), `/api/v1/user` 200 (`username: nick`, `id=1`); certless request is 403 with `x-envoy-response-flags: UAEX` (expected ext_authz denial) |
| 2 | `python-envoy-authz` (`projectcontour/sa/python-envoy-authz`) | Vikunja (`default/sa/vikunja`) | `3456` | HBONE | Allowed by `vikunja-allow`; Job probe returned Vikunja info JSON |
| 3 | Vikunja (`default/sa/vikunja`) | `python-envoy-authz` (`projectcontour/sa/python-envoy-authz`) | `5001` | HBONE | Allowed by `python-envoy-authz-allow`; OIDC broker traffic (Job probe 200; the real Vikunja process also opens broker connections to it) |
| 4 | Envoy (`projectcontour/sa/envoy`) | `python-envoy-authz` (`projectcontour/sa/python-envoy-authz`) | `5000` | HBONE | Allowed by `python-envoy-authz-allow`; ext_authz path (Job `grpc_health_probe` SERVING; real Envoy traffic works) |
| 5 | Kubelet probes | Vikunja / authz | HTTP probe ports | Unmeshed (link-local) | SNATed to `169.254.7.127/32`, exempt from ambient identity enforcement; bypass ztunnel (no NetworkPolicy on these meshed workloads; original audit wording mentioned NetworkPolicy link-local rules) |
| 6 | `python-envoy-authz` | `projectcontour/otel-collector` | `4317` | HBONE | **Updated 2026-12-23: collector captured.** Principal `python-envoy-authz` (and `envoy`) allowed by `projectcontour/otel-collector-allow`; traces accepted/exported, no denies. (Historical 2026-12-21: unmeshed passthrough, no policy needed.) |
| 7 | Vikunja (`default/sa/vikunja`) | CNPG `default-rw.default.svc.cluster.local:5432` (`default-1` pod) | `5432` | HBONE | **Updated 2026-12-22/23: CNPG is enrolled.** `verify-full` TLS to Postgres inside HBONE, allowed by the `cnpg-default-allow` principal `default/sa/vikunja`; final Phase 1 AP is principal-only with no `ipBlock`. (Historical 2026-12-21 row: unmeshed plaintext passthrough, no Istio policy — see the original audit below.) |
| 8 | Envoy | Contour xDS / OTel collector / unmeshed backends & external endpoints (e.g. selfoss, sleep-web, renovate-release-api, external IPs) | `8001` / `4317` / app ports | HBONE / unmeshed passthrough | **Updated 2026-12-23:** OTel collector is captured and accepts Envoy on `4317` by principal; Contour xDS and unmeshed endpoints remain passthrough with source IP preserved. |
| 9 | Vikunja bootstrap Job (`default/sa/vikunja`, ambient, component `vikunja-bootstrap`) | CNPG `default-rw:5432` | `5432` | HBONE | Allowed by `cnpg-default-allow` principal `default/sa/vikunja`; hook Job runs each ArgoCD sync (section 7). Completed hook pod at Phase 1 audit: `default/vikunja-bootstrap-user-2mvwv` (Succeeded). |
| 10 | CNPG self (`default/sa/cnpg-default`) | peer CNPG pods | `5432`, `8000` | HBONE | Streaming replication (`5432`) and instance-manager peer isolation checks (`8000`); allowed by `cnpg-default-allow` principal `default/sa/cnpg-default` (section 7), final AP principal-only. |
| 11 | CNPG operator (`cnpg-system/sa/cnpg-manager`, 1 pod) | CNPG pods | `8000` | HBONE | **Updated 2026-12-23: operator captured.** Allowed by `cnpg-default-allow` and `immich-postgres-allow` principal `cluster.local/ns/cnpg-system/sa/cnpg-manager`; NetworkPolicy/ipBlock removed. Operator also calls unmeshed weknora/woodpecker CNPG plaintext passthrough. |
| 12 | Prometheus `monitoring/prom-kp-prometheus` (2 pods) | CNPG pods | `9187` | HBONE | **Updated 2026-12-23: Prometheus captured.** Metrics scrape allowed by `cnpg-default-allow`/`immich-postgres-allow` principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus`; NetworkPolicy/ipBlock removed. |
| 13 | Kubelet probes (link-local) | CNPG pods | `8000` | Unmeshed (link-local) | SNAT'd to `169.254.7.127/32`; NetworkPolicy deleted, probes bypass ztunnel. Broad link-local reach is accepted risk (sections 6, 9). |
| 14 | CNPG Barman plugin sidecar | S3 (`vmubthh01.s.nickv.me`) | `443` | Unmeshed (egress) | Outbound HTTPS; no egress policy (section 7); barman remains unmeshed. |
| 15 | `thanos-query` (`thanos/sa/thanos-query`) | `thanos-store-0`/`-1` and `thanos-receive-ingestor-default-0…4` | `10901` | HBONE | Allowed by `thanos-store-allow` and `thanos-receive-ingestor-default-allow` principals; 7 outbound `10901` connections per query pod (2 stores + 5 ingestors); no NetworkPolicy remains. |
| 16 | `thanos-receive-router` (`thanos/sa/thanos-receive-router`) | ingestors `0…4` | `10901` | HBONE | Allowed by the ingestor principal; all 5 ingestors per router pod; each ingestor has 4 inbound `10901` connections (2 query + 2 router pods); no NetworkPolicy remains. |
| 17 | `thanos-store` (`thanos/sa/thanos-store`) | both memcached caches | `11211` | HBONE | Allowed by the `thanos-store` principal on both cache policies; positive Job-owned probe returned `VERSION 1.6.46`; no NetworkPolicy remains. |
| 18 | Grafana (`prom-grafana-0`), `prom-kp-prometheus`, and LAN clients | `thanos-query` ClusterIP | `9090` | HBONE / plaintext open | **Updated 2026-12-23: query `9090` is a design rule 2 from-less open rule (no `ipBlock`), plus explicit principal rules for captured `prom-grafana` and `prom-kp-prometheus`; query still has no NetworkPolicy.** No query/router inbound `10901` observed. |
| 19 | Prometheus `monitoring/prom-kp-prometheus` | all 7 former-NetworkPolicy Thanos workloads | `10902`, `8080`, `9150` | HBONE | **Updated 2026-12-23:** allowed by principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` in each destination AP; NetworkPolicy/ipBlock removed. 13/13 Thanos `up` targets == 1 and both memcached targets `up == 1`; remote-write failed counters 0. |
| 20 | Remote-write clients: `prom-kp-prometheus` (`vmubtkube-a`), `prometheus-ext` (`ext`), `otel-agent-trace-connector` (external `docker01` Prometheus retired 2026-12-23) | `thanos-receive-router` | `19291` | HBONE | **Updated 2026-12-23:** router AP is principal-only for all three captured writer SAs; no PodCIDR `ipBlock` or NetworkPolicy; router Service hostname/port 80 removed. All three writers fresh/non-empty (`vmubtkube-a` 549 each, `ext` 45 each with `dedup=false`). |
| 21 | Kubelet probes (link-local `169.254.7.127/32`) | memcached (`11211` TCP + `9150` HTTP); router/ingestor/store/compact (`10902`); query (`9090`) | `11211`, `9150`, `10902`, `9090` | Unmeshed (link-local) | **Updated 2026-12-23:** Thanos NetworkPolicies deleted; probes bypass ztunnel. Broad link-local reach after NP deletion is accepted risk (sections 6, 9). |
| 22 | `kubectl port-forward` | `thanos-receive-ingestor-default-0` | `19291` | Kubelet/CRI bypass | Diagnostic `curl /api/v1/status/tsdb` returned HTTP 200 (2,178 bytes) despite no ingress allow rule; never add a permanent `19291` allow |
| 23 | `thanos-store`/`thanos-compact`/ingestors; query/router/store/ingestors/compact; `thanos-receive-controller` | S3 `172.16.1.118:9001`; OTel collector `4317`; Kubernetes API | `9001`, `4317`, `443` | Unmeshed (egress) / open `4317` | **Updated 2026-12-23:** central OTel collector is captured, but its `4317` rule is design rule 2 from-less open, so Thanos OTel export still works; S3/API have no egress policy (controller token retained for API watches/writes to `ConfigMap/thanos-receive-generated`). |
| 24 | — | no ingestor↔ingestor peer traffic; no query/router inbound gRPC `10901`; no production ingestor `19291` ingress | — | — | None observed at audit; no additional AuthorizationPolicy or `19291` allow rule needed |
| 25 | `prom-kp-prometheus`; `prometheus-ext`; `prom-grafana` | Alertmanager; `prom-kp-prometheus` → config-reloader | `9093`; `8080` | HBONE | **New 2026-12-23:** `alertmanager-allow` principals `prom-kp-prometheus`, `prometheus-ext`, `prom-grafana` → `9093`, plus `prom-kp-prometheus` → `8080`. Alertmanager `activeAlertmanagers` lists all 4 Prometheus pods; Grafana Alertmanager datasource ConfigMap points to `http://prom-kp-alertmanager.monitoring:9093/` and policy contains `prom-grafana`; Grafana→Alertmanager verified live at 2026-12-23T16:00Z (section 9). |
| 26 | `prom-kp-prometheus` | OTel metrics on gateway (2), connector (2), central collector, projectcontour collector, otel-logs (8); self reloader; CNPG/Immich/Thanos metrics | `8888`; `8080`; `9187`; `8081`/`8082`; `10902`/`8080`/`9150` | HBONE | **New 2026-12-23:** principal rules in each destination AP; all 14 OTel pods ambient and targets up, receiver/exporter traffic nonzero, no errors/denies; no `ipBlock`/NetworkPolicy remains. |
| 27 | LAN clients / external agents | Prometheus kp/ext; Grafana; OTel gateway; central collector; `thanos-query`; CNPG operator webhook | `9090`; `3000`; `4317`/`4318`; `4317`/`4318`/`5140`; `9090`; `9443` | Plaintext / HBONE from-less open | **New 2026-12-23:** design rule 2 from-less rules (and design rule 3 CNPG admission-webhook exception). Audit LAN checks passed: Prometheus `/-/ready` on both endpoints, Grafana `/api/health`, gateway and central OTLP HTTP/2 `415`, syslog TCP connect; Task 16 LAN test 20/20 requests to `thanos-query` ClusterIP `9090` succeeded. |
| 28 | `thanos-store`/`thanos-compact`/ingestors/`thanos-receive-controller` | central OTel collector; S3; Kubernetes API | `4317`; `9001`; `443` | HBONE/open or unmeshed egress | **Updated 2026-12-23:** central collector captured but `4317` remains design rule 2 from-less open; S3/API remain outbound with no egress policy; projectcontour collector traces accepted/exported and otel-logs 8/8 up/exporting. |
| 29 | OTel `otel-agent-gateway` (2) | `otel-agent-trace-connector` | `4317` | HBONE | **New 2026-12-23:** gateway principal allowed by `otel-agent-trace-connector-allow`; connector pods ambient with redirection enabled; component targets up. |
| 30 | `otel-agent-trace-connector` (2) | central `otel-collector`; `thanos-receive-router` | `4317`; `19291` | HBONE | **New 2026-12-23:** connector principal allowed by central collector's from-less `4317` rule and router's principal-only `19291` rule; Thanos writer fresh and nonzero. |
| 31 | `otel-logs` DaemonSet (8) | central collector / log export pipeline (HyperDX unmeshed downstream) | — | HBONE / open | **New 2026-12-23:** 8/8 pods ambient and running, targets up, exporter/receiver traffic nonzero, no errors/denies; HyperDX remains unmeshed. |
| 32 | CNPG operator (`cnpg-system/sa/cnpg-manager`, 1) | CNPG `default`/`immich` status; unmeshed `weknora`/`woodpecker` CNPG and `barman-cloud` | `8000` | HBONE / plaintext | **New 2026-12-23:** captured operator principal `cnpg-manager` allowed on CNPG `8000`; CNPG clusters default(2), immich(2), weknora(1), woodpecker(2) all healthy. |
| 33 | kube-apiserver | CNPG admission webhook `cnpg-webhook-service:443` → pod | `9443` | From-less open (design rule 3) | **New 2026-12-23:** `cnpg-operator-allow` from-less `9443`; nine `failurePolicy: Fail` webhooks depend on ztunnel on operator node (accepted risk, sections 6/9). |

**Audit conclusion:** the 2026-12-21 Vikunja-stack audit found no additional
AuthorizationPolicy was needed for that stack. The repo/rendered inventory
found only the expected callers (HTTPProxy ext_authz →
`python-envoy-authz:5000`; Vikunja OIDC broker →
`https://python-envoy-authz.projectcontour:5001`; authz `VIKUNJA_API_BASE`
→ `http://vikunja.default.svc.cluster.local:3456`; authz
`OTEL_EXPORTER_OTLP_ENDPOINT` → `http://otel-collector.projectcontour:4317`;
Vikunja NetworkPolicy ports `3456`/`15008`; upstream chart mentions `3456`;
`kustomize vendored/contour` returned no matches) — **no unexpected caller**.
At that time Postgres/CNPG remained out-of-mesh pending a separate design/PR.
CNPG was subsequently enrolled; the 2026-12-22 audit extended the conclusion
to the CNPG enrollment: only the expected callers — Vikunja, the bootstrap
Job, CNPG self-replication and peer checks, the operator on `8000`, Prometheus
on `9187`, and link-local probes — were observed; no additional
AuthorizationPolicy is needed. Full evidence and matrix: section 7.

Negative verification after PR 6 (all denied by the destination ztunnel
policy, as expected): ambient probe with authz labels + `default` SA →
Vikunja:3456 (source identity `projectcontour/sa/default`); ambient probe with
Envoy labels + `default` SA → Vikunja:3456; non-ambient plaintext probe with
authz labels → Vikunja:3456 (no source identity). PR 5 negatives (wrong SA /
wrong port / plaintext against authz) were likewise denied by destination
ztunnel policy; no Calico inner-port enforcement was claimed for HBONE.

**Historical Phase 0 Thanos note (2026-12-22T20:26–20:38Z):** the Thanos stack was enrolled later in five rollout PRs (#1837 pre-staged
policies, #1842 query/router, #1844 store/compact/controller, #1850
receive-ingestors, #1864 memcached caches); rows 15–24 summarize its observed
traffic, and section 8 records the full matrix, policy tables, probes, and
validation commands. Audited live on 2026-12-22T20:26–20:38Z (same 15 Running
pods as the 2026-12-22T19:39–19:41Z Thanos audit), only the expected callers
were observed and **no additional AuthorizationPolicy is needed**: query →
store/ingestors and router → ingestors on `10901` HBONE, store → both
memcached caches on `11211` HBONE, Grafana/LAN → query `9090`, Prometheus
scrapes on the transitional `ipBlock` ports, remote-write clients including
external `docker01` SNATed inside `192.168.224.0/20`, S3/OTel/controller API
egress, and link-local probes; no ingestor peer traffic and no query/router
inbound gRPC.

**Phase 0 audit conclusion (2026-12-22T20:26–20:38Z):** 35 ambient-labeled
pods (34 Running + the completed `vikunja-bootstrap-user` hook pod), no
namespace labels, 21 AuthorizationPolicies all `ZtunnelAccepted=True`, and
all 34 Running ambient pods annotated `ambient.istio.io/redirection=enabled`.
The rollout-only `kubectl.kubernetes.io/restartedAt` annotation is absent from
both the CNPG `default/default` and Immich `immich/immich` Clusters (Immich
cleanup PR #1869; both report `Cluster in healthy state`, `readyInstances 2`).
New non-bootstrap nodes register with `cni.istio.io/not-ready:NoSchedule`
(external local k8s repo commit `d94a043454849fdfff36916571f9d098c9f1d740`);
existing node taints are unchanged and istiod's untaint controller is enabled.
The `IstioPodNotCaptured` capture alert and its KSM allowlists are live
(PR #1871 merged during the audit window): on both Prometheus replicas the
rule is present (`inactive`, health `ok`) with `ALERTS` length 0; deduplicated
KSM label count 35 and annotation count 34 match the live ambient/Running UID
sets; deduplicated `count(count by (namespace) (kube_namespace_labels))` is
27 namespaces (raw `count(kube_namespace_labels)` = 54 because KSM has two
replicas) and `count(count by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode=~".+"}))`
is 0 (no ambient-labeled namespace series);
the alert-only KSM metrics are dropped from Thanos remote write (Thanos query
returns 0 series). Conclusion: no additional AuthorizationPolicy needed; full
evidence in sections 7–8.

**Phase 1 audit conclusion (2026-12-23T05:27–05:28Z, verification re-run
05:28:15–05:28:29Z, context `kubernetes-admin@kubernetes`):** 56
ambient-labeled pods (55 Running + Succeeded `default/vikunja-bootstrap-user-2mvwv`),
zero namespace labels, all 55 Running pods `redirection=enabled` with no
`allowedSourcePrefixes`; 21 Phase 1 Running pods across 10 workloads; 31
AuthorizationPolicies all `ZtunnelAccepted=True`; zero source `ipBlocks` live
or in repo AP manifests; all 11 Phase 1 NetworkPolicies deleted (16 unrelated
remain); no paired inner+`15008` rules remain in `default`/`immich`/`thanos`.
55 Applications Synced/Healthy; CNPG clusters default(2), immich(2),
weknora(1), woodpecker(2) healthy; independent 43-pod/UID inventory matched
KSM label (56 rows) and annotation (55 rows) sets on both `prom-kp` replicas
with 0 missing; kp targets 200 active (183 `up == 1`) and ext 15 per replica,
down 0; original 26-target Phase 0 subset up=26; remote-write failed/retried
0 with fresh queues (<15s, pending non-empty); `IstioPodNotCaptured` ALERTS 0
and notification error rate 0 on all four Prometheus pods; Thanos
`dedup=false` writers fresh/no warnings (`vmubtkube-a` 549 each, `ext` 45
each); direct LAN checks and ztunnel capacity within thresholds. Full
evidence and accepted risks: section 9.

## 4. Validation commands

Inventory/state checks (final Phase 1 live state after the 2026-12-23 audit):

```bash
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
# Expected: the current ambient-labeled pods from section 1 (2026-12-23
# Phase 1 audit: 56 = 55 Running + completed default/vikunja-bootstrap-user
# hook pod; 21 Phase 1 Running pods across 10 workloads). HPA/node drift can
# change counts, so verify the live UID set; no namespaces labeled.
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.namespace,.metadata.name,.status.phase,(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort
# Expected: 55 Running rows all "enabled" + the Succeeded bootstrap hook
# "missing"; no cni.projectcalico.org/allowedSourcePrefixes on any ambient pod.
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | .metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // empty' | wc -l
# Expected: 0.
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.action, ([.status.conditions[]? | .type+"="+.status] | join(","))] | @tsv'
# Expected: the 31 AuthorizationPolicies listed in section 2, all
# ZtunnelAccepted=True and all active on enrolled selectors (cnpg-system: 1;
# default: 2; immich: 4; istio-system: 1; monitoring: 8; projectcontour: 3;
# thanos: 8; weknora: 4).
kubectl get authorizationpolicy -A -o json \
  | jq '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
# Expected: 0 (zero live source ipBlocks; none in repo AP manifests).
kubectl get networkpolicy -A -o json \
  | jq -r '.items[] | [.metadata.namespace,.metadata.name] | @tsv' | sort
# Expected: 16 unrelated policies only (argocd 5, nats/nats, papra/docling,
# papra/papra, rustfs/rustfs + rustfs-metrics, sleep-analyzer 2, weknora 2,
# woodpecker/buildkitd + rustfs).
kubectl -n default get networkpolicy vikunja
kubectl -n projectcontour get networkpolicy python-envoy-authz
# Expected: NotFound for both — neither workload has a NetworkPolicy; the
# AuthorizationPolicy is the only ingress policy for each. All 11 Phase 1
# NetworkPolicies (including default/cnpg-default, immich/*, thanos/*, and
# monitoring/otel-agent-trace-connector) are deleted (section 9).
```

Capture alert / KSM intent-source checks (Phase 0 alert live after PR #1871
merged and ArgoCD `kube-prometheus` Synced/Healthy; run against both
Prometheus replicas; counts below are the final Phase 1 audit observations):

```bash
kubectl -n monitoring get prometheusrule istio-alerts -o json \
  | jq -r '.spec.groups[].rules[] | select(.alert=="IstioPodNotCaptured") | [.alert,.labels.severity,.for] | @tsv'
# Expected: IstioPodNotCaptured	warning	5m.
kubectl -n monitoring get deploy prom-kube-state-metrics -o json \
  | jq -r '.spec.template.spec.containers[0].args[]' | grep -E 'metric-(labels|annotations)-allowlist'
# Expected: --metric-labels-allowlist=pods=[istio.io/dataplane-mode],namespaces=[istio.io/dataplane-mode]
# and --metric-annotations-allowlist=pods=[ambient.istio.io/redirection].
# kube-state-metrics has two replicas; deduplicate by (namespace, pod, uid)
# before counting — raw counts are doubled.
# Build live UID sets once, then run the same checks on both replicas:
kubectl get pods -A -o json \
  | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort > /tmp/live-ambient-pods.tsv
kubectl get pods -A -o json \
  | jq -r '.items[] | select(.status.phase=="Running" and (.spec.hostNetwork|not) and (.metadata.labels["istio.io/dataplane-mode"]=="ambient")) | [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort > /tmp/live-running-ambient-pods.tsv
POD=prometheus-prom-kp-prometheus-0
PORT=19090
kubectl -n monitoring port-forward pod/$POD $PORT:9090 >/tmp/prom-pf.log 2>&1 &
PROMF=$!
trap 'kill "$PROMF" 2>/dev/null || true' EXIT
sleep 1
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"}))' \
  | jq -r '.data.result[0].value[1] // "missing"'
# Expected: 56 (the live ambient-labeled pod count at the 2026-12-23 audit;
# HPA/node replicas update it).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"}))' \
  | jq -r '.data.result[0].value[1] // "missing"'
# Expected: 55 (every Running ambient pod; completed bootstrap pod lacks it).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace) (kube_namespace_labels))' \
  | jq -r '.data.result[0].value[1] // "missing"'
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode=~".+"}))' \
  | jq -r '.data.result[0].value[1] // "0"'
# Expected: 27 namespaces at the 2026-12-22 audit (re-check live;
# deduplicated, raw count(kube_namespace_labels) is 54 because KSM has two
# replicas); ambient-labeled namespace count 0.
# Full UID-set check (diff -u must be empty); compare each replica's TSV with
# the live TSV:
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"} == 1)' \
  | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-labels-$POD.tsv"
diff -u /tmp/live-ambient-pods.tsv "/tmp/ksm-labels-$POD.tsv"
# Expected: empty diff (56 rows, equal to live ambient-labeled pod UIDs).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"} == 1)' \
  | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-annotations-$POD.tsv"
diff -u /tmp/live-running-ambient-pods.tsv "/tmp/ksm-annotations-$POD.tsv"
# Expected: empty diff (55 rows, equal to live Running ambient pod UIDs).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/rules" \
  | jq -r '.data.groups[] | select(.name=="istio") | .rules[] | select(.name=="IstioPodNotCaptured") | [.name,.state,.health] | @tsv'
# Expected: IstioPodNotCaptured	inactive	ok normally; firing only if a real uncaptured pod exists.
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
# Expected: 0.
kill "$PROMF" 2>/dev/null || true
trap - EXIT
```

Repeat the same block with `POD=prometheus-prom-kp-prometheus-1` and a
different local `PORT` (e.g. `19091`) — the block kills its own port-forward
on exit, so the second run is independent — including both `diff -u` UID-set
checks; each replica's TSV must diff empty against the live ambient/Running TSV sets,
and both replicas must independently report the rule healthy/inactive with
`ALERTS` empty. The alert-only KSM metrics are dropped from Thanos remote
write: querying `kube_pod_labels`, `kube_pod_annotations`, and
`kube_namespace_labels` through `thanos-query` returns status success with 0
series.

ztunnel workload identity via `config_dump` (never print or store the full
dump — it contains workload certificates):

```bash
ZTUNNEL=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZTUNNEL" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true' EXIT
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace == "projectcontour" and .serviceAccount == "envoy") | [.name, .serviceAccount, .protocol] | @tsv'
# Expected: 5 envoy rows, protocol HBONE. One dump serializes the cluster-wide
# workload store, so any ztunnel pod should list all enrolled workloads.
kill "$ZTPF" 2>/dev/null || true
trap - EXIT
```

HBONE access-log / deny-log evidence (record identities and `dst.hbone_addr`,
not certificates):

```bash
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 \
  | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/projectcontour/sa/(envoy|python-envoy-authz)"|dst[.]identity="spiffe://cluster[.]local/ns/(projectcontour/sa/python-envoy-authz|default/sa/vikunja)"' \
  | grep -E 'dst[.]hbone_addr=[^ ]*:(5000|5001|3456)'
# Expected: lines for Envoy -> authz:5000, Vikunja -> authz:5001, authz -> Vikunja:3456, Envoy -> Vikunja:3456.
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 \
  | grep -E 'allow policies exist, but none allowed' || true
# Expected: one line per denied probe; the message means an ALLOW policy exists but none allowed the source.
```

Probe Jobs. Use the reusable helper from the plan
(`docs/superpowers/plans/2026-12-20-istio-ambient.md`, "Temporary probe Job
helper" — `/tmp/istio-probe-job.sh`). Requirements every probe Job must meet:

- **Job-owned** (never a bare Pod, so the production Envoy DaemonSet cannot
  adopt it) with `backoffLimit: 0` and `activeDeadlineSeconds: 90`.
- **Never-true readinessGate** (`test.somemissing.info/never-ready`) so the
  probe never joins Service endpoints.
- `automountServiceAccountToken: false`.
- **Explicit cleanup** (`kubectl -n <ns> delete job <name> --wait=true
  --cascade=foreground`); confirm no probe Jobs remain afterwards
  (`kubectl get jobs -A | grep -E 'authz-|vikunja-deny-' || true`).
- For `:5000` probes outside `projectcontour`, mount a temporary Secret with
  only the public `ca.crt` (never the private key) and delete it afterwards;
  `PROBE_IMAGE` is the authz container image, which already contains
  `grpc_health_probe` and `/bin/sh` (verified live).

Positive probes (same protocol as production traffic):

```bash
AUTHZ_IP=$(kubectl -n projectcontour get pods -l app=python-envoy-authz -o jsonpath='{.items[0].status.podIP}')
PROBE_IMAGE=$(kubectl -n projectcontour get deploy python-envoy-authz -o jsonpath='{.spec.template.spec.containers[?(@.name=="python-envoy-authz")].image}')

# Envoy -> authz:5000 (TLS gRPC)
/tmp/istio-probe-job.sh authz-envoy-5000 projectcontour 'app=envoy,istio.io/dataplane-mode=ambient' envoy "$PROBE_IMAGE" "grpc_health_probe -addr=${AUTHZ_IP}:5000 -tls -tls-ca-cert=/var/lib/tls/ca.crt -tls-server-name=python-envoy-authz" true
# Expected: Job succeeded, grpc_health_probe reports SERVING.

# Vikunja -> authz:5001 (HTTPS health)
/tmp/istio-probe-job.sh authz-vikunja-5001 default 'app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja,istio.io/dataplane-mode=ambient' vikunja curlimages/curl:8.11.1 'curl -sk --max-time 5 -o /dev/null -w "%{http_code}\n" https://python-envoy-authz.projectcontour:5001/healthz'
# Expected: 200.

# authz -> Vikunja:3456 (HTTP API)
/tmp/istio-probe-job.sh vikunja-authz-allow projectcontour 'app=python-envoy-authz,istio.io/dataplane-mode=ambient' python-envoy-authz registry.apps.nickv.me/library/busybox:1.38.0 'wget -T 10 -qO- http://vikunja.default.svc.cluster.local/api/v1/info'
# Expected: Job succeeded and returns Vikunja info JSON.
```

Negative probes (ambient pods; the Istio principal/port is what is tested —
all must fail and be visible in the destination ztunnel deny log):

```bash
# Wrong SA (default SA on ambient probe with authz labels) -> Vikunja:3456
/tmp/istio-probe-job.sh vikunja-deny-authz-default projectcontour 'app=python-envoy-authz,istio.io/dataplane-mode=ambient' default curlimages/curl:8.11.1 'curl -sS --max-time 5 -o /dev/null -w "%{http_code}\n" http://vikunja.default.svc.cluster.local/api/v1/info'
# Wrong SA (default SA on ambient probe with Envoy labels) -> Vikunja:3456
/tmp/istio-probe-job.sh vikunja-deny-envoy-default projectcontour 'app=envoy,istio.io/dataplane-mode=ambient' default curlimages/curl:8.11.1 'curl -sS --max-time 5 -o /dev/null -w "%{http_code}\n" http://vikunja.default.svc.cluster.local/api/v1/info'
# Wrong port (Envoy principal, ambient) -> authz:5001
/tmp/istio-probe-job.sh authz-deny-envoy-5001 projectcontour 'app=envoy,istio.io/dataplane-mode=ambient' envoy curlimages/curl:8.11.1 'curl -sk --max-time 5 -o /dev/null -w "%{http_code}\n" https://python-envoy-authz.projectcontour:5001/healthz'
# Plaintext / non-ambient (no ambient label, default SA) -> Vikunja:3456 and authz:5001
/tmp/istio-probe-job.sh vikunja-deny-plaintext-authz projectcontour 'app=python-envoy-authz' default curlimages/curl:8.11.1 'curl -sS --max-time 5 -o /dev/null -w "%{http_code}\n" http://vikunja.default.svc.cluster.local/api/v1/info'
/tmp/istio-probe-job.sh authz-deny-plaintext-vikunja default 'app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja' default curlimages/curl:8.11.1 'curl -sk --max-time 5 -o /dev/null -w "%{http_code}\n" https://python-envoy-authz.projectcontour:5001/healthz'
# Expected: every Job fails (no output/timeout), and the destination ztunnel
# logs an 'allow policies exist, but none allowed' rejection naming the source
# identity (e.g. projectcontour/sa/default) or noting no source identity.
```

Rules of evidence:

- **Never use `time_connect` as the policy signal** — ambient outbound accepts
  the local TCP connection before the upstream policy check, so connect
  latency looks normal even when the policy denies.
- **Never print private keys, client certificates, or Secret values** in
  command output or logs; probe output records identity/status only.
- **Record which layer denied**: the destination **ztunnel policy log**
  (`allow policies exist, but none allowed`) is the authoritative ambient
  denial signal; do not assume HBONE vs Calico. Calico's role for HBONE
  traffic is `15008`-label admission only — it cannot see the inner port — so
  claim Calico inner-port enforcement only for non-meshed/plaintext traffic
  and only with evidence.

CNPG-specific validation (ztunnel `config_dump` filtered for `default-1`/
`default-2`, replication/caller checks, operator/Prometheus/Barman status,
and CNPG negative probes) is in section 7; the same rules of evidence apply —
filter the dump and never print or save the full output (it contains workload
certificates). Thanos-specific validation (identity/automount check, filtered
ztunnel dump and access/deny log filters, Prometheus/Thanos freshness,
`up == 1` targets, historical read, per-store cache hits/errors, policy `yq`
assertions, and the approved Job-owned probe procedure with cleanup) is in
section 8; the same rules apply.

## 5. Rollback order

Strict reverse order, always: **PR 6 → PR 5 → PR 4 → PR 3 → PR 2 → PR 1.**
Never revert an earlier PR while a later one is live — reverting an earlier
phase removes identities or allowances that later ALLOW policies depend on.

Mesh-wide default deny: `AuthorizationPolicy/allow-nothing` in `istio-system`
(`istio-authorizationpolicy-mesh-default-deny.yaml`) applies to every enrolled
workload, so **removing a workload's sole ALLOW policy denies all its captured
inbound traffic** instead of restoring default-allow. Removing `allow-nothing`
itself restores default-allow for any enrolled workload without its own ALLOW
policy (a security relaxation). If a negative test unexpectedly succeeds, stop
and investigate — do not "fix" it by removing a policy as a mitigation.

Enrollment rollbacks (labels/SA first, NetworkPolicy after rollout):

1. **PR 6** — revert first; the sole Vikunja ALLOW policy disappears.
   Vikunja no longer has a NetworkPolicy, so no Calico rule restricts its
   ingress after that; Envoy/authz remain enrolled.
2. **PR 5** (authz) — remove the authz ambient label and the dedicated SA
   reference first and wait for both authz pods to roll out out of mesh (the
   PR 4 policy becomes inert; authz no longer has a NetworkPolicy, so no
   NetworkPolicy changes are needed); **then** delete the
   `projectcontour/python-envoy-authz` SA after the rollout completes.
3. **PR 4** — revert only after PR 5 is reverted; while authz is unmeshed the
   revert is a no-op.
4. **PR 3** (Vikunja) — after PR 6/5/4 are reverted: remove the Vikunja
   ambient label and SA reference, wait for the rollout, then delete the
   `default/vikunja` SA. Vikunja no longer has a NetworkPolicy, so no
   NetworkPolicy changes are needed.
5. **PR 2** (Envoy) — only after PR 6→5→4→3 are reverted: remove the Envoy
   ambient label and the `ambient.istio.io/bypass-inbound-capture` annotation
   and wait for the Envoy DaemonSet rollout (`maxUnavailable: 0`) to finish
   with unenrolled pods. The DaemonSet rollout drain/preStop can take up to
   `terminationGracePeriodSeconds: 300s` per pod — **wait for old pods to
   delete rather than forcing them**. Confirm all 5 Envoy pods Ready and
   external traffic working. No SA/NetworkPolicy changes belong to PR 2.
6. **PR 1** — revert only if no later phase is live. Unenroll all pods before
   removing CNI/ztunnel.

A single combined revert is insufficient on its own: labels, ServiceAccounts,
and ALLOW policies would all change at once while old ambient pods may still
be serving.

CNPG default cluster (section 7): rollback order is PR 3 → partially PR 1;
PR 2 is permanent. `spec.serviceAccountName` is immutable once set, so keep
`ServiceAccount/cnpg-default` and its RoleBindings through any rollback (the
PR 2 RoleBinding migration worked around CNPG's create-only
`createRoleBinding` bug, upstream #11332). Under the mesh-wide default deny
(`istio-system/allow-nothing`), complete the ambient-label removal and
rolling restart so **all** CNPG pods are unmeshed **before** removing the
`cnpg-default-allow` ALLOW policy — removing the sole ALLOW policy while the
pods remain enrolled denies their captured inbound traffic (fail-closed);
removing `allow-nothing` itself restores default-allow (a security
relaxation). Deleting the inherited ambient label does not unlabel running
pods, so label removal requires a new rolling restart; if PR 4 already
removed the rollout-only `restartedAt` annotation, a PR 3 rollback must
re-add a temporary new `restartedAt` value and remove it after the rollout.
Preserve the `ServiceAccount/cnpg-default` manifest in Git; revert only the
policies/bootstrap-Job changes of PR 1 if desired.

**Phase 1 shared callers and retirement (section 9):** strict reverse rollback
order is **retirement → Alertmanager → otel-logs → projectcontour collector →
central collector → connector → gateway → Grafana → prometheus-kp →
prometheus-ext → CNPG operator**. Reverting the retirement PR restores the
original Phase 1 PodCIDR rules/NPs and router hostname/port 80, and removes
the query `9090` open rule, but it does **not** restore IP fallbacks for
Phase 1-new destinations. Handle still-captured dependents first: `prom-kp`
→ Alertmanager/OTel; `prometheus-ext`/`prom-grafana` → Alertmanager;
`gateway` → connector; all three router writers need the restored `19291`
`ipBlock` before leaving the mesh. Never remove an ALLOW policy or SA while
its workload is still captured.

Full uninstall (only after every enrollment is reverted):

1. Disable the ArgoCD root app auto-sync/`selfHeal` first for an emergency
   manual teardown, so the root app does not recreate deleted child
   Applications; verify the Istio child Applications and their pods are
   removed (normal rollback is a Git revert instead).
2. Delete the orphaned `ValidatingWebhookConfiguration/istiod-default-validator`
   **before** deleting istiod/namespace/CRDs, and verify
   `kubectl get validatingwebhookconfiguration` shows no stale Istio webhook
   pointing at a deleted service (it becomes fail-closed).
3. Recover stale per-node CNI state: let `istio-cni-node` terminate
   gracefully so it cleans its plugin entry; if any node retains a stale
   `istio-cni` entry in `/etc/cni/net.d/10-calico.conflist` or a missing
   `/opt/cni/bin/istio-cni`, remove **only the `istio-cni` plugin entry
   (never the Calico plugin)** before removing the binary by hand.
4. Manually delete the orphaned Istio CRDs (the base app's `prune: false` and
   missing `resources-finalizer.argocd.argoproj.io` finalizer leave the 15
   CRDs, `ServiceAccount/istio-reader-service-account`, and the webhook
   orphaned on Application deletion).
5. Verify fresh pods on **every** node after rollback: pod creation, DNS, and
   HTTP all work per node (re-run the all-node CNI smoke test).

## 6. Operational notes

- **Do not add a restrictive `AuthorizationPolicy` to Envoy ingress** (keep
  `envoy-allow-all` in `istio-authorizationpolicy-mesh-default-deny.yaml` as
  its only policy: Envoy's inbound bypass still accepts HBONE from meshed
  callers, which the mesh-wide default deny would otherwise reject) and do
  not set a
  namespace-wide `PeerAuthentication: STRICT`. Envoy must keep accepting
  non-mesh traffic from the external `envoy-lb` (protected by
  Contour/application TLS and client certificates, not Istio mTLS); the
  certless route should still return 403 with `x-envoy-response-flags: UAEX`.
- **`15008` and `169.254.7.127/32` rules matter only where a NetworkPolicy
  still exists.** After Phase 1 retirement, every Phase 1 transitional NP
  (including the trace connector's own NP) is deleted; only unrelated
  unmeshed/boundary policies remain. For unmeshed and source-restricted
  policies, keep `15008` on source-specific rules and never add a
  from-less/open `15008` rule. A boundary workload with an allow-all
  AuthorizationPolicy (rule 4c) is the exception: its from-all `15008` rule
  is equivalent to the plaintext from-all ports that policy already admits,
  and ztunnel still enforces the allow-all AuthorizationPolicy on the inner
  port. Allow `169.254.7.127/32` where kubelet probes need it. A meshed
  workload with no NetworkPolicy needs neither; its probes bypass ztunnel.
- **Link-local reach is broad after Phase 1 NP deletion (accepted risk).**
  Any host-network process on the same node can reach every port on the
  formerly-NP-selected pods through `169.254.7.127/32` and bypass ztunnel
  (for example CNPG `5432`, Thanos `10901`, memcached `11211`). This matches
  design rule 4 and is already true for workloads that never had a
  NetworkPolicy; node access control remains the boundary. A probe-only NP
  would reintroduce the second policy layer and is out of scope unless a new
  design says otherwise.
- **Negative probes must record the denial layer** (ztunnel policy log vs any
  Calico evidence) rather than assuming which layer saw the HBONE flow.
- **CNPG default cluster** is enrolled (section 7): its AuthorizationPolicy is
  principal-only (`vikunja` 5432; `cnpg-default` 5432/8000; `cnpg-manager`
  8000; `prom-kp-prometheus` 9187), the transitional NetworkPolicy is deleted,
  and `workloadSourceSpoofing` remains unset/Disabled with no
  `allowedSourcePrefixes` annotation on any pod. The operator is captured
  (`cnpg-system/sa/cnpg-manager`, automount API default true) and allowed on
  instance/status `8000`; its `9443` admission-webhook rule is from-less
  (design rule 3).
- **CNPG webhook depends on ztunnel on the operator node.** Nine CNPG
  admission webhooks are `failurePolicy: Fail` and call
  `cnpg-webhook-service:443` → pod `9443`. If ztunnel on the operator's node
  is down, admission calls fail and block CNPG CR writes, including
  ScheduledBackup creation. Mitigations are the existing ztunnel alerts
  (`IstioZtunnelDaemonSetNotReady`, `IstioZtunnelDown`), the pre-staged
  from-less `9443` ALLOW policy, sequential rollout, and operator rollback.
  Any ad-hoc `kube-apiserver` pod-proxy request to CNPG instance `8000` is
  denied after retirement (no source `ipBlock`); do not add an API-server
  allowance for it.
- **Thanos stack** is enrolled (section 8): its eight ALLOW policies are the
  only access policy on the meshed workloads; all seven Thanos
  NetworkPolicies are deleted and no PodCIDR `ipBlock` remains.
  `thanos-query` has **no NetworkPolicy** and its `9090` port is a from-less
  design rule 2 open rule, while `10901` stays principal-only; a manifest
  change that drops its ambient label is still total fail-open (`10901`
  plaintext open as well). Metrics/admin/peer ports (`10902`, `8080`, `9150`)
  are principal-only, and the router `19291` is principal-only for the three
  captured writers (the external `docker01` Prometheus retired 2026-12-23; the
  router Service lost its hostname/port-80 alias). Ingestor `19291` has no
  ingress allow rule — the live `kubectl port-forward` diagnostic works via
  the kubelet/CRI bypass; never add a permanent `19291` rule. No egress
  restrictions; `workloadSourceSpoofing` stays Disabled. Legacy query
  ClusterIP/plaintext exposure and follow-ups: section 8.
- **`IstioPodNotCaptured` capture alert** (`istio-alerts.yaml`, Phase 0):
  intent comes only from a pod or namespace label
  `istio.io/dataplane-mode: ambient` (pod label
  `istio.io/dataplane-mode: none` opts out; never inferred from policies).
  The capture signal is `ambient.istio.io/redirection=enabled` written by
  istio-cni; `hostNetwork` and completed pods are ignored. The
  kube-state-metrics label/annotation allowlists supply `kube_pod_labels`,
  `kube_namespace_labels`, and `kube_pod_annotations`, are reduced across KSM
  replicas, and are dropped from remote write (queryable only on local
  Prometheus `prometheus_vmubtkube-a`, not through Thanos). At the
  2026-12-23 Phase 1 audit, deduplicated KSM label/annotation UID sets matched
  56/55 with 0 missing on both `prom-kp` replicas, `ALERTS` for
  `IstioPodNotCaptured` was 0 with the rule inactive/ok and notification error
  rate 0 on all four Prometheus pods (`prom-kp` 0/1, `prom-ext` 0/1).
  How a pod can be uncaptured (from the istio-cni 1.32.2 source,
  `cni/pkg/plugin/plugin.go` and `cni/pkg/nodeagent/informers.go`; not tested
  by forcing the failures):
  - The plugin cannot reach the node agent, or the agent cannot enroll the
    pod: pod creation fails, so no uncaptured pod exists.
  - The plugin cannot read the pod or namespace from the API server: with
    `ENABLE_AMBIENT_DETECTION_RETRY=false` it retries once and then lets the
    pod start uncaptured. The agent also watches pods, and on a later update
    it enrolls any labeled pod that lacks the annotation, retrying temporary
    errors without limit. The gap is normally brief.
  - That later enrollment fails with an error the agent does not retry, such
    as a failure to apply iptables rules: the pod stays uncaptured. The agent
    logs `Failed capturing pod, will not retry` and this alert fires.

  A pod that is already captured does not lose capture in normal operation,
  and a ztunnel outage fails closed. Do not justify a second policy layer with
  capture loss. When the alert fires, check the istio-cni logs on the node and
  recreate the pod; do not delete the alert. Accepted Phase 0 limitations: a
  chart upgrade that drops a pod's last ambient label also drops declared
  intent, so the alert cannot see that pod (namespace labeling in design
  Phases 2–3 closes this for candidate namespaces; a static selector list
  for pod opt-in workloads such as `media` is deferred to a later phase); if
  an unplanned reboot loses in-pod capture rules while the
  `redirection=enabled` annotation remains (rule 7), the annotation-based
  alert cannot detect that either; and the annotation signal is verified on
  every Running ambient pod including `bypass-inbound-capture` pods (Envoy
  and `weknora-frontend`) — if a future Istio upgrade stops annotating bypass
  pods, the alert needs another capture signal.
- **New-node taint** (`cni.istio.io/not-ready:NoSchedule`): future
  non-bootstrap nodes register with
  `--register-with-taints=cni.istio.io/not-ready:NoSchedule` (canonical
  empty-value `key:effect` form) via `KUBELET_EXTRA_ARGS` in
  `~/Documents/workspace/infra/k8s/k8s-setup-user-data.sh` (commit
  `d94a043454849fdfff36916571f9d098c9f1d740` in the local-only repo). The
  bootstrap node (hostname ending `01`, fresh `kubeadm init`) is deliberately
  excluded so istiod/CoreDNS/ArgoCD can schedule before any istiod exists to
  untaint it. Istiod's untaint controller removes the taint on joining nodes
  once istio-cni and ztunnel are Ready, which depends on `ztunnel` and
  `istio-cni-node` tolerating all `NoSchedule` taints (verified live; a chart
  upgrade dropping that toleration would leave new nodes tainted forever).
  Existing nodes are unchanged; a fresh-cluster rebuild with tainted workers
  also requires the bootstrap path recorded in `docs/outstanding.md` (initial
  workers untainted, or ArgoCD/istiod installed independently until istiod
  runs). The new-node join check is deferred to the design's Phase 4.
- **Calico `NetworkPolicy` appears only in the pattern's NetworkPolicy
  cases** (see "NetworkPolicy and AuthorizationPolicy pattern" above):
  unmeshed workloads and `bypass-inbound-capture` boundary workloads. Phase 1
  transitional `ipBlock` policies are all deleted; for meshed HBONE traffic
  Calico sees only the outer port `15008`; it cannot enforce the inner port
  or the identity.
- **Calico `workloadSourceSpoofing` is left at its default** (`Disabled`)
  because Istio 1.32.2 adds no `cni.projectcalico.org/allowedSourcePrefixes`
  annotation to any pod, so `Any` would exempt nothing while letting any pod
  author set the annotation. If RPF drops are actually observed, add the
  Felix gate (`workloadSourceSpoofing: Any` on `FelixConfiguration/default`)
  and the narrow PodCIDR annotation (`192.168.224.0/20`, never `0.0.0.0/0`)
  **together**, plus an admission-restriction follow-up for the annotation.
- **Envoy carries the Alpha `ambient.istio.io/bypass-inbound-capture: "true"`
  annotation**: external inbound bypasses ztunnel entirely, while outbound
  still depends on ztunnel (Envoy stays Ready if ztunnel fails but its
  outbound calls fail). Ztunnel availability is alerted by
  `IstioZtunnelDaemonSetNotReady` (a node without a Ready ztunnel pod —
  warning after 2m) and `IstioZtunnelDown` (no
  `istio_build{component="ztunnel"}` metrics at all — critical after 1m) in
  `istio-alerts.yaml`; Envoy's inbound bypass means either alert can fire
  while Envoy itself stays Ready.
- **ztunnel resource limits remain low**: requests `50m`/`128Mi`, limits
  `500m`/`512Mi`. At the 2026-12-23 Phase 1 audit the DaemonSet was 8/8 Ready
  with 0 restarts, max CPU 0.135 cores, max memory 62.6Mi, and only low
  background CFS throttling (`8z55g` 0.043, `g9mzw` 0.003, `skdq8` 0.002
  periods/s at 10m; 0.077/0.007/0.003 at 5m), non-sustained and below
  thresholds. Capturing shared callers expands the ztunnel fail-closed scope
  (scrapes, alerting, Grafana, OTel ingestion, and CNPG operator
  reconciliation depend on ztunnel on their nodes). Stop and roll back if any
  ztunnel pod sustains CPU above `0.4` cores (80% of the `500m` limit),
  memory above `400Mi` (80% of `512Mi`), or sustained CFS throttling. Do not
  remove the DaemonSets; ambient requires CNI + ztunnel on every node hosting
  enrolled pods.
- **ztunnel upgrades.** Any change to the ztunnel pod template, including an
  automatically merged Istio patch, replaces ztunnel on every node.
  - *Handover:* the DaemonSet uses `maxSurge: 1` and `maxUnavailable: 0`, so
    the new ztunnel is Ready before the old one stops. New connections use the
    new one. The old one lets existing connections finish for 295s
    (`terminationGracePeriodSeconds: 300` less 5s that ztunnel keeps in
    reserve), then closes the rest. The chart passes the value to ztunnel, so
    no other drain setting is needed.
  - *Rollout:* the DaemonSet controller does not wait for a draining pod
    before it moves to the next node, so several nodes can drain at once.
    ArgoCD can show the app as Progressing until the last old pod exits.
  - *What still gets cut:* connections that outlast the drain. From 05:46Z to
    about 15:40Z on 2026-12-23, ztunnel logged 3,740 completed inbound
    connections: 705 lasted over 30s, 356 over 5m and 106 over 1h. Connections
    still open were not counted. The longest-lived were OTel, Valkey, Postgres
    and Thanos gRPC; those clients must reconnect.
  - *Alerting:* a draining pod is not Ready, and the DaemonSet status then
    counts its node as not Ready even though the new pod is serving.
    `IstioZtunnelDaemonSetNotReady` therefore counts nodes with a Ready
    ztunnel pod instead of reading that status.
  - *Node reboot:* kubelet stops critical pods, including ztunnel, after 30s
    (`shutdownGracePeriodCriticalPods`), whatever the pod's own grace period.
    Ordinary pods have already stopped by then.
  - *Possible later improvement, out of scope for this roll-out:* a CI test
    that upgrades Istio under load in a disposable cluster and fails on dropped
    connections or wrong allow/deny results. It needs a runner that can host a
    nested cluster. A CI check for lost ambient labels is not planned, because
    namespace labels (Phase 2 onward) cover most workloads.
- **Prometheus rollout transient.** During rolling capture an old unmeshed
  Prometheus replica scraping a newly captured pod's `8080` reloader port can
  be briefly denied (and principal-only scrape ports can gap similarly) while
  the second replica continues; wait for rollout settle before judging
  targets, and require all targets `up == 1` after completion. `prom-kp`
  keeps automount true for Kubernetes SD; `prometheus-ext` has automount
  false and static scrape config.
- **Legacy plaintext/no-auth endpoints remain a follow-up.**
  `prometheus.k8s.somemissing.info` and
  `prometheus-ext.k8s.somemissing.info` serve plain HTTP without auth on
  design rule 2 open `9090`; Grafana `3000`, `thanos-query` `9090`, OTel
  gateway `4317`/`4318`, central collector `4317`/`4318`/`5140` (TCP) and the
  CNPG webhook `9443` stay open by design rule 2/3. Syslog is plaintext and
  UDP syslog bypasses ztunnel; application TLS/auth remains the boundary on
  those ports. Moving the remaining LAN endpoints to external-dns TLS/auth is
  deferred, not solved by Phase 1.
- **No namespace labels yet.** Phase 1 remained pod-level; `monitoring` and
  `cnpg-system` namespace labels and `barman-cloud` enrollment are deferred
  follow-ups (labeling `monitoring` now would capture many unmeshed
  exporters/workloads on SA `default` or without ALLOW policies).
- **Gateway API/waypoint deferred**: no Gateway API CRDs are installed and
  none are needed for L4 ztunnel policies; adding a waypoint later requires
  pinned Gateway API CRDs and a separate design.
- **`grpc_health_probe` on `:5000` is same-protocol** (TLS gRPC) with
  production ext_authz traffic; HTTP probes against `:5000` would not be a
  valid policy test.
- **No sidecar mode, no STRICT PeerAuthentication** in this design; each
  enrolled workload's ALLOW policies already reject plaintext/no-identity
  traffic on protected ports.

## 7. CNPG default cluster enrollment

Enrolled 2026-12-21 (PRs 1–3; design
`docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md`), audited
read-only on 2026-12-22T01:45Z, then PR 4 narrowed the NetworkPolicy to the
target shape and removed the rollout-only restart annotation. **Phase 1
(2026-12-22/23) captured the CNPG operator
(`cnpg-system/cnpg-controller-manager`, SA `cnpg-manager`) and Prometheus
(`prom-kp-prometheus`), and the retirement PR deleted
`NetworkPolicy/default/cnpg-default` and removed every source `ipBlock` from
`cnpg-default-allow`.** Final state: one policy layer per the pattern above —
the principal-only AuthorizationPolicies are the only access policy on the
meshed CNPG pods, and no NetworkPolicy exists. The 2026-12-22 audit rows and
transitional NetworkPolicy description below are preserved as historical.

### Enrolled workloads and identities

- `default-1` (primary at audit time, `192.168.232.172`) and `default-2`
  (replica, `192.168.231.198`), SA `cnpg-default` →
  `cluster.local/ns/default/sa/cnpg-default`, ambient, automount false.
- `default/vikunja-bootstrap-user` hook Job pod (completed): SA `vikunja`,
  ambient, labeled `app.kubernetes.io/component: vikunja-bootstrap`,
  automount false; reaches Postgres over HBONE as `default/sa/vikunja`. At the
  2026-12-23 Phase 1 audit the completed pod was
  `default/vikunja-bootstrap-user-2mvwv`; `...-vn7w9` was the earlier audit
  observation.
- Phase 0/1 enrollment is pod-level: `spec.inheritedMetadata.labels:
  istio.io/dataplane-mode: ambient` on the Cluster; no namespace label yet
  (rule 6: later design phases perform namespace switches).
- Enrolled by Phase 1: CNPG operator Deployment `cnpg-controller-manager`
  (1 pod, SA `cnpg-manager`, automount unset = API default true, ambient) and
  `prom-kp-prometheus` (2 pods, SA `prom-kp-prometheus`, automount true,
  ambient; `prometheus-ext` does not select the Postgres PodMonitor).
- Unmeshed (2026-12-23): `barman-cloud` plugin Deployment (`cnpg-system`,
  SA `plugin-barman-cloud`), the rest of `monitoring`, and the
  `weknora`/`woodpecker` CNPG clusters. Historical 2026-12-22 audit state:
  CNPG operator, `barman-cloud`, and Prometheus were listed as unmeshed.

### Policies

`AuthorizationPolicy/default/cnpg-default-allow`
(`istio-authorizationpolicy-cnpg-default.yaml`) selects
`cnpg.io/cluster: default`, action `ALLOW`, `ZtunnelAccepted=True`, with the
final Phase 1 principal-only rules (no source `ipBlocks` live or in repo):

| Source | Destination ports |
|---|---|
| principal `cluster.local/ns/default/sa/vikunja` | `5432` |
| principal `cluster.local/ns/default/sa/cnpg-default` | `5432`, `8000` |
| principal `cluster.local/ns/cnpg-system/sa/cnpg-manager` | `8000` |
| principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` | `9187` |

All four principals are captured (Phase 1 operator and Prometheus included).
Port `5432` is principal-only, so plaintext DB clients are rejected even with
matching pod labels; status `8000` and metrics `9187` are principal-only after
retirement (the former combined `ipBlock` rule is gone). Link-local kubelet
probes bypass ztunnel on the now-NetworkPolicy-free CNPG pods; broad link-local
reach is accepted risk (sections 6, 9).

New `AuthorizationPolicy/cnpg-system/cnpg-operator-allow`
(`istio-authorizationpolicy-cnpg-operator.yaml`) selects
`app.kubernetes.io/name: cloudnative-pg`, action `ALLOW`,
`ZtunnelAccepted=True`, with one from-less rule on port `9443` (design rule 3
kube-apiserver admission-webhook exception; port `8080` metrics stays closed,
no source predicate). Nine CNPG admission webhooks are `failurePolicy: Fail` and
depend on ztunnel on the operator node (accepted risk, sections 6 and 9).

**Historical transitional NetworkPolicy (deleted 2026-12-23):**
`NetworkPolicy/cnpg-default` (`cluster.default.yaml`) was the pre-retirement
transitional rule-4b shape below; it no longer exists and no paired
inner-port + `15008` rule remains. The historical shape at the 2026-12-22 audit
was ingress-only, no egress, no from-less rule:

| From (historical) | Ports |
|---|---|
| same-namespace pods labeled `app.kubernetes.io/name: vikunja` + `app.kubernetes.io/instance: vikunja`, or `app.kubernetes.io/component: vikunja-bootstrap` | TCP `15008` only |
| same-namespace pods labeled `cnpg.io/cluster: default` (CNPG self) | TCP `15008` only |
| `monitoring` namespace + `app.kubernetes.io/name: prometheus` | TCP `9187` |
| `cnpg-system` namespace + `app.kubernetes.io/name: cloudnative-pg` | TCP `8000` |
| `ipBlock 169.254.7.127/32` (kubelet probe SNAT) | TCP `8000` |

`workloadSourceSpoofing` remains Disabled with no `allowedSourcePrefixes`
annotation on any pod; if RPF drops are observed, add
`FelixConfiguration/default` `workloadSourceSpoofing: Any` and the narrow
`192.168.224.0/20` annotation together, plus an admission-restriction
follow-up. The mesh-wide `istio-system/allow-nothing` default deny and the
boundary `projectcontour/envoy-allow-all` are unchanged.

### Observed traffic matrix (2026-12-22T01:45Z, historical)

| Source | Destination | Port | Meshed? | Enforcement / observation |
|---|---|---|---|---|
| Vikunja (`default/sa/vikunja`) | CNPG primary | `5432` | HBONE | `cnpg-default-allow` principal; four idle connections observed in `pg_stat_activity` |
| Vikunja bootstrap Job (`default/sa/vikunja`) | CNPG | `5432` | HBONE | Same principal; hook succeeded |
| CNPG self (`default/sa/cnpg-default`) | peer CNPG pods | `5432`, `8000` | HBONE | `default-2` streaming replication from `default-1`; peer isolation checks on `8000` |
| CNPG operator (`cnpg-system`, unmeshed) | CNPG pods | `8000` | Plaintext | NetworkPolicy selector + `ipBlock` rule; no operator connection to `5432` observed |
| Prometheus (`monitoring`, unmeshed) | CNPG pods | `9187` | Plaintext | NetworkPolicy selector + `ipBlock` rule; `up == 1` for both PodMonitor targets |
| Kubelet probes (link-local) | CNPG pods | `8000` | Unmeshed | NetworkPolicy `169.254.7.127/32` rule only |
| Barman plugin sidecar | S3 (`vmubthh01.s.nickv.me`) | `443` | Unmeshed (egress) | Outbound HTTPS; no egress policy |

Historical audit conclusion (2026-12-22T01:45Z): only the expected callers were observed — `pg_stat_activity`
showed only `default-2` streaming replication and the four idle `vikunja`
connections from `192.168.232.161`, with no unexpected DB clients and no
operator connection to `5432`; no additional AuthorizationPolicy was needed at
that stage.

**Final Phase 1 traffic state (2026-12-23T05:27–05:28Z):**

| Source | Destination | Port | Enforcement / observation |
|---|---|---|---|
| CNPG operator (captured SA `cnpg-manager`, 1 pod, automount unset/API default true) | `default`/`immich` CNPG status | `8000` | Principal in `cnpg-default-allow` and `immich-postgres-allow`; no NetworkPolicy/ipBlock; operator also reaches unmeshed `weknora`/`woodpecker` plaintext passthrough |
| `prom-kp-prometheus` (captured, 2 pods) | `default`/`immich` CNPG metrics | `9187` | Principal in both CNPG APs; no NetworkPolicy/ipBlock; `prometheus-ext` does not select the Postgres PodMonitor |
| kube-apiserver | CNPG operator webhook `cnpg-webhook-service:443` → `9443` | `9443` | From-less open design rule 3 exception in `cnpg-system/cnpg-operator-allow`; nine `failurePolicy: Fail` webhooks depend on ztunnel on operator node |
| Kubelet probes (link-local `169.254.7.127/32`) | CNPG pods | `8000` | NetworkPolicy deleted; probes bypass ztunnel (broad link-local reach accepted risk) |
| Barman plugin sidecar (unmeshed) | S3 (`vmubthh01.s.nickv.me`) | `443` | Outbound HTTPS; no egress policy; `barman-cloud` remains unmeshed |

CNPG clusters `default`(2), `immich`(2), `weknora`(1), `woodpecker`(2) were all
healthy at the Phase 1 audit; `cnpg-operator-allow` and the final
principal-only `cnpg-default-allow` are live with `ZtunnelAccepted=True`; no
source `ipBlocks` remain and `NetworkPolicy/cnpg-default` is deleted.

### Audit evidence (2026-12-22T01:45Z, historical)

- Pods: `default-1` (SA `cnpg-default`, ambient, automount false, Ready,
  created `2026-12-21T23:04:52Z`, IP `192.168.232.172`, primary) and
  `default-2` (SA `cnpg-default`, ambient, automount false, Ready, created
  `2026-12-21T23:09:05Z`, IP `192.168.231.198`, replica streaming from
  `default-1`).
- Cluster healthy: `readyInstances 2`, `currentPrimary default-1`;
  conditions `Initialized`, `ConsistentSystemID`, `Ready`,
  `ContinuousArchiving`, `LastBackupSucceeded`, `ReplicasHealthy` all True;
  latest backup `default-daily-backup-20261221050000` completed.
- Callers on the primary (`pg_stat_activity`): only `default-2` streaming
  replication and four idle `vikunja` connections from `192.168.232.161`.
- Prometheus: `up == 1` for both `default/postgres` PodMonitor targets.
- Vikunja HTTP through Envoy: `/api/v1/projects` → 200 with a valid client
  certificate; certless `/api/v1/info` → 403 with
  `x-envoy-response-flags: UAEX` (baseline evidence).
- `default-rw` endpoint: only `default-1` (`192.168.232.172`).
- Operator and CNPG instance/plugin logs: no errors; no unexpected ztunnel
  denials for CNPG traffic.
- Live policy state at audit time: `cnpg-default-allow` with the exact three
  rules above, `ZtunnelAccepted=True`; the live NetworkPolicy still carried
  the old inner-port-paired #1823 shape (`5432,15008` on the
  Vikunja/bootstrap rule, `5432,8000,15008` on the CNPG-self rule); the
  Cluster still carried `restartedAt: "2026-12-21T22:40:15Z"`. PR 4 narrows
  the NetworkPolicy and removes the annotation.

### Validation commands

Phase 1 final-state checks (2026-12-23; supersedes the historical NP shape
assertions):

```bash
# Final policies: no source ipBlocks, all accepted; final rule shape
kubectl get authorizationpolicy -A -o json \
  | jq '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
# Expected: 0.
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml
kubectl -n cnpg-system get authorizationpolicy cnpg-operator-allow -o yaml
kubectl -n default get networkpolicy cnpg-default
# Expected: cnpg-default-allow has principals vikunja(5432), cnpg-default(5432,8000),
# cnpg-manager(8000), prom-kp-prometheus(9187), no ipBlocks;
# cnpg-operator-allow has from-less 9443 only; NetworkPolicy NotFound.
```

Historical CNPG enrollment checks (2026-12-22 audit; the NetworkPolicy
assertions below are retained as historical only because the NP is deleted):

```bash
# Identity / enrollment
kubectl -n default get pods -l cnpg.io/cluster=default \
  -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,AUTOMOUNT:.spec.automountServiceAccountToken'

# ztunnel workload identity — filter the dump; NEVER print or save the full
# output (it contains workload certificates)
ZTUNNEL=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZTUNNEL" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true' EXIT
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.name == "default-1" or .name == "default-2") | [.name, .namespace, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF" 2>/dev/null || true
trap - EXIT
# Expected: default-1/default-2, namespace default, SA cnpg-default, HBONE.

# ztunnel access / deny evidence (identities only, never certificates)
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=30m --tail=500 \
  | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/default/sa/(vikunja|cnpg-default)"' \
  | grep -E 'dst[.]hbone_addr=[^ ]*:(5432|8000)'
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=30m --tail=500 \
  | grep -E 'allow policies exist, but none allowed' || true

# Policy spec / status
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml
kubectl -n default get networkpolicy cnpg-default -o yaml

# NetworkPolicy target-shape assertions (manifest or live object)
yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | [.spec.ingress[] | select(.from[]?.podSelector.matchLabels["cnpg.io/cluster"] == "default") | .ports[].port] | join(",")' cluster.default.yaml   # 15008
yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | [.spec.ingress[] | select(.from[]?.podSelector.matchLabels["app.kubernetes.io/name"] == "vikunja") | .ports[].port] | join(",")' cluster.default.yaml   # 15008
# monitoring rule 9187; cnpg-system operator rule 8000; ipBlock
# 169.254.7.127/32 rule 8000; no from-less ingress rule; policyTypes Ingress.

# Replication and callers (resolve the primary dynamically across switchovers)
primary=$(kubectl -n default get cluster default -o jsonpath='{.status.currentPrimary}')
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc \
  "select client_addr, application_name, state, sync_state from pg_stat_replication;"
# Streaming replication from the primary; replica rejoin/failover commands:
# docs/superpowers/plans/2026-12-21-istio-cnpg-default.md (replication/rejoin)
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc \
  "select coalesce(client_addr::text,'local'), usename, datname, state, application_name from pg_stat_activity where client_addr is not null;"

# Operator status / cluster health / metrics / backups
kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since=30m | tail -80
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\t"}{.status.currentPrimary}{"\n"}'
# Prometheus: up{namespace="default"} == 1 for both default/postgres PodMonitor targets
kubectl -n default get cluster default -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\t"}{.status.conditions[?(@.type=="LastBackupSucceeded")].status}{"\n"}'
```

Vikunja HTTP through Envoy (as in the stack audit, section 3): a request to
`/api/v1/projects` with a valid client certificate returns 200; a certless
request returns 403 with `x-envoy-response-flags: UAEX`.

Historical negative-probe expectations (2026-12-22): a temporary Job pod with
Vikunja labels and the `default` ServiceAccount —

- **ambient HBONE with Vikunja labels + `default` SA**: destination ztunnel
  logs `allow policies exist, but none allowed` with source identity
  `spiffe://cluster.local/ns/default/sa/default`;
- **non-ambient plaintext with Vikunja labels + `default` SA**: historical
  expectation was the narrowed NetworkPolicy denied plaintext `5432` at the
  Calico layer. After Phase 1 retirement there is no NetworkPolicy and the
  destination is captured; a plaintext unmeshed probe without source identity
  is denied by the destination ztunnel policy (no matching from-less rule for
  `5432`; link-local probes bypass ztunnel). Record the actual denying layer
  rather than assuming Calico or ztunnel, and never rely on Job exit code
alone (busybox `nc` semantics are ambiguous).

Use the reusable helper (`/tmp/istio-probe-job.sh`, "Temporary probe Job
helper" in `docs/superpowers/plans/2026-12-20-istio-ambient.md`) with a
never-true readinessGate (`test.somemissing.info/never-ready`), automount
false, `backoffLimit: 0`, `activeDeadlineSeconds: 90`, and explicit
foreground cleanup; afterwards confirm no probe Jobs remain
(`kubectl get jobs -A | grep -E 'cnpg-deny|vikunja-deny' || true`). Note:
busybox `nc` exit semantics are ambiguous — record the actual ztunnel denial
lines rather than relying on the Job exit code alone. Replica rejoin
(delete the replica pod; verify it rejoins Ready with SA `cnpg-default`,
ambient, and replication resumes) and an optional planned failover belong in
a maintenance window; commands are in the plan's replication/rejoin section.
PR 4 post-merge proof that the annotation removal did not recreate pods:
diff snapshots of pod name/UID/`creationTimestamp` taken before and after the
ArgoCD sync (must be empty).

### Rollback

Historical CNPG enrollment rollback (2026-12-22): order PR 3 → partially PR 1;
PR 2 is permanent. Phase 1 added the CNPG operator and Prometheus captures and
the retirement PR; use the strict reverse Phase 1 order in sections 6 and 9
(CNPG operator rolls back last) and never remove an ALLOW policy or SA while
its workload is still captured. Reverting the retirement PR restores the
original PodCIDR rules/NPs but not IP fallbacks for Phase 1-new destinations.
`spec.serviceAccountName` is immutable once set, so never remove it — keep
`ServiceAccount/cnpg-default` and its RoleBindings in Git and on the cluster
through any rollback (the PR 2 RoleBinding migration worked around CNPG's
create-only `createRoleBinding` bug, upstream #11332). Under the mesh-wide
default deny (`istio-system/allow-nothing`), complete the ambient-label
removal and the rolling restart so **all** CNPG pods are unmeshed **before**
removing the `cnpg-default-allow` ALLOW policy: removing the sole ALLOW
policy while pods remain enrolled denies their captured inbound traffic
(fail-closed); removing `allow-nothing` itself restores default-allow (a
security relaxation). Deleting the inherited ambient label does not unlabel
running pods — CNPG does not remove labels from existing pods — so label
removal requires a new rolling restart. If PR 4 already removed the
rollout-only `restartedAt` annotation, a PR 3 rollback must re-add a
temporary new `restartedAt` value (a new unique timestamp) to trigger the
restart, then remove the annotation after the rollout completes. Preserve
the `ServiceAccount/cnpg-default` manifest; revert only the
policies/bootstrap-Job changes of PR 1 if desired.

Thanos stack (section 8): six PRs in strict reverse order — **PR 6
(docs-only Thanos audit, now this Phase 0 runbook PR; revert is a no-op) →
PR 5 (memcached) → PR 4 (ingestors) → PR 3 (store/compact/controller) →
PR 2 (query/router) → PR 1 (policies)**. Roll
each workload back by removing its ambient label or chart `podLabels`
(and restoring the automount edits) and waiting for its rollout to finish
unmeshed before moving to the next: removing the ambient label unselects
the workload from the ambient-scoped NetworkPolicies, so earlier workloads
keep working plaintext while every policy stays in place. Never revert
PR 2/3 while the ingestors or a later workload remains ambient, and keep
all eight ALLOW policies until every Thanos workload is unmeshed. Because
`istio-system/allow-nothing` is live, removing a workload's sole ALLOW
policy while it remains ambient denies its traffic instead of opening it;
removing `allow-nothing` itself restores default-allow for enrolled
workloads without their own ALLOW policy (a security relaxation). No
ServiceAccount or data migration: `thanos-receive-controller` keeps its
token and the memcached chart ServiceAccounts stay in place.

### Operational notes

- **Switchover on rollout**: `primaryUpdateMethod: switchover` means CNPG
  promotes the recreated replica and switches over only once its streaming
  replication is active; never delete the primary while no ready streaming
  replica exists.
- **Label-patch-before-recreation breakage window**: CNPG's metadata
  reconciler patches the ambient label onto existing pods in place before
  recreating them, so HBONE-capable callers can break against the
  not-yet-captured pod mid-rollout. If a rollout wedges, roll back enrollment
  first (label removal + fresh restart) rather than debugging in place.
- **Rollout-only `restartedAt`**: removed after PR 3 verification. Removing
  the annotation does not trigger a rollout — CNPG compares it only when
  present on the Cluster, and pods retain their last annotation. Do not
  commit a restart value, or ArgoCD selfHeal could revert a future manual
  restart to the old timestamp.
- **No egress restriction and no NetworkPolicy:** `NetworkPolicy/cnpg-default`
  was deleted in the Phase 1 retirement; the principal-only AuthorizationPolicy
  is the only ingress policy on the meshed CNPG pods. Barman WAL
  archive/backup S3 traffic is unmeshed outbound HTTPS with no policy.
- **No real certs/keys in output**: filter ztunnel dumps; record identities
  and status codes only.
- **Inherited-label objects / future-operator-Job caveat**:
  `inheritedMetadata` applies to objects generated for the Cluster; any
  future operator-generated Job pod inheriting both `cnpg.io/cluster: default`
  and the ambient label would be CNI-captured at creation and selected by
  `cnpg-default-allow` without a matching rule. Inventory objects carrying
  the ambient label after enrollment and re-check after operator upgrades.
- **Prometheus selector breadth**: the repo convention
  `app.kubernetes.io/name: prometheus` matches both `prom-kp-prometheus` and
  `prometheus-ext` in `monitoring`; only `prom-kp-prometheus` selects the
  Postgres PodMonitor today, and the final `cnpg-default-allow` uses the
  `prom-kp-prometheus` principal on `9187` (no `ipBlock`). Keep both workloads
  consistent; do not add a from-less `8000`/`9187` rule.
- **WeKnora's CNPG cluster stays unmeshed**: unlike the four ambient WeKnora
  app pods, the `weknora` CNPG instances remain out of the mesh with a
  different policy model; do not align the two clusters without a separate
  design.

## 8. Thanos stack enrollment

Enrolled across five rollout PRs — #1837 (pre-staged
`thanos/networkpolicies.yaml` and `thanos/istio-authorizationpolicies.yaml`),
#1842 (query/router), #1844 (store/compact/receive-controller), #1850
(receive-ingestors), #1864 (both memcached caches; design
`docs/superpowers/specs/2026-12-21-istio-thanos-design.md`, plan
`docs/superpowers/plans/2026-12-21-istio-thanos.md`). The Thanos audit PR 6
from Phase 0 was docs-only (initial audit landed as PR #1866, reconciled in
Phase 0); its 2026-12-22T19:39–19:41Z and 20:26–20:38Z audits are preserved
below as historical. **Phase 1 (2026-12-22/23) captured the Thanos callers
(`prom-kp-prometheus`, `prometheus-ext`, `prom-grafana`,
`otel-agent-trace-connector`), and the retirement PR #1921 deleted all seven
Thanos transitional NetworkPolicies and removed every source `ipBlock` from
the eight ALLOW policies.** Final state: eight AuthorizationPolicies are the
only access policy on the meshed Thanos workloads (required by the mesh-wide
`istio-system/allow-nothing` default deny); no Thanos NetworkPolicy remains;
`thanos-query` `9090` is a from-less design rule 2 open rule (plus explicit
principal rules) and has no NetworkPolicy; router `19291` is principal-only;
no paired inner-port + `15008` rules remain.

### Enrolled workloads and identities

All enrollment is pod-level (`istio.io/dataplane-mode: ambient` on the pod
template; memcached via chart `podLabels`); **no namespace is labeled** and
there are no waypoints or Gateway API objects. 15 Running pods at audit:

| Workload | Pods at audit | ServiceAccount (SPIFFE identity) | Notes |
|---|---|---|---|
| `thanos-query` Deployment | 2 — `thanos-query-6b6f9d974-n96wz` (`192.168.226.177`), `thanos-query-6b6f9d974-rd2z4` (`192.168.237.254`) | `thanos-query` → `cluster.local/ns/thanos/sa/thanos-query` | automount false |
| `thanos-receive-router` Deployment | 2 — `thanos-receive-router-7c575cc6c-6bx4z` (`192.168.231.218`), `thanos-receive-router-7c575cc6c-sfwwc` (`192.168.232.176`) | `thanos-receive-router` → `cluster.local/ns/thanos/sa/thanos-receive-router` | automount false |
| `thanos-store` StatefulSet | 2 — `thanos-store-0` (`192.168.230.216`), `thanos-store-1` (`192.168.232.187`) | `thanos-store` → `cluster.local/ns/thanos/sa/thanos-store` | automount false |
| `thanos-compact` StatefulSet | 1 — `thanos-compact-0` (`192.168.226.176`) | `thanos-compact` → `cluster.local/ns/thanos/sa/thanos-compact` | automount false |
| `thanos-receive-controller` Deployment | 1 — `thanos-receive-controller-b9d55df6c-t2zx7` (`192.168.226.173`) | `thanos-receive-controller` → `cluster.local/ns/thanos/sa/thanos-receive-controller` | automount field unset; API token volume retained (watches objects and writes `ConfigMap/thanos-receive-generated`); no probes, so the `8080` link-local NetworkPolicy rule is precautionary |
| `thanos-receive-ingestor-default` StatefulSet | 5 — `thanos-receive-ingestor-default-0` (`192.168.232.168`), `-1` (`192.168.231.199`), `-2` (`192.168.226.149`), `-3` (`192.168.230.196`), `-4` (`192.168.237.223`) | `thanos-receive-ingestor` → `cluster.local/ns/thanos/sa/thanos-receive-ingestor` | automount false |
| `caching-bucket-memcached` Deployment | 1 — `caching-bucket-memcached-7db6dc7889-wfhxh` (`192.168.237.236`) | `caching-bucket-memcached` → `cluster.local/ns/thanos/sa/caching-bucket-memcached` | Chart `cloudpirates/memcached` 0.14.15 via `application.thanos-caching-bucket.yaml`; automount false; 2/2 containers, 0 restarts |
| `index-cache-memcached` Deployment | 1 — `index-cache-memcached-5b86bc7fd-4xdq7` (`192.168.232.146`) | `index-cache-memcached` → `cluster.local/ns/thanos/sa/index-cache-memcached` | Chart `cloudpirates/memcached` 0.14.15 via `application.thanos-index-cache.yaml`; automount false; 2/2 containers, 0 restarts |

Namespace `thanos` is not labeled: all eight workload kinds are enrolled
pod-level and later design phases perform namespace switches under rule 6.
At the 2026-12-22 audit, the `monitoring` workloads
(`prom-kp-prometheus`, `prometheus-ext`, `prom-grafana`,
`otel-agent-trace-connector`), the external `docker01` Prometheus, and the
rest of the cluster were not enrolled. After Phase 1 (2026-12-23):
`prom-kp-prometheus`, `prometheus-ext`, `prom-grafana`,
`alertmanager-prom-kp-alertmanager`, and the five OTel workloads are enrolled
(section 1/9); the rest of `monitoring` remains unmeshed and `docker01` was
retired 2026-12-23.

### Policies

`AuthorizationPolicy` ALLOW policies (`thanos/istio-authorizationpolicies.yaml`),
all `ZtunnelAccepted=True`, **final Phase 1 principals/from-less rules (no
source `ipBlocks`):**

| Policy | Selector | ALLOW rules |
|---|---|---|
| `thanos-query-allow` | `app.kubernetes.io/component: query-layer`, `app.kubernetes.io/instance: thanos-query`, `app.kubernetes.io/name: thanos-query` | from-less design rule 2 open → `9090`; principals `cluster.local/ns/monitoring/sa/prom-kp-prometheus` and `cluster.local/ns/monitoring/sa/prom-grafana` → `9090` |
| `thanos-receive-router-allow` | `app.kubernetes.io/component: thanos-receive-router`, `app.kubernetes.io/instance: thanos-receive`, `app.kubernetes.io/name: thanos-receive` | principals `cluster.local/ns/monitoring/sa/prometheus-ext` → `19291`, `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `19291` and `10902`, `cluster.local/ns/monitoring/sa/otel-agent-trace-connector` → `19291` (principal-only; no open `19291`) |
| `thanos-store-allow` | `app.kubernetes.io/component: object-store-gateway`, `app.kubernetes.io/instance: thanos-store`, `app.kubernetes.io/name: thanos-store` | principal `cluster.local/ns/thanos/sa/thanos-query` → `10901`; principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `10902` |
| `thanos-compact-allow` | `app.kubernetes.io/component: database-compactor`, `app.kubernetes.io/instance: thanos-compact`, `app.kubernetes.io/name: thanos-compact` | principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `10902` |
| `thanos-receive-controller-allow` | `app.kubernetes.io/name: thanos-receive-controller` | principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `8080` |
| `thanos-receive-ingestor-default-allow` | `app.kubernetes.io/component: database-write-hashring`, `app.kubernetes.io/instance: thanos-receive-ingestor-default`, `app.kubernetes.io/name: thanos-receive` | principals `cluster.local/ns/thanos/sa/thanos-query` and `cluster.local/ns/thanos/sa/thanos-receive-router` → `10901`; principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `10902` |
| `thanos-caching-bucket-memcached-allow` | `app.kubernetes.io/instance: caching-bucket`, `app.kubernetes.io/name: memcached` | principal `cluster.local/ns/thanos/sa/thanos-store` → `11211`; principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `9150` |
| `thanos-index-cache-memcached-allow` | `app.kubernetes.io/instance: index-cache`, `app.kubernetes.io/name: memcached` | principal `cluster.local/ns/thanos/sa/thanos-store` → `11211`; principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `9150` |

Final rule split: all callers are principal-only except `thanos-query` `9090`
(design rule 2 from-less open for LAN/legacy plus `prom-kp`/`prom-grafana`
principals). Metrics/admin/peer ports `{10902, 8080, 9150}` and internal app
ports `{10901, 11211}` are principal-only; `19291` is principal-only; **no
source `ipBlock` remains live or in the repo AP manifests and no `15008` rule
appears** (Istio matches inner workload ports).

**Historical transitional NetworkPolicies (deleted 2026-12-23):** all seven
Thanos policies in `thanos/networkpolicies.yaml` (`thanos-receive-router`,
`thanos-store`, `thanos-compact`, `thanos-receive-controller`,
`thanos-receive-ingestor-default`, `thanos-caching-bucket-memcached`,
`thanos-index-cache-memcached`) were deleted by the retirement PR and the
file `thanos/networkpolicies.yaml` was deleted; no paired inner+`15008`
rules remain in `default`/`immich`/`thanos`. The 2026-12-22 shape is kept
below as historical — all `policyTypes: [Ingress]`, every `podSelector`
included `istio.io/dataplane-mode: ambient`, no from-less rules:

| Policy (historical, deleted) | From | Ports |
|---|---|---|
| `thanos-receive-router` | PodCIDR `192.168.224.0/20` / `monitoring` + `app.kubernetes.io/name: prometheus` / `ipBlock 169.254.7.127/32` | `19291` / `10902` / `10902` |
| `thanos-store` | query pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `10902` / `10902` |
| `thanos-compact` | monitoring Prometheus / link-local | `10902` / `10902` |
| `thanos-receive-controller` | monitoring Prometheus / link-local | `8080` / `8080` |
| `thanos-receive-ingestor-default` | query pods / router pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `15008` / `10902` / `10902` |
| `thanos-caching-bucket-memcached` | store pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `9150` / `11211` + `9150` |
| `thanos-index-cache-memcached` | store pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `9150` / `11211` + `9150` |

Historical rule-4b rationale (2026-12-22): the NPs narrowed the then-unmeshed
Prometheus metrics scrape on `10902`/`8080`/`9150` paired with PodCIDR
`ipBlock`s; the router NP also allowed the then-PodCIDR `19291` path. After
Phase 1 all those callers are captured and no `ipBlock` remains; metrics ports
are principal-only and router `19291` is principal-only. `thanos-query` still
has **no NetworkPolicy**; its `9090` is design rule 2 from-less open, while
`10901` remains principal-only (a dropped ambient label would still leave
`10901` plaintext open). Calico sees only outer `15008` for HBONE and cannot
enforce inner ports or identity; record the actual denying layer on negative
probes. Link-local probes now bypass ztunnel with no Thanos NP; broad
link-local reach is an accepted risk (sections 6, 9). The PodCIDR
`192.168.224.0/20` `ipBlocks` are gone; `workloadSourceSpoofing` stays
Disabled (`FelixConfiguration/default` field unset) with no
`allowedSourcePrefixes` annotation on any pod.

### Observed traffic matrix (2026-12-22T19:39–19:41Z, historical)

Live evidence from `/proc/net/tcp{,6}` in the Thanos pods, ztunnel logs,
and Prometheus:

| Source | Destination | Port | Meshed? | Enforcement / observation |
|---|---|---|---|---|
| `thanos-query` (`thanos/sa/thanos-query`) | `thanos-store-0`/`-1` | `10901` | HBONE | Allowed by the `thanos-store-allow` principal; ztunnel allowed log sample `src.identity=…/sa/thanos-query`, `dst.workload=thanos-store-0`, `dst.hbone_addr=…:10901`; 7 outbound `10901` connections per query pod (2 stores + 5 ingestors) |
| `thanos-query` | `thanos-receive-ingestor-default-0…4` | `10901` | HBONE | Allowed by the ingestor principal; all 5 ingestors per query pod |
| `thanos-receive-router` | ingestors `0…4` | `10901` | HBONE | Allowed by the router principal; all 5 ingestors per router pod; ingestor pods show 4 inbound `10901` connections (2 query + 2 router pods) |
| `thanos-store` | both memcached caches | `11211` | HBONE | Allowed by the `thanos-store` principal on both cache policies; established connections at audit: store-0 77 caching-bucket + 20 index-cache, store-1 20 + 20 (warmed progressively after the cache cold restart); positive Job-owned probe returned `VERSION 1.6.46` from both caches; ztunnel allowed logs `…/sa/thanos-store` → `…/sa/caching-bucket-memcached` and `…/sa/index-cache-memcached`, `dst.hbone_addr=…:11211`, 9 bytes sent / 16 received, no error |
| Prometheus (`monitoring`, unmeshed `prom-kp-prometheus` pods `192.168.230.208`/`192.168.232.177`) | all 7 NetworkPolicy-covered workloads | `10902` / `8080` / `9150` | Plaintext | Narrowed by the monitoring selector + PodCIDR `ipBlock`; 13/13 Thanos `up` targets == 1; both memcached metrics targets `up == 1`; Prometheus remote-write failed counters (samples/histograms/exemplars) all 0. Query `9090` is scrape-allowed by the AuthorizationPolicy `ipBlock` only (query has no NetworkPolicy) |
| Grafana (`prom-grafana-0`, unmeshed) | `thanos-query` | `9090` | Plaintext | PodCIDR `ipBlock` rule of `thanos-query-allow`; ztunnel allowed log |
| LAN clients (workstation) | `thanos-query` ClusterIP | `9090` | Plaintext | Legacy direct LAN access preserved; allowed by the `thanos-query-allow` PodCIDR `ipBlock`; no inbound `10901` on query or router (no production callers) |
| Remote-write clients — `prom-kp-prometheus` (tenant `vmubtkube-a`), `prometheus-ext` (`ext`, pods `192.168.237.194`/`192.168.232.158`), `otel-agent-trace-connector` (pods `192.168.232.178`/`192.168.237.238`) | `thanos-receive-router` | `19291` | Plaintext | `thanos-receive-router-allow` PodCIDR `ipBlock` + router NetworkPolicy `19291` rule; router `10902` also scraped by Prometheus |
| External docker01 Prometheus (retired 2026-12-23) | router | `19291` | Plaintext (SNAT) | SNATed to node IPIP tunnel address `192.168.231.192` inside the PodCIDR (tenant `docker01`); observed as source on router `…-sfwwc:19291` |
| Kubelet probes | memcached; router/ingestor/store/compact; query | `11211` TCP + `9150` HTTP; `10902`; `9090` | Unmeshed (link-local) | Memcached TCP `11211` + HTTP `9150` readiness/liveness pass via `169.254.7.127/32`; router/ingestor/store/compact HTTP `10902` probes and query `9090` probes pass (query has no NetworkPolicy, so no link-local rule is needed; controller has no probes, so its `8080` link-local rule is precautionary) |
| `kubectl port-forward` | `thanos-receive-ingestor-default-0` | `19291` | Kubelet/CRI bypass | `port-forward pod/thanos-receive-ingestor-default-0 19291:19291` + `curl /api/v1/status/tsdb` returned HTTP 200 (2,178 bytes) despite no ingress allow rule (live PR 4 verification) |
| `thanos-store`/`thanos-compact`/ingestors | S3 `172.16.1.118:9001` | `9001` | Unmeshed (egress) | Outbound; store/compact established, ingestor S3 initial sync verified in Task 4; no egress policy |
| query/router/store/ingestors/compact | OTel collector | `4317` | Unmeshed (egress) | Service `192.168.216.88` / collector pod `192.168.237.246`; no egress policy |
| `thanos-receive-controller` | Kubernetes API | — | Unmeshed (egress) | Token retained; watches objects and writes `ConfigMap/thanos-receive-generated` (verified in Task 3) |

No ingestor↔ingestor peer traffic and no query/router inbound gRPC `10901`
callers were observed; ingestor `19291` has no production network ingress
and no allow rule.

Historical audit conclusion (2026-12-22T19:39–19:41Z): freshness/read correctness held at audit — per-tenant
series counts `vmubtkube-a` 184, `ext` 16, `docker01` 3; a historical query
24h back returned success with 203 series; all 13 Thanos `up` targets == 1
and both memcached targets `up == 1`. Memcached metrics at 19:40:41Z:
`memcached_current_connections` 99 (caching-bucket) / 43 (index-cache),
`memcached_current_items` 441 / 428, `memcached_commands_total` rate
~13.2/s, store cache requests and hits ~1.66/s each, and all
`thanos_memcached_operation_failures_total` counters 0. Only the expected
callers were observed; no additional AuthorizationPolicy was needed at that
stage.

**Phase 1 final traffic state (2026-12-23T05:27–05:28Z):**

| Source | Destination | Port | Enforcement / observation |
|---|---|---|---|
| `thanos-query` / `thanos-receive-router` / `thanos-store` / `thanos-compact` / ingestors / memcached | internal app ports | `10901`, `11211` | Principal-only AP rules; unchanged; no NetworkPolicy |
| Prometheus `prom-kp-prometheus` (captured) | all seven former-NP Thanos workloads | `10902`, `8080`, `9150` | Principal-only AP rules; no NetworkPolicy/ipBlock; targets up/down 0 |
| Grafana `prom-grafana` (captured) | `thanos-query` | `9090` | Design rule 2 from-less open rule plus explicit `prom-grafana` principal; query has no NetworkPolicy |
| Remote-write clients `prom-kp-prometheus`, `prometheus-ext`, `otel-agent-trace-connector` (all captured) | `thanos-receive-router` | `19291` | Router AP principal-only; no PodCIDR `ipBlock` or NetworkPolicy; `docker01` retired 2026-12-23; router Service lost `prom-remote-write.k8s.somemissing.info` hostname and port-80 alias |
| LAN clients | `thanos-query` ClusterIP | `9090` | From-less design rule 2 open; Task 16 LAN test 20/20 requests succeeded; router `19291` reset as expected with exactly one ztunnel deny from `192.168.231.192` and no other denies |
| Kubelet probes (link-local) | memcached, router/ingestor/store/compact, query | probe ports | NPs deleted; probes bypass ztunnel; broad link-local reach accepted risk |
| `kubectl port-forward` | `thanos-receive-ingestor-default-0` | `19291` | Kubelet/CRI bypass unchanged; never add permanent `19291` allow rule |
| Thanos components | S3, central OTel `4317`, Kubernetes API | `9001`, `4317`, `443` | No egress policy; central collector captured with from-less `4317` open; controller token retained |

Final evidence at audit: 55 Applications Synced/Healthy; 31 Authorization
Policies all `ZtunnelAccepted=True`, zero source `ipBlocks`; all 11 Phase 1
NetworkPolicies deleted (16 unrelated remain); independent 43-pod/UID
inventory matched KSM label (56 rows) and annotation (55 rows) sets on both kp
replicas with 0 missing; kp active targets 200 (183 `up == 1`) and ext 15 per
replica with down 0; original 26-target Phase 0 subset up=26; remote-write
failed/retried 0 and queue fresh (<15s, pending non-empty); Thanos
`dedup=false` both writers fresh/no warnings — `vmubtkube-a` kp-0/kp-1 549
series each (ages 0.13s/0.15s), `ext` ext-0/ext-1 45 series each (ages
2.8s/1.5s). No unexpected ztunnel denies; only the deliberate Task 16 LAN
router probe deny.

### Audit evidence (2026-12-22T19:39–19:41Z, historical)

- Cluster-wide ambient pods: 35 ambient-labeled pods = 34 Running + the
  completed `default/vikunja-bootstrap-user-vn7w9` hook pod; no namespace
  carries `istio.io/dataplane-mode=ambient`; zero ambient pods carry
  `cni.projectcalico.org/allowedSourcePrefixes`;
  `FelixConfiguration/default` `spec.workloadSourceSpoofing` is unset
  (Disabled).
- All 21 AuthorizationPolicies report `ZtunnelAccepted=True`, including all
  8 Thanos policies.
- NetworkPolicy assertions: 7 Thanos policies, all 7 selectors include
  `istio.io/dataplane-mode: ambient`; no `thanos-query` NetworkPolicy;
  0 from-less rules; exactly 5 ingress rules contain `15008`; 0 rules expose
  `10901`; 0 non-link-local rules expose `11211` (it appears only for
  link-local `169.254.7.127/32` probes); all are Ingress-only.
- ztunnel: config dump lists 15/15 Thanos pods as protocol `HBONE` with the
  expected ServiceAccounts; ztunnel DaemonSet 8/8 Ready with 0 restarts;
  ArgoCD root/thanos apps Synced/Healthy at revision `bb75c9a` and both
  memcached Helm apps Synced/Healthy at chart `0.14.15`; no unexpected
  ztunnel errors or denials for real Thanos traffic after the rollout (only
  the intentional negative-probe denies).
- Traffic matrix as in the table above: production ztunnel allowed logs for
  query→store `10901` and the positive probe store→memcached `11211`, plus
  live connection evidence for all flows.
- Positive probe: Job-owned (store labels + ambient label, SA
  `thanos-store`) `VERSION` probe succeeded against both caches with the
  ztunnel allowed logs cited above.
- Negative probes (Task 5, with explicit human approval before applying; all
  Job-owned with never-true readinessGate and automount false; all cleaned
  up — no probe Jobs/pods remain):
  - Ambient Job in `thanos` with store labels and the wrong SA `default` →
    both caches `11211`: destination ztunnel denial `allow policies exist,
    but none allowed` naming source
    `spiffe://cluster.local/ns/thanos/sa/default` for both
    `caching-bucket-memcached` and `index-cache-memcached` (the outbound
    path also logged `http status: 401 Unauthorized`).
  - Plaintext non-ambient Job in `thanos` with store labels (SA
    `thanos-store`) → both caches `11211`: timeouts/rc=1 with no ztunnel
    deny logs — denied at the Calico NetworkPolicy layer (no `11211` peer
    rule).
  - Non-monitoring Job in `thanos` (SA `default`) → both memcached metrics
    ClusterIPs `9150`: wget timeouts/rc=1, no ztunnel logs — denied at the
    Calico NetworkPolicy layer.

### Phase 0 re-audit evidence (2026-12-22T20:26–20:38Z, historical)

- All 15 Running Thanos pods retain the identities/IPs above; every one is
  ambient with `ambient.istio.io/redirection=enabled` and no
  `cni.projectcalico.org/allowedSourcePrefixes`; automount false on all
  except the retained `thanos-receive-controller` token.
- Cluster-wide: 35 ambient-labeled pods (34 Running + completed
  `default/vikunja-bootstrap-user-vn7w9`), no namespace labels, 21
  AuthorizationPolicies all `ZtunnelAccepted=True`.
- ztunnel config dump lists 15/15 Thanos workloads `HBONE` with the expected
  ServiceAccounts; ztunnel DaemonSet 8/8 pods show CPU <= 100m (limit 500m)
  and normal memory; ztunnel logs since 30m show allowed
  query/router → ingestor and query → store `10901` connections and no
  unexpected `allow policies exist, but none allowed` denials.
- Live NetworkPolicies: 7 Thanos policies all
  `istio.io/dataplane-mode: ambient`, `Ingress` only, 0 from-less rules,
  5 rules with outer `15008`, 0 exposing `10901`, 0 exposing `11211` except
  the two link-local `169.254.7.127/32` probe rules; no `thanos-query`
  NetworkPolicy.
- Prometheus/Thanos: both memcached scrape targets `up == 1`
  (`count(... == 1) == 2`); all 13 Thanos `up` targets == 1; per-tenant `up`
  results `vmubtkube-a` 183, `ext` 16, `docker01` 3; all three tenant
  freshness timestamps < 600s (0.28s / 2.89s / 11.75s), no warnings or
  partial responses; a 24h historical `up` query returned success with 203
  series and no warnings; per-store-pod 1h cache hits increasing
  (bucket ~1029 / ~1261, index ~2140 / ~2128) with requests/hits rising
  between samples and all cache/operation failure counters 0; no store log
  errors.
- CNPG `default` and Immich `immich` Clusters report `Cluster in healthy
  state`, readyInstances 2, and empty `kubectl.kubernetes.io/restartedAt`
  annotations (Immich cleanup PR #1869); all 7 CNPG/Immich pods are captured
  with `redirection=enabled`; CNPG/Immich PodMonitor targets `up == 1`.
- Capture alert/KSM allowlists (re-run after PR #1871 merged and ArgoCD
  `kube-prometheus` Synced/Healthy): `IstioPodNotCaptured` rule present
  (count 1), `inactive`/`ok` on both `prometheus-prom-kp-prometheus-0` and
  `-1`, `ALERTS` length 0; KSM args include
  `--metric-labels-allowlist=pods=[istio.io/dataplane-mode],namespaces=[istio.io/dataplane-mode]`
  and `--metric-annotations-allowlist=pods=[ambient.istio.io/redirection]`;
  on both replicas the deduplicated `kube_pod_labels` UID count is 35 and the
  `kube_pod_annotations` UID count is 34, with byte-identical UID sets
  between replicas, the label set equal to live ambient pods and the
  annotation set equal to live Running ambient pods; deduplicated
  `count(count by (namespace) (kube_namespace_labels))` is 27 namespaces (raw
  `count(kube_namespace_labels)` = 54 because KSM has two replicas) and
  `count(count by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode=~".+"}))`
  is 0; Thanos query returns no
  series for `kube_pod_labels`, `kube_pod_annotations`, or
  `kube_namespace_labels` (remote-write drop confirmed).
- Existing node taints unchanged (only control-plane a01–a03 carry
  `NoSchedule`); new non-bootstrap node taint configured in external k8s
  commit `d94a043454849fdfff36916571f9d098c9f1d740`.

### Validation commands

```bash
# Identity / enrollment / automount
kubectl -n thanos get pods -o json | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv' | sort
# Expected: 15 rows; automount false everywhere except
# thanos-receive-controller (null = API default true, intentionally
# retained).

# ztunnel workload identity — filter the dump; NEVER print or save the full
# output (it contains workload certificates)
ZTUNNEL=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZTUNNEL" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true' EXIT
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace == "thanos") | [.name, .serviceAccount, .protocol] | @tsv' | sort
kill "$ZTPF" 2>/dev/null || true
trap - EXIT
# Expected: 15 rows, protocol HBONE, SAs as in the table above.

# ztunnel access / deny evidence (identities and dst.hbone_addr only, never
# certificates; never use time_connect as the policy signal)
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=30m --tail=5000 \
  | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/thanos/sa/(thanos-query|thanos-receive-router|thanos-store)"' \
  | grep -E 'dst[.]hbone_addr=[^ ]*:(10901|11211)'
# Expected: allowed connection-complete lines as they close (e.g. query -> store :10901 and the positive store -> cache :11211 probe); long-lived query/router -> ingestor and production store -> cache connections may stay open beyond the window, so confirm those with /proc connections + cache metrics.
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=30m --tail=5000 \
  | grep -E 'allow policies exist, but none allowed' || true
# Expected: lines only from intentional probes, naming the denied source identity.

# Policy status and shape (final Phase 1 state)
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | select(.metadata.namespace=="thanos") | [.metadata.name, ([.status.conditions[]? | select(.type=="ZtunnelAccepted") | .status] | join(","))] | @tsv'
# Expected: 8 rows, all ZtunnelAccepted=True.
test ! -e thanos/networkpolicies.yaml && test ! -e immich/networkpolicies.yaml && echo 'Phase 1 NP files deleted'
# Expected: printed; `kubectl get networkpolicy -A` shows only 16 unrelated
# policies, no thanos/*, no default/cnpg-default, no immich/*, no
# monitoring/otel-agent-trace-connector.
kubectl get authorizationpolicy -A -o json \
  | jq '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
# Expected: 0 live source ipBlocks (also 0 in repo AP manifests).
yq ea '[select(.kind=="AuthorizationPolicy") | .spec.rules[] | select(.from[]?.source.principals != null) | .to[]?.operation.ports[]?] | unique | sort | join(",")' thanos/istio-authorizationpolicies.yaml
# Expected: 10901,10902,11211,19291,8080,9090,9150 (principals only; query
# also has the from-less 9090 rule).
yq ea '[select(.kind=="AuthorizationPolicy") | .spec.rules[] | select(.from[]?.source.ipBlocks != null) | .to[]?.operation.ports[]?] | unique | sort | join(",")' thanos/istio-authorizationpolicies.yaml
# Expected: empty (no ipBlock anywhere).
yq ea '[select(.kind=="AuthorizationPolicy") | .spec.rules[] | select(.from == null) | .to[]?.operation.ports[]?] | unique | sort | join(",")' thanos/istio-authorizationpolicies.yaml
# Expected: 9090 (design rule 2 query open rule only).
kubectl -n thanos get svc thanos-receive-router -o json \
  | jq -e '(.metadata.annotations["external-dns.kubernetes.io/hostname"] // null) == null and ([.spec.ports[] | select(.port == 80)] | length) == 0'
# Expected: true (remote-write hostname and port-80 alias removed).

# Prometheus/Thanos freshness and target health (from the monitoring
# Prometheus or the query API; use local Prometheus for local `up` and the
# Thanos query ClusterIP for tenant/Thanos queries):
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
POD=prometheus-prom-kp-prometheus-0
PORT=19090
kubectl -n monitoring port-forward pod/$POD $PORT:9090 >/tmp/prom-pf.log 2>&1 &
PROMF=$!
trap 'kill "$PROMF" 2>/dev/null || true' EXIT
sleep 1
# Both memcached targets must be up == 1, not merely present:
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(up{pod=~"(caching-bucket-memcached|index-cache-memcached).*"} == 1)' \
  | jq -r '.data.result[0].value[1]'   # expected 2; final audit observed kp
# active targets 200 (183 `up == 1`), ext 15 per replica, down 0; original
# Phase 0 26-target subset up=26.
# Both tenants return data, fresh (< 600s) and no warnings (docker01 was
# retired on 2026-12-23):
for c in vmubtkube-a ext; do
  curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode "query=up{cluster=\"$c\"}" \
    | jq -c '{status, n:(.data.result|length), warnings:(.warnings//[])}'
done
curl -fsSG "http://${Q}:9090/api/v1/query" \
  --data-urlencode 'query=time() - max by (cluster) (timestamp(up{cluster=~"vmubtkube-a|ext"}))' \
  | jq -c '{status, warnings:(.warnings//[]), rs:[.data.result[]|{cluster:.metric.cluster,v:.value[1]}]}'
# Historical instant query 24h old returns data and no warnings:
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up' \
  --data-urlencode "time=$(date -u -d '24 hours ago' +%s)" \
  | jq -c '{status, n:(.data.result|length), warnings:(.warnings//[])}'
# Per-store-pod bucket and index cache hits increase (and requests rise);
# cache operation failure counters are 0:
curl -fsSG "http://${Q}:9090/api/v1/query" \
  --data-urlencode 'query=sum by (pod) (increase(thanos_store_bucket_cache_operation_hits_total[1h]))' \
  | jq -c '{status, rs:[.data.result[]|{pod:.metric.pod,v:.value[1]}]}'
curl -fsSG "http://${Q}:9090/api/v1/query" \
  --data-urlencode 'query=sum by (pod) (increase(thanos_store_index_cache_hits_total[1h]))' \
  | jq -c '{status, rs:[.data.result[]|{pod:.metric.pod,v:.value[1]}]}'
curl -fsSG "http://${Q}:9090/api/v1/query" \
  --data-urlencode 'query=sum by (pod) (increase(thanos_memcached_operation_failures_total[1h]))' \
  | jq -c '{status, rs:[.data.result[]|{pod:.metric.pod,v:.value[1]}]}'
# Expected at Phase 1 audit: kp 200 active / 183 up, ext 15 up, down 0;
# original 26-target Phase 0 subset up=26; bucket/index hits increase and
# failures 0; Thanos dedup=false writers fresh/no warnings (`vmubtkube-a` 549
# each, `ext` 45 each).
# Prometheus remote-write failed counters (samples/histograms/exemplars) == 0
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=sum(prometheus_remote_storage_samples_failed_total + prometheus_remote_storage_histograms_failed_total + prometheus_remote_storage_exemplars_failed_total)' \
  | jq -r '.data.result[0].value[1] // "0"'
kill "$PROMF" 2>/dev/null || true
trap - EXIT
```

Job-owned probes: use the reusable helper (`/tmp/istio-probe-job.sh`,
"Temporary probe Job helper" in
`docs/superpowers/plans/2026-12-20-istio-ambient.md`) with the section 4
requirements — never a bare Pod, never-true readinessGate
(`test.somemissing.info/never-ready`), `automountServiceAccountToken: false`,
`backoffLimit: 0`, `activeDeadlineSeconds: 90`, explicit foreground cleanup,
and afterwards confirm no probe Jobs remain:

```bash
kubectl -n thanos get jobs || true
# Expected: no probe Jobs remain (the Task 5 cleanup removed all).
```

Ambient probes need the destination workload's exact labels plus
`istio.io/dataplane-mode=ambient` so ztunnel/HBONE can authenticate the
identity and deny the wrong principal (historical note: the deleted
NetworkPolicies previously admitted outer `15008`); plaintext probes run
without the ambient label and are denied by the destination ztunnel policy
because no matching source identity/from-less rule exists (no NetworkPolicy
remains to deny at the Calico layer). Record the denying layer per the section
4 rules of evidence.

### Rollback

**Final Phase 1 rollback order is strict reverse (sections 6 and 9):**
retirement → Alertmanager → otel-logs → projectcontour collector → central
collector → connector → gateway → Grafana → prometheus-kp → prometheus-ext →
CNPG operator. Reverting the retirement PR restores the original PodCIDR
rules/NPs and router hostname/port 80, but does not restore IP fallbacks for
Phase 1-new destinations. The historical Thanos Phase 0 rollback below
assumed the seven Thanos NetworkPolicies still existed; after Phase 1 they are
deleted, so restore the retirement PR (and handle still-captured dependents)
before unenrolling any Thanos workload. Never remove an ALLOW policy or SA
while its workload is still captured; under `istio-system/allow-nothing`,
removing a sole ALLOW policy denies captured traffic (removing `allow-nothing`
restores default-allow as a security relaxation).

Historical Thanos Phase 0 rollback: **PR 6 (Thanos audit, docs-only) → PR 5
(memcached) → PR 4 (ingestors) → PR 3 (store/compact/controller) → PR 2
(query/router) → PR 1 (policies)**. Roll each workload back by removing its
ambient label or chart `podLabels` (and restoring the automount edits) and
waiting for rollout to finish unmeshed before moving to the next; this worked
in Phase 0 because ambient-scoped NetworkPolicies then selected meshed pods.
No ServiceAccount or data migration: `thanos-receive-controller` keeps its
token and the memcached chart ServiceAccounts stay in place.

### Operational notes

- **Legacy boundary / exposure follow-up**: direct LAN `thanos-query`
  `9090` access is now a design rule 2 from-less open rule; the plaintext
  `prom-remote-write.k8s.somemissing.info` endpoint and port-80 alias were
  removed and router `19291` is principal-only (the only external writer,
  `docker01`, retired 2026-12-23). No PodCIDR `ipBlock` remains. Follow-ups:
  move query and the other remaining plaintext LAN endpoints (Prometheus,
  Grafana, syslog, OTel LAN ports) to external-dns TLS/auth as appropriate
  per `README.md` "DNS zones and TLS" (any endpoint published under
  `apps.somemissing.info` uses the default mTLS Contour pattern plus
  `python-envoy-authz` where needed and requires a matching CNAME in
  `~/Documents/workspace/code/configuration/dnsimple`); avoid broadening the
  query/router plaintext boundary.
- **PodCIDR/SNAT (historical)**: under Phase 0's PodCIDR `ipBlock`, the
  source address of LAN traffic to a ClusterIP depended on where the
  destination pod ran; if on the ingress node the source was that node's
  primary IP (`172.16.1.x`) and ztunnel denied it (observed 2026-12-23T04:04Z:
  20 of 40 LAN requests reset with `src.addr=172.16.1.84` and `allow policies
  exist, but none allowed`). Phase 1 Task 16 replaced the `9090` `ipBlock`
  with a from-less design rule 2 open rule; Task 16 LAN test recorded 20/20
  successful requests. No PodCIDR `ipBlock` remains.
- **Query fail-open**: `thanos-query` has no NetworkPolicy; `9090` is now
  intentionally design rule 2 open, but `10901` remains principal-only — a
  manifest change that drops its ambient label would leave `10901` open
  plaintext too. Keep the pod labels enforced through ArgoCD.
- **Ingestor `19291`**: no production ingress and no allow rule; the
  `kubectl port-forward` diagnostic works via the kubelet/CRI bypass
  (HTTP 200 on `/api/v1/status/tsdb`). Do not add a permanent `19291` allow
  rule. Fallback if kubelet/CRI port-forward is ever blocked: use Prometheus
  TSDB head metrics or a temporary Job-owned diagnostic with an approved
  identity — never a plaintext `19291` ingress rule.
- **Rollouts**: at the Phase 1 audit all 55 Applications were
  Synced/Healthy; StatefulSet updates roll one pod at a time, and a memcached
  cache restart is cold — connections warm progressively (store-0 held 77 +
  20 established connections vs store-1's 20 + 20 at the earlier audit) and
  hit rates recover as the caches fill. After a rollout, let transient
  ztunnel endpoint state converge (stale entries GC on their own) before
  drawing conclusions from connection counts.
- **No egress restrictions**: no Thanos NetworkPolicy remains (all seven
  deleted); the eight ALLOW policies are ingress-only, so S3, OTel tracing,
  and controller API outbound traffic pass with no egress policy. Central OTel
  `4317` is design rule 2 open.
- **ztunnel resource watch**: DaemonSet 8/8 Ready with 0 restarts at the
  2026-12-23 audit; max CPU 0.135 cores, max memory 62.6Mi, only low
  non-sustained CFS throttling, below thresholds. Thanos adds continuous
  remote write, query fan-out, and persistent memcached connections — watch
  ztunnel CPU/memory and restarts per the section 6 note.
- **`workloadSourceSpoofing` stays Disabled** with no
  `allowedSourcePrefixes` annotation on any pod; if RPF drops are observed,
  add the Felix gate and the narrow `192.168.224.0/20` annotation together,
  plus an admission-restriction follow-up.

## 9. Phase 1 shared caller enrollment

**Spec:**
`docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md`;
**plan:**
`docs/superpowers/plans/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers.md`.
Completed 2026-12-23; live audit recorded **2026-12-23T05:27–05:28Z**
(verification re-run **05:28:15–05:28:29Z**, context
`kubernetes-admin@kubernetes`). Earlier Phase 0 counts and rows above are
historical where marked.

### Scope and capture order

Phase 1 enrolled the shared callers behind the existing PodCIDR/NetworkPolicy
rules one workload at a time after pre-staging its AuthorizationPolicy and
transitional release rules. Order: pre-stage policies → CNPG operator →
`prometheus-ext` (smaller canary) → `prometheus-prom-kp-prometheus` →
`prom-grafana` → OTel gateway → connector (new SA split) → central
`monitoring/otel-collector` → `projectcontour/otel-collector` → `otel-logs`
DaemonSet → Alertmanager. After all captures passed, the single retirement PR
removed every remaining Phase 1 source `ipBlock` rule and deleted the 11 Phase
1 NetworkPolicies (10 transitional destination NPs plus the trace connector's
own NP). Out of scope/deferred: `cnpg-system/barman-cloud` and the
`cnpg-system` namespace label; the `monitoring` namespace label and the rest
of `monitoring` (including exporters, fluent-bit-journald, KSM, node-exporter,
operators); HyperDX/rustfs; unmeshed `weknora`/`woodpecker` CNPG clusters;
waypoints, L7 policy, `PeerAuthentication`, egress policy; the Phase 0 capture
alert reused unchanged.

### Identities and automount (2026-12-23 audit)

Live ambient state: **0 namespace labels**; **56 ambient-labeled pods = 55
Running + 1 Succeeded** (`default/vikunja-bootstrap-user-2mvwv`); all 55
Running ambient pods have `ambient.istio.io/redirection=enabled` and none has
`cni.projectcalico.org/allowedSourcePrefixes`. The 21 new Phase 1 Running
pods span 10 workloads (34 prior Phase 0 Running + 21 = 55):

| Namespace / workload | Pods | ServiceAccount | Automount |
|---|---|---|---|
| `cnpg-system` Deployment `cnpg-controller-manager` | 1 | `cnpg-manager` | unset (API default true; API/leader election/webhooks) |
| `monitoring` StatefulSet `prometheus-ext` | 2 | `prometheus-ext` | false (static scrape config, no Kubernetes SD) |
| `monitoring` StatefulSet `prometheus-prom-kp-prometheus` | 2 | `prom-kp-prometheus` | true (Kubernetes SD needs token) |
| `monitoring` StatefulSet `prom-grafana` | 1 | `prom-grafana` | true (config sidecars watch configmaps/secrets) |
| `monitoring` StatefulSet `alertmanager-prom-kp-alertmanager` | 1 | `prom-kp-alertmanager` | false |
| `monitoring` Deployment `otel-agent-gateway` | 2 | `otel-agent-gateway` | unset (API default true; EndpointSlice resolver watch) |
| `monitoring` Deployment `otel-agent-trace-connector` | 2 | `otel-agent-trace-connector` (new SA) | false |
| `monitoring` Deployment `otel-collector-opentelemetry-collector` (central) | 1 | `otel-collector-opentelemetry-collector` | true (`k8s_attributes` processor/API reads) |
| `projectcontour` Deployment `otel-collector` | 1 | `otel-collector` | false (no Kubernetes API use) |
| `monitoring` DaemonSet `otel-logs-opentelemetry-collector-agent` | 8 | `otel-logs-opentelemetry-collector` | true (`k8s_attributes` processor) |

### Final policy rules

**31 AuthorizationPolicies live, all `ZtunnelAccepted=True`:**
`cnpg-system` 1, `default` 2, `immich` 4, `istio-system` 1, `monitoring` 8,
`projectcontour` 3, `thanos` 8, `weknora` 4. **Zero source `ipBlocks`** live
and none in repo AP manifests. New Phase 1 policies (10):

| Policy | Selector | ALLOW rules |
|---|---|---|
| `cnpg-system/cnpg-operator-allow` | `app.kubernetes.io/name: cloudnative-pg` | from-less `9443` (design rule 3 kube-apiserver webhook; `8080` closed) |
| `monitoring/prometheus-ext-allow` | `app.kubernetes.io/name: prometheus`, `instance: ext` | from-less `9090` (design rule 2) |
| `monitoring/prometheus-prom-kp-prometheus-allow` | `app.kubernetes.io/name: prometheus`, `instance: prom-kp-prometheus` | from-less `9090` (design rule 2); principal `monitoring/sa/prom-kp-prometheus` → `8080` |
| `monitoring/grafana-allow` | `app.kubernetes.io/name: grafana`, `instance: prom` | from-less `3000` (design rule 2) |
| `monitoring/alertmanager-allow` | `app.kubernetes.io/name: alertmanager`, `instance: prom-kp-alertmanager` | principals `prom-kp-prometheus`, `prometheus-ext`, `prom-grafana` → `9093`; `prom-kp-prometheus` → `8080` |
| `monitoring/otel-agent-gateway-allow` | `app: otel-agent-gateway` | from-less `4317`, `4318`; principal `prom-kp-prometheus` → `8888` |
| `monitoring/otel-agent-trace-connector-allow` | `app: otel-agent-trace-connector` | principal `otel-agent-gateway` → `4317`; `prom-kp-prometheus` → `8888` |
| `monitoring/otel-collector-allow` | `app.kubernetes.io/name: opentelemetry-collector`, `instance: otel-collector` | from-less `4317`, `4318`, `5140`; principal `prom-kp-prometheus` → `8888` |
| `projectcontour/otel-collector-allow` | `app.kubernetes.io/name: opentelemetry-collector`, `instance: otel-collector` | principals `envoy`, `python-envoy-authz` → `4317`; `prom-kp-prometheus` → `8888` |
| `monitoring/otel-logs-allow` | `app.kubernetes.io/name: opentelemetry-collector`, `instance: otel-logs` | principal `prom-kp-prometheus` → `8888` |

Final destination policy rules (all principal-only unless noted):

| Policy | Final rules |
|---|---|
| `default/cnpg-default-allow` | `vikunja`→`5432`; `cnpg-default`→`5432`,`8000`; `cnpg-manager`→`8000`; `prom-kp-prometheus`→`9187` |
| `immich/immich-server-allow` | `envoy`→`2283`; `prom-kp-prometheus`→`8081`,`8082` |
| `immich/immich-postgres-allow` | `immich-server`→`5432`; `immich`→`5432`,`8000`; `cnpg-manager`→`8000`; `prom-kp-prometheus`→`9187` |
| `immich/immich-machine-learning-allow`, `immich/immich-valkey-allow` | unchanged: `immich-server`→`3003` / `6379` |
| `thanos/thanos-query-allow` | from-less design rule 2 open `9090`; principals `prom-kp-prometheus` and `prom-grafana`→`9090` |
| `thanos/thanos-receive-router-allow` | principal-only: `prometheus-ext`→`19291`; `prom-kp-prometheus`→`19291`,`10902`; `otel-agent-trace-connector`→`19291`; no open `19291` |
| `thanos/thanos-store-allow` | `thanos-query`→`10901`; `prom-kp-prometheus`→`10902` |
| `thanos/thanos-compact-allow` | `prom-kp-prometheus`→`10902` |
| `thanos/thanos-receive-controller-allow` | `prom-kp-prometheus`→`8080` |
| `thanos/thanos-receive-ingestor-default-allow` | `thanos-query`, `thanos-receive-router`→`10901`; `prom-kp-prometheus`→`10902` |
| `thanos/thanos-caching-bucket-memcached-allow`, `thanos/thanos-index-cache-memcached-allow` | `thanos-store`→`11211`; `prom-kp-prometheus`→`9150` |

No paired inner-port + `15008` rules remain in `default`/`immich`/`thanos`.

### NetworkPolicy removals and LAN boundary

**11 Phase 1 NetworkPolicies deleted:** `default/cnpg-default`,
`immich/immich-server`, `immich/immich-postgres`,
`thanos/thanos-receive-router`, `thanos/thanos-store`, `thanos/thanos-compact`,
`thanos/thanos-receive-controller`,
`thanos/thanos-receive-ingestor-default`,
`thanos/thanos-caching-bucket-memcached`,
`thanos/thanos-index-cache-memcached`, and
`monitoring/otel-agent-trace-connector`. Files
`thanos/networkpolicies.yaml` and `immich/networkpolicies.yaml` were deleted;
NetworkPolicy documents were removed from `cluster.default.yaml` and
`otel-agent-trace-connector.yaml`. **16 unrelated NPs remain** (argocd 5,
`nats/nats`, `papra/docling`, `papra/papra`, `rustfs/rustfs`,
`rustfs/rustfs-metrics`, `sleep-analyzer/allow-contour-to-sleep-web`,
`sleep-analyzer/deny-ingress`, `weknora/weknora-frontend`,
`weknora/weknora-postgres`, `woodpecker/buildkitd`,
`woodpecker/rustfs`).

Design rule 2 LAN-open ports: `thanos-query` `9090` (from-less), Prometheus
`prom-kp`/`ext` `9090`, Grafana `3000`, OTel gateway `4317`/`4318`,
central `otel-collector` `4317`/`4318`/`5140`, plus `cnpg-operator` `9443`
from-less for the admission webhook (design rule 3). Metrics/admin/peer ports
(Thanos `10902`/`8080`/`9150` etc.) are principal-only; no PodCIDR `ipBlocks`
remain. Router Service `thanos/thanos-receive-router-service.yaml` no longer
carries the `external-dns.kubernetes.io/hostname:
prom-remote-write.k8s.somemissing.info` annotation or the port-80
`remote-write-http` entry; in-cluster writers use the Service name on `19291`,
and `19291` is principal-only. Task 16 LAN test: 20/20 requests to
`thanos-query` ClusterIP `:9090` succeeded (from-less design rule 2 open),
router `:19291` reset as expected, producing exactly one expected ztunnel deny
from `192.168.231.192` to router `19291` and no other denies.

### Validation and audit evidence (2026-12-23)

- Ambient state: 0 namespace labels; 56 ambient-labeled pods (55 Running + 1
  Succeeded `default/vikunja-bootstrap-user-2mvwv`); all 55 Running
  `redirection=enabled`; 0 `allowedSourcePrefixes`; 21 new Phase 1 Running pods
  across the 10 workloads above.
- AuthorizationPolicies: 31 live, all `ZtunnelAccepted=True`, grouped
  cnpg-system 1, default 2, immich 4, istio-system 1, monitoring 8,
  projectcontour 3, thanos 8, weknora 4; zero source `ipBlocks` live or in
  repo AP manifests. NetworkPolicies: all 11 Phase 1 NPs deleted; 16 unrelated
  remain.
- 55 Applications all Synced/Healthy; CNPG clusters `default` (2),
  `immich` (2), `weknora` (1), `woodpecker` (2) all healthy.
- Independent Phase 1 inventory: 43 expected pods/UIDs matched both the KSM
  label set (56 UID rows) and annotation set (55 UID rows) on both `prom-kp`
  Prometheus replicas, missing 0.
- Prometheus/Thanos: active target counts 200 kp (183 `up == 1`) and 15 ext
  per replica, `down == 0`; original Phase 0 26-target subset up=26;
  remote-write failed/retried counters 0 and queue fresh (<15s, pending
  non-empty); `IstioPodNotCaptured` `ALERTS` 0 on all four Prometheus pods
  (`prom-kp` 0/1, `prom-ext` 0/1); notification error rate 0 on all four;
  Thanos `dedup=false` both writers fresh with no warnings: `vmubtkube-a`
  kp-0/kp-1 549 up-series each (ages 0.13s/0.15s), `ext` ext-0/ext-1 45 each
  (ages 2.8s/1.5s).
- Direct LAN checks passed: `prometheus.k8s...` and `prometheus-ext.k8s...`
  `/-/ready`; Grafana `/api/health`; gateway and central OTLP HTTP/2 `415`;
  syslog TCP connect. Grafana Alertmanager datasource ConfigMap points to
  `http://prom-kp-alertmanager.monitoring:9093/` and `alertmanager-allow`
  contains `prom-grafana`. **Grafana→Alertmanager verified at
  2026-12-23T16:00Z**, after the audit: alerts, alert groups, silences and
  status all returned HTTP 200 through Grafana's Alertmanager datasource API,
  and ztunnel recorded the `prom-grafana` connections as `mutual_tls`.
- Flows verified: `prom-kp-prometheus` HBONE to CNPG/Immich/Thanos/
  Alertmanager/OTel; Grafana→`thanos-query` and health; Alertmanager lists all
  4 Prometheus `activeAlertmanagers`; OTel all 14 pods ambient (gateway 2,
  connector 2, central 1, projectcontour 1, otel-logs 8) with targets up,
  receiver/exporter traffic nonzero, no errors/denies; projectcontour
  collector traces accepted/exported; `otel-logs` 8/8 up and exporting.
- ztunnel: DaemonSet 8/8 Ready, 0 restarts; CPU max 0.135 cores (limit 500m),
  memory max 62.6Mi (limit 512Mi); low background CFS throttling at 10m:
  `8z55g` 0.043, `g9mzw` 0.003, `skdq8` 0.002 periods/s (5m
  0.077/0.007/0.003), not sustained and below thresholds; no ztunnel
  restarts.

### Accepted risks and operational notes

- **Link-local risk after NP deletion:** any host-network process on the same
  node can reach every port on the formerly-NP-selected pods via
  `169.254.7.127/32` and bypass ztunnel (for example CNPG `5432`, Thanos
  `10901`, memcached `11211`). This matches design rule 4 and is already true
  for workloads without a NetworkPolicy; node access control is the boundary.
- **CNPG webhook dependence on ztunnel on the operator node:** nine CNPG
  admission webhooks are `failurePolicy: Fail` and can block CNPG CR writes
  or ScheduledBackups if ztunnel on that node is down; mitigated by ztunnel
  alerts, the from-less `9443` ALLOW policy, sequential rollout, operator
  rollback, and existing ztunnel availability checks.
- **Prometheus rolling rollout transient:** an old unmeshed Prometheus
  replica scraping a newly captured pod's `8080` reloader port can be briefly
  denied while the second replica continues; wait for rollout settle and
  require all targets `up == 1` after completion. `prom-kp` keeps automount
  true for Kubernetes SD; `prometheus-ext` has automount false (static scrape
  config).
- **Legacy plaintext/auth endpoints remain a follow-up:** Prometheus/
  `prometheus-ext` `9090` plain HTTP, Grafana `3000`, `thanos-query` `9090`,
  OTel LAN `4317`/`4318`/`5140` (TCP), and `syslog` plaintext are open by
  design rule 2; syslog UDP bypasses ztunnel; application TLS/auth remains the
  boundary. Move them to external-dns TLS/auth as appropriate in a later
  change.
- **No namespace labels yet:** Phase 1 stayed pod-level; `monitoring` and
  `cnpg-system` namespace labels remain deferred, and `barman-cloud` remains
  unmeshed.
- **ztunnel fail-closed scope and resource headroom:** shared callers add
  scrape, alerting, Grafana, OTel ingestion, and CNPG reconciliation
  dependencies on ztunnel; capacity observations are below thresholds
  (0.135 cores / 62.6Mi / low non-sustained throttling vs 500m/512Mi limits),
  with thresholds to stop and roll back at sustained >0.4 cores, >400Mi, or
  sustained CFS throttling.
- **OTel LAN/open serving and single-replica components:** gateway and
  central collector ports are intentionally LAN-open; Grafana, Alertmanager,
  central collector, and projectcontour collector roll with brief restart
  windows; Alertmanager gossip `9094` is not allowed and scaling beyond one
  replica remains a future exception. Ad-hoc `kube-apiserver` pod-proxy to
  CNPG instance `8000` is denied after retirement; do not add an API-server
  allowance.

### Rollback

Strict reverse order: **retirement → Alertmanager → otel-logs →
projectcontour collector → central collector → connector → gateway → Grafana
→ prometheus-kp → prometheus-ext → CNPG operator.** Reverting the retirement
PR restores the original PodCIDR rules/NPs and router hostname/port 80, and
removes the `thanos-query` open `9090` rule, but it **does not restore IP
fallbacks for Phase 1-new destinations**. Selective rollback must handle
dependents first: `prom-kp-prometheus` → Alertmanager/OTel;
`prometheus-ext`/`prom-grafana` → Alertmanager; `otel-agent-gateway` →
connector; all three router writers (`prom-kp-prometheus`, `prometheus-ext`,
`otel-agent-trace-connector`) need the restored `19291` `ipBlock` before
leaving the mesh. Roll back still-captured dependents first (or obtain
explicit approval for a narrowly scoped temporary plaintext allowance and
remove it once unmeshed). Never remove an ALLOW policy or ServiceAccount while
its workload remains captured; verify restored policies/NPs accepted, targets/
tenants/capture alert healthy, and no unexplained denies after every step.

### Validation commands (Phase 1 final state)

```bash
# Ambient inventory / policy final checks (also sections 4, 7, 8)
kubectl get ns -l istio.io/dataplane-mode=ambient
# Expected: No resources found (0 namespace labels).
kubectl get pods -A -l istio.io/dataplane-mode=ambient --field-selector=status.phase=Running --no-headers | wc -l
# Expected at 2026-12-23 audit: 55 Running (+ 1 Succeeded hook = 56 labeled).
kubectl get authorizationpolicy -A -o json \
  | jq '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
# Expected: 0 (live or repo AP manifests).
kubectl get authorizationpolicy -A -o json \
  | jq -r '.items[] | select([.status.conditions[]? | select(.type=="ZtunnelAccepted" and .status=="True")] | length == 0) | .metadata.name'
# Expected: no output (all 31 ZtunnelAccepted=True).
kubectl get networkpolicy -A -o name | sort
# Expected: 16 unrelated policies only; no Phase 1 NPs.

# Direct LAN checks (read-only; no payload/credentials)
curl -fsS --max-time 8 http://prometheus.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
curl -fsS --max-time 8 http://prometheus-ext.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
curl -fsSk --max-time 8 https://grafana.k8s.somemissing.info/api/health | jq -e '.database == "ok"' >/dev/null
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://agents-otel.k8s.somemissing.info:4317/ || true); [ "$code" = 415 ]
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://otel-collector.k8s.somemissing.info:4317/ || true); [ "$code" = 415 ]
timeout 8 bash -c 'exec 3<>/dev/tcp/syslog.k8s.somemissing.info/514'
kubectl -n monitoring get configmap prom-kp-grafana-datasource -o json | jq -r '.data["datasource.yaml"]' | grep -A3 'type: alertmanager'
kubectl -n monitoring get authorizationpolicy alertmanager-allow -o yaml | grep -F 'prom-grafana'
```

### Deferred follow-ups

1. Label `monitoring` after the remaining monitoring workloads have ALLOW
   policies and SA splits; label `cnpg-system` and enroll or opt out
   `barman-cloud`.
2. Move legacy LAN endpoints (Prometheus/`prometheus-ext`, Grafana,
   `thanos-query`, syslog, OTel LAN) to external-dns TLS/auth as appropriate.
3. Enroll `hyperdx-otel-collector` and the `rustfs` metrics sidecar with their
   Phase 3 namespaces; then tighten central/OTel egress policy.
4. Phase 2 handoff: enroll WeKnora Postgres with its own SA; switch `immich`,
   `weknora`, `thanos` to namespace labels; keep `default` pod-level.
5. Done: ztunnel drains for up to 300s on an upgrade (section 6, "ztunnel
   upgrades").
6. Keep existing Phase 0 parked minors and optional drain observability parked
   as recorded in the high-level plan.
7. Done: `prometheus-ext-alerts.yaml` alerts when `prometheus-ext` falls behind
   or loses samples on remote write. The `PrometheusRemote*` alerts select
   `job="prom-kp-prometheus"` and do not cover it.
