# Istio ambient mesh runbook — Vikunja stack (Istio 1.32.2, cluster vmubtkube-a)

Durable runbook and audit record for the ambient rollout on `vmubtkube-a`
(spec: `docs/superpowers/specs/2026-12-20-istio-ambient-design.md`; plan:
`docs/superpowers/plans/2026-12-20-istio-ambient.md`). The stack audit in
section 3 ran read-only on 2026-12-21, after PR #1807 (Vikunja
AuthorizationPolicy) merged and the ArgoCD root app `vmubtkube-a` was
Synced/Healthy. No manifest changes came out of the audit.

This runbook originally documented the Vikunja stack; it now also covers the
later ambient enrollments: the CNPG default cluster (section 7), Immich,
WeKnora, and the Thanos stack (in progress). The inventory and policy lists
in sections 1–2 were refreshed by the 2026-12-22 CNPG audit; section 3 keeps
the original 2026-12-21 Vikunja-stack audit rows and adds the CNPG rows.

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
   plaintext through to the app port if ztunnel capture is ever lost, so the
   second layer fails open exactly where it was meant to help.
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
6. **Enrollment target is the namespace.** Label the Namespace
   `istio.io/dataplane-mode: ambient`, with a pod-level
   `istio.io/dataplane-mode: none` opt-out for the rare pod that must stay
   out. With pod-level labels, a chart or template change can silently drop
   the label and un-enroll a pod. Current state: pod-level labels everywhere
   and no namespace is labeled. Switch a namespace only after every pod in it
   has an ALLOW policy. `hostNetwork` pods are never captured by ambient.
7. **When Istio is unhealthy:** if ztunnel is down on a node, the in-pod
   redirect rules stay in place with nothing listening, so traffic to and
   from enrolled pods on that node fails closed. On new nodes, istiod's node
   untaint controller removes the `cni.istio.io/not-ready` taint only once
   istio-cni and ztunnel are Ready on the node; the controller never adds the
   taint, so nodes must register with it through kubelet configuration, which
   is managed outside this repository. Residual accepted risk: loss of the
   in-pod capture rules on an already-running pod after an unplanned node
   reboot leaves that pod unmeshed until it is recreated; istio-cni runs with
   `AMBIENT_RECONCILE_POD_RULES_ON_STARTUP: "true"` to repair this, and kured
   drains nodes for planned reboots.

| Workload | AuthorizationPolicy | NetworkPolicy |
|---|---|---|
| Meshed, only meshed callers | `ALLOW` with `principals` + `ports` | None |
| Meshed, unmeshed `ipBlock` caller (rule 4b) | `ALLOW` with `principals` + `ports`, plus the transitional `ipBlock` rule | Kept until the caller is enrolled; must allow `15008` from meshed callers and `169.254.7.127/32` |
| Boundary, `bypass-inbound-capture` (rule 4c) | Allow-all (one empty rule) | Restricts the plaintext ports |
| Unmeshed | None | Only layer; write as before |

## 1. Enrolled workloads and identities

Enrollment is pod-level only (`istio.io/dataplane-mode: ambient` on the pod
template). **No namespace is enrolled** (`projectcontour` and `default`
namespace labels stay off), and there are **no waypoints and no Gateway API
CRDs** — L4 ztunnel policy only.

Live state at the 2026-12-22 CNPG audit (28 ambient-labeled pods = 27 Running
plus the completed Vikunja bootstrap hook pod; no namespaces labeled):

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
- `thanos`: 8 pods — query 2, receive-router 2, store 2, compact 1,
  receive-controller 1. The Thanos receive-ingestors and memcached pods
  remain unmeshed pending the Thanos tasks.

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
  barman-cloud plugin deployment, Prometheus (`monitoring`), the Thanos
  receive-ingestors and memcached pods, and every other pod in the cluster.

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

### AuthorizationPolicies (21 live at the 2026-12-22 audit; all `ZtunnelAccepted=True`)

The two policies below were the entire set at the original 2026-12-21
Vikunja-stack audit. The live cluster now has 21 AuthorizationPolicies, all
`ZtunnelAccepted=True`, grouped by namespace:

- `default`: `cnpg-default-allow` (CNPG, section 7), `vikunja-allow`
- `immich`: `immich-machine-learning-allow`, `immich-postgres-allow`,
  `immich-server-allow`, `immich-valkey-allow`
- `istio-system`: `allow-nothing` (mesh-wide default deny)
- `projectcontour`: `envoy-allow-all` (boundary), `python-envoy-authz-allow`
- `thanos`: `thanos-caching-bucket-memcached-allow`, `thanos-compact-allow`,
  `thanos-index-cache-memcached-allow`, `thanos-query-allow`,
  `thanos-receive-controller-allow`, `thanos-receive-ingestor-default-allow`,
  `thanos-receive-router-allow`, `thanos-store-allow`. The `query`,
  `receive-router`, `store`, `compact`, and `receive-controller` policies are
  active on enrolled pods; the receive-ingestor and both memcached policies
  are pre-staged and inert while those pods remain unmeshed.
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
`python-envoy-authz` have none. NetworkPolicies for currently unmeshed
workloads (live: five in `argocd`, `monitoring/otel-agent-trace-connector`,
nats, papra, rustfs, sleep-analyzer, woodpecker) are unchanged.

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

## 4. Validation commands

Inventory/state checks:

```bash
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
# Expected: the current ambient-labeled pods from section 1 (28 at the
# 2026-12-22 audit: 27 Running + the completed Vikunja bootstrap hook);
# no namespaces labeled.
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.action] | @tsv'
# Expected: the 21 AuthorizationPolicies listed in section 2, all
# ZtunnelAccepted=True (default: cnpg-default-allow, vikunja-allow; immich: 4;
# istio-system: allow-nothing; projectcontour: 2; thanos: 8; weknora: 4).
kubectl -n default get networkpolicy vikunja
kubectl -n projectcontour get networkpolicy python-envoy-authz
# Expected: NotFound for both — neither workload has a NetworkPolicy; the
# AuthorizationPolicy is the only ingress policy for each. (CNPG does have the
# transitional NetworkPolicy/cnpg-default — see section 7.)
```

ztunnel workload identity via `config_dump` (never print or store the full
dump — it contains workload certificates):

```bash
ZTUNNEL=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZTUNNEL" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace == "projectcontour" and .serviceAccount == "envoy") | [.name, .serviceAccount, .protocol] | @tsv'
# Expected: 5 envoy rows, protocol HBONE. One dump serializes the cluster-wide
# workload store, so any ztunnel pod should list all enrolled workloads.
kill %1  # stop the port-forward when done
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
certificates).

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
- Pod-level enrollment only: `spec.inheritedMetadata.labels:
  istio.io/dataplane-mode: ambient` on the Cluster; no namespace label —
  runbook rule 6 defers namespace enrollment until every pod in the
  namespace has its own ALLOW policy.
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
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.name == "default-1" or .name == "default-2") | [.name, .namespace, .serviceAccount, .protocol] | @tsv'
kill %1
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
