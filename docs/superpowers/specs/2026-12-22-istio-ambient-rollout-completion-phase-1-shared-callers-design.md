# Istio ambient roll-out completion — Phase 1 shared callers design

Date: 2026-12-22. Status: implemented (2026-12-23).

Builds on
[`2026-12-22-istio-ambient-rollout-completion-design.md`](2026-12-22-istio-ambient-rollout-completion-design.md)
(the high-level design) and
[`docs/istio-ambient-runbook.md`](../../istio-ambient-runbook.md). This is
the Phase 1 spec the high-level design calls for: exact principals, ports,
policy manifests, capture order, verification, and rollback for the shared
callers. Phases 2–4 stay out of scope.

## Scope

Phase 1 enrolls the callers behind the existing PodCIDR rules, one at a time,
after pre-staging their `AuthorizationPolicy` rules. It ends with the
Phase 1 caller ports principal-only, the LAN-serving `thanos-query` port using a
design rule 2 open rule, and the Phase 1 ingress `NetworkPolicy` objects
(10 transitional destination NPs plus the trace connector's own NP) deleted.

Callers in scope, in capture order:

1. CNPG operator (`cnpg-system/cnpg-controller-manager`, SA `cnpg-manager`).
2. `prometheus-ext` (SA `prometheus-ext`) and
   `prometheus-prom-kp-prometheus` (SA `prom-kp-prometheus`), `prometheus-ext`
   first as the smaller canary (15 targets vs 200).
3. `prom-grafana` (SA `prom-grafana`).
4. OTel pipeline: `otel-agent-gateway` and `otel-agent-trace-connector`
   (new SA `otel-agent-trace-connector`), the central `monitoring`
   `otel-collector`, `projectcontour/otel-collector`, and the `monitoring`
   `otel-logs` DaemonSet. The gateway is captured before the connector; the
   two collectors and the logs DaemonSet are captured after the two
   Prometheus instances so their `prom-kp-prometheus` scrape principals exist.
5. `alertmanager-prom-kp-alertmanager` (SA `prom-kp-alertmanager`), last, after
   both Prometheus instances are captured.

Deliberately **not** in Phase 1:

- `cnpg-system/barman-cloud` (SA `plugin-barman-cloud`) and the `cnpg-system`
  namespace label. The operator is enrolled pod-level only. Barman is a callee
  of the operator on `9090` with application-level gRPC/TLS, is not a caller
  behind any PodCIDR rule, and has no Phase 1 IP allowance to retire. Leaving
  it unmeshed avoids an extra single-replica `Recreate` outage. Follow-up:
  label `cnpg-system` and enroll barman (or opt it out) in a later namespace
  pass.
- The `monitoring` namespace label and the rest of the namespace. `monitoring`
  has 44 workloads; only the callers above are enrolled. Labeling it now would
  capture exporters, `fluent-bit-journald`, `snmp-exporter` and others on SA
  `default` or without ALLOW policies, which mesh-wide default deny would
  close. Every Phase 1 caller is pod-level labeled. Follow-up: label
  `monitoring` once every remaining workload has its own ALLOW policy and any
  needed SA split.
- `hyperdx-otel-collector` and the `rustfs` metrics sidecar (their namespaces
  are Phase 3); `weknora` and `woodpecker` CNPG clusters (unmeshed; Phase 2/3);
  waypoints, L7 policy, `PeerAuthentication`, egress policy; the Phase 0
  capture alert (reused unchanged).
- No new PodCIDR `ipBlock` rules. Existing Phase 1 `ipBlock`s stay as rollback
  fallback until every capture has been verified, then a single retirement
  change removes them.

## Audit baseline

Read-only audits on 2026-12-22 (after Phase 0) found:

- Cluster context `kubernetes-admin@kubernetes`; **34 Running** ambient pods,
  no namespace carries `istio.io/dataplane-mode: ambient`, 21 live
  `AuthorizationPolicy` objects all `ZtunnelAccepted=True`. The 34-pod count
  is a dated observation (Thanos HPAs can add replicas), not a gate; verify
  full pod UIDs against the live inventory.
- **11 AuthorizationPolicies** carry the Phase 1 PodCIDR allow:
  `default/cnpg-default-allow` (`8000`,`9187` combined),
  `immich/immich-postgres-allow` (`8000`,`9187` combined),
  `immich/immich-server-allow` (`8081`,`8082`),
  `thanos/thanos-query-allow` (`9090`),
  `thanos/thanos-receive-router-allow` (`19291`,`10902` combined),
  `thanos/thanos-store-allow`, `thanos/thanos-compact-allow`,
  `thanos/thanos-receive-controller-allow`,
  `thanos/thanos-receive-ingestor-default-allow`, and the two
  `thanos/*-memcached-allow` policies. These are the only Istio `ipBlocks`
  in the live policy set; the ClickHouse user ACL IP lists in
  `hyperdx-clickhouse.yaml` are application config, not Istio policy.
- **11 Phase 1 ingress NetworkPolicies**: 10 transitional destination NPs
  cover `default/cnpg-default`, `immich/immich-server`,
  `immich/immich-postgres`, and the seven `thanos/*` policies; the 11th is
  `monitoring/otel-agent-trace-connector`, the unmeshed connector's own
  workload NP.
- CNPG: `cnpg-system` has two pods — `cnpg-controller-manager` (SA
  `cnpg-manager`, automount on, ports `8080` metrics and `9443` webhook) and
  `barman-cloud` (SA `plugin-barman-cloud`, `9090`); no NetworkPolicies or
  AuthorizationPolicies live there. `default` and `immich` CNPG clusters are
  ambient; `weknora` and `woodpecker` are unmeshed. The operator calls every
  cluster's instance-manager/status API on `8000`; it does not call `5432`,
  barman on `9090` is its callee, and `8080` is not scraped. Nine CNPG
  admission webhooks (`failurePolicy: Fail`) call `cnpg-webhook-service:443`
  → pod `9443`.
- Prometheus: `prometheus-prom-kp-prometheus` and `prometheus-ext` each have
  two replicas and separate existing SAs. `prom-kp-prometheus` has 200/200 targets up (26 on meshed pods) and
  `prometheus-ext` has 15/15 targets up; both remote-write to the Thanos
  router on `19291`. Both currently automount tokens, but `prometheus-ext` has
  zero `kubernetes_sd_configs` and only static/external targets; `prom-kp`
  needs its token for Kubernetes SD. Both Services publish plain HTTP `9090`
  under `prometheus.k8s.somemissing.info` / `prometheus-ext.k8s.somemissing.info`.
- Grafana: one StatefulSet pod, SA `prom-grafana`, automount on (config
  sidecars watch configmaps/secrets), Service `443` → pod `grafana` port
  `3000` (HTTPS) under `grafana.k8s.somemissing.info`; it queries Thanos
  `query:9090`, both Prometheus services, ClickHouse `8123`, and central OTel
  collector `4317`. No NetworkPolicy or AuthorizationPolicy.
- Alertmanager: one StatefulSet pod, SA `prom-kp-alertmanager`, automount off,
  no RBAC, ports `9093`, `9094` (gossip), `8080` reloader; no LAN hostname;
  both Prometheus instances send alerts on `9093`; `prom-kp` scrapes `9093`
  and `8080`; the generated config has a single `null` receiver. Grafana's
  `prom-kp-grafana-datasource` ConfigMap also defines an Alertmanager
  datasource at `http://prom-kp-alertmanager.monitoring:9093/`. No
  NetworkPolicy or AuthorizationPolicy.
- OTel: five in-scope workloads — central `monitoring/otel-collector`
  (chart Deployment, SA `otel-collector-opentelemetry-collector`, automount
  on, ports `4317`/`4318` TLS OTLP, `8888` metrics, `5140` syslog on the
  `syslog.k8s.somemissing.info` LoadBalancer), `projectcontour/otel-collector`
  (SA `otel-collector`, automount on today but no Kubernetes API use; the
  OTel pre-stage turns it off, `4317` plaintext OTLP, `8888`),
  `monitoring/otel-logs` DaemonSet (8 pods, SA
  `otel-logs-opentelemetry-collector`, automount on, `8888`), gateway
  (SA `otel-agent-gateway`, automount on for EndpointSlice watch,
  `4317`/`4318` TLS under `agents-otel.k8s.somemissing.info`, `8888`), and
  trace connector (currently SA `default`, `4317` plaintext, `8888`; calls
  `thanos-receive-router:19291` plaintext and central collector `4317` TLS).
  The central collector and gateway are LAN-serving; the connector and
  collector metrics ports are cluster-only. `hyperdx-otel-collector` and the
  `rustfs` sidecar are out of scope.

The pre-Phase 1 figures above are the baseline from the read-only audits;
the plan's final task records the post-Phase 1 audit and evidence in the
runbook.

## Decisions

References to `design rule N` mean the high-level design's Decision rules;
`runbook pattern rule N` means the numbered rules in
`docs/istio-ambient-runbook.md`.

### D1. Pod-level enrollment only; no namespace labels

Phase 1 uses pod-level `istio.io/dataplane-mode: ambient` on the listed
workloads. Neither `monitoring` nor `cnpg-system` gets a namespace label.
This follows design rule 6 and runbook pattern rule 6: a namespace label
captures every pod (including short-lived pods) and every captured pod needs
an ALLOW policy under mesh-wide default deny. The namespace-label switch for `monitoring` and `cnpg-system`,
and the barman decision, stay explicit follow-ups.

### D2. Identities and token automount

| Workload | Principal | Automount | Reason |
|---|---|---|---|
| `cnpg-system/cnpg-controller-manager` | `cnpg-system/sa/cnpg-manager` (existing) | keep **on** | Kubernetes API watches, leader election, webhooks |
| `monitoring/prometheus-prom-kp-prometheus` | `monitoring/sa/prom-kp-prometheus` (existing) | keep **on** | Kubernetes SD and API discovery |
| `monitoring/prometheus-ext` | `monitoring/sa/prometheus-ext` (existing) | set **off** via Prometheus CR spec | static scrape config, no Kubernetes SD |
| `monitoring/prom-grafana` | `monitoring/sa/prom-grafana` (existing) | keep **on** | config sidecars watch configmaps/secrets |
| `monitoring/prom-kp-alertmanager` | `monitoring/sa/prom-kp-alertmanager` (existing) | already **off** | no API calls |
| `monitoring/otel-agent-gateway` | `monitoring/sa/otel-agent-gateway` (existing) | keep **on** | EndpointSlice resolver watch |
| `monitoring/otel-agent-trace-connector` | **new** `monitoring/sa/otel-agent-trace-connector` | **off** | no Kubernetes API calls |
| `monitoring/otel-collector` (central) | `monitoring/sa/otel-collector-opentelemetry-collector` (chart) | keep **on** | `k8s_attributes` processor and API reads |
| `projectcontour/otel-collector` | `projectcontour/sa/otel-collector` (chart) | set **off** via chart `serviceAccount.automountServiceAccountToken` in pre-stage | no Kubernetes API calls (no `kubernetesAttributes`/`k8s_attributes` config) |
| `monitoring/otel-logs` | `monitoring/sa/otel-logs-opentelemetry-collector` (chart) | keep **on** | `k8s_attributes` processor |

No other ServiceAccount is split or renamed. Existing ServiceAccounts stay in
place even after a workload later leaves the mesh.

### D3. Port matching and policy shape

- `AuthorizationPolicy` operation ports are the destination **workload
  ports** after Service DNAT (the runbook's existing "inner workload ports"
  rule). The mappings that differ from Service ports are:
  CNPG webhook Service `443` → pod `9443`; Grafana Service `443` → pod
  `3000`; syslog LoadBalancer `514` → pod `5140`. The plan's live checks
  confirm these after capture.
- **Design rule 2 LAN-serving ports stay open**: a rule with
  `to.operation.ports` and no `from` source restriction. Ports in this class:
  - `thanos-query` `9090` (Grafana/Prometheus/LAN; existing AP rule is shared);
  - `prometheus-prom-kp-prometheus` `9090` and `prometheus-ext` `9090`
    (existing plain HTTP `*.k8s.somemissing.info` Services; legacy exception);
  - `prom-grafana` `3000` (HTTPS LAN endpoint; Prometheus scrape and sidecar
    reload use the same port);
  - central `otel-collector` `4317`, `4318`, `5140` (OTLP and syslog ingest
    used by external hosts and unmeshed clients; TCP only is policy-matched,
    UDP 514/5140 is outside ztunnel);
  - `otel-agent-gateway` `4317`, `4318` (external/LAN agents and unmeshed
    `paseo` use `agents-otel.k8s.somemissing.info`).
  Identity rules still cover every other port (metrics, admin, peer).
  `thanos-receive-router` `19291` is **not** in this class: its only external
  writer, the `docker01` Prometheus, was retired on 2026-12-23, and the
  remaining writers (`prom-kp-prometheus`, `prometheus-ext`,
  `otel-agent-trace-connector`) are all captured. It becomes principal-only.
  The existing `thanos-query` AP keeps explicit principal rules for its known
  meshed callers alongside the final design rule 2 open rule; newly created
  APs for pure LAN ports use the open rule alone (for
  example, Prometheus/Grafana `9090`/`3000` and the OTel LAN ports).
- **Other policy ports** cover:
  CNPG operator webhook `9443` open to all sources (design rule 3: kube-apiserver
  admission webhook; no source predicate; port `8080` stays closed because it
  is unscraped); Alertmanager `9093` (both Prometheus SAs and `prom-grafana`)
  and `8080` (`prom-kp-prometheus`); OTel metrics `8888`
  (`prom-kp-prometheus`);
  projectcontour collector `4317` (`envoy`, `python-envoy-authz`);
  trace connector `4317` (`otel-agent-gateway`) and `8888`
  (`prom-kp-prometheus`).
- **Probes**: NetworkPolicies that remain during transition keep/add
  `169.254.7.127/32` link-local rules for probe ports; workloads with no NP
  rely on ztunnel bypass. The trace-connector NP gains a link-local `13133`
  rule in the OTel pre-stage PR (see below). Kubelet probes are never
  allowed through an ALLOW rule; they bypass ztunnel.
- **NetworkPolicies**: no new ingress NetworkPolicies are added. Existing
  destination NPs gain outer-only `15008` rules from the caller's selector in
  the **policy pre-stage change** (design rule 9 step 1 and high-level Phase 1
  step 1), before the caller's capture; they are inert while the caller is
  unmeshed and avoid cross-Application sync races because the root
  (`vmubtkube-a`), `cnpg`, `immich`, and `thanos` Applications sync
  independently. The captured workload's own NP (only the trace connector)
  also gains its `15008` and link-local `13133` rules in the **policy
  pre-stage PR** rather than its capture change. This is a justified
  refinement of design rule 9 step 2: that NP selects connector pods
  regardless of ambient enrollment, so pre-staging keeps the allowances
  present through the label rollout and rollback until all connector pods are
  unmeshed; the retirement PR deletes the NP. Existing inner-port rules stay
  as rollback fallback through the capture window. After all captures pass,
  a separate retirement PR deletes the 11 Phase 1 NPs. Deletion is safe
  because the destination then has only meshed callers (or design rule 2 LAN
  services, which need no NP) and probes bypass ztunnel; see the link-local
  accepted risk below.
- **No paired inner+15008 rules are introduced**. The pre-existing
  `immich-server`/`immich-postgres` paired rules are removed with the
  NetworkPolicies at retirement rather than copied.

### D4. Per-caller policy design

#### CNPG operator

- New `istio-authorizationpolicy-cnpg-operator.yaml`:
  `cnpg-system/cnpg-operator-allow`, selector
  `app.kubernetes.io/name: cloudnative-pg`, rule `to.operation.ports:
  ["9443"]` with no source restriction (kube-apiserver webhook exception).
- In `istio-authorizationpolicy-cnpg-default.yaml` and
  `immich/istio-authorizationpolicies.yaml`, split the combined
  `ipBlock 192.168.224.0/20 -> ["8000","9187"]` rule into independent
  `["8000"]` and `["9187"]` rules, then add principal
  `cluster.local/ns/cnpg-system/sa/cnpg-manager` → `["8000"]`.
- In `cluster.default.yaml` (`NetworkPolicy/cnpg-default`) and
  `immich/networkpolicies.yaml` (`NetworkPolicy/immich-postgres`), add an
  outer-only `15008` rule from `namespaceSelector
  kubernetes.io/metadata.name=cnpg-system` + `podSelector
  app.kubernetes.io/name=cloudnative-pg` in the policy pre-stage PR
  (before capture).
- `cnpg-system` has no NP; the operator reaches `/pg/status` on unmeshed
  `weknora`/`woodpecker` via plaintext passthrough (source IP preserved).
  `barman-cloud` stays unmeshed.

#### Prometheus

- Keep the two existing SAs separate; do not merge them.
- `istio-authorizationpolicy-prometheus.yaml` contains:
  - `monitoring/prometheus-prom-kp-prometheus-allow`, selector
    `app.kubernetes.io/name: prometheus` + `app.kubernetes.io/instance:
    prom-kp-prometheus`: open rule `9090` (design rule 2 LAN) and principal
    `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `["8080"]`
    (self-scrape of reloader-web).
  - `monitoring/prometheus-ext-allow`, selector `app.kubernetes.io/name:
    prometheus` + `app.kubernetes.io/instance: ext`: open rule `9090`
    (design rule 2 LAN).
- `prometheus-ext` pre-stage sets `spec.automountServiceAccountToken: false`
  on the `Prometheus/ext` CR (`prometheus-ext.yaml`) and verifies the two
  pods roll unmeshed with the token unmounted.
- Destination policy additions (pre-staged before each capture):
  - `default/cnpg-default-allow`: principal `prom-kp-prometheus` → `9187`.
  - `immich/immich-postgres-allow`: principal `prom-kp-prometheus` → `9187`;
    `immich/immich-server-allow`: principal `prom-kp-prometheus` →
    `["8081","8082"]`.
  - `thanos/thanos-receive-router-allow`: first split the combined
    `ipBlock -> ["19291","10902"]` rule by port; add principal
    `prometheus-ext` and then `prom-kp-prometheus` → `19291`, and
    `prom-kp-prometheus` → `10902`.
  - `thanos-query-allow`: principal `prom-kp-prometheus` → `9090` (also
    principal `prom-grafana` added in the Grafana pre-stage).
  - `thanos-store-allow`, `thanos-compact-allow`,
    `thanos-receive-ingestor-default-allow`: principal `prom-kp-prometheus` →
    `10902`.
  - `thanos-receive-controller-allow`: principal `prom-kp-prometheus` →
    `8080`.
  - both memcached APs: principal `prom-kp-prometheus` → `9150`.
  - `projectcontour/envoy-allow-all` is untouched (boundary allow-all;
    Prometheus scrapes Envoy `8002`).
- Temporary `15008` NP rules (pre-staged before capture; inert while the
  caller is unmeshed):
  - `thanos-receive-router`: from `namespaceSelector
    monitoring` + `podSelector app.kubernetes.io/name: prometheus` → `15008`
    in the `prometheus-ext` pre-stage PR (covers both instances).
  - `default/cnpg-default`, `immich/immich-server`,
    `immich/immich-postgres`, and the six remaining Thanos NPs: same source
    selector → `15008` in the `prom-kp-prometheus` pre-stage PR.
- Capture `prometheus-ext` first (only the mesh destination is router
  `19291`; all unmeshed targets work through passthrough). Capture
  `prometheus-prom-kp-prometheus` second and verify all 200 targets, both
  remote-write queues, Kubernetes SD, and all unmeshed targets remain up.

#### Grafana and Alertmanager

- `istio-authorizationpolicy-grafana.yaml`: selector
  `app.kubernetes.io/name: grafana` + `app.kubernetes.io/instance: prom`,
  rule open `3000` (LAN HTTPS, Prometheus scrape, sidecar reload). No source
  restriction on `3000`; no `9094`/`6060` allowance.
- `istio-authorizationpolicy-alertmanager.yaml`: selector
  `app.kubernetes.io/name: alertmanager` + `app.kubernetes.io/instance:
  prom-kp-alertmanager`; rules:
  principals `cluster.local/ns/monitoring/sa/prom-kp-prometheus`,
  `cluster.local/ns/monitoring/sa/prometheus-ext`, and
  `cluster.local/ns/monitoring/sa/prom-grafana` → `["9093"]`;
  principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` → `["8080"]`.
  `prom-grafana` is required because the live `prom-kp-grafana-datasource`
  ConfigMap (confirmed in the 2026-12-22 audit; re-check in Task 7/15) points
  Grafana at `prom-kp-alertmanager.monitoring:9093`. If that ConfigMap
  lacks the Alertmanager datasource at execution time, stop and revise the
  plan instead of failing the grep-based check. No LAN source, no `9094`;
  the single replica has no gossip peer and scaling Alertmanager beyond one
  replica remains an explicit exception.
- Grafana pre-stage adds principal `prom-grafana` → `9090` to
  `thanos-query-allow` (the existing shared rule). It does not add principals
  for Grafana's calls to Prometheus/LAN ports (those APs are design rule 2
  open) or ClickHouse (unmeshed, Phase 3). The Alertmanager pre-stage
  includes `prom-grafana` on `9093` as above.
- Capture Grafana after both Prometheus captures (its query datasources and
  scrape are already ready); capture Alertmanager last. Alertmanager's
  pod-template label is set through `alertmanager.alertmanagerSpec.podMetadata.labels`
  (the chart's `alertmanager.podLabels` is for the upgrade-crd job and must
  not be used). Grafana uses `grafana.podLabels`.

#### OTel pipeline

Scope: the five OTel workloads listed above. `hyperdx-otel-collector` and
the `rustfs` sidecar are deferred to Phase 3.

- `monitoring/otel-agent-gateway`:
  `istio-authorizationpolicy-otel-agent-gateway.yaml`, selector
  `app: otel-agent-gateway`; open `["4317","4318"]` (design rule 2,
  including external agents and `paseo`); principal `prom-kp-prometheus` →
  `["8888"]`.
  Keep automount on (EndpointSlice resolver).
- `monitoring/otel-agent-trace-connector`:
  - Split SA: new `ServiceAccount/otel-agent-trace-connector` in
    `otel-agent-trace-connector.yaml`, Deployment
    `spec.serviceAccountName: otel-agent-trace-connector`, and
    `spec.automountServiceAccountToken: false`. Land this in the OTel
    pre-stage PR and verify the two pods roll unmeshed.
  - `istio-authorizationpolicy-otel-agent-trace-connector.yaml`, selector
    `app: otel-agent-trace-connector`; principal
    `cluster.local/ns/monitoring/sa/otel-agent-gateway` → `["4317"]`;
    principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` →
    `["8888"]`.
  - Router destination: add principal
    `cluster.local/ns/monitoring/sa/otel-agent-trace-connector` → `["19291"]`
    to `thanos-receive-router-allow` in the pre-stage PR.
  - Connector NetworkPolicy `monitoring/otel-agent-trace-connector`: in the
    OTel pre-stage PR add outer-only `15008` from gateway pods
    (`podSelector app: otel-agent-gateway`) and from monitoring Prometheus
    pods (`namespaceSelector monitoring` + `podSelector
    app.kubernetes.io/name: prometheus`), plus link-local
    `169.254.7.127/32` → `13133` for probes. Keep existing inner `4317`
    (gateway) and `8888` (monitoring) rules during transition; delete the NP
    in the retirement PR. Pre-staging keeps these rules in place while the
    connector capture PR is reverted and old captured pods drain (the NP
    selects pods regardless of ambient label), so rollback is label-only and
    cannot strip HBONE/probe access from still-captured replicas.
  - Gateway → connector: gateway is captured before connector; before
    connector capture the gateway's plaintext call is allowed by the
    connector NP's inner `4317` rule. After connector capture both use HBONE
    `15008` with the gateway principal.
  - Router: add router NetworkPolicy outer `15008` from
    `namespaceSelector monitoring` + `podSelector app: otel-agent-trace-connector`
    in the OTel pre-stage PR (before connector capture), alongside the router
    AP connector principal.
- Central `monitoring/otel-collector`:
  `istio-authorizationpolicy-otel-collector.yaml`, selector
  `app.kubernetes.io/name: opentelemetry-collector` +
  `app.kubernetes.io/instance: otel-collector` (namespace `monitoring`);
  open `["4317","4318","5140"]` (design rule 2; `5140` is the syslog TCP
  workload port; UDP bypasses ztunnel); principal `prom-kp-prometheus` →
  `["8888"]`.
  Keep automount on (`k8s_attributes`). Capture after Prometheus so the
  `8888` principal is usable; capture does not require a NP.
- `projectcontour/otel-collector`:
  `istio-authorizationpolicy-otel-collector-contour.yaml`, namespace
  `projectcontour`, selector name `opentelemetry-collector` + instance
  `otel-collector`; principals
  `cluster.local/ns/projectcontour/sa/envoy` and
  `cluster.local/ns/projectcontour/sa/python-envoy-authz` → `["4317"]`;
  principal `prom-kp-prometheus` → `["8888"]`. Set automount off in the OTel
  pre-stage via chart `serviceAccount.automountServiceAccountToken: false`
  (no Kubernetes API use). Capture after Prometheus; outbound export to the
  central collector uses its open `4317` or HBONE once both are captured.
- `monitoring/otel-logs`:
  `istio-authorizationpolicy-otel-logs.yaml`, selector
  `app.kubernetes.io/name: opentelemetry-collector` +
  `app.kubernetes.io/instance: otel-logs`; principal `prom-kp-prometheus` →
  `["8888"]`. Keep automount on. Capture with the other OTel components;
  outbound to unmeshed `hyperdx-otel-collector:4317` is passthrough until
  Phase 3.
- Capture order within OTel: pre-stage all five policies + connector SA
  split + connector NP `15008`/link-local + projectcontour automount off +
  router NP `15008` → gateway → connector (label-only capture) → central
  collector → projectcontour collector → otel-logs.
- No new ingress NP for any OTel workload whose callers are all meshed or
  design rule 2 open; the only OTel NP is the connector's existing NP, deleted
  at retirement.

### D5. Eventual policy and NetworkPolicy state

After the final retirement PR:

- No Istio `AuthorizationPolicy` has a source `ipBlocks` rule. All Phase 1
  destination APs are principal-only except the design rule 2 open ports
  (`thanos-query:9090`, `prometheus-prom-kp-prometheus:9090`,
  `prometheus-ext:9090`,
  `prom-grafana:3000`, central collector `4317/4318/5140`, and gateway
  `4317/4318`) and the kube-apiserver webhook exception `9443`.
  `thanos-query` retains explicit principal rules for its in-cluster callers
  alongside the open rule. The router has principal rules only, and its
  Service loses the `prom-remote-write.k8s.somemissing.info` hostname and the
  port `80` alias.
- The 11 Phase 1 NetworkPolicies are deleted:
  `default/cnpg-default`, `immich/immich-server`, `immich/immich-postgres`,
  the seven `thanos/*` policies, and
  `monitoring/otel-agent-trace-connector`. No paired app-port+15008 rule
  remains in those namespaces.
- 10 new AuthorizationPolicies are live (total 31 with the 21 Phase 0
  policies), all `ZtunnelAccepted=True`.
- Expected additional ambient Running pods from the audit baseline:
  +1 CNPG operator, +4 Prometheus, +1 Grafana, +1 Alertmanager, +14 OTel
  (central 1, projectcontour 1, logs 8, gateway 2, connector 2) = **55**
  Running ambient pods at the observed baseline; re-audit live inventory and
  compare UID sets rather than treating 55 as invariant.
- Namespace labels remain off (`monitoring`, `cnpg-system`); barman-cloud and
  the rest of `monitoring` remain unmeshed.

## Order and rollout rules

1. Every capture is preceded by a separate policy-only PR merged and synced
   first (no effect while the target is uncaptured).
2. Policy pre-stage PRs also add destination `15008` NP rules from the
   caller selector (design rule 9 step 1); they are inert while the caller is
   unmeshed. For the captured workload's own NetworkPolicy (only
   `otel-agent-trace-connector`), the temporary `15008`/link-local rules are
   also pre-staged there rather than in the capture change (justified
   refinement of design rule 9 step 2, because that NP selects the pods
   regardless of ambient label and rollback must not strip allowances from
   still-captured pods). Capture PRs are therefore label-only. Reverting a
   capture PR is the capture rollback; pre-staged destination/connector rules
   stay in place until retirement.
3. Capture one caller at a time. Do not start the next capture until the
   previous workload is captured, live checks pass, and the capture alert is
   quiet.
4. Only after all Phase 1 captures pass, merge the single retirement PR that
   removes every remaining Phase 1 `ipBlock` and deletes the 11 Phase 1
   NetworkPolicies (10 transitional destination NPs and the connector's own
   NP). Within each ArgoCD Application the AuthorizationPolicy updates and
   NP deletions apply together (`PruneLast=true`), and reverting the PR
   restores the original PodCIDR rules and NPs in one change (but not IP
   fallbacks for destinations newly introduced by Phase 1; see rule 5). This
   keeps IP fallbacks available throughout the capture window.
5. Rollback order is strict reverse: retirement PR first (restores the
   original PodCIDR rules and NPs), then Alertmanager → otel-logs →
   projectcontour collector → central collector → connector → gateway →
   Grafana → prometheus-kp → prometheus-ext → CNPG operator. Never remove an
   ALLOW policy or SA while its workload is still captured. Reverting the
   retirement PR restores only the original PodCIDR allowances; it does not
   create IP fallbacks for destinations newly introduced by Phase 1
   (Prometheus, Grafana, Alertmanager, gateway/connector, OTel collectors).
   Selective rollback therefore requires first rolling back (or explicitly
   restoring plaintext allowance for) every still-captured destination whose
   policy requires the departing caller's principal: Alertmanager and the
   OTel gateway/collector/logs/connector metrics require `prom-kp-prometheus`;
   Alertmanager requires `prometheus-ext` and `prom-grafana`; the connector
   requires `otel-agent-gateway`; and each destination AuthorizationPolicy
   must admit plaintext before that caller leaves the mesh. Verify restored
   policies and NetworkPolicies live before rolling back a caller; when in
   doubt roll back in strict reverse order. A caller cannot leave the mesh
   after retirement without first restoring the IP rule or design rule 2
   port that replaced its principal.
6. Final documentation/audit PR updates the runbook with the live state,
   identities, policy table, verification evidence, deferred namespace-label
   work and legacy TLS/exposure follow-ups.

## Risks and accepted limitations

- **ztunnel fail-closed blast radius grows.** Capturing monitoring callers
  makes scrapes, alerting, Grafana, and OTel ingestion depend on ztunnel on
  their nodes; capturing the CNPG operator adds control-plane status
  reconciliation. The existing ztunnel alerts, sequential rollout, rollback
  PRs, and capture alert are the mitigations. No waypoint/L7 HA is added.
- **Prometheus rollout gap.** During rolling capture, an old unmeshed
  Prometheus replica scraping a newly captured pod's `8080` reloader port is
  briefly denied (and principal-only scrape ports could gap similarly);
  the second replica continues scraping. Require all targets `up == 1` after
  the rollout completes, not during the first minute.
- **Connector rolls flush/split active traces.** The connector rolls once
  for the identity split (Task 9) and again for ambient capture (Task 11).
  The Deployment and coding-agent trace docs document that each roll flushes
  active turns with `shutdown` and can split traces as the consistent-hash
  ring changes. Schedule both connector rolls during low activity, record
  the expected shutdown/split behavior, and verify ordinary trace continuity
  afterwards; the separate identity and capture stages are kept for
  diagnostic safety.
- **CNPG webhook/open port.** The `443`→`9443` webhook port remains open to
  all sources (design rule 3 kube-apiserver exception). Verify with a
  server-side dry-run annotation and check ztunnel logs; `8080` stays closed.
- **CNPG webhook availability depends on ztunnel on the operator node.**
  All nine CNPG webhooks are `failurePolicy: Fail`. If ztunnel on the
  operator's node is down, admission calls to `9443` fail and block CNPG CR
  writes, including ScheduledBackup creation (`default` and `immich` each
  have a ScheduledBackup). The existing ztunnel alerts, pre-staged `9443`
  ALLOW policy, sequential rollout, and operator capture rollback are the
  mitigations.
- **ztunnel resource headroom.** Each ztunnel has a `500m` CPU / `512Mi`
  memory limit. Capturing `prom-kp-prometheus` adds 200-target scrapes and
  remote write through ztunnel; capturing `otel-logs` ships every node's
  logs through it. Run the ztunnel CPU/throttling/memory check after Tasks
  4, 6, 11, 12, 14, and 16 and in the final audit; stop and roll back if any
  ztunnel pod sustains CPU above `0.4` cores (80% of limit), memory above
  `400Mi` (80% of limit), or sustained CFS throttling.
- **Link-local probe path is broad after NetworkPolicy deletion.** Today
  most transitional destination NPs limit `169.254.7.127/32` probe SNAT to
  probe ports (CNPG `8000`; Immich postgres `8000`; Thanos `10902`, `8080`,
  `9150`, `11211`), while `immich-server` already has a portless link-local
  rule. After retirement the NPs are deleted, so any host-network process on
  the same node can reach every port on those pods through link-local and
  bypass ztunnel (for example CNPG `5432`, Thanos `10901`, memcached `11211`).
  This matches design rule 4 and is already true for workloads without a
  NetworkPolicy; accept it for Phase 1 and record it in the runbook (Task
  17). Node access control remains the boundary; re-adding a probe-only NP
  would reintroduce the second policy layer and is out of scope.
- **CNPG diagnostic pod-proxy port closed after retirement.** The operator's
  normal status calls use the `cnpg-manager` principal on `8000`; kubelet
  probes use link-local. Any ad-hoc `kube-apiserver` pod-proxy request to a
  CNPG instance's `8000` (not used by the operator, probes, or any normal
  controller) would be denied after retirement because no source `ipBlock`
  remains. Do not add an API-server allowance for it.
- **OTel LAN serving remains open.** Central collector `4317/4318/5140` and
  gateway `4317/4318` are intentionally design rule 2 open; external/LAN
  callers and unmeshed in-cluster clients (ArgoCD, istiod, fluent-bit, `paseo`, external
  log shippers) continue to work. syslog UDP is outside ztunnel by design.
  Application TLS/auth remains the boundary on those ports; syslog is
  plaintext legacy.
- **Single-replica components.** Grafana, Alertmanager, central collector and
  projectcontour collector roll with brief restart windows; Alertmanager
  gossip `9094` is not enabled/captured and scaling `replicas > 1` is a future
  exception. Central collector uses `maxUnavailable: 0`/`maxSurge: 100%`
  overlap; UDP syslog can lose packets during the overlap.
- **Legacy plaintext/no-auth LAN endpoints.** `prometheus.k8s.somemissing.info`
  and `prometheus-ext.k8s.somemissing.info` serve plain HTTP without auth;
  `prometheus-ext`/`prom-kp` `9090` stay design rule 2 open, and the existing
  `thanos-query` LAN access stays open. The plaintext `prom-remote-write`
  endpoint is removed at retirement. Moving the others to TLS/auth is
  recorded as a follow-up, not solved here (matches the
  Thanos Plan/runbook legacy exception note).
- **CNPG/WeKnora/Woodpecker gaps remain.** Barman stays unmeshed; unmeshed
  `weknora`/`woodpecker` CNPG status remains plaintext; their broad
  NetworkPolicies/absent NP are Phase 2/3 work. Captured operator → unmeshed
  destinations relies on the established passthrough/source-IP-preserved
  behavior and is verified after operator capture.
- **Capture alert blind spot unchanged.** A chart upgrade that drops a pod's
  ambient label also drops intent; namespace labeling and the media static
  list remain later work. Phase 1 verifies full pod UID sets and KSM
  annotations after every capture.
- **LAN port matching.** All AP port checks use workload ports (`3000`,
  `9443`, `5140`). If a live probe contradicts this after capture, stop and
  investigate ztunnel port matching rather than widening a port rule.

## Deferred follow-ups

1. Label `monitoring` after the rest of its workloads have ALLOW policies and
   SA splits; label `cnpg-system` and enroll or opt out `barman-cloud`.
2. Move legacy LAN endpoints (`prometheus`, `prometheus-ext`, syslog/TCP
   ingest, `thanos-query`) to external-dns TLS/auth as appropriate.
3. Enroll `hyperdx-otel-collector` and the `rustfs` metrics sidecar with their
   Phase 3 namespaces; then tighten central/OTel egress policy.
4. Existing Phase 0 parked minors (optional duplicate KSM test series,
   kubelet-args quoting) and optional `cukk` drain observability remain
   parked.
5. Phase 2: confirm no PodCIDR/paired 15008 remains; enroll WeKnora Postgres
   with its own SA; switch `immich`, `weknora`, `thanos` to namespace labels;
   leave `default` pod-level until Phase 3.
