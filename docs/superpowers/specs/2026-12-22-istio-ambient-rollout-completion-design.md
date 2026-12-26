# Istio ambient roll-out completion: high-level design

Date: 2026-12-22. Status: in progress. Phases 0–3A are complete (2026-12-26;
Phase 3A's record is in its spec and in `docs/istio-ambient-runbook.md`
section 11); Phase 3B (`hyperdx`, `argocd`, then `woodpecker`, `default`,
`media`) is next.

This document sets the end state, the rules for deciding what joins the mesh,
and the order of work. The level stays high on purpose: each phase gets its
own spec and plan when it starts. It builds on
[`2026-12-20-istio-ambient-design.md`](2026-12-20-istio-ambient-design.md),
[`2026-12-21-istio-cnpg-default-design.md`](2026-12-21-istio-cnpg-default-design.md)
and [`2026-12-21-istio-thanos-design.md`](2026-12-21-istio-thanos-design.md).
Where it disagrees with them, this document wins.

## Intent

Most traffic between components inside the cluster travels in plaintext and
without restriction. The mesh fixes both where the gain justifies the work:
ztunnel encrypts pod-to-pod traffic and gives each workload an identity, and
`AuthorizationPolicy` limits a port to the callers that need it.

The roll-out so far covers the ambient-labeled pods recorded in the runbook
(27 of 267 running pods when this design was written; the runbook and Phase 0
audit hold the current count). About 121 more are candidates. The rest are
hostNetwork pods, `kube-system` (istio-cni excludes it), Calico and Istio
itself.

## Goals

- Every port that only specific in-cluster callers should reach accepts only
  those callers, by ServiceAccount identity.
- Component-to-component traffic that travels in plaintext today moves to
  mTLS.
- No IP-based rule (PodCIDR `ipBlock`) remains.
- A chart upgrade or a new workload cannot silently drop out of the mesh.

## Non-goals

- Enrolling a workload for its own sake. Each enrollment needs a practical
  gain, and the app must keep working.
- Putting a proxy in front of services that LAN clients reach directly.
- Giving LAN clients a mesh identity. This stays possible (Contour, an Istio
  gateway, enrolling an outside host) but needs a specific case.
- Waypoints, L7 policy, STRICT `PeerAuthentication`, sidecars.
- UDP. ztunnel carries TCP only, so mumble voice and syslog UDP stay outside.

## Anti-goals

- IP allow-lists standing in for authentication. Addresses give weak
  guarantees (NAT, DHCP, SNAT of LAN and API-server traffic into PodCIDR). A
  LAN-facing service that needs restricting needs real authentication and
  authorization, in the app or at an authenticating proxy.
- Fail-closed behaviour that breaks things by surprise. The design prefers
  fail closed, but not at the price of a long exclusion list or unexpected
  outages.

## Decision rules

1. **When to mesh.** A workload joins when at least one of these holds:
   - a port on the workload should accept only specific in-cluster callers;
   - the workload talks plaintext to another component;
   - the workload needs an identity to reach a restricted port elsewhere;
   - the workload sits behind Envoy's client-certificate check, so only Envoy
     should reach it, not any pod that calls it directly.
2. **LAN-serving ports stay open.** A port whose purpose is serving the LAN
   gets an allow rule with no source restriction. Identity rules still cover
   the workload's other ports (metrics, peer, admin).
3. **No IP rules.** Once a caller joins the mesh, its ServiceAccount principal
   replaces the PodCIDR rule that admitted it. Where a caller cannot join, the
   port either stays open under rule 2 or appears in the phase spec as a named
   exception with the reason. The kube-apiserver calling admission webhooks
   and aggregated APIs is the known case; those ports stay open.
4. **One ingress policy layer per workload** (unchanged). Meshed workloads use
   `AuthorizationPolicy` and no ingress `NetworkPolicy`. Ingress
   `NetworkPolicy` remains for unmeshed workloads and for
   `bypass-inbound-capture` boundary pods.
5. **Egress limits survive.** Mesh policy controls what a workload accepts,
   not what it calls. A workload that has an egress `NetworkPolicy` today
   (`papra`, `docling`) keeps it, and low-trust pods gain one (rule 8). Calico
   sees every meshed destination as port 15008, so an egress policy on a
   meshed pod must allow 15008 to each meshed destination by pod selector,
   never to all pods.
6. **How to enroll.** Label the namespace when most of it has a reason, and
   opt individual pods out with `istio.io/dataplane-mode: none`. Use pod-level
   opt-in when only a small part of a namespace qualifies. A namespace label
   also captures CronJobs, VolSync movers and other short-lived pods; each
   phase must account for them.
7. **Identity.** Each meshed workload gets its own ServiceAccount. Many apps
   share `default` today, so each phase splits them first. Token automount
   stays off unless the app calls the Kubernetes API.
8. **Low-trust pods.** Pods that run semi-trusted code get their own
   identity, reach only what they need, and carry an egress `NetworkPolicy`.
9. **Policy before capture, removal after.** For a new enrollment:
   1. Merge the `AuthorizationPolicy`. It has no effect on an uncaptured pod.
   2. Capture the workload. Any ingress `NetworkPolicy` on it gains a
      temporary 15008 rule in the same change, so reverting that one change is
      the rollback.
   3. After checks pass, delete the ingress `NetworkPolicy` in a separate
      change.

   Rollback runs in reverse order. A shared caller cannot leave the mesh
   until the IP rules that its principal replaced return.

## Namespace treatment

| Treatment | Namespaces | Notes |
|---|---|---|
| Namespace label | `immich`, `weknora`, `thanos` | Pod labels today; convert |
| Namespace label | `hyperdx`, `argocd`, `rustfs`, `nats`, `papra`, `sleep-analyzer`, `projectcontour`, `cnpg-system` | Internal databases, caches, peers, or a shared caller |
| Namespace label | `monitoring` | Prometheus, Grafana and the OTel collectors are the callers behind nearly every PodCIDR rule |
| Namespace label with opt-outs | `default` | mumble opts out; each phase checks every remaining app against rule 1 |
| Namespace label with opt-outs | `woodpecker` | Build pods and buildkitd are low-trust (rule 8) and move to their own namespace. See Woodpecker decisions |
| Pod opt-in | `media` | The -arr apps and their download clients. deluge and rtorrent/flood run behind gluetun and go last; Jellyfin uses hostNetwork and never joins |
| Untouched | `kube-system`, `calico-system`, `tigera-operator`, `istio-system`, `cert-manager`, `external-secrets`, `external-dns`, `operators`, `volsync-system`, `homelab-pki` | The CNI excludes them, or they expose only webhook and metrics ports |

## Approaches

1. **Shared callers first, then namespaces (chosen).** Enroll the callers
   behind the PodCIDR rules early, so every later namespace lands in its final
   identity-only form in one pass. The cost: `monitoring` changes early, and
   each caller's enrollment must prepare the workloads already in the mesh
   (Phase 1).
2. **Namespace by namespace, `monitoring` last.** Lowest risk per step, but
   every namespace needs a temporary PodCIDR rule for Prometheus and a second
   visit to remove it. Rejected: it doubles the changes and adds more of the
   IP rules this design removes.
3. **Highest exposure first** (`woodpecker`, `hyperdx`). Closes the worst gaps
   soonest, but starts with the hardest namespace and still needs temporary
   PodCIDR rules. Rejected for the same reason as 2.

## Order of work

Each phase is one or more small PRs with its own spec and plan.

**Phase 0: finish in-flight work, add guard rails**
- Thanos: the ingestors are enrolled (Thanos plan PR 4); enroll both memcached
  caches and audit (PRs 5 to 6). Router to ingestors carries about 22 to 24
  GB per hour; watch ztunnel CPU against its 500m limit during that step.
- CNPG `default`: remove the `restartedAt` annotation (CNPG plan Task 4).
  `immich` has the same leftover and no plan; treat it the same way.
- Capture alert: fire when a pod that should sit in the mesh lacks ztunnel
  capture. The alert needs a declared source of intent (namespace label, pod
  label, or an explicit list), so that policies merged ahead of capture under
  rule 9 do not fire it, and so that it also catches a pod in a labeled
  namespace that failed capture. A chart upgrade that drops a pod's last
  intent label is not visible to a label-based alert; record that as an
  accepted Phase 0 risk for pod-level enrollments (namespace labeling in
  Phases 2–3 closes it for candidate namespaces, and pod opt-in `media` needs
  a later-phase decision).
- Kubelet: register new non-bootstrap nodes with
  `cni.istio.io/not-ready:NoSchedule`, which gives the untaint controller
  already running in istiod something to do. The node provisioning scripts
  outside this repository hold this setting, and it affects only non-bootstrap
  nodes that join an existing cluster. A from-scratch cluster must provision
  initial workers without the taint (or install ArgoCD/istiod independently)
  until istiod runs; record that fresh-cluster prerequisite with the
  provisioning scripts.
- Runbook: bring sections 1 to 4 and 6 in line with the live state and with
  the rules above, and remove the conflicting wording on namespace against pod
  enrollment.

**Phase 1: shared callers, one at a time**

Callers: the CNPG operator (`cnpg-system`), then in `monitoring` both
Prometheus instances, Grafana, the OTel collectors and gateways, and
Alertmanager.

A captured caller reaches every meshed workload on port 15008 with its
identity, and no longer on the inner port from a pod IP. The pods already in
the mesh (see the runbook for the live list) have live policies that admit
these callers only by PodCIDR on inner ports. Each caller follows this
sequence:

1. Add the caller's principal to the `AuthorizationPolicy` of every meshed
   workload it calls, next to the existing PodCIDR rule. If a rule combines
   multiple callers or ports, split it by destination port and caller class
   first so each IP allowance can be retired independently. Where an ingress
   `NetworkPolicy` exists on such a workload, add a 15008 rule for the caller.
2. Capture the caller.
3. Remove the PodCIDR allowance for that caller's port only after its last
   dependent plaintext caller has migrated to identity or an explicit LAN
   exception under rule 2 has replaced it; delete each ingress `NetworkPolicy`
   only when no remaining caller or exception depends on it.

A caller that fails capture has no identity, so principal-only ports reject
it. For Prometheus or the CNPG operator that means lost scrapes or lost
operator status, not only exposure. For that reason step 3 waits until the
capture alert exists.

Label `monitoring` once the rest of the namespace has policies.

**Phase 2: finish the namespaces already in the mesh**
- `default`, `immich`, `weknora`, `thanos`: confirm no PodCIDR source and no
  paired app port with 15008 remains after Phase 1.
- `thanos-query` serves LAN clients. Its serving port stays open under rule
  2, and identity rules cover its other ports. The receive router has no
  remaining caller outside the mesh, so all its ports are principal-only.
- Enroll the `weknora` Postgres with an identity separate from the app.
- Switch `immich`, `weknora`, and `thanos` from pod labels to the namespace
  label. Leave `default` pod-level until Phase 3, which accounts for its
  remaining workloads and temporary opt-outs before labeling the namespace.

**Phase 3: new namespaces, smallest first**
1. `papra`, `sleep-analyzer`, `nats`, `rustfs`, rest of `projectcontour`
2. `hyperdx`, `argocd`
3. `woodpecker`
4. `default`
5. `media`

None of the ingress `NetworkPolicy` objects in these namespaces allows port
15008 today, so rule 9 applies to each. `papra` and `docling` keep their
egress isolation under rule 5.

**Phase 4: first runs of outstanding checks, and close-out**
- Interactive browser OIDC login through Vikunja.
- A large transfer and a long-lived websocket through ztunnel.
- A Postgres failover under the mesh, and a restore from backup.
- A new node that joins with the taint and loses it once ztunnel runs.
- Final audit: no PodCIDR `ipBlock` left; every enrolled workload has either
  an ingress `AuthorizationPolicy` or a documented outbound-only
  classification (a captured workload with no inbound listeners relies on
  mesh-wide default deny and gets no empty allow-all policy); every
  `NetworkPolicy` selecting an enrolled workload is egress-only (rule 5) or
  a `bypass-inbound-capture` boundary policy; unmeshed workloads keep their
  ingress `NetworkPolicy` as their only layer; no transitional
  `NetworkPolicy` remains; and the runbook lists every exception with its
  reason.

## Constraints and known risks

- ztunnel fails closed when down on a node. The existing ztunnel availability
  alerts stay in place; each enrollment widens the effect of a ztunnel outage.
- LAN and API-server traffic usually reaches pods SNATed to a node tunnel
  address inside PodCIDR, so a PodCIDR rule also admits the LAN. When the
  node that receives the traffic also hosts the destination pod, the source
  is that node's primary IP instead, outside PodCIDR, and the same rule
  rejects it. A PodCIDR rule therefore neither excludes the LAN nor admits it
  reliably. Rule 3 exists partly because of this.
- `ENABLE_AMBIENT_DETECTION_RETRY` has the value `false` in
  `istio-cni-config`. If the CNI plugin cannot read the pod or namespace from
  the API server at pod creation, the pod starts uncaptured. The istio-cni
  agent then enrolls it on a later pod update, so the gap is normally brief.
  The pod stays outside the mesh only if that enrollment also fails with an
  error the agent does not retry. The Phase 0 capture alert surfaces that
  case. See the runbook, section 6.
- gluetun in deluge and rtorrent manages its own firewall and does not allow
  15008. Enrolling those pods may need a firewall change, or may not justify
  the work.
- CNPG names a cluster's ServiceAccount after the cluster, which collided with
  an app ServiceAccount twice (`default`, `weknora`).

## Woodpecker decisions

1. **Build pods and buildkitd run in their own namespace.** Woodpecker lets a
   pipeline step name its own ServiceAccount (not checked against the deployed
   version). In a shared namespace a semi-trusted pipeline could run as a
   trusted identity, such as the Postgres account. The build namespace holds
   only the low-trust ServiceAccount.
2. **Builds may reach** the internet, `registry.apps.nickv.me`, the rustfs
   cache, buildkitd and the Woodpecker server. Nothing else in the cluster and
   nothing else on the LAN, unless a named pipeline needs it. No egress
   `NetworkPolicy` exists in `woodpecker` today, so this adds new
   restrictions; the phase spec must check current pipelines against the list
   first.

## Left to each phase

- Exact principals, ports and policy manifests.
- ServiceAccount names and the order of pods within a namespace.
- The form of the capture alert (metric source and expression).
- Verification probes and rollback steps, following the runbook's existing
  pattern.
- Whether an outside host needs to join the mesh to close a specific gap.
