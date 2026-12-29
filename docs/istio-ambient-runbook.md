# Istio ambient mesh runbook (Istio 1.32.2, cluster vmubtkube-a)

> **History.** The workloads moved from ambient to sidecars. Use
> [`istio-sidecar-runbook.md`](istio-sidecar-runbook.md) for the current state,
> the policy rules and the diagnosis. This file stays as the record of the
> ambient rollout and its audits.

Durable runbook and audit record for the ambient rollout on `vmubtkube-a`
(spec: `docs/superpowers/specs/2026-12-20-istio-ambient-design.md`; plan:
`docs/superpowers/plans/2026-12-20-istio-ambient.md`). The stack audit in
section 3 ran read-only on 2026-12-21, after PR #1807 (Vikunja
AuthorizationPolicy) merged and the ArgoCD root app `vmubtkube-a` was
Synced/Healthy. No manifest changes came out of the audit.

This runbook originally documented the Vikunja stack; it now also covers the
later ambient enrollments: the CNPG default cluster (section 7), Immich,
WeKnora, the completed Thanos stack (section 8), the Phase 2
existing-namespace completion (section 10), and the Phase 3A first
new-namespace group (section 11). The Phase 0 inventory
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

**Phase 2 existing-namespace completion (spec:
`docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md`;
plan:
`docs/superpowers/plans/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces.md`)**
completed on 2026-12-24 and is recorded from the live read-only final audit at
2026-12-24T05:20Z (context `kubernetes-admin@kubernetes`): 55/55 Applications
Synced/Healthy, 57 Running ambient pods with an empty expected/live diff, 3
namespace ambient labels (`immich`, `weknora`, `thanos`; `default` remains
pod-level), 33 AuthorizationPolicies all `ZtunnelAccepted=True` with zero
source `ipBlocks`, and 15 NetworkPolicies (`weknora/weknora-frontend`
boundary + 14 unrelated; `weknora-postgres` retired). The WeKnora Postgres is
enrolled with its own identity (ServiceAccount `weknora-postgres`). Sections
1–2, 4, and 6 now reflect this final Phase 2 state and sections 7–9 keep
their Phase 1 evidence with historical markers; the full Phase 2 scope, PR
ledger, audit evidence, accepted limitations, rollback, and deferred
follow-ups are in section 10.

**Phase 3A first new-namespace group (spec:
`docs/superpowers/specs/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces-design.md`;
plan:
`docs/superpowers/plans/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces.md`)**
completed on 2026-12-26 and is recorded from the live read-only final audit at
2026-12-26T04:10Z (context `kubernetes-admin@kubernetes`): 56/56 Applications
Synced/Healthy (55 baseline plus the unrelated `gickup` app from PR #2000),
8 namespace ambient labels (`immich`, `nats`, `papra`, `projectcontour`,
`rustfs`, `sleep-analyzer`, `thanos`, `weknora`), 75 Running ambient pods with
an empty expected/live diff, 40 AuthorizationPolicies all
`ZtunnelAccepted=True` with zero source `ipBlocks` and no `15008` in AP rules,
and 11 NetworkPolicies (10 expected after Phase 3A plus the unrelated
`gickup/deny-ingress`; the Phase 3A group keeps only `papra`'s two egress-only
policies). The normative "NetworkPolicy and AuthorizationPolicy pattern" rules
and table now carry the Decision 8 outbound-only/egress-only clarification
(rule 8). The full Phase 3A scope, PR ledger, per-namespace evidence, accepted
limitations, rollback, and deferred handoff are in section 11; the live-state
counts in sections 1–2 and 4 below are the 2026-12-24 Phase 2 audit and are
superseded for the Phase 3A namespaces by section 11.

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
   its own ALLOW policy before or with enrollment, unless it is documented
   outbound-only (rule 8): a captured workload with no inbound listeners
   relies on mesh-wide default deny and needs no ingress ALLOW policy — do
   not add empty allow-all policies to satisfy an audit. Removing a workload's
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
     meshed traffic and probes break. The final audit requires that no
     transitional NetworkPolicy remains (rule 8).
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
   - **(d) Egress-only isolation on a meshed workload (design rule 5):** an
     existing egress NetworkPolicy that limits what a meshed workload may
     call stays (`papra`/`docling`). It selects enrolled workloads but has no
     ingress rules, so it does not violate the no-ingress-NetworkPolicy rule
     for meshed workloads. Calico sees every meshed destination as port
     `15008`, so it must allow `15008` to each meshed destination by pod
     selector, never to all pods.
5. **Order for moving a workload off NetworkPolicy:** enroll every caller,
   then make the `AuthorizationPolicy` principal-only (no `ipBlocks`), then
   delete the NetworkPolicy. Never delete the NetworkPolicy while an
   `ipBlock` rule is the only Istio rule for a port.
6. **Enrollment target: namespace label for the common case, pod-level
   opt-in for the exception.** Label the Namespace
   `istio.io/dataplane-mode: ambient` when most of its pods have a reason to
   be meshed, opt individual pods out with `istio.io/dataplane-mode: none`,
   or use pod-level opt-in when only a small part of the namespace qualifies.
   Every pod in a labeled namespace must either have its own ALLOW policy, be
   opted out, or be documented outbound-only (rule 8) because of mesh-wide
   default deny. A namespace label also
   captures CronJobs, VolSync movers and other short-lived pods, so each
   phase must account for them. With pod-level labels, a chart or template
   change can silently drop the label and un-enroll a pod. Phase 0 stayed
   pod-level; Phase 2 switched `immich`, `weknora`, and `thanos` to namespace
   labels; `default` and the Phase 3 namespaces follow. `hostNetwork` pods
   are never captured by ambient.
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
8. **Final audit (Decision 8 clarification).** The final audit requires every
   enrolled workload to have either an ingress ALLOW policy or a documented
   outbound-only classification. A captured workload with no inbound
   listeners is documented outbound-only and relies on mesh-wide default deny
   (`istio-system/allow-nothing`); it needs no ingress ALLOW policy, and no
   empty allow-all or no-op ALLOW policy is added to satisfy the audit.
   Meshed workloads have no ingress NetworkPolicy; every NetworkPolicy
   selecting an enrolled workload is egress-only (rule 4d, design rule 5) or
   a `bypass-inbound-capture` boundary policy (rule 4c). Unmeshed workloads
   keep their ingress NetworkPolicies as the only layer (rule 4a), and no
   transitional NetworkPolicy (rule 4b) remains. This clarifies the existing
   one-layer and rule 5 design; it is not an alert or policy-rule change.

| Workload | AuthorizationPolicy | NetworkPolicy |
|---|---|---|
| Meshed, only meshed callers | `ALLOW` with `principals` + `ports` | None (egress-only allowed where required, rule 4d) |
| Meshed, outbound-only (no inbound listeners, rule 8) | None required — documented outbound-only under mesh-wide default deny; no empty ALLOW policy | None (egress-only allowed where required, rule 4d) |
| Meshed, unmeshed `ipBlock` caller (rule 4b) | `ALLOW` with `principals` + `ports`, plus the transitional `ipBlock` rule | Kept until the caller is enrolled; must allow `15008` from meshed callers and `169.254.7.127/32` |
| Boundary, `bypass-inbound-capture` (rule 4c) | Allow-all (one empty rule) | Restricts the plaintext ports |
| Unmeshed | None | Only ingress layer (rule 4a); write as before |

## 1. Enrolled workloads and identities

Phase 2 enrollment is namespace-level for `immich`, `weknora`, and `thanos`
(`istio.io/dataplane-mode: ambient` on the Namespace objects); `default`
remains pod-level, and `monitoring`, `cnpg-system`, `projectcontour` and the
rest stay off (deferred follow-ups; rule 6). There are still **no waypoints
and no Gateway API CRDs** — L4 ztunnel policy only.

Live state at the 2026-12-24T05:20Z final Phase 2 audit (context
`kubernetes-admin@kubernetes`): **3 namespace ambient labels** (`immich`,
`weknora`, `thanos`) and **57 Running ambient pods** with an empty
expected/live diff; every Running captured pod carries
`ambient.istio.io/redirection=enabled` and no pod carries
`cni.projectcalico.org/allowedSourcePrefixes`. Per-namespace Running ambient
pods: `immich` 5, `weknora` 5, `thanos` 15 (25 in the labeled namespaces; the
other 32 are pod-labeled ambient pods in `default`, `monitoring`,
`projectcontour`, and `cnpg-system`). Counts are dated observations (HPAs and
node count can change them); verify the full UID set rather than treating 57
as fixed.

Namespace-label enrollment table (2026-12-24 final audit):

| Namespace | Label | Running ambient pods | Notes |
|---|---|---|---|
| `immich` | ambient | 5 | `immich-1`, `immich-2` (SA `immich`), `immich-machine-learning`, `immich-server`, `immich-valkey`; captured via the namespace label after pod-label cleanup. Accepted live CNPG residue: `immich-1` has no pod label after natural recreation, `immich-2` still carries the ambient pod label (section 10). |
| `weknora` | ambient | 5 | `valkey` (SA `valkey`), `weknora-app` and `weknora-docreader` (SA `weknora`), `weknora-frontend` (SA `weknora-frontend`, boundary annotation preserved), and CNPG `weknora-1` — now meshed: SA `weknora-postgres`, automount false, projected token, captured HBONE. No pod-labeled ambient pods remain. |
| `thanos` | ambient | 15 | All eight workload kinds (section 8); pod labels removed from manifests. |
| `default` | — (pod-level) | 3 | `vikunja` and CNPG `default-1`/`default-2` keep pod labels; the namespace label is deferred to Phase 3. |

(The completed `default/vikunja-bootstrap-user` hook pod is Succeeded and is
excluded from the Running count.)

All four VolSync `ReplicationSource` schedules (`immich/immich`,
`immich/postgres-data`, `weknora/valkey`, `weknora/weknora-data-files`) had
scheduled mover pods created after the namespace labels that were observed
captured (`redirection=enabled`) and completed `Succeeded` in the 05:30Z
window on 2026-12-24; per-source evidence in section 10.

Unmeshed namespaces/workloads (2026-12-24): `cnpg-system/barman-cloud`, the
rest of `monitoring` (blackbox-exporter, event-exporter,
fluent-bit-journald, kubeadm-cert-exporter, prom-kp-operator,
kube-state-metrics, node-exporter, snmp-exporter and others; the `monitoring`
namespace label is deferred), HyperDX/rustfs and other unmeshed components,
and the `woodpecker` CNPG cluster. The `weknora` CNPG cluster was enrolled in
Phase 2 (section 10).

Historical Phase 1 state at the 2026-12-23T05:27–05:28Z audit (verification re-run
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

Unmeshed after Phase 1 (2026-12-23, historical; the `weknora` CNPG cluster
joined the mesh in Phase 2 — section 10): `cnpg-system/barman-cloud` plugin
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

### AuthorizationPolicies (33 live at the 2026-12-24 Phase 2 audit; all `ZtunnelAccepted=True`)

The two policies below were the entire set at the original 2026-12-21
Vikunja-stack audit; the live cluster had 21 at the 2026-12-22 Phase 0 audit
(historical) and 31 at the 2026-12-23 Phase 1 audit, and has **33
AuthorizationPolicies** at the 2026-12-24 Phase 2 audit — all
`ZtunnelAccepted=True` and all active on their enrolled selectors (none are
pre-staged or inert), grouped by namespace. The two additions since Phase 1
are `weknora/weknora-postgres-allow` (Phase 2) and `default/paseo-allow`
(an unrelated Paseo PR merged after the Phase 2 plan baseline; accepted,
principal-only, no from-less rule):

- `cnpg-system` (1): `cnpg-operator-allow`
- `default` (3): `cnpg-default-allow` (CNPG, section 7), `vikunja-allow`,
  `paseo-allow` (unrelated Paseo PR; principal-only)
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
- `weknora` (5): `valkey-allow`, `weknora-app-allow`, `weknora-docreader-allow`,
  `weknora-frontend-allow-all`, `weknora-postgres-allow` (Phase 2)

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

Phase 2 added one destination policy for the newly meshed WeKnora Postgres
(`weknora/istio-authorizationpolicies.yaml`); it is the only access policy on
the captured Postgres:

| Policy | Namespace | Selector | Action | Rules |
|---|---|---|---|---|
| `AuthorizationPolicy/weknora-postgres-allow` | `weknora` | `cnpg.io/cluster: weknora` | `ALLOW` | Exactly 4 principal-only rules: `cluster.local/ns/weknora/sa/weknora` (app/docreader) → `5432`; `cluster.local/ns/weknora/sa/weknora-postgres` (Postgres self) → `5432`, `8000`; `cluster.local/ns/cnpg-system/sa/cnpg-manager` (operator) → `8000`; `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `9187`. No from-less rule and no source `ipBlock`. |

### NetworkPolicy allowances (ambient-specific; final Phase 2 state)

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

**Final Phase 2 state (2026-12-24): 15 NetworkPolicies** — the
`weknora/weknora-frontend` boundary policy plus 14 unrelated policies from
other namespaces (5 in `argocd` (`application-controller`,
`notifications-controller`, `redis`, `repo-server`, `server`), `nats/nats`,
`papra/docling`, `papra/papra`, two in `rustfs` (`rustfs` +
`rustfs-metrics`), two in `sleep-analyzer` (`allow-contour-to-sleep-web` +
`deny-ingress`), and two in `woodpecker` (`buildkitd` + `rustfs`)).
**`NetworkPolicy/weknora-postgres` was deleted in Phase 2**, together with
the temporary outer `15008` and link-local `169.254.7.127/32` → `8000`
kubelet-probe rules that existed during capture (section 10); the resulting
broad link-local reach on WeKnora Postgres ports is an accepted risk
(sections 6 and 10). There are no NetworkPolicies in `default`, `immich`, or
`thanos`, no live NetworkPolicy `ipBlock` rule remains, and no paired
inner-port + `15008` rule remains anywhere. `169.254.7.127/32` link-local
rules now matter only where one of these unrelated NetworkPolicies exists.

(Historical Phase 1 state, 2026-12-23: 16 unrelated NetworkPolicies remained,
including both `weknora` policies — `weknora-frontend` +
`weknora-postgres`.)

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
| 11 | CNPG operator (`cnpg-system/sa/cnpg-manager`, 1 pod) | CNPG pods | `8000` | HBONE | **Updated 2026-12-23: operator captured.** Allowed by `cnpg-default-allow` and `immich-postgres-allow` principal `cluster.local/ns/cnpg-system/sa/cnpg-manager`; NetworkPolicy/ipBlock removed. Operator also calls the then-unmeshed weknora/woodpecker CNPG plaintext passthrough (historical; the `weknora` CNPG cluster is captured since Phase 2 — section 10). |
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
| 32 | CNPG operator (`cnpg-system/sa/cnpg-manager`, 1) | CNPG `default`/`immich`/`weknora` status; unmeshed `woodpecker` CNPG and `barman-cloud` (2026-12-23 historical: `weknora` CNPG also unmeshed then) | `8000` | HBONE / plaintext | **New 2026-12-23; updated 2026-12-24 (Phase 2):** captured operator principal `cnpg-manager` allowed on CNPG `8000`; since Phase 2 the captured `weknora-1` is reached by principal via `weknora-postgres-allow` (section 10); CNPG clusters default(2), immich(2), weknora(1), woodpecker(2) all healthy. |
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

Inventory/state checks (final Phase 2 live state after the 2026-12-24 audit;
Phase 1 expectations are marked historical where they differ):

```bash
# Namespace labels are the enrollment source of truth since Phase 2.
kubectl get ns -l istio.io/dataplane-mode=ambient -o json | jq -r '.items[].metadata.name' | sort
# Expected: exactly 3 — immich, thanos, weknora (default, monitoring and
# cnpg-system remain unlabeled).
# Expected Running ambient set, computed from the labeled namespaces plus
# pod-labeled ambient pods elsewhere (HPA/node drift can change the count, so
# compare UID sets rather than treating 57 as fixed):
NS=$(kubectl get ns -l istio.io/dataplane-mode=ambient -o json \
  | jq -r '[.items[].metadata.name] | join("|")')
kubectl get pods -A -o json | jq -r --arg ns "$NS" '
  .items[]
  | select(.status.phase=="Running" and ((.spec.hostNetwork // false) | not))
  | select((.metadata.namespace | test("^(" + $ns + ")$"))
      or .metadata.labels["istio.io/dataplane-mode"] == "ambient")
  | select(.metadata.labels["istio.io/dataplane-mode"] != "none")
  | [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort \
  > /tmp/expected-running-ambient.tsv
wc -l /tmp/expected-running-ambient.tsv
# Expected at the 2026-12-24 audit: 57 rows (25 in the three labeled
# namespaces — immich 5, weknora 5, thanos 15 — plus 32 pod-labeled ambient
# pods in default/monitoring/projectcontour/cnpg-system). Historical Phase 1
# observation: 56 ambient-labeled pods = 55 Running + the completed
# default/vikunja-bootstrap-user hook pod.
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.namespace,.metadata.name,.status.phase,(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort
# Expected: the pod-labeled ambient pods only — namespace-labeled pods do not
# need a pod label. Running rows all "enabled"; the Succeeded bootstrap hook
# "missing"; the accepted immich-2 CNPG residual appears here (section 10);
# no cni.projectcalico.org/allowedSourcePrefixes on any ambient pod.
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient" or .metadata.namespace == "immich" or .metadata.namespace == "weknora" or .metadata.namespace == "thanos") | .metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // empty' | wc -l
# Expected: 0 (cluster-wide 0 at the final audit).
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.action, ([.status.conditions[]? | .type+"="+.status] | join(","))] | @tsv'
# Expected: the 33 AuthorizationPolicies listed in section 2, all
# ZtunnelAccepted=True and all active on enrolled selectors (cnpg-system: 1;
# default: 3; immich: 4; istio-system: 1; monitoring: 8; projectcontour: 3;
# thanos: 8; weknora: 5). Historical Phase 1 count: 31.
kubectl get authorizationpolicy -A -o json \
  | jq '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
# Expected: 0 (zero live source ipBlocks; none in repo AP manifests).
kubectl get networkpolicy -A -o json \
  | jq -r '.items[] | [.metadata.namespace,.metadata.name] | @tsv' | sort
# Expected: 15 policies (weknora/weknora-frontend boundary + 14 unrelated:
# argocd 5, nats/nats, papra/docling, papra/papra, rustfs/rustfs +
# rustfs-metrics, sleep-analyzer 2, woodpecker/buildkitd + rustfs).
# Historical Phase 1 count: 16 (weknora-postgres was deleted in Phase 2).
kubectl -n default get networkpolicy vikunja
kubectl -n projectcontour get networkpolicy python-envoy-authz
kubectl -n weknora get networkpolicy weknora-postgres
# Expected: NotFound for all three — no NetworkPolicy on those workloads; the
# AuthorizationPolicy is the only ingress policy for each. All 11 Phase 1
# NetworkPolicies (including default/cnpg-default, immich/*, thanos/*, and
# monitoring/otel-agent-trace-connector) are deleted (section 9), and
# NetworkPolicy/weknora-postgres was deleted in Phase 2 (section 10).
```

Capture alert / KSM intent-source checks (Phase 0 alert live after PR #1871
merged and ArgoCD `kube-prometheus` Synced/Healthy; run against both
Prometheus replicas; expected values below are the final Phase 2 audit
observations of 2026-12-24, with Phase 1 counts kept as historical notes):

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
# Build the expected/intent and live-captured UID sets once, then run the
# same checks on both replicas:
NS=$(kubectl get ns -l istio.io/dataplane-mode=ambient -o json \
  | jq -r '[.items[].metadata.name] | join("|")')
kubectl get pods -A -o json | jq -r --arg ns "$NS" '
  .items[]
  | select(.status.phase=="Running" and ((.spec.hostNetwork // false) | not))
  | select((.metadata.namespace | test("^(" + $ns + ")$"))
      or .metadata.labels["istio.io/dataplane-mode"] == "ambient")
  | select(.metadata.labels["istio.io/dataplane-mode"] != "none")
  | [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort \
  > /tmp/expected-running-ambient.tsv
kubectl get pods -A -o json \
  | jq -r '.items[] | select(.status.phase=="Running" and (.spec.hostNetwork|not) and (.metadata.annotations["ambient.istio.io/redirection"]=="enabled")) | [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort > /tmp/live-captured-pods.tsv
POD=prometheus-prom-kp-prometheus-0
PORT=19090
kubectl -n monitoring port-forward pod/$POD $PORT:9090 >/tmp/prom-pf.log 2>&1 &
PROMF=$!
trap 'kill "$PROMF" 2>/dev/null || true' EXIT
sleep 1
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"}))' \
  | jq -r '.data.result[0].value[1] // "missing"'
# Expected: the pod-labeled ambient pod count only (namespace-labeled pods
# do not appear in kube_pod_labels; historical Phase 1 observation: 56).
# Verify the UID set, not the count.
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"}))' \
  | jq -r '.data.result[0].value[1] // "missing"'
# Expected: 57 (every Running captured pod at the 2026-12-24 audit, whether
# captured via a pod label or a namespace label; historical Phase 1: 55).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace) (kube_namespace_labels))' \
  | jq -r '.data.result[0].value[1] // "missing"'
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode=~".+"}))' \
  | jq -r '.data.result[0].value[1] // "0"'
# Expected: ambient-labeled namespace count 3 (immich, thanos, weknora) at
# the 2026-12-24 audit; the 27 total namespace count is the historical
# 2026-12-22 observation (re-check live; deduplicated, raw
# count(kube_namespace_labels) is 54 because KSM has two replicas).
# Full UID-set check (diff -u must be empty); compare each replica's TSV with
# the live TSV:
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"} == 1)' \
  | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-labels-$POD.tsv"
diff -u /tmp/expected-running-ambient.tsv "/tmp/ksm-labels-$POD.tsv"
# Expected: empty diff (57 rows at the 2026-12-24 audit — the alert intent UID
# set, i.e. the IstioPodNotCaptured expr's pod-label branch `or`
# namespace-label branch without the captured `unless`, equals the
# Kubernetes-derived expected Running ambient set on each replica).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"} == 1)' \
  | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-annotations-$POD.tsv"
diff -u /tmp/live-captured-pods.tsv "/tmp/ksm-annotations-$POD.tsv"
# Expected: empty diff (57 rows at the 2026-12-24 audit — the captured UID
# set equals the live captured Running set).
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
checks; each replica's intent TSV must diff empty against
`/tmp/expected-running-ambient.tsv` and each replica's captured TSV against
`/tmp/live-captured-pods.tsv`, and both replicas must independently report
the rule healthy/inactive with `ALERTS` empty. The alert-only KSM metrics are
dropped from Thanos remote
write: querying `kube_pod_labels`, `kube_pod_annotations`, and
`kube_namespace_labels` through `thanos-query` returns status success with 0
series.

Phase 2 WeKnora Postgres / backup / VolSync / observability checks (final
audit observations of 2026-12-24T05:20Z):

```bash
# WeKnora Postgres identity and capture
kubectl -n weknora get cluster weknora \
  -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\t"}{.spec.serviceAccountName}{"\n"}'
# Expected: Cluster in healthy state	1	weknora-postgres
kubectl -n weknora get cluster weknora \
  -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\t"}{.status.conditions[?(@.type=="LastBackupSucceeded")].status}{"\n"}'
# Expected: True	True
kubectl -n weknora get pod weknora-1 \
  -o jsonpath='{.spec.serviceAccountName}{"\t"}{.spec.automountServiceAccountToken}{"\t"}{.metadata.labels["istio.io/dataplane-mode"]}{"\t"}{.metadata.annotations["ambient.istio.io/redirection"]}{"\n"}'
# Expected: weknora-postgres	false	<no pod label>	enabled — captured via
# the namespace label; projected serviceAccountToken source present.
kubectl -n weknora get rolebindings -o json \
  | jq -r '.items[] | select(.metadata.name=="weknora" or .metadata.name=="weknora-barman-cloud") | [.metadata.name, ([.spec.subjects[]?.name] | join(","))] | @tsv'
# Expected: both RoleBindings name only weknora-postgres.
# RBAC matrix: the new SA allowed on all five named permissions, the old app
# SA denied on each:
for res in "secret/postgres-weknora-user" "secret/s3-cnpg-weknora" \
  "clusters.postgresql.cnpg.io/weknora" "objectstores.barmancloud.cnpg.io/weknora-s3"; do
  kubectl -n weknora auth can-i get "$res" --as=system:serviceaccount:weknora:weknora-postgres || true
  kubectl -n weknora auth can-i get "$res" --as=system:serviceaccount:weknora:weknora || true
done
kubectl -n weknora auth can-i update clusters.postgresql.cnpg.io/weknora \
  --subresource=status --as=system:serviceaccount:weknora:weknora-postgres || true
# Expected: yes (new SA) / no (old SA) for the four gets, and yes for the
# status-subresource update.

# WeKnora backups: daily schedule 0 0 4 * * *; WAL archiving and the Barman
# metric present after the SA-migration/capture transitions; a completed
# Backup after both transitions.
kubectl -n weknora get scheduledbackup weknora-daily-backup \
  -o jsonpath='{.spec.schedule}{"\t"}{.status.nextScheduleTime}{"\n"}'
# Expected at the final audit: 0 0 4 * * *	2026-12-25T04:00:00Z. The
# 2026-12-24T04:00Z daily run failed because the Task 8 pod recreation
# restarted the instance manager during the backup; an authorized temporary
# immediate ScheduledBackup produced the completed Backup
# weknora-phase2-verify-backup-20261224045432 (started 04:54:33Z, completed
# 04:55:06Z, owner Cluster) and the temporary ScheduledBackup was deleted
# afterwards (section 10).
kubectl -n weknora get backup -o json \
  | jq -r '.items[] | [.metadata.name, (.status.phase // "-"), (.status.startedAt // "-"), ((.status.completionTime // .status.stoppedAt) // "-")] | @tsv'
# WAL archiving and Barman backup metric (local prom-kp Prometheus):
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace,pod) (cnpg_pg_stat_archiver_last_archived_time{namespace="weknora"})' | jq -c '.data.result'
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace,pod) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace="weknora"})' | jq -c '.data.result'
# Expected: both present for weknora-1 with timestamps after the SA migration
# and capture transitions.

# VolSync mover accounting: one captured + completed scheduled mover per
# ReplicationSource (all four, individually):
for rs in "immich immich" "immich postgres-data" "weknora valkey" \
  "weknora weknora-data-files"; do
  set -- $rs
  kubectl -n "$1" get replicationsource "$2" -o jsonpath='{.status.lastSyncTime}{"\n"}'
done
# Then inspect the window's mover pods/jobs and require the redirection
# annotation plus a completed/Succeeded job (mover pods are ephemeral), e.g.:
for pair in "immich volsync-src-immich" "immich volsync-src-postgres-data" \
  "weknora volsync-src-valkey" "weknora volsync-src-weknora-data-files"; do
  set -- $pair
  kubectl -n "$1" get pods -l "job-name=$2" \
    -o jsonpath='{.items[*].metadata.annotations["ambient.istio.io/redirection"]}{"\n"}'
done
# Expected at the final audit: all four mover pods created after the namespace
# labels were observed captured (`redirection=enabled`) and completed
# `Succeeded` in the 05:30Z window on 2026-12-24 — immich/immich
# (volsync-src-immich-zstjm, start 05:30:09Z, job completed 05:31:04Z,
# lastSync 05:31:03Z), immich/postgres-data (volsync-src-postgres-data-rvgvp,
# start 05:30:08Z, job completed 05:31:13Z, lastSync 05:31:12Z),
# weknora/valkey (volsync-src-valkey-6nldc, start 05:30:11Z, job completed
# 05:30:53Z, lastSync 05:30:52Z), weknora/weknora-data-files
# (volsync-src-weknora-data-files-t6jgn, start 05:30:09Z, job completed
# 05:30:50Z, lastSync 05:30:49Z). Full mover-pod UIDs in section 10.

# Trace connector: 2 replicas healthy; if a target/query/log path is idle at
# audit time, record it explicitly as idle rather than untested.
kubectl -n monitoring get deploy otel-agent-trace-connector \
  -o jsonpath='{.status.readyReplicas}{"\n"}'
# Expected: 2 (final audit: both replicas healthy with no errors/warnings; a
# historical 2h instant query through Thanos succeeded).

# Alert families on both prom-kp replicas — all inactive/ok with ALERTS
# empty: IstioPodNotCaptured, IstioPolicyDenials, CNPGBackupFailed,
# CNPGBackupMetricsMissing, CNPGBackupNeverCompleted, CNPGBackupStale,
# CNPGWALArchivingStalled, WeKnoraPVCAlmostFull, WeKnoraRestartLooping,
# WeKnoraUnavailable, PrometheusExtRemoteWriteFailing,
# OtelCollector{EnqueueFailures,ExportFailures,IngestRejections,
# QueueNearlyFull}, AgentGateway{BackendErrors,ExportFailures,
# MissingBackends,QueueFull}, AgentTraceConnector{ExportDrops,
# IngestRejections,MetricsExportFailures,MetricsTranslationFailures}.
curl -fsSG "http://127.0.0.1:$PORT/api/v1/rules" \
  | jq -r '.data.groups[].rules[] | select(.type=="alerting" and (.health!="ok" or .state!="inactive")) | [.name,.state,.health] | @tsv'
# Expected: none of the in-scope families listed; at the final audit every
# family above was inactive/ok with value 0 on both replicas.
```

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
   gracefully so it removes its own CNI config. On any node where state
   remains, do these steps before removing `/opt/cni/bin/istio-cni` by hand
   (also do them if that binary is already missing). They are only for a full
   Istio removal, after every workload is unenrolled:
   - delete `/etc/cni/net.d/02-istio-cni.conflist` and
     `/etc/cni/net.d/.istio-owned-previous`;
   - if `/etc/cni/net.d/10-calico.conflist` has a stale `istio-cni` entry,
     remove **only that plugin entry (never the Calico plugin)**. Never delete
     this file.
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
    `ambient.enableAmbientDetectionRetry: true` it retries for about 30s, then
    pod creation fails and kubelet tries again. With the chart default
    (`false`) it retries once, logs the error, and can let the pod start
    uncaptured.
  - The CNI config that CRI-O uses has no `istio-cni` entry, so the plugin
    never runs. `istioOwnedCNIConfig: true` is set to prevent this at boot
    (see "CNI config at node boot" below).
  - For a pod that did start uncaptured, the agent also watches pods. On a
    later update it enrolls any labeled pod that lacks the annotation,
    retrying temporary errors without limit. The gap is normally brief.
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
- **CNI config at node boot.** Requirement: a mesh pod must never start
  outside the mesh. If capture is not possible, the pod must not start.
  `application.istio-cni.yaml` sets `istioOwnedCNIConfig: true` and
  `ambient.enableAmbientDetectionRetry: true` for this reason. The behaviour
  below is from the 1.32.2 source; it is not yet tested with a node reboot on
  this cluster.
  - *Files:* istio-cni writes `/etc/cni/net.d/02-istio-cni.conflist` (Calico's
    plugins plus `istio-cni`) and removes its entry from
    `10-calico.conflist`. It copies from the Calico file
    (`cniConfFileName`) and rewrites `02` when that file changes. CRI-O uses
    the first valid file by name, so `02` wins.
  - *Why a separate file:* Calico rewrites `10-calico.conflist` when
    calico-node starts. When the `istio-cni` entry was in that file, a mesh pod
    ran outside the mesh for about 10s after a worker reboot.
  - *Blocked pods are intended.* After a boot, no pod on the pod network can
    start on the node until istio-cni is up, whether or not the pod is in the
    mesh. Mesh pods also wait for ztunnel. Pods also fail to start while the
    plugin cannot read the pod or namespace from the API server. Kubelet
    retries, so temporary `FailedCreatePodSandBox` events are expected. The
    istio-cni pod is exempt, and `hostNetwork` pods such as calico-node do not
    use CNI.
  - *If a node stays blocked:* cordon the node, then fix istio-cni or ztunnel
    on it. Leave `02-istio-cni.conflist` in place. Blocked pods start by
    themselves when istio-cni and ztunnel recover.
  - **Warning:** do not delete `02-istio-cni.conflist` on a node that runs mesh
    pods. CRI-O then uses `10-calico.conflist`, and mesh pods start outside the
    mesh.
  - *Not covered; mesh pods can still start outside the mesh when:*
    - `02-istio-cni.conflist` is missing or invalid. CRI-O skips it and uses
      Calico's file (fails open).
    - a new node has Calico's file but istio-cni has not written `02` for the
      first time. The `cni.istio.io/not-ready` taint does not stop DaemonSet
      pods that tolerate it.
    - these settings are rolled back. That reopens the reboot gap.
  - Do not delete the istio-cni DaemonSet to roll back these settings. Use a
    Git revert, and only if the reopened gap is accepted.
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
  thresholds. At the 2026-12-24 Phase 2 final audit the DaemonSet was 8/8
  with max CPU ~0.093 cores, max memory ~61.5Mi, and CFS throttling
  ~0.0035 periods/s (`ztunnel-cm7zf`, decayed from the Task 6 transient;
  `container="istio-proxy"` series). Capturing shared callers expands the ztunnel fail-closed scope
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
- **Namespace labels since Phase 2 (2026-12-24).** `immich`, `weknora`, and
  `thanos` are labeled `istio.io/dataplane-mode: ambient`; `default` remains
  pod-level, and `monitoring`/`cnpg-system` labels plus `barman-cloud`
  enrollment remain deferred follow-ups (labeling `monitoring` now would
  capture many unmeshed exporters/workloads on SA `default` or without ALLOW
  policies).
- **Namespace labels capture existing and future pods dynamically.** The
  istio-cni node agent watches Namespaces and enqueues all pods in the
  namespace when a label lands, so no restart is needed to capture existing
  pods; the same mechanism captures future VolSync movers, CronJobs, and any
  new workload. Every pod in a labeled namespace must have an ALLOW policy, an
  explicit `istio.io/dataplane-mode: none` opt-out, or a documented
  outbound-only classification (rule 8) because of the mesh-wide default
  deny — a future CNPG-generated Job in `weknora` is the
  known example (section 10). The `IstioPodNotCaptured` alert's
  namespace-label branch is live and keeps these namespaces covered even if a
  chart drops a pod label.
- **Removing pod labels rolls workloads.** Pod-label cleanup changes pod
  templates and rolls Deployments/StatefulSets; the namespace label keeps new
  and existing pods captured through the rollout. Removing a namespace label
  with pod labels already stripped would unmesh the namespace — never do that
  (rollback order in section 10).
- **WeKnora Postgres identity and policy.** `ServiceAccount/weknora-postgres`
  (automount false, projected token) replaced the shared app SA through CNPG
  `spec.serviceAccountName`; the field is immutable once set and CNPG does not
  migrate existing RoleBindings, so both RoleBindings were pre-patched with
  the new subject before the spec change and the old `weknora` subject removed
  after verification; the single-instance restart is brief and bounded.
  `weknora-postgres-allow` (4 principal-only rules) is the only access policy
  on the captured Postgres.
- **WeKnora Postgres NetworkPolicy retirement.** While the Postgres was
  captured under `NetworkPolicy/weknora-postgres`, that policy carried a
  temporary outer `15008` rule and a link-local `169.254.7.127/32` → `8000`
  probe rule so meshed traffic and kubelet probes kept passing; both temporary
  rules were deleted together with the whole NetworkPolicy after capture and
  flows were verified. The accepted consequence: host-network processes on the
  same node can reach the Postgres ports through `169.254.7.127/32` and bypass
  ztunnel (the Phase 1 link-local reach risk, now applying to WeKnora
  Postgres too).
- **WeKnora frontend boundary preserved.** `weknora-frontend` keeps
  `bypass-inbound-capture: "true"`, its `weknora-frontend` NetworkPolicy
  (`8443`, `15008`), and the allow-all AuthorizationPolicy; LAN ingress
  remains nginx TLS/application login, not ztunnel.
- **Immich CNPG pod-label residue (accepted).** Removing the CNPG
  `inheritedMetadata` ambient label does not unlabel running pods; at the
  final audit `immich-1` had lost the label at natural recreation while
  `immich-2` still carried it. Both are captured via the namespace label
  regardless; do not force a database restart solely for metadata cleanup.
- **ztunnel CFS throttle series:** measure ztunnel throttling with
  `container="istio-proxy"` series — the pod-level cgroup series double
  counts. Task 6 rollout transient: `ztunnel-cm7zf` showed rollout-related CFS
  throttling up to ~0.45 periods/s during storage rollouts, which decayed
  below 0.01 after the rollout; steady-state capacity stayed within limits.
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
- Unmeshed (2026-12-23, historical): `barman-cloud` plugin Deployment
  (`cnpg-system`, SA `plugin-barman-cloud`), the rest of `monitoring`, and the
  `weknora`/`woodpecker` CNPG clusters — the `weknora` CNPG cluster joined the
  mesh in Phase 2 (section 10). Historical 2026-12-22 audit state:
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
| CNPG operator (captured SA `cnpg-manager`, 1 pod, automount unset/API default true) | `default`/`immich` CNPG status | `8000` | Principal in `cnpg-default-allow` and `immich-postgres-allow`; no NetworkPolicy/ipBlock; operator also reaches the then-unmeshed `weknora`/`woodpecker` plaintext passthrough (historical; `weknora` captured since Phase 2 — section 10) |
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
- **WeKnora's CNPG cluster (historical Phase 1 note; superseded by Phase
  2)**: it stayed out of the mesh with a different policy model until Phase 2
  enrolled it — dedicated SA `weknora-postgres`, the `weknora` namespace
  label, the one-layer `weknora-postgres-allow` policy, and
  `NetworkPolicy/weknora-postgres` retired. See section 10 for the record,
  rollback, and accepted limitations.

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

All enrollment was pod-level at the Phase 0/1 audits
(`istio.io/dataplane-mode: ambient` on the pod template; memcached via chart
`podLabels`) — **no namespace was labeled** then (historical; Phase 2
switched `thanos` to the namespace label and removed the pod labels, section
10) — and there are no waypoints or Gateway API objects. 15 Running pods at audit:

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

Namespace `thanos` was not labeled at these audits (historical; labeled
ambient in Phase 2 — section 10): all eight workload kinds were enrolled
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

Historical Phase 1 ambient state: **0 namespace labels** (Phase 2 added the
three namespace labels — section 10); **56 ambient-labeled pods = 55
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
`otel-agent-trace-connector.yaml`. **16 unrelated NPs remained** (historical
Phase 1 count; 15 remain after Phase 2 deleted `weknora/weknora-postgres` —
section 10) (argocd 5,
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
- **No namespace labels yet (historical Phase 1 note):** Phase 1 stayed
  pod-level. Phase 2 labeled `immich`, `weknora`, and `thanos` (section 10);
  `monitoring` and `cnpg-system` namespace labels remain deferred, and
  `barman-cloud` remains unmeshed.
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
# Expected: No resources found (0 namespace labels). (Historical Phase 1
# expectation; Phase 2 expects exactly 3 — section 10.)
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
4. Done (Phase 2, 2026-12-24): enrolled WeKnora Postgres with its own SA;
   switched `immich`, `weknora`, `thanos` to namespace labels; kept `default`
   pod-level (section 10).
5. Done: ztunnel drains for up to 300s on an upgrade (section 6, "ztunnel
   upgrades").
6. Keep existing Phase 0 parked minors and optional drain observability parked
   as recorded in the high-level plan.
7. Done: `prometheus-ext-alerts.yaml` alerts when `prometheus-ext` falls behind
   or loses samples on remote write. The `PrometheusRemote*` alerts select
   `job="prom-kp-prometheus"` and do not cover it.

## 10. Phase 2 existing-namespace completion

**Spec:**
`docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md`;
**plan:**
`docs/superpowers/plans/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces.md`.
Completed 2026-12-24; final read-only audit recorded at 2026-12-24T05:20Z
(context `kubernetes-admin@kubernetes`). Phase 2 finished the namespaces that
were already in the mesh: it confirmed the Phase 1 clean-up, enrolled the
WeKnora Postgres with its own identity, and switched `immich`, `weknora`, and
`thanos` from pod labels to namespace labels. `default` stays pod-level.

### Scope and order

Per the spec's decision 1: prove namespace labeling on existing workloads
before the only new capture —

1. Confirm the Phase 1 clean-up: no AP source `ipBlock`, no paired
   inner-port + `15008` NetworkPolicy rule, `thanos-query` `9090` from-less
   open, router principal-only.
2. Label `immich`, clean its pod labels.
3. Label `thanos`, clean its pod labels in three rollout batches (memcached
   caches; query/router/controller Deployments; store/compact/ingestor
   StatefulSets).
4. Prepare and migrate the WeKnora Postgres identity, label `weknora`
   (which dynamically captures the Postgres), retire
   `NetworkPolicy/weknora-postgres`, clean WeKnora pod labels.
5. Final audit and this runbook section.

### PR ledger

Phase 2 landed as isolated PRs, in task order: #1952, #1953, #1959, #1962,
#1963, #1964, #1966, #1971, #1973, #1975, #1976 (the final audit/close-out PR
records this section; docs-only, no cluster effect).

### Namespace labels and pod-label cleanup

- `immich/namespace.immich.yaml`, `weknora/namespace.weknora.yaml`, and
  `namespace.thanos.yaml` carry `istio.io/dataplane-mode: ambient`; final
  count is exactly 3 (`default`, `monitoring`, `cnpg-system` and all others
  unlabeled).
- Pod-level ambient labels were removed from the `immich`, `thanos`, and
  `weknora` workload manifests. Removing pod template labels rolls the
  controllers; the namespace label kept every pod captured through the
  rollouts. Live residue (accepted): `immich-1` has no ambient pod label
  after natural recreation, `immich-2` still carries one (CNPG does not
  remove labels from existing pods); both are captured via the namespace
  label. No pod-labeled ambient pods remain in `weknora` or `thanos`.
- The namespace label also captures future VolSync movers, CronJobs, and new
  workloads; mover capture is verified below. There are no opt-outs in the
  three namespaces.

### WeKnora Postgres identity, SA migration, RoleBindings, RBAC

- `ServiceAccount/weknora/weknora-postgres` (automount false) was added and
  the CNPG Cluster migrated with `spec.serviceAccountName: weknora-postgres`
  (immutable once set; permanent prerequisite). The live
  `RoleBinding/weknora` and `RoleBinding/weknora-barman-cloud` were
  pre-patched with the new subject before the spec change; after the Postgres
  pod rolled and was verified, the old `ServiceAccount/weknora` subject was
  removed. RoleBindings stay operator-generated/out of Git, as with the
  CNPG `default` migration (upstream #11332 workaround).
- Final RBAC matrix at the 2026-12-24 audit: the new SA is allowed
  `get secret/postgres-weknora-user`, `get secret/s3-cnpg-weknora`,
  `get clusters.postgresql.cnpg.io/weknora`,
  `update clusters.postgresql.cnpg.io/weknora --subresource=status`, and
  `get objectstores.barmancloud.cnpg.io/weknora-s3`; the old app SA `weknora`
  is denied on all five. Both RoleBindings name only
  `ServiceAccount:weknora:weknora-postgres`.
- The pod identity: `weknora-1` runs as SA `weknora-postgres`, automount
  false, projected `serviceAccountToken` source, captured (HBONE). The
  single-instance restart was brief and bounded (Task 8); CNPG reports
  `Cluster in healthy state`, ready 1, `ContinuousArchiving=True`,
  `LastBackupSucceeded=True`.

### Final policy matrix and NetworkPolicy retirement

- `AuthorizationPolicy/weknora/weknora-postgres-allow` selects
  `cnpg.io/cluster: weknora` with exactly 4 principal-only rules:
  `weknora` (app/docreader) → `5432`; `weknora-postgres` (Postgres self) →
  `5432`, `8000`; `cnpg-manager` (operator) → `8000`; `prom-kp-prometheus` →
  `9187`. No from-less rule, no source `ipBlock`, no `15008` in the AP.
  This makes WeKnora Postgres a one-layer policy workload, matching the CNPG
  `default`/`immich` model; the `weknora-frontend` boundary (NetworkPolicy
  `8443`,`15008` + allow-all AP + `bypass-inbound-capture`) is preserved.
- **Final AuthorizationPolicy count is 33, not the plan's 32:** Phase 2
  added `weknora-postgres-allow` (32 at the Phase 2 task baseline), and an
  unrelated Paseo PR added `default/paseo-allow` after the Phase 2 plan
  baseline, reaching 33. All 33 are `ZtunnelAccepted=True`, and zero APs
  carry a source `ipBlocks` rule. `paseo-allow` is accepted as-is
  (principal-only); it is not a Phase 2 change.
- **NetworkPolicy retirement:** `NetworkPolicy/weknora-postgres` was deleted
  after capture and flows were verified. While the captured Postgres was
  still selected by that NetworkPolicy, it temporarily carried an outer
  `15008` rule (sources: WeKnora app/docreader pods, the CNPG cluster pods,
  the `cnpg-system` operator, `monitoring` Prometheus) and a link-local
  `169.254.7.127/32` → TCP `8000` kubelet-probe rule, so meshed traffic and
  probes kept passing until retirement; both temporary rules were deleted
  with the whole NetworkPolicy. Accepted consequence: host-network processes
  on the same node can reach WeKnora Postgres ports through
  `169.254.7.127/32` and bypass ztunnel (link-local reach risk; node access
  control is the boundary).
- **Final NetworkPolicy count is 15:** `weknora/weknora-frontend` (the one
  in-scope boundary policy) plus 14 unrelated policies from other namespaces
  (argocd 5, `nats/nats`, `papra/docling`, `papra/papra`, `rustfs/rustfs` +
  `rustfs-metrics`, `sleep-analyzer` 2, `woodpecker` 2). No NetworkPolicy
  exists in `default`/`immich`/`thanos`; no paired inner+`15008` rule and no
  live NetworkPolicy `ipBlock` rule remains.
- `thanos-query` `9090` stays a from-less design rule 2 open rule (plus
  explicit principals) and the router stays principal-only — unchanged by
  Phase 2.

### Final audit evidence (2026-12-24T05:20Z)

- Applications: 55/55 Synced/Healthy.
- Namespace labels: exactly 3 (`immich`, `thanos`, `weknora`);
  `default`, `monitoring`, `cnpg-system` unlabeled.
- Ambient pods: 57 expected Running ambient pods (all Running non-hostNetwork
  pods in the three labeled namespaces plus pod-labeled ambient pods
  elsewhere; no explicit `none`), empty expected/live diff; all captured pods
  `redirection=enabled`; zero `allowedSourcePrefixes`. Per labeled namespace:
  `immich` 5, `weknora` 5, `thanos` 15.
- WeKnora pod inventory at audit: `valkey` (SA `valkey`), `weknora-1`
  (SA `weknora-postgres`), `weknora-app`, `weknora-docreader` (SA `weknora`),
  `weknora-frontend` (SA `weknora-frontend`, bypass annotation true) — all
  captured, no WeKnora pod ambient labels in manifests.
- Policies: 33 AuthorizationPolicies, all `ZtunnelAccepted=True`, zero source
  `ipBlocks`; `weknora-postgres-allow` matches its exact shape
  (app 5432, self 5432/8000, operator 8000, prom-kp 9187; no from-less rule);
  `thanos-query` from-less `9090` and router principal-only unchanged.
  15 NetworkPolicies as above; no paired `15008`; no NP `ipBlock`.
- KSM/alerts on both `prom-kp` replicas: namespace labels exactly 3
  (`immich` 1, `thanos` 1, `weknora` 1); alert intent UID set equals the
  expected Running ambient UID set; captured UID set equals the live captured
  set; `IstioPodNotCaptured`, `IstioPolicyDenials`, `CNPGBackup*`,
  `CNPGWALArchivingStalled`, `WeKnora*`, `PrometheusExt*`,
  `OtelCollector.*`, `AgentGateway.*`, and `AgentTraceConnector.*` all
  inactive/ok with value 0 on both replicas.
- CNPG: clusters `default`(2), `immich`(2), `weknora`(1), `woodpecker`(2)
  healthy; weknora ready 1 with `ContinuousArchiving=True` /
  `LastBackupSucceeded=True`.
- WeKnora backups: WAL archive metric and Barman
  `last_available_backup_timestamp` present after the SA-migration/capture
  transitions. The daily scheduled backup `weknora-daily-backup-20261224040000`
  failed because the Task 8 pod recreation restarted the instance manager
  during the backup window; an authorized temporary immediate ScheduledBackup
  then produced the completed Backup `weknora-phase2-verify-backup-20261224045432`
  (started 2026-12-24T04:54:33Z, stopped/completed 04:55:06Z, owner Cluster);
  the temporary ScheduledBackup was deleted afterwards. Next daily run:
  2026-12-25T04:00:00Z (`weknora-daily-backup`, schedule `0 0 4 * * *`).
- VolSync mover capture (05:30Z window, 2026-12-24), one captured + completed
  scheduled mover per source:
  - `immich/immich`: pod `volsync-src-immich-zstjm`,
    UID `8ffd9987-8bff-4930-bd94-fa4d2d218f35`, start 05:30:09Z, observed
    Running with `redirection=enabled`, job `volsync-src-immich` completed
    05:31:04Z, lastSync 05:31:03Z.
  - `immich/postgres-data`: pod `volsync-src-postgres-data-rvgvp`,
    UID `5f1374b4-ee30-43e6-b3f4-4a1b3d4c4ef0`, start 05:30:08Z,
    `redirection=enabled`, job completed 05:31:13Z, lastSync 05:31:12Z.
  - `weknora/valkey`: pod `volsync-src-valkey-6nldc`,
    UID `957bfd79-65b9-4f36-ac58-9abe3a43273f`, start 05:30:11Z,
    `redirection=enabled`, job completed 05:30:53Z, lastSync 05:30:52Z.
  - `weknora/weknora-data-files`: pod `volsync-src-weknora-data-files-t6jgn`,
    UID `e12a6be1-d92b-4da2-a108-ecebbfc513ac`, start 05:30:09Z,
    `redirection=enabled`, job completed 05:30:50Z, lastSync 05:30:49Z.
- Prometheus/observability: activeTargets 200/200 `up` (down 0); in-scope
  `immich`/`weknora`/`thanos` targets 20/20 `up`; remote-write failed and
  retried increases 0 over 10m, queue age ~4.3s, samples pending ~442; Thanos
  tenants `vmubtkube-a`/`ext` fresh with no warnings, `dedup=false`; trace
  connector 2 replicas healthy with no errors (no active ingest observed at
  audit time — idle path recorded explicitly, not silently skipped);
  historical 2h instant query succeeded; memcached cache hits 8191 of 14066
  requests, operation failures 0; compact healthy (56 blocks marked).
- LAN checks: `immich.apps.somemissing.info` ping `pong`, WeKnora HTTP 200,
  Thanos ready `OK`.
- ztunnel: 8/8 pods, capacity within thresholds at the final audit — max CPU
  ~0.093 cores (`ztunnel-zdsd2`), max memory ~61.5Mi (`ztunnel-cm7zf`), CFS
  throttling ~0.0035 periods/s (`ztunnel-cm7zf`), measured with
  `container="istio-proxy"` series (pod-level cgroup series double counts).
  Task 6 rollout transient: `ztunnel-cm7zf` throttling up to ~0.45 periods/s
  during storage rollouts decayed below 0.01 after the rollout; no sustained
  breach at steady state. In-scope ztunnel workloads all HBONE:
  `immich` 5, `thanos` 15, `weknora` 5.
- Transient app note: the WeKnora app pod restarted once during the Task 11
  startup window due to the concurrent valkey rollout (Redis connection
  reset); it recovered to Ready with restart count 1 and no ongoing errors.
- `default` confirmation: no namespace label, 0 NetworkPolicies, 3
  AuthorizationPolicies (`cnpg-default-allow`, `paseo-allow`,
  `vikunja-allow`) accepted, no source `ipBlocks`, no from-less rules, and no
  `default` manifest changes in Phase 2 PRs.

### Accepted limitations

- **Future CNPG-generated Jobs in `weknora` (fail-closed):** any operator Job
  carrying `cnpg.io/cluster: weknora` in the labeled namespace is captured by
  the namespace label and selected by `weknora-postgres-allow`, but has no
  matching inbound rule, so it stays fail-closed (denied, not exposed). The
  same default-deny applies to any new workload in the three labeled
  namespaces: it needs an ALLOW policy or an explicit `none` opt-out.
- **Immich CNPG pod-label residue:** `immich-2` retains the ambient pod label
  until natural recreation; accepted, capture is by namespace label
  regardless.
- **Link-local reach on WeKnora Postgres** after the NetworkPolicy deletion
  (as in Phase 1).
- **WeKnora app/docreader still share SA `weknora`** (Postgres only got its
  own identity); the split is a deferred follow-up.
- **ztunnel fail-closed scope** widens with each labeled namespace; capacity
  is observed within thresholds, and the existing ztunnel alerts remain.

### Rollback order and caveats

Docs-only record; reverting this section restores prior runbook text with no
cluster effect. For live Phase 2 changes, the strict reverse order per the
spec: revert pod-label cleanup PRs first (pod labels roll back in; the
namespace label keeps capture), restore `NetworkPolicy/weknora-postgres`
(including the temporary `15008`/link-local probe rules) before reverting the
`weknora` namespace label if the Postgres capture must be undone, then revert
the namespace-label PRs. Never remove `ServiceAccount/weknora-postgres`, its
RoleBindings, or `spec.serviceAccountName` (immutable), and never remove an
ALLOW policy while its workload is still captured — under
`istio-system/allow-nothing` that fails closed. Removing a namespace label
with pod labels already stripped would unmesh the namespace; restore pod
labels and verify capture first.

### Deferred follow-ups

1. `default` namespace label (Phase 3): account for its remaining workloads
   and temporary opt-outs first.
2. Phase 3 namespaces (`papra`, `sleep-analyzer`, `nats`, `rustfs`, rest of
   `projectcontour`, `hyperdx`, `argocd`, `woodpecker`, `media`) per the
   high-level design.
3. `monitoring` and `cnpg-system` namespace labels (including
   `barman-cloud` enrollment or opt-out).
4. WeKnora app/docreader ServiceAccount split (docreader identity).
5. Done in Phase 2: WeKnora Postgres enrollment and identity split, `immich`/
   `weknora`/`thanos` namespace labels, Phase 1 clean-up confirmation.

## 11. Phase 3A first new-namespace group

**Spec:**
`docs/superpowers/specs/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces-design.md`;
**plan:**
`docs/superpowers/plans/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces.md`.
Completed 2026-12-26; final read-only audit recorded at 2026-12-26T04:10Z
(context `kubernetes-admin@kubernetes`). Phase 3A enrolled the first
high-level Phase 3 group — `papra`, `sleep-analyzer`, `nats`, `rustfs`, and
the `contour` remainder of `projectcontour` — with dedicated identities,
principal-only AuthorizationPolicies (plus the two design-rule-2 from-less
LAN-open rule sets on NATS `4222` and RustFS `9000`/`9001`), preserved
`papra`/`docling` egress isolation, and retired ingress NetworkPolicies. The
normative pattern rules were clarified at close-out with the Decision 8
outbound-only/egress-only rules (rule 8 and rule 4d above).

### Scope and order

For each namespace in order — `papra`, `sleep-analyzer`, `nats`, `rustfs`,
`projectcontour` — the same three-PR shape:

1. Prep PR: dedicated ServiceAccounts (`automountServiceAccountToken: false`),
   `serviceAccountName` assignments, principal-only AuthorizationPolicies,
   and temporary outer `15008` NetworkPolicy rules plus link-local
   `169.254.7.127/32` probe rules, pre-staged while the namespace is unmeshed
   (inert; a Phase 1-style refinement of design rule 9).
2. Capture PR: the namespace `istio.io/dataplane-mode: ambient` label only
   (`projectcontour` via a `vendored/contour/kustomization.yaml` patch).
3. Cleanup PR: retire ingress NetworkPolicies, restore NATS RollingUpdate,
   remove `projectcontour` pod ambient labels, verify the negative matrix.

Chart renders were asserted before each chart-changing prep PR; rendered
values matched the spec after the NATS correction recorded in the PR ledger.

### PR ledger

Phase 3A landed as isolated PRs, in task order: papra prep #2008 (`63d545a`),
capture #2010 (`e62f6df`), cleanup #2014 (`8133cb7`); sleep-analyzer prep
#2018 (`253bad0`), capture #2020 (`1abf851`), cleanup #2021 (`073943e`); nats
prep #2024 (`6a40fd3`) plus fix #2025 (`17d159b`, added
`rollingUpdate: null` for OnDelete — live ArgoCD `ComparisonError`), capture
#2026 (`319cc03`), cleanup #2027 (`50297c4`) plus fix #2028 (`11e835d`,
restored explicit RollingUpdate — the chart base omits `updateStrategy`);
rustfs prep #2029 (`72c18db`), capture #2031 (`7cf1035`), cleanup #2034
(`935d4d8`); projectcontour contour-AP prep #2035 (`4278fb9`), capture #2036
(`c4b9d92`), cleanup #2037 (`1039d01`); and the docs-only Task 16 close-out
PR recording this section.

Chart value corrections made during Tasks 7/9 (also fixed in the spec/plan):
the NATS chart values path is `statefulSet.merge.spec.updateStrategy`; use
`{type: OnDelete, rollingUpdate: null}` for OnDelete and explicit
`{type: RollingUpdate, rollingUpdate: {maxUnavailable: 1, partition: 0}}` to
restore RollingUpdate, because the chart base omits `updateStrategy`.

### Final audit evidence (2026-12-26T04:10Z)

- Applications: 56/56 Synced/Healthy (55 baseline plus the `gickup` app from
  unrelated PR #2000).
- Namespace ambient labels: exactly 8 — `immich`, `nats`, `papra`,
  `projectcontour`, `rustfs`, `sleep-analyzer`, `thanos`, `weknora`.
- Ambient pods: 75 expected == 75 live captured (empty expected/live diff),
  per namespace: `cnpg-system` 1, `default` 4, `immich` 5, `monitoring` 19,
  `nats` 4, `papra` 2, `projectcontour` 10, `rustfs` 5, `sleep-analyzer` 5,
  `thanos` 15, `weknora` 5. Phase 3A group: papra 2/2, sleep-analyzer 5/5,
  nats 4/4, rustfs 5/5, projectcontour 10/10.
- AuthorizationPolicies: 40, all `ZtunnelAccepted=True`; zero source
  `ipBlocks`; no `15008` entries in AP rules.
- NetworkPolicies: 11 total — argocd 5, `gickup/deny-ingress` (unrelated,
  from PR #2000), `papra/docling` (egress-only DNS), `papra/papra-egress`
  (egress-only DNS plus docling `15008`), `weknora/weknora-frontend`
  (boundary), `woodpecker/buildkitd`, `woodpecker/rustfs`. The count is 11
  versus the 10 expected from the Phase 3A baseline: the extra
  `gickup/deny-ingress` was added by the unrelated PR #2000, not by Phase 3A.
  Group-1 end state: `papra` keeps only its two egress-only NetworkPolicies;
  `sleep-analyzer`, `nats`, `rustfs`, and `projectcontour` have none. Zero NP
  `ipBlock` rules; zero paired inner-port + `15008` NP rules.
- KSM/alerts on both `prom-kp` replicas: namespace label count 8; intent UID
  set equals expected; captured UID set equals live captured;
  `IstioPodNotCaptured`, `IstioPolicyDenials`, and the Nats/Rustfs/Papra/
  SleepAnalyzer alert families quiet.
- ztunnel: 8/8 ready; top CPU max ~127m, memory max ~81Mi — within the
  500m/512Mi thresholds and the sustained-breach gates.

### Per-namespace evidence

Fresh-connection, negative-probe, and short-lived-workload evidence per
namespace (all from the 2026-12-26 audits; intentional denials are ztunnel
`allow policies exist, but none allowed` log lines, never Calico guesses;
`time_connect` is never used as a policy signal):

- **papra:** `papra-allow` (Envoy→1221) and `docling-allow` (papra→5001);
  fresh Envoy/Papra requests 200 after capture; papra→docling 200; wrong-SA
  meshed probe and unmeshed plaintext probe denied (ztunnel logs); egress
  verified with actual HTTP/read attempts (blocked/timeout) from the existing
  Papra/Docling pods — raw TCP connect is not a policy signal; VolSync mover
  `volsync-src-papra-wpj44` captured (`redirection=enabled`) and Succeeded,
  lastSync advanced 00:30:34Z→01:00:33Z; docling SA automount false; chart
  NetworkPolicy disabled with `networkPolicy.enabled: false` and replaced by
  the repo-managed egress-only NPs.
- **sleep-analyzer:** four new SAs (`sleep-web`, three stagers) automount
  false; `sleep-worker` SA/RoleBinding unchanged; `sleep-web-allow`
  (Envoy→8080); fresh Envoy request 200; all 5 pods captured; wrong-SA meshed
  and unmeshed plaintext probes reset/denied; `sleep-worker` RBAC patch
  verified; both NetworkPolicies deleted.
- **nats:** SAs `nats`/`nats-box` automount false; `nats-allow` (from-less
  4222, 6222 principal `nats`, 7777 `prom-kp`); pre-capture and post-capture
  OnDelete replacement rounds each replaced `nats-0/1/2` one at a time with
  gates (3 ready, streams R3 current, meta leader 1, PodMonitor 3/3);
  `nats-box` CLI pub/sub succeeded; `sleep-stager-ezscore` restarted and
  faststream clients reconnected (fresh connections); ztunnel allowed
  `nats→nats:6222` and clients/`nats-box`→4222; one transient `prometheus-1`
  deny during capture, then both replicas 3/3 up; 8222/6222 wrong-SA probes
  denied; cleanup left explicit RollingUpdate and no NetworkPolicy; alerts
  quiet.
- **rustfs:** SA `rustfs` automount false and separate `rustfs-metrics` SA/pod
  automount false; `rustfs-allow` (from-less 9000/9001 plus the `rustfs`
  principal on all ports) and `rustfs-metrics-allow` (`rustfs`→4318,
  `prom-kp`→8889); controlled eviction rounds before and after capture, one
  pod at a time, with gates 4 Ready / `offline_count` 0 / `online_count` 4 /
  replication queue 0 plus a 1MiB S3 PUT/GET/DELETE probe; new pods have no
  kube-api-access token; metrics pod restarted and target up on both
  `prom-kp` replicas; ztunnel allowed `rustfs→9000`, `rustfs→4318`,
  `prom-kp→8889`; replication object
  `phase3a-replication-1798255362.bin` written to `sleep-recordings/snapshots`,
  queue 0, verified on the `vmubthh01` target and cleaned; Sync-hook Jobs
  `rustfs-config-reconcile-62zxp` and
  `rustfs-vmubthh01-config-reconcile-9t7mm` plus manual CronJob Jobs completed
  with ztunnel `starting proxy`/access capture evidence (completed Job pods
  lose the redirection annotation, so ztunnel logs were used); manual Jobs
  deleted; NetworkPolicies deleted; default-SA probes denied at 4318/8889
  with ztunnel logs; 9000/9001 stay from-less per design rule 2.
- **projectcontour:** namespace label via `vendored/contour/kustomization.yaml`
  patch; `contour-allow` (Envoy→8001) plus the 3 existing APs; Envoy keeps
  `ambient.istio.io/bypass-inbound-capture: "true"`; pod ambient labels
  removed from the Envoy DaemonSet patch, `python-envoy-authz`, and
  `otel-collector` (the namespace label keeps them captured); sequential
  restart of both contour replicas (hbvvm→qsgv6→dhjkn→ck7pq) forced fresh
  xDS/connections with all 5 Envoy admin CDS=1, RDS=1, `update_failure=0`,
  `update_success` advancing; all HTTPProxies `currentStatus` valid; sample
  papra/sleep routes 200; certgen runs captured via ztunnel starting-proxy
  evidence on label/cleanup syncs; wrong-SA meshed and plaintext opt-out
  probes denied at 8001 with ztunnel logs.

### Accepted limitations

- Future pods in labeled namespaces default-deny until they get a policy or
  an explicit `istio.io/dataplane-mode: none` opt-out (fail-closed).
- NATS `4222` and RustFS `9000`/`9001` stay from-less LAN-open by design
  (design rule 2); application auth (NATS client certs, RustFS SigV4/console)
  remains the boundary.
- Link-local `169.254.7.127/32` reach to captured pods after NetworkPolicy
  retirement (node access control is the boundary; as in Phases 1–2).
- Brief partial-capture denials during namespace capture are absorbed by the
  `IstioPolicyDenials` 20-minute `for:`; persistent denials remain a blocker.
- Contour syncs re-run certgen and rotate xDS certificates; brief xDS churn
  accepted while 2 contour replicas/5 Envoy pods keep serving.
- RustFS StatefulSet rollouts are not PDB-bounded; replacement stays manual
  eviction with per-pod gates.
- Egress/upload tests use actual HTTP/read attempts; raw TCP connect is not a
  policy signal.
- Completed short-lived pods lose the `redirection` annotation; their capture
  is evidenced through ztunnel logs.

### Rollback order

Per the Phase 3A spec, in strict reverse order: (1) restore original
pre-Phase-3A NetworkPolicies alongside transitional HBONE/probe rules if they
were removed; (2) verify live policy shapes and continued HBONE
connectivity/probes; (3) revert the namespace label; (4) confirm pods are
uncaptured and verify fresh plaintext connectivity/probes; (5) remove
transitional rules only after recovery. Keep dedicated SAs and
`serviceAccountName` assignments (reverting an identity migration is a
separate controlled rollout). For `papra`, restore chart
`networkPolicy.enabled: true` first and confirm the chart NP restored before
adjusting the explicit egress NP. For `projectcontour` after pod-label
cleanup, restore the 8 pod ambient labels and verify capture first, then
revert the namespace label and verify fresh plaintext xDS. Never remove an
ALLOW policy while its workload is still captured — under
`istio-system/allow-nothing` that fails closed.

### Deferred handoff

1. Phase 3B: `hyperdx`, `argocd`, then `woodpecker`, `default`, `media` per
   the high-level design's Phase 3 order.
2. `monitoring` and `cnpg-system` namespace labels (including `barman-cloud`
   enrollment or opt-out).
3. WeKnora app/docreader ServiceAccount split (docreader identity).
4. Legacy LAN TLS/auth tightening for the from-less design-rule-2 ports.
5. Phase 4 outstanding checks (high-level design): interactive OIDC login,
   large transfer/long-lived websocket, Postgres failover and restore, new
   node taint registration, and the Decision 8 final-audit wording.
