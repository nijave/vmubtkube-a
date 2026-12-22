# Enroll the default CloudNativePG Postgres cluster in Istio ambient — design

Status: PRs 1–4 implemented and merged; PR 4 audited traffic, narrowed `NetworkPolicy/cnpg-default`, removed the rollout-only `restartedAt` annotation, and updated `docs/istio-ambient-runbook.md`. Reconciled 2026-12-21 with the current `docs/istio-ambient-runbook.md` policy guidance.

## Purpose

Extend the existing Istio 1.32.2 ambient Vikunja-stack enrollment to the
`default` CloudNativePG (CNPG) cluster (`default-1`, `default-2`) in namespace
`default`. Today Vikunja reaches `default-rw:5432` over plaintext Istio
passthrough (Postgres TLS `verify-full` end to end), the replica streams from
the primary without mesh identity, and CNPG pods share the namespace's built-in
`default` ServiceAccount. This design gives CNPG a dedicated workload identity,
enrolls both instance pods and the Vikunja bootstrap Job in ambient mode, and
adds L4 authorization so only the intended callers can reach Postgres, while
keeping the CNPG operator and Prometheus unmeshed.

## Goals

- Migrate the CNPG `default` cluster to a dedicated ServiceAccount
  `default/cnpg-default` (created and managed by GitOps, `automountServiceAccountToken: false`).
- Enroll only the two CNPG instance pods and the Vikunja bootstrap Job,
  using pod-level `istio.io/dataplane-mode: ambient`. Pod-level staged
  enrollment is the current cluster state and this design's mechanism; the
  runbook's namespace enrollment target is deferred (runbook pattern rule 6:
  only after every pod in the namespace has its own ALLOW policy). Do not
  enroll the namespace, CNPG operator, barman-cloud plugin deployment,
  Prometheus, or anything else.
- Give the CNPG instance pods a dedicated SPIFFE identity
  `cluster.local/ns/default/sa/cnpg-default` and the bootstrap Job the existing
  Vikunja identity `cluster.local/ns/default/sa/vikunja`.
- Add a transitional source-specific Kubernetes `NetworkPolicy` for CNPG
  (runbook pattern rule 4b: the CNPG operator and Prometheus callers are
  unmeshed PodCIDR `ipBlock` sources that the source selectors narrow):
  outer HBONE TCP `15008` only for the meshed peers — same-namespace Vikunja
  app labels plus the bootstrap Job component label, and the same-namespace
  CNPG cluster selector — with inner ports allowed only for the unmeshed
  selectors being narrowed: CNPG operator status `8000`, Prometheus metrics
  `9187`, and link-local kubelet probes `8000`. Inner `5432`/`8000` for
  meshed callers are enforced by the AuthorizationPolicy principals, not
  NetworkPolicy.
- Add an Istio `AuthorizationPolicy` ALLOW allowlist on the CNPG pods:
  - port `5432`: only `default/vikunja` and `default/cnpg-default`;
  - port `8000`: only `default/cnpg-default` over HBONE, plus cluster-pod-CIDR
    plaintext for the unmeshed CNPG operator (the only non-mesh way to reach
    the status/health endpoint);
  - port `9187`: cluster-pod-CIDR plaintext for unmeshed Prometheus metrics
    scraping.
- Roll out in stages, verify replication, failover/rejoin, backups, metrics,
  and operator health, then record the audit and update the runbook.

## Non-goals

- Do not enroll the CNPG operator (`cnpg-system/cnpg-controller-manager`),
  barman-cloud plugin operator (`cnpg-system/barman-cloud`), or Prometheus
  (`monitoring/prometheus-*`). Enrolling those is a separate broader change.
- Do not change the CNPG operator version, cert-manager, CNPG TLS
  configuration, Barman object-store settings, backup schedule, or Postgres
  parameters.
- Do not add a waypoint, Gateway API CRDs, L7 policies, sidecar mode, or
  `PeerAuthentication: STRICT`.
- Do not enroll other CNPG clusters (`immich`, `woodpecker`, `weknora`) or the
  `default` namespace; their pods keep using their existing service accounts
  and networking. The `default` namespace is not a namespace-enrollment
  candidate: most of its pods have no ALLOW policy, so under the live
  mesh-wide default deny a namespace label would deny their captured inbound
  traffic; namespace migration is deferred per runbook pattern rule 6.
- Do not change the Vikunja Deployment's existing identity; only the
  bootstrap hook Job changes. (Vikunja no longer has a NetworkPolicy —
  #1835 removed it; its AuthorizationPolicy is its sole ingress layer. Do
  not add a Vikunja NetworkPolicy.)

## Anti-goals

- Never enroll CNPG pods under the shared namespace `default` ServiceAccount:
  `cluster.local/ns/default/sa/default` is used by many pods in the namespace
  and is not a workload-distinct identity. Also CNPG's cluster name is
  `default`, so its operator-generated ServiceAccount name collides with the
  namespace default SA.
- Never put an ALLOW `AuthorizationPolicy` on the CNPG pods before the
  NetworkPolicy, ServiceAccount, bootstrap Job identity, and plaintext
  allowances for the operator/Prometheus are in place; an ALLOW policy denies
  every unmatched connection, including plaintext connections from non-mesh
  components (no identity).
- Never rely on AuthorizationPolicy alone for plaintext callers: ambient cannot
  match `source.principals`/`source.namespaces` for non-mesh plaintext (those
  fields require the HBONE source identity); `source.ipBlocks` is the only
  available matcher for operator/Prometheus, so the Kubernetes NetworkPolicy
  remains the source gate for those ports.
- Never pair an inner application port with `15008` in a NetworkPolicy rule
  for meshed sources: for HBONE traffic Calico sees only outer `15008` and
  cannot enforce the inner port or the identity, and such a pairing fails
  open if ztunnel capture is lost. The NetworkPolicy merged in PR 1 (#1823)
  still has that old inner-port-paired shape (`5432`+`15008` for
  Vikunja/bootstrap and `5432`/`8000`+`15008` for CNPG self); PR 4 (Task 4)
  must narrow it to outer-`15008`-only rules for meshed sources.
- Never claim Calico inner-port enforcement for HBONE traffic: record the
  denying layer (destination ztunnel policy log vs Calico evidence) instead.
- Never rely on default-allow behavior: the mesh-wide
  `AuthorizationPolicy/allow-nothing` in `istio-system` is live, so removing
  a workload's sole ALLOW policy while it remains enrolled denies its
  captured inbound traffic (fail-closed); removing `allow-nothing` itself is
  the security relaxation.
- Keep Calico `workloadSourceSpoofing` at its default (`Disabled`): Istio
  1.32.2 adds no `cni.projectcalico.org/allowedSourcePrefixes` annotation
  and no pod carries one (same decision as the Istio ambient rollout; no RPF
  drops observed). Only if RPF drops are actually observed, add
  `workloadSourceSpoofing: Any` on `FelixConfiguration/default` and the
  narrow PodCIDR annotation (`192.168.224.0/20`, never `0.0.0.0/0`)
  together, plus an admission-restriction follow-up.
- Never remove `spec.serviceAccountName` from the CNPG Cluster in a rollback:
  CNPG declares that field immutable once set; rollback must keep the
  dedicated SA and RoleBindings.

## Constraints and current state (2026-12-21)

- CNPG operator **1.31.0**; `Cluster/default/default` has `instances: 2`,
  `default-1` and `default-2` (one primary, one replica; the primary changes
  across switchovers), `primaryUpdateStrategy: unsupervised`,
  `primaryUpdateMethod: switchover` (changed from `restart` in #1836), and
  `enableSuperuserAccess: true`. Pods use ServiceAccount `default` because
  the operator's default SA
  name is the cluster name (`default`); `automountServiceAccountToken: false`
  and explicit projected `kube-api-access` are set on the live pods. Live
  probes are all HTTPS GET on port `8000` (`startupz`/`readyz`/`healthz`);
  the barman plugin's startup probe is `/manager healthcheck unix` (exec, no
  network port). CNPG API server/status traffic uses port `8000` (HTTPS;
  health/status endpoints unauthenticated, sensitive endpoints require the
  operator's client certificate); metrics use `9187` (HTTP); PostgreSQL uses
  `5432`.
- CNPG-generated `RoleBinding/default` and `RoleBinding/default-barman-cloud`
  currently bind the `default` ServiceAccount to Roles that can read CNPG
  secrets (database/TLS/Barman credentials), list/watch cluster objects, and
  patch status. These Roles are intended for the instance manager and plugin
  sidecar only.
- Live connections to the primary at design time: only `default-2`
  (`streaming_replica`) and `vikunja` (four idle connections from the Vikunja
  pod); no other database clients. The bootstrap hook Job runs every ArgoCD
  sync, uses the existing `vikunja` database role, currently runs as the
  namespace `default` SA and is non-ambient, and connects with `SSLMODE:
  disable`.
- Repo/Argo facts: `cluster.default.yaml` owns the CNPG Cluster, database
  roles, PodMonitor, ObjectStore, and backup schedule; `application.vikunja.yaml`
  owns the chart values and the bootstrap hook Job in `additionalObjects`;
  root `vmubtkube-a` ArgoCD app applies root manifests. Existing ambient
  policies remain unchanged: the mesh-wide default deny
  `AuthorizationPolicy/allow-nothing` in `istio-system`, the boundary
  `envoy-allow-all` in `projectcontour`, `vikunja-allow` in `default`,
  `python-envoy-authz-allow` in `projectcontour`, and the immich/weknora
  workload policies. Vikunja and `python-envoy-authz` have no NetworkPolicy
  (#1835): the AuthorizationPolicy is their sole ingress layer.
- CNPG CRD facts verified from the live 1.31.0 schema and source:
  - `spec.inheritedMetadata.labels` is merged onto generated objects,
    including instance pods; CNPG's metadata reconciler patches pod labels in
    place and does not automatically restart pods when metadata changes.
    CNPG also does not remove labels from existing pods when an inherited
    label is deleted from the Cluster, so rollback must trigger pod
    recreation.
  - `spec.serviceAccountName` is immutable once set. Setting it on the
    existing cluster (currently unset) triggers a rolling pod update and
    cannot be unset without recreating the cluster. A server-side dry-run of
    setting `serviceAccountName: cnpg-default` and adding an
    `inheritedMetadata` label both passed.
  - CNPG 1.31's `createRoleBinding` is create-only and ignores
    `AlreadyExists`; it does not update an existing RoleBinding's subjects
    when the cluster's ServiceAccount changes (upstream issue #11332 closed
    stale, code unchanged; verified in `internal/controller/cluster_create.go`).
    RoleBinding names come from the cluster ObjectMeta name
    (`pkg/specs/rolebinding.go` uses `objectMeta.Name`), so `default` and
    `default-barman-cloud` remain the correct binding names after switching
    ServiceAccounts; no new `cnpg-default` RoleBindings are created. The
    Barman plugin's `EnsureRoleBinding` is additive and preserves other
    subjects. Existing role bindings must be migrated explicitly.
  - A CNPG 1.31 instance's liveness isolation check probes peer instances on
    their status port `8000`, so CNPG pods need pod-to-pod port `8000` as well
    as PostgreSQL `5432`. CNPG 1.31 controller source uses only status port
    `8000` (`pkg/management/postgres/webserver/client/remote`); no operator
    code opens a PostgreSQL SQL connection (`databaserole_password.go` only
    formats a `.pgpass` port). `docs/src/security.md` says the operator needs
    port `8000`, but `docs/src/networking.md` and
    `docs/src/samples/networkpolicy-example.yaml` still say the operator can
    reach pods on `8000` and `5432`, and `weknora/networkpolicies.yaml` grants
    `cnpg-system` both ports. **Decision: keep port `5432` principal-only**;
    treat operator→`5432` as a must-verify-live assumption before PR 1 merges
    (the NetworkPolicy's operator→`8000`-only restriction is live from PR 1;
    repeat before PR 3 if operator/config changes): poll `pg_stat_activity`
    while restarting/reconciling the operator and stop/report if any
    operator-pod connection to `5432` appears. Do not add an operator
    `ipBlock` rule on `5432` without revising the design.
  - The barman-cloud plugin sidecar archives WAL to S3 over outbound HTTPS;
    that is an unmeshed external destination and needs no CNPG ingress rule.
    Its Kubernetes secret/ObjectStore reads use the pod's ServiceAccount, so
    its RoleBinding must include the new SA.
- Istio ambient facts:
  - ztunnel L4 `AuthorizationPolicy` matches `source.principals` and
    `source.namespaces` from the HBONE source identity; for plaintext
    connections those values are empty, and only `source.ipBlocks` (source
    address) / `destinationPorts` match. Kubelet health probes are SNAT'd to
    `169.254.7.127` and explicitly bypass Istio policy enforcement, but still
    need the Kubernetes NetworkPolicy link-local allowance.
  - Kubernetes NetworkPolicy sees HBONE as TCP `15008` with the source pod IP
    preserved, and for meshed HBONE traffic it sees nothing else: only the
    outer port, never the inner workload port or the identity. Per the
    runbook pattern, a transitional NetworkPolicy allows only outer `15008`
    from source-specific meshed peers; inner workload ports appear only in
    rules for the unmeshed source-selector/`ipBlock` callers whose port is
    being narrowed (CNPG operator `8000`, Prometheus `9187`), plus
    link-local `169.254.7.127/32` on probe ports. Never pair an inner app
    port with `15008` for meshed sources (that fails open if ztunnel capture
    is lost); Istio enforces the inner port via AuthorizationPolicy
    principals.
  - Enrollment today is pod-level (`istio.io/dataplane-mode: ambient` on the
    pod template) everywhere, with no namespace labeled; the runbook's
    enrollment target is the namespace, deferred until every pod in it has
    its own ALLOW policy (runbook pattern rule 6).
  - **The NetworkPolicy merged in PR 1 (#1823) still has the old
    inner-port-paired shape** (`5432`+`15008` on the Vikunja/bootstrap rule
    and `5432`/`8000`+`15008` on the CNPG self rule). PR 4 must narrow the
    live manifest to the target shape in Decision 5; until then the live
    NetworkPolicy does not match this design's rules.
  - Calico `workloadSourceSpoofing` stays at its default (`Disabled`) on
    `FelixConfiguration/default` because Istio 1.32.2 adds no
    `cni.projectcalico.org/allowedSourcePrefixes` annotation and no pod
    carries one; only if RPF drops are actually observed, add the Felix gate
    and the narrow PodCIDR annotation (`192.168.224.0/20`) together, plus an
    admission-restriction follow-up.
  - Existing installed cluster PodCIDR is `192.168.224.0/20` (Calico
    `default-ipv4-ippool`). The cluster is IPv4 single-stack.
  - Operator plaintext status traffic and Prometheus plaintext scrape traffic
    cannot be authenticated by ztunnel; the design uses `source.ipBlocks:
    192.168.224.0/20` on read-only ports `8000`/`9187` and relies on the
    source-specific Kubernetes NetworkPolicy to restrict which pods may reach
    those ports. The status port's sensitive endpoints require the operator
    client certificate; port `5432` remains principal-only and rejects
    plaintext.
- `192.168.224.0/20` matches the existing cluster PodCIDR; do not use
  `0.0.0.0/0` or the Service CIDR.

## Approaches considered

| Approach | What it changes | Tradeoffs | Decision |
| --- | --- | --- | --- |
| **A. Enroll CNPG instances + bootstrap Job; keep operator/Prometheus unmeshed** | Dedicated SA, transitional source-specific NetworkPolicy (outer `15008` only for meshed peers; inner ports only for the unmeshed operator `8000`, Prometheus `9187`, and link-local probe selectors), ALLOW policy with principal rules for 5432/8000 + pod-CIDR rules for operator 8000 and Prometheus 9187, enroll bootstrap Job with SA `vikunja`. | Smallest blast radius; operator and Prometheus remain unchanged; plaintext status/metrics ports rely on NetworkPolicy because ztunnel cannot authenticate non-mesh sources; `ipBlocks` is broad within the PodCIDR for those two read-only ports. | **Chosen.** |
| B. Also enroll CNPG operator and/or Prometheus | Enroll `cnpg-controller-manager` and/or `prometheus-*` pods so they get HBONE identities and principal rules. | Removes plaintext allowances, but modifies vendored CNPG operator / monitoring stack, adds ztunnel dependency to the control plane and all monitoring, and affects every other CNPG cluster / scrape target; larger scope and failure blast radius. | Rejected for this phase; possible future follow-up. |
| C. Leave CNPG out of mesh | Status quo; no changes. | Leaves DB connections (except Postgres TLS) without Istio mTLS identity and no L4 allowlist; does not meet the goal. | Rejected. |
| D. Enroll CNPG using the existing `default` SA | Only add pod labels/policies using `cluster.local/ns/default/sa/default`. | Principal shared by many default-namespace workloads; CNPG RBAC role already lets the default SA read database/TLS/S3 secrets. Not a workload-distinct identity. | Rejected. |
| E. Keep bootstrap Job non-ambient and allow its plaintext traffic via a special rule | Add a NetworkPolicy source selector for the hook Job and an ipBlock allow rule on 5432. | Expands the `5432` authz rule to any PodCIDR plaintext source (relies only on NetworkPolicy) and leaves a plaintext DB client. Enrolling the Job with the existing `vikunja` SA is cleaner. | Rejected. |

## Decisions

1. **Dedicated CNPG ServiceAccount**: `ServiceAccount/default/cnpg-default`,
   `automountServiceAccountToken: false`, added to `cluster.default.yaml`.
   Set CNPG `spec.serviceAccountName: cnpg-default`; because that field is
   immutable once set, this is a permanent prerequisite migration, not a
   rollback-able enrollment toggle.
2. **RoleBinding migration workaround**: before switching the cluster spec,
   pre-add `cnpg-default` as a subject to `RoleBinding/default` and
   `RoleBinding/default-barman-cloud` (the CNPG Create-only RoleBinding bug),
   then after the rolling update verify both instance-manager and barman
   permissions and remove the old `default` ServiceAccount subject. The
   ServiceAccount's Kubernetes RBAC allows reading CNPG secrets only for
   `cnpg-default` afterwards. RoleBindings are operator-generated, not
   committed as duplicate manifests.
3. **CNPG identity labels**: add
   `spec.inheritedMetadata.labels: {istio.io/dataplane-mode: ambient}` and
   trigger one controlled CNPG rolling restart with a documented
   `kubectl.kubernetes.io/restartedAt` annotation value committed in PR 3.
   The annotation is rollout-only: after PR 3 live verification confirms both
   pods recreated and healthy, PR 4 removes it from `cluster.default.yaml`
   and ArgoCD syncs the removal. CNPG only compares the restart annotation
   when it exists on the Cluster, and does not remove inherited annotations
   from existing pods; removing it therefore does not trigger another rollout
   and avoids ArgoCD selfHeal reverting a future manual restart to an old
   committed value. The rolling update restarts replicas first and the
   primary last; under `primaryUpdateMethod: switchover`, CNPG promotes the
   recreated replica and switches over only once its streaming replication is
   active, then recreates the old primary. Expect a brief switchover/connection
   reset, not an in-place primary restart. Pre-stage NetworkPolicy +
   AuthorizationPolicy before this rollout.
4. **Bootstrap Job enrollment**: update the existing ArgoCD hook Job in
   `application.vikunja.yaml` with pod template labels
   `app.kubernetes.io/component: vikunja-bootstrap` and
   `istio.io/dataplane-mode: ambient`, `serviceAccountName: vikunja`, and
   `automountServiceAccountToken: false`. Its existing `vikunja` DB role and
   script are unchanged; it now reaches Postgres over HBONE as
   `default/sa/vikunja`.
5. **NetworkPolicy**: one `NetworkPolicy/cnpg-default` in
   `cluster.default.yaml` selecting `cnpg.io/cluster: default` pods,
   transitional per the runbook pattern (meshed peers get outer `15008`
   only; inner ports only for the unmeshed selectors being narrowed):
   - same-namespace pod selectors matching Vikunja app labels
     (`app.kubernetes.io/name: vikunja`, `app.kubernetes.io/instance: vikunja`)
     or the bootstrap Job component label → TCP `15008` only (outer HBONE;
     the inner `5432` for these meshed callers is enforced by
     AuthorizationPolicy principals);
   - same-namespace CNPG pod selector `cnpg.io/cluster: default` → TCP
     `15008` only (outer HBONE for streaming replication and peer isolation
     HTTPS; inner `5432`/`8000` are enforced by AuthorizationPolicy
     principals — do not pair them with `15008`);
   - `namespaceSelector monitoring` + pod label
     `app.kubernetes.io/name: prometheus` → TCP `9187` (plaintext scrape);
   - `namespaceSelector cnpg-system` + pod label
     `app.kubernetes.io/name: cloudnative-pg` → TCP `8000` (operator status);
   - `ipBlock 169.254.7.127/32` → TCP `8000` (kubelet probes).
   No `from`-less rule; no egress restriction; do not add open `15008`.
   **Note:** the NetworkPolicy merged in PR 1 (#1823) still has the old
   inner-port-paired shape; PR 4 narrows the live manifest to these target
   rules.
6. **AuthorizationPolicy**: add
   `istio-authorizationpolicy-cnpg-default.yaml` defining
   `AuthorizationPolicy/default/cnpg-default-allow` selecting
   `cnpg.io/cluster: default` with `action: ALLOW` and exactly:
   - principal `cluster.local/ns/default/sa/vikunja` → port `5432`;
   - principal `cluster.local/ns/default/sa/cnpg-default` → ports `5432` and
     `8000`;
   - `source.ipBlocks: 192.168.224.0/20` → ports `8000` and `9187`.
   The ipBlock rule is the explicit, documented exception for non-mesh
   operator/Prometheus because ztunnel L4 cannot match their identity; the
   source-specific CNPG NetworkPolicy restricts plaintext to those peers.
   Port `5432` has no ipBlock rule, so plaintext DB clients are rejected even
   with matching pod labels.
7. **Phase order**: PR 1 pre-stages SA, NetworkPolicy, AuthorizationPolicy and
   enrolls the bootstrap Job while CNPG is still unmeshed; PR 2 migrates CNPG
   ServiceAccount and RoleBindings while CNPG remains unmeshed; PR 3 enrolls
   CNPG pods with a controlled rolling restart; PR 4 audits live traffic,
   narrows `NetworkPolicy/cnpg-default` to the target shape (outer
   `15008`-only rules for meshed sources, preserving the unmeshed
   operator/Prometheus/link-local rules), removes the rollout-only
   `restartedAt` annotation, and updates
   `docs/istio-ambient-runbook.md`. One PR per task; wait for merge, ArgoCD
   sync, and live verification before the next.
8. **Guideline alignment (2026-12-21 reconciliation)**: this design follows
   the runbook "NetworkPolicy and AuthorizationPolicy pattern": one policy
   layer per workload; AuthorizationPolicy principals + ports as the only
   access policy for meshed workloads under the live `allow-nothing` default
   deny (fail-closed: removing a sole ALLOW policy denies captured inbound
   traffic; removing `allow-nothing` restores default-allow); transitional
   NetworkPolicy only where an unmeshed PodCIDR `ipBlock` caller must be
   narrowed (CNPG operator status, Prometheus scrape), with outer `15008`
   -only rules for meshed peers and link-local probe allowances; Calico sees
   only outer `15008` for HBONE and cannot enforce inner ports or identities
   (record the denying layer); `workloadSourceSpoofing` stays Disabled with
   the Felix-gate + narrow PodCIDR-annotation + admission follow-up only as
   an observed-RPF contingency; pod-level staged enrollment now with the
   runbook's namespace target deferred.
9. **Rollback**: PR 3 → PR 1. PR 2 (dedicated SA) is permanent and is not
   reverted unless the CNPG cluster is recreated; keep `cnpg-default` and its
   RoleBindings through any rollback. Because the mesh-wide default-deny
   (`istio-system/allow-nothing`) applies to every enrolled workload, removing
   the sole CNPG ALLOW policy while the pods are still enrolled denies their
   captured inbound traffic (fail-closed), not default-allow. Complete the PR 3
   label removal and rolling restart until all CNPG pods are unmeshed before
   reverting PR 1 policies; removing `allow-nothing` itself would restore
   default-allow (security relaxation). Reverting PR 1
   removes the CNPG NetworkPolicy/AuthorizationPolicy and returns the
   bootstrap Job to its prior non-ambient config; CNPG remains on
   `cnpg-default` but unmeshed. **After PR 2 merges, PR 1 is only partially
   revertible:** `ServiceAccount/cnpg-default` is declared in PR 1 but is now
   required by the permanent `spec.serviceAccountName`; keep the SA manifest
   in Git and let ArgoCD keep the SA while reverting only the policies and
   bootstrap-Job changes. A full Git revert of PR 1 after PR 2 would prune
   the SA and break future CNPG pod creation.

## Rollout phases (one PR per phase)

### PR 1 — Pre-stage CNPG identity, NetworkPolicy, AuthorizationPolicy, and enroll bootstrap Job

> **Historical note:** PR 1 merged as #1823 with the NetworkPolicy in the
> old inner-port-paired shape (`5432`+`15008` on the Vikunja/bootstrap rule
> and `5432`/`8000`+`15008` on the CNPG self rule); the target shape in
> Decision 5 did not exist yet. PR 4 narrows the live NetworkPolicy to the
> target shape.

**Files:**
- Modify: `cluster.default.yaml` (add `ServiceAccount/cnpg-default`,
  `NetworkPolicy/cnpg-default`)
- Create: `istio-authorizationpolicy-cnpg-default.yaml`
- Modify: `application.vikunja.yaml` (bootstrap hook Job pod labels,
  `serviceAccountName`, `automountServiceAccountToken`; update comments)

**Verification:** ArgoCD root Synced; `cnpg-default` SA exists with
automount false; CNPG pods still on `default` SA and non-ambient; existing
Vikunja→CNPG, replication, operator status, Prometheus scrape, and Barman
backup continue working; bootstrap Job hook succeeds with the new labels and
SA; AuthorizationPolicy exists and is accepted/inert (CNPG unmeshed);
NetworkPolicy blocks an unauthorized plaintext probe while allowing expected
sources.

**Rollback:** if PR 2 has not been applied, reverting PR 1 removes the SA,
policies, and bootstrap-Job enrollment. If PR 2 has been applied, revert
only the NetworkPolicy, AuthorizationPolicy, and bootstrap-Job changes while
keeping the `ServiceAccount/cnpg-default` manifest in Git; never prune that SA
while `spec.serviceAccountName: cnpg-default` is set.

### PR 2 — Migrate CNPG to dedicated ServiceAccount

**Files:**
- Modify: `cluster.default.yaml` (`spec.serviceAccountName: cnpg-default`;
  comments about the immutable field and RoleBinding migration)

**Verification:** pre-patch both CNPG RoleBindings with the new SA before
merge; CNPG operator rolling-updates `default-2` then `default-1`; both pods
have `serviceAccountName: cnpg-default`, are still non-ambient; app queries,
streaming replication (`_cnpg_default_2`), operator status, Prometheus scrape,
and WAL archive succeed; rolebindings grant new SA and later remove the old
`default` SA subject; `kubectl auth can-i` checks pass for `cnpg-default` and
fail for `default`.

**Rollback:** not revertible in place because `serviceAccountName` is
immutable once set; keep the SA/RoleBindings and proceed with rollback of PR 3
and PR 1. Recreating the Cluster to remove the field is a separate destructive
operation.

### PR 3 — Enroll CNPG pods in ambient mode

**Files:**
- Modify: `cluster.default.yaml` (`spec.inheritedMetadata.labels:
  istio.io/dataplane-mode: ambient`; `metadata.annotations.kubectl.kubernetes.io/restartedAt:
  "<timestamp>"` to force the rolling restart; comments)

**Verification:** ArgoCD sync and CNPG rolling update complete; both CNPG pods
are recreated with SA `cnpg-default`, ambient label, no
`allowedSourcePrefixes`; ztunnel workload dump shows both CNPG pods
`protocol: HBONE` and service account `cnpg-default`; AuthorizationPolicy
status `ZtunnelAccepted=True`; NetworkPolicy/authz manifest assertions pass (assert the target shape from
Decision 5: outer-`15008`-only rules for meshed sources; the live manifest
still carries the old inner-port-paired #1823 shape until PR 4 narrows it —
verify observed flows rather than the old pairing);
Vikunja API/DB queries 200; replication active; peer isolation check and
operator status work; Prometheus target `up == 1`; Barman WAL archive/backup
works; bootstrap Job hook succeeds; negative Job probes prove plaintext
Vikunja/CNPG-labeled source is denied on 5432 and wrong-SA HBONE source is
denied; ztunnel logs show allowed HBONE identities and policy rejections.
Inventory inherited-label objects; verify pod `creationTimestamp`s immediately
post-sync and record whether a rollback/restart wedge intervention was
needed; never delete the primary while no ready streaming replica exists.
Replica restart/rejoin test passes; cleanup probes.

**Rollback:** PR 3 cannot be rolled back by deleting the inherited ambient
label alone because CNPG does not remove labels from existing pods. Remove
the ambient `inheritedMetadata` label and trigger a new CNPG rolling restart
(re-add/change a new `restartedAt` annotation value if PR 4 already removed
it) so pods are recreated without the ambient label; verify
app/replication/backup/metrics; keep PR 2; then partially revert PR 1 if
desired, keeping the `ServiceAccount/cnpg-default` manifest. Do not remove
`serviceAccountName`.

### PR 4 — Audit, align the CNPG NetworkPolicy to the target shape, remove rollout-only restart annotation, and update runbook

**Files:**
- Modify: `cluster.default.yaml` (narrow `NetworkPolicy/cnpg-default` to the
  target shape from Decision 5 — outer TCP `15008` only for the meshed
  same-namespace Vikunja/bootstrap and CNPG-self rules, preserving the
  unmeshed operator `8000`, Prometheus `9187`, and link-local `8000` rules;
  remove the rollout-only `kubectl.kubernetes.io/restartedAt` annotation
  added in PR 3; no other manifest changes unless audit finds an unexpected
  caller, in which case stop and report instead of broadening a rule)
- Modify: `docs/istio-ambient-runbook.md` (CNPG enrollment/identity,
  policies/NetworkPolicy table including the narrowed outer-`15008`-only
  shape, observed traffic matrix, validation commands,
  rollback/immutability notes, plaintext ipBlock explanation,
  operator/Prometheus non-mesh notes, annotation-removal lifecycle, and the
  current policy pattern/Calico `workloadSourceSpoofing`/default-deny/
  enrollment-state guidance)

**Verification:** actual live traffic matrix recorded; only expected callers
observed; no extra AuthorizationPolicy needed; `kubectl get authorizationpolicy -A`
shows existing policies (including `istio-system/allow-nothing` and
`envoy-allow-all`) plus `cnpg-default-allow`; the NetworkPolicy narrowing
syncs without breaking Vikunja/bootstrap HBONE (outer `15008`), CNPG self
replication/peer isolation, operator status, Prometheus scrape, or kubelet
probes, and without recreating CNPG pods; removal of `restartedAt` syncs to
the live Cluster without recreating CNPG pods (verify pod
names/UIDs/`creationTimestamp`s are unchanged and no rolling update occurs)
and without another restart; app, replication, backup, metrics, and operator
remain healthy; runbook updated.

## Risks, failure modes, and verification notes

- **CNPG ServiceAccount immutability and RoleBinding bug (PR 2):** setting
  `serviceAccountName` permanently changes the cluster; existing RoleBindings
  are not updated by CNPG 1.31. Mitigate by pre-adding `cnpg-default` subject
  to `RoleBinding/default` and `RoleBinding/default-barman-cloud` before merge,
  installing the SA in PR 1, verifying `can-i`/secret reads during rollout,
  and removing the old `default` subject after verification. Never revert
  `serviceAccountName` in place.
- **Primary switchover during rolling updates (PR 2/PR 3):** CNPG uses
  `primaryUpdateMethod: switchover` (changed in #1836), so each rollout
  promotes a recreated replica and switches over only after its streaming
  replication is active (CNPG delays switchover when the target replica is not
  connected), then recreates the old primary; expect a brief switchover/DB
  connection reset rather than an in-place primary restart. Take a fresh
  backup / run in a maintenance window; verify replication, app reconnection,
  and backups afterwards. Do not roll both changes simultaneously if
  troubleshooting.
- **Mixed enrollment window (PR 3):** CNPG's metadata reconciler patches
  `inheritedMetadata` labels onto existing pods in place before recreating
  them (`pkg/reconciler/instance/metadata.go`, verified in CNPG 1.31 source).
  Under in-pod CNI capture, a pod carrying the label is immediately treated as
  an HBONE destination even though the old pod has no in-pod capture or 15008
  listener. Breakage can therefore start at label-patch time, before the
  replica is recreated and the switchover happens: new DB connections fail,
  and a recreated replica may not become Ready while the still-uncaptured-but-
  labelled primary cannot accept streaming over HBONE, which can stall the
  rollout before switchover. Reserve a maintenance window sized for the whole
  sequence (label patch through both recreated pods), watch pod
  `creationTimestamp`s immediately after merge to confirm recreation actually
  started, and do not delete the primary while no ready streaming replica
  exists. If a recreated replica is not Ready, wait at least `startDelay`
  (300s) plus WAL catch-up, inspect the replica/CNPG/ztunnel logs, and if
  still wedged roll back enrollment (remove the ambient `inheritedMetadata`
  label and trigger a fresh controlled restart with a new `restartedAt`
  value) or recreate only the wedged replica. Verify all old pods are gone,
  new pods have CNI capture, ztunnel shows HBONE for both, and no traffic is
  left on the old pod identity. For rollback, deleting the label does not
  remove it from existing pods; trigger another rolling restart and verify new
  pods are unlabelled.
- **Plaintext operator/Prometheus allowlist:** ambient ALLOW policies cannot
  authenticate plaintext, so rules on `8000` (operator) and `9187` (Prometheus)
  use `source.ipBlocks: 192.168.224.0/20`. NetworkPolicy restricts plaintext
  sources to `cnpg-system` pods labeled `app.kubernetes.io/name:
  cloudnative-pg` (operator) and `monitoring` Prometheus pods. The
  `app.kubernetes.io/name: prometheus` selector intentionally matches the
  repo convention and admits both `prom-kp-prometheus` and `prometheus-ext`
  pods in `monitoring`; only `prom-kp-prometheus` selects the Postgres
  PodMonitor today (`prometheus-ext` does not), and the PodCIDR ipBlock is
  shared. Keep both layers consistent. Do not add a from-less `8000`/`9187`
  rule. Before PR 1 merges, verify the operator→`5432` assumption (source says
  status port 8000 only, but CNPG networking docs/sample and weknora policy
  mention 5432; repeat before PR 3 if operator/config changes); after
  enrollment verify operator status and Prometheus `up` and stop/amend the
  design if a connection appears rather than broadening a rule ad hoc.
- **Inherited label scope (PR 3/4):** `inheritedMetadata` applies to objects
  generated for the Cluster. Services/PVCs/PDBs only carry inert labels, but
  any future operator-generated Job pod that inherits both
  `cnpg.io/cluster: default` and the ambient label would be CNI-captured at
  creation and selected by `cnpg-default-allow` without a matching rule.
  Inventory objects carrying the ambient label after enrollment and document
  this caveat in the runbook next to the authz rule.
- **Bootstrap Job and hook ordering:** adding `serviceAccountName: vikunja` to
  the ArgoCD Sync hook requires SA `default/vikunja` to exist (created by root
  `vikunja.yaml`); verify on live cluster after sync and watch the hook log.
  The Job needs both the component label (for the NetworkPolicy's
  outer-`15008` meshed-peer rule) and ambient label (for HBONE identity),
  and must remain Job-owned with no Service endpoint exposure. Without the
  component label the Job's pod would not be admitted on outer `15008` once
  the NetworkPolicy is narrowed to the target shape.
- **CNPG peer isolation port 8000:** instance manager liveness pings peers on
  port 8000. The inner HBONE port is enforced by the AuthorizationPolicy
  principal rule (`cnpg-default` principal → ports `5432`, `8000`); do not
  add `8000` to the meshed CNPG-self NetworkPolicy rule alongside `15008`
  (no inner-port + `15008` pairing). The `cnpg-system` operator selector's
  `8000` rule and the link-local probe rule cover the unmeshed callers. The
  NetworkPolicy merged in PR 1 (#1823) still pairs `8000` with `15008` in
  the self rule; PR 4 narrows it to outer `15008` only.
- **Kubelet probes:** link-local `169.254.7.127/32` must be allowed to port
  8000 in NetworkPolicy; ztunnel bypasses policy enforcement for kubelet
  probes, so do not expect an authz rule for probe traffic. If probes fail,
  inspect Calico policy and the link-local rule before changing Istio policy.
- **Barman/S3 egress:** do not add egress NetworkPolicy; Barman sidecar uses
  outbound S3 HTTPS and Kubernetes API; verify WAL archive/backup after
  enrollment, including plugin RoleBinding subject for `cnpg-default`.
- **NetworkPolicy narrowing in PR 4:** narrowing the live `cnpg-default`
  NetworkPolicy from the old inner-port-paired #1823 shape to
  outer-`15008`-only meshed rules changes enforcement: after the change,
  meshed peers reach CNPG only via outer `15008` (admitted by the
  source-specific rules), and inner `5432`/`8000` are reachable only from
  the unmeshed operator/Prometheus/link-local selectors. Verify after the
  sync: Vikunja/bootstrap HBONE `5432` flows, CNPG self
  replication/peer-isolation checks, operator status, Prometheus `up`,
  kubelet probes, and record any denials with their layer (ztunnel vs
  Calico); if a flow breaks, stop and investigate rather than re-adding
  inner-port pairings.
- **Rollout-only restart annotation:** PR 3 commits
  `kubectl.kubernetes.io/restartedAt` to trigger the Label patch + pod
  recreation; after healthy verification PR 4 removes it. Do not leave an old
  committed restart value in Git, where ArgoCD selfHeal could revert a future
  manual restart to that value and trigger an unintended rolling restart.
  Removing the annotation does not itself trigger a roll because CNPG only
  compares it when present on the Cluster; pods retain their last annotation
  and are not recreated.
- **Existing Operational constraints:** no real cert/private keys in output;
  probe Jobs must use never-true readinessGates, automount off, bounded
  deadline, explicit cleanup; validate with kubeconform/pluto/prom rules and
  manifest assertions; local Helm 3.14.3 has a known pre-existing failure on
  untouched `immich/application.immich.yaml` (CI is authoritative).
- **WeKnora remains unmeshed:** `weknora` keeps its CNPG cluster out of the
  mesh with a different policy model; do not "align" the two clusters without
  a separate design. Task 4 records this distinction in the runbook.

## What's left to the builder

- Confirm the CNPG SA migration one-time RoleBinding patch ordering with the
  live cluster before merging PR 2, and execute it without printing Secret
  values. Keep `ServiceAccount/cnpg-default` in Git after PR 2 merges.
- Before PR 1 merges, verify the operator→`5432` assumption with a live
  reconcile / `pg_stat_activity` check (or confirm from the deployed 1.31.0
  source; repeat before PR 3 if operator/config changes); stop and amend the
  design if an operator connection to `5432` appears.
- Execute each phase's positive/negative probes and record the denial layer
  (ztunnel policy log vs Calico) rather than assuming.
- After PR 3, inventory objects carrying the inherited ambient label and
  record the future-Job caveat in the runbook. Remove the rollout-only
  `restartedAt` annotation in PR 4 and verify ArgoCD sync does not recreate
  CNPG pods.
- Complete the PR 4 alignment: narrow the live `NetworkPolicy/cnpg-default`
  (merged in #1823 with the old inner-port-paired shape) to the target shape
  in Decision 5, verify flows/denials afterwards, and record the current
  policy pattern, Calico `workloadSourceSpoofing` guidance, default-deny
  behavior, and pod-level-vs-namespace enrollment state in the runbook.
- If the audit in PR 4 discovers an unexpected CNPG caller (for example a
  future monitoring job or another workload), stop and amend this design
  instead of widening the allowlist.
