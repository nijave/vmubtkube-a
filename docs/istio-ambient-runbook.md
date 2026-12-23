# Istio ambient mesh runbook — Vikunja stack (Istio 1.32.2, cluster vmubtkube-a)

Durable runbook and audit record for the ambient rollout on `vmubtkube-a`
(spec: `docs/superpowers/specs/2026-12-20-istio-ambient-design.md`; plan:
`docs/superpowers/plans/2026-12-20-istio-ambient.md`). The stack audit in
section 3 ran read-only on 2026-12-21, after PR #1807 (Vikunja
AuthorizationPolicy) merged and the ArgoCD root app `vmubtkube-a` was
Synced/Healthy. No manifest changes came out of the audit.

This runbook originally documented the Vikunja stack; it now also covers the
later ambient enrollments: the CNPG default cluster (section 7), Immich,
WeKnora, and the completed Thanos stack (section 8). The inventory and policy
lists in sections 1–2 and the Phase 0 operational notes in section 6 were
refreshed by the 2026-12-22T20:26–20:38Z Phase 0 audit; section 3 keeps the
original 2026-12-21 Vikunja-stack audit rows, adds the CNPG and Thanos rows,
and points to sections 7–8 for detail.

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
     today Prometheus scrapes and the CNPG operator status API). The
     NetworkPolicy source selector is the only thing narrowing that port to
     the real caller, so keep the NetworkPolicy until the caller is enrolled
     and the `ipBlock` is replaced by a principal. While such a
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
     reachable under the mesh-wide default deny.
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

Phase 0 enrollment is pod-level (`istio.io/dataplane-mode: ambient` on the
pod template). **No namespace is labeled yet** (`projectcontour` and
`default` namespace labels stay off; later design phases perform namespace
switches under rule 6), and there are **no waypoints and no Gateway API
CRDs** — L4 ztunnel policy only.

Live state at the 2026-12-22T20:26–20:38Z Phase 0 audit (35 ambient-labeled
pods = 34 Running plus the completed Vikunja bootstrap hook pod; no
namespaces labeled). Every Running ambient pod carries
`ambient.istio.io/redirection=enabled` and no pod carries
`cni.projectcalico.org/allowedSourcePrefixes`. The 35-pod count was the
plan-time HPA-minimum observation — query (2–5), router (2–10) and store
(2–5) HPAs can raise it, so re-audit the live inventory and verify the full
UID set rather than treating 35 as fixed:

- `projectcontour`: 5 Envoy DaemonSet pods (SA `envoy`), 2
  `python-envoy-authz` pods (SA `python-envoy-authz`).
- `default`: Vikunja `vikunja-7494b945bf-k7n6m` (SA `vikunja`); the completed
  `vikunja-bootstrap-user` hook Job pod (SA `vikunja`, ambient, component
  `app.kubernetes.io/component: vikunja-bootstrap`); CNPG `default-1`
  (primary, `192.168.232.172`) and `default-2` (replica, `192.168.231.198`),
  both SA `cnpg-default`, automount false (section 7).
- `immich`: 5 pods (`immich-1`, `immich-2` SA `immich`;
  `immich-machine-learning`, `immich-server`, `immich-valkey`).
- `weknora`: 4 pods (`valkey` SA `valkey`; `weknora-app`, `weknora-docreader`
  SA `weknora`; `weknora-frontend` SA `weknora-frontend`).
- `thanos`: 15 pods — query 2, receive-router 2, store 2, compact 1,
  receive-controller 1, receive-ingestor-default 5, and one memcached pod
  for each of `caching-bucket-memcached` and `index-cache-memcached`. All
  eight Thanos workload kinds are enrolled (section 8).

Original Vikunja-stack audit table (2026-12-21; 8 ambient pods total at that
time, no namespaces labeled):

| Workload | Namespace / workload | Pods | ServiceAccount (SPIFFE identity) | Notes |
|---|---|---|---|---|
| Envoy DaemonSet | `projectcontour/envoy` | 5 (DaemonSet 5/5) | `envoy` → `cluster.local/ns/projectcontour/sa/envoy` | Also carries the Alpha annotation `ambient.istio.io/bypass-inbound-capture: "true"` on the pod template |
| `python-envoy-authz` Deployment | `projectcontour/python-envoy-authz` | 2 (Deployment 2/2) | `python-envoy-authz` → `cluster.local/ns/projectcontour/sa/python-envoy-authz` | `automountServiceAccountToken: false` |
| Vikunja Deployment | `default/vikunja` | 1 (`vikunja-7494b945bf-k7n6m` at audit time) | `vikunja` → `cluster.local/ns/default/sa/vikunja` | Chart `vikunja.podLabels`; `automountServiceAccountToken: false` |

All three workloads run with `automountServiceAccountToken: false` (Envoy's
SA already had automount off before enrollment). Not enrolled:

- Contour controller, OTel collectors, the CNPG operator (`cnpg-system`) and
  barman-cloud plugin deployment, every pod in `monitoring` (Prometheus,
  Grafana, otel-agent-trace-connector), and every other pod in the cluster.

Two things changed since the original audit: the `vikunja-bootstrap-user`
hook Job now runs as SA `vikunja`, ambient, with the
`app.kubernetes.io/component: vikunja-bootstrap` label and automount false
(section 7), and the CNPG Postgres pods (`default-1`, `default-2`) are
enrolled with their own identity (section 7).

Every enrolled workload also carries the standard app labels the
AuthorizationPolicies select on: Vikunja has `app.kubernetes.io/name=vikunja` +
`app.kubernetes.io/instance=vikunja`; authz has `app=python-envoy-authz`;
Envoy has `app=envoy`.

## 2. Policies and rollout order

### AuthorizationPolicies (21 live at the 2026-12-22 Phase 0 audit; all `ZtunnelAccepted=True`)

The two policies below were the entire set at the original 2026-12-21
Vikunja-stack audit. The live cluster now has 21 AuthorizationPolicies, all
`ZtunnelAccepted=True` and all active on their enrolled selectors (none are
pre-staged or inert), grouped by namespace:

- `default`: `cnpg-default-allow` (CNPG, section 7), `vikunja-allow`
- `immich`: `immich-machine-learning-allow`, `immich-postgres-allow`,
  `immich-server-allow`, `immich-valkey-allow`
- `istio-system`: `allow-nothing` (mesh-wide default deny)
- `projectcontour`: `envoy-allow-all` (boundary), `python-envoy-authz-allow`
- `thanos`: `thanos-caching-bucket-memcached-allow`, `thanos-compact-allow`,
  `thanos-index-cache-memcached-allow`, `thanos-query-allow`,
  `thanos-receive-controller-allow`, `thanos-receive-ingestor-default-allow`,
  `thanos-receive-router-allow`, `thanos-store-allow`. All eight are active
  on enrolled pods (enrolled across PRs #1842–#1864); exact rules and the
  seven transitional Thanos NetworkPolicies: section 8.
- `weknora`: `valkey-allow`, `weknora-app-allow`, `weknora-docreader-allow`,
  `weknora-frontend-allow-all`

| Policy | Namespace | Selector | Action | Rules |
|---|---|---|---|---|
| `AuthorizationPolicy/vikunja-allow` | `default` | `app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja` | `ALLOW` | Port `3456` only: principals `cluster.local/ns/projectcontour/sa/envoy` and `cluster.local/ns/projectcontour/sa/python-envoy-authz` |
| `AuthorizationPolicy/python-envoy-authz-allow` | `projectcontour` | `app: python-envoy-authz` | `ALLOW` | Port `5000`: principal `cluster.local/ns/projectcontour/sa/envoy`; port `5001`: principal `cluster.local/ns/default/sa/vikunja` |

Files: `istio-authorizationpolicy-vikunja.yaml` (PR 6) and
`istio-authorizationpolicy-python-envoy-authz.yaml` (PR 4, inert until PR 5
enrolled authz).

### NetworkPolicy allowances (ambient-specific)

Vikunja and `python-envoy-authz` no longer have a NetworkPolicy: all their
callers are ambient-meshed, Calico sees only the outer HBONE port `15008` for
that traffic, and the AuthorizationPolicies in the table above are the only
ingress policy for both workloads. Egress stays unrestricted for both.

For currently enrolled workloads, the remaining live NetworkPolicies are the
CNPG transitional policy (`default/cnpg-default`: outer-`15008`-only meshed
rules plus the unmeshed operator `8000`, Prometheus `9187`, and link-local
`8000` rules — section 7) and the other transitional/boundary/unmeshed-workload
policies: `immich-postgres`, `immich-server`, `weknora-frontend`,
`weknora-postgres`, and the seven transitional Thanos policies. Vikunja and
`python-envoy-authz` have none. The seven Thanos policies are
ambient-scoped transitional policies (rule 4b) that select only
ambient-labeled pods and remain only to narrow the unmeshed Prometheus
metrics caller; `thanos-query` has no NetworkPolicy (section 8). NetworkPolicies for currently unmeshed
workloads (live: five in `argocd` from the `argo-cd` Helm chart 10.20.12,
`monitoring/otel-agent-trace-connector`, nats, papra, rustfs,
sleep-analyzer, woodpecker) are unchanged.

`169.254.7.127/32` is Istio's link-local SNAT address for host-network/kubelet
probe traffic, which bypasses ztunnel identity enforcement. A workload that
still has a NetworkPolicy must allow that address before enrollment or its
HTTP probes fail; a workload with no NetworkPolicy needs no allowance.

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
`vendored/vikunja` chart):

| # | Source | Destination | Port | Meshed? | Enforcement / observation |
|---|---|---|---|---|---|
| 1 | Envoy (`projectcontour/sa/envoy`) | Vikunja (`default/sa/vikunja`) | `3456` | HBONE | Allowed by `vikunja-allow`; ztunnel log shows `dst.hbone_addr ...:3456`. Client-cert end-to-end: `/api/v1/info` 200, `/api/v1/projects` 200 (2 projects, DB-backed), `/api/v1/user` 200 (`username: nick`, `id=1`); certless request is 403 with `x-envoy-response-flags: UAEX` (expected ext_authz denial) |
| 2 | `python-envoy-authz` (`projectcontour/sa/python-envoy-authz`) | Vikunja (`default/sa/vikunja`) | `3456` | HBONE | Allowed by `vikunja-allow`; Job probe returned Vikunja info JSON |
| 3 | Vikunja (`default/sa/vikunja`) | `python-envoy-authz` (`projectcontour/sa/python-envoy-authz`) | `5001` | HBONE | Allowed by `python-envoy-authz-allow`; OIDC broker traffic (Job probe 200; the real Vikunja process also opens broker connections to it) |
| 4 | Envoy (`projectcontour/sa/envoy`) | `python-envoy-authz` (`projectcontour/sa/python-envoy-authz`) | `5000` | HBONE | Allowed by `python-envoy-authz-allow`; ext_authz path (Job `grpc_health_probe` SERVING; real Envoy traffic works) |
| 5 | Kubelet probes | Vikunja / authz | HTTP probe ports | Unmeshed (link-local) | SNATed to `169.254.7.127/32`, exempt from ambient identity enforcement; admitted by the NetworkPolicy link-local rules |
| 6 | `python-envoy-authz` | `projectcontour/otel-collector-6c8b47d96d-wfzlg` | `4317` | Unmeshed passthrough | OTLP export; no source/destination SPIFFE identities, plaintext outbound, **no policy needed** |
| 7 | Vikunja (`default/sa/vikunja`) | CNPG `default-rw.default.svc.cluster.local:5432` (`default-1` pod) | `5432` | HBONE | **Updated 2026-12-22: CNPG is now enrolled.** `verify-full` TLS to Postgres inside HBONE, allowed by the `cnpg-default-allow` principal `default/sa/vikunja`. (Historical 2026-12-21 row: unmeshed plaintext passthrough, no Istio policy — see the original audit below.) |
| 8 | Envoy | Contour xDS / OTel collector / unmeshed backends & external endpoints (e.g. selfoss, sleep-web, renovate-release-api, external IPs) | `8001` / `4317` / app ports | Unmeshed passthrough | Destinations not enrolled, no policy; source IP preserved for non-mesh destinations |
| 9 | Vikunja bootstrap Job (`default/sa/vikunja`, ambient, component `vikunja-bootstrap`) | CNPG `default-rw:5432` | `5432` | HBONE | Allowed by `cnpg-default-allow` principal `default/sa/vikunja`; hook Job runs each ArgoCD sync (section 7) |
| 10 | CNPG self (`default/sa/cnpg-default`) | peer CNPG pods | `5432`, `8000` | HBONE | Streaming replication (`5432`) and instance-manager peer isolation checks (`8000`); allowed by `cnpg-default-allow` principal `default/sa/cnpg-default` (section 7) |
| 11 | CNPG operator (`cnpg-system`, unmeshed) | CNPG pods | `8000` | Unmeshed (plaintext) | Status/health API; narrowed by the NetworkPolicy `cnpg-system` selector and allowed by the `cnpg-default-allow` `192.168.224.0/20` `ipBlock` rule (section 7) |
| 12 | Prometheus (`monitoring`, unmeshed) | CNPG pods | `9187` | Unmeshed (plaintext) | Metrics scrape; narrowed by the NetworkPolicy `monitoring` selector and allowed by the `ipBlock` rule (section 7) |
| 13 | Kubelet probes (link-local) | CNPG pods | `8000` | Unmeshed (link-local) | SNAT'd to `169.254.7.127/32`; NetworkPolicy link-local rule only (section 7) |
| 14 | CNPG Barman plugin sidecar | S3 (`vmubthh01.s.nickv.me`) | `443` | Unmeshed (egress) | Outbound HTTPS; no egress policy (section 7) |
| 15 | `thanos-query` (`thanos/sa/thanos-query`) | `thanos-store-0`/`-1` and `thanos-receive-ingestor-default-0…4` | `10901` | HBONE | Allowed by `thanos-store-allow` and `thanos-receive-ingestor-default-allow` principals; 7 outbound `10901` connections per query pod (2 stores + 5 ingestors); ztunnel allowed log `dst.hbone_addr=…:10901` |
| 16 | `thanos-receive-router` (`thanos/sa/thanos-receive-router`) | ingestors `0…4` | `10901` | HBONE | Allowed by the ingestor principal; all 5 ingestors per router pod; each ingestor has 4 inbound `10901` connections (2 query + 2 router pods) |
| 17 | `thanos-store` (`thanos/sa/thanos-store`) | both memcached caches | `11211` | HBONE | Allowed by the `thanos-store` principal on both cache policies; positive Job-owned probe returned `VERSION 1.6.46`; ztunnel allowed logs `…/sa/thanos-store` → `…/sa/(caching-bucket-memcached|index-cache-memcached)`, `dst.hbone_addr=…:11211` |
| 18 | Grafana (`prom-grafana-0`, unmeshed) and LAN clients | `thanos-query` ClusterIP | `9090` | Plaintext | `thanos-query-allow` PodCIDR `192.168.224.0/20` `ipBlock`; query has no NetworkPolicy; no query/router inbound `10901` observed |
| 19 | Prometheus (`monitoring`, unmeshed `prom-kp-prometheus`) | all 7 NetworkPolicy-covered Thanos workloads | `10902`, `8080`, `9150` | Plaintext | Narrowed by the `monitoring` selector NetworkPolicy and allowed by the AuthorizationPolicy `ipBlock`; 13/13 Thanos `up` targets == 1 and both memcached targets `up == 1`; remote-write failed counters all 0 |
| 20 | Remote-write clients: `prom-kp-prometheus` (tenant `vmubtkube-a`), `prometheus-ext` (`ext`), `otel-agent-trace-connector`, external `docker01` Prometheus (retired 2026-12-23; SNATed inside `192.168.224.0/20`, observed `192.168.231.192`) | `thanos-receive-router` | `19291` | Plaintext | Allowed by `thanos-receive-router-allow` PodCIDR `ipBlock` and router NetworkPolicy `19291` rule; all three tenants fresh and non-empty |
| 21 | Kubelet probes (link-local `169.254.7.127/32`) | memcached (`11211` TCP + `9150` HTTP); router/ingestor/store/compact (`10902`); query (`9090`) | `11211`, `9150`, `10902`, `9090` | Unmeshed (link-local) | NetworkPolicy link-local rules only; memcached TCP/HTTP probes and HTTP `10902`/`9090` probes pass (query has no NetworkPolicy; controller has no probes so its `8080` link-local rule is precautionary) |
| 22 | `kubectl port-forward` | `thanos-receive-ingestor-default-0` | `19291` | Kubelet/CRI bypass | Diagnostic `curl /api/v1/status/tsdb` returned HTTP 200 (2,178 bytes) despite no ingress allow rule; never add a permanent `19291` allow |
| 23 | `thanos-store`/`thanos-compact`/ingestors; query/router/store/ingestors/compact; `thanos-receive-controller` | S3 `172.16.1.118:9001`; OTel collector `4317`; Kubernetes API | `9001`, `4317`, `443` | Unmeshed (egress) | Outbound; no egress policy (controller token retained for API watches/writes to `ConfigMap/thanos-receive-generated`) |
| 24 | — | no ingestor↔ingestor peer traffic; no query/router inbound gRPC `10901`; no production ingestor `19291` ingress | — | — | None observed at audit; no additional AuthorizationPolicy or `19291` allow rule needed |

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

The Thanos stack was enrolled later in five rollout PRs (#1837 pre-staged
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

## 4. Validation commands

Inventory/state checks:

```bash
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
# Expected: the current ambient-labeled pods from section 1 (35 at plan-time
# HPA minimums at the 2026-12-22 Phase 0 audit: 34 Running + the completed
# Vikunja bootstrap hook, 15 of them the Thanos stack — section 8);
# query/router/store HPAs may add replicas, so verify the live UID set rather
# than treating 35 as fixed; no namespaces labeled.
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.namespace,.metadata.name,.status.phase,(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort
# Expected: 34 Running rows all "enabled" + the completed bootstrap hook
# "missing"; no cni.projectcalico.org/allowedSourcePrefixes on any ambient pod.
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | .metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // empty' | wc -l
# Expected: 0.
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.action, ([.status.conditions[]? | .type+"="+.status] | join(","))] | @tsv'
# Expected: the 21 AuthorizationPolicies listed in section 2, all
# ZtunnelAccepted=True and all active on enrolled selectors (default:
# cnpg-default-allow, vikunja-allow; immich: 4; istio-system: allow-nothing;
# projectcontour: 2; thanos: 8; weknora: 4).
kubectl -n default get networkpolicy vikunja
kubectl -n projectcontour get networkpolicy python-envoy-authz
# Expected: NotFound for both — neither workload has a NetworkPolicy; the
# AuthorizationPolicy is the only ingress policy for each. (CNPG does have the
# transitional NetworkPolicy/cnpg-default — see section 7.)
```

Capture alert / KSM intent-source checks (Phase 0 alert live after PR #1871
merged and ArgoCD `kube-prometheus` Synced/Healthy; run against both
Prometheus replicas):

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
# Expected: 35 (the live ambient-labeled pod count; HPA replicas update it).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"}))' \
  | jq -r '.data.result[0].value[1] // "missing"'
# Expected: 34 (every Running ambient pod; completed bootstrap pod lacks it).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace) (kube_namespace_labels))' \
  | jq -r '.data.result[0].value[1] // "missing"'
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=count(count by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode=~".+"}))' \
  | jq -r '.data.result[0].value[1] // "0"'
# Expected: 27 namespaces (deduplicated; raw count(kube_namespace_labels) is
# 54 because KSM has two replicas); ambient-labeled namespace count 0.
# Full UID-set check (diff -u must be empty); compare each replica's TSV with
# the live TSV:
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"} == 1)' \
  | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-labels-$POD.tsv"
diff -u /tmp/live-ambient-pods.tsv "/tmp/ksm-labels-$POD.tsv"
# Expected: empty diff (35 rows, equal to live ambient-labeled pod UIDs).
curl -fsSG "http://127.0.0.1:$PORT/api/v1/query" \
  --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"} == 1)' \
  | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-annotations-$POD.tsv"
diff -u /tmp/live-running-ambient-pods.tsv "/tmp/ksm-annotations-$POD.tsv"
# Expected: empty diff (34 rows, equal to live Running ambient pod UIDs).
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
  still exists** (transitional rule 4b in the pattern above). There, keep
  `15008` on the source-specific rules — never a from-less/open `15008` rule
  — and allow `169.254.7.127/32` for kubelet probes. A meshed workload with
  no NetworkPolicy needs neither.
- **Negative probes must record the denial layer** (ztunnel policy log vs any
  Calico evidence) rather than assuming which layer saw the HBONE flow.
- **CNPG default cluster** is enrolled (section 7): its transitional
  NetworkPolicy follows rule 4b — outer `15008`-only rules for the meshed
  peers, inner ports only for the unmeshed operator/Prometheus/link-local
  selectors, no inner-port + `15008` pairing — and
  `workloadSourceSpoofing` remains unset/Disabled with no
  `allowedSourcePrefixes` annotation on any pod.
- **Thanos stack** is enrolled (section 8): its eight ALLOW policies are the
  only access policy on the meshed workloads and the seven transitional
  NetworkPolicies select only ambient-labeled pods. `thanos-query` has **no
  NetworkPolicy** (its PodCIDR-wide `9090` boundary cannot be narrowed by a
  source selector), so a manifest change that drops its ambient label is
  total fail-open (`9090` + `10901` plaintext open). The PodCIDR
  `192.168.224.0/20` ipBlocks admit LAN clients only partly: see
  "PodCIDR/SNAT" in section 8.
  Ingestor `19291` has no ingress allow rule — the live `kubectl
  port-forward` diagnostic works via the kubelet/CRI bypass; never add a
  permanent `19291` rule. No egress restrictions;
  `workloadSourceSpoofing` stays Disabled. Legacy query ClusterIP and
  plaintext remote-write exposure and follow-ups: section 8.
- **`IstioPodNotCaptured` capture alert** (`istio-alerts.yaml`, Phase 0):
  intent comes only from a pod or namespace label
  `istio.io/dataplane-mode: ambient` (pod label
  `istio.io/dataplane-mode: none` opts out; never inferred from policies).
  The capture signal is `ambient.istio.io/redirection=enabled` written by
  istio-cni; `hostNetwork` and completed pods are ignored. The
  kube-state-metrics label/annotation allowlists supply `kube_pod_labels`,
  `kube_namespace_labels`, and `kube_pod_annotations`, are reduced across KSM
  replicas, and are dropped from remote write (queryable only on local
  Prometheus `prometheus_vmubtkube-a`, not through Thanos).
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
  unmeshed workloads, transitional `ipBlock` callers, and
  `bypass-inbound-capture` boundary workloads. For meshed HBONE traffic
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
  `IstioZtunnelDaemonSetNotReady` (fewer Ready ztunnel pods than desired —
  warning after 2m) and `IstioZtunnelDown` (no
  `istio_build{component="ztunnel"}` metrics at all — critical after 1m) in
  `istio-alerts.yaml`; Envoy's inbound bypass means either alert can fire
  while Envoy itself stays Ready.
- **ztunnel resource limits remain low**: requests `50m`/`128Mi`, limits
  `500m`/`512Mi`; watch for saturation during large transfers and adjust in a
  follow-up if needed (do not remove the DaemonSets; ambient requires CNI +
  ztunnel on every node hosting enrolled pods).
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
target shape below and removed the rollout-only restart annotation. One
policy layer per the pattern above: the AuthorizationPolicy is the only
access policy on the meshed CNPG pods; the transitional NetworkPolicy exists
only to narrow the unmeshed callers.

### Enrolled workloads and identities

- `default-1` (primary at audit time, `192.168.232.172`) and `default-2`
  (replica, `192.168.231.198`), SA `cnpg-default` →
  `cluster.local/ns/default/sa/cnpg-default`, ambient, automount false.
- `default/vikunja-bootstrap-user` hook Job pod (completed): SA `vikunja`,
  ambient, labeled `app.kubernetes.io/component: vikunja-bootstrap`,
  automount false; reaches Postgres over HBONE as `default/sa/vikunja`.
- Phase 0 enrollment is pod-level: `spec.inheritedMetadata.labels:
  istio.io/dataplane-mode: ambient` on the Cluster; no namespace label yet
  (rule 6: later design phases perform namespace switches).
- Unmeshed: CNPG operator (`cnpg-system/cnpg-controller-manager`),
  barman-cloud plugin deployment (`cnpg-system`), Prometheus (`monitoring`).

### Policies

`AuthorizationPolicy/default/cnpg-default-allow`
(`istio-authorizationpolicy-cnpg-default.yaml`) selects
`cnpg.io/cluster: default`, action `ALLOW`, `ZtunnelAccepted=True`, with
exactly three rules:

| Source | Destination ports |
|---|---|
| principal `cluster.local/ns/default/sa/vikunja` | `5432` |
| principal `cluster.local/ns/default/sa/cnpg-default` | `5432`, `8000` |
| `source.ipBlocks: 192.168.224.0/20` | `8000`, `9187` |

The `ipBlock` rule is the documented exception for the unmeshed CNPG
operator (status `8000`) and Prometheus (scrape `9187`): ztunnel cannot
authenticate plaintext, so only the source address matches. Both ports are
read-only, and the source-specific NetworkPolicy below narrows which pods
may reach them. Port `5432` is principal-only with no `ipBlock` rule, so a
plaintext DB client is rejected even with matching pod labels.

`NetworkPolicy/cnpg-default` (`cluster.default.yaml`), target shape after
PR 4 — transitional per pattern rule 4b, ingress only, no egress, no
from-less rule:

| From | Ports |
|---|---|
| same-namespace pods labeled `app.kubernetes.io/name: vikunja` + `app.kubernetes.io/instance: vikunja`, or `app.kubernetes.io/component: vikunja-bootstrap` | TCP `15008` only |
| same-namespace pods labeled `cnpg.io/cluster: default` (CNPG self) | TCP `15008` only |
| `monitoring` namespace + `app.kubernetes.io/name: prometheus` | TCP `9187` |
| `cnpg-system` namespace + `app.kubernetes.io/name: cloudnative-pg` | TCP `8000` |
| `ipBlock 169.254.7.127/32` (kubelet probe SNAT) | TCP `8000` |

How this follows the pattern: the meshed CNPG pods have no rule pairing an
inner port with `15008` — inner `5432`/`8000` for meshed callers are
enforced solely by the AuthorizationPolicy principals — and the
NetworkPolicy exists only to admit outer `15008` from the source-specific
meshed peers and to narrow the unmeshed operator/Prometheus plaintext ports
plus the link-local probe allowance. Calico sees only the outer `15008` for
HBONE and cannot enforce the inner port or the identity: the denying layer
for meshed traffic is the destination ztunnel policy log
(`allow policies exist, but none allowed`). `workloadSourceSpoofing`
remains Disabled with no `allowedSourcePrefixes` annotation on any pod; if
RPF drops are observed, add `FelixConfiguration/default`
`workloadSourceSpoofing: Any` and the narrow `192.168.224.0/20` annotation
together, plus an admission-restriction follow-up. Existing policies are
unchanged, including the mesh-wide `istio-system/allow-nothing` default deny
and the boundary `projectcontour/envoy-allow-all`.

### Observed traffic matrix (2026-12-22T01:45Z)

| Source | Destination | Port | Meshed? | Enforcement / observation |
|---|---|---|---|---|
| Vikunja (`default/sa/vikunja`) | CNPG primary | `5432` | HBONE | `cnpg-default-allow` principal; four idle connections observed in `pg_stat_activity` |
| Vikunja bootstrap Job (`default/sa/vikunja`) | CNPG | `5432` | HBONE | Same principal; hook succeeded |
| CNPG self (`default/sa/cnpg-default`) | peer CNPG pods | `5432`, `8000` | HBONE | `default-2` streaming replication from `default-1`; peer isolation checks on `8000` |
| CNPG operator (`cnpg-system`, unmeshed) | CNPG pods | `8000` | Plaintext | NetworkPolicy selector + `ipBlock` rule; no operator connection to `5432` observed |
| Prometheus (`monitoring`, unmeshed) | CNPG pods | `9187` | Plaintext | NetworkPolicy selector + `ipBlock` rule; `up == 1` for both PodMonitor targets |
| Kubelet probes (link-local) | CNPG pods | `8000` | Unmeshed | NetworkPolicy `169.254.7.127/32` rule only |
| Barman plugin sidecar | S3 (`vmubthh01.s.nickv.me`) | `443` | Unmeshed (egress) | Outbound HTTPS; no egress policy |

Audit conclusion: only the expected callers were observed — `pg_stat_activity`
showed only `default-2` streaming replication and the four idle `vikunja`
connections from `192.168.232.161`, with no unexpected DB clients and no
operator connection to `5432`; no additional AuthorizationPolicy is needed.

### Audit evidence (2026-12-22T01:45Z)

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

Negative probes (must be denied; run both modes): a temporary Job pod with
Vikunja labels and the `default` ServiceAccount —

- **ambient HBONE with Vikunja labels + `default` SA**: expect the
  destination ztunnel to log `allow policies exist, but none allowed` with
  source identity `spiffe://cluster.local/ns/default/sa/default`;
- **non-ambient plaintext with Vikunja labels + `default` SA**: the
  narrowed NetworkPolicy no longer admits plaintext `5432` from this source,
  so expect the Postgres SSLRequest to get `reply_bytes=0` (or timeout) at
  the Calico layer; observe the actual denial layer rather than assuming a
  ztunnel log (plaintext carries no source identity).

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

Order: PR 3 → partially PR 1; PR 2 is permanent.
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
- **No egress restriction**: the CNPG NetworkPolicy is ingress-only; Barman
  WAL archive/backup S3 traffic is unmeshed outbound HTTPS with no policy.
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
  Postgres PodMonitor today, and the PodCIDR `ipBlock` is shared. Keep both
  layers consistent; do not add a from-less `8000`/`9187` rule.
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
`docs/superpowers/plans/2026-12-21-istio-thanos.md`). The Thanos audit PR 6 is
this docs-only Phase 0 runbook PR (its initial audit landed as PR #1866 and
is reconciled here), which changes no functional manifests. Audited read-only on
2026-12-22T19:39–19:41Z and re-audited for Phase 0 on
2026-12-22T20:26–20:38Z after PR #1864 merged (alert/KSM checks were re-run
after PR #1871 merged). One policy layer per the
pattern above: the eight ALLOW AuthorizationPolicies are the only access
policy on the meshed Thanos workloads (required by the mesh-wide
`istio-system/allow-nothing` default deny); the seven transitional
NetworkPolicies remain only to narrow the unmeshed Prometheus metrics
`ipBlock` caller, and `thanos-query` has none. No policy changes were made
in the audit PR.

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

Namespace `thanos` is not labeled in Phase 0: all eight workload kinds are
enrolled pod-level and later design phases perform namespace switches under
rule 6.
Not enrolled: every pod in `monitoring` (`prom-kp-prometheus`,
`prometheus-ext`, `prom-grafana`, `otel-agent-trace-connector`), the
external docker01 Prometheus, and the rest of the cluster.

### Policies

`AuthorizationPolicy` ALLOW policies (`thanos/istio-authorizationpolicies.yaml`),
all `ZtunnelAccepted=True`:

| Policy | Selector | ALLOW rules |
|---|---|---|
| `thanos-query-allow` | `app.kubernetes.io/component: query-layer`, `app.kubernetes.io/instance: thanos-query`, `app.kubernetes.io/name: thanos-query` | PodCIDR `192.168.224.0/20` → `9090` |
| `thanos-receive-router-allow` | `app.kubernetes.io/component: thanos-receive-router`, `app.kubernetes.io/instance: thanos-receive`, `app.kubernetes.io/name: thanos-receive` | PodCIDR `192.168.224.0/20` → `19291`, `10902` |
| `thanos-store-allow` | `app.kubernetes.io/component: object-store-gateway`, `app.kubernetes.io/instance: thanos-store`, `app.kubernetes.io/name: thanos-store` | principal `cluster.local/ns/thanos/sa/thanos-query` → `10901`; PodCIDR `192.168.224.0/20` → `10902` |
| `thanos-compact-allow` | `app.kubernetes.io/component: database-compactor`, `app.kubernetes.io/instance: thanos-compact`, `app.kubernetes.io/name: thanos-compact` | PodCIDR `192.168.224.0/20` → `10902` |
| `thanos-receive-controller-allow` | `app.kubernetes.io/name: thanos-receive-controller` | PodCIDR `192.168.224.0/20` → `8080` |
| `thanos-receive-ingestor-default-allow` | `app.kubernetes.io/component: database-write-hashring`, `app.kubernetes.io/instance: thanos-receive-ingestor-default`, `app.kubernetes.io/name: thanos-receive` | principals `cluster.local/ns/thanos/sa/thanos-query` and `cluster.local/ns/thanos/sa/thanos-receive-router` → `10901`; PodCIDR `192.168.224.0/20` → `10902` |
| `thanos-caching-bucket-memcached-allow` | `app.kubernetes.io/instance: caching-bucket`, `app.kubernetes.io/name: memcached` | principal `cluster.local/ns/thanos/sa/thanos-store` → `11211`; PodCIDR `192.168.224.0/20` → `9150` |
| `thanos-index-cache-memcached-allow` | `app.kubernetes.io/instance: index-cache`, `app.kubernetes.io/name: memcached` | principal `cluster.local/ns/thanos/sa/thanos-store` → `11211`; PodCIDR `192.168.224.0/20` → `9150` |

The port split is deliberate: `ipBlock` rules cover only the plaintext
boundary/metrics ports `{9090, 19291, 10902, 8080, 9150}` and principal
rules only the internal app ports `{10901, 11211}`; there is no `ipBlock`
on `10901` or `11211`.

Transitional NetworkPolicies (`thanos/networkpolicies.yaml`) — all
`policyTypes: [Ingress]`, every `podSelector` includes
`istio.io/dataplane-mode: ambient`, no from-less rules:

| Policy | From | Ports |
|---|---|---|
| `thanos-receive-router` | PodCIDR `192.168.224.0/20` / `monitoring` + `app.kubernetes.io/name: prometheus` / `ipBlock 169.254.7.127/32` | `19291` / `10902` / `10902` |
| `thanos-store` | query pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `10902` / `10902` |
| `thanos-compact` | monitoring Prometheus / link-local | `10902` / `10902` |
| `thanos-receive-controller` | monitoring Prometheus / link-local | `8080` / `8080` |
| `thanos-receive-ingestor-default` | query pods / router pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `15008` / `10902` / `10902` |
| `thanos-caching-bucket-memcached` | store pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `9150` / `11211` + `9150` |
| `thanos-index-cache-memcached` | store pods (HBONE outer) / monitoring Prometheus / link-local | `15008` / `9150` / `11211` + `9150` |

How this follows the pattern (rule 4b transitional):

- The only unmeshed caller the NetworkPolicies narrow is the Prometheus
  metrics scrape (`monitoring` namespace + `app.kubernetes.io/name:
  prometheus`) on `10902`/`8080`/`9150`, paired with the AuthorizationPolicy
  PodCIDR `ipBlock` on the same ports. The router NetworkPolicy remains for
  that `10902` narrowing, so while it exists it also allows the PodCIDR
  `19291` remote-write path; that rule is not narrowed further (the
  PodCIDR-wide boundary is the same one in `thanos-receive-router-allow`).
  Outer `15008` appears only in the five ingress rules from the intended
  meshed peers; `169.254.7.127/32` covers kubelet probes (the controller has
  no probes, so its link-local `8080` rule is precautionary); there are no
  inner `10901`/`11211` peer rules — those ports are enforced by the
  AuthorizationPolicy principals alone, and `11211` appears in NetworkPolicy
  only on the link-local probe rules.
- `thanos-query` has **no NetworkPolicy** (one-policy-layer rule): its
  PodCIDR-wide `9090` boundary rule cannot be narrowed by a source selector,
  so a NetworkPolicy would violate the pattern without adding enforcement.
  The same reason means losing its ambient label is total fail-open (`9090`
  and `10901` open plaintext), like any enrolled workload losing its label.
- Calico/NetworkPolicy sees only the outer `15008` for HBONE traffic and
  cannot enforce the inner port or the identity; the denying layer for
  meshed traffic is the destination ztunnel policy log (`allow policies
  exist, but none allowed`) — record the denying layer on every negative
  probe.
- The PodCIDR `192.168.224.0/20` ipBlocks cannot distinguish LAN clients from
  in-cluster plaintext callers, because LAN traffic is usually SNATed to a
  node Calico IPIP tunnel address inside the PodCIDR (observed
  `192.168.231.192`). They also do not admit every LAN request: see
  "PodCIDR/SNAT" below.
- `workloadSourceSpoofing` stays Disabled (`FelixConfiguration/default`
  field unset) with no `cni.projectcalico.org/allowedSourcePrefixes`
  annotation on any pod; if RPF drops are observed, add the Felix gate and
  the narrow `192.168.224.0/20` annotation together, plus an
  admission-restriction follow-up.

### Observed traffic matrix (2026-12-22T19:39–19:41Z)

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

Audit conclusion: freshness/read correctness held at audit — per-tenant
series counts `vmubtkube-a` 184, `ext` 16, `docker01` 3; a historical query
24h back returned success with 203 series; all 13 Thanos `up` targets == 1
and both memcached targets `up == 1`. Memcached metrics at 19:40:41Z:
`memcached_current_connections` 99 (caching-bucket) / 43 (index-cache),
`memcached_current_items` 441 / 428, `memcached_commands_total` rate
~13.2/s, store cache requests and hits ~1.66/s each, and all
`thanos_memcached_operation_failures_total` counters 0. Only the expected
callers were observed; no additional AuthorizationPolicy is needed.

### Audit evidence (2026-12-22T19:39–19:41Z)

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

### Phase 0 re-audit evidence (2026-12-22T20:26–20:38Z)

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

# Policy status and shape
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | select(.metadata.namespace=="thanos") | [.metadata.name, ([.status.conditions[]? | select(.type=="ZtunnelAccepted") | .status] | join(","))] | @tsv'
# Expected: 8 rows, all True.
yq ea 'select(.kind=="NetworkPolicy") | [.metadata.name, (.spec.podSelector.matchLabels["istio.io/dataplane-mode"] // "MISSING"), (.spec.policyTypes | join(","))] | @tsv' thanos/networkpolicies.yaml
# Expected: 7 policies, all "ambient", all "Ingress"; no thanos-query policy
# in the file.
yq ea 'select(.kind=="NetworkPolicy") | [.metadata.name, ([.spec.ingress[] | .ports[].port] | join(","))] | @tsv' thanos/networkpolicies.yaml
# Expected: no 10901 anywhere; 11211 only on the link-local rules; 15008 only
# on the peer podSelector rules.
yq ea '[select(.kind=="AuthorizationPolicy") | .spec.rules[] | select(.from[]?.source.principals != null) | .to[]?.operation.ports[]?] | unique | sort | join(",")' thanos/istio-authorizationpolicies.yaml
# Expected: 10901,11211 (principal ports only).
yq ea '[select(.kind=="AuthorizationPolicy") | .spec.rules[] | select(.from[]?.source.ipBlocks != null) | .to[]?.operation.ports[]?] | unique | sort | join(",")' thanos/istio-authorizationpolicies.yaml
# Expected: 10902,19291,8080,9090,9150 (ipBlock ports only; no ipBlock on
# 10901/11211).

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
  | jq -r '.data.result[0].value[1]'   # expected 2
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
# Expected at Phase 0 re-audit: bucket ~1029/~1261, index ~2140/~2128 per
# 1h, failures 0; all 13 Thanos `up` targets == 1.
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
`istio.io/dataplane-mode=ambient` so the NetworkPolicy admits the outer
`15008` and ztunnel can deny the wrong principal (the Task 5 shape);
plaintext probes run without the ambient label and are expected to be
denied at the Calico layer with no ztunnel log. Record the denying layer
per the section 4 rules of evidence.

### Rollback

Strict reverse order — **PR 6 (Thanos audit, now this docs-only Phase 0
runbook PR) → PR 5 (memcached) → PR 4 (ingestors) → PR 3
(store/compact/controller) → PR 2 (query/router) → PR 1 (policies)**. Roll
each workload back by removing its ambient label or
chart `podLabels` (and restoring the automount edits) and waiting for the
rollout to finish unmeshed before moving to the next: removing the ambient
label unselects the workload from the ambient-scoped NetworkPolicies, so
earlier workloads keep working plaintext while every policy stays in place.
Do not revert PR 2/3 while the ingestors or a later workload remains
ambient, and keep the policies until all workloads are unmeshed. Because
`istio-system/allow-nothing` is live, removing a workload's sole ALLOW
policy while it remains ambient denies its traffic instead of opening it;
removing `allow-nothing` itself restores default-allow for enrolled
workloads without their own ALLOW policy (a security relaxation). No
ServiceAccount or data migration: `thanos-receive-controller` keeps its
token and the memcached chart ServiceAccounts stay in place. Reverting PR 6
is a docs-only no-op.

### Operational notes

- **Legacy boundary / exposure follow-up**: direct LAN `thanos-query`
  ClusterIP access and the plaintext
  `prom-remote-write.k8s.somemissing.info` endpoint are pre-existing legacy
  exceptions preserved during this mesh work; no new unmanaged exposure was
  added. Follow-ups: move query to an external-dns-managed
  hostname with cert-manager Let's Encrypt TLS and auth per `README.md`
  "DNS zones and TLS" (the local `k8s.somemissing.info` zone; any endpoint
  published under `apps.somemissing.info` uses the default mTLS Contour
  pattern plus `python-envoy-authz` where needed and requires a matching
  CNAME in `~/Documents/workspace/code/configuration/dnsimple`); enroll
  monitoring/Grafana/OTel clients to replace the PodCIDR `ipBlock`s;
  avoid broadening the query/router plaintext boundary. The only external
  remote-write client, the `docker01` Prometheus, was retired on 2026-12-23
  with the move to the Flatcar registry VM, so Phase 1 Task 16 makes router
  `19291` principal-only and removes the `prom-remote-write` hostname.
- **PodCIDR/SNAT**: the source address of LAN traffic to a ClusterIP depends
  on where the destination pod runs. If the pod is on another node, the
  source is the ingress node's IPIP tunnel address, inside
  `192.168.224.0/20`. If the pod is on the ingress node, the source is that
  node's primary IP (`172.16.1.x`), which the ipBlock does not match, so
  ztunnel denies the request. Observed 2026-12-23T04:04Z on `thanos-query`:
  20 of 40 LAN requests were reset, logged with `src.addr=172.16.1.84` and
  `allow policies exist, but none allowed`. Phase 1 Task 16 replaces the
  `9090` ipBlock with an open rule. Until then, retry or use a
  port-forward.
- **Query fail-open**: `thanos-query` has no NetworkPolicy; a manifest change
  that drops its ambient label leaves `9090` and `10901` open plaintext. Keep
  the pod labels enforced through ArgoCD.
- **Ingestor `19291`**: no production ingress and no allow rule; the
  `kubectl port-forward` diagnostic works via the kubelet/CRI bypass
  (HTTP 200 on `/api/v1/status/tsdb`). Do not add a permanent `19291` allow
  rule. Fallback if kubelet/CRI port-forward is ever blocked: use Prometheus
  TSDB head metrics or a temporary Job-owned diagnostic with an approved
  identity — never a plaintext `19291` ingress rule.
- **Rollouts**: ArgoCD root/thanos apps were Synced/Healthy at revision
  `bb75c9a` and both memcached Helm apps at chart `0.14.15` at audit;
  StatefulSet updates roll one pod at a time,
  and a memcached cache restart is cold — connections warm progressively
  (store-0 held 77 + 20 established connections vs store-1's 20 + 20 at
  audit) and hit rates recover as the caches fill. After a rollout, let
  transient ztunnel endpoint state converge (stale entries GC on their own)
  before drawing conclusions from connection counts.
- **No egress restrictions**: the Thanos NetworkPolicies are ingress-only;
  S3, OTel tracing, and controller API outbound traffic pass with no egress
  policy.
- **ztunnel resource watch**: DaemonSet 8/8 Ready with 0 restarts at audit;
  Thanos adds continuous remote write, query fan-out, and many persistent
  memcached connections — watch ztunnel CPU/memory and restarts per the
  section 6 note.
- **`workloadSourceSpoofing` stays Disabled** with no
  `allowedSourcePrefixes` annotation on any pod; if RPF drops are observed,
  add the Felix gate and the narrow `192.168.224.0/20` annotation together,
  plus an admission-restriction follow-up.
