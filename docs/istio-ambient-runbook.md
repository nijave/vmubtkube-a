# Istio ambient mesh runbook — Vikunja stack (Istio 1.32.2, cluster vmubtkube-a)

Durable runbook and audit record for the ambient rollout on `vmubtkube-a`
(spec: `docs/superpowers/specs/2026-12-20-istio-ambient-design.md`; plan:
`docs/superpowers/plans/2026-12-20-istio-ambient.md`). The stack audit in
section 3 ran read-only on 2026-12-21, after PR #1807 (Vikunja
AuthorizationPolicy) merged and the ArgoCD root app `vmubtkube-a` was
Synced/Healthy. No manifest changes came out of the audit.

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

Live state at audit time (8 ambient pods total, no namespaces labeled):

| Workload | Namespace / workload | Pods | ServiceAccount (SPIFFE identity) | Notes |
|---|---|---|---|---|
| Envoy DaemonSet | `projectcontour/envoy` | 5 (DaemonSet 5/5) | `envoy` → `cluster.local/ns/projectcontour/sa/envoy` | Also carries the Alpha annotation `ambient.istio.io/bypass-inbound-capture: "true"` on the pod template |
| `python-envoy-authz` Deployment | `projectcontour/python-envoy-authz` | 2 (Deployment 2/2) | `python-envoy-authz` → `cluster.local/ns/projectcontour/sa/python-envoy-authz` | `automountServiceAccountToken: false` |
| Vikunja Deployment | `default/vikunja` | 1 (`vikunja-7494b945bf-k7n6m` at audit time) | `vikunja` → `cluster.local/ns/default/sa/vikunja` | Chart `vikunja.podLabels`; `automountServiceAccountToken: false` |

All three workloads run with `automountServiceAccountToken: false` (Envoy's
SA already had automount off before enrollment). Not enrolled:

- `default/vikunja-bootstrap-user` Job — pod is `Completed`, uses the
  `default` ServiceAccount, and talks only to Postgres. It needs no policy.
- Contour controller, OTel collectors, CNPG Postgres (`default-1`,
  `default-2`), and every other pod in the cluster.

Every enrolled workload also carries the standard app labels the policies and
NetworkPolicies select on: Vikunja has `app.kubernetes.io/name=vikunja` +
`app.kubernetes.io/instance=vikunja`; authz has `app=python-envoy-authz`;
Envoy has `app=envoy`.

## 2. Policies and rollout order

### AuthorizationPolicies (the only two in the cluster; both `ZtunnelAccepted=True`)

| Policy | Namespace | Selector | Action | Rules |
|---|---|---|---|---|
| `AuthorizationPolicy/vikunja-allow` | `default` | `app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja` | `ALLOW` | Port `3456` only: principals `cluster.local/ns/projectcontour/sa/envoy` and `cluster.local/ns/projectcontour/sa/python-envoy-authz` |
| `AuthorizationPolicy/python-envoy-authz-allow` | `projectcontour` | `app: python-envoy-authz` | `ALLOW` | Port `5000`: principal `cluster.local/ns/projectcontour/sa/envoy`; port `5001`: principal `cluster.local/ns/default/sa/vikunja` |

Files: `istio-authorizationpolicy-vikunja.yaml` (PR 6) and
`istio-authorizationpolicy-python-envoy-authz.yaml` (PR 4, inert until PR 5
enrolled authz).

### NetworkPolicy allowances (ambient-specific)

| Policy | Namespace | Ambient change |
|---|---|---|
| `NetworkPolicy/vikunja` | `default` | Existing ingress rule from `projectcontour` pods `app=envoy` **or** `app=python-envoy-authz` now allows TCP `3456` **and** `15008` (source-specific; no from-less/open `15008` rule); separate `ipBlock 169.254.7.127/32` rule with no port restriction for kubelet probes. No egress policy/rules — egress unrestricted. |
| `NetworkPolicy/python-envoy-authz` | `projectcontour` | Envoy rule allows TCP `5000` **and** `15008`; Vikunja-source rule (`default`, Vikunja labels) allows TCP `5001` **and** `15008`; separate `ipBlock 169.254.7.127/32` probe rule. No egress policy/rules. No `from`-less `15008` rule, so Calico remains defense-in-depth for non-meshed traffic. |

`169.254.7.127/32` is Istio's link-local SNAT address for host-network/kubelet
probe traffic, which bypasses ztunnel identity enforcement; it must be allowed
in NetworkPolicy before enrolling a pod or its HTTP probes fail.

### Safe enrollment/rollout order

1. **PR 1** — Istio control plane (base/istiod/cni/ztunnel apps), nothing enrolled.
2. **PR 2** — enroll Envoy DaemonSet (ambient label + bypass-inbound-capture annotation).
3. **PR 3** — enroll Vikunja (dedicated SA `default/vikunja`, NetworkPolicy `15008` + link-local rule); authz stays unmeshed so Calico still enforces the `5000`/`5001` split.
4. **PR 4** — pre-stage `AuthorizationPolicy/python-envoy-authz-allow` (inert while authz is unmeshed).
5. **PR 5** — enroll `python-envoy-authz` (dedicated SA, NetworkPolicy `15008` + link-local rule); policy activates immediately with both allowed sources already meshed.
6. **PR 6** — add `AuthorizationPolicy/vikunja-allow` after both callers are enrolled.
7. **PR 7** — audit + this runbook.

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
| 7 | Vikunja | CNPG `default-rw.default.svc.cluster.local:5432` (`default-1` pod) | `5432` | Unmeshed | `verify-full` TLS to Postgres; observed in ztunnel logs with no SPIFFE identities; no Istio policy today. **If Postgres is enrolled later** it needs an allow rule from `default/vikunja` on `5432`, plus CNPG self-replication and metrics rules |
| 8 | Envoy | Contour xDS / OTel collector / unmeshed backends & external endpoints (e.g. selfoss, sleep-web, renovate-release-api, external IPs) | `8001` / `4317` / app ports | Unmeshed passthrough | Destinations not enrolled, no policy; source IP preserved for non-mesh destinations |

**Audit conclusion:** no additional AuthorizationPolicy is needed for the
current Vikunja stack. The repo/rendered inventory found only the expected
callers (HTTPProxy ext_authz → `python-envoy-authz:5000`; Vikunja OIDC broker
→ `https://python-envoy-authz.projectcontour:5001`; authz `VIKUNJA_API_BASE`
→ `http://vikunja.default.svc.cluster.local:3456`; authz
`OTEL_EXPORTER_OTLP_ENDPOINT` → `http://otel-collector.projectcontour:4317`;
Vikunja NetworkPolicy ports `3456`/`15008`; upstream chart mentions `3456`;
`kustomize vendored/contour` returned no matches) — **no unexpected caller**.
Postgres/CNPG remains **out-of-mesh pending a separate design/PR**; do not
enroll it in this work.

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
# Expected: exactly the 8 pods from section 1 (5 envoy, 2 authz, 1 vikunja); no namespaces labeled.
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.action] | @tsv'
# Expected: default/vikunja-allow ALLOW; projectcontour/python-envoy-authz-allow ALLOW; both ZtunnelAccepted=True.
kubectl get networkpolicy -A
kubectl -n default get networkpolicy vikunja -o yaml
kubectl -n projectcontour get networkpolicy python-envoy-authz -o yaml
# Expected: 15008 only on the existing source-specific rules + the 169.254.7.127/32 probe rule; no from-less 15008; no egress policy.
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

Negative probes (labels Calico admits; the Istio principal/port is what is
tested — all must fail and be visible in the destination ztunnel deny log):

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

1. **PR 6** — revert first; the sole Vikunja ALLOW policy disappears, which
   restores default-allow for meshed traffic. The NetworkPolicy still limits
   HBONE `15008` ingress to Envoy/authz labels, and Envoy/authz remain
   enrolled.
2. **PR 5** (authz) — remove the authz ambient label and the dedicated SA
   reference first and wait for both authz pods to roll out out of mesh (the
   existing plaintext `5000`/`5001` Calico rules keep Envoy and Vikunja
   working; the PR 4 policy becomes inert); **then** remove the `15008`/
   link-local NetworkPolicy additions; **then** delete the
   `projectcontour/python-envoy-authz` SA after the rollout completes.
3. **PR 4** — revert only after PR 5 is reverted; while authz is unmeshed the
   revert is a no-op.
4. **PR 3** (Vikunja) — after PR 6/5/4 are reverted: remove the Vikunja
   ambient label and SA reference, wait for the rollout, then remove the
   `15008`/link-local NetworkPolicy additions, then delete the
   `default/vikunja` SA.
5. **PR 2** (Envoy) — only after PR 6→5→4→3 are reverted: remove the Envoy
   ambient label and the `ambient.istio.io/bypass-inbound-capture` annotation
   and wait for the Envoy DaemonSet rollout (`maxUnavailable: 0`) to finish
   with unenrolled pods. The DaemonSet rollout drain/preStop can take up to
   `terminationGracePeriodSeconds: 300s` per pod — **wait for old pods to
   delete rather than forcing them**. Confirm all 5 Envoy pods Ready and
   external traffic working. No SA/NetworkPolicy changes belong to PR 2.
6. **PR 1** — revert only if no later phase is live. Unenroll all pods before
   removing CNI/ztunnel.

A single combined revert is insufficient on its own: it removes the
`15008`/link-local allowances while old ambient pods may still be serving.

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
- **No sidecar mode, no STRICT PeerAuthentication** in this design; the two
  ALLOW policies already reject plaintext/no-identity traffic on protected
  ports.
