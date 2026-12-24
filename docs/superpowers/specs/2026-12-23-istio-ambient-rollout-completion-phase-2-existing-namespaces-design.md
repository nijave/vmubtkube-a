# Istio ambient roll-out completion — Phase 2 existing namespaces design

Date: 2026-12-23. Status: implemented (2026-12-24). Final state and audit
record: `docs/istio-ambient-runbook.md` section 10 (final read-only audit
2026-12-24T05:20Z); final AuthorizationPolicy count 33 — the planned 32 plus
the unrelated `default/paseo-allow` added by a Paseo PR merged after this
plan's baseline.

Builds on
[`2026-12-22-istio-ambient-rollout-completion-design.md`](2026-12-22-istio-ambient-rollout-completion-design.md)
(the high-level design),
[`2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md`](2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md),
and [`docs/istio-ambient-runbook.md`](../../istio-ambient-runbook.md). This is
the Phase 2 spec the high-level design calls for: finish the namespaces already
in the mesh (`default`, `immich`, `weknora`, `thanos`), enroll the WeKnora
Postgres with its own identity, and convert `immich`, `weknora`, and `thanos`
from pod labels to namespace labels. Phases 3 and 4 stay out of scope.

## Scope

Phase 2 finishes the four namespaces that already have ambient workloads:

1. **Confirm the Phase 1 clean-up in `default`, `immich`, `weknora`, `thanos`.**
   - No `AuthorizationPolicy` has a source `ipBlock` (`192.168.224.0/20` or
     any other).
   - No ingress `NetworkPolicy` has a paired inner workload port plus `15008`
     rule.
   - `thanos-query` keeps its design rule 2 LAN-open `9090` serving rule;
     its other ports are principal-only. The receive router has no caller
     outside the mesh, so every router port is principal-only.
2. **Enroll the `weknora` Postgres with an identity separate from the app.**
   - The CNPG Cluster `weknora/weknora` currently uses ServiceAccount
     `weknora`, which is also the WeKnora app/docreader ServiceAccount.
   - Give the Postgres instance pods a dedicated ServiceAccount
     `weknora-postgres`, pre-stage the Postgres `AuthorizationPolicy`, and
     pre-stage the temporary `15008` and link-local kubelet-probe
     (`169.254.7.127/32` -> TCP `8000`) `NetworkPolicy` rules.
   - Migrate the CNPG Cluster to the dedicated ServiceAccount while it is still
     unmeshed, then capture the Postgres through the `weknora` namespace label.
   - Delete `NetworkPolicy/weknora-postgres` only after capture and flows are
     verified. Keep `NetworkPolicy/weknora-frontend` because the frontend is a
     `bypass-inbound-capture` boundary workload.
3. **Switch `immich`, `weknora`, and `thanos` from pod labels to namespace
   labels.**
   - Add `istio.io/dataplane-mode: ambient` to the Namespace objects.
   - Verify namespace-level capture and the capture alert's namespace-label
     branch before removing per-pod ambient labels.
   - Remove the per-pod ambient labels from manifests so a chart/template update
     cannot silently drop intent. Removing those labels rolls Deployments and
     StatefulSets; the namespace label keeps them captured through the rollout.
   - Keep `weknora` app/docreader, frontend, and valkey pod labels until the
     namespace label has been verified; keep `immich` and `thanos` pod labels
     until their namespace labels have been verified.
   - Account for short-lived pods in newly labeled namespaces: VolSync mover
     Jobs in `immich` and `weknora` (four `ReplicationSource` schedules, every
     30 minutes) are captured by the namespace label and are outbound-only;
     `Succeeded` pods are ignored by `IstioPodNotCaptured`.
4. **Leave `default` pod-level.**
   - Do not label the `default` namespace in Phase 2. Phase 3 accounts for its
     remaining workloads and temporary opt-outs before labeling it.
   - `default` still has pod-level ambient workloads (`vikunja`, CNPG
     `default-1`/`default-2`, and the completed bootstrap hook Job) and the
     untouched non-mesh workloads. No `default` manifest changes are in scope.

Deliberately **not** in Phase 2:

- The `default` namespace label and any workload migrations in `default`.
- Phase 3 namespaces: `papra`, `sleep-analyzer`, `nats`, `rustfs`, the rest of
  `projectcontour`, `hyperdx`, `argocd`, `woodpecker`, `default`, `media`.
- Namespace labels for `monitoring` and `cnpg-system`; `cnpg-system/barman-cloud`
  remains unmeshed.
- Splitting the WeKnora app and docreader ServiceAccounts. They share SA
  `weknora` today; Phase 2 only separates the Postgres identity from them.
  This residual shared app identity is recorded as an accepted limitation.
- Legacy LAN TLS/auth, waypoints, L7 policy, `PeerAuthentication`, egress
  policy, sidecars, or new PodCIDR/AuthorizationPolicy `ipBlock` rules. The
  only `ipBlock` allowance in Phase 2 is the temporary link-local
  `169.254.7.127/32` -> TCP `8000` kubelet-probe rule on
  `NetworkPolicy/weknora-postgres` required while that transitional policy
  exists (runbook pattern rule 4b); it is deleted with the NetworkPolicy.
- Any change to `IstioPodNotCaptured`, KSM allowlists, or Strimzi/Istio alert
  rules. The namespace-label branch, opt-outs, and duplicate-label handling
  already have promtool tests from Phase 0 and gain live inputs in this phase.
  The new `IstioPolicyDenials` and `CNPG*` alert rules are verified quiet but
  are not modified.

## Audit baseline

Read-only observations on `2026-12-23` (context
`kubernetes-admin@kubernetes`; counts are dated and replicas may drift):

- **No namespace carries `istio.io/dataplane-mode: ambient`.** 55 Running
  ambient pods plus one completed `default/vikunja-bootstrap-user` hook pod;
  all Running ambient pods have `ambient.istio.io/redirection=enabled` and no
  `cni.projectcalico.org/allowedSourcePrefixes`.
- **31 AuthorizationPolicies**, all `ZtunnelAccepted=True`; zero live source
  `ipBlocks`. **16 NetworkPolicies**, all unrelated or boundary; in scope:
  `weknora/weknora-frontend` (boundary) and `weknora/weknora-postgres` (the
  unmeshed CNPG cluster's only ingress policy).
- In-scope namespaces and pods:
  - `immich`: 5 pods — `immich-1`, `immich-2` (SA `immich`), and Deployments
    `immich-machine-learning`, `immich-server`, `immich-valkey` (chart SAs);
    all 5 ambient with pod labels. CNPG `immich/immich` is healthy with
    `readyInstances=2`; `NetworkPolicy` none. Two `ReplicationSource` objects
    (`immich`, `postgres-data`) schedule VolSync movers every 30 minutes.
  - `weknora`: 5 pods — ambient `valkey`, `weknora-app`, `weknora-docreader`,
    `weknora-frontend` (frontend has `ambient.istio.io/bypass-inbound-capture:
    "true"`), and unmeshed `weknora-1` (CNPG `weknora/weknora`, SA `weknora`,
    automount false, `instances: 1`, healthy, ScheduledBackup completed
    2026-12-23 04:00Z). Two `ReplicationSource` objects (`valkey`,
    `weknora-data-files`) schedule VolSync movers every 30 minutes.
  - `thanos`: 15 ambient pods across the eight enrolled workloads: query 2,
    receive-router 2, store 2, compact 1, receive-controller 1, ingestors 5,
    caching-bucket memcached 1, index-cache memcached 1. All have pod labels;
    all 8 AuthorizationPolicies are principal-only, `thanos-query` has a
    from-less `9090` design rule 2 rule, and the router is principal-only.
  - `default`: 17 pods; ambient `vikunja-7494b945bf-bx58m` (SA `vikunja`),
    CNPG `default-1`/`default-2` (SA `cnpg-default`), and the completed
    bootstrap hook pod; the other workloads remain unmeshed. No PodCIDR
    source rules or paired `15008` rules.
- Prometheus `prometheus-prom-kp-prometheus-0`: 200 active targets, all
  healthy; **20 in-scope targets** for `immich`/`weknora`/`thanos`, all `up`.
  Both Prometheus replicas have `IstioPodNotCaptured`, `IstioPolicyDenials`,
  `CNPGBackup*`, `WeKnora*`, `PrometheusExt*`, and OTel alert rules healthy;
  no Phase 2-related alerts firing. Existing unrelated alerts at audit time:
  `KuredRebootRequiredTooLong`, `NodeRootDiskHigh`, `NodeSystemSaturation`,
  `Watchdog`.
- WeKnora split facts: live `RoleBinding/weknora` and
  `RoleBinding/weknora-barman-cloud` both name subject
  `ServiceAccount/weknora/weknora`; CNPG 1.31 `createRoleBinding` is
  create-only and does not migrate existing RoleBindings when
  `spec.serviceAccountName` changes. `spec.serviceAccountName` is immutable
  once set. The CNPG instance pod uses a projected `kube-api-access` token and
  `automountServiceAccountToken: false`; the barman sidecar is a native
  initContainer using that pod token.

## Decisions

References to `design rule N` mean the high-level design's Decision rules;
`runbook pattern rule N` mean the numbered rules in
`docs/istio-ambient-runbook.md`.

1. **Order: prove namespace labeling on existing workloads, then WeKnora.**
   - First label `immich` and clean its pod labels.
   - Then label `thanos` and clean its pod labels in three rollout batches:
     memcached caches; query/router/controller Deployments; store/compact/ingestor
     StatefulSets.
   - Then prepare and migrate the WeKnora Postgres identity, label `weknora`
     (which dynamically captures the Postgres), retire
     `NetworkPolicy/weknora-postgres`, and clean WeKnora pod labels.
   - Finish with a final audit/runbook update.
   Rationale: `immich` and `thanos` have no unmeshed pods and exercise the
   namespace-label/capture-alert path with reversible label-only changes before
   the only new capture in Phase 2. WeKnora last keeps the single-instance
   Postgres migration and its brief downtime away from the other changes.

2. **Namespace labels are the enrollment source of truth.**
   - Add `istio.io/dataplane-mode: ambient` to
     `immich/namespace.immich.yaml`, `weknora/namespace.weknora.yaml`, and
     `namespace.thanos.yaml`.
   - Istio 1.32.2 captures existing pods when a namespace label is added:
     the istio-cni node agent watches Namespaces and enqueues all pods in the
     namespace (`enqueueNamespace` in `cni/pkg/nodeagent/informers.go`); the
     official ambient documentation likewise says no restart is needed to add
     an application/namespace to the mesh. No pod template change is needed
     for the namespace label itself.
   - Namespace labels also capture future pods including VolSync mover Jobs and
     CronJobs. There are no opt-outs in `immich`, `weknora`, or `thanos`; every
     workload and mover pod in them is intended to be captured. Mover pods are
     outbound-only and need no `AuthorizationPolicy`; `IstioPodNotCaptured`
     ignores `Succeeded` pods. If a future workload needs to stay out, it must
     use an explicit pod `istio.io/dataplane-mode: none` opt-out and policy
     review rather than being silently missed.

3. **Separate namespace labeling from pod-label cleanup.**
   - For each namespace, first merge the namespace-label-only change, wait for
     ArgoCD sync, and verify the namespace label, dynamic capture of every
     existing pod, the namespace-label KSM series, capture-alert quietness, and
     the existing flows.
   - Then merge a second change removing per-pod ambient labels from the
     workload manifests. Removing pod template labels changes pod templates and
     causes controller rollouts; the live namespace label keeps the new pods
     captured. This keeps rollback of the namespace-label addition trivially
     reversible while pod labels still exist.
   - The `weknora` namespace label additionally captures the unmeshed Postgres.
     The other four WeKnora pods keep their pod labels until after the
     Postgres capture, `NetworkPolicy/weknora-postgres` retirement, and
     namespace verification complete.

4. **WeKnora Postgres identity and policy.**
   - Add `ServiceAccount/weknora/weknora-postgres` with
     `automountServiceAccountToken: false`. CNPG references it through
     `spec.serviceAccountName: weknora-postgres`; CNPG projects its existing
     explicit `kube-api-access` token for the instance manager and barman
     sidecar. The app/docreader SA remains `weknora`; valkey remains `valkey`;
     frontend remains `weknora-frontend`.
   - Pre-patch the live CNPG-generated RoleBindings `weknora` and
     `weknora-barman-cloud` to add subject
     `ServiceAccount/weknora/weknora-postgres` before the CNPG spec change.
     After the Postgres pod rolls and is verified on the new SA, remove the
     old `ServiceAccount/weknora/weknora` subject from both RoleBindings and
     verify `kubectl auth can-i` allows the new SA the CNPG secret/cluster/
     object-store operations and denies the old app SA the CNPG secret read.
     RoleBindings are operator-generated and stay out of Git, matching the
     CNPG `default` migration.
   - `ServiceAccountName` is immutable once set. The migration is a permanent
     prerequisite, not a reversible enrollment toggle. Never remove
     `serviceAccountName`, `weknora-postgres`, or its RoleBindings in a
     rollback; preserving them avoids an unrecoverable cluster update.
   - Add `AuthorizationPolicy/weknora-postgres-allow` selecting
     `cnpg.io/cluster: weknora`, action `ALLOW`, with exactly these
     principal-only rules:

     | Source principal | Destination ports |
     |---|---|
     | `cluster.local/ns/weknora/sa/weknora` (app/docreader SA) | `5432` |
     | `cluster.local/ns/weknora/sa/weknora-postgres` (Postgres self) | `5432`, `8000` |
     | `cluster.local/ns/cnpg-system/sa/cnpg-manager` (CNPG operator) | `8000` |
     | `cluster.local/ns/monitoring/sa/prom-kp-prometheus` | `9187` |

     No source `ipBlock`, no from-less rule, and no `15008` in the
     AuthorizationPolicy. As with `default` and `immich`, the operator uses
     status port `8000`; `5432` is allowed only to the app SA and the Postgres
     own SA. Verify the operator reconciles after capture; if it needs `5432`,
     stop and report rather than silently widening the rule.
   - Pre-stage the temporary `15008` and link-local probe ingress rules on
     `NetworkPolicy/weknora-postgres` in the policy-only PR, before the
     namespace-label capture. The `15008` rule is outer-only (`ports: [{protocol:
     TCP, port: 15008}]`), with source selectors for the WeKnora app/docreader
     pods, the CNPG cluster pods themselves, the `cnpg-system` CNPG operator
     pods, and the `monitoring` Prometheus pods. Add a separate rule from
     `ipBlock.cidr: 169.254.7.127/32` to TCP `8000` for kubelet probes: once the
     Postgres is captured, kubelet probes are SNATed to link-local
     `169.254.7.127` and bypass ztunnel, but a NetworkPolicy selecting the pod
     would block them without this allowance (runbook pattern rule 4b). Keep
     the existing inner `5432`, `8000`, and `9187` rules until capture is
     verified; do not pair an inner port with `15008` in one rule. Pre-staging
     is a Phase 1-style refinement of design rule 9 step 2: it avoids
     cross-resource sync races and keeps the capture PR label-only; the rules
     are inert while the Postgres is unmeshed. Verify `weknora-1` stays
     `Ready=True` with unchanged restart counts after capture, and delete both
     temporary rules with the whole NetworkPolicy in the retirement PR.
   - Capture the Postgres through the `weknora` namespace label PR (label-only).
     Wait for the istio-cni node agent to add `redirection=enabled`; do not
     delete the NetworkPolicy until all flows pass. Then delete the whole
     `NetworkPolicy/weknora-postgres` document in a separate retirement PR
     and update the `weknora` NetworkPolicy header comments to describe only
     the remaining `weknora-frontend` boundary policy. Deleting it leaves the
     accepted broad link-local reach risk recorded in Phase 1.

5. **Pod-label cleanup manifests and rollout expectations.**
   - `immich`:
     - `immich/application.immich.yaml`: remove the
       `controllers.main.pod.labels.istio.io/dataplane-mode: ambient` entry and
       its comment; preserve `strategy: Recreate` and pod security context.
       This rolls `immich-server`, `immich-machine-learning`, and
       `immich-valkey`; `immich-server` and `immich-machine-learning` use
       `Recreate`, so expect brief Immich downtime and schedule a maintenance
       window.
     - `immich/cluster.immich.yaml`: remove the
       `spec.inheritedMetadata.labels.istio.io/dataplane-mode` block and
       update its comment. Per the runbook's `default` rollback record
       (`docs/istio-ambient-runbook.md` section 7), deleting the inherited
       ambient label does not unlabel running pods because CNPG does not remove
       labels from existing pods; expect the live `immich-1`/`immich-2` pod
       labels to remain until natural recreation. The namespace label is
       authoritative for capture; do not trigger a pod roll solely to remove
       residual metadata.
   - `thanos`:
     - Remove `valuesObject.podLabels` from
       `application.thanos-caching-bucket.yaml` and
       `application.thanos-index-cache.yaml`.
     - Remove the ambient pod-template label from
       `thanos/thanos-query-deployment.yaml`,
       `thanos/thanos-receive-router-deployment.yaml`,
       `thanos/thanos-receive-controller-deploy.yaml`,
       `thanos/thanos-store-statefulSet.yaml`,
       `thanos/thanos-compact-statefulSet.yaml`, and
       `thanos/thanos-receive-ingestor-default-statefulSet.yaml`.
     - Split cleanup into memcached (two Deployments), query/router/controller
       (three Deployments), and store/compact/ingestor (three StatefulSets) so
       each rollout has its own verification gate and rollback. Keep all
       existing ServiceAccounts, automount settings, PDBs, HPAs, ports,
       policies, and the query `9090` from-less design rule 2 rule unchanged.
   - `weknora`:
     - Remove `podLabels` ambient from `weknora/application.weknora-app.yaml`
       (`app` and `docreader`) and `weknora/application.weknora-valkey.yaml`.
     - Remove only the ambient label from `weknora/frontend.yaml`'s pod
       template; preserve `ambient.istio.io/bypass-inbound-capture: "true"`,
       its `weknora-frontend` `NetworkPolicy`, its `weknora-frontend-allow-all`
       `AuthorizationPolicy`, and its LAN service.
     - Update stale comments in these files and
       `weknora/istio-authorizationpolicies.yaml` / `weknora/networkpolicies.yaml`
       that still say the CNPG cluster stays unmeshed.
     - Do not add `inheritedMetadata` ambient labels to the WeKnora CNPG
       Cluster; it is captured by the namespace label.

6. **Verification gates.**
   - Every capture/namespace change: verify ArgoCD Application
     Synced/Healthy (and root/child applications as applicable), pod UIDs and
     annotations, `redirection=enabled`, no `allowedSourcePrefixes`, all
     expected APs `ZtunnelAccepted=True`, zero live AP `ipBlocks`, no
     `default` changes, and no unexpected NetworkPolicy changes. Repeat the
     complete normalized exact-shape assertions for
     `AuthorizationPolicy/weknora-postgres-allow` (action/selector/rule
     count/one source and operation per rule/exact principals and ports/no
     ipBlock or extra keys) and `NetworkPolicy/weknora-postgres` (exact
     podSelector/policyTypes/rule and peer selectors for `15008`, probe,
     inner rules) against live objects before capture and before retirement.
   - Namespace-label verification: namespace label live; KSM
     `kube_namespace_labels{label_istio_io_dataplane_mode="ambient"}` has the
     expected three namespaces on both Prometheus replicas; evaluate the
     alert's intent side independently and require its deduplicated KSM UID set
     to equal the Kubernetes-derived Running non-hostNetwork expected set;
     evaluate the captured-annotation KSM UID set and require it to equal the
     live captured UID set (retain `uid` throughout, matching the alert's
     `(namespace,pod,uid)` joins); the `IstioPodNotCaptured` rule is healthy
     with `ALERTS` zero on both `prom-kp` replicas; `IstioPolicyDenials`,
     `CNPG.*` (including `CNPGWALArchivingStalled`), `WeKnora*`,
     `PrometheusExt*`, `OtelCollector.*`, `AgentGateway.*`, and
     `AgentTraceConnector.*` rules are healthy/quiet on both replicas.
   - Service-level checks: Prometheus in-scope targets (baseline 20/20; verify
     the independently derived set after each rollout), `immich` health and
     LAN path, `weknora` LAN frontend health and app/docreader/valkey flows,
     WeKnora Postgres `5432`/`8000`/`9187` HBONE flows, `thanos` query/remote
     write/tenant freshness/historical query/cache/compactor flows, and
     `thanos-query` LAN `9090` rule unchanged. Use HBONE/ztunnel allowed logs
     rather than only port-forwards; mark idle flows as idle/untested.
   - WeKnora Postgres backup: verify CNPG healthy, `ContinuousArchiving` and
     `LastBackupSucceeded`; record the SA-migration and capture timestamps and
     require WAL archiving (`cnpg_pg_stat_archiver_last_archived_time`) after
     them, Barman backup metric
     (`barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`) >0
     present, and a completed scheduled Backup object with `completionTime`
     after both transitions (wait for the next scheduled backup if needed;
     do not close on pre-migration evidence); no `CNPG.*`/`OtelCollector.*`
     alerts and rule health `ok`; verify
     `automountServiceAccountToken: false` and the projected
     `serviceAccountToken` source still present.
   - Capacity: check every desired ztunnel pod after the namespace transitions
     and Postgres capture; stop and roll back if sustained CPU > 0.4 cores,
     memory > 400 MiB, or sustained CFS throttling appears (limits 500m/512Mi).
   - VolSync movers: after labeling `immich` and `weknora`, verify a scheduled
     mover pod created after labeling is captured (`redirection=enabled`) and
     completes (`Succeeded`) for each of the four ReplicationSources
     individually (`immich/immich`, `immich/postgres-data`, `weknora/valkey`,
     `weknora/weknora-data-files`); if no mover run occurs during a task window,
     wait for the next 30-minute schedule and verify before closing Phase 2;
     do not close on a partial sample.

7. **Rollback.**
   - **WeKnora Postgres pre-stage failure:** full revert of the policy-only PR
     is allowed only before the SA migration PR merges; the SA, AP, and
     temporary NP rules are inert while Postgres is unmeshed. After the SA
     migration, never remove `ServiceAccount/weknora-postgres` or its
     RoleBindings; while Postgres is captured, never remove
     `AuthorizationPolicy/weknora-postgres-allow`. Rollback of the temporary
     NetworkPolicy rules is conditional on capture state: before capture,
     temporarily removing the `15008`/link-local rules is safe because
     Postgres is unmeshed and the inner rules cover plaintext flows; while
     Postgres is captured and selected by the NetworkPolicy, retain both
     temporary rules or restore the complete NetworkPolicy first; remove
     temporary rules only after confirming Postgres is unmeshed and plaintext
     connectivity/probes have recovered.
   - **WeKnora SA migration:** `spec.serviceAccountName` is immutable; do not
     revert it in place. Keep `weknora-postgres` and the migrated RoleBindings
     even if later capture/policy changes are rolled back. If the live
     RoleBinding pre-patch must be withdrawn before the spec PR merges, remove
     the new subject from both RoleBindings and verify the old `weknora`
     subject still works. After merge, fail closed and forward-recover in
     place without removing the field or SA: ensure both RoleBindings contain
     the new-SA subject (re-apply the pre-patch if missing), re-run the full
     named-resource and status-subresource `can-i` matrix, inspect CNPG
     events/logs for RBAC/token errors, verify the recreated pod's
     `serviceAccountName` and projected `serviceAccountToken` source, and let
     CNPG reconcile/recreate it. Keep the old subject if it has not yet been
     removed until the new pod is Ready/healthy; if it was already removed, fix
     the new-SA RBAC/token/pod issue instead of restoring the old subject.
   - **WeKnora capture/namespace label before NetworkPolicy deletion:** revert
     the namespace-label PR; the other four WeKnora pods still carry pod
     labels and stay captured; Postgres returns unmeshed and remains protected
     by `NetworkPolicy/weknora-postgres`. Keep the pre-staged SA/AP/NP rule.
   - **WeKnora after NetworkPolicy deletion or pod-label cleanup:** restore
     `NetworkPolicy/weknora-postgres` first, and restore per-pod labels if
     cleanup was merged, allow rollouts and verify pod-label capture, then
     revert the namespace-label PR. Never remove the WeKnora Postgres ALLOW
     policy while the Postgres stays captured.
   - **Immich/Thanos cleanup:** revert the cleanup PR to restore pod template
     labels and roll controllers with capture retained by the namespace label.
     To remove a namespace label, first ensure per-pod labels are restored and
     capture is verified, then revert the namespace-label PR. Removing a
     namespace label with pod labels already stripped would unmesh the
     namespace; do not do that.
   - Keep the namespace label in place if only a single workload cleanup needs
     rollback; the rollback target is the pre-cleanup pod-label state.
   - Never remove an ALLOW policy while its workload is captured; the
     mesh-wide `istio-system/allow-nothing` default deny would fail closed.

## Risks and accepted limitations

- **WeKnora single-instance downtime.** The SA migration restarts the only
  Postgres instance; WeKnora app/docreader DB access is briefly unavailable.
  Schedule the task during low activity; verify the last completed backup and
  `ContinuousArchiving`/`LastBackupSucceeded` before and after; do not claim
  HA. The existing `CNPGBackup*` alerts catch backup/WAL regressions.
- **WeKnora app/docreader share SA `weknora`.** They remain a single
  AuthorizationPolicy principal; the Postgres gets its own SA, but any future
  split of docreader requires a separate SA change and policy update. Record
  as a follow-up if least-privilege separation between app and docreader is
  needed.
- **CNPG immutable ServiceAccount and RoleBinding bug.** `serviceAccountName`
  cannot be unset in place; CNPG 1.31 does not migrate existing RoleBindings.
  Pre-patch both RoleBindings before merge, verify RBAC and backups, and keep
  the dedicated SA in rollback.
- **Namespace labels capture future pods.** VolSync movers, CronJobs, and any
  future workload created in `immich`, `weknora`, or `thanos` inherit ambient
  capture and mesh-wide default-deny; new workloads need an ALLOW policy or an
  explicit pod opt-out. The capture alert now stays effective for these
  namespaces even if a chart drops a pod label.
- **Immich CNPG label residue.** Removing `inheritedMetadata` leaves the
  ambient label on already-running `immich-1`/`immich-2` pods, matching the
  runbook's recorded `default` CNPG behavior that CNPG does not remove labels
  from existing pods; they stay captured by the namespace label regardless.
  Accept the residual pod label until natural pod recreation; do not force an
  extra database restart solely for metadata cleanup.
- **WeKnora frontend boundary.** `weknora-frontend` keeps
  `bypass-inbound-capture`, its `weknora-frontend` NetworkPolicy, and the
  allow-all meshed inbound AuthorizationPolicy. LAN ingress is controlled by
  nginx TLS/application login, not ztunnel. During Task 9–10,
  `NetworkPolicy/weknora-postgres` keeps a temporary link-local
  `169.254.7.127/32` -> `8000` probe rule so kubelet probes continue to pass;
  it is deleted with the NetworkPolicy after capture is verified.
- **Link-local reach after WeKnora NP deletion.** Deleting
  `NetworkPolicy/weknora-postgres` matches Phase 1's accepted link-local
  reach risk: host-network processes on the same node can reach Postgres
  ports through `169.254.7.127/32` and bypass ztunnel. Node access control is
  the boundary.
- **Capture alert/KSM limits.** `kube_pod_labels`, `kube_pod_annotations`, and
  `kube_namespace_labels` are dropped from Thanos remote write; use local
  `prom-kp` queries. The alert's namespace branch is live after this phase,
  but unplanned reboot loss of in-pod rules remains a separate Phase 0
  limitation.
- **Deferred work.** `default` namespace label and its workload audit, Phase 3
  namespaces, `monitoring`/`cnpg-system` namespace labels, `barman-cloud`,
  legacy LAN TLS/auth, waypoints/L7/`PeerAuthentication`/egress policy remain
  future phases/follow-ups.

## Files changed (implementation outline)

- `immich/namespace.immich.yaml` — namespace ambient label.
- `immich/application.immich.yaml` — remove pod-level ambient label; update
  comment.
- `immich/cluster.immich.yaml` — remove inherited ambient label; update
  comment.
- `namespace.thanos.yaml` — namespace ambient label.
- `application.thanos-caching-bucket.yaml`,
  `application.thanos-index-cache.yaml` — remove memcached `podLabels`.
- `thanos/thanos-query-deployment.yaml`,
  `thanos/thanos-receive-router-deployment.yaml`,
  `thanos/thanos-receive-controller-deploy.yaml`,
  `thanos/thanos-store-statefulSet.yaml`,
  `thanos/thanos-compact-statefulSet.yaml`,
  `thanos/thanos-receive-ingestor-default-statefulSet.yaml` — remove ambient
  pod-template labels.
- `weknora/namespace.weknora.yaml` — namespace ambient label.
- `weknora/cluster.weknora.yaml` — add `ServiceAccount/weknora-postgres`;
  set `spec.serviceAccountName: weknora-postgres`.
- `weknora/istio-authorizationpolicies.yaml` — add
  `weknora-postgres-allow`; update cross-workload comments.
- `weknora/networkpolicies.yaml` — pre-stage temporary Postgres `15008` and
  link-local `169.254.7.127/32` -> `8000` probe rules, then delete
  `NetworkPolicy/weknora-postgres` and retain the frontend boundary policy.
- `weknora/application.weknora-app.yaml`,
  `weknora/application.weknora-valkey.yaml`, `weknora/frontend.yaml` — remove
  pod-level ambient labels; update comments.
- `docs/istio-ambient-runbook.md` — final Phase 2 audit/final-state record,
  validation commands, rollback, and deferred follow-ups.
- `docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md`
  and the matching plan — this spec and execution plan.

No change: `istio-alerts.yaml`, `.ci/test/prom-rules/*`, default namespace
manifests, `thanos/istio-authorizationpolicies.yaml`, `immich/istio-authorizationpolicies.yaml`,
ArgoCD Application sync policies, or any Phase 3 namespace.
