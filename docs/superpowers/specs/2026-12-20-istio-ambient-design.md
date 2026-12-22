# Istio ambient deployment and staged enrollment — design

Status: implemented and reconciled, 2026-12-21 (original rollout complete; see the post-rollout reconciliation section below).

## Purpose

Adopt Istio in ambient mode incrementally on `vmubtkube-a`, managed through
ArgoCD and upstream Helm charts. The first phase has no effect on traffic:
it installs and verifies the ambient control plane and node components with
nothing enrolled. Later phases enroll only the Contour data plane
(`projectcontour/envoy`), the Contour ext_authz service
(`python-envoy-authz`), and the Vikunja pod, and add L4 identity allowlists so
that only Contour can reach `python-envoy-authz`'s ext_authz port and only
Vikunja can reach its OIDC port.

The chosen Vikunja handling is **option A**: preserve Vikunja's existing
OIDC federation path by enrolling Vikunja and explicitly allowing it on
`python-envoy-authz:5001`, while restricting `python-envoy-authz:5000` to
Contour Envoy.

### Goals

- Deploy Istio **1.32.2 ambient** from the upstream Helm charts as ArgoCD
  Helm-source Applications, with pinned versions, CI rendering/validation,
  Renovate grouping, and no pruning of base CRDs.
- Install in a way that is inert until chosen pods are enrolled: stage 1
  creates no ambient labels, no sidecars, and no traffic-path changes.
- Enroll in the safe order: Envoy DaemonSet first (PR 2), then Vikunja with a
  dedicated ServiceAccount and NetworkPolicy update (PR 3), pre-stage the
  complete `python-envoy-authz` ALLOW policy while authz is still unmeshed
  (PR 4), and finally enroll `python-envoy-authz` with a dedicated
  ServiceAccount and NetworkPolicy update (PR 5) so the policy is active
  immediately with both sources already meshed.
- Add the Vikunja ALLOW policy in PR 6 after both callers are enrolled.
- Enforce L4 `AuthorizationPolicy` rules that require mTLS workload identity:
  - `python-envoy-authz` port `5000`: only `projectcontour/envoy`.
  - `python-envoy-authz` port `5001`: only `default/vikunja`.
  - Vikunja port `3456`: only `projectcontour/envoy` and
    `projectcontour/python-envoy-authz`.
- Audit the Vikunja stack for any other components/pods needing
  AuthorizationPolicy rules; document the traffic matrix and any follow-up
  (Postgres/CNPG remains out of mesh in this work).

### Non-goals

- **No waypoints, Gateway API CRDs, L7 policy, or the Contour JWT →
  `RequestAuthentication` bridge.** Those need a separate design; stage 2
  here only needs ztunnel L4.
- **No namespace-wide enrollment.** Do not label `projectcontour` or
  `default`; leave the Contour controller, OTel collectors, and every other
  pod unmeshed.
- **No other applications or namespaces enrolled**, including CNPG Postgres
  (`default-1`, `default-2`) and the Vikunja bootstrap Job.
- **No sidecar mode**, no `PeerAuthentication: STRICT` in this phase (L4
  `ALLOW` rules requiring principals already reject plaintext/no-identity
  traffic on protected ports; Envoy must continue accepting non-mesh traffic
  from the external `envoy-lb`, protected by Contour/application TLS and
  client certificates rather than Istio mTLS).
- **No changes to Contour's north-south mTLS, CRL, HTTPProxy, or ext_authz
  behavior**, and no restrictive AuthorizationPolicy on Envoy's ingress ports.
  (Post-rollout: Envoy keeps the one-empty-rule
  `AuthorizationPolicy/projectcontour/envoy-allow-all` required under the
  mesh-wide default deny; no namespace-wide `PeerAuthentication: STRICT`.)
- **No Tigera operator Istio integration** (tech preview, bundled Istio
  1.29.10, incompatible with waypoints).
- **No private-registry image mirror for Istio images** initially: use the
  upstream chart defaults (`docker.io/istio/...`, distroless where the
  ambient profile selects it), matching existing ArgoCD Helm apps such as
  kube-prometheus-stack and OTel collector. Mirroring can be added later if
  desired.

### Anti-goals

- Never apply an Istio `ALLOW` `AuthorizationPolicy` to an ambient pod before
  every allowed source is enrolled with its intended ServiceAccount: an
  ambient `ALLOW` policy denies every request that does not match, and
  unauthenticated/plaintext traffic has no principal to match.
- Never rely on Calico NetworkPolicy to enforce identity or the inner
  workload port for meshed traffic. Ambient tunnels HBONE over TCP `15008`,
  and for meshed HBONE traffic Calico sees only the outer port — never the
  inner workload port or the identity — so a NetworkPolicy rule must never
  pair an inner app port with `15008` for meshed sources (that fails open if
  ztunnel capture is ever lost). Istio AuthorizationPolicy is the sole access
  policy on a meshed workload (post-rollout: Vikunja and `python-envoy-authz`
  have no NetworkPolicy at all, #1835). A transitional NetworkPolicy, where
  one still exists, allows only outer `15008` from source-specific meshed
  peers plus link-local `169.254.7.127/32` on probe ports, with inner ports
  only for the unmeshed source-selector/`ipBlock` callers whose port it
  narrows.
- Under the live mesh-wide default deny (`AuthorizationPolicy/allow-nothing`
  in `istio-system`), removing a workload's sole ALLOW policy while it
  remains enrolled **denies** its captured inbound traffic (fail-closed); it
  does not restore default-allow. Removing `allow-nothing` itself is the
  security relaxation.
- Never remove or prune the Istio CRDs as a side effect of deleting the base
  Application; deleting CRDs deletes all Istio policy objects.
- Never break the `envoy-lb` external LoadBalancer path into Envoy; external
  clients are outside the mesh and remain protected by Contour/application
  TLS and client-certificate validation, outside Istio mTLS.

## Post-rollout reconciliation (2026-12-21)

The original rollout below is complete: the Istio ambient control plane is
installed, Envoy, `python-envoy-authz`, and Vikunja are enrolled, both
AuthorizationPolicies are enforced, and the stack audit is recorded in
`docs/istio-ambient-runbook.md`. PRs #1832–#1835 then added the cluster's
current policy guidelines, which supersede parts of this design where they
conflict (see "Policy selection guidance" and the "NetworkPolicy and
AuthorizationPolicy pattern" in the runbook):

- **Mesh-wide default deny is live:** `AuthorizationPolicy/allow-nothing` in
  `istio-system` denies every enrolled workload that no ALLOW policy matches.
  Removing a workload's sole ALLOW policy while it is still enrolled
  therefore **denies** its captured inbound traffic (fail-closed), not
  default-allow; removing `allow-nothing` itself is the security relaxation
  that restores default-allow.
- **`envoy-allow-all` is required:** because Envoy is a
  `bypass-inbound-capture` boundary workload whose inbound HBONE from meshed
  callers is still ztunnel-checked, it carries the one-empty-rule
  `AuthorizationPolicy/projectcontour/envoy-allow-all` (in
  `istio-authorizationpolicy-mesh-default-deny.yaml`) to stay reachable
  under default deny. There is still no restrictive AuthorizationPolicy on
  Envoy's ingress ports and no namespace-wide `PeerAuthentication: STRICT`.
- **No NetworkPolicy for Vikunja or `python-envoy-authz` (#1835):** all
  their callers are meshed, so the AuthorizationPolicy is the sole ingress
  layer for both workloads; the NetworkPolicies described below were
  removed. For meshed HBONE traffic Calico sees only the outer TCP `15008`
  and cannot enforce the inner workload port or the identity; it must never
  pair an inner app port with `15008` in a rule for meshed sources.
- **Enrollment is still pod-level; namespace enrollment is deferred:** the
  runbook's enrollment target is the namespace, but only after every pod in
  that namespace has its own ALLOW policy; today pod-level
  `istio.io/dataplane-mode: ambient` labels remain the current state and no
  namespace is labeled (runbook pattern rule 6).
- **Node untaint controller enabled (#1832):** istiod's node untaint
  controller removes the `cni.istio.io/not-ready` taint only once istio-cni
  and ztunnel are Ready on a node (the controller never adds the taint; node
  registration is via kubelet configuration outside this repo). If ztunnel
  is down on a node, enrolled pods fail closed; istio-cni runs with
  `AMBIENT_RECONCILE_POD_RULES_ON_STARTUP: "true"` for residual
  capture-rule loss after reboots, and kured drains nodes for planned
  reboots.
- **Calico's role for HBONE is outer `15008`/label admission only:**
  `workloadSourceSpoofing` stays at its default (`Disabled`) because Istio
  1.32.2 adds no `cni.projectcalico.org/allowedSourcePrefixes` annotation
  and no pods have it; the `FelixConfiguration/default` gate plus the narrow
  PodCIDR annotation (`192.168.224.0/20`) are added together only if RPF
  drops are actually observed, with an admission-restriction follow-up
  (never `0.0.0.0/0`).

The historical phase narrative below is kept as written where it accurately
describes what was done; statements that contradict the current guidance
above are corrected inline.

## Constraints and current state

- Cluster: Kubernetes **v1.37.3**, 8 nodes (3 control-plane, 5 workers),
  CRI-O 1.37.4. Istio 1.32.2 supports Kubernetes 1.33–1.37.
- Helm chart repo verified live on 2026-12-20:
  `https://blob.istio.io/istio-release/charts`; charts `base`, `istiod`,
  `cni`, `ztunnel` all at version **1.32.2**. Existing repo CI
  (`.ci/validate-helm.sh`) discovers Helm-source Applications automatically
  and renders them with the app's `valuesObject`; `.ci/validate.sh` validates
  root manifests.
- Calico 3.33.1 with `bpfEnabled: false`, `nftablesMode: Disabled`
  (`application.calico.yaml`). Live Calico DaemonSet reports
  `CNI_CONF_NAME=10-calico.conflist`; Tigera `Installation/default` uses
  `binDir: /opt/cni/bin`, `confDir: /etc/cni/net.d`.
- Istio's CNI chart README still says Calico source spoofing is required:
  FelixConfiguration `default.spec.workloadSourceSpoofing: Any` when Calico
  is deployed by operator. It is currently unset in `application.calico.yaml`,
  so `workloadSourceSpoofing` stays at its default (`Disabled`).
  Calico only permits source spoofing for pods carrying the
  `cni.projectcalico.org/allowedSourcePrefixes` annotation; `Any` only enables
  that opt-in and adds no annotation itself. Istio 1.32.2's in-pod redirection
  charts do not add that annotation to ztunnel or workloads (the ztunnel
  annotation was removed with the in-pod CNI merge), so `Any` would currently
  exempt no pod and only weakens the annotation guard. Do not change
  `application.calico.yaml` in PR 1; PR 3 and PR 5 verify whether enrollment
  actually hits an RPF drop, and only then add both `workloadSourceSpoofing:
  Any` on `FelixConfiguration/default` and the narrow PodCIDR annotation
  (`192.168.224.0/20`, never `0.0.0.0/0`) together, plus an
  admission-restriction follow-up for the annotation. For HBONE traffic
  Calico's role is outer `15008`/label admission only; it cannot enforce the
  inner port or the identity.
- Node capacity needs attention: control-plane nodes have ~1.8–3.8 CPU and
  ~6.9Gi memory allocatable; `vmubtkube-a24` has 29.4Gi memory with ~90%
  already requested. ztunnel and istio-cni are DaemonSets on all 8 nodes
  (default tolerations include control-plane taints). Do not use the
  upstream istiod default request of 2Gi memory. Planned overrides:
  - istiod: 2 replicas, HPA disabled, requests `100m`/`256Mi`, limits
    `1000m`/`1Gi`.
  - istio-cni: requests `50m`/`64Mi`, limits `200m`/`256Mi`.
  - ztunnel: requests `50m`/`128Mi`, limits `500m`/`512Mi`.
- Repo conventions: Helm charts stay ArgoCD Helm-source apps
  (`application.<name>.yaml`, `spec.source.chart`); non-chart upstream
  manifests are vendored via vendir. Root app is app-of-apps; explicit
  manifests live at repo root and are validated by kubeconform/pluto.
  Renovate's `argocd` manager covers `application.*.yaml`.
- Existing in-scope workloads (checked from `origin/main` and live cluster):
  - Contour v1.34.0 / Envoy v1.40.2 in `projectcontour`; Envoy DaemonSet
    uses ServiceAccount `envoy`, `automountServiceAccountToken: false`, and
    runs 5 pods (workers). Pod label selector `app: envoy`.
  - `python-envoy-authz` Deployment (2 replicas, anti-affinity) currently
    uses the default ServiceAccount and `automountServiceAccountToken:
    false`; pod label `app: python-envoy-authz`; container ports `5000`
    (gRPC ext_authz) and `5001` (HTTPS OP/JWKS/health). Probes: startup HTTP
    GET `/healthz` HTTPS on `5001`, liveness/readiness exec
    `grpc_health_probe` on localhost `5000` (no network).
  - `python-envoy-authz` Service: port `443` → targetPort `5000`; port `5001`
    → targetPort `5001`.
  - Vikunja in `default` namespace; currently uses the default
    ServiceAccount (`automountServiceAccountToken: true`), pod labels
    `app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja`;
    container port `3456`; HTTP liveness/readiness probes
    `/api/v1/info` on `3456`. It is the only replica (`Recreate`).
  - Vikunja chart is go-vikunja/helm-chart v2.7.0 wrapping bjw-s `common`
    1.5.1; values under `application.vikunja.yaml`'s `vikunja:` key are
    merged over common's top-level values. Common supports `podLabels`,
    `serviceAccount.create`/`name`, and `automountServiceAccountToken`.
  - At design time, the `python-envoy-authz` NetworkPolicy allowed ingress
    `5000` from Envoy pods in `projectcontour` and `5001` from Vikunja pods in
    `default`, and the Vikunja NetworkPolicy allowed ingress `3456` from Envoy
    pods and `python-envoy-authz` pods in `projectcontour`. Both
    NetworkPolicies were removed in #1835 once every caller was meshed; the
    AuthorizationPolicy is now the sole ingress layer for both workloads and
    neither has a NetworkPolicy.
  - Traffic flows in scope:
    - Envoy → `python-envoy-authz`:5000 (ext_authz gRPC).
    - Envoy → Vikunja:3456 (HTTPProxy upstream).
    - `python-envoy-authz` → Vikunja:3456 (federation/refresh API calls;
      `VIKUNJA_API_BASE: http://vikunja.default.svc.cluster.local`).
    - Vikunja → `python-envoy-authz`:5001 (OIDC OP broker
      `VIKUNJA_AUTH_OPENID_PROVIDERS_BROKER_AUTHURL`).
    - Vikunja → CNPG `default-rw.default.svc.cluster.local`:5432 (out of mesh
      in this work; Vikunja uses application TLS with `verify-full`; the
      destination is unmeshed and outside Istio mTLS, so no Istio policy now).
  - Envoy also calls non-mesh backends, Contour xDS (`contour:8001`), and
    its OTel collector. Those destinations remain unmeshed and must keep
    working after Envoy enrollment.
- Ambient networking facts that drive the design:
  - Ambient enrollment is per pod via `istio.io/dataplane-mode: ambient` or
    per namespace via the same label on the namespace. Pod-level labels avoid
    enrolling unrelated pods. Current cluster state is pod-level labels
    everywhere with no namespace labeled; the runbook's enrollment target is
    the namespace, but only after every pod in it has its own ALLOW policy,
    so namespace migration is deferred (runbook pattern rule 6).
  - Ambient-to-ambient traffic is automatically mTLS/HBONE. L4
    `AuthorizationPolicy` with a workload `selector` is enforced by the
    destination ztunnel; `source.principals` is
    `cluster.local/ns/<ns>/sa/<sa>`; `to.operation.ports` matches the
    workload/container port (`5000`, `5001`, `3456`), not the Service port.
  - Out-of-mesh/plaintext requests have no peer identity. An `ALLOW` policy
    matching principals denies them. `ALLOW` policies are evaluated per
    destination workload: adding one rule to a pod subjects all ports to
    default-deny unless matched.
  - Kubernetes NetworkPolicy still applies, but per the runbook's
    "NetworkPolicy and AuthorizationPolicy pattern" a meshed workload gets no
    NetworkPolicy: its AuthorizationPolicy with source principals and
    destination ports is the only access policy. For meshed HBONE traffic
    Calico sees only the outer TCP `15008` — never the inner workload port or
    the identity — so a NetworkPolicy rule must never pair an inner app port
    with `15008` for meshed sources (that fails open if ztunnel capture is
    lost). NetworkPolicy remains only for (a) unmeshed workloads, (b)
    transitional meshed workloads with an unmeshed PodCIDR `ipBlock` caller
    where the source selector narrows the port (then allow only outer `15008`
    from source-specific meshed peers, plus link-local `169.254.7.127/32` on
    probe ports, with inner ports only for the unmeshed source), and (c)
    `bypass-inbound-capture` boundary workloads. Record which layer denied a
    flow (ztunnel policy log vs Calico) rather than assuming. Kubelet probes
    are SNATed to `169.254.7.127/32`, which a remaining NetworkPolicy must
    allow.
  - For Calico, the CNI chart README mentions `workloadSourceSpoofing: Any`,
    but Calico only applies spoofing to pods carrying the
    `cni.projectcalico.org/allowedSourcePrefixes` annotation. Istio 1.32.2
    in-pod redirection does not add that annotation to ztunnel or workloads;
    PR 3 and PR 5 verify whether any enrollment annotation is actually needed
    before enabling the Felix gate.
  - No Gateway API CRDs are installed; none are needed for L4 ztunnel
    policies. They will be a prerequisite only when adding a waypoint/L7.

## Approaches considered

| Approach | Summary | Trade-offs | Decision |
|---|---|---|---|
| **A. Four upstream Helm-source ArgoCD Applications** (`base`, `istiod`, `cni`, `ztunnel`) | Matches the official ambient Helm guide and repo convention; separate release lifecycle; base app can disable prune; Renovate rule keeps all four versions aligned. | Four Application files and values blocks; sync-wave ordering matters; `base` CRDs must be protected. | **Chosen** |
| B. Single `istio/ambient` umbrella Helm chart | Chart exists at 1.32.2 and bundles base/cni/istiod/ztunnel. | Not the documented install path; one release couples CRDs, control plane, and data plane; harder to protect CRDs from prune and to stage upgrades; component values nested under subchart keys. | Rejected (less operational control) |
| C. Vendor charts via vendir + kustomize | Same pattern as Contour/CNPG. | Repo convention keeps Helm charts as ArgoCD Helm-source apps; vendir is for non-chart upstream manifests; unnecessary maintenance. | Rejected |
| D. Tigera operator `Istio` CR | Calico operator already owns an `istios.operator.tigera.io` CRD. | Tech preview, bundles Istio 1.29.10 (past EOL), enhanced ztunnel breaks waypoints; observed no `Istio` CR today. | Rejected |
| **Pod-level enrollment of Envoy, authz, and Vikunja** | Labels only the 5 Envoy DaemonSet pods, 2 authz pods, and 1 Vikunja pod. | Must edit each workload's pod template; three targeted rollouts. | **Chosen** |
| Namespace-level enrollment (`projectcontour`, `default`) | One namespace label per phase. | Enrolls Contour controller, OTel collector, and every `default` pod; huge blast radius and many NetworkPolicy/probe surprises. | Rejected |
| Sidecar mode | Injects Envoy per pod. | User chose ambient; sidecars into stateful pods require restarts and a different migration path. | Rejected |
| **Vikunja option A: preserve 5001, enroll Vikunja** | Allow Envoy→authz:5000 and Vikunja→authz:5001; enroll Vikunja with dedicated SA. | Vikunja pod joins mesh; needs one extra phase and SA. | **Chosen by user** |
| Vikunja option B: block 5001 | Literal only Contour on all ports. | Breaks Vikunja OIDC federation/logins. | Rejected |
| Vikunja option C: route Vikunja OP through Contour | All authz traffic source = Envoy. | New route/auth path; invasive; out of scope. | Rejected |

## Decisions

| Area | Choice |
|---|---|
| Namespace | New root manifest `namespace.istio.yaml` (`name: istio-system`, label `kubernetes.io/metadata.name: istio-system`, sync-wave `-11`). No `CreateNamespace` on the apps. |
| Chart source & version | `repoURL: https://blob.istio.io/istio-release/charts`, `targetRevision: 1.32.2` on all four apps; release names `istio-base`, `istiod`, `istio-cni`, `ztunnel`. |
| ArgoCD ordering | Annotations on the four Application resources: base `-10`, istiod `-9`, cni `-8`, ztunnel `-7` (after namespace `-11`). Standard syncOptions (`PruneLast=true`, `ServerSideApply=true`, `RespectIgnoreDifferences=true`) and the repo's standard retry block. Sync waves order root-app resource application but do not by themselves prove CRD establishment; live verification must confirm CRDs exist and all four apps are Synced/Healthy before any enrollment. |
| Webhook drift | `istiod` patches its admission webhooks at runtime (`caBundle` and initial `failurePolicy: Ignore` → `Fail`). Add `ignoreDifferences` for `ValidatingWebhookConfiguration` and `MutatingWebhookConfiguration` in `application.istio-base.yaml` and `application.istiod.yaml` so `selfHeal` does not revert the live webhook state. |
| CRD protection | `application.istio-base.yaml` sets `syncPolicy.automated.prune: false` (matching `application.crds.yaml`) **and omits the ArgoCD `resources-finalizer.argocd.argoproj.io` finalizer**, because the finalizer deletes the base app's CRDs on Application deletion despite `prune: false`. Reverting the root app leaves base-owned resources orphaned: 15 Istio CRDs, `ServiceAccount/istio-reader-service-account`, and `ValidatingWebhookConfiguration/istiod-default-validator`. Because that webhook becomes fail-closed, full uninstall and rollback must explicitly delete `istiod-default-validator` after removing the base app (and before deleting istiod/namespace/CRDs) and verify no Istio webhook points at a deleted service; manual CRD deletion only after every enrolled workload is unenrolled (reverse PR 6→5→4→3→2→1). |
| Base values | None beyond chart defaults (`enableCRDTemplates: true` means base owns the 15 Istio CRDs as regular managed resources: 2 extensions, 9 networking, 3 security, 1 telemetry). |
| istiod values | `profile: ambient`, `autoscaleEnabled: false`, `replicaCount: 2`, resources as above; `global.istioNamespace` is already `istio-system` by default. |
| CNI values | `profile: ambient`, `cniConfFileName: 10-calico.conflist` (confirmed live), resources as above; `chained: true` default, `provider: default`, CNI dirs default (`/opt/cni/bin`, `/etc/cni/net.d`). |
| ztunnel values | No profile (chart has no profile need; official guide passes none); resources as above; defaults tolerate all nodes. |
| Calico source spoofing | **Not changed in PR 1.** Calico `workloadSourceSpoofing` defaults to `Disabled`; upstream's CNI README asks for `Any`, but Calico applies it only to pods carrying `cni.projectcalico.org/allowedSourcePrefixes`, and Istio 1.32.2 in-pod redirection adds no such annotation to ztunnel or workloads. Enabling `Any` now would exempt no pod and would let any pod author who can set the annotation bypass RPF. PR 3 and PR 5 check enrolled pod annotations and RPF/HBONE behavior; only if RPF actually blocks traffic, add both `workloadSourceSpoofing: Any` to `FelixConfiguration/default` and the narrow PodCIDR prefix (`192.168.224.0/20`) to the destination pods needing it (not `0.0.0.0/0`), then record an admission-restriction follow-up for the annotation. |
| Images | Upstream chart defaults; rendered refs expected `docker.io/istio/pilot:1.32.2-distroless`, `docker.io/istio/install-cni:1.32.2-distroless`, `docker.io/istio/ztunnel:1.32.2`. No compose mirror override. |
| Gateway API | Deferred; no CRDs installed; no waypoint/gateway chart. |
| Renovate | Add `packageRules` entries grouping the four chart Applications (`matchManagers: ["argocd"]`, `matchFileNames: [...]`, `groupName: "istio"`) so chart versions stay in lockstep, with `matchUpdateTypes: ["patch"]` labeled `istio-patch` and `matchUpdateTypes: ["minor", "major"]` labeled `istio-minor`. Add `-label=istio-minor` to `.mergify.yml`'s Renovate queue rule so patch updates still auto-queue but minor/major updates require a human merge (mixed grouped PRs get both labels and are excluded). |
| Enrollment labels | Pod-level `istio.io/dataplane-mode: ambient` on: Envoy DaemonSet pod template (`vendored/contour/patch-envoy-daemonset.yaml`), `python-envoy-authz` Deployment template (`python-envoy-authz.yaml`), Vikunja pod template via chart `vikunja.podLabels` (`application.vikunja.yaml`). No namespace labels. (Current state: pod-level staged rollout is still the cluster state; the runbook's enrollment target is the namespace, deferred per runbook pattern rule 6 until every pod in the namespace has its own ALLOW policy.) |
| Envoy ingress capture | Add `ambient.istio.io/bypass-inbound-capture: "true"` to the Envoy pod template in PR 2 (Istio Alpha annotation intended for boundary ingress controllers). External `envoy-lb` inbound goes directly to Envoy without ztunnel inbound capture, outside Istio mTLS; outbound to enrolled destinations (authz) remains ambient/HBONE with SA `envoy`, while destinations not yet enrolled pass through unmeshed. No restrictive AuthorizationPolicy is added on Envoy ingress; post-rollout (#1833–#1835), Envoy carries the one-empty-rule `AuthorizationPolicy/projectcontour/envoy-allow-all` required under the mesh-wide default deny (its inbound HBONE from meshed callers is still ztunnel-checked), and no namespace-wide `PeerAuthentication: STRICT` is set. Verify external traffic, client-cert routes, Vikunja OIDC login, and ztunnel outbound behavior; ztunnel resource limits stay at requests `50m`/`128Mi`, limits `500m`/`512Mi` for now, with large-transfer observation and ztunnel DaemonSet availability alerting recorded as a follow-up. |
| ServiceAccounts | Existing `projectcontour/envoy` unchanged (automount already false). Add `default/vikunja` SA in `vikunja.yaml` and set chart `vikunja.serviceAccount.name: vikunja` + `create: false` + `automountServiceAccountToken: false` in PR 3 (Vikunja enrollment). Add `projectcontour/python-envoy-authz` SA and set Deployment `serviceAccountName` in PR 5 (authz enrollment; automount stays false). |
| Authz NetworkPolicy | Keep existing source selectors; add TCP `15008` to the Envoy rule's ports (`5000`, `15008`) and to the Vikunja rule's ports (`5001`, `15008`) rather than adding an open `from`-less rule; add an ingress rule from `ipBlock 169.254.7.127/32` for kubelet probes. Applied in PR 5 (authz enrollment). IPv4 only (cluster is IPv4 single-stack). (Historical: these `15008`/link-local additions were made at enrollment, then the entire NetworkPolicy was removed by #1835 once Envoy and Vikunja were both meshed; authz has no NetworkPolicy today — its AuthorizationPolicy is its only ingress layer.) |
| Vikunja NetworkPolicy | Keep existing source selectors; add TCP `15008` to the Envoy rule and authz rule ports alongside `3456`; add `169.254.7.127/32` ipBlock rule for probes. Applied in PR 3 (Vikunja enrollment). (Historical: the NetworkPolicy was removed by #1835 once every caller was meshed; Vikunja has no NetworkPolicy today — its AuthorizationPolicy is its only ingress layer.) |
| Vikunja AuthorizationPolicy | `AuthorizationPolicy/vikunja-allow` in `default`, selector labels `app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja`, action `ALLOW`, two rules on port `3456`: principals `cluster.local/ns/projectcontour/sa/envoy` and `cluster.local/ns/projectcontour/sa/python-envoy-authz`. Added in PR 6 after both callers are already enrolled, so it is enforced immediately; includes both existing callers because dropping either would break an existing path. File: `istio-authorizationpolicy-vikunja.yaml`. |
| Authz AuthorizationPolicy | `AuthorizationPolicy/python-envoy-authz-allow` in `projectcontour`, selector `app: python-envoy-authz`, action `ALLOW`, two rules: source principal `cluster.local/ns/projectcontour/sa/envoy` → port `5000`; source principal `cluster.local/ns/default/sa/vikunja` → port `5001`. Pre-staged in PR 4 while authz is still unmeshed (inert), then enforced as soon as PR 5 enrolls authz with both sources already meshed. File: `istio-authorizationpolicy-python-envoy-authz.yaml`. |
| No STRICT PeerAuthentication | Do not add PeerAuthentication in this work. The two ALLOW policies above reject plaintext/no-identity; Envoy ingress from `envoy-lb` must stay PERMISSIVE. |
| NetworkPolicy/AuthorizationPolicy pattern | Post-rollout (PRs #1832–#1835), the cluster follows the runbook "NetworkPolicy and AuthorizationPolicy pattern" with the mesh-wide default deny live: one policy layer per workload; a meshed workload gets an ALLOW AuthorizationPolicy with source principals and destination ports and no NetworkPolicy; NetworkPolicy remains only for unmeshed workloads, transitional meshed workloads with an unmeshed PodCIDR `ipBlock` caller (source selector narrows the port; allow only outer `15008` from source-specific meshed peers plus link-local probes), and `bypass-inbound-capture` boundary workloads. Removing a sole ALLOW policy is fail-closed; removing `allow-nothing` restores default-allow. See "Policy selection guidance" in `docs/istio-ambient-runbook.md`. |
| Safe phase ordering | Once a source and destination are both ambient, HBONE arrives on `15008` and Calico can no longer enforce the inner `5000`/`5001` split. Therefore PR 2 enrolls Envoy only, PR 3 enrolls Vikunja while authz remains unmeshed (Calico still guards both ports), PR 4 pre-stages the complete authz `ALLOW` policy with both peer rules (inert because authz is unmeshed), PR 5 enrolls authz so the policy becomes active immediately with both allowed sources already meshed, and PR 6 adds the Vikunja policy after both callers are meshed. This closes the interim cross-port gap without splitting an `ALLOW` policy across PRs or adding a temporary broad allow. (Post-rollout note: the later NetworkPolicy removals in #1835 leave the AuthorizationPolicy as the sole ingress layer for both workloads, with mesh-wide default deny enforcing the rest.) |
| Validation | CI: `.ci/validate.sh`, `.ci/validate-helm.sh`, `.ci/validate-pluto.sh`, `jq empty renovate.json`. Live per-PR checks below, including negative tests that non-allowed identities/plaintext are denied once the policies are active (PR 5 and PR 6). |
| Rollback | Strict reverse order: PR 6 → PR 5 → PR 4 → PR 3 → PR 2 → PR 1. Never revert an earlier PR while a later one is live; reverting an earlier phase removes identities or allowances that later ALLOW policies/routes depend on. **Under the live mesh-wide default deny (`AuthorizationPolicy/allow-nothing` in `istio-system`), removing a workload's sole ALLOW policy while it remains enrolled denies all its captured inbound traffic (fail-closed), it does not restore default-allow**; unmesh the workload first (ambient label/annotation removal plus rollout) before deleting its sole ALLOW policy. Removing `allow-nothing` itself restores default-allow for enrolled workloads without their own ALLOW policy (a security relaxation). For enrollment rollbacks, remove the ambient label/annotation (and SA reference if changing) first and wait for the workload rollout to finish, then remove any dedicated SA; the historical `15008`/link-local NetworkPolicy removal step applied only while those NetworkPolicies existed — Vikunja and authz have no NetworkPolicy today (#1835), so there is nothing to remove. A single combined revert removes those allowances while old ambient pods may still be serving. For full uninstall: unenroll all pods in reverse order (PR 5 authz, PR 3 Vikunja, PR 2 Envoy), remove child Applications (disable root-app selfHeal/auto-sync first if doing an emergency manual teardown), delete orphaned `ValidatingWebhookConfiguration/istiod-default-validator` before deleting istiod/namespace/CRDs, and recover stale CNI entries on any node before removing `/opt/cni/bin/istio-cni`. Base CRDs remain orphaned until manually deleted after unenrollment. |

## Rollout phases (one PR per phase)

Each phase is a separate branch/PR based on current `origin/main` and must be
green on CI before merge. No phase should be combined with another.

**Historical note (post-rollout reconciliation):** the phase details below
record what was actually executed and are kept as the audit trail. Where the
post-rollout reconciliation section above applies, it supersedes the phase
text: the Vikunja/authz NetworkPolicies no longer exist (#1835), removing a
sole ALLOW policy now denies captured inbound traffic (fail-closed) rather
than restoring default-allow, and `envoy-allow-all` plus the mesh-wide
default deny are live.

### PR 1 — Deploy Istio ambient (nothing enrolled)

**Files:**

- Create: `namespace.istio.yaml`
- Create: `application.istio-base.yaml`
- Create: `application.istiod.yaml`
- Create: `application.istio-cni.yaml`
- Create: `application.istio-ztunnel.yaml`
- Modify: `renovate.json` (Istio chart group + patch/minor labels)
- Modify: `.mergify.yml` (exclude `istio-minor` from Renovate auto-queue)

**Verification:**

- CI validation scripts pass; `jq empty renovate.json`; `.mergify.yml` parses and excludes `-label=istio-minor` while patch PRs remain queueable.
- ArgoCD child apps `istio-base`, `istiod`, `istio-cni`, `ztunnel` are
  Synced/Healthy; the base app has automated prune disabled and no ArgoCD
  resources finalizer; `ignoreDifferences` keep runtime-patched webhook
  `caBundle`/`failurePolicy` from drifting under selfHeal.
- `istio-system`: istiod has 2 ready replicas; `istio-cni-node` and `ztunnel`
  DaemonSets are ready on all 8 nodes; pods do not crash-loop.
- The base chart's exact 15 CRDs exist and are `Established=True`
  (2 extensions, 9 networking, 3 security, 1 telemetry; compared against the
  pinned chart's list), and `security.istio.io/v1 AuthorizationPolicy` is
  served. Sync waves alone do not prove CRD establishment; confirm the CRDs
  and all child apps are Synced before enrollment.
- Webhook checks after istiod is ready (and again after ~10 minutes):
  `istiod-default-validator` and `istio-validator-istio-system` have
  `failurePolicy: Fail` and a non-empty `caBundle`;
  `istio-sidecar-injector` has a non-empty `caBundle`; the apps remain
  Synced.
- No workload is enrolled: no pods/namespaces have label
  `istio.io/dataplane-mode=ambient`; existing pods were not restarted by this
  PR; HTTPProxy statuses are unchanged/valid compared with the baseline
  captured before PR 1.
- Create a temporary non-ambient smoke DaemonSet with a unique label (never
  matching a Service selector or existing NetworkPolicy selector, tolerating
  all taints) and confirm fresh pod creation, DNS, and HTTP to an
  unrestricted Service work on **all 8 nodes**, not just one worker; delete
  it afterward. Inspect CNI and ztunnel logs on every pod (not a sample).
- Existing user traffic still works: a certless request to a Contour mTLS
  route (e.g. `curl -sk -o /dev/null -w '%{http_code}' https://vikunja.apps.somemissing.info/`) still returns the expected `403` ext_authz denial
  (`x-envoy-response-flags: UAEX`, body `{"error": "Unauthorized"}`, authz logs `Denied`).
- Pre-enforcement caller inventory run (repo including `vendored/` and rendered
  manifests) and compared with the matrix before any enrollment; record the
  actual callers.

**Rollback:** revert PR 1 only after any later phases are reverted (strict
reverse order PR 6→5→4→3→2→1). Confirm child apps and pods are removed. The
base app has prune disabled and no finalizer, so its 15 CRDs, reader SA, and
`ValidatingWebhookConfiguration/istiod-default-validator` remain orphaned on
Application deletion; delete `istiod-default-validator` before deleting the
istiod namespace/CRDs (or immediately after base deletion if istiod is already
gone) and verify no Istio webhook references a deleted service. For an
emergency manual teardown, disable root-app auto-sync/selfHeal first so the
root app does not recreate deleted child Applications; normal rollback is a
Git revert. Let the `istio-cni-node` DaemonSet terminate gracefully so each
pod removes `istio-cni` from `/etc/cni/net.d/10-calico.conflist` and removes
`/opt/cni/bin/istio-cni`; if a node is left with a stale `istio-cni` plugin
entry or missing binary, remove the plugin entry from `10-calico.conflist`
(never delete the Calico plugin) before removing the binary by hand. After
rollback, verify fresh pod creation/DNS/HTTP on every node.

### PR 2 — Enroll Envoy DaemonSet only

**Files:**

- Modify: `vendored/contour/patch-envoy-daemonset.yaml` (pod ambient label + `ambient.istio.io/bypass-inbound-capture: "true"` annotation)

**Scope note:** enroll only the Envoy DaemonSet pods. `python-envoy-authz`,
Vikunja, the Contour controller Deployment (xDS server), the projectcontour
OTel collector, and every other pod stay out of mesh. Leaving authz unmeshed
preserves Calico's port-level `5000`/`5001` separation while Envoy begins using
ambient outbound.

**Verification:**

- `kubectl kustomize vendored/contour` includes the ambient label and
  `ambient.istio.io/bypass-inbound-capture: "true"` annotation; ArgoCD
  `contour` app and root app are Synced/Healthy.
- Envoy rollout completes with `maxUnavailable: 0`; all 5 Envoy pods are
  Ready, have `istio.io/dataplane-mode=ambient`, and carry the bypass
  annotation. No other workload is enrolled: authz pods remain on the default
  SA without the ambient label, and Vikunja remains unenrolled.
- No NetworkPolicy or ServiceAccount changes are made in this PR; existing
  Calico rules and both authz/service ports stay unchanged.
- No `AuthorizationPolicy` exists yet; traffic still works:
  - certless `https://vikunja.apps.somemissing.info/` returns `403` with
    `x-envoy-response-flags: UAEX` (expected ext_authz denial; reachability
    only; Envoy→authz is still unmeshed/plaintext in this PR, so do not claim
    HBONE to authz yet);
  - a normal HTTPProxy route to an unmeshed backend still succeeds (Envoy→
    unmeshed path, including a backend with a Calico NetworkPolicy, e.g.
    `https://sleep.apps.somemissing.info/` with a valid client certificate);
  - Vikunja OIDC login/federation still works (Vikunja→authz remains
    plaintext and Calico still enforces `5001`);
  - Envoy's connection to Contour xDS on `8001` and tracing to the
    projectcontour collector continue without errors.
- Explicit ztunnel evidence: inspect one ztunnel pod's admin `config_dump`
  (port-forward to port `15000`, selecting only `workloads[]` rows; never
  print the whole dump because it includes certificates). The ztunnel
  workload store holds XDS workloads cluster-wide, so this one dump should
  list all enrolled workloads; confirm all 5 Envoy pods are present with
  `protocol: HBONE` and `serviceAccount: envoy`, and confirm authz/Vikunja
  are not present as HBONE workloads. If a single dump does not show all
  workloads, repeat on the ztunnel pod on each node hosting an Envoy pod
  before concluding enrollment failed. Do not infer HBONE to authz from a
  `403` in this PR.
- Envoy pods have `ambient.istio.io/bypass-inbound-capture: "true"` on the
  pod template and live pods; external client-cert traffic through
  `envoy-lb` still works (outside Istio mTLS), while Envoy outbound to
  already-enrolled destinations would use SA `envoy`.
- ztunnel DaemonSet is Ready on all 8 nodes; record ztunnel CPU/memory use
  during a large transfer/websocket through Envoy and confirm pods do not
  restart or throttle abnormally (limits stay at `500m`/`512Mi` for now).
- Optional negative check: confirm a new pod in `default` is not enrolled.
- Temporary probes that reuse a workload/Service selector label must run as
  short-lived owner-controlled Jobs (never bare Pods that controllers such
  as the Envoy DaemonSet could adopt), with a never-true `readinessGates`
  condition so they never become a Service endpoint,
  `automountServiceAccountToken: false`, a bounded deadline, and explicit
  cleanup; verify production controllers remain unchanged. Never print real
  certs, keys, or tokens.
- **No interim port-isolation gap in this PR:** authz is still unmeshed, so
  Calico continues to enforce `5000` (Envoy) versus `5001` (Vikunja). Keep
  authz unmeshed until PR 5.

**Rollback:** revert PR 2 only in strict reverse order (after PR 6→5→4→3 are
reverted). Remove the Envoy ambient label and bypass annotation and wait for
the Envoy DaemonSet rollout (maxUnavailable 0) to finish with unenrolled
pods; no ServiceAccount or NetworkPolicy changes were made. Confirm all 5
Envoy pods are Ready and external traffic still works. Do not revert PR 2
while any later phase is live.

### PR 3 — Enroll Vikunja pods

**Files:**

- Modify: `vikunja.yaml` (add `ServiceAccount/vikunja`; add `15008` to the
  existing source-specific NetworkPolicy rules + link-local allowance)
- Modify: `application.vikunja.yaml` (chart values:
  `vikunja.podLabels."istio.io/dataplane-mode": ambient`,
  `vikunja.serviceAccount.name: vikunja`, `create: false`,
  `vikunja.automountServiceAccountToken: false`)

**Scope note:** Envoy is already ambient from PR 2; `python-envoy-authz`
remains unmeshed. No `AuthorizationPolicy` is added in this PR (PR 6 adds
`vikunja-allow` after both callers are enrolled).

**Verification:**

- Vikunja pod rolls out with `serviceAccountName: vikunja`, automount off,
  ambient label, and becomes Ready (HTTP probes pass through the new
  link-local NetworkPolicy allowance).
- `vikunja` NetworkPolicy assertion: `15008` appears only in the existing
  Envoy-source rule and authz-source rule alongside `3456`, plus a separate
  `169.254.7.127/32` ingress rule for probes; no open `from`-less `15008`
  rule exists.
- Check enrolled pods for `cni.projectcalico.org/allowedSourcePrefixes` and
  confirm HBONE traffic is not dropped by RPF; if it is, add both the Felix
  gate and the narrow PodCIDR prefix as described in the Calico source
  spoofing note, and record the admission-restriction follow-up.
- Envoy→Vikunja HTTPProxy path works: certless request returns `403` with
  `x-envoy-response-flags: UAEX` (expected ext_authz denial; not
  `401`/`502`/timeout); valid client-cert access still works. Explicit
  ztunnel evidence: ztunnel config dump shows the Vikunja workload with
  `protocol: HBONE` and `serviceAccount: vikunja`, and access logs show
  Envoy `envoy` identity → Vikunja `vikunja` identity on port `3456`.
- `python-envoy-authz` → Vikunja: authz is still unmeshed, so this remains
  plaintext; OIDC login/federation succeeds and authz logs show no errors for
  federation/refresh calls to `http://vikunja.default.svc.cluster.local`.
- Vikunja → authz:5001 and Vikunja → Postgres `default-rw:5432` continue to
  work: OIDC login and an authenticated, DB-backed Vikunja API call (e.g.
  `/api/v1/projects` with a user token) succeed; `/api/v1/info` alone is not
  proof of Postgres connectivity (`verify-full` TLS).
- Port separation still enforced by Calico while authz is unmeshed: assert
  that the authz NetworkPolicy still contains only the Envoy-source `5000`
  rule and Vikunja-source `5001` rule (no `15008` yet) and that authz pods
  remain unenrolled; PR 5 adds `15008` only after the pre-staged ALLOW policy
  is in place.
- Other Contour routes (e.g. `sleep.apps.somemissing.info` with a valid
  client certificate) remain healthy; ztunnel DaemonSet is Ready on all 8
  nodes.
- Temporary probes that reuse a workload/Service selector label must run as
  short-lived Job-owned Jobs with a never-true `readinessGates` condition,
  `automountServiceAccountToken: false`, a bounded deadline, and explicit
  cleanup; verify production controllers remain unchanged. Never print real
  certs, keys, or tokens.

**Rollback:** revert PR 3 only after PR 6→5→4 are reverted. Remove Vikunja's
ambient label and dedicated SA reference first and wait for the replacement
pod to be Ready and out of mesh; then remove the `15008`/link-local
NetworkPolicy additions; then delete the `vikunja` SA after the rollout.
Vikunja returns to the default SA and the original NetworkPolicy. Reverting
PR 3 while PR 6 is live would make Vikunja's policy unsafe to remove and
would break callers; do not do it out of order.

### PR 4 — Pre-stage python-envoy-authz AuthorizationPolicy

**Files:**

- Create: `istio-authorizationpolicy-python-envoy-authz.yaml`

**Rule:** as recorded in the Decisions table: allow `projectcontour/envoy`
→ port `5000`, and `default/vikunja` → port `5001`, nothing else.
`python-envoy-authz` is still unmeshed, so this policy is inert until PR 5;
Envoy and Vikunja are already enrolled with their dedicated SAs, so when
PR 5 enrolls authz the policy becomes active immediately with both allowed
sources matching.

**Verification:**

- ArgoCD applies the `AuthorizationPolicy` in `projectcontour`; schema
  validation passes; exact assertion of the two principal→port tuples (no
  broader rules).
- Authz pods remain unenrolled (no ambient label, default SA); traffic is
  unchanged: certless Vikunja route returns `403` with
  `x-envoy-response-flags: UAEX`, valid client-cert route works, OIDC login
  works, authz probes pass. ztunnel must not show authz as
  an HBONE workload yet; the policy has no effect because the destination is
  not ambient.
- Re-run the caller inventory before PR 5; no unexpected caller of authz
  `:5000`/`:5001` may remain, because it would be denied once authz enrolls.

**Rollback:** revert PR 4 only after PR 5 is reverted; while authz is
unmeshed the revert is a no-op. Removing this sole ALLOW policy while an
ambient authz is live **denies all captured authz inbound traffic
(fail-closed)** under the mesh-wide default deny; it does not restore
default-allow. Unmesh authz (remove the ambient label and roll out) before
deleting the policy; removing `allow-nothing` itself is what restores
default-allow (a security relaxation).

### PR 5 — Enroll python-envoy-authz pods

**Files:**

- Modify: `python-envoy-authz.yaml` (add `ServiceAccount/python-envoy-authz`;
  set Deployment `serviceAccountName`; add pod ambient label; add TCP `15008`
  to the existing Envoy and Vikunja NetworkPolicy rules + link-local allowance)
- Policy file from PR 4 is unchanged.

**Scope note:** both sources (Envoy from PR 2 and Vikunja from PR 3) are
already ambient, and the complete authz ALLOW policy is already staged from
PR 4. Enrolling authz therefore activates identity enforcement immediately
with no window where one peer rule is missing.

**Verification:**

- Both authz pods roll out with `serviceAccountName: python-envoy-authz`,
  automount off, ambient label, and are individually `1/1` Ready (Deployment
  `2/2`); startup/liveness/readiness probes pass via the link-local
  NetworkPolicy allowance.
- `python-envoy-authz` NetworkPolicy assertion: `15008` is added only to the
  existing Envoy-source rule (ports `5000`, `15008`) and Vikunja-source rule
  (ports `5001`, `15008`), plus the separate `169.254.7.127/32` ingress rule;
  no open `from`-less `15008` rule exists.
- Policy is active once the new authz pods are ambient; check the policy
  exists, selects `app: python-envoy-authz`, and has both peer rules.
- Check enrolled pods for `cni.projectcalico.org/allowedSourcePrefixes` and
  confirm HBONE traffic is not dropped by RPF; if it is, add both the Felix
  gate and the narrow PodCIDR prefix as described in the Calico source
  spoofing note, and record the admission-restriction follow-up.
- Positive ext_authz: certless request to
  `https://vikunja.apps.somemissing.info/` returns `403` with
  `x-envoy-response-flags: UAEX` from `python-envoy-authz` (not
  `401`/`502`/timeout); a valid client-cert request works end to end. ztunnel evidence must show Envoy `envoy` identity → authz
  `python-envoy-authz` identity over HBONE port `5000`.
- Positive Envoy identity on `5000`: a Job-owned ambient probe in
  `projectcontour` with label `app=envoy`, SA `envoy`, automount off,
  never-ready readinessGate, and the authz CA cert mounted read-only runs
  `grpc_health_probe -addr=<authz-pod-ip>:5000 -tls
  -tls-ca-cert=/var/lib/tls/ca.crt -tls-server-name=python-envoy-authz` and
  succeeds (same TLS gRPC protocol as the negative tests).
- Positive Vikunja OP: OIDC login flow works; from a Job-owned ambient probe
  with SA `vikunja`, matching Vikunja labels, automount off, bounded
  deadline, and a never-true readinessGate,
  `https://python-envoy-authz.projectcontour:5001/healthz` returns `200`.
  ztunnel logs must show Vikunja identity → authz identity on port `5001`.
- Positive authz→Vikunja: both are now ambient; federation/refresh calls
  succeed and ztunnel logs show authz `python-envoy-authz` identity → Vikunja
  `vikunja` identity on port `3456`.
- Positive probes: `kubectl rollout restart
  deployment/python-envoy-authz` replaces the Deployment's pods; confirm
  both new pods are individually `1/1` Ready (Deployment `2/2`) and startup
  probes pass via the link-local SNAT exemption.
- Negative identity: Job-owned ambient probes must carry labels admitted by
  the existing Calico source rules, with a never-true readinessGate,
  automount off, bounded deadline, and the wrong SA/port:
  - Envoy-labeled probe with `default` SA fails on `:5000` (TLS gRPC
    probe); ztunnel logs show the authz destination identity and the policy
    denial text `allow policies exist, but none allowed` (or equivalent).
  - Vikunja-labeled probe with `default` SA fails on `:5001`.
  - Envoy-labeled probe with SA `envoy` fails on `:5001` (cross-port).
  - Vikunja-labeled probe with SA `vikunja` fails on `:5000` (cross-port;
    test the pod IP port `5000`, not a nonexistent Service port).
  - Non-ambient plaintext probes with Envoy labels on `:5000` and Vikunja
    labels on `:5001` (ports Calico admits for those labels) are denied by
    the ALLOW policy for missing identity.
  - Confirm ztunnel policy-denied evidence in logs where available; do not
    rely on a client-side TCP connect timeout because ambient outbound accepts
    local TCP before the upstream policy check. Record which layer denied
    each negative probe (ztunnel policy log text and, if available, Calico
    policy counters/observations) rather than assuming which layer saw
    HBONE; treat Calico as defense-in-depth for non-meshed/plaintext traffic
    unless PR 5/PR 6 evidence confirms its role for HBONE. If any negative probe
    unexpectedly succeeds, stop and investigate before proceeding; do not
    remove the policy as a mitigation, because removing the sole ALLOW policy
    while authz is enrolled denies its captured inbound traffic (fail-closed)
    under the mesh-wide default deny.
- Other HTTPProxy routes remain healthy (`kubectl get httpproxy -A` statuses
  stay valid; spot-check an existing route with a valid client certificate
  where available), and no unrelated pods are disrupted.

**Rollback:** revert PR 5 only after PR 6 is reverted. Remove the authz
ambient label and dedicated SA reference first and wait for both authz pods
to roll out out of mesh (existing plaintext `5000`/`5001` Calico rules keep
Envoy and Vikunja working; the PR 4 policy becomes inert); then remove the
`15008`/link-local NetworkPolicy additions; then delete the
`python-envoy-authz` SA after the rollout. If reverting an ambient authz
identity while the policy is still present, removal of all ambient pods makes
it inert again; removing the policy itself later is then a no-op for the
unmeshed workload (removing `allow-nothing` is what restores default-allow,
a security relaxation).

### PR 6 — Add Vikunja AuthorizationPolicy

**Files:**

- Create: `istio-authorizationpolicy-vikunja.yaml`

**Rule:** as recorded in the Decisions table: allow `projectcontour/envoy`
and `projectcontour/python-envoy-authz` principals to Vikunja port `3456`,
nothing else. Both callers are already ambient and Calico's `15008` ingress
rules already admit their labels, so this policy is enforced immediately.

**Verification:**

- ArgoCD applies the `AuthorizationPolicy` in `default`; schema validation
  passes; exact assertion of both principal→port tuples and selector labels
  `app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja`.
- Positive Envoy→Vikunja HTTPProxy path: certless request returns `403` with
  `x-envoy-response-flags: UAEX` (expected ext_authz denial; not
  `401`/`502`/timeout); valid client-cert access still works; ztunnel logs
  show Envoy identity → Vikunja identity on port `3456`.
- Positive authz→Vikunja: OIDC login/federation succeeds; from a short-lived
  Job-owned ambient probe with the `python-envoy-authz` SA and matching
  `app: python-envoy-authz` label (never-true readinessGate, automount off,
  bounded deadline), an HTTP request to
  `http://vikunja.default.svc.cluster.local/api/v1/info` succeeds. Confirm
  ztunnel logs show authz identity → Vikunja identity on port `3456`.
- Vikunja→authz:5001 and Vikunja→Postgres `default-rw:5432` continue to
  work: OIDC login and an authenticated, DB-backed Vikunja API call (e.g.
  `/api/v1/projects` with a user token) succeed; `/api/v1/info` alone is not
  proof of Postgres connectivity (`verify-full` TLS).
- Negative identity/plaintext: a Job-owned ambient probe carrying
  Calico-admitted authz labels (`app: python-envoy-authz`) but the `default`
  SA cannot reach Vikunja `:3456`; similarly an Envoy-labeled probe with the
  `default` SA is denied; a non-ambient probe with authz labels is denied by
  the ALLOW policy for missing identity. Confirm ztunnel policy-denied
  evidence (`allow policies exist, but none allowed`) where available; direct
  non-Envoy/non-authz ingress remains blocked by Calico. If any negative test
  unexpectedly succeeds, stop and investigate; removing the sole ALLOW policy
  while Vikunja remains enrolled denies its captured inbound traffic
  (fail-closed) rather than restoring default-allow.
- Vikunja and authz pods remain Ready (probes pass), HTTPProxy statuses are
  healthy, and other Contour routes remain healthy.
- Temporary probes that reuse a workload/Service selector label must run as
  Job-owned Jobs with a never-true `readinessGates` condition,
  `automountServiceAccountToken: false`, a bounded deadline, and explicit
  cleanup; verify production controllers remain unchanged. Never print real
  certs, keys, or tokens.

**Rollback:** revert PR 6 first. Under the live mesh-wide default deny,
removing the sole Vikunja ALLOW policy while Vikunja remains enrolled denies
all its captured inbound traffic (fail-closed, not a relaxation); unmesh
Vikunja (ambient label removal plus rollout) before deleting the policy if
default-allow behavior is wanted. Vikunja no longer has a NetworkPolicy
(#1835), so no Calico rule restricts its ingress after that; Envoy/authz
remain enrolled. Continue strict reverse order PR 5 → 4 → 3 → 2 → 1 only
after PR 6 is reverted.

### PR 7 — Audit Vikunja stack for additional AuthorizationPolicies

**Task:** audit all components/pods in the Vikunja stack and record findings
in the PR description and the durable runbook `docs/istio-ambient-runbook.md`.
Run the same caller inventory **before** enforcing the AuthorizationPolicies
(at latest PR 1/PR 2 and again in PR 4) so an unexpected caller is found
before it is blocked, then repeat it here with observed traffic and deny
logs.

**Known matrix to verify:**

| Source | Destination | Port | Enforcement needed now |
|---|---|---|---|
| Envoy (`projectcontour/envoy`) | Vikunja | 3456 | Already in PR 6 policy |
| `python-envoy-authz` (`projectcontour/python-envoy-authz`) | Vikunja | 3456 | Already in PR 6 policy |
| Vikunja (`default/vikunja`) | `python-envoy-authz` | 5001 | Already in PR 4 policy (active from PR 5) |
| Envoy (`projectcontour/envoy`) | `python-envoy-authz` | 5000 | Already in PR 4 policy (active from PR 5) |
| Kubelet probes | Vikunja/authz | HTTP probe ports | Ambient link-local exemption + NetworkPolicy allowance |
| Vikunja | CNPG `default-rw` | 5432 | Destination not enrolled; no Istio policy now; add allow from `default/vikunja` on `5432` if Postgres is enrolled later |
| Envoy | Contour xDS / OTel collector / unmeshed backends | 8001/4317/etc. | Destination not enrolled; ambient passthrough; no policy now |
| `python-envoy-authz` | projectcontour OTel collector | 4317 | Destination not enrolled; outbound passthrough; no policy now |

**Checks:** inspect `kubectl get networkpolicy -n default` and
`kubectl get networkpolicy -n projectcontour` (and rendered manifests,
including `vendored/` and the rendered Vikunja chart), `kubectl get
authorizationpolicy -A`, all repo references to `vikunja.default.svc`,
`python-envoy-authz`, ports `3456`, `5000`, `5001`, and logs/metrics for
denied/unexpected connections. Record the actual observed callers; do not
assume the expected matrix. The Vikunja bootstrap Job is not enrolled
(pod-level labels only) and talks only to Postgres, so it needs no policy.

**Deliverable:** the observed audit result — confirmation that no additional
AuthorizationPolicy is needed for the current Vikunja stack, or an added
allow policy if a real caller is found — plus
`docs/istio-ambient-runbook.md`. Do not enroll Postgres or other stack
components without a separate design/pr.

## Risks, failure modes, and verification notes

- **Calico CNI chain breakage (PR 1):** istio-cni edits Calico's
  `10-calico.conflist` via a chained plugin. If new pod creation fails,
  immediately revert PR 1 (primary rollback is the Git revert; for an
  emergency manual teardown disable root-app auto-sync first) and verify
  with fresh pods on every node before proceeding or re-enabling. Let the
  `istio-cni-node` pods terminate gracefully so they clean the plugin entry;
  if a node retains a stale `istio-cni` entry in `10-calico.conflist` or a
  missing `/opt/cni/bin/istio-cni`, remove the stale plugin entry (never the
  Calico plugin) before removing the binary by hand. Include a post-rollback
  fresh-pod networking test on every node.
- **Calico source spoofing (PR 3/PR 5):** upstream CNI README mentions
  `workloadSourceSpoofing: Any`, but Calico applies spoofing only to pods
  with `cni.projectcalico.org/allowedSourcePrefixes`; Istio 1.32.2 adds no
  such annotation and no pods have it, so `workloadSourceSpoofing` stays at
  its default (`Disabled`). PR 1 leaves Calico unchanged. Check
  enrolled pod annotations in PR 3 and PR 5; only if RPF/HBONE testing shows
  actual packet drops, add `workloadSourceSpoofing: Any` on
  `FelixConfiguration/default` and the narrow `192.168.224.0/20` annotation
  together (never `0.0.0.0/0`), then record the admission-restriction
  follow-up. For HBONE traffic Calico's role is outer `15008`/label
  admission only; record the denying layer rather than claiming Calico
  inner-port enforcement.
- **Envoy ingress outside Istio mTLS (PR 2):** Envoy accepts traffic from
  `envoy-lb` from outside the mesh, protected by Contour/application TLS and
  client-certificate validation rather than Istio mTLS. Never attach a
  restrictive `ALLOW` policy to Envoy or set namespace-wide STRICT; Envoy
  keeps only the one-empty-rule `envoy-allow-all` required under the
  mesh-wide default deny (its inbound bypass still accepts HBONE from meshed
  callers). Verify certless mTLS route still returns `403` ext_authz denial
  (`x-envoy-response-flags: UAEX`).
- **Envoy ingress bypass / ztunnel dependency (PR 2):** Envoy enrolls with
  `ambient.istio.io/bypass-inbound-capture: "true"` (Alpha, boundary-ingress
  use case), so external inbound bypasses ztunnel while outbound to
  authz/backends still traverses ztunnel with SA `envoy`. kubelet probes
  continue to bypass ztunnel, so Envoy can stay Ready if ztunnel fails while
  outbound calls fail; verify ztunnel DaemonSet readiness during PR 2 and
  record ztunnel availability alerting as a follow-up. If inbound-annotation
  behavior causes problems, removing the annotation restores the standard
  inbound path (and may require the Calico Felix gate plus source-spoofing
  annotation for Envoy if RPF blocks external client source IPs).
- **Envoy → unmeshed backends (PR 2):** source IP should be preserved for
  non-mesh destinations; verify at least one backend protected by Calico
  NetworkPolicy (e.g. `sleep.apps.somemissing.info` → `sleep-web:8080`)
  before merging further phases.
- **Probe failure after enrollment (PR 3/PR 5):** the existing authz
  `startupProbe` and Vikunja liveness/readiness HTTP probes depend on the
  link-local `169.254.7.127/32` NetworkPolicy allowance added during
  enrollment. If probes fail, inspect Calico policy enforcement and the
  allowance before assuming custom-probe issues.
- **ALLOW policy ordering:** PR 4 must pre-stage both peer rules for authz
  before PR 5 enrolls it; PR 6 must include both Envoy and authz callers to
  Vikunja. Do not split those destination policies across PRs without
  revisiting this design (a temporary broad allow would expose ports; an
  incomplete ALLOW denies valid traffic).
- **Interim port-isolation gap (avoided by safe ordering):** once a source
  and authz are both ambient, HBONE arrives on `15008` and Calico cannot
  enforce the `5000`/`5001` split for meshed traffic. The safe order keeps
  authz unmeshed through PR 4, so Calico still guards `5000`/`5001` while
  Envoy and Vikunja enroll; PR 4 pre-stages the complete authz policy and PR
  5 activates it as authz enrolls, with both sources already meshed. The
  NetworkPolicy `15008` rules only limit which labels can open HBONE, not
  the inner port. Do not enroll authz before PR 5; verify negative tests
  after PR 5. If a negative test unexpectedly succeeds, stop and revert
  using strict reverse order. (Historical: the interim NetworkPolicy port
  isolation no longer exists — both NetworkPolicies were removed by #1835
  and the AuthorizationPolicy is the sole ingress layer for each workload;
  do not reintroduce an inner-port + `15008` pairing for meshed sources.)
- **Istiod/CNI/ztunnel resource pressure:** watch node memory especially on
  control-plane nodes and `vmubtkube-a24`; the chosen requests/limits are
  intentionally below upstream defaults and ztunnel limits stay low for now
  (`50m`/`128Mi` requests, `500m`/`512Mi` limits). Observe ztunnel CPU/memory
  during PR 2 throughput checks; if a pod cannot schedule or ztunnel
  saturates/restarts, adjust resources in a follow-up (do not remove the
  DaemonSets; ambient requires CNI + ztunnel on every node hosting enrolled
  pods).
- **No Gateway API CRDs:** do not add waypoints/L7 in this plan; adding a
  waypoint later requires pinned Gateway API CRDs and a separate design.
- **Host-network/local-node traffic:** Istio SNATs traffic that provably
  originates on the local node to `169.254.7.127` and skips identity
  enforcement for it. Both the NetworkPolicy link-local allowance and the
  ambient policy exemption include this traffic; it is outside the ztunnel
  identity rules (the existing NetworkPolicy has the same exemption).
- **Node untaint controller and fails-closed behavior:** istiod's node
  untaint controller is enabled (#1832); it removes the
  `cni.istio.io/not-ready` taint only once istio-cni and ztunnel are Ready
  on a node (the controller never adds the taint; nodes register via kubelet
  configuration managed outside this repo). If ztunnel is down on a node,
  enrolled pods on that node fail closed; istio-cni runs with
  `AMBIENT_RECONCILE_POD_RULES_ON_STARTUP: "true"` to repair residual
  capture-rule loss after reboots, and kured drains nodes for planned
  reboots.

## What's left to the builder

**The original rollout is complete** (all phases executed and audited; see
the post-rollout reconciliation section near the top). Nothing remains to
build from this design. For future work, use the current guidance instead:

- Follow the runbook "NetworkPolicy and AuthorizationPolicy pattern"
  (`docs/istio-ambient-runbook.md`) and the reconciliation section above for
  any new policy work.
- CNPG enrollment: `docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md`.
- Thanos enrollment: `docs/superpowers/specs/2026-12-21-istio-thanos-design.md`.
- Runbook upkeep: `docs/istio-ambient-runbook.md`.
