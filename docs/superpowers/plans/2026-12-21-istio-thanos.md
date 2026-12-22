# Enroll the Thanos stack in Istio ambient Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Enroll every pod in the `thanos` namespace (query, receive router, 5 ingestors, store, compact, receive-controller, and both memcached caches) in Istio 1.32.2 ambient mode with Istio L4 ALLOW AuthorizationPolicies as the only access policy for meshed workloads and seven transitional NetworkPolicies that narrow unmeshed Prometheus scrape `ipBlock` callers while preserving unmeshed Prometheus, Grafana, OTel, and external `docker01` access.

**Architecture:** Pre-stage complete ALLOW AuthorizationPolicies (required before or with enrollment under the live mesh-wide `AuthorizationPolicy/allow-nothing` default deny) and seven transitional Calico NetworkPolicies while every Thanos pod is still unmeshed. Following the cluster "NetworkPolicy and AuthorizationPolicy pattern" (`docs/istio-ambient-runbook.md`, PRs #1833/#1834/#1835), AuthorizationPolicy principals enforce inner `10901`/`11211`; NetworkPolicies select only ambient-labeled destination pods and remain only for the seven workloads whose unmeshed Prometheus metrics scrape `ipBlock` caller is narrowed by a source selector (plus router's PodCIDR `19291` remote-write path while its NetworkPolicy exists), with `15008` from intended meshed peers and link-local probe rules. `thanos-query` has no NetworkPolicy: its PodCIDR-wide `9090` boundary rule cannot be narrowed by a source selector, so it is governed by its AuthorizationPolicy alone. Then enroll in dependency order — query/router, store/compact/controller, ingestors, memcached caches — using existing ServiceAccounts, pod-level `istio.io/dataplane-mode: ambient` labels, and explicit PodCIDR `ipBlocks` only for unmeshed/metrics/boundary ports. Internal listeners stay plaintext/no-auth and rely on Istio L4. Keep monitoring and external callers unmeshed; preserve legacy remote-write/query boundary traffic without adding new ad-hoc ClusterIP/pod-IP/unmanaged exposure; record external-dns/TLS/auth migration as follow-up.

**Tech Stack:** Istio 1.32.2 ambient (ztunnel, L4 AuthorizationPolicy), Kubernetes 1.37.3, Calico 3.33.1 IPIP, ArgoCD Applications, Helm (`cloudpirates/memcached` 0.14.15), kubeconform, pluto, yq, jq.

**Spec:** `docs/superpowers/specs/2026-12-21-istio-thanos-design.md`

> **Status (2026-12-22):** PRs 1–5 are merged and live-verified (#1837
> policies, #1842 query/router, #1844 store/compact/controller, #1850
> ingestors, #1864 memcached); PR 6 audit is recorded in
> `docs/istio-ambient-runbook.md` §8 (PR #1866). The plan
> follows the current runbook "NetworkPolicy and AuthorizationPolicy
> pattern" (`docs/istio-ambient-runbook.md`): mesh-wide
> `AuthorizationPolicy/allow-nothing` default deny live,
> AuthorizationPolicy as the only access policy for meshed workloads,
> transitional NetworkPolicies with outer `15008` only for meshed peers and
> inner ports enforced by principals, pod-level staged enrollment now with
> the runbook's namespace target deferred.

## Global Constraints

- **One PR per task.** Branch each task from current `origin/main` in an isolated worktree/branch; open its PR, and do not start the next task until the previous PR is merged, ArgoCD is Synced, and live verification passes. Never combine phases in one PR.
- **Git hygiene:** preserve unrelated working-tree changes; use an isolated worktree (the current checkout may be on an unrelated dirty branch); stage explicit paths only; never use blanket `git add`; never push to `main`. The spec/design doc and this plan must be merged before implementation PR 1 (assert the spec exists at task start).
- **Scope:** pod-level `istio.io/dataplane-mode: ambient` on all eight `thanos` workloads only. Never label namespace `thanos` in this plan: pod-level staged enrollment is the current cluster state, and the runbook's namespace enrollment target is deferred per runbook pattern rule 6 until every Thanos pod has its own ALLOW policy and the Task 6 audit passes. Do not enroll any monitoring pod (`prom-kp-prometheus`, `prometheus-ext`, `prom-grafana`, `otel-agent-trace-connector`, OTel collectors), external `docker01`, or any other namespace. No waypoints, Gateway API CRDs, L7 policy, sidecar mode, `RequestAuthentication`, or `PeerAuthentication`.
- **Identities:** existing ServiceAccounts only — `thanos-query`, `thanos-receive-router`, `thanos-receive-ingestor`, `thanos-store`, `thanos-compact`, `thanos-receive-controller`, `caching-bucket-memcached`, `index-cache-memcached`. No new SAs/RBAC. Set `automountServiceAccountToken: false` on query/router/ingestor/store/compact pod templates while enrolling; keep the receive-controller's ServiceAccount token (it watches objects and writes `ConfigMap/thanos-receive-generated`). Memcached chart already sets `automountServiceAccountToken: false`.
- **Policy files:** create `thanos/networkpolicies.yaml` and `thanos/istio-authorizationpolicies.yaml`; both live under the existing `thanos` ArgoCD Application path. Policy names: seven NetworkPolicies `thanos-receive-router`, `thanos-store`, `thanos-compact`, `thanos-receive-controller`, `thanos-receive-ingestor-default`, `thanos-caching-bucket-memcached`, `thanos-index-cache-memcached` (no `thanos-query` NetworkPolicy); eight AuthorizationPolicies with the same names plus `thanos-query-allow` (`<name>-allow`).
- **Selectors:** use existing workload labels from the spec exactly: query (`app.kubernetes.io/component: query-layer`, `instance: thanos-query`, `name: thanos-query`); router (`component: thanos-receive-router`, `instance: thanos-receive`, `name: thanos-receive`); ingestor (`component: database-write-hashring`, `instance: thanos-receive-ingestor-default`, `name: thanos-receive`); store (`component: object-store-gateway`, `instance: thanos-store`, `name: thanos-store`); compact (`component: database-compactor`, `instance: thanos-compact`, `name: thanos-compact`); controller (`name: thanos-receive-controller`); memcached (`name: memcached`, plus `instance: caching-bucket` or `instance: index-cache`).
- **Policy selection guidance:** follow `docs/istio-ambient-runbook.md` "NetworkPolicy and AuthorizationPolicy pattern" (PRs #1833/#1834/#1835): one policy layer per workload — `AuthorizationPolicy` ALLOW is the only access policy for a meshed workload; Calico `NetworkPolicy` remains only for unmeshed workloads or transitional meshed workloads with an unmeshed caller admitted through a PodCIDR-wide `ipBlocks` rule where the NetworkPolicy source selector is the only thing narrowing that port (today Prometheus scrapes and the CNPG operator status API). While such a NetworkPolicy exists it must allow `15008` from meshed callers and `169.254.7.127/32`. `thanos-query` has no NetworkPolicy (its PodCIDR-wide `9090` boundary rule cannot be narrowed by a source selector). Mesh-wide `AuthorizationPolicy/allow-nothing` in `istio-system` denies every enrolled workload by default, so every workload needs its own ALLOW policy before or with enrollment; removing a sole ALLOW policy denies traffic rather than restoring default-allow.
- **Exact internal policy rules:** AuthorizationPolicy principals are `cluster.local/ns/thanos/sa/<sa>` on inner ports: query→store/ingestor `10901`; router→ingestor `10901`; store→each memcached `11211`. Plaintext boundary/metrics ipBlock rules use `source.ipBlocks: 192.168.224.0/20` (Calico PodCIDR; also covers external clients SNATed to node IPIP tunnel addresses) on ports query `9090`, router `19291`/`10902`, store/compact/ingestor `10902`, controller `8080`, memcached `9150`. Never put `ipBlock` on `10901`/`11211`. The seven transitional NetworkPolicies include workload labels plus `istio.io/dataplane-mode: ambient` in `podSelector`; they narrow the unmeshed Prometheus metrics scrape source via the monitoring selector, keep router's PodCIDR `19291` path while its policy exists, and allow link-local probe ports plus HBONE outer TCP `15008` only from intended meshed internal peers. Never put inner `10901`/`11211` in NetworkPolicy; never add a `from`-less NetworkPolicy rule; never add open `15008`; attach TCP `15008` only to rules for intended meshed internal peers.
- **No ingress/gRPC additions:** query/router `10901` inbound has no production caller; ingestor `19291` has no production inbound caller (no ingress allow rule; network clients denied). `kubectl port-forward` via kubelet/CRI is expected to bypass policy for ad-hoc TSDB stats diagnostics; verify live in Task 4 before relying on it, and if blocked document a temporary measurement fallback rather than adding a permanent `19291` allow rule. If a live audit finds an unexpected caller, stop and report rather than broadening a rule.
- **Boundary behavior preserved:** query HTTP `9090` remains reachable from Grafana and direct LAN ClusterIP clients; router remote-write `19291` (Service ports `19291` and `80` both map to workload `19291`) remains reachable from the 3 in-cluster Prometheus/OTel clients and external `docker01`. External traffic is SNATed to a node Calico IPIP tunnel address inside `192.168.224.0/20` (observed `docker01` from `192.168.231.192`), so PodCIDR ipBlocks are required and must not be replaced with `172.16.1.128/32` alone. These are pre-existing legacy boundary flows, not new exposure; current `README.md` "DNS zones and TLS" / runbook guidance requires external-dns hostnames (`k8s` local; `apps` internet with the default mTLS pattern and matching dnsimple CNAME) with cert-manager Let's Encrypt TLS and authentication where supported unless explicitly public. Do not add new ad-hoc ClusterIP/pod-IP/unmanaged-hostname exposure; record external-dns/TLS/auth migration or exception as follow-up in PR 6.
- **No unrelated changes:** no Thanos flags/args/images/retention/object-store/tracing/HPA/PDB/Service/ServiceMonitor/alert changes; no Calico Felix/IPPool changes — `workloadSourceSpoofing` stays at its default (`Disabled`), and only if RPF drops are actually observed add `workloadSourceSpoofing: Any` on `FelixConfiguration/default` and the narrow `192.168.224.0/20` PodCIDR annotation together (never `0.0.0.0/0`) plus an admission-restriction follow-up; no egress policy; no monitoring changes; no CNPG changes. For meshed HBONE traffic Calico/NetworkPolicy sees only the outer `15008` and cannot enforce inner ports or identities; record the denying layer (destination ztunnel policy log vs Calico evidence). Memcached chart changes are limited to top-level `podLabels`.
- **Strict rollback order:** PR 6 docs → PR 5 memcached → PR 4 ingestor → PR 3 store/compact/controller → PR 2 query/router → PR 1 policies. Enrollment rollback removes ambient labels/automount edits (or chart `podLabels`) first, waits for workload rollouts to finish unmeshed, keeps policies until all meshed workloads are out; then revert earlier PRs. Because mesh-wide `AuthorizationPolicy/allow-nothing` is live, removing a workload's sole ALLOW policy while it remains ambient denies its captured inbound traffic instead of restoring default-allow; removing `allow-nothing` itself restores default-allow for enrolled workloads without their own ALLOW policy (a security relaxation). No SA migration/data migration.
- **Probe safety and no secrets:** use Job-owned temporary pods (never bare Pods) with a never-true readinessGate (`test.somemissing.info/never-ready`), `automountServiceAccountToken: false`, bounded deadline, and explicit cleanup; use the helper from `docs/superpowers/plans/2026-12-20-istio-ambient.md`; never print private keys/tokens/Secret values. Wrong-SA/plaintext probes against store/ingestor/memcached must be created in namespace `thanos` with the caller's exact source labels (plus `istio.io/dataplane-mode=ambient` for HBONE probes) so the active NetworkPolicy admits an ambient probe's outer `15008` and the destination ztunnel denies the wrong principal; plaintext probes to inner `10901`/`11211` are denied by Calico NetworkPolicy because inner ports are not in NetworkPolicy (no ztunnel log). Probes in another namespace or without matching labels are denied by Calico. Destination ztunnel `allow policies exist, but none allowed` logs are the authoritative ambient denial evidence when traffic reaches ztunnel; record the denying layer. Never use connect latency/time_connect as the signal.
- **Validation:** stage explicit paths before validators so untracked files enter `git ls-files`; run `sh .ci/validate.sh`, `sh .ci/validate-pluto.sh`, and `sh .ci/validate-helm.sh` for the memcached chart-value task (local Helm 3.14.3 has a known pre-existing failure only on untouched `immich/application.immich.yaml`; if that is the only failure, record it and rely on CI `validate-helm`, using `SKIP=helm-validate` only for that local known failure). Run `yq`/`jq` assertions for exact selectors/ports/rules. Inspect all pods/nodes, not samples; check ztunnel workload identity/deny logs without printing the full config dump. Capture actual command output in PR descriptions.

## Review Focus

1. **Internal HBONE flows break or become exposed:** missing/misplaced `15008`, wrong selector/label, wrong principal, or an unauthorized source on gRPC `10901`/memcached `11211` would break query→store/ingestor, router→ingestor, or store→memcached, or let wrong identities through. Pinned in Tasks 1–5 by exact `yq` policy assertions (AuthorizationPolicy principals primary; NetworkPolicy ambient selector + outer `15008` only, no inner-port duplication), staged positive production flows after each rollout, negative Job-owned wrong-SA/plaintext probes, and record of ztunnel vs Calico denial layer.
2. **Plaintext boundary callers denied or wrongly broadened:** unmeshed Prometheus/Grafana/OTel clients and external `docker01` have no identity; external traffic arrives SNATed to a node IPIP tunnel address inside `192.168.224.0/20`, not `172.16.1.128`. A missing PodCIDR ipBlock, wrong port, or wrong monitoring NetworkPolicy selector breaks scraping/query/remote write. Pinned in Task 1 baseline and Task 2/3/5 verification by `up` targets for every Thanos component, Grafana/query and LAN query GETs, fresh samples for all tenants incl. docker01, and exact policy assertions.
3. **ALLOW policy pre-staged too late/incomplete or automount/SA regression:** an incomplete ALLOW policy or added/removed SA token can deny valid plaintext/HBONE traffic or break receive-controller API updates. Pinned in Task 1 by pre-stage AuthorizationPolicy/NetworkPolicy-inert structural verification plus `ZtunnelAccepted=True`, in Tasks 2–5 by staged activation/negative probes, and in Task 3 by controller ConfigMap update/API checks and automount assertions.
4. **Ztunnel/Calico capacity, RPF, or rollout mixed-state failure:** continuous remote write, query fan-out, ~180 persistent memcached connections per store, and mixed old/new StatefulSet/Deployment pods can expose ztunnel CPU/memory pressure, missing `15008`/plaintext allowances, or RPF drops. Pinned in Tasks 2–5 by all-node ztunnel health/resource checks, absence of `cni.projectcalico.org/allowedSourcePrefixes`, rollout/pod-creation checks, production flow checks during rolling updates, and explicit reverse-order rollback notes.
5. **Memcached/ingestor/store rolling restart or unexpected caller regression:** single-replica memcached restarts, StatefulSet ordering, or an unobserved inbound query/router/ingestor port could cause cache cold-start, write/read gaps, or an undocumented denial. Pinned in Tasks 3–5 by all old pods gone/new pods Ready/HBONE checks, cache/compaction/ingestor data metrics, rollback steps keeping policies until unenrolled, and audit stopping on any unexpected caller; Task 6 records the live traffic matrix and changes no rules.
6. **Policy/exposure guidance drift:** the plan must follow current runbook "NetworkPolicy and AuthorizationPolicy pattern" (PRs #1833/#1834/#1835) — mesh-wide `allow-nothing` default deny, `AuthorizationPolicy` ALLOW as the only access policy for meshed workloads, Calico `NetworkPolicy` only for unmeshed/transitional `ipBlock`-narrowing cases (seven Thanos workloads, no `thanos-query` NetworkPolicy), no inner `10901`/`11211` duplication, internal listeners plaintext/no-auth relying on Istio L4, no new ad-hoc ClusterIP/pod-IP/unmanaged-hostname exposure, and legacy query ClusterIP/plaintext remote-write preserved only with documented external-dns/TLS/auth follow-up (`apps` hostnames use default mTLS pattern + dnsimple CNAME). Pinned by Task 1 structural assertions and Task 6 runbook alignment.

---

### Task 1: Pre-stage Thanos NetworkPolicies and AuthorizationPolicies (PR 1)

**Files:**
- Create: `thanos/networkpolicies.yaml`
- Create: `thanos/istio-authorizationpolicies.yaml`

**Interfaces:**
- Consumes: existing `thanos` Services/pods/selectors and label set; existing Istio 1.32.2 CRDs; no enrollment yet.
- Produces: seven transitional NetworkPolicies (no `thanos-query` NetworkPolicy) and eight AuthorizationPolicies (`<name>-allow`) in namespace `thanos`; later tasks add pod labels only.

- [x] **Step 1: Create branch from current `origin/main` and capture baseline**

```bash
git fetch origin
git switch -c feat/istio-thanos-prestage origin/main
git branch --show-current
test -f docs/superpowers/specs/2026-12-21-istio-thanos-design.md
kubectl -n thanos get pods -o wide --show-labels
kubectl -n thanos get networkpolicy,authorizationpolicy -o wide 2>&1 || true
kubectl -n thanos get pods -o json | jq -r '.items[] | [.metadata.name, (.spec.serviceAccountName // "default"), (.spec.automountServiceAccountToken | tostring), .status.podIP] | @tsv' | sort
kubectl get ippool default-ipv4-ippool -o jsonpath='{.spec.cidr}{" ipip="}{.spec.ipipMode}{" natOutgoing="}{.spec.natOutgoing}{"\n"}'
kubectl get nodes -o json | jq -r '.items[] | [.metadata.name, .metadata.annotations["projectcalico.org/IPv4IPIPTunnelAddr"]] | @tsv'
```
Expected: branch is `feat/istio-thanos-prestage`; spec exists; all Thanos pods are non-ambient with their existing SAs (memcached automount `false`, Thanos-components automount unset/true); no NetworkPolicy/AuthorizationPolicy exists in `thanos`; PodCIDR `192.168.224.0/20`, `ipip=Always`, `natOutgoing=true`; node IPIP tunnel addresses all inside PodCIDR. If any baseline differs, stop and report.

Capture baseline application traffic before adding policies (record observed values, then add them to the PR description):

```bash
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
R=$(kubectl -n thanos get svc thanos-receive-router -o jsonpath='{.spec.clusterIP}')
curl -fsS "http://${Q}:9090/-/ready"
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="vmubtkube-a"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="ext"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="docker01"}' | jq -r '.status, (.data.result|length)'
kubectl -n monitoring get prometheus prom-kp-prometheus -o jsonpath='{.spec.serviceAccountName}{"\n"}'
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o wide
kubectl -n thanos logs deploy/thanos-query --since=10m | tail -30
kubectl -n thanos logs deploy/thanos-receive-router --since=10m | tail -30
```
Also record router remote-write source connections from both router pods (`/proc/net/tcp6` parsing or `ss`/metrics), store/memcached connection counts, and Prometheus Thanos targets (`up` for thanos-compact/query/receive-ingestor/receive-router/store/receive-controller and memcached metrics). Expected baseline: query API ready; all three tenant queries return data (up to Prometheus retention); Prometheus labels and `up` targets present; router accepts connections from 2 kube-prometheus pods, 2 prometheus-ext pods, 2 otel-agent-trace-connector pods, and the SNATed docker01 source inside `192.168.224.0/20` (`192.168.231.192` observed). Also confirm query/router logs show no unexpected inbound gRPC `10901` callers (none expected; `10901` has no allow rule from PR 1 onward). If no consistent baseline exists, stop and report before applying policies.

- [x] **Step 2: Create `thanos/networkpolicies.yaml`**

Write exactly these seven transitional Ingress-only policies. Following the current runbook "NetworkPolicy and AuthorizationPolicy pattern" (#1833/#1834/#1835), they select only ambient-labeled destination pods (`istio.io/dataplane-mode: ambient` plus workload labels), remain only because the unmeshed Prometheus metrics scrape `ipBlock` caller is narrowed by the monitoring selector (plus router's PodCIDR `19291` path while its NetworkPolicy exists), and allow kubelet probes plus HBONE outer `15008` from intended meshed internal peers. `thanos-query` has no NetworkPolicy (one-policy-layer pattern: its PodCIDR-wide `9090` boundary rule cannot be narrowed by a source selector). Inner `10901`/`11211` allowlists stay in AuthorizationPolicy only; no egress restrictions, no from-less rules.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: thanos-receive-router
  namespace: thanos
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/component: thanos-receive-router
      app.kubernetes.io/instance: thanos-receive
      app.kubernetes.io/name: thanos-receive
      istio.io/dataplane-mode: ambient
  policyTypes:
    - Ingress
  ingress:
    # Remote-write 19291 (Service ports 19291 and 80 -> 19291) from
    # in-cluster Prometheus/otel-agent-trace-connector and external docker01.
    # External traffic arrives SNATed to a node Calico IPIP tunnel address
    # inside PodCIDR.
    - from:
        - ipBlock:
            cidr: 192.168.224.0/20
      ports:
        - protocol: TCP
          port: 19291
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 10902
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 10902
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: thanos-store
  namespace: thanos
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/component: object-store-gateway
      app.kubernetes.io/instance: thanos-store
      app.kubernetes.io/name: thanos-store
      istio.io/dataplane-mode: ambient
  policyTypes:
    - Ingress
  ingress:
    # HBONE outer port only; inner 10901 is enforced by AuthorizationPolicy.
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/component: query-layer
              app.kubernetes.io/instance: thanos-query
              app.kubernetes.io/name: thanos-query
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 10902
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 10902
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: thanos-compact
  namespace: thanos
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/component: database-compactor
      app.kubernetes.io/instance: thanos-compact
      app.kubernetes.io/name: thanos-compact
      istio.io/dataplane-mode: ambient
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 10902
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 10902
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: thanos-receive-controller
  namespace: thanos
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: thanos-receive-controller
      istio.io/dataplane-mode: ambient
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 8080
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: thanos-receive-ingestor-default
  namespace: thanos
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/component: database-write-hashring
      app.kubernetes.io/instance: thanos-receive-ingestor-default
      app.kubernetes.io/name: thanos-receive
      istio.io/dataplane-mode: ambient
  policyTypes:
    - Ingress
  ingress:
    # HBONE outer port only; inner 10901 is enforced by AuthorizationPolicy.
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/component: query-layer
              app.kubernetes.io/instance: thanos-query
              app.kubernetes.io/name: thanos-query
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/component: thanos-receive-router
              app.kubernetes.io/instance: thanos-receive
              app.kubernetes.io/name: thanos-receive
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 10902
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 10902
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: thanos-caching-bucket-memcached
  namespace: thanos
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: caching-bucket
      app.kubernetes.io/name: memcached
      istio.io/dataplane-mode: ambient
  policyTypes:
    - Ingress
  ingress:
    # HBONE outer port only; inner 11211 is enforced by AuthorizationPolicy.
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/component: object-store-gateway
              app.kubernetes.io/instance: thanos-store
              app.kubernetes.io/name: thanos-store
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 9150
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 11211
        - protocol: TCP
          port: 9150
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: thanos-index-cache-memcached
  namespace: thanos
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: index-cache
      app.kubernetes.io/name: memcached
      istio.io/dataplane-mode: ambient
  policyTypes:
    - Ingress
  ingress:
    # HBONE outer port only; inner 11211 is enforced by AuthorizationPolicy.
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/component: object-store-gateway
              app.kubernetes.io/instance: thanos-store
              app.kubernetes.io/name: thanos-store
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 9150
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 11211
        - protocol: TCP
          port: 9150
```

- [x] **Step 3: Create `thanos/istio-authorizationpolicies.yaml`**

Write exactly these eight ALLOW policies. Keep principal rules on internal application ports and PodCIDR ipBlock rules only on plaintext boundary/metrics ports; no ipBlock on `10901` or `11211`; no `15008` in Istio policy (Istio matches inner workload ports).

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-query-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: query-layer
      app.kubernetes.io/instance: thanos-query
      app.kubernetes.io/name: thanos-query
  action: ALLOW
  rules:
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "9090"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-receive-router-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: thanos-receive-router
      app.kubernetes.io/instance: thanos-receive
      app.kubernetes.io/name: thanos-receive
  action: ALLOW
  rules:
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "19291"
              - "10902"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-store-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: object-store-gateway
      app.kubernetes.io/instance: thanos-store
      app.kubernetes.io/name: thanos-store
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/thanos/sa/thanos-query
      to:
        - operation:
            ports:
              - "10901"
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "10902"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-compact-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: database-compactor
      app.kubernetes.io/instance: thanos-compact
      app.kubernetes.io/name: thanos-compact
  action: ALLOW
  rules:
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "10902"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-receive-controller-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: thanos-receive-controller
  action: ALLOW
  rules:
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "8080"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-receive-ingestor-default-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: database-write-hashring
      app.kubernetes.io/instance: thanos-receive-ingestor-default
      app.kubernetes.io/name: thanos-receive
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/thanos/sa/thanos-query
              - cluster.local/ns/thanos/sa/thanos-receive-router
      to:
        - operation:
            ports:
              - "10901"
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "10902"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-caching-bucket-memcached-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/instance: caching-bucket
      app.kubernetes.io/name: memcached
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/thanos/sa/thanos-store
      to:
        - operation:
            ports:
              - "11211"
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "9150"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: thanos-index-cache-memcached-allow
  namespace: thanos
spec:
  selector:
    matchLabels:
      app.kubernetes.io/instance: index-cache
      app.kubernetes.io/name: memcached
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/thanos/sa/thanos-store
      to:
        - operation:
            ports:
              - "11211"
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "9150"
```

- [x] **Step 4: Stage explicit paths, assert rules, and validate**

```bash
git add thanos/networkpolicies.yaml thanos/istio-authorizationpolicies.yaml
git diff --cached --check
yq ea '[select(.kind=="NetworkPolicy")] | length' thanos/networkpolicies.yaml
yq ea '[select(.kind=="NetworkPolicy" and .metadata.name=="thanos-query")] | length' thanos/networkpolicies.yaml
yq ea '[select(.kind=="NetworkPolicy") | select(.spec.policyTypes == ["Ingress"]) | select((.spec.ingress[] | has("from")) | not)] | length' thanos/networkpolicies.yaml
yq ea '[select(.kind=="NetworkPolicy") | .spec.podSelector.matchLabels | to_entries[] | .key] | unique' thanos/networkpolicies.yaml
yq ea '[select(.kind=="NetworkPolicy") | select(.spec.podSelector.matchLabels["istio.io/dataplane-mode"] == "ambient")] | length' thanos/networkpolicies.yaml
yq ea '[select(.kind=="NetworkPolicy") | .spec.ingress[] | select(.ports[]?.port == 15008)] | length' thanos/networkpolicies.yaml
yq ea '[select(.kind=="NetworkPolicy") | .spec.ingress[] | .ports[]? | select(.port == 10901)] | length' thanos/networkpolicies.yaml
yq ea '[select(.kind=="NetworkPolicy") | .spec.ingress[] | select(.ports[]?.port == 11211) | .from[] | select(.ipBlock.cidr != "169.254.7.127/32")] | length' thanos/networkpolicies.yaml
yq ea '[select(.kind=="AuthorizationPolicy")] | length' thanos/istio-authorizationpolicies.yaml
yq ea '[select(.kind=="AuthorizationPolicy") | .spec.rules[] | select(.from[].source.ipBlocks != null) | .to[].operation.ports[]] | unique' thanos/istio-authorizationpolicies.yaml
yq ea '[select(.kind=="AuthorizationPolicy") | .spec.rules[] | select(.from[].source.principals != null) | .to[].operation.ports[]] | unique' thanos/istio-authorizationpolicies.yaml
sh .ci/validate.sh
sh .ci/validate-pluto.sh
```
Expected: 7 NetworkPolicies (and 0 `thanos-query` NetworkPolicies); zero from-less rules; selector-key set only `app.kubernetes.io/component|instance|name|istio.io/dataplane-mode`; all 7 NetworkPolicies select `istio.io/dataplane-mode: ambient`; exactly 5 ingress rules contain `15008` (query-source rules for store/ingestor, router-source rule for ingestor, store-source rules for both memcached); zero NetworkPolicy rules expose inner `10901`; `11211` in NetworkPolicy only appears for link-local `169.254.7.127/32` probes; 8 AuthorizationPolicies; AuthorizationPolicy ipBlock ports set is exactly `{9090,19291,10902,8080,9150}` and never includes `10901`/`11211`; principal ports set is exactly `{10901,11211}`; validation scripts exit 0. Stage explicit files again (or keep staged) for any validator rerun.

- [x] **Step 5: Commit, push, and open PR 1**

```bash
git diff --cached --check
git commit -m "feat(istio): pre-stage Thanos network and authorization policies"
git push -u origin feat/istio-thanos-prestage
gh pr create --base main --head feat/istio-thanos-prestage \
  --title "feat(istio): pre-stage Thanos network and authorization policies" \
  --body "Adds 7 transitional NetworkPolicies (ambient destination selector; monitoring Prometheus metrics source narrowing, router PodCIDR remote-write path, probes, HBONE outer 15008; no thanos-query NetworkPolicy) and 8 ALLOW AuthorizationPolicies (the only access policy for meshed workloads) for the Thanos namespace (query, router, 5 ingestors, store, compact, receive-controller, both memcached caches), following docs/istio-ambient-runbook.md NetworkPolicy and AuthorizationPolicy pattern. No Thanos pod is enrolled; both policy sets are inert until enrollment because NetworkPolicies select ambient-labeled pods and AuthorizationPolicies target unmeshed pods. Unmeshed Prometheus/Grafana/OTel/external docker01 flows are preserved via monitoring selectors, PodCIDR ipBlocks on plaintext ports, and link-local probe rules. Spec: docs/superpowers/specs/2026-12-21-istio-thanos-design.md"
```

- [x] **Step 6: Post-merge live verification while all pods remain unmeshed**

Wait for root ArgoCD app `vmubtkube-a` and child `thanos` app Synced/Healthy. Run:

```bash
kubectl -n thanos get networkpolicy,authorizationpolicy
kubectl -n thanos get authorizationpolicy -o json | jq -r '.items[] | [.metadata.name, ((.status.conditions // []) | map(.type + "=" + .status) | join(","))] | @tsv'
kubectl -n thanos get authorizationpolicy thanos-query-allow -o yaml | yq '.status.conditions'
kubectl -n thanos get pods -o wide --show-labels
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsS "http://${Q}:9090/-/ready"
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="vmubtkube-a"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="ext"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="docker01"}' | jq -r '.status, (.data.result|length)'
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o wide
kubectl -n thanos logs deploy/thanos-query --since=10m | tail -30
kubectl -n thanos logs deploy/thanos-receive-router --since=10m | tail -30
```
Expected: 7 NetworkPolicies and 8 AuthorizationPolicies exist; both sets are inert because every NetworkPolicy podSelector requires `istio.io/dataplane-mode: ambient` and every pod still lacks that label, while AuthorizationPolicies have status `ZtunnelAccepted=True` and are inert because no target pod is ambient; every Thanos pod retains its SA/automount state; query API/Grafana/LAN query work; all tenant queries still return data; Prometheus Thanos and memcached targets remain `up == 1`; router still accepts remote write from all four clients including docker01; S3/OTel/controller traffic works; query/router logs show no unexpected inbound gRPC `10901` callers (if a client is failing after PR 1, stop and report—do not broaden the rule).

Then assert the NetworkPolicies select no current pod and have gap-only shape (no live negative probe is possible before enrollment because the policies are not selected):

```bash
kubectl -n thanos get pods -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | .metadata.name'
kubectl -n thanos get networkpolicy -o json | jq -r '.items[] | [.metadata.name, .spec.podSelector.matchLabels["istio.io/dataplane-mode"], ([.spec.ingress[].ports[]? | select(.port==10901)] | length)] | @tsv'
kubectl get jobs -A | grep -E 'thanos-' || true
```
Expected: no ambient Thanos pods; all 7 policies report selector `ambient` and 0 `10901` ports; no probe Jobs. Live negative probes activate with Task 2+ enrollment. If policy blocks too much (any production flow fails), revert PR 1; nothing is enrolled, so no workload rollback is needed.

**Completion gate:** PR 1 merged and ArgoCD Synced; 7 NetworkPolicies and 8 AuthorizationPolicies present with `ZtunnelAccepted=True`; all NetworkPolicies select ambient pods and contain no inner `10901`/`11211` peer rules; `thanos-query` has no NetworkPolicy; no Thanos pod ambient; baseline production flows verified; no probe Jobs remain.

---

### Task 2: Enroll query and receive-router (PR 2)

**Files:**
- Modify: `thanos/thanos-query-deployment.yaml` (pod template ambient label + `automountServiceAccountToken: false`)
- Modify: `thanos/thanos-receive-router-deployment.yaml` (pod template ambient label + `automountServiceAccountToken: false`)

**Interfaces:**
- Consumes: Task 1 policies; existing query/router Deployments/HPA/PDBs/Services and SAs.
- Produces: meshed `thanos-query-*` and `thanos-receive-router-*` pods; outbound to unmeshed store/ingestors remains plaintext passthrough; inbound plaintext boundary traffic allowed by PodCIDR ipBlocks.

- [x] **Step 1: Branch from `origin/main` after PR 1 and capture pre-enrollment evidence**

```bash
git fetch origin
git switch -c feat/istio-thanos-enroll-boundary origin/main
test -f thanos/networkpolicies.yaml && test -f thanos/istio-authorizationpolicies.yaml
kubectl -n thanos get pods -l 'app.kubernetes.io/name in (thanos-query,thanos-receive)' -o wide --show-labels
kubectl -n thanos get authorizationpolicy thanos-query-allow thanos-receive-router-allow -o yaml | yq '.status.conditions'
kubectl -n thanos logs deploy/thanos-query --since=10m | tail -30
```
Expected: only query/router workloads are in scope; policies exist and are accepted; query logs show normal connections to store/ingestors, with no unexpected inbound gRPC `10901` callers. Confirm baseline remote-write freshness (tenants) and query API still work.

- [x] **Step 2: Add ambient label and disable unused API token on query and router**

In `thanos/thanos-query-deployment.yaml`, add the ambient label to `spec.template.metadata.labels` and add `automountServiceAccountToken: false` to `spec.template.spec`:

```yaml
      labels:
        app.kubernetes.io/component: query-layer
        app.kubernetes.io/instance: thanos-query
        app.kubernetes.io/name: thanos-query
        app.kubernetes.io/version: v0.42.5
        istio.io/dataplane-mode: ambient
    spec:
      automountServiceAccountToken: false
      affinity:
        ...
```

In `thanos/thanos-receive-router-deployment.yaml`, add the same to its pod template:

```yaml
      labels:
        app.kubernetes.io/component: thanos-receive-router
        app.kubernetes.io/instance: thanos-receive
        app.kubernetes.io/name: thanos-receive
        app.kubernetes.io/version: v0.42.5
        istio.io/dataplane-mode: ambient
    spec:
      automountServiceAccountToken: false
      affinity:
        ...
```

Preserve all existing labels, selectors, args, env, resources, probes, serviceAccountName, HPA/PDB, and volumes. Do not add `ambient.istio.io/bypass-inbound-capture`; these are not ingress gateways and must keep inbound capture for policy enforcement.

- [x] **Step 3: Stage, assert, validate, commit, and open PR 2**

```bash
git add thanos/thanos-query-deployment.yaml thanos/thanos-receive-router-deployment.yaml
git diff --cached --check
yq '.spec.template.metadata.labels["istio.io/dataplane-mode"], .spec.template.spec.automountServiceAccountToken, .spec.template.spec.serviceAccountName' thanos/thanos-query-deployment.yaml
yq '.spec.template.metadata.labels["istio.io/dataplane-mode"], .spec.template.spec.automountServiceAccountToken, .spec.template.spec.serviceAccountName' thanos/thanos-receive-router-deployment.yaml
test "$(yq '.spec.template.metadata.labels["istio.io/dataplane-mode"]' thanos/thanos-query-deployment.yaml)" = ambient
test "$(yq '.spec.template.metadata.labels["istio.io/dataplane-mode"]' thanos/thanos-receive-router-deployment.yaml)" = ambient
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): enroll Thanos query and receive router in ambient mode"
git push -u origin feat/istio-thanos-enroll-boundary
gh pr create --base main --head feat/istio-thanos-enroll-boundary \
  --title "feat(istio): enroll Thanos query and receive router in ambient mode" \
  --body "Pod-level ambient enrollment and automount=false for thanos-query and thanos-receive-router; Task 1 policies already pre-staged (query AuthorizationPolicy only; router transitional NetworkPolicy). Preserves Prometheus/Grafana/LAN query and all remote-write clients through PodCIDR ipBlocks; outbound to unmeshed store/ingestors remains plaintext passthrough. Spec: docs/superpowers/specs/2026-12-21-istio-thanos-design.md"
```
Expected: assertions show `ambient`, `false`, and expected SAs; validators exit 0.

- [x] **Step 4: Post-merge live verification for PR 2**

Wait for ArgoCD sync and both Deployments to roll out (`kubectl -n thanos rollout status deploy/thanos-query` and `deploy/thanos-receive-router`). Run:

```bash
kubectl -n thanos get pods -l 'app.kubernetes.io/name in (thanos-query,thanos-receive)' -o wide --show-labels
kubectl -n thanos get pods -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), (.spec.volumes // [] | map(select(.name=="kube-api-access"))) ] | @tsv'
kubectl -n thanos get pods -o json | jq -r '.items[] | [.metadata.name, (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="thanos") | [.name, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF"
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'allow policies exist, but none allowed|dst[.]identity="spiffe://cluster[.]local/ns/thanos' | tail -80
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsS "http://${Q}:9090/-/ready"
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="vmubtkube-a"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="ext"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="docker01"}' | jq -r '.status, (.data.result|length)'
```
Expected: query and router pods have ambient label, expected SAs, automount `false`, no `kube-api-access` volume, no `allowedSourcePrefixes` annotation; query has no NetworkPolicy and is governed by `thanos-query-allow` (boundary 9090 PodCIDR; probes exempt); router's NetworkPolicy is active via the ambient selector and allows only its 19291 PodCIDR remote-write path, monitoring Prometheus metrics/probes (no internal 15008); ztunnel workload dump lists query/router pods (all current replicas) `protocol: HBONE` and no other Thanos pods yet; query API ready; Prometheus/Thanos tenant queries still return data including fresh docker01 samples; router->ingestor plaintext passthrough works (router logs/connections to 5 ingestors continue); Prometheus scrape `up == 1` for query/router; query→store/ingestor connections work. Check ztunnel CPU/memory and restarts across all nodes during remote write; no abnormal throttling/restarts. Check Prometheus logs for any remote-write errors during rollout. Query/router OTel tracing export logs normal (no exporter errors; query/router do not use S3).

Create Job-owned negative probes (use helper; cleanup each):
- Ambient probe with query labels but wrong SA (e.g., `default`) attempting query `10901`: query has no NetworkPolicy, so traffic reaches ztunnel and is denied by `thanos-query-allow` (no rule for 10901); expected destination ztunnel `allow policies exist, but none allowed` denial log naming wrong principal.
- Ambient probe with router labels but wrong SA attempting router `10901` must be denied by Calico NetworkPolicy: the router NetworkPolicy has no `10901` or `15008` ingress rule, so the connection is dropped before ztunnel and no ztunnel denial log is expected; record the denying layer.
- Plaintext non-ambient probe attempting query `10901`: query has no NetworkPolicy; expected denied by ztunnel `thanos-query-allow` (destination ztunnel denial log expected).
- Plaintext non-ambient probe attempting router `10901`: expected denied by Calico NetworkPolicy (no `10901` rule/ipBlock; no ztunnel denial log expected). Verify no probe Jobs remain; remember `time_connect` is not evidence—inspect the actual probe failure and recorded layer.

- [x] **Step 5: Rollback instructions (only after later PRs are reverted)**

If rollback is required before PR 3 lands: remove the `istio.io/dataplane-mode: ambient` labels and `automountServiceAccountToken` additions from both manifests (or revert PR 2), wait for both Deployments to be fully unmeshed, and verify query API/Grafana/LAN/remote write and Prometheus scrape still work because removing the ambient label unselects router from its NetworkPolicy (query has none) and AuthorizationPolicies are inert while unmeshed. Keep Task 1 policies until all later workloads are also unmeshed. Do not delete SAs or policies while later PRs remain live. Note: if rollback is done by deleting `thanos-query-allow` without unenrolling query, mesh-wide `allow-nothing` would deny query traffic; unenroll first.

**Completion gate:** PR 2 merged; ArgoCD Synced; query/router pods ambient with HBONE entries and automount false; query/Grafana/LAN, all remote-write tenants, Prometheus scrape, and query→store/ingestor flows verified; negative gRPC probes denied (query at destination ztunnel; router at Calico NetworkPolicy) with denying layer recorded; ztunnel healthy all nodes; no probe Jobs remain.

---

### Task 3: Enroll store, compact, and receive-controller (PR 3)

**Files:**
- Modify: `thanos/thanos-store-statefulSet.yaml` (ambient label + `automountServiceAccountToken: false`)
- Modify: `thanos/thanos-compact-statefulSet.yaml` (ambient label + `automountServiceAccountToken: false`)
- Modify: `thanos/thanos-receive-controller-deploy.yaml` (ambient label only; retain ServiceAccount token)

**Interfaces:**
- Consumes: Task 2 meshed query/router; Task 1 policies; existing store/compact/controller StatefulSets/Deployment and SAs.
- Produces: meshed store/compact/controller pods; HBONE query→store (outer `15008` allowed by NetworkPolicy only for new ambient store pods; inner `10901` allowed by AuthorizationPolicy principal `thanos-query`); old unmeshed store pods stay unselected and accept plaintext during rollout; store→memcached remains plaintext passthrough while memcached unmeshed; controller API access remains functional.

- [x] **Step 1: Branch from `origin/main` after PR 2 and capture pre-checks**

```bash
git fetch origin
git switch -c feat/istio-thanos-enroll-storage origin/main
kubectl -n thanos get pods -l 'app.kubernetes.io/component in (object-store-gateway,database-compactor)' -o wide --show-labels
kubectl -n thanos get pods -l app.kubernetes.io/name=thanos-receive-controller -o wide --show-labels
kubectl -n thanos get cm thanos-receive-generated -o jsonpath='{.metadata.resourceVersion}{"\n"}'
kubectl -n thanos logs deploy/thanos-receive-controller --since=10m | tail -30
```
Expected: query/router meshed from PR 2; store has connections from query on `10901`; compact has only Prometheus/Otel activity; controller API logs healthy and ConfigMap `thanos-receive-generated` exists; no unexpected inbound store/compact/controller callers. Record store/memcached established connection count (~150–180 per store) and cache metrics baseline.

- [x] **Step 2: Edit the three manifests**

In `thanos/thanos-store-statefulSet.yaml` add to `spec.template.metadata.labels`:

```yaml
        istio.io/dataplane-mode: ambient
```
and add under `spec.template.spec`:
```yaml
      automountServiceAccountToken: false
```

In `thanos/thanos-compact-statefulSet.yaml` add the same ambient label and `automountServiceAccountToken: false` (preserve its existing securityContext/PVC/probes).

In `thanos/thanos-receive-controller-deploy.yaml` add only:
```yaml
        istio.io/dataplane-mode: ambient
```
to `spec.template.metadata.labels`; do **not** set `automountServiceAccountToken: false` on the controller because it needs the SA token for Kubernetes API watch/ConfigMap updates. Preserve existing `serviceAccount: thanos-receive-controller`, args, image, and port.

- [x] **Step 3: Stage, assert, validate, commit, and open PR 3**

```bash
git add thanos/thanos-store-statefulSet.yaml thanos/thanos-compact-statefulSet.yaml thanos/thanos-receive-controller-deploy.yaml
git diff --cached --check
yq '.spec.template.metadata.labels["istio.io/dataplane-mode"], .spec.template.spec.automountServiceAccountToken, .spec.template.spec.serviceAccountName' thanos/thanos-store-statefulSet.yaml
yq '.spec.template.metadata.labels["istio.io/dataplane-mode"], .spec.template.spec.automountServiceAccountToken, .spec.template.spec.serviceAccountName' thanos/thanos-compact-statefulSet.yaml
yq '.spec.template.metadata.labels["istio.io/dataplane-mode"], (.spec.template.spec.serviceAccount // .spec.template.spec.serviceAccountName), (.spec.template.spec.automountServiceAccountToken // "unset")' thanos/thanos-receive-controller-deploy.yaml
test "$(yq '.spec.template.metadata.labels["istio.io/dataplane-mode"]' thanos/thanos-receive-controller-deploy.yaml)" = ambient
test "$(yq '.spec.template.spec.automountServiceAccountToken // ""' thanos/thanos-receive-controller-deploy.yaml)" != false
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): enroll Thanos store, compact, and receive-controller in ambient mode"
git push -u origin feat/istio-thanos-enroll-storage
gh pr create --base main --head feat/istio-thanos-enroll-storage \
  --title "feat(istio): enroll Thanos store, compact, and receive-controller in ambient mode" \
  --body "Pod-level ambient enrollment for thanos-store, thanos-compact (automount=false) and thanos-receive-controller (ambient; SA token retained for API/ConfigMap work). Query->store becomes HBONE on 10901; store->memcached remains plaintext passthrough until cache enrollment. Spec: docs/superpowers/specs/2026-12-21-istio-thanos-design.md"
```
Expected: assertions show `ambient`, automount false for store/compact, controller automount unset/not false and legacy `serviceAccount` value `thanos-receive-controller` (SA token retained); validators exit 0.

- [x] **Step 4: Post-merge live verification for PR 3**

Wait for ArgoCD sync and rollouts of `statefulset/thanos-store`, `statefulset/thanos-compact`, `deployment/thanos-receive-controller`. Verify:

```bash
kubectl -n thanos rollout status statefulset/thanos-store
kubectl -n thanos rollout status statefulset/thanos-compact
kubectl -n thanos rollout status deployment/thanos-receive-controller
kubectl -n thanos get pods -l 'app.kubernetes.io/component in (object-store-gateway,database-compactor)' -o wide --show-labels
kubectl -n thanos get pods -l app.kubernetes.io/name=thanos-receive-controller -o wide --show-labels
kubectl -n thanos get pods -o json | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring)] | @tsv' | sort
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="thanos") | [.name, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF"
kubectl -n thanos logs statefulset/thanos-store --since=10m | tail -50
kubectl -n thanos logs statefulset/thanos-compact --since=10m | tail -50
kubectl -n thanos logs deploy/thanos-receive-controller --since=10m | tail -50
kubectl -n thanos get cm thanos-receive-generated -o jsonpath='{.metadata.resourceVersion}{"\n"}'
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=count(up{pod=~"thanos-store-.*"} == 1)' | jq -r '.status, (.data.result|length)'
# historical read through store (use an instant older than ingestor retention; small metric)
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up' --data-urlencode "time=$(date -u -d '24 hours ago' +%s)" | jq -r '.status, (.data.result|length)'
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o wide
```
Expected: store/compact/controller pods are ambient with expected SAs; store/compact automount false, controller token still mounted (`unset`/true); ztunnel dump lists all query/router/store/compact/controller pods with `protocol: HBONE` and expected SA (memcached/ingestors not yet); query historical query through store returns `success` with data (if data older than 6h exists); store→memcached traffic continues (connection counts/cache hit metrics; store logs no memcached HBONE/auth errors); compact logs continue compaction/upload with no S3 errors; controller logs/ConfigMap resourceVersion show it still watches/updates `thanos-receive-generated`; Prometheus targets `up==1` for store/compact/controller; ztunnel resource usage/restarts normal across nodes.

Negative probes (Job-owned, cleanup; create Jobs in namespace `thanos` with the caller's exact workload labels and include `istio.io/dataplane-mode=ambient` for ambient HBONE probes):
- Ambient Job in `thanos` with query labels (`app.kubernetes.io/component=query-layer,app.kubernetes.io/instance=thanos-query,app.kubernetes.io/name=thanos-query,istio.io/dataplane-mode=ambient`) but wrong ServiceAccount (`default` or `thanos-store`) attempting store `10901`: store NetworkPolicy admits query labels on outer `15008`, AuthorizationPolicy requires principal `thanos-query`; expected denied with destination ztunnel `allow policies exist, but none allowed` entry naming wrong principal.
- Non-ambient plaintext Job in `thanos` with query labels (without the ambient label) attempting store `10901`: destination store NetworkPolicy selects the ambient store pods and has no `10901` rule; expected denied by Calico NetworkPolicy (no ztunnel denial log expected); record the denying layer and verify no probe Jobs remain.
- Non-monitoring probe (not in monitoring namespace with Prometheus labels) targeting compact/controller `10902`/`8080`: expected denied by NetworkPolicy (Calico) because only monitoring Prometheus or link-local is allowed; no ztunnel log expected; clean up.

- [x] **Step 5: Rollback instructions**

Remove ambient labels/automount additions from store, compact, and controller manifests (or revert PR 3), wait for StatefulSet/Deployment rollouts to finish with unmeshed pods, and verify query→store plaintext `10901` works because removing ambient labels unselects store/compact/controller from NetworkPolicies while AuthorizationPolicies are inert, compact/scrape/controller API work, and store→memcached remains plaintext. Keep Task 1 policies until all later workloads are unmeshed. Do not remove SAs or controller token.

**Completion gate:** PR 3 merged; ArgoCD Synced; store/compact/controller ambient with HBONE entries and correct token posture; historical store reads, compact/S3, controller ConfigMap/API, Prometheus scrape, store→memcached verified; negative store `10901`/metrics probes denied; ztunnel healthy; no probe Jobs remain.

---

### Task 4: Enroll receive-ingestor-default StatefulSet (PR 4)

**Files:**
- Modify: `thanos/thanos-receive-ingestor-default-statefulSet.yaml` (pod template ambient label + `automountServiceAccountToken: false`)

**Interfaces:**
- Consumes: Task 2 query/router meshed; Task 3 store/compact/controller meshed; Task 1 ingestor NetworkPolicy/AuthorizationPolicy; existing ingestor StatefulSet/PVC/SAs.
- Produces: all five ingestor pods ambient with SA `thanos-receive-ingestor`; query/router→ingestor becomes HBONE (NetworkPolicy allows outer `15008` only for selected ambient ingestor pods; inner `10901` allowed by AuthorizationPolicy query/router principals); old unmeshed ingestor pods stay unselected and accept plaintext during rollout; ingestors have no memcached client; router remote write, S3, and query reads preserved.

- [x] **Step 1: Branch from `origin/main` after PR 3 and verify no peer traffic**

```bash
git fetch origin
git switch -c feat/istio-thanos-enroll-ingestors origin/main
kubectl -n thanos get pods -l app.kubernetes.io/instance=thanos-receive-ingestor-default -o wide --show-labels
# Confirm no ingestor->ingestor connections (replace pods/names as needed; parse netstat inside pods with shell)
for p in $(kubectl -n thanos get pods -l app.kubernetes.io/instance=thanos-receive-ingestor-default -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); do
  echo "== $p"
  kubectl -n thanos exec "$p" -- sh -c 'cat /proc/net/tcp /proc/net/tcp6' 2>/dev/null | awk '$4=="01"' | head -20 || true
done
kubectl -n thanos get authorizationpolicy thanos-receive-ingestor-default-allow -o yaml | yq '.status.conditions'
```
Expected: all 5 ingestor pods non-ambient; established connections only to monitoring Prometheus (transient), query/router (peer-to-peer none), and outbound OTel; policy accepted. Confirm baseline tenant freshness and per-ingestor TSDB metrics via Prometheus (`prometheus_tsdb_head_series` for all 5 pods) and inspect router connections to all 5 ingestors. If any ingestor↔ingestor traffic is found, stop and amend the spec/policy rather than broadening.

- [x] **Step 2: Add ambient label and automount false**

In `thanos/thanos-receive-ingestor-default-statefulSet.yaml`, add to `spec.template.metadata.labels`:
```yaml
        istio.io/dataplane-mode: ambient
```
and add under `spec.template.spec`:
```yaml
      automountServiceAccountToken: false
```
Preserve existing pod labels/controller.receive.thanos.io labels, all args/env/resources/probes, PVC templates, `serviceAccountName: thanos-receive-ingestor`, and security context.

- [x] **Step 3: Stage, assert, validate, commit, open PR 4**

```bash
git add thanos/thanos-receive-ingestor-default-statefulSet.yaml
git diff --cached --check
yq '.spec.template.metadata.labels["istio.io/dataplane-mode"], .spec.template.spec.automountServiceAccountToken, .spec.template.spec.serviceAccountName' thanos/thanos-receive-ingestor-default-statefulSet.yaml
test "$(yq '.spec.template.metadata.labels["istio.io/dataplane-mode"]' thanos/thanos-receive-ingestor-default-statefulSet.yaml)" = ambient
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): enroll Thanos receive ingestor StatefulSet in ambient mode"
git push -u origin feat/istio-thanos-enroll-ingestors
gh pr create --base main --head feat/istio-thanos-enroll-ingestors \
  --title "feat(istio): enroll Thanos receive ingestor StatefulSet in ambient mode" \
  --body "Pod-level ambient enrollment + automount=false for all 5 thanos-receive-ingestor-default pods. Query/router->ingestor gRPC 10901 becomes HBONE with principal rules; no peer-to-peer ingestor traffic observed; remote write, query reads, S3, Prometheus scrape, and probes preserved. Spec: docs/superpowers/specs/2026-12-21-istio-thanos-design.md"
```
Expected assertions `ambient`, `false`, `thanos-receive-ingestor`; validators exit 0.

- [x] **Step 4: Post-merge live verification for PR 4**

Wait for StatefulSet rollout (all 5 pods recreated; RollingUpdate is still reverse ordinal one at a time — `podManagementPolicy: Parallel` affects scaling only; each pod has `terminationGracePeriodSeconds: 900` and startupProbe up to 15m, so allow time; watch readiness; a `rollout status` timeout means re-check pod states/events, not force-delete; do not force delete old pods unless rollout wedges after label patch — record pod creation timestamps). Verify:

```bash
kubectl -n thanos rollout status statefulset/thanos-receive-ingestor-default --timeout=90m
kubectl -n thanos get pods -l app.kubernetes.io/instance=thanos-receive-ingestor-default -o wide --show-labels
kubectl -n thanos get pods -o json | jq -r '.items[] | select(.metadata.labels["app.kubernetes.io/instance"]=="thanos-receive-ingestor-default") | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), .metadata.labels["istio.io/dataplane-mode"], .status.containerStatuses[0].ready] | @tsv'
kubectl -n thanos get pods -o json | jq -r '.items[] | [.metadata.name, (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="thanos") | [.name, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF"
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'dst[.]identity="spiffe://cluster[.]local/ns/thanos/sa/thanos-receive-ingestor|allow policies exist, but none allowed' | tail -100
kubectl -n thanos logs statefulset/thanos-receive-ingestor-default --since=10m | tail -80
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="vmubtkube-a"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="ext"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="docker01"}' | jq -r '.status, (.data.result|length)'
# Verify all 5 ingestors hold series (Prometheus scrape data, not stats port-forward)
# Query prometheus/Thanos for prometheus_tsdb_head_series per ingestor pod; use query API and jq count
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=prometheus_tsdb_head_series{pod=~"thanos-receive-ingestor-default-.*"}' | jq -r '.status, (.data.result|length)'
```
Expected: rollout completes; all 5 pods Ready, ambient, SA `thanos-receive-ingestor`, automount false, no `allowedSourcePrefixes`; ztunnel dump lists all 5 ingestor pods HBONE with expected SA; ztunnel logs show query/router → ingestor `10901` HBONE allowed; no unexpected peer identities; router logs/remote write show no errors; all tenant queries fresh (incl. docker01); query reads from all 5 ingestors; `prometheus_tsdb_head_series` returns 5 series (each pod) >0 (samples are stored in each ingestor); Prometheus scrape `up==1` for all 5 and router; probes pass via link-local; S3/OTel logs normal; ztunnel CPU/memory/restarts normal on all nodes.

Negative probes (Job-owned, cleanup; create Jobs in namespace `thanos` with exact query/router labels and include `istio.io/dataplane-mode=ambient` for ambient HBONE probes):
- Ambient Job in `thanos` with query labels (`app.kubernetes.io/component=query-layer,app.kubernetes.io/instance=thanos-query,app.kubernetes.io/name=thanos-query,istio.io/dataplane-mode=ambient`) or router labels (`app.kubernetes.io/component=thanos-receive-router,app.kubernetes.io/instance=thanos-receive,app.kubernetes.io/name=thanos-receive,istio.io/dataplane-mode=ambient`) but wrong SA (`default` or `thanos-store`) attempting ingestor `10901`: ingestor NetworkPolicy admits query/router labels on outer `15008`, AuthorizationPolicy requires query/router principals; expected denial with destination ztunnel log naming wrong principal.
- Non-ambient plaintext Job in `thanos` with query or router labels (without the ambient label) attempting ingestor `10901`: destination ingestor NetworkPolicy selects ambient pods and has no `10901` rule; expected denied by Calico NetworkPolicy (no ztunnel denial log expected); record the denying layer.
- Ambient probe to ingestor `19291` from a PodCIDR source with no matching rule: expected denied by Calico NetworkPolicy (no `19291`/`15008` rule; no ztunnel denial log expected).

Also verify the documented TSDB stats diagnostic live before relying on it:

```bash
kubectl -n thanos port-forward pod/thanos-receive-ingestor-default-0 19291:19291 >/tmp/ingestor-stats-portforward.log 2>&1 &
PF=$!
sleep 1
curl -fsS http://127.0.0.1:19291/api/v1/status/tsdb | head -c 300; echo
kill "$PF"
```
Expected: port-forward reaches the ambient ingestor's `19291` endpoint via kubelet/CRI bypass (no permanent `19291` NetworkPolicy/AuthorizationPolicy rule). If blocked, record the actual failure and do not add a permanent `19291` allow rule; document a temporary measurement fallback (e.g., `kubectl exec` or temporary scoped rule) in the PR 6 runbook.

- [x] **Step 5: Rollback instructions**

Remove the ambient label and `automountServiceAccountToken: false` from the ingestor StatefulSet (or revert PR 4), wait for all 5 StatefulSet pods to roll back unmeshed, and verify query/router plaintext `10901` works because removing ambient labels unselects ingestor pods from NetworkPolicy while AuthorizationPolicies are inert, remote write/query/S3/Prometheus/probes work. Keep Task 1 policies until after PR 5/PR 3/PR 2 rollback completes. Never revert Task 2 or Task 3 while ingestors remain ambient.

**Completion gate:** PR 4 merged; all 5 ingestor pods ambient/HBONE/automount false; query/router→ingestor, remote write, query reads, Prometheus, probes, S3/OTel verified without errors across rollout; negative wrong-SA ambient probes denied with destination ztunnel evidence and plaintext probes denied at Calico layer recorded; no probe Jobs remain.

---

### Task 5: Enroll both memcached caches (PR 5)

**Files:**
- Modify: `application.thanos-caching-bucket.yaml` (add `podLabels` under `valuesObject`)
- Modify: `application.thanos-index-cache.yaml` (add `podLabels` under `valuesObject`)

**Interfaces:**
- Consumes: Task 1 memcached NetworkPolicy/AuthorizationPolicy; Task 3 store already meshed; existing memcached Helm releases/SAs/ServiceMonitors; `cloudpirates/memcached` 0.14.15 supports `podLabels`.
- Produces: both memcached Deployments ambient with their existing chart SAs; store→memcached becomes HBONE (NetworkPolicy allows outer `15008` only for selected ambient cache pods; inner `11211` allowed by AuthorizationPolicy principal `thanos-store`); old unmeshed caches stay unselected and accept plaintext during rollout.

- [x] **Step 1: Branch from `origin/main` after PR 4 and baseline caches**

```bash
git fetch origin
git switch -c feat/istio-thanos-enroll-memcached origin/main
kubectl -n thanos get deploy caching-bucket-memcached index-cache-memcached -o wide --show-labels
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o wide --show-labels
kubectl -n thanos get sa caching-bucket-memcached index-cache-memcached -o wide
helm show values oci://registry-1.docker.io/cloudpirates/memcached --version 0.14.15 2>/dev/null | sed -n '/podLabels/,+3p' || true
```
Expected: two memcached Deployments/pods non-ambient with existing SAs; chart values show `podLabels: {}`; no other memcached clients; store connections present; baseline cache metrics/Prometheus `up` recorded. Confirm `automountServiceAccountToken: false` on live pods (chart default).

- [x] **Step 2: Add chart `podLabels` to both Applications**

In `application.thanos-caching-bucket.yaml` under `spec.source.helm.valuesObject` add:
```yaml
        podLabels:
          istio.io/dataplane-mode: ambient
```
In `application.thanos-index-cache.yaml` under `spec.source.helm.valuesObject` add the same top-level key (preserve `service`, `config`, `resources`, `pdb`, `metrics`, releases, and targetRevision). Do not change `serviceAccount` settings or chart version.

- [x] **Step 3: Stage, assert, validate, commit, and open PR 5**

```bash
git add application.thanos-caching-bucket.yaml application.thanos-index-cache.yaml
git diff --cached --check
yq '.spec.source.helm.valuesObject.podLabels' application.thanos-caching-bucket.yaml
yq '.spec.source.helm.valuesObject.podLabels' application.thanos-index-cache.yaml
test "$(yq '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"]' application.thanos-caching-bucket.yaml)" = ambient
test "$(yq '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"]' application.thanos-index-cache.yaml)" = ambient
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
# If local Helm 3.14.3 reports only the known pre-existing immich/application.immich.yaml failure, record output and use SKIP=helm-validate for the local commit; CI validates Helm.
git commit -m "feat(istio): enroll Thanos memcached caches in ambient mode"
git push -u origin feat/istio-thanos-enroll-memcached
gh pr create --base main --head feat/istio-thanos-enroll-memcached \
  --title "feat(istio): enroll Thanos memcached caches in ambient mode" \
  --body "Adds chart podLabels istio.io/dataplane-mode=ambient to the caching-bucket and index-cache memcached Helm Applications. Both caches use their existing chart SAs/automount=false; store->memcached 11211 becomes HBONE with principal thanos-store; metrics/probes preserved. Spec: docs/superpowers/specs/2026-12-21-istio-thanos-design.md"
```
Expected: `valuesObject.podLabels` ambient on both; validators pass (or documented local known Helm-only failure); chart renders ambient pod template labels.

- [x] **Step 4: Post-merge live verification for PR 5**

Wait for both ArgoCD apps (`thanos-bucket-memcached`, `thanos-index-memcached`) to sync and both Deployments to roll out. Verify:

```bash
kubectl -n thanos rollout status deploy/caching-bucket-memcached
kubectl -n thanos rollout status deploy/index-cache-memcached
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o wide --show-labels
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o json | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), .metadata.labels["istio.io/dataplane-mode"], (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="thanos" and (.serviceAccount|test("memcached"))) | [.name, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF"
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'dst[.]identity="spiffe://cluster[.]local/ns/thanos/sa/(caching-bucket-memcached|index-cache-memcached)|allow policies exist, but none allowed' | tail -100
kubectl -n thanos logs statefulset/thanos-store --since=10m | tail -80
kubectl -n thanos get servicemonitor -l release=prom -o name
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{pod=~"(caching-bucket-memcached|index-cache-memcached).*"}' | jq -r '.status, (.data.result|length)'
```
Expected: both Deployments complete rollout; pods have ambient label, existing SA names, automount false, no `allowedSourcePrefixes`; ztunnel dump lists both caches with protocol HBONE and expected memcached SAs; store reconnects to both caches over HBONE with source principal `thanos-store` (ztunnel access/deny logs show the allowed store identity and memcached destination identities); store logs no cache errors; memcached exporter metrics scrapes `up == 1` for both (Prometheus ServiceMonitors); store cache-hit metrics and compaction/query historical reads normal; confirm the chart's actual probe targets (11211 TCP, 9150 HTTP) pass via the link-local rules.

Negative probes (Job-owned, cleanup; create Jobs in namespace `thanos` with store's exact labels and include `istio.io/dataplane-mode=ambient` for ambient HBONE probes):
- Ambient Job in `thanos` with store labels (`app.kubernetes.io/component=object-store-gateway,app.kubernetes.io/instance=thanos-store,app.kubernetes.io/name=thanos-store,istio.io/dataplane-mode=ambient`) but wrong ServiceAccount (`thanos-query` or `default`) attempting memcached `11211`: cache NetworkPolicy admits store labels on outer `15008`, AuthorizationPolicy principal requires `thanos-store`; expected denied with destination ztunnel denial log.
- Non-ambient plaintext Job in `thanos` with store labels (without the ambient label) attempting memcached `11211`: destination cache NetworkPolicy selects ambient pods and has no `11211` rule; expected denied by Calico NetworkPolicy (no ztunnel denial log expected); record layer and clean up.
- Non-monitoring probe (not in monitoring namespace with Prometheus labels) attempting memcached metrics `9150`: expected denied by NetworkPolicy (only monitoring Prometheus or link-local); no ztunnel log expected; check cleanup.

- [x] **Step 5: Rollback instructions**

Remove `podLabels` from both Application manifests (or revert PR 5), wait for both Deployments to roll back to unmeshed pods, and verify store→memcached plaintext `11211` works because removing ambient labels unselects cache pods from NetworkPolicy while AuthorizationPolicies are inert, cache metrics/probes, and query reads. Keep Task 1 policies until PR 4/PR 3/PR 2 are rolled back. Do not touch chart SAs.

**Completion gate:** PR 5 merged; both memcached Deployments ambient with existing SAs/automount false; ztunnel HBONE entries; store cache traffic, Prometheus scrape, probes, query reads verified; negative wrong-SA ambient cache probes denied with ztunnel evidence and plaintext probes denied at Calico layer recorded; no probe Jobs remain.

---

### Task 6: Audit and update the ambient runbook (PR 6)

**Files:**
- Modify: `docs/istio-ambient-runbook.md`

**Interfaces:**
- Consumes: live cluster state after PRs 1–5 and all previous verification outputs.
- Produces: runbook sections for Thanos enrollment, policies, observed traffic matrix, validation commands, rollback, and operational notes. No manifest changes.

- [x] **Step 1: Branch from `origin/main` after PR 5 and capture the live audit**

```bash
git fetch origin
git switch -c docs/istio-thanos-audit origin/main
kubectl -n thanos get pods -o wide --show-labels
kubectl -n thanos get pods -o json | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv' | sort
kubectl -n thanos get networkpolicy -o yaml > /tmp/thanos-netpol.yaml
kubectl -n thanos get authorizationpolicy -o yaml > /tmp/thanos-authz.yaml
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, .status.conditions[]? | select(.type=="ZtunnelAccepted") | .status] | @tsv'
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="thanos") | [.name, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF"
```
Also collect ztunnel access/deny logs for Thanos identities, `/proc/net/tcp{,6}` connection evidence from router/query/store/ingestors/memcached pods (record only addresses/ports; never print certificates), and fresh Prometheus/Thanos query results for all tenants and `up` jobs. Verify all 7 NetworkPolicies select `istio.io/dataplane-mode: ambient` and cover only transitional metrics source narrowing, probes, outer `15008`, and router boundary flows (no inner `10901`/`11211`, no `thanos-query` NetworkPolicy). Expected: no ambient pods beyond the previously documented enrollments (Vikunja stack, immich, weknora, and any CNPG pods already enrolled) plus the 8 Thanos workload kinds (compare against the baseline ambient-pod list); every AuthorizationPolicy has `ZtunnelAccepted=True`; ztunnel workload store has all current Thanos pods HBONE with expected SAs; no unexpected callers/identities; all production flows green. If any unexpected caller/denial appears, stop and report; do not edit manifests in this doc PR.

- [x] **Step 2: Update `docs/istio-ambient-runbook.md`**

Add Thanos sections following the existing runbook style:
- Enrolled workloads table: all 8 kinds with namespace/workload, current pod counts, ServiceAccounts/SPIFFE identities, automation notes (automount false for query/router/ingestor/store/compact/memcached; controller token retained); no namespace enrollments/waypoints/Gateway API.
- Policies/NetworkPolicy table: exact rules from Task 1 and how they follow the current "NetworkPolicy and AuthorizationPolicy pattern": AuthorizationPolicy is the only access policy for meshed workloads (8 ALLOW policies, required by mesh-wide `allow-nothing`); seven transitional NetworkPolicies select only ambient-labeled pods and remain only to narrow the unmeshed Prometheus metrics scrape `ipBlock` caller, with link-local probes, outer `15008` from meshed callers, and router's PodCIDR `19291` path while its policy exists (no inner `10901`/`11211` peer rules). Explain `thanos-query` has no NetworkPolicy (its PodCIDR-wide 9090 boundary cannot be narrowed; if its ambient label is silently dropped it is total fail-open, like any enrolled workload losing its label), principal vs PodCIDR ipBlock ports, monitoring selector, link-local probes, and why query/router boundary ports use PodCIDR (external SNAT to node IPIP tunnel address inside `192.168.224.0/20`; observed docker01 source `192.168.231.192`).
- Observed traffic matrix: query→store/ingestors, router→ingestors, store→memcached, Grafana/LAN query, Prometheus metric scrapes, all remote-write clients incl. docker01 SNAT, S3/OTel/controller API egress; note no ingestor peer traffic, no query/router inbound gRPC, and ingestor `19291` has no network ingress allow rule; record the PR 4 live result for kubectl port-forward diagnostics and the documented fallback if blocked.
- Policy/exposure guidance alignment: cite the runbook "NetworkPolicy and AuthorizationPolicy pattern" and `README.md` "DNS zones and TLS" (external-dns hostnames in `k8s`/`apps` zones; `apps` internet hostnames use the default mTLS pattern and require a matching CNAME in `~/Documents/workspace/code/configuration/dnsimple`; cert-manager Let's Encrypt TLS and auth unless explicitly public; internal listeners plaintext/no-auth relying on Istio L4). Record that direct LAN `thanos-query` ClusterIP access and plaintext `prom-remote-write.k8s.somemissing.info` are pre-existing legacy exceptions preserved during this mesh work, no new unmanaged exposure was added, and migration to external-dns hostname + TLS/auth (mTLS pattern + dnsimple CNAME if any endpoint is published under `apps`) is an explicit follow-up.
- Enrollment current state and Calico guidance: record that enrollment remains pod-level `istio.io/dataplane-mode: ambient` everywhere with no namespace labeled (the runbook's namespace enrollment target is deferred per runbook pattern rule 6 until every pod in the namespace has its own ALLOW policy), and that for HBONE traffic Calico/NetworkPolicy sees only outer `15008` and cannot enforce inner ports or identities — record the denying layer — with `workloadSourceSpoofing` staying Disabled unless RPF drops are observed (then the `FelixConfiguration/default` gate + narrow `192.168.224.0/20` annotation together plus an admission follow-up).
- Fix the existing runbook §2 claim that the two Vikunja/projectcontour policies are "the only two in the cluster": re-audit and record the live inventory, which currently includes `istio-system/allow-nothing`, `projectcontour/envoy-allow-all`, `weknora-frontend-allow-all`, `cnpg-default-allow`, immich's four policies (`immich-machine-learning-allow`, `immich-postgres-allow`, `immich-server-allow`, `immich-valkey-allow`), weknora's three policies (`valkey-allow`, `weknora-app-allow`, `weknora-docreader-allow`), `python-envoy-authz-allow`, and then the new Thanos policies. Replace the stale count/heading with an accurate inventory. If the parallel CNPG cleanup plan also rewrites §2, merge the inventories rather than overwriting; whichever PR lands second owns the final §2 inventory.
- Validation commands: `kubectl -n thanos get pods -o json` identity/automount check, ztunnel workload dump (never full dump), ztunnel access/deny log filters, Prometheus/Thanos tenant freshness, Prometheus targets `up`, Job-owned negative probe procedure (never bare Pods, never print secrets).
- Rollback/operational notes: strict reverse order PR 5 → PR 4 → PR 3 → PR 2 → PR 1; enrollment rollback removes label/chart `podLabels` (which also unselects pods from ambient-scoped NetworkPolicies) and waits for rollout, keeping policies until all workloads unenrolled; because mesh-wide `allow-nothing` is live, removing a workload's sole ALLOW policy while it remains ambient denies traffic instead of restoring default-allow, while removing `allow-nothing` itself restores default-allow for enrolled workloads without their own ALLOW policy (security relaxation); no SA migration; ztunnel resource watch; follow-up candidates (external-dns hostname + cert-manager TLS/auth for query/remote-write per the current policy pattern, using the default mTLS pattern + dnsimple CNAME if published under `apps`; enroll monitoring/Grafana/OTel clients to replace PodCIDR ipBlocks; authenticated remote-write ingress via Contour/proxy; avoid broadening query/router plaintext).

- [x] **Step 3: Commit, push, and open PR 6**

```bash
git add docs/istio-ambient-runbook.md
git diff --cached --check
git commit -m "docs(istio): record Thanos ambient enrollment audit"
git push -u origin docs/istio-thanos-audit
gh pr create --base main --head docs/istio-thanos-audit \
  --title "docs(istio): record Thanos ambient enrollment audit" \
  --body "Documents the Thanos ambient enrollment, policy matrix aligned with the NetworkPolicy and AuthorizationPolicy pattern (8 ALLOW AuthorizationPolicies as the only access policy for meshed workloads; 7 ambient-scoped transitional NetworkPolicies; no thanos-query NetworkPolicy), observed live traffic matrix (including external SNAT inside PodCIDR), legacy exposure exceptions/follow-up, validation commands, rollback order, and operational notes in docs/istio-ambient-runbook.md. No manifest changes."
```
Rollback: docs-only revert; no cluster changes.

**Completion gate:** PR 6 merged; runbook updated with accurate live audit, all Thanos policies/identities/rollback notes recorded; no manifest changes in audit PR; no probe Jobs left behind.
