# Istio ambient roll-out completion — Phase 3A first new-namespace group design

Date: 2026-12-25. Status: implemented (2026-12-26). Final read-only audit
recorded at 2026-12-26T04:10Z (context `kubernetes-admin@kubernetes`): 56/56
Applications Synced/Healthy (55 baseline plus the unrelated `gickup` app from
PR #2000), 8 namespace ambient labels, 40 AuthorizationPolicies all
`ZtunnelAccepted=True` (zero source `ipBlocks`, no `15008` in AP rules),
11 NetworkPolicies (10 expected from the Phase 3A baseline plus
`gickup/deny-ingress` added by the unrelated PR #2000), and 75 Running
ambient pods with an empty expected/live diff. The chart value corrections
found during Tasks 7/9 are already recorded in the NATS/RustFS decisions
below (`statefulSet.merge.spec.updateStrategy` path;
`{type: OnDelete, rollingUpdate: null}` and the explicit RollingUpdate
restore form). The full record is in `docs/istio-ambient-runbook.md`
section 11.

Builds on
[`2026-12-22-istio-ambient-rollout-completion-design.md`](2026-12-22-istio-ambient-rollout-completion-design.md)
(the high-level design),
[`2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md`](2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md),
and [`docs/istio-ambient-runbook.md`](../../istio-ambient-runbook.md). This spec
is the first sub-phase of high-level Phase 3: it covers the first
"new namespaces, smallest first" group only. Later Phase 3 groups stay out of
scope.

## Scope

Phase 3A enrolls the first high-level Phase 3 group, in the design's order:

1. `papra` — `papra`, `docling`.
2. `sleep-analyzer` — `sleep-worker`, three `sleep-stager-*` Deployments,
   `sleep-web`.
3. `nats` — three server pods and `nats-box`.
4. `rustfs` — four `rustfs` StatefulSet pods, `rustfs-metrics`, and the
   short-lived `rustfs-config` reconcile pods (both CronJob Jobs and ArgoCD
   Sync-hook Jobs).
5. `projectcontour` — the remaining `contour` Deployment; keep the existing
   Envoy, `python-envoy-authz`, and `otel-collector` enrollment and policies.

For each namespace: pre-stage identities, AuthorizationPolicies, and
transitional NetworkPolicy rules while unmeshed; add the namespace ambient
label; verify capture and flows; then retire ingress `NetworkPolicy` layers in
a separate change (keeping `papra`/`docling` egress isolation). For
`projectcontour`, remove the existing pod-level ambient labels only after the
namespace label and `contour` policy have passed verification.

Deliberately **not** in Phase 3A:

- High-level Phase 3 later groups: `hyperdx`, `argocd`, `woodpecker`,
  `default`, `media`.
- Namespace labels for `monitoring` and `cnpg-system`, `barman-cloud`
  enrollment/opt-out, or the WeKnora app/docreader ServiceAccount split.
- Legacy LAN endpoint TLS/auth changes, waypoints, Gateway API, L7 policy,
  sidecars, `PeerAuthentication`, new egress policies beyond preserving the
  existing `papra`/`docling` egress isolation, or any new PodCIDR/AP `ipBlock`.
  The only `ipBlock` entries in Phase 3A are the temporary link-local
  `169.254.7.127/32` kubelet-probe NetworkPolicy rules listed in Decision 4,
  all deleted with their respective NetworkPolicies.
- Changes to `istio-alerts.yaml`, the KSM allowlists in
  `application.kube-prometheus.yaml`, promtool tests, CNPG, or any later
  Phase 3 namespace manifest.

## Audit baseline

Read-only observations on 2026-12-25 (context
`kubernetes-admin@kubernetes`; counts are dated and pods may drift):

- Cluster: **55/55 Applications Synced/Healthy**, **3 namespace ambient
  labels** (`immich`, `weknora`, `thanos`), **57 Running ambient pods**,
  **33 AuthorizationPolicies**, **15 NetworkPolicies**.
- Group 1: **26 Running pods** across 5 namespaces; **8 already ambient** in
  `projectcontour` (5 Envoy, 2 `python-envoy-authz`, 1 `otel-collector`) and
  **18 newly captured**; `0` ambient pods in the other four namespaces.
  `projectcontour` currently has 3 existing AuthorizationPolicies
  (`envoy-allow-all`, `python-envoy-authz-allow`, `otel-collector-allow`).
- Group 1 has **7 NetworkPolicies** (none currently allow `15008`):
  - `papra`: chart-rendered `papra` (Ingress+Egress) and static `docling`
    (Ingress+Egress).
  - `sleep-analyzer`: `allow-contour-to-sleep-web` and `deny-ingress`
    (both Ingress-only).
  - `nats`: `nats` (Ingress-only).
  - `rustfs`: `rustfs` and `rustfs-metrics` (Ingress-only, rendered through
    `application.rustfs.yaml` `extraManifests`).

Namespace details:

- **`papra`** (2 Running): `papra` uses SA `papra`, automount false, port
  `http` 1221, HTTP probes; `docling` uses `default`, automount false, port
  `http` 5001, HTTP probes. `papra` chart NP allows Envoy and same-namespace
  pods to `http`, and egress to DNS plus `docling:5001`; docling NP allows
  papra pods to 5001 and egress DNS only. `docling` has no dedicated SA.
  `ReplicationSource/papra` schedules VolSync mover pods every 30 minutes
  (`volsync-src-papra` SA); movers will be captured by the namespace label.
- **`sleep-analyzer`** (5 Running): `sleep-worker` uses SA `sleep-worker`
  (automount true; Role/RoleBinding for `sleep-fitbit-token`); the three
  stagers and `sleep-web` use `default` with automount false and have no
  dedicated SAs. Only `sleep-web` listens (port 8080; HTTP liveness/readiness);
  worker/stagers expose no container port. The two NPs allow only Envoy to
  `sleep-web:8080` and deny all other ingress; no egress NP. All five workloads
  act as outbound NATS/RustFS clients (TLS client certs / S3 keys).
- **`nats`** (4 Running): `nats-0/1/2` and `nats-box` all use `default`.
  Server ports: 4222 client, 6222 route, 8222 monitoring (probes), plus exporter
  7777. `nats-box` has no ports. NP `nats` allows 4222 from anywhere, 6222 from
  NATS pods, 7777 from `monitoring` Prometheus pods. PodMonitor `nats` is
  selected by `prom-kp-prometheus`; no `prometheus-ext` scrape exists. The LAN
  device `sleep-capture` authenticates to 4222 with a client certificate.
- **`rustfs`** (5 Running + completed CronJob pods): four StatefulSet pods
  use chart SA `rustfs` with automount true, ports 9000 endpoint and 9001
  console, probes on 9000; `rustfs-metrics` uses `default`, no probes, ports
  4318 OTLP and 8889 metrics. Two CronJobs (`rustfs-config-reconcile`,
  `rustfs-vmubthh01-config-reconcile`) and two ArgoCD Sync-hook Jobs (same
  names) run with dedicated `rustfs-*-config-reconciler` SAs (Kubernetes API
  access needed) and connect to S3. NPs allow 9000/9001 from anywhere and all
  ports from rustfs pods;
  metrics NP allows 4318 from rustfs pods and 8889 from any monitoring pod.
  PodMonitor `rustfs-metrics` is selected by `prom-kp-prometheus`; no
  `prometheus-ext` scrape exists. The S3 endpoint and console are open to the
  cluster and LAN (SigV4 and console login authenticate).
- **`projectcontour`** (10 Running): Envoy (5, SA `envoy`, boundary annotation
  `ambient.istio.io/bypass-inbound-capture: "true"`, allow-all AP),
  `python-envoy-authz` (2, SA `python-envoy-authz`), and `otel-collector`
  (1, SA `otel-collector`) already carry pod-level ambient labels; `contour`
  (2, SA `contour`, automount unset/token needed for API watches and leases)
  is unmeshed. `contour` exposes 8001 xDS, 8000 metrics (currently only
  kubelet liveness probe; no Prometheus scrape configuration exists), and 6060
  debug; no NetworkPolicy exists. A completed `contour-certgen` Job runs with
  SA `contour-certgen`; future certgen Jobs will be captured by the namespace
  label. The Namespace object comes from
  `vendored/contour/base/contour.yaml`; local customizations belong in
  `vendored/contour/kustomization.yaml`.

## Decisions

References to `design rule N` mean the high-level design's Decision rules;
`runbook pattern rule N` mean the numbered rules in
`docs/istio-ambient-runbook.md`.

1. **Scope and order: first high-level Phase 3 group only, smallest first.**
   - Land Phase 3A as isolated PRs per namespace, each split into:
     1. policy/SA prep (unmeshed; inert AuthorizationPolicies and transitional
        NP rules; pre-capture rollouts);
     2. namespace-label capture (label only; no other live change);
     3. post-capture cleanup (retire ingress NPs / chart NP, remove pod
        ambient labels in `projectcontour`, update comments).
   - Order: `papra` → `sleep-analyzer` → `nats` → `rustfs` →
     `projectcontour`. Rationale: `papra` proves egress-preservation with a
     chart-generated NP; `sleep-analyzer` proves no-ingress workloads and
     removes a universal `deny-ingress`; `nats` and `rustfs` exercise shared
     services with LAN-open ports; `projectcontour` last minimizes edge risk
     while the other namespaces are verified.
   - Complete verification and rollback boundaries at each namespace before
     starting the next; do not batch multiple namespace labels into one PR.
   - Like Phases 1–2, pre-stage APs and transitional NP rules before the
     capture label (a Phase 1-style refinement of high-level design rule 9
     step 2 to avoid cross-resource sync races); they have no effect while
     unmeshed.

2. **Namespace labels are the enrollment source of truth; add missing SAs
   before capture.**
   - Add `istio.io/dataplane-mode: ambient` to
     `papra/namespace.papra.yaml`,
     `sleep-analyzer/namespace.sleep-analyzer.yaml`, `namespace.nats.yaml`,
     `namespace.rustfs.yaml`, and patch the `projectcontour` Namespace in
     `vendored/contour/kustomization.yaml` (do not edit the generated
     `vendored/contour/base/contour.yaml` directly).
   - No opt-outs: every Running non-hostNetwork pod in these five namespaces
     is intended to be captured. `nats-box` is captured outbound-only; future
     `rustfs-config` reconcile Job pods and Papra VolSync mover pods are
     outbound-only; future `contour-certgen` Jobs are captured and
     outbound-only.
   - ServiceAccount changes (all token automount off except where the app
     calls the Kubernetes API):

     | Namespace | Workload | ServiceAccount | Automount | Notes |
     |---|---|---|---|---|
     | `papra` | `papra` | `papra` (existing) | false | unchanged |
     | `papra` | `docling` | `docling` (new) | false | prep rolls the Recreate pod |
     | `sleep-analyzer` | `sleep-worker` | `sleep-worker` (existing) | **true** | reads/patches `sleep-fitbit-token`; keep RoleBinding |
     | `sleep-analyzer` | `sleep-web` | `sleep-web` (new) | false | no API use |
     | `sleep-analyzer` | `sleep-stager-ezscore` | `sleep-stager-ezscore` (new) | false | no API use |
     | `sleep-analyzer` | `sleep-stager-ensemble` | `sleep-stager-ensemble` (new) | false | no API use |
     | `sleep-analyzer` | `sleep-stager-sleepecg` | `sleep-stager-sleepecg` (new) | false | no API use |
     | `nats` | server StatefulSet | `nats` (chart SA) | false | enable chart `serviceAccount` |
     | `nats` | `nats-box` | `nats-box` (chart SA) | false | enable chart `natsBox.serviceAccount` |
     | `rustfs` | StatefulSet | `rustfs` (chart SA) | false | chart `serviceAccount.automount: false`; controlled single-pod replacements drop the token |
     | `rustfs` | `rustfs-metrics` | `rustfs-metrics` (new) | false | no API use; add SA in chart `extraManifests` |
     | `rustfs` | config reconcile Jobs | existing `rustfs-*-config-reconciler` | **true** | require API access; unchanged |
     | `projectcontour` | `contour` | `contour` (existing) | unset (defaults true; retain unset) | API watches/leases; token needed |
     | `projectcontour` | Envoy/authz/OTel | existing dedicated SAs | false/unchanged | already enrolled |

   - `sleep-web`/stager SA wiring rolls those four Deployments while unmeshed
     (stagers Recreate one replica each; `sleep-web` RollingUpdate). `docling`
     SA wiring rolls its single Recreate pod. All pre-capture rollouts complete
     and health is verified before the namespace label PR.
   - NATS pod replacement is gated, not left to a StatefulSet rolling update:
     use a temporary `statefulSet.merge.spec.updateStrategy: {type: OnDelete, rollingUpdate: null}` (assert
     the rendered StatefulSet) while assigning the SA, then delete one server
     pod at a time. After each replacement verify three servers reporting, all
     streams have three healthy/current replicas (`nats stream info --context
     app` via `nats-box`), meta leader count 1, and PodMonitor targets `up`
     before replacing the next; in the cleanup PR replace the temporary block
     with an explicit `statefulSet.merge.spec.updateStrategy: {type:
     RollingUpdate, rollingUpdate: {maxUnavailable: 1, partition: 0}}` rather
     than deleting it — the chart base omits `updateStrategy`, so a deletion
     leaves the live StatefulSet OnDelete. `nats-box` rolls safely. This is the first of two gated NATS
     replacement rounds: the prep SA-assignment roll (before capture) and the
     post-capture fresh-connection roll (Decision 6). Both are required:
     route reconnects after capture need the captured `nats` principal, while
     pre-capture route connections remain plaintext until replaced.
   - RustFS automount is changed on the SA only (no pod-template change);
     existing pods keep the unused token until controlled single-pod
     replacements through the eviction API. Do **not** use a StatefulSet
     rolling update: Kubernetes StatefulSet rollouts are not constrained by
     the PDB. Before each replacement require four drives online/reported
     (`rustfs_cluster_health_drives_offline_count{namespace="rustfs"} == 0`;
     confirm the exporter series during prep), duplicate/replication queue
     quiet, successful S3 write, and no concurrent node drain/upgrade; evict
     one pod, wait Ready, wait four drives online again, require a successful
     S3 write, then continue. Immediately after the namespace-label capture
     sync, before the first eviction, confirm four drives online and
     replication queue quiet (peer traffic on 9000/9001 is admitted plaintext
     by the from-less rule while capture rolls; any peer traffic on other ports
     could retry briefly). The metrics pod rolls separately.
   - Render-first requirement for each prep PR: render the pinned chart with
     the intended values and record the actual SA names/labels/automount and
     update strategy before any live change; the matching plan must make each
     assertion below an explicit checked prep step. Chart feature dependencies
     to render and assert:
     - NATS 2.15.4: `serviceAccount.enabled: true` with
       `merge.automountServiceAccountToken: false`;
       `natsBox.serviceAccount.enabled: true` with the same merge; and the
       temporary `statefulSet.merge.spec.updateStrategy: {type: OnDelete, rollingUpdate: null}`. Rendered
       SA names must be `nats` and `nats-box`; the `nats-allow` route principal
       assumes `cluster.local/ns/nats/sa/nats`.
     - RustFS 1.1.0: `serviceAccount.automount: false` (no pod-template
       rollout marker); `rustfs-metrics` SA and pod fields live in
       `extraManifests`.
     - Papra chart: values have no separate ingress-off toggle (only overall
       `networkPolicy.enabled`); assert the rendered chart has no NetworkPolicy
       when disabled, and that the rendered Deployment pod labels include
       `app.kubernetes.io/name: papra` (matching `papra-allow` and the
       `docling` NP peer selector).
     - If any pinned chart renders differently from these expectations, stop
       and update this spec before prep.

3. **Exact AuthorizationPolicies (all principal-only except the two design
   rule 2 LAN-open rules).**
   - `papra`:
     - `papra/papra-allow`, selector `app.kubernetes.io/name: papra`:
       principal `cluster.local/ns/projectcontour/sa/envoy` → port `1221`.
     - `papra/docling-allow`, selector `app.kubernetes.io/name: docling`:
       principal `cluster.local/ns/papra/sa/papra` → port `5001`.
     - The chart's existing same-namespace `podSelector: {}` ingress allows no
       observed caller (docling only responds to Papra; loopback is unaffected)
       and is dropped with the chart NP; verify Papra UI/API/upload through
       Envoy after capture. Add an explicit principal only if a real
       same-namespace caller is discovered.
   - `sleep-analyzer`:
     - `sleep-analyzer/sleep-web-allow`, selector `app: sleep-web`:
       principal `cluster.local/ns/projectcontour/sa/envoy` → port `8080`.
     - Worker/stagers listen on no port and get no ingress ALLOW; default deny
       keeps them closed.
   - `nats`:
     - `nats/nats-allow`, selector labels
       `app.kubernetes.io/component: nats`, `app.kubernetes.io/name: nats`:
       - from-less rule → port `4222` (design rule 2: LAN device and in-cluster
         TLS-cert clients; NATS authenticates client certs).
       - principal `cluster.local/ns/nats/sa/nats` → port `6222` (server
         routes; app TLS remains inside HBONE).
       - principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → port
         `7777` (PodMonitor scrape).
       - No rule for 8222; kubelet probes bypass ztunnel.
     - `nats-box` has no inbound ports and no AP.
   - `rustfs`:
     - `rustfs/rustfs-allow`, selector `app.kubernetes.io/name: rustfs`:
       from-less rule → ports `9000`, `9001` (design rule 2: S3 endpoint and
       console open to cluster and LAN; SigV4/console auth). Also allow
       principal `cluster.local/ns/rustfs/sa/rustfs` with no port limit,
       matching the current NetworkPolicy's all-ports peer rule; a later
       listening-socket audit can narrow this only if peer traffic is proven
       to use only 9000/9001.
     - `rustfs/rustfs-metrics-allow`, selector `app: rustfs-metrics`:
       - principal `cluster.local/ns/rustfs/sa/rustfs` → port `4318` (OTLP
         push).
       - principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → port
         `8889` (PodMonitor scrape). Do not add `prometheus-ext` unless a real
         scrape config is added.
     - `rustfs-config` reconcile Job pods are outbound-only and get no AP.
   - `projectcontour`:
     - `projectcontour/contour-allow`, selector `app: contour`: principal
       `cluster.local/ns/projectcontour/sa/envoy` → port `8001` (xDS).
     - No Prometheus scrape of contour port `8000` exists (only kubelet
       liveness); 8000/6060 stay closed under default deny. If a scrape is
       added later, add `prom-kp-prometheus` → 8000 in the same change.
     - Existing `envoy-allow-all` (boundary), `python-envoy-authz-allow`, and
       `otel-collector-allow` are unchanged.
   - All new APs are pre-staged before capture, have no source `ipBlock`, no
     `15008` in policy rules, and must report `ZtunnelAccepted=True`.

4. **Transitional NetworkPolicies and retirement (runbook pattern rule 4b/5).**
   - Pre-stage a temporary outer `TCP 15008` ingress rule and the link-local
     kubelet-probe rule (`169.254.7.127/32`) on every existing ingress NP that
     selects a newly captured workload, except the empty catch-all
     `sleep-analyzer/deny-ingress` (it deliberately keeps no rules), without
     pairing inner app ports with 15008. These temporary link-local rules are
     the only `ipBlock` entries in Phase 3A:
     - `papra`: add a temp NP selecting papra pods with Envoy source
       (`namespaceSelector` `kubernetes.io/metadata.name: projectcontour` plus
       `podSelector` `app: envoy`) → 15008 and link-local → 1221; add temp rules
       on `docling` NP: papra pod selector → 15008 and link-local → 5001. Add
       pre-staged explicit egress-only `NetworkPolicy/papra-egress`
       (podSelector papra) allowing DNS to kube-dns plus docling podSelector →
       TCP `15008` (rule 5). Keep the chart NP's existing `docling:5001` egress
       and Envoy ingress while unmeshed.
     - `sleep-analyzer`: add Envoy source (`namespaceSelector`
       `kubernetes.io/metadata.name: projectcontour` plus `podSelector`
       `app: envoy`) → 15008 and link-local → 8080 to
       `allow-contour-to-sleep-web`; keep `deny-ingress` as the catch-all until
       retirement. No workload probes exist for worker/stagers.
     - `nats`: add from-all → 15008 (shared/LAN client set; ztunnel enforces
       the AP) and link-local → 8222 (probes) to `nats` NP; keep 4222/6222/7777.
     - `rustfs`: add from-all → 15008 and link-local → 9000 to `rustfs` NP;
       add rustfs pod selector → 15008 and `namespaceSelector monitoring` →
       15008 to `rustfs-metrics` NP (matching the existing inner 8889 rule's
       namespace selector; the AP restricts actual scrapes to
       `prom-kp-prometheus`; no probe port on metrics); keep existing rules.
     - `projectcontour`: no ingress NetworkPolicy exists, so no transitional NP
       is needed. Keep the Envoy boundary annotation and all three existing
       APs unchanged. Note: every `contour` Application sync re-runs the
       certgen Job (`Replace=true,Force=true` with no `ApplyOutOfSyncOnly` in
       the Application), rotating xDS certificates; the namespace-label PR,
       cleanup PR, and any label revert must verify xDS reconnect (Decision 6).
   - After capture and flow verification, retire ingress NPs in a separate PR:
     - `papra`: set chart `networkPolicy.enabled: false` (removes the combined
       chart NP) and delete the temp papra NP; keep explicit egress-only
       `papra-egress` (DNS + docling 15008). Reduce `docling` NP to egress-only
       DNS. No ingress NP remains.
     - `sleep-analyzer`: delete both NPs (no egress policy existed).
     - `nats`: delete `NetworkPolicy/nats` (no egress policy existed).
     - `rustfs`: remove both NP manifests from `application.rustfs.yaml`
       `extraManifests` (no egress policy existed).
     - `projectcontour`: no NP to retire; remove the pod-level ambient labels
       from `vendored/contour/patch-envoy-daemonset.yaml`,
       `python-envoy-authz.yaml`, and `application.otel-collector-contour.yaml`
       while preserving Envoy's `ambient.istio.io/bypass-inbound-capture`
       annotation and boundary AP, and roll the workloads with the namespace
       label keeping capture.

5. **Capture account for short-lived and future pods.**
   - Namespace labels capture existing pods dynamically, plus:
     - `papra`: scheduled VolSync mover pods (`volsync-src-papra`) every 30
       minutes; outbound-only, no AP needed; `Succeeded` pods are ignored by
       `IstioPodNotCaptured`.
     - `rustfs`: reconcile CronJob pods (`rustfs-config-reconcile` at
       `17 */6 * * *`, `rustfs-vmubthh01-config-reconcile` at
       `37 */6 * * *`) and the two ArgoCD Sync-hook Jobs with the same names,
       which run on each `rustfs-config` Application sync
       (`argocd.argoproj.io/hook: Sync`); outbound-only to API/RustFS, no AP
       needed.
     - `projectcontour`: `contour-certgen` Job pods. The Job uses
       `Replace=true,Force=true`, so each `contour` sync re-runs it; the
       namespace-label and cleanup syncs each produce a captured run.
       Outbound-only, no AP needed.
   - Completion before namespace close-out is mandatory for these short-lived
     workloads: one captured, completed post-label Papra mover with `lastSync`
     advanced; one captured, completed run of each RustFS Sync-hook Job and
     each CronJob; and the captured certgen run on the label/cleanup syncs.
     For RustFS prefer the next natural CronJob run; if a hook/scheduled run
     did not occur, first confirm no active Job (`concurrencyPolicy: Forbid`)
     and a clean OpenTofu baseline, then trigger one controlled run (sync the
     `rustfs-config` Application or create a Job from the CronJob) without
     overlapping scheduled/manual applies, and delete any manual trigger
     afterwards. For Papra wait for the next 30-minute mover. Reserve
     idle/untested status for genuinely optional traffic only; do not close on
     a partial sample of these required workloads.

6. **Verification gates.**
   - Established connections do not count as evidence for a new policy.
     Adding a namespace label leaves existing TCP connections on the old path
     until they reconnect. After each capture PR, force fresh connections for
     every long-lived or principal-only flow and record allowed evidence with
     source principal, destination port, and a timestamp after capture. If
     allowed ztunnel access log lines appear only when a connection closes
     (the existing runbook note), corroborate still-open connections with
     in-pod `/proc/net/tcp*` or ztunnel connection/workload state plus
     application metrics/logs showing traffic after capture. Do not rely on
     health checks or pre-capture sockets alone.
     - `nats`: with the temporary `OnDelete` update strategy, replace all three
       server pods one at a time using the stream-recovery gate from Decision
       2; this closes every pre-capture route/client connection so peers and
       clients reconnect. After the roll, run an explicit `nats` CLI
       publish/subscribe test inside `nats-box` (the container is idle; exec
       the CLI with `--context app` to create a new captured connection from
       SA `nats-box`), restart one sleep-analyzer stager for a fresh app
       client, and verify
       the LAN `sleep-capture` client reconnected (or has a new client
       session). Confirm timestamped ztunnel allowed evidence for route
       principal `nats` -> 6222 and captured clients -> 4222; for still-open
       connections use connection state plus NATS client/connection metrics.
     - `rustfs`: perform controlled eviction of all four pods one at a time
       with the per-pod drive/replication/write gates from Decision 2; this
       closes pre-capture peers and S3 clients so they reconnect. Restart
       `rustfs-metrics` after capture to force fresh OTLP pushes and Prometheus
       scrapes. Verify timestamped ztunnel allowed evidence for peer `rustfs`
       -> 9000, RustFS -> metrics 4318, and `prom-kp-prometheus` -> metrics
       8889 (with connection state/metrics for still-open flows).
     - `projectcontour`: after the label sync (and its certgen rotation),
       sequentially restart both `contour` replicas with health checks so no
       Envoy can remain on an old xDS connection. Verify every Envoy's admin
       `control_plane.connected_state` is connected after the restarts and
       verify timestamped ztunnel allowed evidence for `envoy` -> `contour`
       8001; `envoy_control_plane_*` is not in the PodMonitor keep-list, so use
       Envoy admin directly, not Prometheus. Repeat fresh xDS verification
       after the cleanup sync's certgen rotation.
     - `papra`/`docling`/`sleep-web`: replace `papra`, `docling`, and
       `sleep-web` pods one at a time (their new pods must be captured) to
       force fresh Envoy and Papra→Docling connections, then perform a fresh
       document upload/OCR path and HTTPProxy request; verify timestamped
       ztunnel allowed evidence for Envoy -> Papra 1221, Papra -> Docling
       5001, and Envoy -> sleep-web 8080. Endpoint health or a reused HTTP
       keepalive connection is not sufficient.
   - Every prep/capture/cleanup change: affected Applications and root
     Synced/Healthy (baseline 55/55); exact live namespace labels; expected
     Running ambient UID set equals captured set; all `redirection=enabled`;
     zero `allowedSourcePrefixes`; all APs `ZtunnelAccepted=True` and exact
     rule shapes from decision 3; zero AP source `ipBlocks`; no unexpected NP
     changes; `IstioPodNotCaptured` and `IstioPolicyDenials` quiet on both
     `prom-kp` replicas; other existing alert rules healthy.
   - KSM verification on both `prom-kp` replicas: independently derive the
     Kubernetes Running non-hostNetwork expected UID set and require the KSM
     namespace-label intent set and captured-annotation set to match it
     exactly (keep `uid` joins); alert quietness alone is not sufficient.
   - Namespace-specific checks:
     - `papra`: fresh Envoy -> Papra 1221 and Papra -> Docling 5001 HBONE
       flows; document upload/OCR and Papra health/API through Envoy succeed;
       link-local probes pass; exact live `papra-egress` shape is podSelector
       papra, no ingress, egress DNS to
       `kube-system`/`k8s-app=kube-dns` on TCP+UDP 53 and docling podSelector
       TCP 15008, with no residual 5001 egress; check `papra` and `papra-app`
       Applications independently after chart NP pruning; VolSync mover
       captured/completed and `lastSync` advances.
     - `sleep-analyzer`: fresh Envoy -> `sleep-web:8080` HBONE succeeds (LAN
       HTTPProxy path returns expected response); all five pods Ready with no
       unexpected restarts; NATS/RustFS client flows remain healthy after the
       forced reconnects; probes pass; `sleep-worker` Fitbit-token role still
       allows token patch; no ingress NP after cleanup.
     - `nats`: 3/3 server pods Ready, all streams have three healthy/current
       replicas (`nats stream info --context app`), JetStream meta leader
       count 1, PodMonitor targets 3/3 `up`; explicit `nats-box` CLI
       (`--context app`) publish/subscribe succeeds on a fresh captured
       connection; sleep-analyzer and LAN `sleep-capture` clients reconnect;
       routes 6222 healthy on new connections; probes 8222 pass; no ingress NP
       after cleanup.
     - `rustfs`: separated evidence:
       - capture/reconcile: both Sync-hook Jobs and one Job from each CronJob
         captured and completed; in-cluster reconcile reaches the HA endpoint;
         off-site reconcile reaches vmubthh01; clean OpenTofu baseline and no
         overlapping applies.
       - HA endpoint/object I/O: 4/4 pods Ready, EC:2 healthy, four drives
         online; authorized writable client (`sleep-worker` or temporary probe
         with writable consumer credentials) succeeds PUT/GET and a
         representative large PUT/read while ztunnel CPU stays within limit;
         `sleep-web` read-only GET succeeds; LAN endpoint checks succeed.
       - replication: PUT an object into a replicated bucket (`sleep-recordings`
         or `sleep-private`, never `sleep-results`), verify
         `rustfs_replication_average_queued_count` drains/quiets and the object
         arrives at the target.
       - metrics/tokens/policies: metrics target `up` and OTLP metrics arrive;
         RustFS pod tokens are gone from new pods; probes pass; no ingress NP
         after cleanup.
     - `projectcontour`: `contour` 2/2 Ready, Envoy 5/5 Ready; fresh xDS via
       sequential contour restarts as above; certgen runs on label and cleanup
       syncs captured/completed and xDS survives certificate rotation; all
       HTTPProxy route health checks pass; other 8 ambient pods stay captured;
       existing 3 APs accepted; no Prometheus scrape regression (none expected);
       pod labels removed after namespace verification while all 10 pods
       remain captured through rollouts.
   - Negative authorization and egress matrix after each cleanup (and after the
     `projectcontour` label), using the runbook's isolated probe Job pattern;
     intentional denials must appear in destination ztunnel deny logs and be
     distinguished from operational failures:
     - wrong meshed SA -> Papra 1221, Docling 5001 or sleep-web 8080 denied;
     - unmeshed/plaintext caller (use `istio.io/dataplane-mode: none` on the
       probe once `projectcontour` is labeled) -> restricted application ports
       denied;
     - unauthorized caller -> NATS 8222/6222, RustFS metrics 4318/8889, and
       contour 8001 denied;
     - probe carrying Papra pod labels -> unrelated destination blocked by the
       egress NP; probe carrying Docling labels -> non-DNS destination blocked.
   - Capacity gate for every step: stop and roll back if any ztunnel exceeds
     a sustained 0.4 core CPU, 400 MiB memory, or sustained CFS throttling
     (limits 500m/512Mi), matching Phase 2. Verify KSM/remote-write health on
     both `prom-kp` replicas.
   - Final expected steady-state shape (excluding transient Jobs/movers):
     **8 namespace ambient labels**, **40 AuthorizationPolicies** (33 + 7 new),
     **10 NetworkPolicies** (6 deleted: `nats`, `rustfs`, `rustfs-metrics`,
     `allow-contour-to-sleep-web`, `deny-ingress`, and chart `papra`; 1 added:
     `papra-egress`; `docling` retained as egress-only), **75 Running ambient
     pods** (57 + 18 new), zero AP source `ipBlocks`, zero paired inner+15008
     NP rules, and all five namespaces' workloads/APs accepted (outbound-only
     workloads documented as relying on default deny).

7. **Rollback.**
   - Policy-only pre-stage PRs (APs, explicit egress NP, transitional NP
     rules) are inert while unmeshed and can be reverted freely before
     capture. Identity/SA changes and their pod rollouts are live changes, not
     inert: keep the dedicated SAs and `serviceAccountName` assignments through
     capture and rollback; reversing an identity migration is a separate
     controlled rollout after traffic is restored.
   - Rollback order while captured: (1) restore original pre-Phase-3A ingress
     and egress NPs alongside transitional HBONE/probe allowances if they were
     removed; (2) verify live policy shapes and continued HBONE connectivity
     and probes; (3) revert the namespace label; (4) after confirming pods are
     uncaptured, verify fresh plaintext application connectivity and probes;
     (5) remove transitional rules only after recovery. Never remove an ALLOW
     policy while its workload stays captured; restoring Calico permissions
     alone does not bypass ztunnel policy.
   - For `papra`, restore chart `networkPolicy.enabled: true` first and
     confirm the chart NP restored ingress+egress before adjusting the explicit
     egress NP. For `projectcontour`, reverting the namespace label before
     pod-label cleanup only unmeshes `contour` while the 8 pod-labeled pods
     remain captured, and the sync re-runs certgen. After pod-label cleanup,
     restore the 8 pod ambient labels and verify capture first, then revert the
     namespace label; verify fresh plaintext xDS after uncapture. Keep
     dedicated SAs and assignment changes in place; do not leave workloads
     referencing a removed SA.

8. **Normative runbook clarification at close-out.**
   - Update `docs/istio-ambient-runbook.md` "NetworkPolicy and
     AuthorizationPolicy pattern" rules/table and the final-audit definition
     (plus the high-level design's Phase 4 audit wording) to state:
     - a captured workload with no inbound listeners is documented as
       outbound-only and relies on mesh-wide default deny; it needs no ingress
       ALLOW policy (do not add empty allow-all policies);
     - meshed workloads have no ingress NetworkPolicy; egress-only
       NetworkPolicy remains where required (`papra`/`docling`, design rule 5);
     - the final audit requires every enrolled workload to have either an
       ingress ALLOW policy or a documented outbound-only classification;
       every NetworkPolicy selecting an enrolled workload is egress-only or a
       `bypass-inbound-capture` boundary policy; NetworkPolicies on unmeshed
       workloads remain their only ingress layer (runbook rule 4a), and no
       transitional NetworkPolicy remains.
   - This is a clarification of the existing one-layer and rule 5 design, not
     an alert or policy-rule change.

## Risks and accepted limitations

- **Namespace labels capture future pods.** Any new pod in these five
  namespaces is captured; its captured TCP traffic is subject to mesh
  default-deny (UDP remains outside ztunnel and governed only by
  NetworkPolicy). An unlisted workload's captured TCP is fail-closed until it
  gets an ALLOW policy or explicit `istio.io/dataplane-mode: none` opt-out.
  `IstioPodNotCaptured` surfaces capture failures for Running pods, including
  future CronJob/mover pods while active.
- **LAN-open ports remain open.** NATS 4222 and RustFS 9000/9001 must stay
  from-less under design rule 2 because LAN devices and unmeshed future
  clients use them. Meshed clients get HBONE mTLS, but these ports do not gain
  caller-identity restriction; NATS client certs and RustFS SigV4/console auth
  remain the application boundary. Tightening them is deferred with LAN
  clients.
- **Link-local reach after NP retirement.** Deleting the ingress NPs leaves
  link-local `169.254.7.127/32` reach to the captured pods, the accepted risk
  recorded in Phases 1–2. Node access control remains the boundary.
- **Partial-capture transient denials.** A namespace label captures its pods
  one at a time. While capture rolls across pods, plaintext from a
  not-yet-captured pod to an already-captured principal-only peer
  (`papra`→`docling:5001`, NATS routes `6222`, `rustfs`→`rustfs-metrics:4318`,
  and RustFS peer traffic on non-from-less ports) can be denied briefly.
  RustFS peer traffic on from-less 9000/9001 is admitted plaintext during the
  roll; confirm four drives online and replication quiet immediately after the
  `rustfs` capture sync before starting controlled evictions.
  `IstioPolicyDenials`' 20-minute `for:` absorbs the brief window; persistent
  denials are a blocker and rollback trigger.
- **Contour certgen on every sync.** Because the certgen Job is replaced on
  every `contour` sync, the label PR, cleanup PR, and any revert rotate xDS
  certificates. Verify Envoy xDS reconnect each time; brief xDS connection
  churn is accepted while serving continues from 2 contour replicas/5 Envoy
  pods.
- **Rollouts and capture-time restarts.** Dedicated SA wiring rolls `docling`
  (Recreate, brief OCR unavailability), the four `sleep-analyzer` Deployments
  (stagers Recreate, `sleep-web` rolling), NATS (`OnDelete`, replaced one at a
  time with stream-replica gates), RustFS (SA change plus four controlled
  single-pod evictions with drive/replication/write gates, not a StatefulSet
  rollout; metrics separately), and later `projectcontour` rollouts. Capture
  verification also restarts `papra`, `docling`, `sleep-web`, `rustfs-metrics`,
  and both `contour` replicas sequentially to force fresh connections.
  Schedule during normal low-activity windows, keep per-pod health gates, and
  stop/roll back if a gate fails.
- **NATS/RustFS shared-service blast radius.** Capturing 4222/9000 traffic puts
  these shared services behind ztunnel fail-closed behavior; existing ztunnel
  availability alerts and capacity gates apply. Unmeshed LAN/LAN-routed
  clients remain allowed by the from-less AP rules; verify them explicitly.
- **Chart-generated NP replacement for Papra.** The chart has no ingress-off
  toggle, so cleanup disables `networkPolicy.enabled` and keeps a repo-managed
  egress-only NP. A future chart upgrade adding policy behavior must be
  re-checked during validation; do not re-enable the chart NP without
  revisiting mesh policy.
- **No alert/KSM allowlist changes.** The namespace-label branch of
  `IstioPodNotCaptured` already exists; new namespaces only add live inputs.
  KSM label metrics remain excluded from Thanos remote write; audit local
  `prom-kp`.

## Files changed (implementation outline)

- Namespace labels: `papra/namespace.papra.yaml`,
  `sleep-analyzer/namespace.sleep-analyzer.yaml`, `namespace.nats.yaml`,
  `namespace.rustfs.yaml`, `vendored/contour/kustomization.yaml`.
- AuthorizationPolicies:
  `papra/istio-authorizationpolicies.yaml` (papra + docling),
  `sleep-analyzer/istio-authorizationpolicies.yaml`,
  `istio-authorizationpolicy-nats.yaml`,
  `istio-authorizationpolicy-rustfs.yaml`,
  `istio-authorizationpolicy-contour.yaml`.
- Papra: `papra/docling.yaml` (SA `docling`, temporary NP rules, final
  egress-only NP), `papra/networkpolicies.yaml` (explicit egress NP + temp
  papra ingress NP), `papra/application.papra-app.yaml` (final
  `networkPolicy.enabled: false`; fix stale chart-1.0.4 comment to pinned
  1.0.5; comment updates), `papra/backup.yaml` comment if needed.
- Sleep-analyzer: `sleep-analyzer/rbac.sleep-analyzer.yaml` (four new SAs),
  `sleep-analyzer/workloads.sleep-analyzer.yaml` (serviceAccountName),
  `sleep-analyzer/networkpolicy.sleep-analyzer.yaml` (transitional rules, then
  delete), `sleep-analyzer/istio-authorizationpolicies.yaml`.
- Nats: `application.nats.yaml` (chart SAs/automount; temporary OnDelete
  update strategy, restored in cleanup), `nats-networkpolicy.yaml`
  (transitional rules, then delete/body cleanup),
  `istio-authorizationpolicy-nats.yaml`.
- Rustfs: `application.rustfs.yaml` (chart SA automount; metrics
  SA/serviceAccountName; transitional NP rules, then NP removal),
  `istio-authorizationpolicy-rustfs.yaml` (root-level APs).
- Projectcontour: `istio-authorizationpolicy-contour.yaml`,
  `vendored/contour/kustomization.yaml` (namespace label patch),
  `vendored/contour/patch-envoy-daemonset.yaml`,
  `python-envoy-authz.yaml`, `application.otel-collector-contour.yaml` (remove
  pod ambient labels after verification).
- `docs/istio-ambient-runbook.md` — new Phase 3A section with final state,
  PR ledger/evidence, limitations, rollback, deferred handoff; normative
  NetworkPolicy/ALLOW-policy rules/table and final-audit definition updated at
  close-out (Decision 8); high-level design status and matching spec/plan
  status updated at close-out.
- Matching plan file under `docs/superpowers/plans/` created after this spec
  is approved.

No change: `istio-alerts.yaml`, `.ci/test/prom-rules/*`,
`application.kube-prometheus.yaml`, `application.argocd.yaml`,
`namespace.argocd.yaml`, `namespace.hyperdx.yaml`,
`woodpecker/namespace.woodpecker.yaml`, `cluster.default.yaml`, `media.yaml`,
`monitoring`/`cnpg-system` labels,
CNPG manifests, or any Phase 3B/later namespace manifest.
