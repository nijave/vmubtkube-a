# Istio ambient deployment and staged enrollment — design

Status: proposed, 2026-12-20.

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
- Enroll the two projectcontour data-plane pods (Envoy DaemonSet and
  `python-envoy-authz`) with pod-level ambient labels and dedicated
  ServiceAccounts; update their NetworkPolicies for ambient traffic.
- Enroll the Vikunja pod with a dedicated ServiceAccount and its NetworkPolicy
  update.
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
  traffic on protected ports; Envoy must continue accepting plaintext from
  the external `envoy-lb`).
- **No changes to Contour's north-south mTLS, CRL, HTTPProxy, or ext_authz
  behavior**, and no AuthorizationPolicy on Envoy's ingress ports.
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
- Never rely on the existing Calico 5000/5001 ingress rules to enforce
  identity for ambient traffic. Ambient tunnels HBONE over TCP `15008`, so
  the Kubernetes NetworkPolicy must allow `15008`; Istio AuthorizationPolicy
  is the identity gate for meshed traffic. Keep the Calico rules as
  defense-in-depth for non-meshed/plaintext traffic.
- Never remove or prune the Istio CRDs as a side effect of deleting the base
  Application; deleting CRDs deletes all Istio policy objects.
- Never break the `envoy-lb` external LoadBalancer path into Envoy; external
  clients are not in the mesh and arrive as plaintext.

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
- Istio's CNI chart README requires Calico source spoofing for ambient:
  FelixConfiguration `default.spec.workloadSourceSpoofing: Any` when Calico
  is deployed by operator. It is currently unset in `application.calico.yaml`.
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
- Current working checkout: local `main` is 74 commits behind `origin/main`;
  `origin/main` already contains the `python-envoy-authz` and Vikunja
  NetworkPolicies and securityContext changes referenced here. Implement
  from a fresh branch based on `origin/main`, preserving the unrelated
  working-tree state.
- Existing in-scope workloads (checked from `origin/main` and live cluster):
  - Contour v1.33.8 / Envoy v1.40.2 in `projectcontour`; Envoy DaemonSet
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
  - `python-envoy-authz` NetworkPolicy currently allows ingress `5000` from
    Envoy pods in `projectcontour` and `5001` from Vikunja pods in `default`.
  - Vikunja NetworkPolicy currently allows ingress `3456` from Envoy pods
    and `python-envoy-authz` pods in `projectcontour`.
  - Traffic flows in scope:
    - Envoy → `python-envoy-authz`:5000 (ext_authz gRPC).
    - Envoy → Vikunja:3456 (HTTPProxy upstream).
    - `python-envoy-authz` → Vikunja:3456 (federation/refresh API calls;
      `VIKUNJA_API_BASE: http://vikunja.default.svc.cluster.local`).
    - Vikunja → `python-envoy-authz`:5001 (OIDC OP broker
      `VIKUNJA_AUTH_OPENID_PROVIDERS_BROKER_AUTHURL`).
    - Vikunja → CNPG `default-rw.default.svc.cluster.local`:5432 (out of mesh
      in this work; plaintext passthrough from ambient Vikunja works without
      an Istio policy).
  - Envoy also calls non-mesh backends, Contour xDS (`contour:8001`), and
    its OTel collector. Those destinations remain unmeshed and must keep
    working after Envoy enrollment.
- Ambient networking facts that drive the design:
  - Ambient enrollment is per pod via `istio.io/dataplane-mode: ambient` or
    per namespace via the same label on the namespace. Pod-level labels avoid
    enrolling unrelated pods.
  - Ambient-to-ambient traffic is automatically mTLS/HBONE. L4
    `AuthorizationPolicy` with a workload `selector` is enforced by the
    destination ztunnel; `source.principals` is
    `cluster.local/ns/<ns>/sa/<sa>`; `to.operation.ports` matches the
    workload/container port (`5000`, `5001`, `3456`), not the Service port.
  - Out-of-mesh/plaintext requests have no peer identity. An `ALLOW` policy
    matching principals denies them. `ALLOW` policies are evaluated per
    destination workload: adding one rule to a pod subjects all ports to
    default-deny unless matched.
  - Kubernetes NetworkPolicy still applies. HBONE arrives at TCP `15008`;
    existing NetworkPolicies need a `15008` ingress exception (and probes
    from kubelet are SNATed to `169.254.7.127/32`, which must be allowed).
  - For Calico, `workloadSourceSpoofing: Any` is required so ambient pods
    with Calico's spoofing annotation pass RPF checks.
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
| ArgoCD ordering | Annotations on the four Application resources: base `-10`, istiod `-9`, cni `-8`, ztunnel `-7` (after namespace `-11`). Standard syncOptions (`PruneLast=true`, `ServerSideApply=true`, `RespectIgnoreDifferences=true`) and the repo's standard retry block. |
| CRD protection | `application.istio-base.yaml` sets `syncPolicy.automated.prune: false` (matching `application.crds.yaml`). Full uninstall requires explicit CRD deletion after apps are removed. |
| Base values | None beyond chart defaults (`enableCRDTemplates: true` means base owns the 29 Istio CRDs as regular managed resources). |
| istiod values | `profile: ambient`, `autoscaleEnabled: false`, `replicaCount: 2`, resources as above; `global.istioNamespace` is already `istio-system` by default. |
| CNI values | `profile: ambient`, `cniConfFileName: 10-calico.conflist` (confirmed live), resources as above; `chained: true` default, `provider: default`, CNI dirs default (`/opt/cni/bin`, `/etc/cni/net.d`). |
| ztunnel values | No profile (chart has no profile need; official guide passes none); resources as above; defaults tolerate all nodes. |
| Calico prerequisite | Add `workloadSourceSpoofing: Any` to existing `FelixConfiguration/default` in `application.calico.yaml` in PR 1; verify field live. No effect on unannotated pods. |
| Images | Upstream chart defaults; rendered refs expected `docker.io/istio/pilot:1.32.2-distroless`, `docker.io/istio/install-cni:1.32.2-distroless`, `docker.io/istio/ztunnel:1.32.2`. No compose mirror override. |
| Gateway API | Deferred; no CRDs installed; no waypoint/gateway chart. |
| Renovate | Add one `packageRules` entry grouping the four chart Applications (`matchManagers: ["argocd"]`, `matchFileNames: [...]`, `groupName: "istio"`) so chart versions stay in lockstep. |
| Enrollment labels | Pod-level `istio.io/dataplane-mode: ambient` on: Envoy DaemonSet pod template (`vendored/contour/patch-envoy-daemonset.yaml`), `python-envoy-authz` Deployment template (`python-envoy-authz.yaml`), Vikunja pod template via chart `vikunja.podLabels` (`application.vikunja.yaml`). No namespace labels. |
| ServiceAccounts | Existing `projectcontour/envoy` unchanged (automount already false). Add `projectcontour/python-envoy-authz` SA and set Deployment `serviceAccountName` in PR 2 (automount stays false). Add `default/vikunja` SA in `vikunja.yaml` and set chart `vikunja.serviceAccount.name: vikunja` + `create: false` + `automountServiceAccountToken: false` in PR 4. |
| Authz NetworkPolicy | Keep existing 5000/5001 rules; add ingress rule allowing TCP `15008` (no `from`; ambient HBONE) and ingress rule allowing from `ipBlock 169.254.7.127/32` (kubelet probes). IPv4 only (cluster is IPv4 single-stack). |
| Vikunja NetworkPolicy | Keep existing 3456 rules; add TCP `15008` rule and `169.254.7.127/32` ipBlock rule. |
| Vikunja AuthorizationPolicy | `AuthorizationPolicy/vikunja-allow` in `default`, selector labels `app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja`, action `ALLOW`, two rules on port `3456`: principals `cluster.local/ns/projectcontour/sa/envoy` and `cluster.local/ns/projectcontour/sa/python-envoy-authz`. Added in PR 3 (inert until Vikunja enrollment); includes the existing Envoy caller as well as authz because dropping either would break an existing path at enrollment. File: `istio-authorizationpolicy-vikunja.yaml`. |
| Authz AuthorizationPolicy | `AuthorizationPolicy/python-envoy-authz-allow` in `projectcontour`, selector `app: python-envoy-authz`, action `ALLOW`, two rules: source principal `cluster.local/ns/projectcontour/sa/envoy` → port `5000`; source principal `cluster.local/ns/default/sa/vikunja` → port `5001`. Added in PR 5 after both sources are enrolled. File: `istio-authorizationpolicy-python-envoy-authz.yaml`. |
| No STRICT PeerAuthentication | Do not add PeerAuthentication in this work. The two ALLOW policies above reject plaintext/no-identity; Envoy ingress from `envoy-lb` must stay PERMISSIVE. |
| Safe phase ordering | The authz `ALLOW` policy must carry both allowed peer rules atomically: applying a Contour-only policy before the Vikunja rule exists would deny Vikunja's 5001 calls, and an ambient `ALLOW` policy cannot be safely split across PRs without a broad temporary rule. Therefore PR 3 adds the Vikunja-side policy (inert), PR 4 enrolls Vikunja, and PR 5 adds the authz policy with both peer rules. This still keeps every user-requested phase as a separate PR. |
| Validation | CI: `.ci/validate.sh`, `.ci/validate-helm.sh`, `.ci/validate-pluto.sh`, `jq empty renovate.json`. Live per-PR checks below, including negative tests that non-allowed identities/plaintext are denied. |
| Rollback | Each PR is independently revertible; policy PR reverts before enrollment PRs if enforcement breaks. Removing ambient labels returns pods to plaintext/permissive operation; existing Calico NetworkPolicies resume responsibility (with 15008/link-local rules harmless until reverted). Full stage-1 rollback requires deleting child Applications and then CRDs manually because base app prune is disabled. |

## Rollout phases (one PR per phase)

Each phase is a separate branch/PR based on current `origin/main` and must be
green on CI before merge. No phase should be combined with another.

### PR 1 — Deploy Istio ambient (nothing enrolled)

**Files:**

- Create: `namespace.istio.yaml`
- Create: `application.istio-base.yaml`
- Create: `application.istiod.yaml`
- Create: `application.istio-cni.yaml`
- Create: `application.istio-ztunnel.yaml`
- Modify: `application.calico.yaml` (add `workloadSourceSpoofing: Any`)
- Modify: `renovate.json` (Istio chart group)

**Verification:**

- CI validation scripts pass; `jq empty renovate.json`.
- ArgoCD child apps `istio-base`, `istiod`, `istio-cni`, `ztunnel` are
  Synced/Healthy and the base app has automated prune disabled.
- `istio-system`: istiod has 2 ready replicas; `istio-cni-node` and `ztunnel`
  DaemonSets are ready on all 8 nodes; pods do not crash-loop.
- `kubectl get crd | grep '\.istio\.io'` includes the security/network CRDs
  (e.g. `authorizationpolicies.security.istio.io`,
  `peerauthentications.security.istio.io`).
- `kubectl get felixconfiguration default -o
  jsonpath='{.spec.workloadSourceSpoofing}'` prints `Any`.
- No workload is enrolled: no pods/namespaces have label
  `istio.io/dataplane-mode=ambient`; existing pods were not restarted by this
  PR; HTTPProxy statuses are unchanged/valid.
- Create a temporary non-ambient pod with the mirror busybox image and
  confirm DNS/network work (proves Calico CNI chaining is healthy), then
  delete it.
- Existing user traffic still works: a certless request to a Contour mTLS
  route (e.g. `curl -sk -o /dev/null -w '%{http_code}' https://vikunja.apps.somemissing.info/`) still returns the expected `401` from
  `python-envoy-authz`.

**Rollback:** revert PR 1; confirm child apps and pods are removed; delete
Istio CRDs manually only if doing a full uninstall (`application.istio-base`
has prune disabled). Revert the Calico field in the same PR rollback.

### PR 2 — Enroll projectcontour data-plane pods

**Files:**

- Modify: `python-envoy-authz.yaml` (dedicated SA, pod ambient label,
  NetworkPolicy 15008 + link-local allowances)
- Modify: `vendored/contour/patch-envoy-daemonset.yaml` (pod ambient label)

**Scope note:** enroll only Envoy DaemonSet pods and `python-envoy-authz`
pods. The Contour controller Deployment (xDS server), the projectcontour OTel
collector, and other `projectcontour` pods stay out of mesh.

**Verification:**

- `kubectl kustomize vendored/contour` includes the ambient label; ArgoCD
  `contour` app and root app are Synced/Healthy.
- Envoy rollout completes with `maxUnavailable: 0`; all 5 Envoy pods and both
  `python-envoy-authz` pods are Ready, have
  `istio.io/dataplane-mode=ambient`, and authz pods have
  `serviceAccountName: python-envoy-authz`; authz startup/liveness/readiness
  probes pass.
- No `AuthorizationPolicy` exists yet; traffic still works:
  - certless `https://vikunja.apps.somemissing.info/` returns `401`
    (Envoy→authz ext_authz over HBONE/mTLS succeeds);
  - a normal HTTPProxy route to another unmeshed backend still succeeds
    (Envoy→unmeshed path works, including a backend with a Calico
    NetworkPolicy);
  - Vikunja OIDC login/federation still works (Vikunja→authz remains
    allowed; at this point Vikunja is out of mesh);
  - Envoy's connection to Contour xDS on `8001` and tracing to the
    projectcontour collector continue without errors.
- Optional negative check: confirm a new pod in `default` is not enrolled.

**Rollback:** revert PR 2. Envoy and authz pods roll back to non-ambient
configuration; the NetworkPolicy reductions remain in place for plaintext
traffic and the existing 5000/5001 rules continue to guard it.

### PR 3 — Add python-envoy-authz → Vikunja AuthorizationPolicy

**Files:**

- Create: `istio-authorizationpolicy-vikunja.yaml`

**Rule:** as recorded in the Decisions table (allow Envoy and
`python-envoy-authz` principals to Vikunja port `3456`). Vikunja is not yet
enrolled, so this policy is inert until PR 4; it also covers the existing
Envoy→Vikunja HTTPProxy path so PR 4 cannot break it.

**Verification:**

- ArgoCD applies the `AuthorizationPolicy` in `default`; schema validation
  passes.
- Vikunja traffic behavior is unchanged while Vikunja remains out of mesh
  (certless `401`, OIDC login, normal page/API access).

**Rollback:** revert PR 3; no behavior change while Vikunja is unenrolled
(if already merged after PR 4, revert only with a matching Vikunja rollback
plan).

### PR 4 — Enroll Vikunja pods

**Files:**

- Modify: `vikunja.yaml` (add `ServiceAccount/vikunja`; NetworkPolicy 15008 +
  link-local allowances)
- Modify: `application.vikunja.yaml` (chart values:
  `vikunja.podLabels."istio.io/dataplane-mode": ambient`,
  `vikunja.serviceAccount.name: vikunja`, `create: false`,
  `vikunja.automountServiceAccountToken: false`)

**Verification:**

- Vikunja pod rolls out with `serviceAccountName: vikunja`, automount off,
  ambient label, and becomes Ready (HTTP probes pass through the new
  link-local NetworkPolicy allowance).
- Envoy→Vikunja HTTPProxy path works: certless request returns `401` (from
  ext_authz), not `403`/`502`; valid client-cert access still works.
- `python-envoy-authz` → Vikunja: federation/refresh calls succeed (login
  flow with client cert works; check authz logs for errors); from a
  temporary ambient pod with the `python-envoy-authz` SA, an HTTP request to
  `http://vikunja.default.svc.cluster.local/api/v1/info` succeeds.
- Vikunja → authz:5001 and Vikunja → Postgres `default-rw:5432` continue to
  work (login and database-backed `/api/v1/info` response succeed).
- Negative: an ambient temporary pod with a different SA (e.g. `default`)
  cannot reach Vikunja:3456 (connection fails); direct non-Envoy/non-authz
  ingress remains blocked by Calico NetworkPolicy for plaintext traffic.

**Rollback:** revert PR 4. Vikunja rolls back to non-ambient/default SA and
the original NetworkPolicy; PR 3's policy becomes inert again. If Vikunja was
already serving through the mesh, reverting PR 4 leaves authz/open traffic
unaffected (PR 5 not yet applied if rolling back in order).

### PR 5 — Add Contour → python-envoy-authz AuthorizationPolicy

**Files:**

- Create: `istio-authorizationpolicy-python-envoy-authz.yaml`

**Rule:** as recorded in the Decisions table: allow `projectcontour/envoy`
→ port `5000`, and `default/vikunja` → port `5001`, nothing else. Both
sources are already enrolled with their dedicated SAs by this PR, so the
policy can land atomically without a deny gap.

**Verification:**

- Policy exists in `projectcontour` and selects `app:
  python-envoy-authz`.
- Positive ext_authz: certless request to
  `https://vikunja.apps.somemissing.info/` returns `401` from
  `python-envoy-authz` (not `403`/timeout), proving Envoy's ambient identity
  reaches authz port 5000; a valid client-cert request works end to end.
- Positive Vikunja OP: OIDC login flow works; from a temporary ambient pod
  with SA `vikunja`, `https://python-envoy-authz.projectcontour:5001/healthz`
  returns `200`.
- Positive probes: restart/rollout one authz pod and confirm its startup
  probe still passes (link-local SNAT exemption).
- Negative identity: from an ambient temporary pod with SA `default` (or any
  non-allowed SA), connections to `python-envoy-authz:5000` and `:5001` fail;
  from ambient pods with SA `envoy` or `vikunja`, the other port is also
  denied (Envoy cannot call 5001; Vikunja cannot call 5000).
- Negative plaintext/out-of-mesh: a non-ambient pod in `default` cannot reach
  either port; direct LAN/ClusterIP access remains blocked by existing
  NetworkPolicy.
- Other HTTPProxy routes remain healthy (`kubectl get httpproxy -A` statuses
  stay valid; spot-check an existing route with a valid client certificate
  where available), and no unrelated pods are disrupted.

**Rollback:** revert PR 5; the AuthorizationPolicy is removed and ambient
default-permissive behavior returns (Calico rules still guard plaintext;
HBONE traffic becomes broadly permitted until enrollment is reverted, so if
the outage/security concern is from enrollment, also revert PR 4/PR 2).

### PR 6 — Audit Vikunja stack for additional AuthorizationPolicies

**Task:** audit all components/pods in the Vikunja stack and record findings
in the PR description (and update the design/README only if a durable runbook
is warranted).

**Known matrix to verify:**

| Source | Destination | Port | Enforcement needed now |
|---|---|---|---|
| Envoy (`projectcontour/envoy`) | Vikunja | 3456 | Already in PR 3 policy |
| `python-envoy-authz` (`projectcontour/python-envoy-authz`) | Vikunja | 3456 | Already in PR 3 policy |
| Vikunja (`default/vikunja`) | `python-envoy-authz` | 5001 | Already in PR 5 policy |
| Envoy (`projectcontour/envoy`) | `python-envoy-authz` | 5000 | Already in PR 5 policy |
| Kubelet probes | Vikunja/authz | HTTP probe ports | Ambient link-local exemption + NetworkPolicy allowance |
| Vikunja | CNPG `default-rw` | 5432 | Destination not enrolled; no Istio policy now; add allow from `default/vikunja` on `5432` if Postgres is enrolled later |
| Envoy | Contour xDS / OTel collector / unmeshed backends | 8001/4317/etc. | Destination not enrolled; ambient passthrough; no policy now |

**Checks:** inspect `kubectl get networkpolicy -n default -n projectcontour`
(and rendered manifests), `kubectl get authorizationpolicy -A`, all repo
references to `vikunja.default.svc`, `python-envoy-authz`, ports `3456`,
`5000`, `5001`, and logs/metrics for denied/unexpected connections. Confirm no
other callers exist. The Vikunja bootstrap Job is not enrolled (pod-level
labels only) and talks only to Postgres, so it needs no policy.

**Deliverable:** confirmation that no additional AuthorizationPolicy is
needed for the current Vikunja stack, or an added allow policy if a real
caller is found. Do not enroll Postgres or other stack components without a
separate design/pr.

## Risks, failure modes, and verification notes

- **Calico CNI chain breakage (PR 1):** istio-cni edits Calico's
  `10-calico.conflist` via a chained plugin. If new pod creation fails,
  immediately revert PR 1 / delete the `istio-cni` Application; verify with
  the temporary busybox pod before proceeding to PR 2.
- **Calico source spoofing (PR 1):** without
  `workloadSourceSpoofing: Any`, ambient HBONE traffic from enrolled pods can
  be dropped by RPF. Verify the FelixConfiguration field on every PR-1
  rollout.
- **Envoy ingress plaintext (PR 2):** Envoy accepts traffic from `envoy-lb`
  from outside the mesh. Never attach an `ALLOW` policy to Envoy or set
  namespace-wide STRICT; verify certless mTLS route still returns `401`.
- **Envoy → unmeshed backends (PR 2):** source IP should be preserved for
  non-mesh destinations; verify at least one backend protected by Calico
  NetworkPolicy (e.g. Papra/Docling or another HTTPProxy target) before
  merging further phases.
- **Probe failure after enrollment:** the existing authz `startupProbe` and
  Vikunja liveness/readiness HTTP probes depend on the link-local
  `169.254.7.127/32` NetworkPolicy allowance. If probes fail, inspect Calico
  policy enforcement and the allowance before assuming custom-probe issues.
- **ALLOW policy ordering:** PR 5 must include both peer rules; PR 3 must
  include both Envoy and authz callers to Vikunja. Do not split those
  destination policies across PRs without revisiting this design (a
  temporary broad allow would expose ports; an incomplete ALLOW denies
  valid traffic).
- **Transient window before PR 5:** after PR 2 and PR 4, authz pods are
  enrolled with no Istio AuthorizationPolicy yet, and the NetworkPolicy
  `15008` rule permits HBONE from any source; until PR 5 lands, any ambient
  workload (only Envoy, authz, and after PR 4 Vikunja) can attempt authz
  ports. PR 3's Vikunja policy is already in place for Vikunja ingress.
  Land PR 5 promptly after PR 4 and verify the negative tests.
- **Istiod/CNI resource pressure:** watch node memory especially on
  control-plane nodes and `vmubtkube-a24`; the chosen requests/limits are
  intentionally below upstream istiod defaults. If a pod cannot schedule,
  adjust resources in a follow-up (do not remove the DaemonSets; ambient
  requires CNI + ztunnel on every node hosting enrolled pods).
- **No Gateway API CRDs:** do not add waypoints/L7 in this plan; adding a
  waypoint later requires pinned Gateway API CRDs and a separate design.
- **Local checkout divergence:** implementation must start from a branch
  based on `origin/main` (local `main` is behind and has unrelated
  working-tree changes); never stage unrelated paths.

## What's left to the builder

- Apply the phase tasks in order, each as its own branch/PR, following the
  exact resource names, ports, principals, labels, and values above.
- Run the CI validations and live checks; record the actual commands/output
  in PR descriptions. If any live check contradicts an assumption here
  (especially port matching, NetworkPolicy source behavior, or CNI chaining),
  stop and update this design before proceeding.
- Complete the PR 6 audit and report whether any additional Vikunja-stack
  AuthorizationPolicies are needed. Do not enroll Postgres or other
  components in this work.
